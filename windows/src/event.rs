//! What the Bluetooth link, the tunnel and the updater tell the rest of the
//! app, shared by the Windows and Linux Bluetooth code.

use crate::protocol::{self, Kind};
use anyhow::{anyhow, Result};
use std::sync::mpsc::Sender;

/// The tray icon was clicked, or something in its menu.
#[derive(Clone, Copy, Debug)]
pub enum TrayAction {
    /// The icon itself, and where it is on the screen (x, y, width, height in pixels).
    Icon(i32, i32, i32, i32),
    Open,
    About,
    Quit,
}

thread_local! {
    /// What the UI thread does with them (set in main).
    pub static ON_TRAY: std::cell::RefCell<Option<Box<dyn Fn(TrayAction)>>> = const { std::cell::RefCell::new(None) };
}

/// Hands a tray action to the UI thread at once: a panel that opens a quarter
/// of a second after the click feels broken.
pub fn tray(action: TrayAction) {
    let _ = slint::invoke_from_event_loop(move || {
        ON_TRAY.with(|f| if let Some(f) = f.borrow().as_ref() { f(action) });
    });
}

/// What the link tells the rest of the app.
#[derive(Debug)]
pub enum Event {
    Searching,
    Linked,
    Dropped(String),
    Notification(protocol::PhoneNotification),
    /// A mirrored notification left the phone (read, swiped, answered there).
    NotificationRemoved(u32),
    /// Now Playing changed (see protocol::parse_media).
    Media(std::collections::HashMap<String, String>),
    /// Album art: key and JPEG bytes.
    Art { key: String, jpeg: Vec<u8> },
    /// From a toast (notify.rs): reply typed, or swiped away.
    ToastReply { id: u32, text: String },
    /// A toast's Copy code button.
    ToastCopy(String),
    /// The phone's answer to "codes" (see protocol::Kind::Codes).
    Codes(String),
    ToastDismissed(u32),
    /// The phone's lock screen wallpaper (picture.rs).
    Wallpaper(String),
    /// An app icon the phone sent: package and PNG bytes.
    Icon { package: String, png: Vec<u8> },
    Clipboard(String),
    Status(std::collections::HashMap<String, String>),
    /// From the tunnel thread: which Connect attempt, and START's reply or why it failed.
    Connected(u32, Result<String, String>),
    /// Set up over USB (usb.rs): a step started, then the outcome.
    UsbProgress(i32, String),
    /// The pairing, and what didn't quite work (empty if everything did).
    UsbDone(Result<(crate::store::Credentials, String), String>),
    /// How "Report a problem" went.
    ReportSent(crate::report::Outcome),
    /// After setup, while it's still plugged in: whether the phone's Bluetooth is on.
    PhoneBluetooth(bool),
    /// "Show" on the notification about a download.
    ShowFolder(std::path::PathBuf),
    /// Phone files (files.rs): a folder listing, transfer progress, and the outcome.
    FilesListed(Result<(String, Vec<crate::files::Entry>), String>),
    /// A whole-phone search: where it started, and what matched.
    FilesFound(Result<(String, Vec<crate::files::Entry>), String>),
    /// Transfer progress: what's moving, and how far (0.0 to 1.0).
    FileProgress(String, f32),
    FileDone(Result<String, String>),
    /// The phone is paired (bonded) in Windows' Bluetooth settings, which
    /// breaks the link: Bridge connects unpaired, and encrypts by itself.
    PairedInWindows { name: String, address: u64 },
    /// The outcome of unpairing it for the user.
    UnpairedInWindows(Result<String, String>),
    /// The mirroring watchdog's ping: the phone's answer to STATUS, if any.
    SessionPing(Option<String>),
    /// A phone window's streams are open, or why not (which start it was, see phone_windows.rs).
    StreamReady(u32, Result<Started, String>),
    /// The video of an app's window ended (which start it was): whether the app
    /// itself closed or moved to the phone's own screen, and why it ended.
    AppVideoEnded(u32, bool, String),
    /// Getting a lost phone back: which attempt, and what's next.
    Reconnect(u32, ReconnectStep),
    /// The apps that can have a window of their own: package and name.
    AppsListed(Result<Vec<(String, String)>, String>),
    /// A picture copied on the phone (PNG or JPEG bytes).
    PhonePicture(Vec<u8>),
    /// Ctrl+V with a picture on the clipboard, in the phone window with this number.
    PastePicture(u32),
    PicturePasted(u32, Result<(), String>),
    /// A preview for a file in Phone files: its path, and the picture (none if there isn't one).
    Preview(String, Option<Picture>),
    /// Files shared to Bridge on the phone are waiting there; and how collecting them went.
    SharedWaiting,
    /// Part of a picture copied on the phone, over Bluetooth.
    PicturePart(Vec<u8>),
    /// This computer's copied picture, ready for the phone: its type and bytes.
    #[cfg_attr(target_os = "linux", allow(dead_code))]
    PictureReady(&'static str, Vec<u8>),
    SharedDone(Result<Vec<std::path::PathBuf>, String>),
    /// A new folder for files from the phone was picked.
    DownloadFolder(std::path::PathBuf),
    /// A toast's Open on phone button.
    ToastOpen(u32),
    /// The phone window's "Phone files" button.
    OpenFiles,
    /// This PC's Bluetooth radio: Some(on) when known, None if it has none.
    Radio(Option<bool>),
    /// The updater (updater.rs): what a check found, and every step after.
    UpdateChecked(crate::updater::Checked),
    UpdateState(crate::updater::State),
    /// The new version was started after an update: did it come up?
    UpdateLaunched(Result<(), String>),
    /// This PC is about to sleep, or has woken (power.rs).
    PcSleeping,
    PcAwake,
}

/// A session in an event (it has no Debug of its own, and needs none).
pub struct Started(pub std::sync::Arc<crate::session::Session>);
impl std::fmt::Debug for Started {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { f.write_str("Started") }
}

/// RGBA pixels, ready to show.
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
}
impl std::fmt::Debug for Picture {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { write!(f, "Picture({}x{})", self.width, self.height) }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ReconnectStep {
    /// The tunnel reaches nobody: start a new one (only the UI thread may).
    NewTunnel,
    /// The phone answers and its helper runs.
    Back,
    /// The phone ended it on purpose: "Stop mirroring", a pause, USB debugging off.
    EndedByPhone,
    GaveUp,
}

/// A decrypted message from the phone, passed on as an event.
pub fn deliver(kind: Kind, message: Vec<u8>, events: &Sender<Event>) {
    if kind == Kind::Picture {
        let _ = events.send(Event::PicturePart(message));
        return;
    }
    let text = String::from_utf8_lossy(&message).into_owned();
    match kind {
        Kind::Notification => {
            if let Some(n) = protocol::parse_notification(&text) {
                let _ = events.send(Event::Notification(n));
            }
        }
        Kind::Removed => {
            if let Ok(id) = text.trim().parse() {
                let _ = events.send(Event::NotificationRemoved(id));
            }
        }
        Kind::Media => {
            let _ = events.send(Event::Media(protocol::parse_media(&text)));
        }
        Kind::Art => {
            if let Some((key, b64)) = text.split_once('\t') {
                if let Ok(jpeg) = base64_decode(b64) {
                    let _ = events.send(Event::Art { key: key.to_string(), jpeg });
                }
            }
        }
        Kind::Icon => {
            if let Some((package, b64)) = text.split_once('\t') {
                if let Ok(png) = base64_decode(b64) {
                    let _ = events.send(Event::Icon { package: package.to_string(), png });
                }
            }
        }
        Kind::Wallpaper => {
            let _ = events.send(Event::Wallpaper(text));
        }
        Kind::Codes => {
            let _ = events.send(Event::Codes(text));
        }
        Kind::Clipboard => {
            let _ = events.send(Event::Clipboard(text));
        }
        Kind::Status => {
            let _ = events.send(Event::Status(protocol::parse_status(&text)));
        }
        Kind::Shared => {
            let _ = events.send(Event::SharedWaiting);
        }
        Kind::Ping | Kind::Command | Kind::Auth | Kind::Picture => {}
    }
}

/// Standard base64, no dependency needed for one use.
pub(crate) fn base64_decode(text: &str) -> Result<Vec<u8>> {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = Vec::with_capacity(text.len() * 3 / 4);
    let mut acc = 0u32;
    let mut bits = 0;
    for c in text.bytes() {
        if c == b'=' { break; }
        let v = T.iter().position(|&t| t == c).ok_or_else(|| anyhow!("bad base64"))? as u32;
        acc = (acc << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
            acc &= (1 << bits) - 1;
        }
    }
    Ok(out)
}
