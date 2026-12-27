//! Bridge for Windows and Linux. The Linux versions of the platform modules
//! are in src/linux/ and take the place of the Windows ones at compile time.
//!
//! Milestone 1 (done): pair by copying the ticket from the phone; Bluetooth
//! link with the handshake and app-layer encryption; notifications as
//! toasts; clipboard both ways; open-app twins.
//! Milestone 2 (done): the tunnel (bundled dumbpipe), the control protocol
//! over it, and mirroring with video, audio and input.
//! Then: Set Up Over USB (usb.rs), notification icons fetched from the phone
//! over Bluetooth, and a Material 3 look (ui/theme.slint).
//!
//! Structure: Slint owns the window and the event loop; the Bluetooth link
//! and the tunnel run on their own threads and report back through a channel
//! that a timer drains on the UI thread.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
// Windows-only events and fields (its pairing trouble, say) are never used here.
#![cfg_attr(target_os = "linux", allow(dead_code))]

mod audio;
#[cfg_attr(target_os = "linux", path = "linux/ble.rs")]
mod ble;
mod clipboard;
mod codes;
#[cfg(target_os = "linux")]
#[path = "linux/desktop.rs"]
mod desktop;
mod event;
mod files;
#[cfg_attr(target_os = "linux", path = "linux/instance.rs")]
mod instance;
mod log;
mod maintenance;
#[cfg_attr(target_os = "linux", path = "linux/notify.rs")]
mod notify;
mod glass;
mod packaged;
mod panel;
mod phone_windows;
mod picture;
mod place;
#[cfg_attr(target_os = "linux", path = "linux/power.rs")]
mod power;
mod protocol;
mod report;
mod scrcpy;
mod session;
mod settings;
mod store;
#[cfg_attr(target_os = "linux", path = "linux/tray.rs")]
mod tray;
mod tunnel;
mod twins;
mod updater;
mod usb;
#[cfg_attr(target_os = "linux", path = "linux/video.rs")]
mod video;

use ble::Event;
use panel::show;
use protocol::Kind;
use slint::{ComponentHandle, Timer, TimerMode};
use std::cell::RefCell;
use std::collections::BTreeSet;
use std::rc::Rc;
use std::sync::mpsc;
use std::time::{Duration, Instant};

slint::include_modules!();

const VERSION: &str = env!("CARGO_PKG_VERSION");
/// The bitrates Settings offers, in Mbps.
const BITRATES: [i32; 6] = [1, 2, 4, 8, 12, 16];
/// What this client calls itself to the phone (its "hello").
const PLATFORM: &str = if cfg!(windows) { "windows" } else { "linux" };
pub(crate) use instance::{reacquire_instance, release_instance};

/// Opens a folder or a web page with whatever the desktop uses for it.
pub(crate) fn open_on_desktop(target: impl AsRef<std::ffi::OsStr>) {
    let opener = if cfg!(windows) { "explorer" } else { "xdg-open" };
    let _ = std::process::Command::new(opener).arg(target).spawn();
}

/// "Windows 11 (26100)", "Fedora Linux 43 (Wayland)".
fn system_name() -> String {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let said = std::process::Command::new("cmd").args(["/c", "ver"]).creation_flags(0x0800_0000).output();
        let said = said.map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()).unwrap_or_default();
        if said.is_empty() { "Windows".into() } else { said.replace("Microsoft ", "") }
    }
    #[cfg(not(windows))]
    {
        let release = std::fs::read_to_string("/etc/os-release").unwrap_or_default();
        let name = release.lines().find_map(|l| l.strip_prefix("PRETTY_NAME=")).unwrap_or("Linux").trim_matches('"').to_string();
        let desktop = ["XDG_CURRENT_DESKTOP", "XDG_SESSION_TYPE"].iter().filter_map(|k| std::env::var(k).ok()).collect::<Vec<_>>().join(", ");
        if desktop.is_empty() { name } else { format!("{name} ({desktop})") }
    }
}

/// Everything the UI thread owns.
struct App {
    window: PanelWindow,
    settings_window: SettingsWindow,
    setup_window: SetupWindow,
    about_window: AboutWindow,
    report_window: ReportWindow,
    /// Its apps, files and codes; which one is showing is PhoneState.section.
    phone_window: PhoneWindow,
    /// Where the panel opens, and when it last closed by itself (panel.rs).
    panel_anchor: Option<(i32, i32, i32, i32)>,
    panel_opened: Option<Instant>,
    panel_closed: Option<Instant>,
    /// What was behind it when it opened (glass.rs).
    backdrop: Option<glass::Backdrop>,
    /// The phone's wallpaper, and when we last asked for it (picture.rs).
    picture: picture::PhonePicture,
    wallpaper_asked: Option<Instant>,
    /// The phone folder the files window shows, as the phone resolved it.
    files_path: String,
    files_entries: Vec<files::Entry>,
    /// Which entries the search box lets through, by index into files_entries.
    files_shown: Vec<usize>,
    files_filter: String,
    /// Whole-phone search results (paths below files_search_root), when searching the whole phone.
    files_results: Option<Vec<files::Entry>>,
    files_search_root: String,
    /// Codes from texts, email and Authenticator (codes.rs).
    codes: codes::Codes,
    /// Which of files_entries (or files_results) are ticked.
    files_picked: BTreeSet<usize>,
    /// The rows on screen, and previews by path: None while the phone makes one.
    files_rows: Rc<slint::VecModel<FileEntry>>,
    files_previews: std::collections::HashMap<String, Option<slint::Image>>,
    /// Asks the phone for previews (files::previews); dropping it ends that.
    previews: Option<mpsc::Sender<String>>,
    /// The phone's apps (package, name), and the ones picked while still connecting.
    apps: Vec<(String, String)>,
    waiting_apps: Vec<(String, String)>,
    /// One transfer at a time: dropping ten files queues them rather than
    /// opening ten streams at once.
    transfer_lock: std::sync::Arc<std::sync::Mutex<()>>,
    settings: settings::Settings,
    creds: store::Credentials,
    ble: Option<ble::Ble>,
    events: mpsc::Receiver<Event>,
    events_tx: mpsc::Sender<Event>,
    clipboard: clipboard::Watcher,
    linked: bool,
    searching: bool,
    phone_tunnel_on: bool,
    phone_paused: bool,
    tunnel: Option<tunnel::Tunnel>,
    /// The open phone windows: its screen, and apps (phone_windows.rs).
    views: Vec<phone_windows::View>,
    /// When the first of those windows opened (check_mirror_limit).
    mirroring_since: Option<std::time::SystemTime>,
    limit_warned: bool,
    last_view: u32,
    last_stream: u32,
    /// Lost the phone, trying to get it back; for how much longer.
    reconnecting: bool,
    reconnect_until: Option<Instant>,
    /// Whether the phone's tunnel has reached a relay: 1 yes, 0 no, -1 it
    /// doesn't say (before 0.4.0). Shared with the connecting threads.
    phone_ready: std::sync::Arc<std::sync::atomic::AtomicI32>,
    /// Pictures copied on the phone, while a phone window is open.
    phone_pictures: Option<clipboard::PhonePictures>,
    /// settings.sync_clipboard, for the windows' key handlers.
    sync_clipboard: Rc<std::cell::Cell<bool>>,
    /// A notification to open once the phone window is up.
    open_when_mirroring: Option<u32>,
    /// Collecting files shared on the phone: now, again after this, whether
    /// the tunnel is up only for that, and when it last finished.
    collecting: bool,
    shared_waiting: bool,
    collect_tunnel: bool,
    collected_at: Option<Instant>,
    /// Last text we synced with the phone over the session, to stop ping-pong.
    last_synced: Option<String>,
    mirroring: bool,
    /// The tunnel and helper are up for the files window only (no video).
    files_session: bool,
    /// The connect in progress is for the files window, not for mirroring.
    connect_for_files: bool,
    /// Which Connect this is. A result from an earlier, cancelled attempt is
    /// ignored, and the thread behind it stops retrying as soon as it sees
    /// the number move on (it used to keep hammering START, and once it got
    /// through it would "undo" the helper the *current* attempt had started).
    attempt: std::sync::Arc<std::sync::atomic::AtomicU32>,
    connecting: bool,
    /// Whether this attempt has asked the phone for its tunnel yet.
    woke_tunnel: bool,
    last_twins: Option<BTreeSet<String>>,
    last_tick: Instant,
    rescan_at: Option<Instant>,
    /// Bluetooth couldn't start (radio off, or not ready yet at login): try again then.
    retry_ble_at: Option<Instant>,
    /// The PC is asleep: Bluetooth stays off until it wakes (power.rs).
    pc_asleep: bool,
    /// This PC's Bluetooth radio (kept alive for its change events) and
    /// whether it's on: None until known, or if there's no adapter at all.
    radio: Option<ble::Radio>,
    pc_bluetooth: Option<bool>,
    no_adapter: bool,
    /// The phone is paired in Windows' Bluetooth settings: its name and address.
    paired_in_windows: Option<(String, u64)>,
    /// Now Playing from the phone (see protocol::parse_media), and when it came.
    media: std::collections::HashMap<String, String>,
    media_received: Instant,
    /// A picture copied on the phone, on its way over Bluetooth.
    picture_parts: protocol::PictureParts,
    /// When the volume was last moved here: late answers from the phone would
    /// pull the slider back under the pointer.
    volume_moved: Option<Instant>,
    /// Album art by key: the cover, the glow behind the card, and its colour.
    art: std::collections::HashMap<String, (slint::Image, slint::Image, slint::Color)>,
    /// The mirroring watchdog (see watch_session): when it last asked, and
    /// how many asks in a row went unanswered.
    session_ping_at: Instant,
    session_ping_misses: u32,
    /// The phone's last status report (battery, network, mode, model…).
    phone_status: std::collections::HashMap<String, String>,
    usb_busy: bool,
    /// The phone said, over the cable, that its Bluetooth is off.
    phone_bluetooth_off: bool,
    /// The last failure (title, detail, from USB setup?). Stays on the hero
    /// card until the next action, so a heartbeat can't wipe it before it's read.
    error: Option<(String, String, bool)>,
    /// Packages whose icon we've already asked the phone for this link.
    icons_requested: BTreeSet<String>,
    /// This PC's update (updater.rs): where it is, the pause/cancel switch
    /// its download thread watches, whether the running check was asked for,
    /// and the swapped files while the new version starts.
    update_state: updater::State,
    update_control: updater::Control,
    update_manual: bool,
    update_swap: Option<updater::Swap>,
    /// Phone problems already notified about (see maintenance.rs).
    notified_issues: BTreeSet<String>,
    started_at: Instant,
    /// New app icons came in: redraw the app list.
    icons_changed: bool,
}

