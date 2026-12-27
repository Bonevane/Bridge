//! The panel that opens from the tray icon: what it says, where it opens, and
//! how it closes again. Also the other windows' looks (their title bars).

use crate::*;

/// What the panel's big button does now.
#[derive(Clone, Copy, PartialEq)]
enum Primary {
    Stop,
    Cancel,
    SetUp,
    UnpairInWindows,
    FixOverUsb,
    Mirror,
}

impl App {
    // MARK: - What it says

    fn primary_action(&self) -> Primary {
        if self.mirroring || self.reconnecting {
            Primary::Stop
        } else if self.connecting {
            Primary::Cancel
        } else if !self.creds.is_paired() || self.usb_busy || matches!(self.error, Some((_, _, true))) {
            Primary::SetUp
        } else if self.paired_in_windows.is_some() && !self.linked {
            Primary::UnpairInWindows
        } else if self.linked && self.phone_problems().iter().any(|p| p.action == "usb") {
            Primary::FixOverUsb
        } else {
            Primary::Mirror
        }
    }

    pub fn primary(&mut self) {
        match self.primary_action() {
            Primary::Stop | Primary::Cancel => self.disconnect(),
            Primary::SetUp | Primary::FixOverUsb => {
                self.close_panel();
                self.open_setup();
            }
            Primary::UnpairInWindows => {
                if let Some((_, address)) = self.paired_in_windows.clone() {
                    self.log("bluetooth", "unpairing the phone in Windows");
                    ble::Ble::unpair_device(address, self.events_tx.clone());
                }
            }
            Primary::Mirror => {
                self.connect();
                self.refresh();
            }
        }
    }

