//! The windows that show the phone: its screen, and single apps on hidden
//! screens of their own. Also what keeps them going: connecting, picking up
//! again by itself after a dropped connection, and collecting files shared to
//! Bridge on the phone. Same behaviour as the Mac's BridgeController.
//!
//! The UI thread never waits for the phone here: streams are opened on a
//! thread, and the result comes back as an event (`StreamReady`).

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

use slint::ComponentHandle;

use crate::event::{Event, ReconnectStep, Started};
use crate::session::{self, Session, SessionEvent};
use crate::{clipboard, computer_name, files, friendly, notify, scrcpy, tunnel, video};
use crate::{App, AppEntry, AppsState, FilesState, MirrorWindow};

/// How long a lost phone is looked for.
const RECONNECT_FOR: Duration = Duration::from_secs(120);

/// One window with a picture from the phone.
pub struct View {
    pub id: u32,
    pub window: MirrorWindow,
    /// The app it shows (package and name); None: the phone's own screen.
    pub app: Option<(String, String)>,
    /// Shared with the window's input callbacks. None while (re)connecting.
    pub session: Rc<RefCell<Option<Arc<Session>>>>,
    events: Option<mpsc::Receiver<SessionEvent>>,
    /// The video size input coordinates are scaled against.
    size: Rc<RefCell<(u16, u16)>>,
    /// When the pointer last moved over it: the bar is full strength for 3 s
    /// after, faint otherwise.
    pointer: Rc<Cell<Instant>>,
    closing: Rc<Cell<bool>>,
    /// Which start of its streams is the current one, and when that was.
    stream: u32,
    started: Instant,
    /// Starts in a row that didn't last: a phone that answers but can't film
    /// shouldn't be asked for ever.
    short: u32,
    shown: bool,
}

impl View {
    fn stop(&mut self) {
        if let Some(s) = self.session.borrow_mut().take() {
            s.stop();
        }
        self.events = None;
        self.stream = 0;
    }
}

/// Apps in windows of their own at a time.
const MAX_APPS: usize = 2;
/// What the phone says when that many are open.
const FULL: &str = "apps are open already";

fn too_many_apps(name: &str) -> String {
    format!("Two apps are open already. Close one to open {name}.")
}

/// Whether an app closed itself or went to the phone's own screen. (A phone
/// app that doesn't know the question answers ERR.)
fn app_left(secret: &str, package: &str) -> bool {
    tunnel::control(secret, &format!("APPLEFT {package}"), Duration::from_secs(5)).is_ok_and(|r| r == "OK yes")
}