impl App {
    fn new(window: PanelWindow, settings_window: SettingsWindow, setup_window: SetupWindow, about_window: AboutWindow, report_window: ReportWindow, phone_window: PhoneWindow) -> Self {
        let (events_tx, events) = mpsc::channel();
        App {
            codes: codes::Codes::new(phone_window.clone_strong()),
            files_results: None,
            files_search_root: String::new(),
            window,
            settings_window,
            setup_window,
            about_window,
            report_window,
            phone_window,
            panel_anchor: None,
            panel_opened: None,
            panel_closed: None,
            backdrop: None,
            picture: picture::PhonePicture::load(),
            wallpaper_asked: None,
            files_picked: BTreeSet::new(),
            files_rows: Default::default(),
            files_previews: Default::default(),
            previews: None,
            apps: Vec::new(),
            waiting_apps: Vec::new(),
            files_path: String::new(),
            files_entries: Vec::new(),
            files_shown: Vec::new(),
            files_filter: String::new(),
            transfer_lock: Default::default(),
            settings: settings::Settings::load(),
            creds: store::load().unwrap_or_default(),
            ble: None,
            events,
            events_tx,
            clipboard: clipboard::Watcher::new(),
            linked: false,
            searching: false,
            phone_tunnel_on: false,
            phone_paused: false,
            tunnel: None,
            views: Vec::new(),
            mirroring_since: None,
            limit_warned: false,
            last_view: 0,
            last_stream: 0,
            reconnecting: false,
            reconnect_until: None,
            phone_ready: std::sync::Arc::new(std::sync::atomic::AtomicI32::new(-1)),
            phone_pictures: None,
            sync_clipboard: Default::default(),
            open_when_mirroring: None,
            collecting: false,
            shared_waiting: false,
            collect_tunnel: false,
            collected_at: None,
            last_synced: None,
            mirroring: false,
            files_session: false,
            connect_for_files: false,
            attempt: std::sync::Arc::new(std::sync::atomic::AtomicU32::new(0)),
            connecting: false,
            woke_tunnel: false,
            last_twins: None,
            last_tick: Instant::now(),
            rescan_at: None,
            retry_ble_at: None,
            pc_asleep: false,
            radio: None,
            pc_bluetooth: None,
            no_adapter: false,
            paired_in_windows: None,
            media: Default::default(),
            media_received: Instant::now(),
            picture_parts: Default::default(),
            volume_moved: None,
            art: Default::default(),
            phone_status: Default::default(),
            session_ping_at: Instant::now(),
            session_ping_misses: 0,
            usb_busy: false,
            phone_bluetooth_off: false,
            error: None,
            icons_requested: BTreeSet::new(),
            update_state: updater::State::Idle,
            update_control: std::sync::Arc::new(std::sync::atomic::AtomicU8::new(0)),
            update_manual: false,
            update_swap: None,
            notified_issues: BTreeSet::new(),
            started_at: Instant::now(),
            icons_changed: false,
        }
    }

    fn log(&mut self, source: &str, text: &str) {
        crate::log::line(source, text);
    }

    // MARK: - State → UI

    fn refresh(&self) {
        self.sync_clipboard.set(self.settings.sync_clipboard);
        self.phone_window.global::<FilesState>().set_save_to(self.download_dir().file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default().into());
        self.refresh_panel();

        // Settings window mirrors the model.
        let st = self.settings_window.global::<SettingsState>();
        st.set_launch_at_login(self.settings.launch_at_login);
        st.set_use_bluetooth(self.settings.use_bluetooth);
        st.set_mirror_notifications(self.settings.mirror_notifications);
        st.set_sync_clipboard(self.settings.sync_clipboard);
        st.set_keep_ready(self.settings.keep_ready);
        st.set_max_size_index(match self.settings.max_size { 720 => 0, 1024 => 1, 1280 => 2, 1600 => 3, _ => 4 });
        st.set_bitrate_index(BITRATES.iter().position(|b| *b >= self.settings.bitrate_mbps).unwrap_or(BITRATES.len() - 1) as i32);
        st.set_turn_screen_off(self.settings.turn_screen_off);
        st.set_mute_phone(self.settings.mute_phone);
        st.set_sync_dismiss(self.settings.sync_dismiss);
        st.set_paired(self.creds.is_paired());
        st.set_tray(tray::available());
        let on_off = |key: &str| match self.phone_status.get(key).map(String::as_str) {
            Some("1") => "On",
            Some(_) => "Off",
            None => "–",
        };
        st.set_codes_shared(on_off("codes").into());
        st.set_phone_has_13(self.phone_status.get("sdk").and_then(|v| v.parse::<u32>().ok()).is_some_and(|sdk| sdk >= 33));
        st.set_apps_while_locked(on_off("applock").into());
        for st in [&st, &self.setup_window.global::<SettingsState>()] {
            st.set_usb_busy(self.usb_busy);
            st.set_usb_failed(matches!(&self.error, Some((_, _, true))));
        }
        let (fine, how) = self.link_in_words();
        let setup = self.setup_window.global::<SettingsState>();
        setup.set_link_fine(fine);
        setup.set_link_note(how.into());
        self.refresh_maintenance();
    }

    /// The setup window's last step: whether the link is there (or not wanted),
    /// and otherwise what it's waiting for.
    fn link_in_words(&self) -> (bool, &'static str) {
        if self.linked { (true, "Linked") }
        else if !self.settings.use_bluetooth { (true, "Switched off in Settings") }
        else if self.no_adapter { (false, "This PC has no Bluetooth. Turn on Anywhere on the phone instead") }
        else if self.pc_bluetooth == Some(false) { (false, "Turn on Bluetooth on this PC") }
        else if !self.creds.is_paired() { (false, "For notifications and the clipboard") }
        else if self.phone_bluetooth_off { (false, "Turn on Bluetooth on the phone") }
        else { (false, "Looking for the phone. Is its Bluetooth on?") }
    }

    /// What Set Up Over USB is doing, in the setup window.
    fn set_usb_status(&self, text: &str) {
        self.setup_window.global::<SettingsState>().set_usb_status(text.into());
    }

    fn set_pair_note(&self, text: &str) {
        self.settings_window.global::<SettingsState>().set_pair_note(text.into());
        self.setup_window.global::<SettingsState>().set_pair_note(text.into());
    }

    /// The Settings window's switches → the model, saved and applied.
    fn settings_changed(&mut self) {
        let st = self.settings_window.global::<SettingsState>();
        let before = self.settings.clone();
        self.settings.launch_at_login = st.get_launch_at_login();
        self.settings.use_bluetooth = st.get_use_bluetooth();
        self.settings.mirror_notifications = st.get_mirror_notifications();
        if self.settings.sync_clipboard != st.get_sync_clipboard() {
            if let Some(b) = self.ble.as_ref().filter(|_| self.linked) {
                let _ = b.send_command(if st.get_sync_clipboard() { "pictures on" } else { "pictures off" });
            }
        }
        self.settings.sync_clipboard = st.get_sync_clipboard();
        self.settings.max_size = [720, 1024, 1280, 1600, 0][st.get_max_size_index().clamp(0, 4) as usize];
        self.settings.bitrate_mbps = BITRATES[st.get_bitrate_index().clamp(0, BITRATES.len() as i32 - 1) as usize];
        self.settings.turn_screen_off = st.get_turn_screen_off();
        self.settings.mute_phone = st.get_mute_phone();
        self.settings.sync_dismiss = st.get_sync_dismiss();
        let keep = st.get_keep_ready();
        if keep != self.settings.keep_ready {
            self.settings.keep_ready = keep;
            self.settings.keep_ready_changed_at = chrono::Utc::now().timestamp_millis();
            if let Some(b) = &self.ble {
                let _ = b.send_command(&format!("keep {} at={}", if keep { "on" } else { "off" }, self.settings.keep_ready_changed_at));
            }
        }
        #[cfg(windows)]
        if packaged::is() && self.settings.launch_at_login != before.launch_at_login {
            let on = packaged::set_launch_at_login(self.settings.launch_at_login);
            if self.settings.launch_at_login && !on {
                // Switched off in Windows' own list, where only you can undo it.
                notify::show("Bridge", "Bridge is switched off in Windows' startup list", "Switch it on there. The list just opened.");
                packaged::open_startup_settings();
                st.set_launch_at_login(false);
            }
            self.settings.launch_at_login = on;
        }
        if self.settings != before {
            self.settings.save();
            if before.use_bluetooth != self.settings.use_bluetooth {
                if self.settings.use_bluetooth {
                    self.start_bluetooth();
                } else if let Some(mut b) = self.ble.take() {
                    b.stop();
                    self.linked = false;
                }
            }
            self.refresh();
        }
    }

    /// "keep ready" from the phone's status: the side that changed it more
    /// recently wins, so neither device silently overwrites the other.
    fn reconcile_keep_ready(&mut self, phone_value: bool, phone_changed_at: i64) {
        if phone_changed_at >= self.settings.keep_ready_changed_at {
            if phone_value != self.settings.keep_ready {
                self.settings.keep_ready = phone_value;
                self.settings.keep_ready_changed_at = phone_changed_at;
                self.settings.save();
                self.log("", &format!("took \"keep ready\" = {phone_value} from the phone (changed there more recently)"));
            }
        } else if phone_value != self.settings.keep_ready {
            if let Some(b) = &self.ble {
                let _ = b.send_command(&format!("keep {} at={}", if self.settings.keep_ready { "on" } else { "off" }, self.settings.keep_ready_changed_at));
            }
        }
    }

    // MARK: - Pairing and Bluetooth

    fn start_bluetooth(&mut self) {
        // Asleep: stay off the air until the PC wakes (see power.rs).
        if self.pc_asleep {
            return;
        }
        if !self.creds.is_paired() || !self.settings.use_bluetooth {
            self.refresh();
            return;
        }
        let mut link = ble::Ble::new(&self.creds.secret, self.events_tx.clone());
        match link.start() {
            Ok(()) => {
                self.ble = Some(link);
                self.retry_ble_at = None;
            }
            Err(e) => {
                if self.pc_bluetooth == Some(false) {
                    // Off: the radio watcher starts the link when it's switched on.
                    self.log("bluetooth", "Bluetooth is off on this PC; waiting for it to be turned on");
                } else {
                    // At login the radio can take a while to come up (0x800710DF,
                    // "the device is not ready"); don't give up on it.
                    self.log("bluetooth", &format!("couldn't start: {e:#}; trying again in 10 s"));
                    self.retry_ble_at = Some(Instant::now() + Duration::from_secs(10));
                }
            }
        }
        self.refresh();
    }

