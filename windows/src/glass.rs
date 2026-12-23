//! Frosted glass for the panel: what's behind it, blurred and tinted.
//!
//! Windows' own acrylic fills a whole window, blurs far more than the Mac's
//! glass does, and can't be cut into separate cards, so Bridge blurs a picture
//! of the screen taken just before the panel opens. The panel closes as soon
//! as anything else is clicked, so what's behind hardly gets to change. The
//! picture stays in memory and goes when the panel closes.
//!
//! On Linux that works on X11. Wayland doesn't let apps see the screen: KDE
//! blurs behind a window itself when asked, GNOME has nothing, so there the
//! cards stay solid.

use image::{imageops, RgbaImage};

/// Part of the screen, in pixels: x, y, width, height.
pub type Area = (i32, i32, i32, i32);

/// What was behind the panel, shrunk (it's going to be blurred anyway).
#[derive(Clone)]
pub struct Backdrop {
    pub area: Area,
    small: RgbaImage,
}

const SHRINK: i32 = 4;
/// The cards' colour (Theme.surface).
const TINT: [f32; 3] = [22.0, 27.0, 44.0];
/// In points. Strong enough that only colours and light come through, no edges.
const BLUR: f32 = 16.0;

impl Backdrop {
    pub fn take(area: Area) -> Option<Backdrop> {
        screen::take(area, SHRINK).filter(|(a, _)| a.2 > 0 && a.3 > 0).map(|(area, small)| Backdrop { area, small })
    }

    /// The glass itself. Bright surroundings get more tint, or the text on it
    /// would be hard to read.
    pub fn glass(&self, scale: f32) -> slint::Image {
        let mut img = imageops::blur(&self.small, (BLUR * scale / SHRINK as f32).max(0.5));
        for p in img.pixels_mut() {
            let [r, g, b, _] = p.0.map(|c| c as f32);
            let light = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            let tint = 0.52 + 0.30 * light / 255.0;
            for (i, c) in [r, g, b].into_iter().enumerate() {
                // Livelier colours, as glass has, then the tint over them.
                let c = (light + (c - light) * 1.25).clamp(0.0, 255.0);
                p.0[i] = (c * (1.0 - tint) + TINT[i] * tint) as u8;
            }
            p.0[3] = 255;
        }
        crate::picture::to_slint(&img)
    }
}

#[cfg(windows)]
mod screen {
    use super::*;
    use windows::Win32::Graphics::Gdi::*;
    use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN};

    pub fn take(area: Area, shrink: i32) -> Option<(Area, RgbaImage)> {
        unsafe {
            let screen = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN));
            let area = clip(area, screen)?;
            let (w, h) = (area.2 / shrink, area.3 / shrink);
            let dc = GetDC(None);
            let mem = CreateCompatibleDC(dc);
            let bmp = CreateCompatibleBitmap(dc, w, h);
            let old = SelectObject(mem, bmp);
            SetStretchBltMode(mem, HALFTONE);
            let drawn = StretchBlt(mem, 0, 0, w, h, dc, area.0, area.1, area.2, area.3, SRCCOPY).as_bool();
            let mut info = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: w,
                    biHeight: -h, // top row first
                    biPlanes: 1,
                    biBitCount: 32,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut px = vec![0u8; (w * h * 4) as usize];
            SelectObject(mem, old);
            let lines = GetDIBits(dc, bmp, 0, h as u32, Some(px.as_mut_ptr().cast()), &mut info, DIB_RGB_COLORS);
            let _ = DeleteObject(bmp);
            let _ = DeleteDC(mem);
            ReleaseDC(None, dc);
            if !drawn || lines != h {
                return None;
            }
            for p in px.chunks_exact_mut(4) {
                p.swap(0, 2); // BGR
            }
            Some((area, RgbaImage::from_raw(w as u32, h as u32, px)?))
        }
    }
}

#[cfg(target_os = "linux")]
mod screen {
    use super::*;
    use x11rb::protocol::xproto::{ConnectionExt, ImageFormat};

    pub fn take(area: Area, shrink: i32) -> Option<(Area, RgbaImage)> {
        // Under Wayland, X11 apps only see each other: the rest would be black.
        if crate::glass::on_wayland() {
            return None;
        }
        let (conn, n) = x11rb::connect(None).ok()?;
        let root = &x11rb::connection::Connection::setup(&conn).roots[n];
        let area = clip(area, (0, 0, root.width_in_pixels as i32, root.height_in_pixels as i32))?;
        let got = conn.get_image(ImageFormat::Z_PIXMAP, root.root, area.0 as i16, area.1 as i16, area.2 as u16, area.3 as u16, !0).ok()?.reply().ok()?;
        let (w, h) = (area.2 as usize, area.3 as usize);
        if got.data.len() < w * h * 4 {
            return None; // not 32 bits a pixel
        }
        let full = RgbaImage::from_fn(area.2 as u32, area.3 as u32, |x, y| {
            let i = (y as usize * w + x as usize) * 4;
            image::Rgba([got.data[i + 2], got.data[i + 1], got.data[i], 255])
        });
        Some((area, imageops::thumbnail(&full, (area.2 / shrink) as u32, (area.3 / shrink) as u32)))
    }
}

/// The part of `a` that's on the screen.
#[allow(dead_code)]
fn clip(a: Area, s: Area) -> Option<Area> {
    let (x, y) = (a.0.max(s.0), a.1.max(s.1));
    let (r, b) = ((a.0 + a.2).min(s.0 + s.2), (a.1 + a.3).min(s.1 + s.3));
    (r - x > 8 && b - y > 8).then_some((x, y, r - x, b - y))
}

