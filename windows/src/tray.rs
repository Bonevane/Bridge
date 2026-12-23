//! The tray icon. A click opens the panel above it; a right click has a small
//! menu: Open, About, Quit.

use tray_icon::menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem};
use tray_icon::{MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};

use crate::event::tray;
pub use crate::event::TrayAction;

/// Windows always has a tray; on Linux it depends on the desktop.
pub fn available() -> bool {
    true
}

/// The navy square with the white mark (assets/icon-32.png, from make-icons.sh).
fn icon() -> tray_icon::Icon {
    let img = image::load_from_memory(include_bytes!("../assets/icon-32.png")).expect("tray icon png").into_rgba8();
    let (w, h) = img.dimensions();
    tray_icon::Icon::from_rgba(img.into_raw(), w, h).expect("icon")
}

pub struct Tray {
    _icon: TrayIcon,
}

impl Tray {
    pub fn new() -> Tray {
        let menu = Menu::new();
        let open = MenuItem::new("Open Bridge", true, None);
        let about = MenuItem::new("About Bridge", true, None);
        let quit = MenuItem::new("Quit Bridge", true, None);
        let _ = menu.append_items(&[&open, &about, &PredefinedMenuItem::separator(), &quit]);
        let (open, about, quit) = (open.id().clone(), about.id().clone(), quit.id().clone());
        MenuEvent::set_event_handler(Some(move |e: MenuEvent| {
            if e.id == open {
                tray(TrayAction::Open);
            } else if e.id == about {
                tray(TrayAction::About);
            } else if e.id == quit {
                tray(TrayAction::Quit);
            }
        }));
        TrayIconEvent::set_event_handler(Some(|e: TrayIconEvent| {
            if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, rect, .. } = e {
                tray(TrayAction::Icon(rect.position.x as i32, rect.position.y as i32, rect.size.width as i32, rect.size.height as i32));
            }
        }));
        let _icon = TrayIconBuilder::new()
            .with_menu(Box::new(menu))
            .with_menu_on_left_click(false)
            .with_tooltip("Bridge")
            .with_icon(icon())
            .build()
            .expect("tray icon");
        Tray { _icon }
    }
}