    /// Paste Ticket, in Settings and in the setup window.
    fn pair_from_clipboard(&mut self) {
        let text = arboard::Clipboard::new().ok().and_then(|mut c| c.get_text().ok()).unwrap_or_default();
        match store::Credentials::parse(&text) {
            Some(creds) => {
                if self.adopt(creds, "with a ticket") {
                    self.set_pair_note("Paired");
                    let st = self.setup_window.global::<SettingsState>();
                    st.set_usb_note("Mirroring needs the cable once, if you haven't set this phone up before.".into());
                    st.set_by_ticket(true);
                    st.set_usb_done(true);
                }
            }
            None => {
                self.log("", "the clipboard doesn't hold a Bridge ticket (expected \"endpoint… <secret>\")");
                self.set_pair_note("That isn't a ticket. Copy it in Bridge on the phone, then try again.");
            }
        }
    }

    /// The setup window, from the start.
    fn open_setup(&mut self) {
        self.reset_setup();
        show(&self.setup_window);
    }

    /// "Report a problem". What you were writing is still there.
    fn open_report(&self) {
        let w = &self.report_window;
        if w.get_sent() {
            w.set_message("".into());
        }
        w.set_sent(false);
        w.set_problem("".into());
        w.set_facts(report::facts(&system_name(), &self.phone_status).into());
        show(w);
    }

    fn send_report(&self) {
        let w = &self.report_window;
        w.set_sending(true);
        w.set_problem("".into());
        let (message, contact, facts, with_log) = (w.get_message(), w.get_contact(), w.get_facts(), w.get_with_log());
        let events = self.events_tx.clone();
        std::thread::spawn(move || {
            let _ = events.send(Event::ReportSent(report::send(message.trim(), contact.trim(), &facts, with_log)));
        });
    }

    /// The setup window from the start, unless it's in the middle of something.
    fn reset_setup(&mut self) {
        if !self.usb_busy {
            if matches!(self.error, Some((_, _, true))) {
                self.error = None;
            }
            let st = self.setup_window.global::<SettingsState>();
            st.set_usb_failed(false);
            st.set_usb_done(false);
            st.set_usb_step(0);
            st.set_phone_ready(false);
            st.set_usb_note("".into());
            st.set_usb_status("".into());
            st.set_pair_note("".into());
        }
    }

    fn unpair(&mut self) {
        self.disconnect();
        let _ = store::clear();
        ble::Ble::unpair_all();
        self.creds = store::Credentials::default();
        if let Some(b) = self.ble.as_mut() {
            b.stop();
        }
        self.ble = None;
        self.linked = false;
        self.phone_status.clear();
        self.picture.forget();
        self.set_pair_note("");
        self.log("", "unpaired");
        self.refresh();
    }

    fn set_up_over_usb(&mut self) {
        if self.usb_busy || self.mirroring || self.connecting {
            return;
        }
        self.usb_busy = true;
        self.error = None;
        self.set_usb_status("Looking for your phone…");
        self.log("usb", "Set Up Over USB");
        usb::set_up(self.events_tx.clone());
        self.refresh();
    }

    /// New credentials, from USB or a pasted ticket: store them and relink.
    fn adopt(&mut self, creds: store::Credentials, how: &str) -> bool {
        if let Err(e) = store::save(&creds) {
            self.log("", &format!("couldn't save credentials: {e:#}"));
            return false;
        }
        let same = creds.ticket == self.creds.ticket && creds.secret == self.creds.secret;
        self.creds = creds;
        self.error = None;
        self.log("", &format!("paired {how}{}", if same { " (same ticket as before)" } else { "" }));
        if same && self.linked {
            return true; // nothing to relink. Not linked: start afresh, that's why you're here
        }
        if let Some(b) = self.ble.as_mut() {
            b.stop();
        }
        self.ble = None;
        self.linked = false;
        self.start_bluetooth();
        true
    }

    // MARK: - Codes

    fn open_codes(&mut self) {
        self.show_phone(2);
        if self.codes.load != codes::Load::Ready || self.codes.is_stale() {
            self.request_codes();
        }
        self.codes.render();
    }

    /// Asks the phone for Authenticator's codes: over Bluetooth when linked,
    /// else over the tunnel while it's up.
    fn request_codes(&mut self) {
        if matches!(self.codes.load, codes::Load::Loading(_)) {
            return;
        }
        if !self.codes.sharing {
            self.codes.load = codes::Load::Failed("off".into());
            return;
        }
        match &self.ble {
            Some(b) if self.linked => {
                let _ = b.send_command("codes");
            }
            _ if self.tunnel.is_some() => {
                let (secret, tx) = (self.creds.secret.clone(), self.events_tx.clone());
                std::thread::spawn(move || {
                    let text = match tunnel::control(&secret, "CODES", Duration::from_secs(30)) {
                        Ok(reply) => reply.strip_prefix("OK ").map(|r| r.replace('\u{1e}', "\n")).unwrap_or_else(|| "err failed".into()),
                        Err(_) => "err timeout".into(),
                    };
                    let _ = tx.send(Event::Codes(text));
                });
            }
            _ => {
                self.codes.load = codes::Load::Failed("unreachable".into());
                return;
            }
        }
        self.codes.load = codes::Load::Loading(Instant::now());
    }

    /// Puts a code on the clipboard (not sent back to the phone), and takes
    /// it off again after a minute if nothing else was copied since.
    fn copy_code(&mut self, code: &str) {
        let code: String = code.chars().filter(|c| !c.is_whitespace()).collect();
        self.clipboard.set(&code);
        self.codes.mark_copied(&code);
        self.render_code_card();
        if self.codes.visible() {
            self.codes.render();
        }
    }

    fn render_code_card(&self) {
        let ui = self.window.global::<AppState>();
        match self.codes.latest() {
            Some(c) => {
                ui.set_code_visible(true);
                ui.set_code_from(c.from.clone().into());
                ui.set_code_text(codes::spaced(&c.code).into());
                ui.set_code_mail(c.app.to_lowercase().contains("mail"));
                ui.set_code_copied(self.codes.copied_code() == Some(c.code.as_str()));
            }
            None => ui.set_code_visible(false),
        }
    }

    /// Once a second: countdowns, expiry, the next set of codes, and the
    /// clipboard clean-up.
    fn codes_tick(&mut self) {
        if !self.codes.due() {
            return;
        }
        if let Some((code, at)) = self.codes.clear_at.clone() {
            if Instant::now() >= at {
                self.codes.clear_at = None;
                if let Ok(mut c) = arboard::Clipboard::new() {
                    if c.get_text().ok().as_deref() == Some(code.as_str()) {
                        let _ = c.clear();
                    }
                }
            }
        }
        if self.codes.visible() {
            if self.codes.load == codes::Load::Ready && self.codes.is_stale() {
                self.request_codes();
            }
            self.codes.render();
        }
        self.render_code_card();
    }

    // MARK: - Phone files

    fn open_files(&mut self) {
        let fw = self.phone_window.global::<FilesState>();
        fw.set_sort_key(self.settings.files_sort);
        fw.set_sort_desc(self.settings.files_sort_desc);
        fw.set_folders_first(self.settings.files_folders_first);
        self.show_phone(1);
        let path = self.files_path.clone();
        self.list_files(&path);
    }

    fn list_files(&mut self, path: &str) {
        let fw = self.phone_window.global::<FilesState>();
        if !self.mirroring && !self.files_session {
            // No session: bring the tunnel and helper up just for files (no
            // video), and list once they're there. See connect_with().
            fw.set_crumbs(std::rc::Rc::new(slint::VecModel::from(vec![slint::SharedString::from("Phone")])).into());
            if self.connecting {
                fw.set_status("Connecting to the phone…".into());
            } else if !self.creds.is_paired() {
                fw.set_status("Pair your phone first.".into());
            } else {
                fw.set_status("Connecting to the phone…".into());
                self.files_path = path.to_string();
                self.connect_with(true);
            }
            return;
        }
        fw.set_loading(true);
        fw.set_status("Loading…".into());
        let (secret, tx, path) = (self.creds.secret.clone(), self.events_tx.clone(), path.to_string());
        std::thread::spawn(move || {
            let _ = tx.send(Event::FilesListed(files::list(&secret, &path).map_err(|e| format!("{e:#}"))));
        });
    }

    fn files_open(&mut self, index: usize) {
        // `index` is a row as shown, which the search box may have narrowed.
        let source = self.files_results.as_ref().unwrap_or(&self.files_entries);
        let Some(entry) = self.files_shown.get(index).and_then(|&i| source.get(i)).cloned() else { return };
        let full = self.entry_path(&entry);
        if entry.dir {
            self.list_files(&full);
        } else {
            self.fetch(vec![files::Wanted { path: full, dir: false, size: entry.size, modified_ms: entry.modified_ms }]);
        }
    }

    /// Where files from the phone land.
    fn download_dir(&self) -> std::path::PathBuf {
        if self.settings.download_dir.is_empty() { files::downloads_dir() } else { self.settings.download_dir.clone().into() }
    }

    /// Copies files and folders off the phone, after whatever is moving already.
    fn fetch(&mut self, wanted: Vec<files::Wanted>) {
        self.phone_window.global::<FilesState>().set_status("Downloading…".into());
        let (secret, tx, lock, into) = (self.creds.secret.clone(), self.events_tx.clone(), self.transfer_lock.clone(), self.download_dir());
        let job = files::new_job();
        std::thread::spawn(move || {
            let _guard = lock.lock();
            let result = files::fetch_all(&secret, job, &wanted, &into, &mut |label, done, total| {
                let _ = tx.send(phone_windows::progress(&format!("Downloading {label}"), done, total));
            });
            let _ = tx.send(Event::FileDone(result.map_err(|e| format!("{e:#}"))));
        });
    }

    /// The path of an entry on the phone. (A search result's name is its path
    /// below where the search started.)
    fn entry_path(&self, e: &files::Entry) -> String {
        let base = if self.files_results.is_some() { &self.files_search_root } else { &self.files_path };
        format!("{}/{}", base.trim_end_matches('/'), e.name)
    }

    fn files_source(&self) -> &Vec<files::Entry> {
        self.files_results.as_ref().unwrap_or(&self.files_entries)
    }

    /// A row's box was ticked or cleared.
    fn files_pick(&mut self, row: usize) {
        use slint::Model;
        let Some(&i) = self.files_shown.get(row) else { return };
        if !self.files_picked.remove(&i) {
            self.files_picked.insert(i);
        }
        if let Some(mut e) = self.files_rows.row_data(row) {
            e.picked = self.files_picked.contains(&i);
            self.files_rows.set_row_data(row, e);
        }
        self.phone_window.global::<FilesState>().set_picked(self.files_picked.len() as i32);
    }

    /// All of the rows on show, or none.
    fn files_pick_all(&mut self, all: bool) {
        self.files_picked = if all { self.files_shown.iter().copied().collect() } else { BTreeSet::new() };
        self.render_files();
    }

