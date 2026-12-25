//! Clipboard both ways. Windows has a proper change listener, but polling the
//! clipboard *sequence number* every half second is simpler, costs nothing,
//! and needs no window to receive messages on. Linux has no such number, so
//! there the text itself is compared.

use anyhow::{anyhow, bail, Context, Result};
use arboard::{Clipboard, ImageData};

use crate::event::Picture;

pub struct Watcher {
    #[cfg(windows)]
    last_seq: u32,
    /// Kept for good on Linux: there, text stays pasteable only as long as
    /// the program that copied it holds the clipboard open.
    #[cfg(target_os = "linux")]
    clipboard: Option<Clipboard>,
    /// The last text we put on the clipboard ourselves (or sent), so a
    /// change that is just our own write isn't echoed back to the phone.
    pub last_synced: Option<String>,
    /// Set by poll() when it was a picture. Windows only: on Linux, finding out
    /// would mean fetching the whole picture twice a second.
    pub picture_copied: bool,
}

#[cfg(windows)]
fn sequence() -> u32 {
    unsafe { windows::Win32::System::DataExchange::GetClipboardSequenceNumber() }
}

#[cfg(windows)]
impl Watcher {
    pub fn new() -> Self {
        Watcher { last_seq: sequence(), last_synced: None, picture_copied: false }
    }

    /// Returns new text if the clipboard changed to something we didn't write.
    pub fn poll(&mut self) -> Option<String> {
        let seq = sequence();
        if seq == self.last_seq {
            return None;
        }
        self.last_seq = seq;
        let mut clipboard = Clipboard::new().ok()?;
        let Ok(text) = clipboard.get_text() else {
            self.picture_copied = has_picture(&mut clipboard);
            self.last_synced = None; // the same text again would be news now
            return None;
        };
        if text.is_empty() || self.last_synced.as_deref() == Some(text.as_str()) {
            return None;
        }
        self.last_synced = Some(text.clone());
        Some(text)
    }

    /// Text from the phone: put it on the clipboard without echoing it back.
    pub fn set(&mut self, text: &str) {
        self.last_synced = Some(text.to_string());
        if let Ok(mut c) = Clipboard::new() {
            let _ = c.set_text(text);
        }
        self.last_seq = sequence();
    }

    /// A picture from the phone.
    pub fn set_picture(&mut self, p: Picture) {
        if let Ok(mut c) = Clipboard::new() {
            let _ = c.set_image(ImageData { width: p.width as usize, height: p.height as usize, bytes: p.rgba.into() });
        }
        self.last_seq = sequence();
    }
}

#[cfg(target_os = "linux")]
impl Watcher {
    pub fn new() -> Self {
        let mut clipboard = Clipboard::new().map_err(|e| crate::log!("clipboard", "no clipboard: {e}")).ok();
        // What's there already was copied before Bridge started: not news.
        let last_synced = clipboard.as_mut().and_then(|c| c.get_text().ok());
        Watcher { clipboard, last_synced, picture_copied: false }
    }

    /// Returns new text if the clipboard changed to something we didn't write.
    pub fn poll(&mut self) -> Option<String> {
        let text = self.clipboard.as_mut()?.get_text().ok()?;
        if text.is_empty() || self.last_synced.as_deref() == Some(text.as_str()) {
            return None;
        }
        self.last_synced = Some(text.clone());
        // A copied file comes with its path as text, which is no use on the phone.
        if self.clipboard.as_mut().is_some_and(|c| !copied_files(c).is_empty()) {
            return None;
        }
        Some(text)
    }

    /// Text from the phone: put it on the clipboard without echoing it back.
    pub fn set(&mut self, text: &str) {
        self.last_synced = Some(text.to_string());
        if let Some(c) = self.clipboard.as_mut() {
            let _ = c.set_text(text);
        }
    }
    /// A picture from the phone.
    pub fn set_picture(&mut self, p: Picture) {
        if let Some(c) = self.clipboard.as_mut() {
            let _ = c.set_image(ImageData { width: p.width as usize, height: p.height as usize, bytes: p.rgba.into() });
        }
    }
}

fn copied_files(c: &mut Clipboard) -> Vec<std::path::PathBuf> {
    c.get().file_list().unwrap_or_default()
}

/// Whether what's copied is a picture: one from an app, or a picture file from
/// the file manager. With several files, the first one counts, as on the Mac.
pub fn has_picture(c: &mut Clipboard) -> bool {
    match copied_files(c).first() {
        Some(file) => image::ImageFormat::from_path(file).is_ok_and(|f| f.reading_enabled()) || by_the_system(file),
        None => c.get_image().is_ok(),
    }
}