    /// One or two words for how the phone is reachable, the same as the Mac's.
    fn status_word(&self) -> &'static str {
        if self.reconnecting { "Reconnecting" }
        else if self.mirroring { "Mirroring" }
        else if self.usb_busy { "Setting up" }
        else if !self.creds.is_paired() { "Not set up" }
        else if self.connecting { "Connecting" }
        else if self.phone_paused && self.linked { "Paused" }
        else if self.linked { if self.anywhere() { "Anywhere" } else { "Nearby" } }
        else if self.files_session { "Connected" }
        else if self.paired_in_windows.is_some() { "Can't link" }
        else if !self.settings.use_bluetooth { "Bluetooth link is off" }
        else if self.no_adapter { "No Bluetooth on this PC" }
        else if self.pc_bluetooth == Some(false) { "Bluetooth is off" }
        else { "Looking for your phone" }
    }

    pub fn refresh_panel(&self) {
        let ui = self.window.global::<AppState>();
        let paired = self.creds.is_paired();
        ui.set_paired(paired);
        ui.set_linked(self.linked);
        ui.set_anywhere(self.anywhere());
        ui.set_paused(self.phone_paused);

        let ps = &self.phone_status;
        let name = ps.get("model").map(|m| m.replace('_', " ")).filter(|m| !m.is_empty()).unwrap_or_else(|| "Your phone".into());
        for ui in [&ui, &self.settings_window.global::<AppState>()] {
            ui.set_phone_name(name.as_str().into());
            ui.set_status_word(self.status_word().into());
        }
        let battery = ps.get("battery").and_then(|b| b.parse::<i32>().ok()).filter(|b| *b >= 0 && self.linked);
        ui.set_phone_battery(battery.unwrap_or(-1));
        ui.set_phone_charging(ps.get("charging").is_some_and(|v| v == "1"));
        ui.set_phone_network(match ps.get("net").map(String::as_str).filter(|_| self.linked) {
            Some("wifi") => "Wi-Fi",
            Some("cell") => "Mobile",
            Some("none") => "Offline",
            _ => "",
        }.into());

        ui.set_notifications_work(self.settings.mirror_notifications && self.linked);
        // Android lets only the phone's helper read its clipboard in the background.
        let helper = ps.get("daemon").map_or(true, |d| d == "1");
        let clip = if !self.settings.sync_clipboard { 0 } else if self.mirroring || helper { 2 } else { 1 };
        ui.set_clipboard_state(clip);
        ui.set_clipboard_text(["Clipboard off", "Clipboard to phone only", "Clipboard both ways"][clip as usize].into());

        // The lines under the name: what works, or the one thing to know.
        let mut link = "";
        let mut more = String::new();
        let problems = if self.linked { self.phone_problems() } else { vec![] };
        let (kind, note): (i32, String) = if let Some((_, detail, _)) = &self.error {
            (4, detail.clone())
        } else if self.usb_busy {
            (2, self.setup_window.global::<SettingsState>().get_usb_status().to_string())
        } else if self.reconnecting {
            (2, "Lost the phone for a moment".into())
        } else if self.connecting {
            (2, if self.woke_tunnel { "Waking the phone…" } else { "Connecting to the phone…" }.into())
        } else if !paired {
            (1, "See your phone, its notifications and files here.".into())
        } else if self.paired_in_windows.is_some() && !self.linked {
            (3, "Windows paired with the phone, which blocks Bridge's own link.".into())
        } else if let Some(p) = problems.iter().find(|p| p.worth_notifying()) {
            if problems.len() > 1 {
                more = format!("{} more", problems.len() - 1);
            }
            if p.action == "renew" && !self.key_renewing() {
                link = "Renew";
            }
            (if p.error { 4 } else { 3 }, if p.action == "renew" { self.key_renew_note().map(String::from) } else { None }.unwrap_or_else(|| p.short()))
        } else if self.linked || self.mirroring || self.files_session {
            (0, String::new())
        } else if self.settings.use_bluetooth && self.pc_bluetooth == Some(false) {
            (1, "Turn it on for notifications and the clipboard.".into())
        } else {
            (1, "You can still mirror it if it's in Anywhere mode.".into())
        };
        ui.set_note_kind(kind);
        ui.set_note(note.into());
        ui.set_note_action(link.into());
        ui.set_note_more(more.into());

        let action = self.primary_action();
        ui.set_primary_text(match action {
            Primary::Stop => "Stop Mirroring",
            Primary::Cancel => "Cancel",
            Primary::SetUp => "Set Up Your Phone",
            Primary::UnpairInWindows => "Unpair in Windows",
            Primary::FixOverUsb => "Set Up Over USB",
            Primary::Mirror => "Mirror Phone",
        }.into());
        ui.set_primary_quiet(matches!(action, Primary::Stop | Primary::Cancel));

        ui.set_has_wallpaper(self.picture.image.is_some());
        ui.set_wallpaper(self.picture.image.clone().unwrap_or_default());
        ui.set_dark_clock(self.picture.dark_clock);
        self.show_clock();
    }

    pub fn show_clock(&self) {
        let ui = self.window.global::<AppState>();
        let now = chrono::Local::now();
        let (h, m) = (now.format("%H").to_string(), now.format("%M").to_string());
        if ui.get_minutes() != m.as_str() || ui.get_hours() != h.as_str() {
            ui.set_hours(h.into());
            ui.set_minutes(m.into());
        }
    }

    // MARK: - The windows

    /// Whether the phone window is open on this page: 0 Apps · 1 Files · 2 Auth Codes.
    pub fn page_open(&self, section: i32) -> bool {
        self.phone_window.window().is_visible() && self.phone_window.global::<PhoneState>().get_section() == section
    }

    pub fn show_phone(&self, section: i32) {
        self.phone_window.global::<PhoneState>().set_section(section);
        show(&self.phone_window);
    }

    pub fn open_section(&mut self, section: i32) {
        match section {
            0 => self.open_apps(),
            1 => self.open_files(),
            _ => self.open_codes(),
        }
    }

    pub fn open_settings(&mut self, tab: Option<i32>) {
        self.close_panel();
        if let Some(tab) = tab {
            self.settings_window.global::<SettingsState>().set_tab(tab);
        }
        #[cfg(windows)]
        if crate::packaged::is() {
            self.settings.launch_at_login = crate::packaged::launch_at_login(); // it can change in Windows' Settings
        }
        self.refresh();
        show(&self.settings_window);
    }

    /// Bridge was opened like any app (or again): Settings, or with no tray
    /// the panel, which has nowhere else to open from.
    pub fn open_from_launcher(&mut self) {
        if !self.creds.is_paired() {
            self.open_setup();
        } else if tray::available() {
            self.open_settings(None);
        } else {
            self.open_panel();
        }
    }

    pub fn quit(&mut self) {
        self.disconnect();
        crate::usb::close_network();
        let _ = slint::quit_event_loop();
    }

    // MARK: - Opening and closing the panel

    pub fn tray_action(&mut self, action: tray::TrayAction) {
        use tray::TrayAction::*;
        match action {
            Icon(x, y, w, h) => {
                // Some desktops don't say where the icon is.
                if (x, y) != (0, 0) {
                    self.panel_anchor = Some((x, y, w, h));
                }
                // The click that closed it (by taking the focus) isn't one to open it again.
                let just_closed = self.panel_closed.is_some_and(|t| t.elapsed() < Duration::from_millis(400));
                if self.window.window().is_visible() {
                    self.close_panel();
                } else if !just_closed {
                    self.open_panel();
                }
            }
            Open => self.open_panel(),
            About => show(&self.about_window),
            Quit => self.quit(),
        }
    }

    pub fn open_panel(&mut self) {
        let framed = !tray::available();
        self.window.set_framed(framed);
        self.refresh();
        self.show_media();
        if framed {
            show(&self.window);
            return;
        }
        MAKING_PANEL.store(true, std::sync::atomic::Ordering::SeqCst);
        self.take_backdrop();
        self.place_panel();
        self.panel_opened = Some(Instant::now());
        #[cfg(target_os = "linux")]
        {
            use slint::winit_030::WinitWindowAccessor;
            self.window.window().with_winit_window(glass::skip_taskbar);
        }
        let _ = self.window.show();
        self.place_panel();
        let guessed = self.window.window().scale_factor();
        let raw = self.backdrop.clone();
        let w = self.window.as_weak();
        once_made(&self.window, move |_| {
            MAKING_PANEL.store(false, std::sync::atomic::Ordering::SeqCst);
            if let Some(w) = w.upgrade() {
                dress(w.window(), true);
                // The screen's scaling is only known now: blur by the right amount.
                let scale = w.window().scale_factor();
                if let Some(b) = raw.filter(|_| scale != guessed) {
                    w.global::<GlassState>().set_picture(b.glass(scale));
                }
                w.invoke_resized(); // puts it in its place
                // Again once the window manager has surely taken it in.
                #[cfg(target_os = "linux")]
                for ms in [100, 600] {
                    let w = w.clone_strong();
                    Timer::single_shot(Duration::from_millis(ms), move || {
                        use slint::winit_030::WinitWindowAccessor;
                        w.window().with_winit_window(glass::skip_taskbar);
                    });
                }
            }
        });
    }

    pub fn close_panel(&mut self) {
        if tray::available() && self.window.window().is_visible() {
            let _ = self.window.hide();
            self.backdrop = None;
            self.window.global::<GlassState>().set_picture(slint::Image::default());
            self.panel_closed = Some(Instant::now());
        }
    }

    /// Beside the tray icon, clear of the taskbar (place.rs).
    fn place_panel(&self) {
        use slint::winit_030::WinitWindowAccessor;
        let window = self.window.window();
        let scale = window.scale_factor();
        let screens = window.with_winit_window(|win| {
            let main = win.primary_monitor();
            // The main screen first: it's where the panel goes if the icon's place isn't known.
            main.into_iter().chain(win.available_monitors()).map(|m| (m.position().x, m.position().y, m.size().width as i32, m.size().height as i32)).collect::<Vec<_>>()
        });
        let Some(screens) = screens.filter(|m| !m.is_empty()) else { return };
        let on = |(x, y, w, h): place::Rect| {
            let (cx, cy) = (x + w / 2, y + h / 2);
            screens.iter().copied().find(|s| cx >= s.0 && cx < s.0 + s.2 && cy >= s.1 && cy < s.1 + s.3)
        };
        let screen = self.panel_anchor.and_then(on).unwrap_or(screens[0]);
        // The window reaches past what's visible in it, by its see-through margin.
        let margin = (self.window.get_panel_margin() * scale) as i32;
        let size = ((self.window.get_panel_width() * scale) as i32 - 2 * margin, (self.window.get_panel_height() * scale) as i32 - 2 * margin);
        let (x, y) = place::beside(self.panel_anchor, screen, place::free_part(screen), size, (10.0 * scale) as i32);
        window.set_position(slint::PhysicalPosition::new(x - margin, y - margin));
        self.lay_glass(x - margin, y - margin);
    }

    /// The glass has to show what's behind it, so that's looked at before the
    /// panel is there. Where exactly it opens isn't known yet the first time:
    /// this takes everything around the icon.
    fn take_backdrop(&mut self) {
        let (ax, ay, aw, _) = self.panel_anchor.unwrap_or((0, 0, 0, 0));
        let area = if self.panel_anchor.is_some() { (ax + aw / 2 - 1100, ay - 2000, 2200, 4000) } else { (0, 0, 20_000, 20_000) };
        let started = Instant::now();
        self.backdrop = glass::Backdrop::take(area);
        let g = self.window.global::<GlassState>();
        g.set_kind(self.backdrop.is_some() as i32);
        if let Some(b) = &self.backdrop {
            g.set_picture(b.glass(self.window.window().scale_factor()));
        }
        // It holds up the panel, so it had better be quick.
        if started.elapsed() > Duration::from_millis(150) {
            self.log("panel", &format!("the glass took {} ms", started.elapsed().as_millis()));
        }
    }

    /// Lines the glass up with the screen behind the panel's place.
    fn lay_glass(&self, x: i32, y: i32) {
        let g = self.window.global::<GlassState>();
        let scale = self.window.window().scale_factor();
        if let Some(b) = &self.backdrop {
            g.set_x((b.area.0 - x) as f32 / scale);
            g.set_y((b.area.1 - y) as f32 / scale);
            g.set_width(b.area.2 as f32 / scale);
            g.set_height(b.area.3 as f32 / scale);
        }
        #[cfg(target_os = "linux")]
        if self.backdrop.is_none() {
            use slint::winit_030::WinitWindowAccessor;
            let cards: Vec<_> = self.cards().into_iter().map(|(x, y, w, h)| (x * scale, y * scale, w * scale, h * scale, 20.0 * scale)).collect();
            let asked = self.window.window().with_winit_window(|w| glass::ask_kde(w, &cards));
            g.set_kind(if asked == Some(true) { 2 } else { 0 });
        }
    }

    /// Where the panel's cards are in its window, top to bottom, as laid out in panel.slint.
    #[cfg(target_os = "linux")]
    fn cards(&self) -> Vec<(f32, f32, f32, f32)> {
        let ui = self.window.global::<AppState>();
        let (m, full, gap) = (self.window.get_panel_margin(), 320.0, 9.0);
        let mut heights = vec![self.window.get_phone_card_height()];
        if ui.get_code_visible() { heights.push(self.window.get_code_card_height()); }
        if ui.get_media_visible() { heights.push(self.window.get_song_card_height()); }
        let mut out = vec![];
        let mut y = m;
        for h in heights {
            out.push((m, y, full, h));
            y += h + gap;
        }
        if ui.get_paired() {
            let w = (full - 2.0 * gap) / 3.0;
            out.extend((0..3).map(|i| (m + i as f32 * (w + gap), y, w, 68.0)));
            y += 68.0 + gap;
        }
        out.push((m, y, full, self.window.get_panel_height() - m - y));
        out
    }
}