    fn files_fetch_picked(&mut self) {
        let source = self.files_source();
        let wanted: Vec<files::Wanted> = self
            .files_shown
            .iter()
            .filter(|i| self.files_picked.contains(i))
            .filter_map(|&i| source.get(i))
            .map(|e| files::Wanted { path: self.entry_path(e), dir: e.dir, size: e.size, modified_ms: e.modified_ms })
            .collect();
        if !wanted.is_empty() {
            self.fetch(wanted);
            self.files_pick_all(false);
        }
    }

    /// Previews for the rows on screen that don't have one yet.
    fn ask_previews(&mut self) {
        let fw = self.phone_window.global::<FilesState>();
        if !(self.mirroring || self.files_session) || self.reconnecting || !self.page_open(1) || fw.get_loading() {
            return;
        }
        let first = fw.get_first_row().max(0) as usize;
        let count = fw.get_rows_on_screen().clamp(0, 60) as usize + 2;
        let wanted: Vec<String> = self
            .files_shown
            .iter()
            .skip(first)
            .take(count)
            .filter_map(|&i| self.files_source().get(i))
            .filter(|e| !e.dir && files::has_preview(&e.name))
            .map(|e| self.entry_path(e))
            .filter(|p| !self.files_previews.contains_key(p))
            .collect();
        for path in wanted {
            let asker = self.previews.get_or_insert_with(|| {
                let (tx, rx) = mpsc::channel();
                let (secret, events) = (self.creds.secret.clone(), self.events_tx.clone());
                std::thread::spawn(move || files::previews(&secret, rx, events));
                tx
            });
            if asker.send(path.clone()).is_err() {
                self.previews = None; // its stream went; a new one next time
                return;
            }
            self.files_previews.insert(path, None);
        }
    }

    fn preview_ready(&mut self, path: String, picture: Option<event::Picture>) {
        use slint::Model;
        let Some(p) = picture else { return };
        let image = slint::Image::from_rgba8(slint::SharedPixelBuffer::clone_from_slice(&p.rgba, p.width, p.height));
        let row = self.files_shown.iter().position(|&i| self.files_source().get(i).is_some_and(|e| self.entry_path(e) == path));
        if let Some(mut e) = row.and_then(|r| self.files_rows.row_data(r)) {
            e.thumb = image.clone();
            e.has_thumb = true;
            self.files_rows.set_row_data(row.unwrap(), e);
        }
        self.files_previews.insert(path, Some(image));
    }

    fn files_up(&mut self) {
        if let Some((parent, _)) = self.files_path.rsplit_once('/') {
            if !parent.is_empty() {
                let parent = parent.to_string();
                self.list_files(&parent);
            }
        }
    }

    fn show_listing(&mut self, resolved: String, entries: Vec<files::Entry>) {
        const ROOT: &str = "/storage/emulated/0";
        let fw = self.phone_window.global::<FilesState>();
        fw.set_loading(false);
        let crumbs: Vec<slint::SharedString> = match resolved.strip_prefix(ROOT) {
            Some(rest) => std::iter::once("Phone".to_string())
                .chain(rest.split('/').filter(|p| !p.is_empty()).map(String::from))
                .map(Into::into)
                .collect(),
            None => vec![resolved.clone().into()],
        };
        fw.set_crumbs(std::rc::Rc::new(slint::VecModel::from(crumbs)).into());
        fw.set_at_top(resolved == ROOT);
        fw.set_filter("".into());
        fw.set_scope(0);
        self.files_filter.clear();
        self.files_results = None;
        self.files_path = resolved;
        self.files_entries = entries;
        self.files_picked.clear();
        if self.files_previews.len() > 2_000 {
            self.files_previews.clear();
        }
        self.render_files();
    }

    /// The listing (or the whole-phone search results), narrowed by the
    /// search box and sorted the way the window says.
    fn render_files(&mut self) {
        let needle = self.files_filter.to_lowercase();
        let searching_phone = self.files_results.is_some();
        let source = self.files_results.as_ref().unwrap_or(&self.files_entries);
        let leaf = |e: &files::Entry| e.name.rsplit('/').next().unwrap_or(&e.name).to_string();
        let mut shown: Vec<usize> = (0..source.len())
            .filter(|&i| searching_phone || needle.is_empty() || source[i].name.to_lowercase().contains(&needle))
            .collect();
        let (key, desc, folders_first) = (self.settings.files_sort, self.settings.files_sort_desc, self.settings.files_folders_first);
        // The keys once per file, not once per comparison: a camera folder has thousands.
        let keys: Vec<(String, String)> = source
            .iter()
            .map(|e| {
                let name = leaf(e).to_lowercase();
                let ext = if key == 3 { name.rsplit_once('.').map(|(_, x)| x.to_string()).unwrap_or_default() } else { String::new() };
                (name, ext)
            })
            .collect();
        shown.sort_unstable_by(|&i, &j| {
            let (a, b) = (&source[i], &source[j]);
            if folders_first && a.dir != b.dir {
                return b.dir.cmp(&a.dir);
            }
            let order = match key {
                1 => a.modified_ms.cmp(&b.modified_ms),
                2 => a.size.cmp(&b.size),
                3 => keys[i].1.cmp(&keys[j].1),
                _ => std::cmp::Ordering::Equal,
            }
            .then_with(|| keys[i].0.cmp(&keys[j].0));
            if desc { order.reverse() } else { order }
        });
        let rows: Vec<FileEntry> = shown
            .iter()
            .map(|&i| {
                let e = &source[i];
                let when = chrono::DateTime::from_timestamp_millis(e.modified_ms)
                    .map(|d| d.with_timezone(&chrono::Local).format("%-d %b %Y, %H:%M").to_string())
                    .unwrap_or_default();
                let folder = if searching_phone {
                    e.name.rsplit_once('/').map(|(d, _)| d.replace('/', " › ")).unwrap_or_else(|| "Phone".into())
                } else {
                    String::new()
                };
                let size = if e.dir { String::new() } else { files::human_size(e.size) };
                let thumb = self.files_previews.get(&self.entry_path(e)).cloned().flatten();
                FileEntry { name: leaf(e).into(), folder: folder.into(), date: when.into(), size: size.into(), is_dir: e.dir, picked: self.files_picked.contains(&i), has_thumb: thumb.is_some(), thumb: thumb.unwrap_or_default() }
            })
            .collect();
        let total = source.len();
        self.files_shown = shown;
        let fw = self.phone_window.global::<FilesState>();
        self.files_rows = Rc::new(slint::VecModel::from(rows));
        fw.set_entries(self.files_rows.clone().into());
        fw.set_picked(self.files_picked.len() as i32);
        fw.set_status(if searching_phone {
            if total == 0 { "Nothing on the phone matches".into() } else { format!("{total}{} found on the phone", if total >= 500 { "+" } else { "" }).into() }
        } else if total == 0 {
            "Nothing in this folder. Drop files here to send them.".into()
        } else if needle.is_empty() {
            format!("{total} item{}. Drop files here to send them.", if total == 1 { "" } else { "s" }).into()
        } else {
            format!("{} of {total} match", self.files_shown.len()).into()
        });
    }

    /// Whole-phone search for the words in the search box.
    fn search_files(&mut self) {
        let words = self.files_filter.trim().to_string();
        if self.phone_window.global::<FilesState>().get_scope() != 1 || words.is_empty() {
            self.files_results = None;
            self.render_files();
            return;
        }
        if !self.mirroring && !self.files_session {
            self.phone_window.global::<FilesState>().set_status("Not connected yet: wait for the folder to load, then search again.".into());
            return;
        }
        self.phone_window.global::<FilesState>().set_searching(true);
        self.phone_window.global::<FilesState>().set_status("Searching the phone…".into());
        let (secret, tx) = (self.creds.secret.clone(), self.events_tx.clone());
        std::thread::spawn(move || {
            let _ = tx.send(Event::FilesFound(files::find(&secret, "", &words).map_err(|e| format!("{e:#}"))));
        });
    }

    /// A step of the path was clicked: 0 is the top.
    fn files_crumb(&mut self, index: usize) {
        const ROOT: &str = "/storage/emulated/0";
        let rest: Vec<&str> = self.files_path.strip_prefix(ROOT).unwrap_or("").split('/').filter(|p| !p.is_empty()).collect();
        let target = format!("{ROOT}{}", rest.iter().take(index).map(|p| format!("/{p}")).collect::<String>());
        self.list_files(&target);
    }

    /// A progress bar on the files window and, while mirroring, over the
    /// bottom of the phone window, like Blip's.
    fn show_transfer(&mut self, text: &str, frac: f32) {
        self.phone_window.global::<FilesState>().set_status(text.into());
        self.phone_window.global::<FilesState>().set_progress(frac);
        if let Some(w) = self.main_view().map(|v| &v.window) {
            w.set_transfer_text(text.into());
            w.set_transfer_progress(frac);
            w.set_transfer_visible(true);
        }
    }

    /// The result stays on the bar for a few seconds, then the bar goes.
    fn end_transfer(&mut self, text: String) {
        self.phone_window.global::<FilesState>().set_progress(-1.0);
        if let Some(w) = self.main_view().map(|v| &v.window) {
            w.set_transfer_text(text.into());
            w.set_transfer_progress(1.0);
            let weak = w.as_weak();
            Timer::single_shot(Duration::from_secs(3), move || {
                if let Some(w) = weak.upgrade() {
                    w.set_transfer_visible(false);
                }
            });
        }
    }