/// A picture file's bytes → pixels, the right way up: photos often keep their
/// rotation as a note beside the pixels.
fn upright(bytes: &[u8]) -> Result<image::DynamicImage> {
    use image::ImageDecoder;
    let mut decoder = image::ImageReader::new(std::io::Cursor::new(bytes)).with_guessed_format()?.into_decoder()?;
    let turn = decoder.orientation().unwrap_or(image::metadata::Orientation::NoTransforms);
    let mut picture = image::DynamicImage::from_decoder(decoder)?;
    picture.apply_orientation(turn);
    Ok(picture)
}

/// Formats Bridge can't read itself, but the system may: an iPhone's photos,
/// most of all. On Windows that takes Microsoft's extensions from the Store,
/// which many PCs have; on Linux the loaders that the desktop's own picture
/// viewer uses.
fn by_the_system(file: &std::path::Path) -> bool {
    let kind = file.extension().map(|e| e.to_string_lossy().to_ascii_lowercase()).unwrap_or_default();
    ["heic", "heif", "avif"].contains(&kind.as_str()) || (cfg!(target_os = "linux") && kind == "svg")
}

#[cfg(windows)]
fn system_decode(file: &std::path::Path) -> Result<image::DynamicImage> {
    use windows::core::HSTRING;
    use windows::Win32::Foundation::GENERIC_READ;
    use windows::Win32::Graphics::Imaging::{
        CLSID_WICImagingFactory, GUID_WICPixelFormat32bppRGBA, IWICImagingFactory, WICBitmapDitherTypeNone, WICBitmapPaletteTypeCustom, WICDecodeMetadataCacheOnDemand,
    };
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED); // already done here is fine, either way
        let factory: IWICImagingFactory = CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER)?;
        let decoder = factory
            .CreateDecoderFromFilename(&HSTRING::from(file.as_os_str()), None, GENERIC_READ, WICDecodeMetadataCacheOnDemand)
            .map_err(|_| anyhow!("Windows can't open this kind of picture. \"HEIF Image Extensions\" from the Microsoft Store adds it"))?;
        let rgba = factory.CreateFormatConverter()?;
        rgba.Initialize(&decoder.GetFrame(0)?, &GUID_WICPixelFormat32bppRGBA, WICBitmapDitherTypeNone, None, 0.0, WICBitmapPaletteTypeCustom)?;
        let (mut w, mut h) = (0, 0);
        rgba.GetSize(&mut w, &mut h)?;
        let mut pixels = vec![0u8; w as usize * h as usize * 4];
        rgba.CopyPixels(std::ptr::null(), w * 4, &mut pixels)?;
        Ok(image::DynamicImage::ImageRgba8(image::RgbaImage::from_raw(w, h, pixels).context("the picture is damaged")?))
    }
}

/// The programs that make the previews in the desktop's file manager.
#[cfg(target_os = "linux")]
fn system_decode(file: &std::path::Path) -> Result<image::DynamicImage> {
    let out = crate::store::data_dir().join("copied-picture.png");
    let (from, to) = (file.as_os_str(), out.as_os_str());
    let tries: [(&str, Vec<&std::ffi::OsStr>); 4] = [
        ("gdk-pixbuf-thumbnailer", vec!["-s".as_ref(), "2560".as_ref(), from, to]),
        ("heif-convert", vec![from, to]),
        ("rsvg-convert", vec!["-w".as_ref(), "1600".as_ref(), "--keep-aspect-ratio".as_ref(), "-o".as_ref(), to, from]),
        ("magick", vec![from, to]),
    ];
    for (program, args) in tries {
        let _ = std::fs::remove_file(&out);
        let ran = std::process::Command::new(program).args(args).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status();
        if ran.is_ok_and(|s| s.success()) {
            if let Ok(png) = std::fs::read(&out) {
                let _ = std::fs::remove_file(&out);
                return upright(&png);
            }
        }
    }
    let _ = std::fs::remove_file(&out);
    bail!("this computer can't open that kind of picture")
}

/// A picture from the phone → pixels.
pub fn decode_picture(bytes: &[u8]) -> Result<Picture> {
    let rgba = upright(bytes)?.into_rgba8();
    let (width, height) = rgba.dimensions();
    Ok(Picture { width, height, rgba: rgba.into_raw() })
}

/// The picture on this computer's clipboard.
fn copied_image() -> Result<image::DynamicImage> {
    let mut clipboard = Clipboard::new()?;
    if let Some(file) = copied_files(&mut clipboard).first() {
        let file = file.clone();
        return upright(&std::fs::read(&file)?).or_else(|e| if by_the_system(&file) { system_decode(&file) } else { Err(e) });
    }
    let copied = clipboard.get_image().map_err(|_| anyhow!("there's no picture on the clipboard"))?;
    let (w, h) = (copied.width as u32, copied.height as u32);
    let buffer = image::RgbaImage::from_raw(w, h, copied.bytes.into_owned()).context("the picture is damaged")?;
    Ok(image::DynamicImage::ImageRgba8(buffer))
}