/// The next window made is the panel (it mustn't show in the taskbar).
static MAKING_PANEL: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Must run before the first window is made.
pub fn choose_backend() {
    #[cfg(windows)]
    {
        use slint::winit_030::winit::platform::windows::WindowAttributesExtWindows;
        // The panel is separate cards with nothing in between. Direct3D only
        // draws see-through windows by way of DirectComposition.
        std::env::set_var("WGPU_DX12_PRESENTATION_SYSTEM", "visual");
        let chosen = slint::BackendSelector::new()
            .with_winit_window_attributes_hook(|attributes| {
                if MAKING_PANEL.load(std::sync::atomic::Ordering::SeqCst) {
                    attributes.with_no_redirection_bitmap(true).with_undecorated_shadow(false).with_skip_taskbar(true)
                } else {
                    attributes
                }
            })
            .select();
        if let Err(e) = chosen {
            crate::log!("", "couldn't choose how to draw windows: {e}");
        }
    }
    #[cfg(target_os = "linux")]
    {
        use slint::winit_030::winit::platform::x11::{EventLoopBuilderExtX11, WindowAttributesExtX11, WindowType};
        let mut backend = slint::BackendSelector::new();
        // Wayland doesn't let an app say where its window goes, so the panel
        // couldn't open at its icon; nor does winit take dropped files there.
        // X11 apps can do both, on Wayland desktops as well.
        if std::env::var_os("DISPLAY").is_some() {
            let mut events = slint::winit_030::winit::event_loop::EventLoop::with_user_event();
            events.with_x11();
            backend = backend.with_winit_event_loop_builder(events).with_winit_window_attributes_hook(|attributes| {
                if MAKING_PANEL.load(std::sync::atomic::Ordering::SeqCst) {
                    attributes.with_x11_window_type(vec![WindowType::Utility])
                } else {
                    attributes
                }
            });
        }
        if let Err(e) = backend.select() {
            crate::log!("", "couldn't choose how to draw windows: {e}");
        }
    }
}