    /// Now Playing → the card. Called when the phone sends something and on
    /// every tick: the phone only sends the position when it changes, so the
    /// clock runs here between updates.
    fn show_media(&self) {
        let ui = self.window.global::<AppState>();
        let m = &self.media;
        let visible = self.linked && !m.is_empty() && m.get("state").map(String::as_str) != Some("none");
        ui.set_media_visible(visible);
        if !visible {
            return;
        }
        let playing = m.get("state").map(String::as_str) == Some("playing");
        let dur = m.get("dur").and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0);
        let pos = m.get("pos").and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0);
        let now = pos + if playing { self.media_received.elapsed().as_secs_f64() * 1000.0 } else { 0.0 };
        let now = if dur > 0.0 { now.min(dur) } else { now };
        ui.set_media_title(m.get("title").cloned().unwrap_or_default().into());
        ui.set_media_artist(m.get("artist").cloned().unwrap_or_default().into());
        ui.set_media_app(m.get("app").cloned().unwrap_or_default().into());
        ui.set_media_playing(playing);
        ui.set_media_position(if dur > 0.0 { (now / dur) as f32 } else { 0.0 });
        ui.set_media_elapsed(if dur > 0.0 { clock(now).into() } else { "".into() });
        ui.set_media_length(if dur > 0.0 { clock(dur).into() } else { "".into() });
        match m.get("art").and_then(|k| self.art.get(k)) {
            Some((cover, glow, color)) => {
                ui.set_media_color(*color);
                ui.set_media_art(cover.clone());
                ui.set_media_glow(glow.clone());
                ui.set_media_has_art(true);
            }
            None => {
                ui.set_media_has_art(false);
                ui.set_media_color(picture::PLAIN);
            }
        }
        let step = |k| m.get(k).and_then(|v| v.parse::<f32>().ok());
        ui.set_media_volume(match (step("vol"), step("volmax")) {
            (Some(v), Some(max)) if max > 0.0 => (v / max).clamp(0.0, 1.0),
            _ => -1.0,
        });
    }

    // MARK: - Tunnel and mirroring

    /// Whether the phone's app is 0.4.0 or later (it reports this since then).
    fn knows_modes(&self) -> bool {
        self.phone_status.contains_key("applock")
    }

    fn anywhere(&self) -> bool {
        if self.knows_modes() { self.phone_status.get("mode").map(String::as_str) == Some("anywhere") } else { self.phone_tunnel_on }
    }

    /// A picture was copied here. With a phone or app window open it goes when it's
    /// pasted there, full size; otherwise now, small, over Bluetooth.
    fn offer_picture(&self) {
        #[cfg(windows)]
        if self.linked && self.any_session().is_none() && self.phone_status.get("pics").is_some_and(|v| v == "1") {
            let tx = self.events_tx.clone();
            std::thread::spawn(move || {
                if let Ok((mime, bytes)) = clipboard::light_picture() {
                    let _ = tx.send(Event::PictureReady(mime, bytes));
                }
            });
        }
    }

    /// The panel's switch: the mode itself, as if chosen on the phone.
    fn set_anywhere(&mut self, on: bool) {
        let Some(b) = self.ble.as_ref().filter(|_| self.linked) else { return };
        if self.knows_modes() {
            let mode = if on { "anywhere" } else { "nearby" };
            let _ = b.send_command(&format!("mode {mode}"));
            self.phone_status.insert("mode".into(), mode.into()); // the phone's next status confirms it
        } else {
            // An older phone app only knows its tunnel.
            let _ = b.send_command(if on { "tunnel on" } else { "tunnel off" });
            self.phone_tunnel_on = on;
        }
        self.log("phone", &format!("asked the phone to switch to {}", if on { "Anywhere" } else { "Nearby" }));
        self.refresh();
    }

    /// Pause for Banking, or the end of it.
    fn toggle_pause(&mut self) {
        let Some(b) = self.ble.as_ref().filter(|_| self.linked) else { return };
        let pause = !self.phone_paused;
        if !pause && !self.knows_modes() {
            return; // an older phone app only resumes by itself
        }
        let _ = b.send_command(if !pause { "resume" } else if self.knows_modes() { "pause" } else { "pause 15" });
        self.phone_paused = pause;
        self.log("phone", if pause { "asked the phone to pause USB debugging" } else { "asked the phone to resume" });
        self.refresh();
    }

    fn wake_phone_tunnel(&mut self) {
        if self.woke_tunnel {
            return;
        }
        if let Some(b) = &self.ble {
            if b.send_command("tunnel on").is_ok() {
                self.woke_tunnel = true;
                self.log("bluetooth", "waking the phone's tunnel");
            }
        }
    }

    // MARK: - Events

    fn poll(&mut self) {
        while let Ok(event) = self.events.try_recv() {
            self.handle(event);
        }
        if std::mem::take(&mut self.icons_changed) && self.page_open(0) {
            self.render_apps();
        }
        self.show_media(); // the Now Playing clock
        self.show_clock();
        self.codes_tick();
        self.watch_session();
        self.poll_sessions();
        self.ask_previews();
        if self.settings.sync_clipboard && (self.linked || self.any_session().is_some()) {
            if let Some(text) = self.clipboard.poll() {
                if self.last_synced.as_deref() == Some(text.as_str()) {
                    // our own write coming back
                } else if let Some(sess) = self.any_session() {
                    // In a session the clipboard rides scrcpy's control socket: free.
                    self.last_synced = Some(text.clone());
                    sess.send(&scrcpy::clipboard(&text, false));
                    self.log("clipboard", "sent to the phone (session)");
                } else if let Some(b) = &self.ble {
                    match b.send(Kind::Clipboard, &text) {
                        Ok(()) => self.log("clipboard", "sent to the phone"),
                        Err(e) => self.log("clipboard", &format!("couldn't send: {e:#}")),
                    }
                }
            }
        }
        if std::mem::take(&mut self.clipboard.picture_copied) {
            self.offer_picture();
        }
        if let Some(at) = self.retry_ble_at {
            if Instant::now() >= at && self.ble.is_none() {
                self.retry_ble_at = None;
                self.start_bluetooth();
            }
        }
        if let Some(at) = self.rescan_at {
            if Instant::now() >= at {
                self.rescan_at = None;
                if let Some(b) = self.ble.as_mut() {
                    if !b.is_linked() {
                        if let Err(e) = b.start() {
                            self.log("bluetooth", &format!("rescan failed: {e:#}"));
                        }
                    }
                }
            }
        }
        if self.last_tick.elapsed() > Duration::from_secs(5) {
            self.last_tick = Instant::now();
            if let Some(b) = self.ble.as_mut() {
                b.tick();
            }
            self.maybe_check_updates();
            if self.has_apps() && power::locked() {
                self.close_app_windows("this PC was locked");
            }
            if self.linked {
                self.report_twins(false);
            }
            if let Some(t) = self.tunnel.as_mut() {
                if !t.is_running() {
                    self.log("tunnel", "dumbpipe exited");
                    self.tunnel = None;
                    if self.connecting {
                        self.disconnect();
                        self.fail("the tunnel dropped".into());
                    } else {
                        // With a session this looks for the phone again; without
                        // one (or while already looking) there's nothing to do.
                        self.connection_lost("the tunnel stopped");
                    }
                }
            }
        }
    }

    fn handle(&mut self, event: Event) {
        match event {
            Event::Searching => {
                self.linked = false;
                self.searching = true;
                self.log("bluetooth", "looking for the phone");
            }
            Event::Linked => {
                self.linked = true;
                self.searching = false;
                self.paired_in_windows = None;   // linked, so whatever it was, it's fine now
                self.icons_requested.clear();
                self.log("bluetooth", "linked to the phone");
                self.report_twins(true);
                if let Some(b) = &self.ble {
                    // Who we are, for the phone's Computers list and chips.
                    let _ = b.send_command(&format!("hello {PLATFORM} {}", computer_name()));
                    let _ = b.send_command("status");
                    let _ = b.send_command(if self.settings.sync_clipboard { "pictures on" } else { "pictures off" });
                }
            }
            Event::Dropped(why) => {
                self.linked = false;
                self.last_twins = None;
                self.log("bluetooth", &format!("dropped ({why})"));
                self.rescan_at = Some(Instant::now() + Duration::from_secs(3));
            }
            Event::Notification(n) => {
                if self.settings.mirror_notifications {
                    self.log("notify", &format!("{}: {}", n.app, n.title));
                    // First notification from an app: ask the phone for its
                    // icon (96 px PNG over Bluetooth, cached for good). This
                    // toast goes out without it; the next one has it.
                    if !n.package.is_empty() && !notify::icon_path(&n.package).exists() && self.icons_requested.insert(n.package.clone()) {
                        if let Some(b) = &self.ble {
                            let _ = b.send_command(&format!("icon {}", n.package));
                        }
                    }
                    if !n.code.is_empty() {
                        self.codes.add_recent(&n.code, &n.code_from, &n.app);
                        self.render_code_card();
                        if self.codes.visible() {
                            self.codes.render();
                        }
                    }
                    notify::show_phone(&n, self.events_tx.clone());
                }
            }
            Event::Codes(text) => {
                self.codes.receive(&text);
                if let codes::Load::Failed(why) = &self.codes.load {
                    self.log("codes", &format!("couldn't read Authenticator: {why}"));
                }
                self.codes.render();
            }
            Event::ToastCopy(code) => self.copy_code(&code),
            Event::NotificationRemoved(id) => {
                if self.settings.sync_dismiss {
                    notify::remove(id);
                }
            }
            Event::ToastReply { id, text } => {
                // One line: the phone reads the rest of the line as the reply.
                let text = text.replace(['\r', '\n'], " ");
                match &self.ble {
                    Some(b) if self.linked => {
                        let _ = b.send_command(&format!("reply {id} {text}"));
                        self.log("notify", "reply sent to the phone");
                    }
                    _ => {
                        self.log("notify", "couldn't reply: the phone isn't linked over Bluetooth");
                        notify::show("Bridge", "Reply not sent", "The phone isn't linked over Bluetooth right now.");
                    }
                }
            }
            Event::ToastDismissed(id) => {
                if !self.settings.sync_dismiss {
                    return;
                }
                if let Some(b) = &self.ble {
                    let _ = b.send_command(&format!("dismiss {id}"));
                }
            }
            Event::Media(mut fields) => {
                if self.volume_moved.is_some_and(|t| t.elapsed() < Duration::from_secs(1)) && fields.contains_key("vol") {
                    if let Some(mine) = self.media.get("vol") {
                        fields.insert("vol".into(), mine.clone());
                    }
                }
                self.media = fields;
                self.media_received = Instant::now();
                self.show_media();
            }
            Event::Art { key, jpeg } => {
                match image::load_from_memory(&jpeg) {
                    Ok(img) => {
                        let rgba = img.into_rgba8();
                        let (w, h) = rgba.dimensions();
                        let glow = picture::glow(&rgba);
                        let color = picture::color(&rgba);
                        let buf = slint::SharedPixelBuffer::<slint::Rgba8Pixel>::clone_from_slice(rgba.as_raw(), w, h);
                        if self.art.len() > 30 {
                            // Keep the current cover; drop the rest.
                            let keep = self.media.get("art").cloned().unwrap_or_default();
                            self.art.retain(|k, _| *k == keep);
                        }
                        // A late cover for the song on screen comes by itself; attach it.
                        if self.media.get("art").map(|a| a.is_empty()).unwrap_or(false) {
                            self.media.insert("art".into(), key.clone());
                        }
                        self.art.insert(key, (slint::Image::from_rgba8(buf), glow, color));
                        self.show_media();
                    }
                    Err(e) => self.log("media", &format!("couldn't read the album art: {e}")),
                }
            }
            Event::Wallpaper(text) => self.picture.receive(&text),
            Event::Icon { package, png } => {
                let _ = std::fs::create_dir_all(notify::icon_dir());
                match std::fs::write(notify::icon_path(&package), &png) {
                    // (Fetched for the app list, they come by the dozen: drawn once at the end of a tick.)
                    Ok(()) => self.icons_changed = true,
                    Err(e) => self.log("notify", &format!("couldn't cache the icon for {package}: {e}")),
                }
            }
            Event::FilesFound(result) => {
                self.phone_window.global::<FilesState>().set_searching(false);
                if self.phone_window.global::<FilesState>().get_scope() != 1 {
                    return;   // switched back to This folder meanwhile
                }
                match result {
                    Ok((root, found)) => {
                        self.files_search_root = root;
                        self.files_results = Some(found);
                        self.render_files();
                    }
                    Err(e) => {
                        self.phone_window.global::<FilesState>().set_status(format!("Couldn't search: {}", friendly(&e)).into());
                        self.log("files", &e);
                    }
                }
                return;
            }
            Event::FilesListed(result) => {
                match result {
                    Ok((resolved, entries)) => self.show_listing(resolved, entries),
                    Err(e) => {
                        self.phone_window.global::<FilesState>().set_loading(false);
                        self.phone_window.global::<FilesState>().set_status(friendly(&e).into());
                        self.log("files", &e);
                    }
                }
                return;
            }
            Event::PairedInWindows { name, address } => {
                if self.paired_in_windows.is_none() {
                    self.log("bluetooth", &format!("{name} is paired in Windows' Bluetooth settings; that breaks Bridge's link. Asking to unpair it."));
                }
                self.paired_in_windows = Some((name, address));
            }
            Event::UnpairedInWindows(result) => {
                match result {
                    Ok(name) => {
                        self.log("bluetooth", &format!("unpaired {name} in Windows; looking for it again"));
                        self.paired_in_windows = None;
                        if let Some(mut b) = self.ble.take() {
                            b.stop();
                        }
                        self.start_bluetooth();
                    }
                    Err(e) => {
                        self.log("bluetooth", &format!("couldn't unpair: {e}"));
                        self.error = Some(("Couldn't unpair the phone".into(), format!("{e}. Remove it in Settings › Bluetooth & devices instead."), false));
                    }
                }
            }
            Event::SessionPing(answer) => {
                self.session_ping(answer);
                return;
            }
            Event::StreamReady(number, result) => {
                self.stream_ready(number, result);
                return;
            }
            Event::AppVideoEnded(number, left, why) => {
                self.app_video_ended(number, left, &why);
                return;
            }
            Event::Reconnect(attempt, step) => {
                self.reconnect_step(attempt, step);
                return;
            }
            Event::AppsListed(result) => {
                self.apps_listed(result);
                return;
            }
            Event::PicturePart(part) => {
                // With a phone or app window open the full-size one comes through that.
                if let Some(bytes) = self.picture_parts.add(&part).filter(|_| self.any_session().is_none()) {
                    let _ = self.events_tx.send(Event::PhonePicture(bytes));
                }
                return;
            }
            Event::PictureReady(mime, bytes) => {
                #[cfg(windows)]
                if let Some(b) = self.ble.as_ref().filter(|_| self.linked) {
                    b.send_picture(protocol::PictureParts::split(mime, &bytes));
                    self.log("clipboard", &format!("sending a picture to the phone: {}", files::human_size(bytes.len() as u64)));
                }
                #[cfg(target_os = "linux")]
                let _ = (mime, bytes);
                return;
            }
            Event::PhonePicture(bytes) => {
                if self.settings.sync_clipboard {
                    match clipboard::decode_picture(&bytes) {
                        Ok(p) => {
                            self.clipboard.set_picture(p);
                            self.log("clipboard", &format!("picture copied on the phone: {}", files::human_size(bytes.len() as u64)));
                        }
                        Err(e) => self.log("clipboard", &format!("couldn't read a picture from the phone: {e:#}")),
                    }
                }
                return;
            }
            Event::PastePicture(view) => {
                self.paste_picture(view);
                return;
            }
            Event::PicturePasted(view, result) => {
                self.picture_pasted(view, result);
                return;
            }
            Event::Preview(path, picture) => {
                self.preview_ready(path, picture);
                return;
            }
            Event::SharedWaiting => {
                self.collect_shared();
                return;
            }
            Event::SharedDone(result) => {
                self.shared_done(result);
                return;
            }
            Event::DownloadFolder(folder) => {
                self.settings.download_dir = folder.to_string_lossy().into_owned();
                self.settings.save();
            }
            Event::ToastOpen(id) => self.open_on_phone(id),
            Event::OpenFiles => {
                self.open_files();
                return;
            }
            Event::PcSleeping => {
                self.pc_asleep = true;
                self.close_app_windows("this PC is going to sleep");
                if let Some(mut b) = self.ble.take() {
                    b.stop();
                    self.log("bluetooth", "PC going to sleep: letting go of the phone until it wakes");
                }
                self.linked = false;
                self.retry_ble_at = None;
                self.rescan_at = None;
                #[cfg(target_os = "linux")]
                power::ready_to_sleep(); // Linux waits for this (power.rs)
            }
            Event::PcAwake => {
                if self.pc_asleep {
                    self.pc_asleep = false;
                    self.log("bluetooth", "PC awake: looking for the phone again");
                    self.start_bluetooth();
                }
            }
            Event::Radio(state) => {
                self.no_adapter = state.is_none();
                let was = self.pc_bluetooth;
                self.pc_bluetooth = state;
                match state {
                    Some(false) if was != Some(false) => {
                        self.log("bluetooth", "Bluetooth was turned off on this PC");
                        self.linked = false;
                        self.retry_ble_at = None;
                    }
                    Some(true) if was == Some(false) => {
                        self.log("bluetooth", "Bluetooth is back on; reconnecting");
                        if let Some(mut b) = self.ble.take() {
                            b.stop();
                        }
                        self.start_bluetooth();
                    }
                    None => self.log("bluetooth", "this PC has no Bluetooth adapter"),
                    _ => {}
                }
            }
            Event::FileProgress(text, frac) => {
                // A moving transfer proves the phone is there, even if it fills
                // the link so well that the watchdog's ping can't get through.
                self.session_ping_misses = 0;
                self.session_ping_at = Instant::now();
                self.show_transfer(&text, frac);
                return;
            }
            Event::FileDone(result) => {
                self.end_transfer(match &result { Ok(m) => m.clone(), Err(e) if e == "Cancelled" => e.clone(), Err(e) => format!("Failed: {}", friendly(e)) });
                match result {
                    Ok(msg) => {
                        self.log("files", &msg);
                        let saved = msg.starts_with("Saved ");
                        if saved {
                            notify::show_saved(&msg, &self.download_dir(), self.events_tx.clone());
                        }
                        self.phone_window.global::<FilesState>().set_status(msg.clone().into());
                        // The files window or the phone window's bar shows it
                        // already; a toast only when neither is open.
                        if !saved && !self.page_open(1) && self.main_view().is_none() {
                            notify::show("Bridge", "File transfer", &msg);
                        }
                        // It may have gone into the folder that's on screen: show it.
                        // (Not while something is ticked: that would clear it.)
                        if self.page_open(1) && self.files_picked.is_empty() && self.files_results.is_none() && msg.contains("saved to") | msg.starts_with("Sent ") {
                            let p = self.files_path.clone();
                            self.list_files(&p);
                        }
                    }
                    Err(e) if e == "Cancelled" => self.phone_window.global::<FilesState>().set_status("Cancelled".into()),
                    Err(e) => {
                        self.log("files", &format!("transfer failed: {e}"));
                        self.phone_window.global::<FilesState>().set_status(friendly(&e).into());
                        notify::show("Bridge", "File transfer failed", &e);
                    }
                }
                return;
            }
            Event::UsbProgress(step, text) => {
                self.set_usb_status(&text);
                self.setup_window.global::<SettingsState>().set_usb_step(step);
            }
            Event::ReportSent(outcome) => {
                let refused = outcome == report::Outcome::Refused;
                self.report_window.set_sending(false);
                self.report_window.set_sent(!refused);
                self.report_window.set_kept(outcome == report::Outcome::Kept);
                self.report_window.set_problem(if refused { "Couldn't send it. Try a shorter text." } else { "" }.into());
            }
            Event::PhoneBluetooth(on) => self.phone_bluetooth_off = !on,
            Event::ShowFolder(folder) => {
                open_on_desktop(folder);
                return;
            }
            Event::UsbDone(result) => {
                self.usb_busy = false;
                match result {
                    Ok((creds, warning)) => {
                        self.adopt(creds, "over USB");
                        self.set_usb_status("");
                        let st = self.setup_window.global::<SettingsState>();
                        st.set_usb_note(warning.as_str().into());
                        st.set_by_ticket(false);
                        st.set_usb_done(true);
                        if warning.is_empty() {
                            notify::show("Bridge", "Your phone is set up", "Unplug it whenever you like.");
                        }
                    }
                    Err(e) => {
                        self.log("usb", &e);
                        self.set_usb_status(&e);
                        self.error = Some(("USB setup didn't finish".into(), e, true));
                    }
                }
            }
            Event::Clipboard(text) => {
                if self.settings.sync_clipboard {
                    self.log("clipboard", &format!("from the phone ({} chars)", text.chars().count()));
                    self.clipboard.set(&text);
                }
            }
            Event::Status(fields) => {
                self.phone_status = fields.clone();
                self.phone_tunnel_on = fields.get("tunnel").map(|v| v == "1").unwrap_or(false);
                self.phone_paused = fields.get("paused").map(|v| v == "1").unwrap_or(false);
                let ready = fields.get("ready").map(|v| (v == "1") as i32).unwrap_or(-1);
                self.phone_ready.store(ready, std::sync::atomic::Ordering::SeqCst);
                if let Some(c) = fields.get("codes") {
                    self.codes.sharing = c == "1";
                }
                if (self.connecting || self.reconnecting) && !self.phone_tunnel_on {
                    // Bluetooth came up after Mirror was clicked: now we can see
                    // the tunnel is off, and switch it on.
                    self.wake_phone_tunnel();
                }
                if let Some(keep) = fields.get("keep") {
                    let at = fields.get("keepAt").and_then(|v| v.parse::<i64>().ok()).unwrap_or(0);
                    self.reconcile_keep_ready(keep == "1", at);
                }
                // Another wallpaper than the one shown here. Its helper reads it, so
                // not while that isn't running; and not over and over.
                if fields.get("wall").is_some_and(|w| *w != self.picture.id)
                    && fields.get("daemon").map(String::as_str) == Some("1")
                    && self.wallpaper_asked.map_or(true, |t| t.elapsed() > Duration::from_secs(45))
                {
                    self.wallpaper_asked = Some(Instant::now());
                    if let Some(b) = &self.ble {
                        let _ = b.send_command("wallpaper");
                    }
                }
                self.on_phone_status_extra();
                self.refresh_maintenance();
            }
            Event::UpdateChecked(c) => self.on_update_checked(c),
            Event::UpdateState(s) => self.on_update_state(s),
            Event::UpdateLaunched(r) => self.on_update_launched(r),
            Event::Connected(attempt, result) => self.connected(attempt, result),
        }
        self.refresh();
    }

    fn report_twins(&mut self, force: bool) {
        let now = twins::open_packages();
        if !force && self.last_twins.as_ref() == Some(&now) {
            return;
        }
        let list: Vec<&str> = now.iter().map(String::as_str).collect();
        if let Some(b) = &self.ble {
            if b.send_command(&format!("macapps {}", list.join(" "))).is_ok() {
                self.last_twins = Some(now);
            }
        }
    }
}