/// The copied picture, light enough for Bluetooth: seconds rather than a minute.
#[cfg(windows)]
pub fn light_picture() -> Result<(&'static str, Vec<u8>)> {
    const LIMIT: usize = 100_000;
    let mut picture = copied_image()?;
    if picture.width() as usize * picture.height() as usize <= 1_500_000 {
        let mut png = std::io::Cursor::new(Vec::new());
        picture.write_to(&mut png, image::ImageFormat::Png)?;
        if png.get_ref().len() <= LIMIT {
            return Ok(("image/png", png.into_inner()));
        }
    }
    let mut jpeg = Vec::new();
    for (side, quality) in [(1600, 78), (1280, 68), (1000, 58)] {
        if picture.width().max(picture.height()) > side {
            picture = picture.resize(side, side, image::imageops::FilterType::Triangle);
        }
        jpeg.clear();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, quality).encode_image(&picture.to_rgb8())?;
        if jpeg.len() <= LIMIT {
            break;
        }
    }
    Ok(("image/jpeg", jpeg))
}

/// The copied picture made ready to paste: its type and bytes, at most 2560 px
/// and small enough not to take minutes.
fn copied_picture() -> Result<(&'static str, Vec<u8>)> {
    let mut picture = copied_image()?;
    let (w, h) = (picture.width(), picture.height());
    if w.max(h) > 2560 {
        picture = picture.resize(2560, 2560, image::imageops::FilterType::Triangle);
    }
    let mut png = std::io::Cursor::new(Vec::new());
    picture.write_to(&mut png, image::ImageFormat::Png)?;
    // Screenshots of text are sharper, and often smaller, as PNG.
    if png.get_ref().len() < 600_000 {
        return Ok(("image/png", png.into_inner()));
    }
    let mut jpeg = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 85).encode_image(&picture.to_rgb8())?;
    Ok(("image/jpeg", jpeg))
}

/// Puts this computer's copied picture on the phone's clipboard. Blocking.
pub fn send_picture(secret: &str) -> Result<()> {
    let (mime, bytes) = copied_picture()?;
    let mut s = crate::tunnel::Stream::open(secret, std::time::Duration::from_secs(60))?;
    s.write_all(format!("IMGS {} {mime}\n", bytes.len()).as_bytes())?;
    for chunk in bytes.chunks(64 * 1024) {
        s.write_all(chunk)?;
    }
    let reply = s.read_line()?;
    s.close();
    match reply {
        r if r.starts_with("OK") => Ok(()),
        r if r.contains("unknown") => bail!("update Bridge on the phone first"),
        r => bail!("phone: {r}"),
    }
}

/// Pictures copied on the phone, for as long as this lives. scrcpy's clipboard
/// carries only text, so they have a stream of their own (IMGR).
pub struct PhonePictures {
    stream: std::sync::Arc<std::sync::Mutex<(bool, Option<crate::tunnel::Stream>)>>,
}

impl PhonePictures {
    pub fn start(secret: String, events: std::sync::mpsc::Sender<crate::event::Event>) -> Self {
        let stream = std::sync::Arc::new(std::sync::Mutex::new((false, None)));
        let shared = stream.clone();
        std::thread::spawn(move || {
            let _ = (|| -> Result<()> {
                let mut s = crate::tunnel::Stream::open(&secret, std::time::Duration::from_secs(30))?;
                {
                    let mut slot = shared.lock().unwrap();
                    if slot.0 {
                        return Ok(()); // stopped meanwhile
                    }
                    slot.1 = Some(s.try_clone_for_read()?);
                }
                s.write_all(b"IMGR\n")?;
                if !s.read_line()?.starts_with("OK") {
                    return Ok(()); // an older phone app
                }
                s.wait_forever(); // pictures are rare
                loop {
                    let head = s.read_line()?;
                    let size: usize = head.split(' ').next().and_then(|n| n.parse().ok()).filter(|n| (1..40_000_000).contains(n)).context("bad size")?;
                    let mut bytes = vec![0u8; size];
                    s.read_exact(&mut bytes)?;
                    events.send(crate::event::Event::PhonePicture(bytes))?;
                }
            })();
        });
        PhonePictures { stream }
    }
}

impl Drop for PhonePictures {
    fn drop(&mut self) {
        let mut slot = self.stream.lock().unwrap();
        slot.0 = true;
        if let Some(s) = slot.1.take() {
            s.close();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_photo_comes_out_the_right_way_up() {
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new(&mut jpeg).encode_image(&image::RgbImage::new(40, 20)).unwrap();
        // The camera's note "turn it a quarter" (EXIF orientation 6), right behind the JPEG's first two bytes.
        let note = b"\xff\xe1\x00\x22Exif\0\0MM\0\x2a\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x06\0\0\0\0\0\0";
        let photo = [&jpeg[..2], note, &jpeg[2..]].concat();
        let p = decode_picture(&photo).unwrap();
        assert_eq!((p.width, p.height), (20, 40));
        assert_eq!(decode_picture(&jpeg).unwrap().width, 40);
    }
}
