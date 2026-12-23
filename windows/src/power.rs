//! Tells the app when this PC goes to sleep and wakes up, so the Bluetooth
//! link can be let go of first (see App::on_power).
//!
//! The Mac showed why: a sleeping computer that keeps the link up is woken by
//! every message from the phone (about 800 times in two days with the lid
//! shut), and its watchdog, running only in those brief wakes, kept "missing"
//! the phone and redialling it. Windows holds the link on purpose here
//! (ble.rs asks it to keep the connection), so it would do the same.
//!
//! RegisterSuspendResumeNotification with a callback needs no window; the
//! callback runs on a system thread and only forwards an event.

use std::sync::mpsc::Sender;
use std::sync::Mutex;
use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::Power::{RegisterSuspendResumeNotification, DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS, HPOWERNOTIFY};
use windows::Win32::UI::WindowsAndMessaging::{DEVICE_NOTIFY_CALLBACK, PBT_APMRESUMEAUTOMATIC, PBT_APMSUSPEND};

use crate::ble::Event;

static EVENTS: Mutex<Option<Sender<Event>>> = Mutex::new(None);

unsafe extern "system" fn on_power(_context: *const core::ffi::c_void, kind: u32, _setting: *const core::ffi::c_void) -> u32 {
    let event = match kind {
        PBT_APMSUSPEND => Some(Event::PcSleeping),
        // Sent on every resume, including ones nobody is sitting at; the link
        // is cheap to bring back and goes again with the next suspend.
        PBT_APMRESUMEAUTOMATIC => Some(Event::PcAwake),
        _ => None,
    };
    if let (Some(event), Some(tx)) = (event, EVENTS.lock().unwrap().as_ref()) {
        let _ = tx.send(event);
    }
    0
}

/// Starts reporting sleep and wake to `events` for the life of the app.
pub fn watch(events: Sender<Event>) {
    *EVENTS.lock().unwrap() = Some(events);
    // Windows keeps a pointer to this, so it must never move or be freed.
    let params: &'static mut DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS =
        Box::leak(Box::new(DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS { Callback: Some(on_power), Context: std::ptr::null_mut() }));
    let registered: windows::core::Result<HPOWERNOTIFY> =
        unsafe { RegisterSuspendResumeNotification(HANDLE(params as *mut _ as *mut _), DEVICE_NOTIFY_CALLBACK) };
    if let Err(e) = registered {
        crate::log!("bluetooth", "couldn't watch for sleep (the link stays up while the PC sleeps): {e}");
    }
}

/// Whether this PC is locked. (Not by asking for the input desktop: that also
/// fails while a "Do you want to allow this app…" prompt is up.)
pub fn locked() -> bool {
    use windows::Win32::System::RemoteDesktop::{
        WTSFreeMemory, WTSQuerySessionInformationW, WTSSessionInfoEx, WTSINFOEXW, WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION,
    };
    const LOCKED: i32 = 0; // WTS_SESSIONSTATE_LOCK
    unsafe {
        let mut data = windows::core::PWSTR::null();
        let mut len = 0u32;
        if WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION, WTSSessionInfoEx, &mut data, &mut len).is_err() || data.is_null() {
            return false;
        }
        let info = &*(data.0 as *const WTSINFOEXW);
        let locked = len as usize >= std::mem::size_of::<WTSINFOEXW>() && info.Level == 1 && info.Data.WTSInfoExLevel1.SessionFlags == LOCKED;
        WTSFreeMemory(data.0 as *mut _);
        locked
    }
}
