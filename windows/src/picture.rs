//! The little picture of the phone on the panel: its own lock screen
//! wallpaper with a big stacked clock. The phone's helper reads the wallpaper
//! and sends it over Bluetooth when it has changed (LockPicture.kt); it's kept
//! here for the next start. Also the glow behind the song card.

use slint::{Image, Rgba8Pixel, SharedPixelBuffer};

#[derive(Default)]
pub struct PhonePicture {
    /// Which wallpaper this is; the phone's status names the one it has now.
    pub id: String,
    pub image: Option<Image>,
    /// Dark digits, for a picture that's nearly white.
    pub dark_clock: bool,
}

fn file() -> std::path::PathBuf {
    crate::store::data_dir().join("wallpaper.txt")
}

pub fn to_slint(img: &image::RgbaImage) -> Image {
    Image::from_rgba8(SharedPixelBuffer::<Rgba8Pixel>::clone_from_slice(img.as_raw(), img.width(), img.height()))
}

impl PhonePicture {
    pub fn load() -> PhonePicture {
        std::fs::read_to_string(file()).ok().and_then(|t| Self::parse(&t)).unwrap_or_default()
    }

    /// "<id>\t<#rrggbb>\t<base64 JPEG or nothing>", as the phone sends it.
    pub fn parse(text: &str) -> Option<PhonePicture> {
        let mut parts = text.split('\t');
        let (id, color, b64) = (parts.next()?, parts.next()?, parts.next()?);
        let rgb = u32::from_str_radix(color.strip_prefix('#')?, 16).ok()?;
        let jpeg = crate::event::base64_decode(b64.trim()).ok().filter(|j| !j.is_empty());
        // An animated wallpaper has no picture, only its main colour.
        let img = jpeg
            .and_then(|j| image::load_from_memory(&j).ok())
            .map(|i| i.into_rgba8())
            .unwrap_or_else(|| image::RgbaImage::from_pixel(2, 4, image::Rgba([(rgb >> 16) as u8, (rgb >> 8) as u8, rgb as u8, 255])));
        Some(PhonePicture { id: id.into(), dark_clock: middle_brightness(&img) > 0.85, image: Some(to_slint(&img)) })
    }

    pub fn receive(&mut self, text: &str) {
        if let Some(p) = Self::parse(text) {
            *self = p;
            let _ = std::fs::write(file(), text);
        }
    }

    /// Unpaired, or another phone: its picture isn't this one.
    pub fn forget(&mut self) {
        *self = PhonePicture::default();
        let _ = std::fs::remove_file(file());
    }
}

/// How bright the picture is where the clock goes, 0 to 1.
fn middle_brightness(img: &image::RgbaImage) -> f64 {
    let (w, h) = img.dimensions();
    let (mut sum, mut n) = (0.0, 0u32);
    for (x, y, p) in img.enumerate_pixels() {
        if x >= w / 5 && x <= w * 4 / 5 && y >= h * 28 / 100 && y <= h * 72 / 100 {
            sum += 0.2126 * p[0] as f64 + 0.7152 * p[1] as f64 + 0.0722 * p[2] as f64;
            n += 1;
        }
    }
    sum / 255.0 / n.max(1) as f64
}

/// The cover much larger than the card, blurred, and dark enough for white
/// text: what the song card has behind it.
pub fn glow(cover: &image::RgbaImage) -> Image {
    let small = image::imageops::resize(cover, 96, 96, image::imageops::FilterType::Triangle);
    let mut soft = image::imageops::blur(&small, 7.0);
    let mut middle = image::imageops::crop(&mut soft, 16, 16, 64, 64).to_image();
    for p in middle.pixels_mut() {
        for c in 0..3 {
            p[c] = (p[c] as f32 * 0.68) as u8;
        }
    }
    to_slint(&middle)
}

/// The slider's colour for covers without any, and songs without a cover.
pub const PLAIN: slint::Color = slint::Color::from_rgb_u8(224, 224, 224);

/// The colour a cover is remembered by: its strongest hue, made light enough to
/// stand on the card (which is a darkened blur of the same cover).
pub fn color(cover: &image::RgbaImage) -> slint::Color {
    let small = image::imageops::resize(cover, 32, 32, image::imageops::FilterType::Triangle);
    // 18 groups of similar hues; strong, bright pixels count most.
    let (mut weight, mut hue, mut strength) = ([0f32; 18], [0f32; 18], [0f32; 18]);
    for p in small.pixels() {
        let c = slint::Color::from_rgb_u8(p[0], p[1], p[2]).to_hsva();
        let k = c.saturation * c.saturation * c.value;
        let i = ((c.hue / 20.0) as usize).min(17);
        weight[i] += k;
        hue[i] += c.hue * k;
        strength[i] += c.saturation * k;
    }
    let i = (0..18).max_by(|a, b| weight[*a].total_cmp(&weight[*b])).unwrap_or(0);
    if weight.iter().sum::<f32>() / 1024.0 <= 0.02 {
        return PLAIN;
    }
    slint::Color::from_hsva(hue[i] / weight[i], (strength[i] / weight[i] * 0.75).min(0.55), 0.92, 1.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_covers_colour_is_its_strongest_hue() {
        let mut blue = image::RgbaImage::from_pixel(64, 64, image::Rgba([20, 20, 20, 255]));
        for (x, _, p) in blue.enumerate_pixels_mut() {
            if x > 40 {
                *p = image::Rgba([30, 80, 220, 255]);
            }
        }
        let c = color(&blue);
        assert!(c.blue() > c.red() && c.blue() > 220);
        assert_eq!(color(&image::RgbaImage::from_pixel(8, 8, image::Rgba([90, 90, 90, 255]))), PLAIN);
    }
}
