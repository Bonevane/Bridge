//! One mirroring session: VIDEO, AUDIO and CTRL streams through the tunnel
//! (see ControlProxy.kt and Daemon.kt on the phone). Video packets go to the
//! decoder and out as frames; input from the window goes out as scrcpy
//! control messages. Port of Session.swift, including its adaptive bitrate.

use crate::tunnel::Stream;
use crate::{audio::AudioPlayer, scrcpy, video};
use anyhow::{anyhow, bail, Result};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// When a file transfer last moved data (ms since the epoch). The session
/// holds its bitrate while this is recent: a transfer shares the tunnel and
/// makes the video fall behind, which isn't the link getting worse, and a
/// restart (about 10 s with no picture and no input) only made it worse.
static LAST_TRANSFER_MS: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(0);

/// When a transfer last moved data (ms since the epoch).
pub fn last_transfer_ms() -> i64 {
    LAST_TRANSFER_MS.load(Ordering::Relaxed)
}

/// When any phone window last got a picture. It proves the phone is there even
/// if the video fills a slow link so well that the watchdog's question is late.
static LAST_FRAME_MS: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(0);

pub fn ms_since_last_frame() -> i64 {
    chrono::Utc::now().timestamp_millis() - LAST_FRAME_MS.load(Ordering::Relaxed)
}

/// What the video last had to slow down to (bits a second), and when (ms).
/// The next session starts there instead of finding out about the same slow
/// link all over again; it steps up by itself when the link allows.
static SLOWED_TO: Mutex<(i64, i64)> = Mutex::new((0, 0));

pub fn note_transfer() {
    LAST_TRANSFER_MS.store(chrono::Utc::now().timestamp_millis(), Ordering::Relaxed);
}

/// How far behind the video is right now (ms), for file transfers to pace
/// themselves: they pause while the picture is lagging, so the video keeps
/// moving and the transfer takes a little longer instead.
static VIDEO_BACKLOG_MS: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(0);

static VIDEO_BACKLOG_AT_MS: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(0);

/// 0 unless a frame measured it in the last 1.5 s: a still screen sends no
/// frames, and a stale "behind" reading mustn't hold a transfer back.
pub fn video_backlog_ms() -> i64 {
    let fresh = chrono::Utc::now().timestamp_millis() - VIDEO_BACKLOG_AT_MS.load(Ordering::Relaxed) < 1_500;
    if fresh { VIDEO_BACKLOG_MS.load(Ordering::Relaxed) } else { 0 }
}

