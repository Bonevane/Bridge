//! Where the panel opens: beside the tray icon, clear of the taskbar,
//! whichever edge of the screen that's on.

/// x, y, width, height in pixels.
pub type Rect = (i32, i32, i32, i32);

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Side {
    Left,
    Top,
    Right,
    Bottom,
}

/// The edge the taskbar with this icon is on. `free` is the part of the
/// screen that taskbars leave to windows.
fn side(icon: Rect, screen: Rect, free: Rect) -> Side {
    let (cx, cy) = (icon.0 + icon.2 / 2, icon.1 + icon.3 / 2);
    let taken = [
        (Side::Left, free.0 - screen.0),
        (Side::Top, free.1 - screen.1),
        (Side::Right, screen.0 + screen.2 - free.0 - free.2),
        (Side::Bottom, screen.1 + screen.3 - free.1 - free.3),
    ];
    // How far the icon is into each edge's strip: normally it's in one.
    let inside = [free.0 - cx, free.1 - cy, cx - free.0 - free.2 + 1, cy - free.1 - free.3 + 1];
    if let Some(i) = (0..4).filter(|&i| taken[i].1 > 0 && inside[i] > 0).max_by_key(|&i| inside[i]) {
        return taken[i].0;
    }
    // In the pop-up with the hidden icons: the taskbar it belongs to.
    if let Some(&(side, _)) = taken.iter().filter(|(_, size)| *size > 0).max_by_key(|(_, size)| *size) {
        return side;
    }
    // A taskbar that hides itself takes nothing: the nearest edge.
    let far = [cx - screen.0, cy - screen.1, screen.0 + screen.2 - cx, screen.1 + screen.3 - cy];
    let near = (0..4).min_by_key(|&i| far[i]).unwrap();
    taken[near].0
}

/// The top left corner for something `size` big, `gap` away from the taskbar
/// and the screen's edges. No icon known: the end of the taskbar, where the
/// tray is.
pub fn beside(icon: Option<Rect>, screen: Rect, free: Rect, size: (i32, i32), gap: i32) -> (i32, i32) {
    let (w, h) = size;
    // Clear of the icon as well: a taskbar that hides itself takes no space,
    // and the pop-up with the hidden icons stands in front of the taskbar.
    let clear = icon.unwrap_or((free.0 + free.2, free.1 + free.3, 0, 0));
    let side = match icon {
        Some(icon) => side(icon, screen, free),
        None => side((screen.0 + screen.2 - 1, screen.1 + screen.3 - 1, 0, 0), screen, free),
    };
    let (cx, cy) = (clear.0 + clear.2 / 2, clear.1 + clear.3 / 2);
    let (left, top) = (free.0 + gap, free.1 + gap);
    let (right, bottom) = (free.0 + free.2 - w - gap, free.1 + free.3 - h - gap);
    let (x, y) = match side {
        Side::Left => (if icon.is_some() { left.max(clear.0 + clear.2 + gap) } else { left }, cy - h / 2),
        Side::Right => (right.min(clear.0 - w - gap), cy - h / 2),
        Side::Top => (cx - w / 2, if icon.is_some() { top.max(clear.1 + clear.3 + gap) } else { top }),
        Side::Bottom => (cx - w / 2, bottom.min(clear.1 - h - gap)),
    };
    // Taller than the screen: the top matters most.
    (x.min(right).max(left), y.min(bottom).max(top))
}

/// The part of a screen its taskbars leave free.
#[cfg(windows)]
pub fn free_part(screen: Rect) -> Rect {
    use windows::Win32::Foundation::POINT;
    use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MonitorFromPoint, MONITORINFO, MONITOR_DEFAULTTONEAREST};
    let mut info = MONITORINFO { cbSize: std::mem::size_of::<MONITORINFO>() as u32, ..Default::default() };
    unsafe {
        let middle = POINT { x: screen.0 + screen.2 / 2, y: screen.1 + screen.3 / 2 };
        if !GetMonitorInfoW(MonitorFromPoint(middle, MONITOR_DEFAULTTONEAREST), &mut info).as_bool() {
            return screen;
        }
    }
    let r = info.rcWork;
    (r.left, r.top, r.right - r.left, r.bottom - r.top)
}

