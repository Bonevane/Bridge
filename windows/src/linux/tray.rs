//! The tray icon as a StatusNotifierItem (KDE, Cinnamon, XFCE, and GNOME with
//! the AppIndicator extension). Stock GNOME shows no tray at all, so
//! [available] tells the app not to hide into something that isn't there.

use std::sync::atomic::{AtomicBool, Ordering};

use ksni::blocking::{Handle, TrayMethods};
use ksni::menu::{MenuItem, StandardItem};

use crate::event::tray;
pub use crate::event::TrayAction;

static AVAILABLE: AtomicBool = AtomicBool::new(false);

/// Whether a tray is showing Bridge's icon right now.
pub fn available() -> bool {
    AVAILABLE.load(Ordering::SeqCst)
}

struct BridgeTray;

fn item(label: &str, action: TrayAction) -> MenuItem<BridgeTray> {
    StandardItem {
        label: label.into(),
        activate: Box::new(move |_: &mut BridgeTray| tray(action)),
        ..Default::default()
    }
    .into()
}

impl ksni::Tray for BridgeTray {
    fn id(&self) -> String { "bridge".into() }
    fn title(&self) -> String { "Bridge".into() }
    // GNOME's tray extension opens the menu on a click and calls this on a
    // double click; everyone else calls it on a click.
    fn activate(&mut self, x: i32, y: i32) { tray(TrayAction::Icon(x, y, 1, 1)); }
    fn icon_pixmap(&self) -> Vec<ksni::Icon> {
        let img = image::load_from_memory(include_bytes!("../../assets/icon-32.png")).expect("tray icon png").into_rgba8();
        let (width, height) = img.dimensions();
        // ARGB, where the PNG gives RGBA.
        let data = img.into_raw().chunks_exact(4).flat_map(|p| [p[3], p[0], p[1], p[2]]).collect();
        vec![ksni::Icon { width: width as i32, height: height as i32, data }]
    }
    fn menu(&self) -> Vec<MenuItem<Self>> {
        vec![
            item("Open Bridge", TrayAction::Open),
            item("About Bridge", TrayAction::About),
            MenuItem::Separator,
            item("Quit Bridge", TrayAction::Quit),
        ]
    }
    fn watcher_online(&self) { AVAILABLE.store(true, Ordering::SeqCst); }
    fn watcher_offline(&self, _reason: ksni::OfflineReason) -> bool {
        AVAILABLE.store(false, Ordering::SeqCst);
        true // keep going: it may come back (a shell restart)
    }
}

pub struct Tray {
    _handle: Option<Handle<BridgeTray>>,
}

impl Tray {
    pub fn new() -> Tray {
        // A plain spawn fails when the desktop has no tray, which is the only
        // way to find out at the start: watcher_online is for coming *back*.
        let handle = match BridgeTray.spawn() {
            Ok(handle) => {
                AVAILABLE.store(true, Ordering::SeqCst);
                Some(handle)
            }
            Err(e) => {
                crate::log!("", "no tray on this desktop ({e}); Bridge opens as an ordinary window");
                // Keep the icon ready in case one appears (the extension gets enabled).
                BridgeTray.assume_sni_available(true).spawn().ok()
            }
        };
        Tray { _handle: handle }
    }
}