/// Called between chunks of a transfer: waits (up to 2 s) while the video
/// is more than 400 ms behind.
pub fn yield_to_video() {
    let start = Instant::now();
    while video_backlog_ms() > 400 && start.elapsed() < Duration::from_secs(2) {
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn transfer_active() -> bool {
    chrono::Utc::now().timestamp_millis() - LAST_TRANSFER_MS.load(Ordering::Relaxed) < 5_000
}

/// Where decoded frames go: called on the video thread, as fast as they come.
pub type FrameSink = Arc<dyn Fn(video::Frame) + Send + Sync>;

/// What the session tells the UI.
pub enum SessionEvent {
    /// Video size from the server's session meta.
    Size(u32, u32),
    /// The phone's name, from the video stream's header.
    Device(String),
    /// The phone's clipboard changed.
    Clipboard(String),
    Log(String),
    /// An app, with the phone's own screen off: before Android 14 it may stay black.
    PhoneDark,
    /// The video stream ended; the session is over.
    Ended(String),
}

struct Shared {
    frames: FrameSink,
    control: Mutex<Option<Stream>>,
    stopped: AtomicBool,
    restarting: AtomicBool,
    events: Sender<SessionEvent>,
    secret: String,
    base_options: String,
    /// The app this shows, on a screen of its own. None: the phone's screen.
    app: Option<String>,
    /// Handles on the video and sound streams, to end reads that are waiting.
    media: Mutex<Vec<Stream>>,
    target_bitrate: i64,
    level: Mutex<i32>,
    /// How long a lower level must run clean before a step up is tried, and
    /// when the last one was. Every try restarts the stream, so a link that
    /// can't keep up isn't tried every 30 s: a failed try doubles the wait.
    step_up: Mutex<(u64, Option<Instant>)>,
    /// The phone can change the bit rate of a running video (0.4.1 and later).
    live_rate: AtomicBool,
    /// This stream was opened in the small size of the lowest level.
    opened_small: AtomicBool,
    video_size: Mutex<(u16, u16)>,
    /// One "couldn't send input" line per session, not one per mouse move.
    send_failed_logged: AtomicBool,
}

pub struct Session {
    shared: Arc<Shared>,
}

impl Session {
    /// Opens the streams; `options` are scrcpy server options (video_bit_rate managed here).
    /// Blocks for a few round trips: not for the UI thread.
    pub fn start(secret: &str, options: &str, app: Option<String>, events: Sender<SessionEvent>, frames: FrameSink) -> Result<Session> {
        let base: Vec<&str> = options.split(' ').filter(|o| !o.starts_with("video_bit_rate=")).collect();
        let target = options
            .split(' ')
            .find_map(|o| o.strip_prefix("video_bit_rate="))
            .and_then(|v| v.parse::<i64>().ok())
            .unwrap_or(4_000_000);
        let shared = Arc::new(Shared {
            frames,
            control: Mutex::new(None),
            stopped: AtomicBool::new(false),
            restarting: AtomicBool::new(false),
            events,
            secret: secret.to_string(),
            base_options: base.join(" "),
            target_bitrate: target,
            app,
            media: Mutex::new(Vec::new()),
            level: Mutex::new(starting_level(target)),
            step_up: Mutex::new((30, None)),
            live_rate: AtomicBool::new(false),
            opened_small: AtomicBool::new(false),
            video_size: Mutex::new((0, 0)),
            send_failed_logged: AtomicBool::new(false),
        });
        // A half-opened session must not leave the phone filming for nobody.
        if let Err(e) = open(&shared) {
            shared.stopped.store(true, Ordering::SeqCst);
            close_streams(&shared);
            return Err(e);
        }
        Ok(Session { shared })
    }

    /// Sends one control message; drops it if the control stream is gone.
    /// Says so in the log the first time, so "input does nothing" is never silent.
    pub fn send(&self, message: &[u8]) {
        let result = match self.shared.control.lock().unwrap().as_mut() {
            Some(c) => c.write_all(message).map_err(|e| format!("{e:#}")),
            None => Err("no control stream (restarting?)".into()),
        };
        match result {
            Ok(()) => self.shared.send_failed_logged.store(false, Ordering::SeqCst),
            Err(e) => {
                if !self.shared.send_failed_logged.swap(true, Ordering::SeqCst) {
                    let _ = self.shared.events.send(SessionEvent::Log(format!("input not sent: {e}")));
                }
            }
        }
    }

    pub fn stop(&self) {
        self.shared.stopped.store(true, Ordering::SeqCst);
        VIDEO_BACKLOG_MS.store(0, Ordering::Relaxed);
        close_streams(&self.shared);
    }
}

fn close_streams(shared: &Shared) {
    if let Some(c) = shared.control.lock().unwrap().take() {
        c.close();
    }
    for s in shared.media.lock().unwrap().drain(..) {
        s.close();
    }
}

fn bitrate_at(target: i64, level: i32) -> i64 {
    (target >> level).max(300_000).min(target.max(1))
}

/// Full rate, unless the video had to slow down within the last half hour.
fn starting_level(target: i64) -> i32 {
    let (bits, at) = *SLOWED_TO.lock().unwrap();
    if bits <= 0 || chrono::Utc::now().timestamp_millis() - at > 30 * 60_000 {
        return 0;
    }
    (0..=3).find(|l| bitrate_at(target, *l) <= bits).unwrap_or(3)
}

/// How often H.265 brought no picture. After the second time it's H.264 until
/// Bridge restarts: this phone can't send it, or this PC can't play it after all.
/// (The first may just have been the connection dropping.)
static H265_FAILURES: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);

fn use_h265() -> bool {
    H265_FAILURES.load(Ordering::Relaxed) < 2 && video::can_h265()
}

fn current_options(s: &Shared) -> String {
    let level = *s.level.lock().unwrap();
    let bitrate = bitrate_at(s.target_bitrate, level);
    let mut opts = format!("{} video_bit_rate={bitrate} bridge_rate=1", s.base_options);
    s.opened_small.store(level >= 3, Ordering::SeqCst);
    if level >= 3 {
        opts.push_str(" max_size=720"); // keep text readable at very low rates
    }
    if use_h265() {
        opts.push_str(" video_codec=h265");
    }
    opts
}

fn open(shared: &Arc<Shared>) -> Result<()> {
    let options = current_options(shared);
    // The answers come within seconds or not at all; the streams themselves
    // may be silent for long (a still screen sends no frames), see below.
    let answer = Duration::from_secs(30);
    let mut v = Stream::open(&shared.secret, answer)?;
    v.write_all(format!("VIDEO {options}\n").as_bytes())?;
    let reply = v.read_line()?;
    let mut words = reply.strip_prefix("OK scid=").ok_or_else(|| anyhow!("phone: {reply}"))?.split(' ');
    let scid = words.next().unwrap_or_default().to_string();
    // "kept": the app is still open there as you left it, so don't start it again.
    let words: Vec<&str> = words.collect();
    let kept = words.contains(&"kept");
    shared.live_rate.store(words.contains(&"rate"), Ordering::SeqCst);
    if words.contains(&"dark") {
        let _ = shared.events.send(SessionEvent::PhoneDark);
    }

    // An app in its own window comes without sound: the phone's sound is one stream.
    let a = if shared.app.is_none() {
        let mut a = Stream::open(&shared.secret, answer)?;
        a.write_all(format!("AUDIO {scid}\n").as_bytes())?;
        let areply = a.read_line()?;
        if !areply.starts_with("OK") {
            return Err(anyhow!("phone: {areply}"));
        }
        Some(a)
    } else {
        None
    };

    let mut c = Stream::open(&shared.secret, answer)?;
    c.write_all(format!("CTRL {scid}\n").as_bytes())?;
    let creply = c.read_line()?;
    if !creply.starts_with("OK") {
        return Err(anyhow!("phone: {creply}"));
    }
    if let (Some(app), false) = (&shared.app, kept) {
        c.write_all(&scrcpy::start_app(app))?;
    }
    {
        let mut media = shared.media.lock().unwrap();
        // Clones without a time limit; the setting is the socket's, so it holds for `v` and `a` too.
        media.push(v.try_clone_for_read()?);
        if let Some(a) = &a {
            media.push(a.try_clone_for_read()?);
        }
    }
    let _ = c.write_all(&scrcpy::get_clipboard()); // start in sync with the phone
    let control_reader = c.try_clone_for_read()?;
    *shared.control.lock().unwrap() = Some(c);
    if shared.stopped.load(Ordering::SeqCst) {
        close_streams(shared); // stopped while this was opening
        return Ok(());
    }

    let s = shared.clone();
    std::thread::spawn(move || read_video(s, v));
    if let Some(a) = a {
        let s = shared.clone();
        std::thread::spawn(move || read_audio(s, a));
    }
    let s = shared.clone();
    std::thread::spawn(move || read_control(s, control_reader));
    Ok(())
}

/// The wait before the next step up, after one that lasted `lasted`: doubled
/// (to 8 minutes at most) if it failed within a minute, else back to 30 s.
fn next_step_up_wait(wait: u64, lasted: Duration) -> u64 {
    if lasted < Duration::from_secs(60) { (wait * 2).min(480) } else { 30 }
}

fn be32(b: &[u8], o: usize) -> u32 {
    u32::from_be_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
}

fn be64(b: &[u8], o: usize) -> u64 {
    (be32(b, o) as u64) << 32 | be32(b, o + 4) as u64
}

/// Tells the phone the new bit rate, without starting the video again. False if
/// it can't: an older phone app, or the picture has to grow back to full size.
fn change_rate_live(shared: &Shared, new_level: i32) -> bool {
    if !shared.live_rate.load(Ordering::SeqCst) || (shared.opened_small.load(Ordering::SeqCst) && new_level < 3) {
        return false;
    }
    let message = scrcpy::video_bit_rate(bitrate_at(shared.target_bitrate, new_level) as i32);
    shared.control.lock().unwrap().as_mut().is_some_and(|c| c.write_all(&message).is_ok())
}

/// One bit rate level up or down. Called from the video thread. False: the
/// stream starts again for it, so this one is over.
fn change_level(shared: &Arc<Shared>, new_level: i32, reason: &str) -> bool {
    if shared.stopped.load(Ordering::SeqCst) || !(0..=3).contains(&new_level) {
        return false;
    }
    let same = *shared.level.lock().unwrap() == new_level; // then it's about starting again
    if !same && change_rate_live(shared, new_level) {
        *shared.level.lock().unwrap() = new_level;
        let bits = bitrate_at(shared.target_bitrate, new_level);
        *SLOWED_TO.lock().unwrap() = (if new_level == 0 { 0 } else { bits }, chrono::Utc::now().timestamp_millis());
        let _ = shared.events.send(SessionEvent::Log(format!("{reason}: bitrate → {} kbps, live", bits / 1000)));
        return true;
    }
    if shared.restarting.swap(true, Ordering::SeqCst) {
        return false;
    }
    *shared.level.lock().unwrap() = new_level;
    let bits = bitrate_at(shared.target_bitrate, new_level);
    let bitrate = bits / 1000;
    *SLOWED_TO.lock().unwrap() = (if new_level == 0 { 0 } else { bits }, chrono::Utc::now().timestamp_millis());
    let _ = shared.events.send(SessionEvent::Log(format!("{reason}: bitrate → {bitrate} kbps")));
    close_streams(shared);
    let s = shared.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(300)); // let the phone tear the old server down
        if let Err(e) = open(&s) {
            let _ = s.events.send(SessionEvent::Ended(format!("restart failed: {e:#}")));
        }
        s.restarting.store(false, Ordering::SeqCst);
    });
    false
}