/// Sends dropped files or folders into `dir` on the phone (empty: Download), on
/// its own thread, one transfer at a time.
fn start_push(secret: String, tx: mpsc::Sender<Event>, lock: std::sync::Arc<std::sync::Mutex<()>>, paths: Vec<std::path::PathBuf>, dir: String) {
    let job = files::new_job();
    std::thread::spawn(move || {
        let _guard = lock.lock();
        let result = files::send_all(&secret, job, &paths, &dir, &mut |label, done, total| {
            let _ = tx.send(phone_windows::progress(&format!("Sending {label}"), done, total));
        });
        let _ = tx.send(Event::FileDone(result.map_err(|e| format!("{e:#}"))));
    });
}

/// Files dropped together arrive one event at a time: wait a moment for the
/// rest, so they're sent, and counted, as one lot.
fn gather(bucket: &Rc<RefCell<Vec<std::path::PathBuf>>>, path: std::path::PathBuf, send: impl FnOnce(Vec<std::path::PathBuf>) + 'static) {
    bucket.borrow_mut().push(path);
    if bucket.borrow().len() == 1 {
        let bucket = bucket.clone();
        Timer::single_shot(Duration::from_millis(150), move || send(bucket.take()));
    }
}

/// Files dragged from the file manager onto a phone window go to the phone's
/// Download folder. Slint has no drop event of its own; winit does.
fn accept_drops(window: &slint::Window, secret: String, tx: mpsc::Sender<Event>, lock: std::sync::Arc<std::sync::Mutex<()>>) {
    use slint::winit_030::{winit::event::WindowEvent, EventResult, WinitWindowAccessor};
    let bucket = Rc::new(RefCell::new(Vec::new()));
    window.on_winit_window_event(move |_, event| {
        if let WindowEvent::DroppedFile(path) = event {
            crate::log!("files", "dropped {}", path.display());
            let (secret, tx, lock) = (secret.clone(), tx.clone(), lock.clone());
            gather(&bucket, path.clone(), move |paths| start_push(secret, tx, lock, paths, String::new()));
        }
        EventResult::Propagate
    });
}