/// Waits until calls to the phone have a chance: it has reached a relay (it
/// says so from 0.4.0 on; before, 2 s has to do), and our end listens.
/// Up to 14 s, because finding out that a relay is down takes the phone 12.
fn wait_for_way(ready: &AtomicI32, woke: bool, live: &dyn Fn() -> bool) {
    if woke {
        let start = Instant::now();
        while live() && ready.load(Ordering::SeqCst) != 1 {
            let limit = if ready.load(Ordering::SeqCst) < 0 { 2 } else { 14 };
            if start.elapsed() > Duration::from_secs(limit) {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    for _ in 0..50 {
        if tunnel::listening() || !live() {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

impl App {
    pub(crate) fn main_view(&self) -> Option<&View> {
        self.views.iter().find(|v| v.app.is_none())
    }

    pub(crate) fn has_apps(&self) -> bool {
        self.views.iter().any(|v| v.app.is_some())
    }

    /// A running session to talk to the phone through (its clipboard, say).
    pub(crate) fn any_session(&self) -> Option<Arc<Session>> {
        self.views.iter().find_map(|v| v.session.borrow().clone())
    }

    // MARK: - Connecting

    /// Mirror phone: wake the tunnel if needed, connect, START.
    pub(crate) fn connect(&mut self) {
        if self.mirroring || self.connecting || self.reconnecting {
            return;
        }
        if self.files_session {
            // The tunnel and helper are already up for the files window (or an app).
            self.error = None;
            self.connecting = true;
            self.connect_for_files = false;
            self.open_view(None);
            self.refresh();
            return;
        }
        self.connect_with(false);
    }

    /// Starts our end of the tunnel. Always here on the UI thread, see tunnel.rs.
    fn start_tunnel(&mut self) -> Result<(), String> {
        if let Some(mut old) = self.tunnel.take() {
            old.stop();
        }
        match tunnel::Tunnel::start(&self.creds.ticket) {
            Ok(t) => {
                self.tunnel = Some(t);
                Ok(())
            }
            Err(e) => {
                self.log("tunnel", &format!("{e:#}"));
                Err(format!("{e:#}"))
            }
        }
    }

    /// Tunnel up (waking it over Bluetooth if needed), then START the helper.
    /// `for_files`: stop there, for the files window or an app, without the phone's screen.
    pub(crate) fn connect_with(&mut self, for_files: bool) {
        if self.mirroring || self.connecting || self.files_session || self.reconnecting || (self.tunnel.is_some() && !self.collect_tunnel) {
            return;
        }
        let attempt = self.attempt.fetch_add(1, Ordering::SeqCst) + 1;
        self.connect_for_files = for_files;
        self.connecting = true;
        self.error = None;
        self.refresh();
        // A tunnel that's up for collecting shared files will do.
        let have_tunnel = std::mem::take(&mut self.collect_tunnel) && self.tunnel.as_mut().is_some_and(|t| t.is_running());
        if !have_tunnel {
            self.woke_tunnel = false;
        }
        let need_wake = self.linked && !self.phone_tunnel_on;
        if !self.linked {
            // We can't see the phone's state without Bluetooth; say what's needed
            // rather than waiting half a minute for a tunnel that may be off.
            // If the link comes up while we're trying, handle() wakes it then.
            self.log("", "no Bluetooth link yet: mirroring needs the phone's tunnel, or Bluetooth to wake it");
        }
        if need_wake {
            self.wake_phone_tunnel();
        }
        if !have_tunnel {
            if let Err(e) = self.start_tunnel() {
                self.fail(e);
                return;
            }
        }
        let (secret, events, current, ready) = (self.creds.secret.clone(), self.events_tx.clone(), self.attempt.clone(), self.phone_ready.clone());
        std::thread::spawn(move || {
            let live = || current.load(Ordering::SeqCst) == attempt;
            wait_for_way(&ready, need_wake, &live);
            let mut result = Err("the phone didn't answer over the tunnel".to_string());
            let started = Instant::now();
            while started.elapsed() < Duration::from_secs(60) {
                if !live() {
                    return; // cancelled, or superseded by a newer Connect
                }
                // A short question first: START itself may rightly take a while,
                // so waiting on it can't tell a busy phone from an absent one.
                if let Err(e) = tunnel::control(&secret, "STATUS", Duration::from_secs(6)) {
                    crate::log!("phone", "no answer yet: {e:#}");
                } else if live() {
                    match tunnel::control(&secret, &format!("START by={}", computer_name()), Duration::from_secs(40)) {
                        Ok(r) if r.starts_with("OK") => { result = Ok(r); break; }
                        Ok(r) => { crate::log!("phone", "START: {r}"); result = Err(r); break; }
                        Err(e) => crate::log!("phone", "START: {e:#}"),
                    }
                }
                std::thread::sleep(Duration::from_millis(500));
            }
            let _ = events.send(Event::Connected(attempt, result));
        });
    }

    /// The helper runs: on to whatever this connection was for.
    pub(crate) fn connected(&mut self, attempt: u32, result: Result<String, String>) {
        if attempt != self.attempt.load(Ordering::SeqCst) {
            // Cancelled while connecting. If it got through anyway and
            // nothing newer wants the helper, undo it.
            if result.is_ok() && !self.connecting && !self.mirroring && !self.files_session {
                self.log("phone", "a cancelled connect had started the helper; stopping it");
                if let Some(b) = &self.ble { let _ = b.send_command("session over"); }
            }
            return;
        }
        match result {
            Ok(reply) => {
                self.log("phone", &reply);
                if self.connect_for_files {
                    self.files_session = true;
                    self.connecting = false;
                    if self.page_open(1) {
                        let p = self.files_path.clone();
                        self.list_files(&p);
                    }
                    self.open_waiting_apps();
                    self.collect_if_waiting();
                } else {
                    self.open_view(None); // stays "connecting" until its streams are open
                }
            }
            Err(e) => {
                self.log("", &format!("couldn't connect: {e}"));
                self.fail(e);
            }
        }
    }

    // MARK: - Windows

    /// Makes the window for the phone's screen, or for one app, and starts its
    /// streams. It's shown once there's something to show.
    fn open_view(&mut self, app: Option<(String, String)>) {
        let window = match MirrorWindow::new() {
            Ok(w) => w,
            Err(e) => {
                self.log("", &format!("couldn't make a window: {e}"));
                if app.is_none() {
                    self.fail(format!("couldn't make a window: {e}"));
                }
                return;
            }
        };
        self.last_view += 1;
        let id = self.last_view;
        if let Some((_, name)) = &app {
            window.set_phone_name(name.as_str().into());
            window.set_app_window(true);
            window.set_video_width(720.0);
            window.set_video_height(1280.0);
        }
        let view = View {
            id,
            window,
            app,
            session: Default::default(),
            events: None,
            size: Default::default(),
            pointer: Rc::new(Cell::new(Instant::now())),
            closing: Default::default(),
            stream: 0,
            started: Instant::now(),
            short: 0,
            shown: false,
        };
        self.connect_input(&view);
        self.views.push(view);
        self.start_stream(id);
    }

    /// Opens the streams for a window, on a thread; `stream_ready` goes on from there.
    fn start_stream(&mut self, id: u32) {
        self.last_stream += 1;
        let number = self.last_stream;
        let st = &self.settings;
        let Some(view) = self.views.iter_mut().find(|v| v.id == id) else { return };
        view.stop();
        view.stream = number;
        view.started = Instant::now();
        let (tx, rx) = mpsc::channel();
        view.events = Some(rx);

        let options = if let Some((package, _)) = &view.app {
            // Its own screen, sized like a small phone. No launcher on it, and
            // the keyboard on it rather than on the phone's own screen.
            format!(
                "max_size=1280 max_fps=30 video_bit_rate={}000000 audio=false new_display=720x1280/280 \
                 vd_system_decorations=false display_ime_policy=local bridge_app={package}",
                st.bitrate_mbps
            )
        } else {
            let mut o = format!("max_size={} max_fps=60 video_bit_rate={}000000", st.max_size, st.bitrate_mbps);
            if st.turn_screen_off {
                o.push_str(" power_off_on_close=false");
            }
            // "playback" capture takes the audio away from the speaker (Android 13+);
            // audio_dup gives it back, i.e. the phone keeps playing too.
            o.push_str(if st.mute_phone { " audio_source=playback" } else { " audio_source=playback audio_dup=true" });
            o
        };

        // Frames land on the UI thread straight from the video thread. If the
        // UI hasn't drawn the last one yet, the newer frame replaces it: we
        // want the latest picture, not every picture.
        let pending: Arc<Mutex<Option<video::Frame>>> = Default::default();
        let weak = view.window.as_weak();
        let frames: session::FrameSink = Arc::new(move |f: video::Frame| {
            let was_empty = { let mut p = pending.lock().unwrap(); let e = p.is_none(); *p = Some(f); e };
            if !was_empty {
                return; // a draw is already queued; it will pick up this newer frame
            }
            let pending = pending.clone();
            let _ = weak.upgrade_in_event_loop(move |win| {
                if let Some(f) = pending.lock().unwrap().take() {
                    let mut buf = slint::SharedPixelBuffer::<slint::Rgba8Pixel>::new(f.width, f.height);
                    buf.make_mut_bytes().copy_from_slice(&f.rgba);
                    win.set_frame(slint::Image::from_rgba8(buf));
                }
            });
        });
        let app = view.app.as_ref().map(|(package, _)| package.clone());
        let again = view.shown;
        let (secret, events) = (self.creds.secret.clone(), self.events_tx.clone());
        std::thread::spawn(move || {
            // It may have closed itself while the connection was down.
            if let Some(package) = app.as_ref().filter(|p| again && app_left(&secret, p)) {
                let _ = events.send(Event::AppVideoEnded(number, true, format!("{package} closed")));
                return;
            }
            let result = Session::start(&secret, &options, app, tx, frames);
            let _ = events.send(Event::StreamReady(number, result.map(|s| Started(Arc::new(s))).map_err(|e| format!("{e:#}"))));
        });
    }

    pub(crate) fn stream_ready(&mut self, number: u32, result: Result<Started, String>) {
        let Some(i) = self.views.iter().position(|v| v.stream == number) else {
            // Closed, or lost again, before it was up.
            if let Ok(s) = result {
                std::thread::spawn(move || s.0.stop());
            }
            return;
        };
        let is_app = self.views[i].app.is_some();
        match result {
            Ok(Started(session)) => {
                if !is_app && self.settings.turn_screen_off {
                    session.send(&scrcpy::display_power(false));
                }
                let first = !std::mem::replace(&mut self.views[i].shown, true);
                self.views[i].window.set_reconnecting(false);
                *self.views[i].session.borrow_mut() = Some(session);
                self.reconnect_until = None;
                if first {
                    let _ = self.views[i].window.show();
                    if !is_app {
                        self.place_window(&self.views[i].window);
                    }
                }
                if !is_app {
                    self.mirroring = true;
                    self.connecting = false;
                    self.files_session = false;
                    if let Some(id) = self.open_when_mirroring.take() {
                        self.open_on_phone(id);
                    }
                    self.open_waiting_apps();
                    if self.page_open(1) && self.files_entries.is_empty() {
                        let p = self.files_path.clone();
                        self.list_files(&p);
                    }
                } else if let Some((_, name)) = self.views[i].app.clone() {
                    if first {
                        self.log("app", &format!("opened {name}"));
                    }
                    self.phone_window.global::<AppsState>().set_status("".into());
                }
                if self.settings.sync_clipboard && self.phone_pictures.is_none() {
                    self.phone_pictures = Some(clipboard::PhonePictures::start(self.creds.secret.clone(), self.events_tx.clone()));
                }
                self.last_synced = None;
                self.collect_if_waiting();
            }
            Err(e) => {
                let was_running = self.views[i].shown;
                let refused = e.contains("phone locked") || e.contains("not allowed") || e.contains(FULL);
                self.log(if is_app { "app" } else { "" }, &format!("couldn't start the picture: {e}"));
                if was_running && !refused {
                    self.connection_lost(&e); // still within its two minutes
                } else if let Some((_, name)) = self.views[i].app.clone() {
                    let id = self.views[i].id;
                    self.drop_view(id);
                    self.phone_window.global::<AppsState>().set_status("".into());
                    self.phone_window.global::<AppsState>().set_problem(if e.contains("phone locked") {
                        format!("Couldn't open {name}: unlock your phone first. To skip that, turn on \"Open apps while locked\" in Bridge on the phone (Android 13+).").into()
                    } else if e.contains(FULL) {
                        too_many_apps(&name).into()
                    } else {
                        format!("Couldn't open {name}: {}", friendly(&e)).into()
                    });
                    if was_running || !self.page_open(0) {
                        notify::show("Bridge", &format!("Couldn't open {name}"), if e.contains("phone locked") { "Your phone is locked." } else { "See Bridge's log for why." });
                    }
                    self.end_if_unused();
                } else if self.files_session {
                    // The files window or an app keeps the connection; only this failed.
                    let id = self.views[i].id;
                    self.drop_view(id);
                    self.connecting = false;
                    self.error = Some(("Couldn't mirror".into(), friendly(&e), false));
                } else {
                    // Still "connecting" here, so disconnect() tells the phone
                    // the session is over and the helper it started can stop.
                    self.disconnect();
                    self.fail(e);
                }
            }
        }
        self.refresh();
    }

    /// Takes a window away without telling the phone anything.
    fn drop_view(&mut self, id: u32) {
        if let Some(i) = self.views.iter().position(|v| v.id == id) {
            let mut v = self.views.remove(i);
            v.stop();
            let _ = v.window.hide();
        }
    }

    /// The user closed one of the windows (or the PC locked).
    fn close_view(&mut self, id: u32) {
        let Some(view) = self.views.iter().find(|v| v.id == id) else { return };
        if let Some((package, name)) = view.app.clone() {
            self.drop_view(id);
            self.log("app", &format!("closed {name}"));
            self.phone_window.global::<AppsState>().set_problem("".into()); // "two are open already" no longer holds
            // On purpose, so the phone needn't keep the app open for us.
            let secret = self.creds.secret.clone();
            std::thread::spawn(move || {
                let _ = tunnel::control(&secret, &format!("CLOSEAPP {package}"), Duration::from_secs(10));
            });
            self.end_if_unused();
        } else if self.has_apps() && !self.reconnecting {
            // Apps in their own windows stay.
            self.remember_place();
            self.drop_view(id);
            self.mirroring = false;
            self.files_session = true;
            self.log("", "stopped mirroring; the open apps stay");
        } else {
            self.log("", "mirroring ended: window closed");
            self.disconnect();
        }
        self.refresh();
    }

    /// Other people may see this screen now, or nobody: apps in their own
    /// windows show what the locked phone wouldn't.
    pub(crate) fn close_app_windows(&mut self, why: &str) {
        let ids: Vec<u32> = self.views.iter().filter(|v| v.app.is_some()).map(|v| v.id).collect();
        if !ids.is_empty() {
            self.log("app", &format!("{why}: closing the apps from your phone"));
        }
        for id in ids {
            self.close_view(id);
        }
    }

    /// Mirroring stops by itself after an hour, see [`MIRROR_LIMIT`]. The hour
    /// runs from the first window until none are left.
    pub(crate) fn check_mirror_limit(&mut self) {
        if self.views.is_empty() {
            self.mirroring_since = None;
            return;
        }
        let since = *self.mirroring_since.get_or_insert_with(|| {
            self.limit_warned = false;
            std::time::SystemTime::now()
        });
        match limit_state(since.elapsed().unwrap_or_default(), self.limit_warned) {
            Limit::Fine => {}
            Limit::Warn => {
                self.limit_warned = true;
                for v in &self.views {
                    v.window.set_note("Mirroring stops in a minute, after an hour. You can start it again right away.".into());
                    let w = v.window.as_weak();
                    slint::Timer::single_shot(Duration::from_secs(20), move || {
                        if let Some(w) = w.upgrade() { w.set_note("".into()); }
                    });
                }
            }
            Limit::Stop => {
                self.mirroring_since = None;
                self.log("", "mirroring reached its one hour limit");
                self.close_app_windows("an hour is the limit");
                if let Some(id) = self.main_view().map(|v| v.id) {
                    self.close_view(id);
                }
                notify::show("Bridge", "Mirroring stopped after an hour", "Start it again any time.");
            }
        }
    }

    /// Nothing left that needs the phone? Then let it go.
    pub(crate) fn end_if_unused(&mut self) {
        if self.files_session
            && !self.mirroring
            && !self.connecting
            && self.views.is_empty()
            && self.waiting_apps.is_empty()
            && !self.phone_window.window().is_visible()
        {
            self.disconnect();
        }
    }

    /// Puts the phone window where it was last time, if that's still on a screen.
    fn place_window(&self, window: &MirrorWindow) {
        use slint::winit_030::WinitWindowAccessor;
        let v: Vec<i32> = self.settings.mirror_place.split(',').filter_map(|n| n.trim().parse().ok()).collect();
        let [x, y, w, h] = v[..] else { return };
        if w < 200 || h < 200 {
            return;
        }
        // The title bar has to be reachable: a monitor may have gone since.
        let visible = window
            .window()
            .with_winit_window(|win| {
                win.available_monitors().any(|m| {
                    let (p, s) = (m.position(), m.size());
                    x + w / 2 > p.x && x + w / 2 < p.x + s.width as i32 && y >= p.y - 10 && y < p.y + s.height as i32 - 60
                })
            })
            .unwrap_or(false);
        window.window().set_size(slint::PhysicalSize::new(w as u32, h as u32));
        if visible {
            window.window().set_position(slint::PhysicalPosition::new(x, y));
        }
    }

    fn remember_place(&mut self) {
        let Some(view) = self.main_view().filter(|v| v.shown) else { return };
        let w = view.window.window();
        if w.is_minimized() || w.is_maximized() || w.is_fullscreen() {
            return;
        }
        let (p, s) = (w.position(), w.size());
        let place = format!("{},{},{},{}", p.x, p.y, s.width, s.height);
        if s.width > 0 && place != self.settings.mirror_place {
            self.settings.mirror_place = place;
            self.settings.save();
        }
    }

    // MARK: - Reconnecting

    /// A picture stopped, or the phone went quiet, without anyone asking for
    /// it. Keeps the windows open and tries for two minutes to pick up again.
    pub(crate) fn connection_lost(&mut self, why: &str) {
        if self.reconnecting || !(self.mirroring || self.files_session) {
            return;
        }
        self.log("", &format!("lost the phone ({why}); trying to pick up again"));
        let mut hopeless = false;
        for v in &mut self.views {
            v.short = if v.shown && v.started.elapsed() < Duration::from_secs(10) { v.short + 1 } else { 0 };
            hopeless |= v.short >= 4;
            v.stop();
            v.window.set_reconnecting(true);
        }
        self.phone_pictures = None;
        self.previews = None;
        if hopeless {
            self.give_up();
            return;
        }
        self.reconnecting = true;
        self.session_ping_misses = 0;
        if self.page_open(1) {
            self.phone_window.global::<FilesState>().set_status("Reconnecting to the phone…".into());
        }
        let until = *self.reconnect_until.get_or_insert_with(|| Instant::now() + RECONNECT_FOR);
        let attempt = self.attempt.fetch_add(1, Ordering::SeqCst) + 1;
        let mirroring = self.mirroring;
        let (secret, events, current, ready) = (self.creds.secret.clone(), self.events_tx.clone(), self.attempt.clone(), self.phone_ready.clone());
        std::thread::spawn(move || {
            let live = || current.load(Ordering::SeqCst) == attempt;
            let tell = |step| { let _ = events.send(Event::Reconnect(attempt, step)); };
            let mut fresh = false; // whether the way to the phone was just rebuilt
            while live() && Instant::now() < until {
                let status = tunnel::control(&secret, "STATUS", Duration::from_secs(6));
                if !live() {
                    return;
                }
                if let Ok(status) = &status {
                    // Phones before 0.4.0 don't say whether "Stop mirroring" was
                    // pressed there, so with those a stopped picture stays stopped.
                    let ended = status.contains("adb=false") || status.contains("paused=true") || (mirroring && !status.contains("stopped=false"));
                    if ended {
                        return tell(ReconnectStep::EndedByPhone);
                    }
                    let reply = tunnel::control(&secret, &format!("START by={}", computer_name()), Duration::from_secs(30));
                    if reply.is_ok_and(|r| r.starts_with("OK")) {
                        return tell(ReconnectStep::Back);
                    }
                }
                // A tunnel that was just started may still be finding the phone.
                if fresh && status.is_err() {
                    fresh = false;
                    std::thread::sleep(Duration::from_secs(1));
                    continue;
                }
                tell(ReconnectStep::NewTunnel);
                std::thread::sleep(Duration::from_millis(1500));
                wait_for_way(&ready, false, &live);
                fresh = true;
            }
            tell(ReconnectStep::GaveUp);
        });
        self.refresh();
    }

    pub(crate) fn reconnect_step(&mut self, attempt: u32, step: ReconnectStep) {
        if attempt != self.attempt.load(Ordering::SeqCst) || !self.reconnecting {
            return;
        }
        match step {
            ReconnectStep::NewTunnel => {
                if self.linked && !self.phone_tunnel_on {
                    self.woke_tunnel = false;
                    self.wake_phone_tunnel();
                }
                let _ = self.start_tunnel(); // logged; the next try asks again
            }
            ReconnectStep::Back => {
                self.log("", "the phone is back");
                self.reconnecting = false;
                self.session_ping_at = Instant::now();
                let ids: Vec<u32> = self.views.iter().map(|v| v.id).collect();
                if ids.is_empty() {
                    self.reconnect_until = None;
                    self.phone_window.global::<FilesState>().set_status("Connected again".into());
                }
                for id in ids {
                    self.start_stream(id);
                }
                self.open_waiting_apps();
            }
            ReconnectStep::EndedByPhone => {
                self.log("", "the phone ended the session");
                self.disconnect();
            }
            ReconnectStep::GaveUp => self.give_up(),
        }
        self.refresh();
    }

    fn give_up(&mut self) {
        self.disconnect();
        self.fail("Lost the connection".into());
    }

    /// Video alone can't tell us the phone is gone: a still screen sends
    /// nothing for a long time, and dumbpipe keeps the local socket open after
    /// the far end vanishes. As on the Mac: ask the phone something small every
    /// 10 s while a session holds the tunnel, and pick up again after two
    /// silences. When dumbpipe says it lost its relay, ask sooner: 6 s later,
    /// giving iroh a moment to find it again by itself.
    pub(crate) fn watch_session(&mut self) {
        if !(self.mirroring || self.files_session) || self.reconnecting {
            self.session_ping_misses = 0;
            self.session_ping_at = Instant::now();
            return;
        }
        if self.tunnel.as_ref().is_some_and(|t| t.take_relay_trouble()) {
            let soon = Instant::now().checked_sub(Duration::from_secs(4)).unwrap_or_else(Instant::now);
            if soon < self.session_ping_at {
                self.session_ping_at = soon;
            }
        }
        if self.session_ping_at.elapsed() < Duration::from_secs(10) {
            return;
        }
        self.session_ping_at = Instant::now();
        let (secret, tx) = (self.creds.secret.clone(), self.events_tx.clone());
        std::thread::spawn(move || {
            let _ = tx.send(Event::SessionPing(tunnel::control(&secret, "STATUS", Duration::from_secs(6)).ok()));
        });
    }

    pub(crate) fn session_ping(&mut self, answer: Option<String>) {
        if !(self.mirroring || self.files_session) || self.reconnecting {
            return;
        }
        match answer {
            Some(status) => {
                self.session_ping_misses = 0;
                // Shared while out of Bluetooth range, but this session reaches it.
                let waiting = status.split(' ').find_map(|w| w.strip_prefix("shared=")).is_some_and(|n| n != "0");
                if waiting && self.collected_at.is_none_or(|at| at.elapsed() > Duration::from_secs(60)) {
                    self.collect_shared();
                }
            }
            None if session::ms_since_last_frame() < 12_000 => self.session_ping_misses = 0,
            None => {
                self.session_ping_misses += 1;
                if self.session_ping_misses >= 2 {
                    self.connection_lost("it stopped answering");
                }
            }
        }
    }

    /// Frames, size changes, clipboard and the end of each window's streams.
    pub(crate) fn poll_sessions(&mut self) {
        let closed: Vec<u32> = self.views.iter().filter(|v| v.closing.get()).map(|v| v.id).collect();
        for id in closed {
            self.close_view(id);
        }
        let mut lines = Vec::new();
        let mut copied = None;
        let mut ended = None;
        let mut apps_ended = Vec::new();
        for v in &self.views {
            v.window.set_bar_awake(v.pointer.get().elapsed() < Duration::from_secs(3));
            let Some(rx) = &v.events else { continue };
            for e in rx.try_iter() {
                match e {
                    SessionEvent::Size(w, h) => {
                        *v.size.borrow_mut() = (w as u16, h as u16);
                        v.window.set_video_width(w as f32);
                        v.window.set_video_height(h as f32);
                    }
                    SessionEvent::Device(name) if v.app.is_none() => v.window.set_phone_name(name.into()),
                    SessionEvent::Device(_) => {}
                    SessionEvent::Clipboard(text) => copied = Some(text),
                    SessionEvent::Log(line) => lines.push(line),
                    SessionEvent::PhoneDark => {
                        v.window.set_note("Your phone's screen is off. If this stays black, wake the phone.".into());
                        let w = v.window.as_weak();
                        slint::Timer::single_shot(Duration::from_secs(10), move || {
                            if let Some(w) = w.upgrade() { w.set_note("".into()); }
                        });
                    }
                    SessionEvent::Ended(why) => match &v.app {
                        Some((package, _)) if v.shown => apps_ended.push((v.stream, package.clone(), why)),
                        _ => ended = Some(why),
                    },
                }
            }
        }
        for line in lines {
            self.log("video", &line);
        }
        if let Some(text) = copied {
            if self.settings.sync_clipboard && self.last_synced.as_deref() != Some(text.as_str()) {
                self.last_synced = Some(text.clone());
                self.clipboard.set(&text);
                self.log("clipboard", "from the phone (session)");
            }
        }
        if let Some(why) = ended {
            self.connection_lost(&why);
            return;
        }
        for (number, package, why) in apps_ended {
            let (secret, events) = (self.creds.secret.clone(), self.events_tx.clone());
            std::thread::spawn(move || {
                let left = app_left(&secret, &package);
                let _ = events.send(Event::AppVideoEnded(number, left, why));
            });
        }
    }

    /// The app closed itself, or you opened it on the phone: its window goes.
    /// Anything else is a lost connection.
    pub(crate) fn app_video_ended(&mut self, number: u32, left: bool, why: &str) {
        // Not if the window closed, or its video was started again, meanwhile.
        let Some(id) = self.views.iter().find(|v| v.stream == number).map(|v| v.id) else { return };
        if left { self.close_view(id) } else { self.connection_lost(why) }
    }

    // MARK: - Input

    /// Input → scrcpy control messages. The window reports image-pixel
    /// coordinates; the phone wants them relative to the video size it sent.
    fn connect_input(&self, view: &View) {
        use scrcpy::android_key as k;
        let window = &view.window;
        let id = view.id;
        let is_app = view.app.is_some();
        let (s1, z1, pointer_seen) = (view.session.clone(), view.size.clone(), view.pointer.clone());
        window.on_pointer(move |x, y, kind, button| {
            pointer_seen.set(Instant::now());
            let Some(sess) = s1.borrow().clone() else { return };
            let (w, h) = *z1.borrow();
            if w == 0 {
                crate::log!("input", "pointer dropped: the video size isn't known yet");
                return;
            }
            let p = scrcpy::Position { x, y, width: w, height: h };
            let msg = match (kind, button) {
                (0, 1) => scrcpy::back(true),
                (1, 1) => scrcpy::back(false),
                (0, _) => scrcpy::touch(scrcpy::ACTION_DOWN, p, true),
                (1, _) => scrcpy::touch(scrcpy::ACTION_UP, p, false),
                (2, _) => scrcpy::touch(scrcpy::ACTION_MOVE, p, true),
                _ => scrcpy::hover(p),
            };
            sess.send(&msg);
        });
        let (s2, z2) = (view.session.clone(), view.size.clone());
        window.on_scroll(move |x, y, dx, dy| {
            let Some(sess) = s2.borrow().clone() else { return };
            let (w, h) = *z2.borrow();
            if w == 0 { return; }
            sess.send(&scrcpy::scroll(scrcpy::Position { x, y, width: w, height: h }, dx / 20.0, dy / 20.0));
        });
        let s3 = view.session.clone();
        let (tx_key, sync) = (self.events_tx.clone(), self.sync_clipboard.clone());
        window.on_key(move |text, mods, down| {
            let Some(sess) = s3.borrow().clone() else { return };
            let text = text.to_string();
            let ctrl = mods & 1 != 0;
            let shift = mods & 2 != 0;
            let alt = mods & 4 != 0;
            // Ctrl+letter shortcuts, the Mac's ⌘ ones.
            if ctrl {
                // Ctrl+V: this PC's clipboard goes to the phone and is pasted
                // in one message, so a quick copy-and-paste can't paste the
                // old text. (Off with "Sync clipboard": then it's the phone's own.)
                if text.eq_ignore_ascii_case("v") {
                    if down {
                        paste(&sess, sync.get(), id, &tx_key);
                    }
                    return;
                }
                // An app's own screen has no launcher, and isn't the phone's screen.
                let target = match text.as_str() {
                    "b" => Some(k::BACK),
                    "h" if !is_app => Some(k::HOME),
                    "r" if !is_app => Some(k::APP_SWITCH),
                    "p" if !is_app => Some(k::POWER),
                    _ => None,
                };
                if let Some(code) = target {
                    sess.send(&scrcpy::key(down, code, 0));
                    return;
                }
                if text == "n" && down && !is_app { sess.send(&scrcpy::simple(scrcpy::EXPAND_NOTIFICATION_PANEL)); return; }
                if text == "o" && down && !is_app { sess.send(&scrcpy::display_power(false)); return; }
            }
            // Special keys arrive as private-use characters in Slint's key text.
            let special = match text.chars().next() {
                Some('\u{F700}') => Some(k::DPAD_UP), Some('\u{F701}') => Some(k::DPAD_DOWN),
                Some('\u{F702}') => Some(k::DPAD_LEFT), Some('\u{F703}') => Some(k::DPAD_RIGHT),
                Some('\n') | Some('\r') => Some(k::ENTER), Some('\u{8}') => Some(k::DEL), Some('\u{7F}') => Some(k::FORWARD_DEL),
                Some('\u{1B}') => Some(k::ESCAPE), Some('\t') => Some(k::TAB),
                Some('\u{F729}') => Some(k::MOVE_HOME), Some('\u{F72B}') => Some(k::MOVE_END),
                Some('\u{F72C}') => Some(k::PAGE_UP), Some('\u{F72D}') => Some(k::PAGE_DOWN),
                _ => None,
            };
            let meta = (if shift { k::META_SHIFT } else { 0 }) | (if ctrl { k::META_CTRL } else { 0 }) | (if alt { k::META_ALT } else { 0 });
            if let Some(code) = special {
                sess.send(&scrcpy::key(down, code, meta));
                return;
            }
            let mut chars = text.chars();
            if let (Some(c), None) = (chars.next(), chars.next()) {
                if let Some(code) = k::for_char(c) {
                    // Letters and digits as keycodes so shortcuts and the PIN pad work.
                    let m = meta | if c.is_ascii_uppercase() { k::META_SHIFT } else { 0 };
                    sess.send(&scrcpy::key(down, code, m));
                    return;
                }
                if down && !c.is_control() && !ctrl && !alt {
                    sess.send(&scrcpy::text(&text));
                }
            } else if down && !text.is_empty() && !ctrl && !alt {
                sess.send(&scrcpy::text(&text));
            }
        });
        // The bar beside the picture: the same keys and messages as the shortcuts.
        let s4 = view.session.clone();
        let tx_bar = self.events_tx.clone();
        let screen_off = Cell::new(false);
        window.on_bar(move |action| {
            if action.as_str() == "files" {
                let _ = tx_bar.send(Event::OpenFiles);
                return;
            }
            let Some(sess) = s4.borrow().clone() else { return };
            let press = |code: i32| {
                sess.send(&scrcpy::key(true, code, 0));
                sess.send(&scrcpy::key(false, code, 0));
            };
            match action.as_str() {
                "back" => press(k::BACK),
                "home" => press(k::HOME),
                "recents" => press(k::APP_SWITCH),
                "volume-up" => press(24),
                "volume-down" => press(25),
                "screenshot" => press(120),                      // KEYCODE_SYSRQ
                "rotate" => sess.send(&scrcpy::simple(11)),       // scrcpy ROTATE_DEVICE
                "notifications" => sess.send(&scrcpy::simple(scrcpy::EXPAND_NOTIFICATION_PANEL)),
                // The phone's own power key, for phones without tap-to-wake.
                "power" => press(k::POWER),
                "screen-off" => {
                    screen_off.set(!screen_off.get());
                    sess.send(&scrcpy::display_power(!screen_off.get()));
                }
                _ => {}
            }
        });
        let closing = view.closing.clone();
        window.window().on_close_requested(move || {
            closing.set(true); // poll_sessions does the rest
            slint::CloseRequestResponse::HideWindow
        });
        window.on_cancel_transfer(files::cancel_all);
        crate::accept_drops(window.window(), self.creds.secret.clone(), self.events_tx.clone(), self.transfer_lock.clone());
    }

    /// Ctrl+V with a picture copied here: it's only sent now that it's wanted.
    /// Pictures are big, and most of what gets copied was never meant for the phone.
    pub(crate) fn paste_picture(&mut self, view: u32) {
        self.show_note(view, "Sending the picture…");
        let (secret, tx) = (self.creds.secret.clone(), self.events_tx.clone());
        std::thread::spawn(move || {
            let _ = tx.send(Event::PicturePasted(view, clipboard::send_picture(&secret).map_err(|e| format!("{e:#}"))));
        });
    }

    pub(crate) fn picture_pasted(&mut self, view: u32, result: Result<(), String>) {
        match result {
            Ok(()) => {
                self.show_note(view, "");
                if let Some(s) = self.views.iter().find(|v| v.id == view).and_then(|v| v.session.borrow().clone()) {
                    press_paste(&s);
                }
            }
            Err(e) => {
                self.log("clipboard", &format!("picture not pasted: {e}"));
                self.show_note(view, &format!("Couldn't send the picture: {e}"));
                if let Some(w) = self.views.iter().find(|v| v.id == view).map(|v| v.window.as_weak()) {
                    slint::Timer::single_shot(Duration::from_secs(4), move || {
                        if let Some(w) = w.upgrade() { w.set_note("".into()); }
                    });
                }
            }
        }
    }

    fn show_note(&self, view: u32, text: &str) {
        if let Some(v) = self.views.iter().find(|v| v.id == view) {
            v.window.set_note(text.into());
        }
    }

    // MARK: - What a notification is about

    /// Shows the phone and opens what the notification points to.
    pub(crate) fn open_on_phone(&mut self, id: u32) {
        if !self.mirroring || self.reconnecting {
            self.open_when_mirroring = Some(id);
            self.connect();
            return;
        }
        if let Some(v) = self.main_view() {
            let _ = v.window.show();
        }
        let secret = self.creds.secret.clone();
        std::thread::spawn(move || match tunnel::control(&secret, &format!("OPEN {id}"), Duration::from_secs(10)) {
            Ok(r) if r.starts_with("OK") => {}
            Ok(r) => crate::log!("phone", "couldn't open that notification: {r}"),
            Err(e) => crate::log!("phone", "couldn't open that notification: {e:#}"),
        });
    }

    // MARK: - One app in its own window

    /// The list to pick from.
    pub(crate) fn open_apps(&mut self) {
        self.phone_window.global::<AppsState>().set_problem("".into());
        self.show_phone(0);
        self.render_apps();
        if self.mirroring || self.files_session {
            self.load_apps();
        } else if !self.connecting {
            self.phone_window.global::<AppsState>().set_status("Connecting to your phone…".into());
            self.connect_with(true);
        }
    }

    fn load_apps(&mut self) {
        if self.apps.is_empty() {
            self.phone_window.global::<AppsState>().set_status("Loading your apps…".into());
        }
        let (secret, tx) = (self.creds.secret.clone(), self.events_tx.clone());
        let known = notify::icon_dir();
        std::thread::spawn(move || {
            let list = (|| -> anyhow::Result<Vec<(String, String)>> {
                let mut s = tunnel::Stream::open(&secret, Duration::from_secs(20))?;
                s.write_all(b"APPS LIST\n")?;
                let head = s.read_line()?;
                if head != "OK" {
                    anyhow::bail!(if head.contains("unknown") { "update Bridge on the phone first".into() } else { head });
                }
                let mut out = Vec::new();
                loop {
                    let line = s.read_line()?;
                    if line.is_empty() { return Ok(out); }
                    if let Some((package, name)) = line.split_once('\t') { out.push((package.to_string(), name.to_string())); }
                }
            })();
            // Their icons, those we don't have from a notification already.
            let missing: Vec<String> = list.iter().flatten().map(|(p, _)| p.clone()).filter(|p| !known.join(format!("{p}.png")).exists()).collect();
            let _ = tx.send(Event::AppsListed(list.map_err(|e| format!("{e:#}"))));
            for some in missing.chunks(40) {
                let _ = (|| -> anyhow::Result<()> {
                    let mut s = tunnel::Stream::open(&secret, Duration::from_secs(30))?;
                    s.write_all(format!("APPS ICONS\t{}\n", some.join("\t")).as_bytes())?;
                    if s.read_line()? != "OK" { return Ok(()); }
                    loop {
                        let line = s.read_long_line(400_000)?;
                        let Some((package, b64)) = line.split_once('\t') else { return Ok(()) };
                        tx.send(Event::Icon { package: package.to_string(), png: crate::event::base64_decode(b64)? })?;
                    }
                })();
            }
        });
    }

    pub(crate) fn apps_listed(&mut self, result: Result<Vec<(String, String)>, String>) {
        self.phone_window.global::<AppsState>().set_status("".into());
        match result {
            Ok(list) => {
                self.apps = list;
                self.render_apps();
            }
            Err(e) => {
                self.log("app", &format!("couldn't list the apps: {e}"));
                if self.apps.is_empty() {
                    self.phone_window.global::<AppsState>().set_problem(format!("Couldn't load your apps: {}", friendly(&e)).into());
                }
            }
        }
    }

    pub(crate) fn render_apps(&self) {
        let needle = self.phone_window.global::<AppsState>().get_search().trim().to_lowercase();
        let rows: Vec<AppEntry> = self
            .apps
            .iter()
            .filter(|(_, name)| needle.is_empty() || name.to_lowercase().contains(&needle))
            .map(|(package, name)| {
                let path = notify::icon_path(package);
                let icon = path.exists().then(|| slint::Image::load_from_path(&path).ok()).flatten();
                AppEntry { package: package.as_str().into(), name: name.as_str().into(), has_icon: icon.is_some(), icon: icon.unwrap_or_default() }
            })
            .collect();
        self.phone_window.global::<AppsState>().set_apps(Rc::new(slint::VecModel::from(rows)).into());
    }

    /// Opens an app on a hidden screen of its own on the phone, shown in its
    /// own window. The phone's own screen isn't touched, and may stay locked.
    pub(crate) fn open_app(&mut self, package: String) {
        let Some(name) = self.apps.iter().find(|(p, _)| *p == package).map(|(_, n)| n.clone()) else { return };
        if let Some(v) = self.views.iter().find(|v| v.app.as_ref().is_some_and(|(p, _)| *p == package)) {
            let _ = v.window.show();
            return;
        }
        if !self.waiting_apps.iter().any(|(p, _)| *p == package) {
            // The phone holds to this as well, for all computers together.
            let open = self.views.iter().filter(|v| v.app.is_some()).count();
            if open + self.waiting_apps.len() >= MAX_APPS {
                self.phone_window.global::<AppsState>().set_problem(too_many_apps(&name).into());
                return;
            }
            self.waiting_apps.push((package, name));
        }
        self.phone_window.global::<AppsState>().set_problem("".into());
        if (self.mirroring || self.files_session) && !self.reconnecting {
            self.open_waiting_apps();
        } else {
            self.phone_window.global::<AppsState>().set_status("Connecting to your phone…".into());
            if !self.connecting && !self.reconnecting {
                self.connect_with(true); // else it opens as soon as that's done
            }
        }
    }

    fn open_waiting_apps(&mut self) {
        if self.page_open(0) && self.apps.is_empty() {
            self.load_apps();
        }
        for app in std::mem::take(&mut self.waiting_apps) {
            self.phone_window.global::<AppsState>().set_status(format!("Opening {}…", app.1).into());
            self.open_view(Some(app));
        }
    }

    // MARK: - Files shared to Bridge on the phone

    fn collect_if_waiting(&mut self) {
        if std::mem::take(&mut self.shared_waiting) {
            self.collect_shared();
        }
    }

    /// The phone has files for this computer: get them, with a tunnel of our
    /// own if no session has one up.
    pub(crate) fn collect_shared(&mut self) {
        if !self.creds.is_paired() {
            return;
        }
        if self.collecting || self.connecting || self.reconnecting {
            self.shared_waiting = true; // right after
            return;
        }
        let mut woke = false;
        if self.tunnel.is_none() {
            self.woke_tunnel = false;
            if self.linked && !self.phone_tunnel_on {
                self.wake_phone_tunnel();
                woke = true;
            }
            if self.start_tunnel().is_err() {
                return;
            }
            self.collect_tunnel = true;
        }
        self.collecting = true;
        self.log("files", "getting the files shared on the phone");
        let (secret, tx, lock, ready) = (self.creds.secret.clone(), self.events_tx.clone(), self.transfer_lock.clone(), self.phone_ready.clone());
        let into = self.download_dir();
        std::thread::spawn(move || {
            wait_for_way(&ready, woke, &|| true);
            let me = computer_name();
            let mut waiting = Err("the phone didn't answer".to_string());
            for _ in 0..15 {
                match files::shared(&secret, &me) {
                    Ok(list) => { waiting = Ok(list); break; }
                    Err(e) => crate::log!("files", "asking what was shared: {e:#}"),
                }
                std::thread::sleep(Duration::from_secs(2));
            }
            let result = waiting.and_then(|list| {
                let count = list.len();
                let all: u64 = list.iter().map(|f| f.size).sum();
                let mut before = 0;
                let mut saved = Vec::new();
                let _one_at_a_time = lock.lock();
                for (i, file) in list.iter().enumerate() {
                    let label = if count > 1 { format!("From your phone: {} ({} of {count})", file.name, i + 1) } else { format!("From your phone: {}", file.name) };
                    let path = files::collect(&secret, files::new_job(), file, &into, &mut |done, _| {
                        let _ = tx.send(progress(&label, before + done, all));
                    });
                    before += file.size;
                    saved.push(path.map_err(|e| format!("{e:#}"))?);
                }
                Ok(saved)
            });
            let _ = tx.send(Event::SharedDone(result));
        });
    }

    pub(crate) fn shared_done(&mut self, result: Result<Vec<std::path::PathBuf>, String>) {
        self.collecting = false;
        self.collected_at = Some(Instant::now());
        match result {
            Ok(saved) if saved.is_empty() => {}
            Ok(saved) => {
                let what = if saved.len() == 1 { saved[0].file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default() } else { format!("{} files", saved.len()) };
                let place = self.download_dir().file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                self.end_transfer(format!("{what} saved to {place}"));
                self.log("files", &format!("{} shared file(s) saved", saved.len()));
                notify::show_saved(&format!("{what} saved to {place}"), &self.download_dir(), self.events_tx.clone());
            }
            Err(e) => {
                self.log("files", &format!("shared files: {e}"));
                self.end_transfer(format!("Couldn't get what your phone shared: {}", friendly(&e)));
                notify::show("Bridge", "Couldn't get what your phone shared", &friendly(&e));
            }
        }
        // Only a tunnel of its own, and only if no session has taken it over since.
        if std::mem::take(&mut self.collect_tunnel) {
            if let Some(mut t) = self.tunnel.take() {
                t.stop();
            }
            if std::mem::take(&mut self.woke_tunnel) {
                if let Some(b) = &self.ble { let _ = b.send_command("tunnel off"); }
            }
        }
        self.collect_if_waiting(); // shared meanwhile
        self.refresh();
    }

    // MARK: - Ending

    pub(crate) fn fail(&mut self, message: String) {
        self.log("", &format!("error: {message}"));   // the raw text, for the log
        let message = friendly(&message);
        self.connecting = false;
        self.reconnecting = false;
        self.reconnect_until = None;
        self.open_when_mirroring = None;
        // We switched the phone's tunnel on for this; it costs battery and
        // data all the while, so put it back if nothing came of it.
        if self.woke_tunnel && self.linked {
            if let Some(b) = &self.ble {
                let _ = b.send_command("tunnel off");
                self.log("bluetooth", "asked the phone to stop its tunnel again");
            }
        }
        self.woke_tunnel = false;
        if self.page_open(1) {
            self.phone_window.global::<FilesState>().set_loading(false);
            self.phone_window.global::<FilesState>().set_status(format!("Couldn't connect: {message}").into());
        }
        self.waiting_apps.clear();
        self.phone_window.global::<AppsState>().set_status("".into());
        if self.page_open(0) {
            self.phone_window.global::<AppsState>().set_problem(message.as_str().into());
        }
        self.error = Some(("Couldn't connect".into(), message, false));
        self.collect_tunnel = false;
        if let Some(mut t) = self.tunnel.take() {
            t.stop();
        }
        self.refresh();
    }

    pub(crate) fn disconnect(&mut self) {
        // Collecting shared files has the tunnel to itself; that isn't a session.
        if !self.mirroring && !self.connecting && !self.files_session && (self.tunnel.is_none() || self.collect_tunnel) {
            return;
        }
        // A cancelled connect may have STARTed the helper; so has a files session.
        let was_mirroring = self.mirroring || self.connecting || self.files_session;
        self.remember_place();
        self.mirroring = false;
        self.connecting = false;
        self.files_session = false;
        self.reconnecting = false;
        self.reconnect_until = None;
        self.open_when_mirroring = None;
        self.waiting_apps.clear();
        self.phone_pictures = None;
        self.previews = None;
        self.woke_tunnel = false;   // "session over" below settles the tunnel
        self.phone_window.global::<FilesState>().set_status("Disconnected from the phone. Refresh to connect again.".into());
        self.phone_window.global::<FilesState>().set_loading(false);
        self.phone_window.global::<AppsState>().set_status("".into());
        for mut v in std::mem::take(&mut self.views) {
            v.stop();
            let _ = v.window.hide();
        }
        self.attempt.fetch_add(1, Ordering::SeqCst);   // stops any in-flight START thread
        let tunnel = self.tunnel.take();
        if was_mirroring && self.linked {
            if let Some(b) = &self.ble {
                // The phone stops the helper and, in Nearby mode, its tunnel.
                let _ = b.send_command("session over");
            }
            self.log("phone", "told the phone over Bluetooth");
            if let Some(mut t) = tunnel {
                t.stop();
            }
        } else {
            // No Bluetooth: STOP has to go through the tunnel, so the tunnel
            // must outlive the request. Send, wait for the reply, then stop it.
            let secret = self.creds.secret.clone();
            std::thread::spawn(move || {
                let mut tunnel = tunnel;
                if was_mirroring {
                    match crate::tunnel::control(&secret, "STOP", Duration::from_secs(10)) {
                        Ok(r) => crate::log!("phone", "{r}"),
                        Err(e) => crate::log!("phone", "couldn't reach the phone to stop: {e:#}"),
                    }
                    // The phone switches its own tunnel off a moment after replying.
                    std::thread::sleep(Duration::from_millis(2500));
                }
                if let Some(t) = tunnel.as_mut() {
                    t.stop();
                }
            });
        }
        self.refresh();
    }
}

/// How long mirroring goes on by itself, so one that was forgotten doesn't eat
/// the relay's monthly allowance, which everybody shares.
const MIRROR_LIMIT: Duration = Duration::from_secs(60 * 60);

#[derive(Debug, PartialEq)]
enum Limit { Fine, Warn, Stop }

fn limit_state(so_far: Duration, warned: bool) -> Limit {
    if so_far >= MIRROR_LIMIT {
        Limit::Stop
    } else if !warned && so_far >= MIRROR_LIMIT - Duration::from_secs(60) {
        Limit::Warn
    } else {
        Limit::Fine
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_hour_is_the_limit() {
        let at = |minutes: u64, warned| limit_state(Duration::from_secs(minutes * 60), warned);
        assert_eq!(at(58, false), Limit::Fine);
        assert_eq!(at(59, false), Limit::Warn);
        assert_eq!(at(59, true), Limit::Fine);
        assert_eq!(at(60, true), Limit::Stop);
        assert_eq!(at(500, false), Limit::Stop); // the PC slept through the warning
    }
}

/// "name · 3 MB of 10 MB" and how far that is.
pub(crate) fn progress(label: &str, done: u64, total: u64) -> Event {
    let frac = if total > 0 { done as f32 / total as f32 } else { 1.0 };
    Event::FileProgress(format!("{label} · {} of {}", files::human_size(done), files::human_size(total)), frac)
}

fn press_paste(session: &Session) {
    use scrcpy::android_key::PASTE;
    session.send(&scrcpy::key(true, PASTE, 0));
    session.send(&scrcpy::key(false, PASTE, 0));
}

fn paste(session: &Session, sync: bool, view: u32, events: &mpsc::Sender<Event>) {
    let Some(mut c) = sync.then(|| arboard::Clipboard::new().ok()).flatten() else { return press_paste(session) };
    let files = c.get().file_list().is_ok_and(|f| !f.is_empty()); // on Linux these come with their paths as text
    match c.get_text() {
        Ok(text) if !text.is_empty() && !files => session.send(&scrcpy::clipboard(&text, true)),
        _ if crate::clipboard::has_picture(&mut c) => { let _ = events.send(Event::PastePicture(view)); }
        _ => press_paste(session),
    }
}