/// How much of the last few seconds went into decoding. When that's nearly all
/// of it, the picture falls behind because this computer is busy, not because
/// the link is slow, and a lower bit rate wouldn't help.
struct Busy {
    since: Instant,
    decoding: Duration,
    share: f64,
}

impl Busy {
    fn new() -> Self {
        Busy { since: Instant::now(), decoding: Duration::ZERO, share: 0.0 }
    }

    fn add(&mut self, took: Duration, now: Instant) {
        self.decoding += took;
        let span = now.duration_since(self.since);
        if span > Duration::from_secs(1) {
            self.share = self.decoding.as_secs_f64() / span.as_secs_f64();
            self.since = now;
            self.decoding = Duration::ZERO;
        }
    }

    fn is_too_much(&self) -> bool {
        self.share > 0.8
    }
}

fn read_video(shared: Arc<Shared>, mut s: Stream) {
    let asked_h265 = use_h265();
    let mut pictures = 0u64;
    let result: Result<()> = (|| {
        let mut name = [0u8; 64];
        s.read_exact(&mut name)?;
        let device = String::from_utf8_lossy(&name).trim_end_matches('\0').to_string();
        let mut codec = [0u8; 4];
        s.read_exact(&mut codec)?;
        let _ = shared.events.send(SessionEvent::Log(format!("Video from {device}, codec {}", String::from_utf8_lossy(&codec))));
        let _ = shared.events.send(SessionEvent::Device(device));

        let mut decoder = video::Decoder::new(&codec == b"h265")?;
        let mut unseen = 0;
        let mut first: Option<(i64, Instant)> = None;
        let mut min_lag = f64::INFINITY;
        let mut slow_since: Option<Instant> = None;
        let mut level_start = Instant::now();
        let mut busy = Busy::new();
        let mut told_busy = false;

        while !shared.stopped.load(Ordering::SeqCst) {
            let mut header = [0u8; 12];
            s.read_exact(&mut header)?;
            LAST_FRAME_MS.store(chrono::Utc::now().timestamp_millis(), Ordering::Relaxed);
            // Session meta and frame headers share the 12-byte slot; the top bit tells them apart.
            if header[0] & 0x80 != 0 {
                let (w, h) = (be32(&header, 4), be32(&header, 8));
                *shared.video_size.lock().unwrap() = (w as u16, h as u16);
                let _ = shared.events.send(SessionEvent::Size(w, h));
                continue;
            }
            let pts_and_flags = be64(&header, 0);
            let size = be32(&header, 8) as usize;
            let is_config = pts_and_flags & (1 << 62) != 0;
            let is_key = pts_and_flags & (1 << 61) != 0;
            let pts = (pts_and_flags & ((1 << 61) - 1)) as i64;
            let mut data = vec![0u8; size];
            s.read_exact(&mut data)?;
            let decode_start = Instant::now();
            let decoded = decoder.handle(&data, is_config, is_key, pts);
            busy.add(decode_start.elapsed(), Instant::now());
            match decoded {
                Ok(frames) => {
                    pictures += frames.len() as u64;
                    for f in frames {
                        // Input coordinates are scaled against the video size.
                        // If the server's size packet never came (or didn't
                        // parse), take it from the picture itself rather than
                        // dropping every click as "size unknown".
                        // Only when unknown: the decoder may pad to a multiple of 16,
                        // and the server's own figure is the exact one.
                        if *shared.video_size.lock().unwrap() == (0, 0) {
                            *shared.video_size.lock().unwrap() = (f.width as u16, f.height as u16);
                            let _ = shared.events.send(SessionEvent::Size(f.width, f.height));
                        }
                        (shared.frames)(f);
                    }
                }
                Err(e) => {
                    let _ = shared.events.send(SessionEvent::Log(format!("decoder: {e:#}")));
                }
            }
            if is_config {
                continue;
            }
            if asked_h265 && pictures == 0 {
                unseen += 1;
                if unseen > 30 {
                    bail!("30 frames and no picture");
                }
            }
            // Adaptive bitrate: if frames arrive later and later relative to
            // their capture time, bits are queueing up on the link.
            let now = Instant::now();
            let Some((first_pts, first_arrival)) = first else { first = Some((pts, now)); continue };
            let lag = now.duration_since(first_arrival).as_secs_f64() - (pts - first_pts) as f64 / 1_000_000.0;
            min_lag = min_lag.min(lag);
            let backlog = lag - min_lag;
            VIDEO_BACKLOG_MS.store((backlog * 1000.0) as i64, Ordering::Relaxed);
            VIDEO_BACKLOG_AT_MS.store(chrono::Utc::now().timestamp_millis(), Ordering::Relaxed);
            if transfer_active() {
                // A transfer is what's slowing the video (and it backs off by
                // itself, see yield_to_video): not a reason to restart.
                slow_since = None;
                continue;
            }
            let level = *shared.level.lock().unwrap();
            if busy.is_too_much() {
                if backlog > 0.35 && !told_busy {
                    told_busy = true;
                    let _ = shared.events.send(SessionEvent::Log("this computer can't show the video fast enough; a smaller resolution in Settings would help".into()));
                }
                slow_since = None;
                continue;
            }
            // After a step down, what was queued before it still has to come in.
            let settling = now.duration_since(level_start) < Duration::from_secs(4) && level > 0;
            if backlog > 0.35 && settling {
                slow_since = None;
            } else if backlog > 0.35 {
                let since = *slow_since.get_or_insert(now);
                if now.duration_since(since).as_secs_f64() > 1.5 && level < 3 {
                    {
                        let mut step = shared.step_up.lock().unwrap();
                        if let Some(at) = step.1.take() {
                            step.0 = next_step_up_wait(step.0, now.duration_since(at));
                        }
                    }
                    if !change_level(&shared, level + 1, &format!("Link is slow ({} ms behind)", (backlog * 1000.0) as i64)) {
                        return Ok(());
                    }
                    (slow_since, level_start) = (None, now);
                }
            } else {
                slow_since = None;
                let wait = shared.step_up.lock().unwrap().0;
                if level > 0 && now.duration_since(level_start).as_secs() > wait && backlog < 0.1 {
                    shared.step_up.lock().unwrap().1 = Some(now);
                    if !change_level(&shared, level - 1, "Link looks fine again") {
                        return Ok(());
                    }
                    level_start = now;
                }
            }
        }
        Ok(())
    })();
    if let Err(e) = result {
        if !shared.stopped.load(Ordering::SeqCst) && !shared.restarting.load(Ordering::SeqCst) {
            if asked_h265 && pictures == 0 {
                H265_FAILURES.fetch_add(1, Ordering::Relaxed);
                let level = *shared.level.lock().unwrap();
                let next = if use_h265() { "trying again" } else { "using H.264" };
                change_level(&shared, level, &format!("No picture with H.265 ({e:#}), {next}"));
                return;
            }
            let _ = shared.events.send(SessionEvent::Ended(format!("{e:#}")));
        }
    }
}