/// Known errors in plain words, with what to do; anything else as it came.
/// The raw text always goes to the log first.
fn friendly(raw: &str) -> String {
    const RULES: &[(&str, &str)] = &[
        ("wireless debugging port not found", "Your phone needs Wi-Fi to restart its helper. Connect it to Wi-Fi, or plug it in and use Set Up Over USB."),
        ("daemon did not answer", "Your phone's helper didn't start. Plug the phone in and use Set Up Over USB."),
        ("WRITE_SECURE_SETTINGS", "This phone hasn't been set up yet. Plug it in and use Set Up Over USB."),
        ("unauthorized", "The pairing doesn't match this phone any more. Pair again with Set Up Over USB."),
        ("scrcpy jar not found", "Your phone couldn't start screen sharing. Update the Bridge app on your phone, then try again."),
        ("scrcpy-server did not start", "Your phone couldn't start screen sharing. Update the Bridge app on your phone, then try again."),
        ("restart failed", "Mirroring stopped because the connection dropped. Click Mirror Phone to start again."),
        ("tunnel dropped", "Lost the connection to your phone."),
        ("Lost the connection", "Lost the connection to your phone."),
        ("didn't start its tunnel", "Your phone didn't respond over Bluetooth. Open Bridge on the phone, or switch it to Anywhere."),
        ("tunnel not listening", "Bridge's connection to your phone didn't start. Try again; if it repeats, restart Bridge."),
        ("didn't answer", "Your phone didn't answer. Make sure it's on and has internet, or bring it near this computer so Bluetooth can wake it."),
        ("adb.exe isn't available", "Bridge is missing a file it needs. Download Bridge again and keep all its files together."),
        ("not a folder in shared storage", "That folder can't be opened. Android keeps some folders private to their apps."),
        ("can't read", "That folder can't be opened. Android keeps some folders private to their apps."),
        ("stopped sending at", "The download was interrupted. Try again."),
        ("update Bridge on the phone first", "Update the Bridge app on your phone first; this needs version 0.4.0 or later."),
        ("out of space", "Your phone is out of space."),
    ];
    RULES.iter().find(|(k, _)| raw.contains(k)).map(|(_, v)| v.to_string()).unwrap_or_else(|| raw.to_string())
}

#[cfg(windows)]
/// This PC's name as shown in Settings › System › About, case kept
/// (COMPUTERNAME is the all-caps NetBIOS form).
fn computer_name() -> String {
    use windows::Win32::System::SystemInformation::{ComputerNamePhysicalDnsHostname, GetComputerNameExW};
    let mut buf = [0u16; 256];
    let mut len = buf.len() as u32;
    let ok = unsafe { GetComputerNameExW(ComputerNamePhysicalDnsHostname, windows::core::PWSTR(buf.as_mut_ptr()), &mut len) }.is_ok();
    if ok && len > 0 {
        String::from_utf16_lossy(&buf[..len as usize])
    } else {
        std::env::var("COMPUTERNAME").unwrap_or_else(|_| "PC".into())
    }
}

/// The machine's host name.
#[cfg(target_os = "linux")]
fn computer_name() -> String {
    let mut buf = [0u8; 256];
    let ok = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) } == 0;
    let len = buf.iter().position(|b| *b == 0).unwrap_or(0);
    if ok && len > 0 { String::from_utf8_lossy(&buf[..len]).into_owned() } else { "PC".into() }
}

/// 125000 ms → "2:05"; an hour or more → "1:02:05".
fn clock(ms: f64) -> String {
    let s = (ms / 1000.0) as u64;
    if s >= 3600 { format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60) } else { format!("{}:{:02}", s / 60, s % 60) }
}

/// Started at login: no window until someone asks for one.
pub(crate) fn in_tray() -> bool {
    #[cfg(windows)]
    if packaged::started_at_login() {
        return true;
    }
    std::env::args().any(|a| a == "--tray")
}