/// The panel's own events: it closes when you click elsewhere or press Esc,
/// and stays by its icon when what's in it grows.
pub fn wire(app: &Rc<RefCell<App>>) {
    use slint::winit_030::{winit::event::WindowEvent, EventResult, WinitWindowAccessor};
    let window = app.borrow().window.clone_strong();
    let a = app.clone();
    window.on_resized(move || {
        if let Ok(app) = a.try_borrow() {
            if tray::available() && app.window.window().is_visible() {
                app.place_panel();
            }
        }
    });
    let a = app.clone();
    window.on_dismiss(move || a.borrow_mut().close_panel());
    let a = app.clone();
    window.window().on_winit_window_event(move |_, event| {
        if let WindowEvent::Focused(false) = event {
            // Looked at again in a moment: opening it can take the focus away
            // and give it straight back, and that isn't a click elsewhere.
            let a = a.clone();
            Timer::single_shot(Duration::from_millis(120), move || {
                let Ok(mut app) = a.try_borrow_mut() else { return };
                let focused = app.window.window().with_winit_window(|w| w.has_focus()).unwrap_or(false);
                if !focused && app.panel_opened.is_some_and(|t| t.elapsed() > Duration::from_millis(300)) {
                    app.close_panel();
                }
            });
        }
        EventResult::Propagate
    });
    // An ordinary window (no tray): closing hides it, and says so once.
    let w = window.as_weak();
    let mut told = false;
    window.window().on_close_requested(move || {
        if let Some(w) = w.upgrade() {
            let _ = w.hide();
        }
        if !tray::available() && !told {
            told = true;
            notify::show("Bridge", "Bridge is still running", "Open it again from your apps.");
        }
        slint::CloseRequestResponse::HideWindow
    });
    // Its size is known only after something in it changed, so follow that.
    let setup = app.borrow().setup_window.clone_strong();
    let a = app.clone();
    setup.on_finished(move || {
        let mut app = a.borrow_mut();
        let _ = app.setup_window.hide();
        app.open_panel();
    });
    let a = app.clone();
    event::ON_TRAY.with(|f| {
        *f.borrow_mut() = Some(Box::new(move |action| {
            if let Ok(mut app) = a.try_borrow_mut() { app.tray_action(action); }
        }));
    });
}