/// On Linux it's one rectangle for the whole desktop, so with several screens
/// only the part on this one counts.
#[cfg(target_os = "linux")]
pub fn free_part(screen: Rect) -> Rect {
    use x11rb::protocol::xproto::{AtomEnum, ConnectionExt};
    let area = || -> Option<Rect> {
        let (conn, n) = x11rb::connect(None).ok()?;
        let root = x11rb::connection::Connection::setup(&conn).roots[n].root;
        let atom = conn.intern_atom(true, b"_NET_WORKAREA").ok()?.reply().ok()?.atom;
        let v: Vec<u32> = conn.get_property(false, root, atom, AtomEnum::CARDINAL, 0, 4).ok()?.reply().ok()?.value32()?.collect();
        let [x, y, w, h] = v[..] else { return None };
        let (l, t) = (screen.0.max(x as i32), screen.1.max(y as i32));
        let (r, b) = ((screen.0 + screen.2).min((x + w) as i32), (screen.1 + screen.3).min((y + h) as i32));
        (r - l > screen.2 / 2 && b - t > screen.3 / 2).then_some((l, t, r - l, b - t))
    };
    area().unwrap_or(screen)
}

#[cfg(test)]
mod tests {
    use super::*;
    const SCREEN: Rect = (0, 0, 1920, 1080);
    const PANEL: (i32, i32) = (320, 500);

    /// Never over the taskbar, never off the screen.
    fn check(icon: Rect, free: Rect) -> (i32, i32) {
        let (x, y) = beside(Some(icon), SCREEN, free, PANEL, 10);
        assert!(x >= free.0 + 10 && y >= free.1 + 10, "{x} {y}");
        assert!(x + PANEL.0 <= free.0 + free.2 - 10 && y + PANEL.1 <= free.1 + free.3 - 10, "{x} {y}");
        (x, y)
    }

    #[test]
    fn taskbar_on_each_side() {
        assert_eq!(check((1700, 1040, 24, 40), (0, 0, 1920, 1032)), (1552, 522));
        assert_eq!(check((1500, 4, 24, 40), (0, 48, 1920, 1032)), (1352, 58));
        assert_eq!(check((12, 900, 24, 24), (48, 0, 1872, 1080)), (58, 570));
        assert_eq!(check((1884, 700, 24, 24), (0, 0, 1872, 1080)), (1542, 462));
    }

    #[test]
    fn icon_in_the_hidden_icons_popup() {
        assert_eq!(check((1650, 960, 40, 40), (0, 0, 1920, 1032)).1, 450);
        assert_eq!(check((80, 960, 40, 40), (48, 0, 1872, 1080)).0, 130);
    }

    #[test]
    fn taskbar_that_hides_itself() {
        let (_, y) = beside(Some((1700, 1040, 24, 40)), SCREEN, SCREEN, PANEL, 10);
        assert_eq!(y + PANEL.1 + 10, 1040);
        let (x, _) = beside(Some((8, 900, 32, 32)), SCREEN, SCREEN, PANEL, 10);
        assert_eq!(x, 50);
    }

    #[test]
    fn icon_unknown() {
        assert_eq!(beside(None, SCREEN, (0, 0, 1920, 1032), PANEL, 10), (1590, 522));
        assert_eq!(beside(None, SCREEN, (0, 48, 1920, 1032), PANEL, 10), (1590, 58));
        assert_eq!(beside(None, SCREEN, (48, 0, 1872, 1080), PANEL, 10), (58, 570));
    }

    #[test]
    fn second_screen_to_the_left() {
        let (screen, free) = ((-1920, 0, 1920, 1080), (-1920, 0, 1920, 1032));
        assert_eq!(beside(Some((-200, 1040, 24, 40)), screen, free, PANEL, 10), (-348, 522));
    }
}
