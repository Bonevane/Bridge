//! Tells the app when this PC goes to sleep and wakes up (see the Windows
//! power.rs for why the Bluetooth link is let go of first).
//!
//! systemd-logind announces both on the system bus. It doesn't wait for anyone
//! unless asked to, so Bridge holds a "delay" lock: sleep waits until the lock
//! is dropped, which is as soon as the link is down (logind caps the wait at 5
//! seconds by default). Without logind the link simply stays up in sleep.

use std::sync::mpsc::Sender;
use std::sync::Mutex;
use zbus::blocking::{Connection, Proxy};
use zbus::zvariant::OwnedFd;

use crate::ble::Event;

/// Sleep waits for as long as this is open.
static LOCK: Mutex<Option<OwnedFd>> = Mutex::new(None);

/// The link is down: let the PC sleep now.
pub fn ready_to_sleep() {
    LOCK.lock().unwrap().take();
}

fn hold(logind: &Proxy) {
    match logind.call("Inhibit", &("sleep", "Bridge", "Letting go of the phone", "delay")) {
        Ok(lock) => *LOCK.lock().unwrap() = Some(lock),
        Err(e) => crate::log!("bluetooth", "can't delay sleep to let go of the phone: {e}"),
    }
}

fn run(events: &Sender<Event>) -> zbus::Result<()> {
    let connection = Connection::system()?;
    let logind = Proxy::new(
        &connection,
        "org.freedesktop.login1",
        "/org/freedesktop/login1",
        "org.freedesktop.login1.Manager",
    )?;
    let changes = logind.receive_signal("PrepareForSleep")?;
    hold(&logind);
    for change in changes {
        let Ok(sleeping) = change.body().deserialize::<bool>() else { continue };
        if !sleeping {
            hold(&logind); // for next time
        }
        let _ = events.send(if sleeping { Event::PcSleeping } else { Event::PcAwake });
    }
    Ok(())
}

/// Starts reporting sleep and wake to `events` for the life of the app.
pub fn watch(events: Sender<Event>) {
    std::thread::spawn(move || {
        if let Err(e) = run(&events) {
            crate::log!("bluetooth", "couldn't watch for sleep (the link stays up while the PC sleeps): {e}");
        }
    });
}

/// Whether the screen is locked, as far as the desktop tells logind.
pub fn locked() -> bool {
    use std::sync::OnceLock;
    static SESSION: OnceLock<Option<Proxy<'static>>> = OnceLock::new();
    SESSION
        .get_or_init(|| {
            Proxy::new(&Connection::system().ok()?, "org.freedesktop.login1", "/org/freedesktop/login1/session/auto", "org.freedesktop.login1.Session").ok()
        })
        .as_ref()
        .and_then(|s| {
            let props: std::collections::HashMap<String, zbus::zvariant::OwnedValue> = s
                .connection()
                .call_method(Some("org.freedesktop.login1"), "/org/freedesktop/login1/session/auto", Some("org.freedesktop.DBus.Properties"), "GetAll", &("org.freedesktop.login1.Session",))
                .ok()?
                .body()
                .deserialize()
                .ok()?;
            bool::try_from(props.get("LockedHint")?.try_clone().ok()?).ok()
        })
        .unwrap_or(false)
}