/// Same framing as video: 4-byte codec id, then 12-byte packet headers.
/// A codec id of 0 or 1 means the phone couldn't capture audio.
fn read_audio(shared: Arc<Shared>, mut s: Stream) {
    let _ = (|| -> Result<()> {
        let mut codec = [0u8; 4];
        s.read_exact(&mut codec)?;
        let id = be32(&codec, 0);
        if id == 0 || id == 1 {
            let _ = shared.events.send(SessionEvent::Log(format!("Phone: no audio (code {id})")));
            return Ok(());
        }
        let mut player = AudioPlayer::new();
        while !shared.stopped.load(Ordering::SeqCst) {
            let mut header = [0u8; 12];
            s.read_exact(&mut header)?;
            let pts_and_flags = be64(&header, 0);
            let size = be32(&header, 8) as usize;
            let mut data = vec![0u8; size];
            s.read_exact(&mut data)?;
            player.handle(&data, pts_and_flags & (1 << 62) != 0);
        }
        Ok(())
    })();
}

/// Device → client messages (clipboard etc.). Must be drained or the server blocks.
fn read_control(shared: Arc<Shared>, mut s: Stream) {
    while !shared.stopped.load(Ordering::SeqCst) {
        let mut kind = [0u8; 1];
        if s.read_exact(&mut kind).is_err() {
            return;
        }
        match kind[0] {
            0 => {
                let mut len = [0u8; 4];
                if s.read_exact(&mut len).is_err() {
                    return;
                }
                let n = be32(&len, 0) as usize;
                if n > 1 << 20 {
                    return;
                }
                let mut text = vec![0u8; n];
                if s.read_exact(&mut text).is_err() {
                    return;
                }
                let _ = shared.events.send(SessionEvent::Clipboard(String::from_utf8_lossy(&text).into_owned()));
            }
            1 => {
                let mut seq = [0u8; 8];
                if s.read_exact(&mut seq).is_err() {
                    return;
                }
            }
            2 => {
                let mut head = [0u8; 4];
                if s.read_exact(&mut head).is_err() {
                    return;
                }
                let size = (head[2] as usize) << 8 | head[3] as usize;
                let mut data = vec![0u8; size];
                if s.read_exact(&mut data).is_err() {
                    return;
                }
            }
            _ => return,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slower_levels_never_ask_for_more_than_the_setting() {
        assert_eq!((0..=3).map(|l| bitrate_at(2_000_000, l)).collect::<Vec<_>>(), [2_000_000, 1_000_000, 500_000, 300_000]);
        assert_eq!(bitrate_at(200_000, 3), 200_000);
    }

    #[test]
    fn a_busy_computer_isnt_a_slow_link() {
        let mut busy = Busy::new();
        let start = busy.since;
        for i in 1..=60 {
            busy.add(Duration::from_millis(3), start + Duration::from_millis(20 * i));
        }
        assert!(!busy.is_too_much());
        for i in 61..=130 {
            busy.add(Duration::from_millis(19), start + Duration::from_millis(20 * i));
        }
        assert!(busy.is_too_much());
    }

    #[test]
    fn failed_step_ups_wait_longer_each_time() {
        let soon = Duration::from_secs(5);
        assert_eq!(next_step_up_wait(30, soon), 60);
        assert_eq!(next_step_up_wait(240, soon), 480);
        assert_eq!(next_step_up_wait(480, soon), 480);
        assert_eq!(next_step_up_wait(480, Duration::from_secs(300)), 30);
    }
}