/// Runs `then` as soon as the window really exists. Right after Bridge starts
/// that's a moment after show(): the event loop makes it, and until then
/// there's nothing to place or colour.
fn once_made<C: slint::ComponentHandle + 'static>(component: &C, then: impl FnOnce(&slint::winit_030::winit::window::Window) + 'static) {
    use slint::winit_030::WinitWindowAccessor;
    let component = component.clone_strong();
    let _ = slint::spawn_local(async move {
        if let Ok(w) = component.window().winit_window().await {
            then(&w);
        }
    });
}

/// Shows an ordinary window, in front, with Bridge's own title bar colour.
pub fn show<C: slint::ComponentHandle + 'static>(component: &C) {
    let _ = component.show();
    let again = component.clone_strong();
    once_made(component, move |w| {
        dress(again.window(), false);
        w.set_minimized(false);
        w.focus_window();
    });
}

/// What Slint has no property for: the title bar's colour, and for the panel
/// no frame at all, the focus, and no button in the taskbar.
fn dress(window: &slint::Window, panel: bool) {
    use slint::winit_030::WinitWindowAccessor;
    window.with_winit_window(|w| {
        #[cfg(windows)]
        {
            use slint::winit_030::winit::platform::windows::{Color, CornerPreference, WindowExtWindows};
            use slint::winit_030::winit::window::Theme;
            w.set_theme(Some(Theme::Dark));
            w.set_title_background_color(Some(Color::from_rgb(0x0f, 0x15, 0x26)));
            if panel {
                // No frame of Windows' own: each card has its corners and shadow.
                w.set_corner_preference(CornerPreference::DoNotRound);
                w.set_undecorated_shadow(false);
                w.set_border_color(None);
                w.set_skip_taskbar(true);
            }
        }
        #[cfg(target_os = "linux")]
        if panel {
            glass::skip_taskbar(w);
        }
        if panel {
            w.focus_window();
        }
    });
}