// Both requests below end with sync(): the server drops what it hasn't read
// yet when a connection closes.

#[cfg(target_os = "linux")]
fn on_wayland() -> bool {
    std::env::var_os("WAYLAND_DISPLAY").is_some() || std::env::var("XDG_SESSION_TYPE").is_ok_and(|t| t == "wayland")
}

/// KDE on Wayland: its window manager blurs behind the parts of a window
/// listed in this property. `cards` are x, y, width, height, corner radius.
#[cfg(target_os = "linux")]
pub fn ask_kde(window: &slint::winit_030::winit::window::Window, cards: &[(f32, f32, f32, f32, f32)]) -> bool {
    use slint::winit_030::winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use x11rb::protocol::xproto::{AtomEnum, ConnectionExt, PropMode};
    use x11rb::wrapper::ConnectionExt as _;
    if !on_wayland() || !std::env::var("XDG_CURRENT_DESKTOP").is_ok_and(|d| d.to_uppercase().contains("KDE")) {
        return false;
    }
    let id = match window.window_handle().map(|h| h.as_raw()) {
        Ok(RawWindowHandle::Xlib(h)) => h.window as u32,
        Ok(RawWindowHandle::Xcb(h)) => h.window.get(),
        _ => return false,
    };
    let set = || -> Option<()> {
        let (conn, _) = x11rb::connect(None).ok()?;
        let atom = conn.intern_atom(false, b"_KDE_NET_WM_BLUR_BEHIND_REGION").ok()?.reply().ok()?.atom;
        conn.change_property32(PropMode::REPLACE, id, atom, AtomEnum::CARDINAL, &region(cards)).ok()?;
        conn.sync().ok()
    };
    set().is_some()
}

/// Keeps the panel out of the taskbar and the window switcher, which winit has
/// no setting for on X11. A window that isn't showing yet states it itself;
/// for one that is, the window manager has to be asked. This does both.
#[cfg(target_os = "linux")]
pub fn skip_taskbar(window: &slint::winit_030::winit::window::Window) {
    use slint::winit_030::winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use x11rb::connection::Connection;
    use x11rb::protocol::xproto::{AtomEnum, ClientMessageEvent, ConnectionExt, EventMask, MapState, PropMode};
    use x11rb::wrapper::ConnectionExt as _;
    let id = match window.window_handle().map(|h| h.as_raw()) {
        Ok(RawWindowHandle::Xlib(h)) => h.window as u32,
        Ok(RawWindowHandle::Xcb(h)) => h.window.get(),
        _ => return,
    };
    let ask = || -> Option<()> {
        let (conn, n) = x11rb::connect(None).ok()?;
        let atom = |name: &[u8]| Some(conn.intern_atom(false, name).ok()?.reply().ok()?.atom);
        let (state, taskbar, pager) = (atom(b"_NET_WM_STATE")?, atom(b"_NET_WM_STATE_SKIP_TASKBAR")?, atom(b"_NET_WM_STATE_SKIP_PAGER")?);
        if conn.get_window_attributes(id).ok()?.reply().ok()?.map_state == MapState::UNMAPPED {
            conn.change_property32(PropMode::REPLACE, id, state, AtomEnum::ATOM, &[atom(b"_NET_WM_STATE_ABOVE")?, taskbar, pager]).ok()?;
            return conn.sync().ok();
        }
        // 1: add both; the last 1: asked by the app itself.
        let event = ClientMessageEvent::new(32, id, state, [1, taskbar, pager, 1, 0]);
        let root = conn.setup().roots[n].root;
        conn.send_event(false, root, EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY, event).ok()?;
        conn.sync().ok()
    };
    let _ = ask();
}

/// Rounded cards as plain rectangles, a pixel row at a time in the corners.
#[allow(dead_code)]
fn region(cards: &[(f32, f32, f32, f32, f32)]) -> Vec<u32> {
    let mut out = Vec::new();
    for &(x, y, w, h, r) in cards {
        let rows = r.ceil() as i32;
        for i in 0..rows {
            let up = r - i as f32 - 0.5;
            let inset = (r - (r * r - up * up).max(0.0).sqrt()).ceil();
            let row = [(x + inset) as u32, (y + i as f32) as u32, (w - 2.0 * inset) as u32, 1];
            out.extend(row);
            out.extend([row[0], (y + h - 1.0 - i as f32) as u32, row[2], 1]);
        }
        out.extend([x as u32, (y + r) as u32, w as u32, (h - 2.0 * r) as u32]);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clipped_to_the_screen() {
        assert_eq!(clip((-50, 900, 200, 400), (0, 0, 1920, 1080)), Some((0, 900, 150, 180)));
        assert_eq!(clip((3000, 0, 200, 400), (0, 0, 1920, 1080)), None);
    }

    #[test]
    fn rounded_card_covers_no_corner() {
        let rects = region(&[(10.0, 20.0, 100.0, 60.0, 20.0)]);
        let hit = |px: u32, py: u32| rects.chunks(4).any(|r| px >= r[0] && px < r[0] + r[2] && py >= r[1] && py < r[1] + r[3]);
        assert!(!hit(11, 21) && !hit(108, 78));
        assert!(hit(60, 20) && hit(10, 50) && hit(60, 79));
    }
}