fn main() {
    let show_event = instance::single_instance();
    log::init();
    updater::remember_install_path();
    #[cfg(target_os = "linux")]
    {
        // Matches StartupWMClass, so the window gets the app menu entry's icon.
        let _ = slint::set_xdg_app_id("bridge");
        desktop::install_launcher(updater::install_path());
        desktop::move_launch_at_login(updater::install_path());
    }
    #[cfg(windows)]
    settings::move_launch_at_login();
    crate::log!("", "Bridge {VERSION} starting{}", if packaged::is() { ", from the Microsoft Store" } else { "" });

    panel::choose_backend();
    let window = PanelWindow::new().expect("panel");
    let settings_window = SettingsWindow::new().expect("settings window");
    let setup_window = SetupWindow::new().expect("setup window");
    let about_window = AboutWindow::new().expect("about window");
    let report_window = ReportWindow::new().expect("report window");
    let phone_window = PhoneWindow::new().expect("phone window");
    let app = Rc::new(RefCell::new(App::new(window.clone_strong(), settings_window.clone_strong(), setup_window.clone_strong(), about_window.clone_strong(), report_window.clone_strong(), phone_window.clone_strong())));

    panel::wire(&app);
    let _tray = tray::Tray::new();
    report::start_retrying();

    // The panel's callbacks.
    {
        let ui = window.global::<AppState>();
        let a = app.clone();
        ui.on_primary(move || a.borrow_mut().primary());
        // Refresh. Linked: the phone resends everything (status, battery,
        // mode, Now Playing and its cover). Not linked: any half-made
        // connection is dropped and the search starts over. The icon spins.
        let a2 = app.clone();
        ui.on_refresh(move || {
            let mut app = a2.borrow_mut();
            app.window.global::<AppState>().set_refreshing(true);
            // Always a fresh connection: the link can look linked long after
            // it has died. The phone resends everything on the new link.
            if let Some(mut b) = app.ble.take() { b.stop(); }
            app.linked = false;
            app.log("bluetooth", "refreshing: reconnecting to the phone");
            app.start_bluetooth();
            let w = app.window.as_weak();
            Timer::single_shot(Duration::from_millis(1200), move || {
                if let Some(w) = w.upgrade() { w.global::<AppState>().set_refreshing(false); }
            });
        });
        let a = app.clone();
        ui.on_set_anywhere(move |on| a.borrow_mut().set_anywhere(on));
        let a = app.clone();
        ui.on_toggle_pause(move || a.borrow_mut().toggle_pause());
        let a = app.clone();
        ui.on_open_phone(move |section| {
            let mut app = a.borrow_mut();
            app.close_panel();
            app.open_section(section);
        });
        let a = app.clone();
        ui.on_copy_code(move || {
            let mut app = a.borrow_mut();
            if let Some(code) = app.codes.latest().map(|c| c.code.clone()) {
                app.copy_code(&code);
            }
        });
        let a = app.clone();
        ui.on_media(move |cmd| {
            let app = a.borrow();
            match &app.ble {
                Some(b) if app.linked => {
                    let _ = b.send_command(&format!("media {cmd}"));
                    crate::log!("media", "{cmd}");
                }
                _ => {
                    crate::log!("media", "{cmd} not sent, the phone isn't linked over Bluetooth");
                    return;
                }
            }
            drop(app);
            // React now instead of waiting a round trip for the phone to
            // confirm; its next update puts things right.
            let mut app = a.borrow_mut();
            let playing = app.media.get("state").map(String::as_str) == Some("playing");
            let pos = app.media.get("pos").and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0)
                + if playing { app.media_received.elapsed().as_secs_f64() * 1000.0 } else { 0.0 };
            match cmd.as_str() {
                "toggle" => {
                    app.media.insert("state".into(), if playing { "paused" } else { "playing" }.into());
                    app.media.insert("pos".into(), (pos as i64).to_string());
                    app.media_received = Instant::now();
                }
                "next" | "prev" => {
                    app.media.insert("pos".into(), "0".into());
                    app.media_received = Instant::now();
                }
                _ => {}
            }
            app.show_media();
        });
        let a = app.clone();
        ui.on_seek(move |fraction| {
            let app = a.borrow();
            let dur = app.media.get("dur").and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0);
            let mut sent = None;
            if let (Some(b), true) = (&app.ble, dur > 0.0) {
                let ms = (dur * fraction as f64) as i64;
                let _ = b.send_command(&format!("media seek {ms}"));
                sent = Some(ms);
            }
            drop(app);
            if let Some(ms) = sent {
                // Move the bar now; the phone's next update confirms it.
                let mut app = a.borrow_mut();
                app.media.insert("pos".into(), ms.to_string());
                app.media_received = Instant::now();
                app.show_media();
            }
        });
        // The phone's media volume, in its own steps (25 on a Pixel).
        let a = app.clone();
        ui.on_set_volume(move |level| {
            let mut app = a.borrow_mut();
            let Some(max) = app.media.get("volmax").and_then(|v| v.parse::<f32>().ok()) else { return };
            let step = (level * max).round().to_string();
            if app.media.get("vol") == Some(&step) {
                return;
            }
            if let Some(b) = &app.ble {
                let _ = b.send_command(&format!("media volume {step}"));
            }
            app.volume_moved = Some(Instant::now());
            app.media.insert("vol".into(), step);
            app.show_media();
        });
        let a = app.clone();
        ui.on_open_settings(move || a.borrow_mut().open_settings(None));
        // The update rows open Settings on General; "2 more" opens it on Phone.
        let a = app.clone();
        ui.on_open_settings_tab(move |tab| a.borrow_mut().open_settings(Some(tab)));
        let a = app.clone();
        ui.on_note_fix(move || a.borrow_mut().renew_phone_key());
        let a = app.clone();
        ui.on_quit(move || a.borrow_mut().quit());
        for ui in [ui, settings_window.global::<AppState>(), setup_window.global::<AppState>(), about_window.global::<AppState>()] {
            ui.set_version(updater::version_label().into());
            ui.on_open_link(|url| open_on_desktop(url.as_str()));
        }
    }

    {
        let a = app.clone();
        report_window.on_send(move || a.borrow().send_report());
        let a = app.clone();
        report_window.on_finished(move || { let _ = a.borrow().report_window.hide(); });
    }

    // Settings window callbacks.
    {
        let st = settings_window.global::<SettingsState>();
        let a = app.clone();
        st.on_changed(move || a.borrow_mut().settings_changed());
        let a = app.clone();
        st.on_copy_ticket(move || {
            let mut app = a.borrow_mut();
            let text = format!("{} {}", app.creds.ticket, app.creds.secret);
            app.clipboard.set(&text);
        });
        for st in [&st, &setup_window.global::<SettingsState>()] {
            let a = app.clone();
            st.on_paste_ticket(move || a.borrow_mut().pair_from_clipboard());
            st.on_ask_again(usb::ask_again);
            let a = app.clone();
            st.on_setup_back(move || {
                let mut app = a.borrow_mut();
                app.reset_setup();
                app.refresh();
            });
            let a = app.clone();
            st.on_set_up_over_usb(move || a.borrow_mut().set_up_over_usb());
        }
        let a = app.clone();
        st.on_open_setup(move || a.borrow_mut().open_setup());
        let a = app.clone();
        st.on_report_problem(move || a.borrow().open_report());
        st.on_open_log(|| open_on_desktop(store::data_dir().join("Bridge.log")));
        let a = app.clone();
        st.on_unpair(move || a.borrow_mut().unpair());
        // Updates and the phone's health (maintenance.rs).
        let a = app.clone();
        st.on_upd_action(move |action| a.borrow_mut().update_action(&action));
        let a = app.clone();
        st.on_phone_upd_action(move |verb| a.borrow_mut().phone_update_action(&verb));
        let a = app.clone();
        st.on_renew_key(move || a.borrow_mut().renew_phone_key());
        let a = app.clone();
        st.on_auto_update_changed(move |on| {
            let mut app = a.borrow_mut();
            app.settings.update_checks = on;
            app.settings.save();
            app.refresh_maintenance();
        });
        let a = app.clone();
        st.on_health_action(move |action| {
            let mut app = a.borrow_mut();
            match action.as_str() {
                "usb" => app.open_setup(),
                "renew" => app.renew_phone_key(),
                _ => {}
            }
        });
        let sw = settings_window.as_weak();
        settings_window.window().on_close_requested(move || {
            if let Some(w) = sw.upgrade() { let _ = w.hide(); }
            slint::CloseRequestResponse::HideWindow
        });
    }

    // The phone window's codes.
    {
        let a = app.clone();
        let codes = phone_window.global::<CodesState>();
        codes.on_copy(move |code| a.borrow_mut().copy_code(&code));
        let a = app.clone();
        codes.on_retry(move || {
            let mut app = a.borrow_mut();
            app.request_codes();
            app.codes.render();
        });
        let a = app.clone();
        codes.on_search_changed(move |t| {
            let mut app = a.borrow_mut();
            app.codes.search = t.to_string();
            app.codes.render();
        });
    }

    // Its files.
    {
        let a = app.clone();
        let files = phone_window.global::<FilesState>();
        files.on_open(move |i| a.borrow_mut().files_open(i as usize));
        let a = app.clone();
        files.on_up(move || a.borrow_mut().files_up());
        let a = app.clone();
        files.on_crumb(move |i| a.borrow_mut().files_crumb(i as usize));
        let a = app.clone();
        files.on_filter_changed(move |t| {
            let mut app = a.borrow_mut();
            app.files_filter = t.to_string();
            if app.files_filter.trim().is_empty() {
                app.files_results = None;
            }
            // Whole phone searches on Return; This folder narrows as you type.
            if app.files_results.is_none() {
                app.render_files();
            }
        });
        let a = app.clone();
        files.on_search(move || a.borrow_mut().search_files());
        let a = app.clone();
        files.on_scope_changed(move |_| {
            let mut app = a.borrow_mut();
            app.files_results = None;
            app.search_files();
        });
        let a = app.clone();
        files.on_sort_changed(move || {
            let mut app = a.borrow_mut();
            app.settings.files_sort = app.phone_window.global::<FilesState>().get_sort_key();
            app.settings.files_sort_desc = app.phone_window.global::<FilesState>().get_sort_desc();
            app.settings.files_folders_first = app.phone_window.global::<FilesState>().get_folders_first();
            app.settings.save();
            app.render_files();
        });
        let a = app.clone();
        files.on_refresh(move || {
            let mut app = a.borrow_mut();
            let p = app.files_path.clone();
            app.list_files(&p);
        });
        let a = app.clone();
        files.on_open_downloads(move || open_on_desktop(a.borrow().download_dir()));
        let a = app.clone();
        files.on_choose_folder(move || {
            let (tx, now) = { let app = a.borrow(); (app.events_tx.clone(), app.download_dir()) };
            // On a thread: the dialog would hold up the notifications and the video.
            std::thread::spawn(move || {
                if let Some(folder) = rfd::FileDialog::new().set_title("Save files from your phone to").set_directory(now).pick_folder() {
                    let _ = tx.send(Event::DownloadFolder(folder));
                }
            });
        });
        files.on_cancel_transfer(crate::files::cancel_all);
        let a = app.clone();
        files.on_pick(move |i| a.borrow_mut().files_pick(i as usize));
        let a = app.clone();
        files.on_pick_all(move |all| a.borrow_mut().files_pick_all(all));
        let a = app.clone();
        files.on_fetch_picked(move || a.borrow_mut().files_fetch_picked());
        // Drops need the secret at drop time (it changes on re-pairing), so
        // read it from the app then rather than capturing it now.
        let a = app.clone();
        {
            use slint::winit_030::{winit::event::WindowEvent, EventResult, WinitWindowAccessor};
            let bucket = Rc::new(RefCell::new(Vec::new()));
            phone_window.window().on_winit_window_event(move |_, event| {
                let Ok(app) = a.try_borrow() else { return EventResult::Propagate };
                let ui = app.phone_window.global::<FilesState>();
                match event {
                    WindowEvent::HoveredFile(_) => ui.set_dropping(true),
                    WindowEvent::HoveredFileCancelled => ui.set_dropping(false),
                    WindowEvent::DroppedFile(path) => {
                        ui.set_dropping(false);
                        if app.mirroring || app.files_session {
                            let (secret, tx, lock, dir) = (app.creds.secret.clone(), app.events_tx.clone(), app.transfer_lock.clone(), app.files_path.clone());
                            gather(&bucket, path.clone(), move |paths| start_push(secret, tx, lock, paths, dir));
                        } else {
                            ui.set_status("Not connected yet. Wait for the folder to load, then drop again.".into());
                        }
                    }
                    _ => {}
                }
                EventResult::Propagate
            });
        }
    }

    // Its apps, and what goes for the whole window.
    {
        let apps = phone_window.global::<AppsState>();
        let a = app.clone();
        apps.on_open(move |package| a.borrow_mut().open_app(package.to_string()));
        let a = app.clone();
        apps.on_search_changed(move || a.borrow().render_apps());
        let a = app.clone();
        phone_window.global::<PhoneState>().on_section_changed(move |section| a.borrow_mut().open_section(section));
        // Closing it ends a session that was up just for it; mirroring carries on.
        let a = app.clone();
        phone_window.window().on_close_requested(move || {
            if let Ok(mut app) = a.try_borrow_mut() {
                // Hidden here already, so that it doesn't count as a user of the connection.
                let _ = app.phone_window.hide();
                if app.connecting && app.connect_for_files {
                    app.disconnect();
                } else {
                    app.end_if_unused();
                }
            }
            slint::CloseRequestResponse::HideWindow
        });
    }

    {
        let mut a = app.borrow_mut();
        a.radio = ble::watch_radio(a.events_tx.clone());
        power::watch(a.events_tx.clone());
        a.start_bluetooth();
        a.refresh();
    }

    // Drain events and the clipboard on the UI thread.
    let timer = Timer::default();
    {
        let a = app.clone();
        timer.start(TimerMode::Repeated, Duration::from_millis(250), move || {
            a.borrow_mut().poll();
            a.borrow_mut().check_mirror_limit();
            // Someone launched Bridge again: show this one instead.
            if show_event.as_ref().is_some_and(instance::show_requested) {
                a.borrow_mut().open_from_launcher();
            }
        });
    }

    // Started at login (--tray): stay in the tray until clicked. The loop
    // must keep running with every window hidden, hence until_quit.
    // --panel opens the panel right away (the build checks take its picture).
    if std::env::args().any(|a| a == "--panel") {
        app.borrow_mut().open_panel();
    } else if !in_tray() {
        app.borrow_mut().open_from_launcher();
    }
    // Started by the previous version at the end of an update: tell it we're
    // up (it waits for this, and puts itself back if it never comes).
    if std::env::args().any(|a| a == "--after-update") {
        updater::signal_updated();
        notify::show("Bridge", "Bridge updated", &format!("Now running {VERSION}."));
        crate::log!("update", "running {VERSION} after an update");
    }
    // The previous version's files, once it has gone, and old downloads.
    if !packaged::is() {
        updater::clean_up_later();
    }
    slint::run_event_loop_until_quit().expect("event loop");
    crate::log!("", "quit");
}
