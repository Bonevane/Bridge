//! Files between the PC and the phone, through the tunnel to the phone's
//! helper (Daemon.kt): LIST, FIND and TREE browse the phone's shared storage,
//! RECV and SEND copy files either way and go on after a dropped connection,
//! THUM makes previews. (PULL and PUSH do it for phone apps before 0.4.0.)
//! SHAR collects files shared to Bridge from other apps; the phone app serves
//! those itself, so that one needs only the tunnel.

use crate::tunnel::Stream;
use anyhow::{anyhow, bail, Context, Result};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

#[derive(Clone, Debug)]
pub struct Entry {
    pub dir: bool,
    pub size: u64,
    pub modified_ms: i64,
    pub name: String,
}

/// One folder of the phone's shared storage. Empty path = the top.
/// Returns the folder's real path (as the phone resolved it) and its entries.
pub fn list(secret: &str, path: &str) -> Result<(String, Vec<Entry>)> {
    entries(secret, &format!("LIST {path}\n"), Duration::from_secs(20))
}

fn entries(secret: &str, command: &str, timeout: Duration) -> Result<(String, Vec<Entry>)> {
    let mut s = Stream::open(secret, timeout)?;
    s.write_all(command.as_bytes())?;
    let head = s.read_line()?;
    let Some(resolved) = head.strip_prefix("OK ") else { return Err(refused(&head)) };
    let resolved = resolved.to_string();
    // The rest is text up to an empty line. Read it in chunks: a folder like
    // DCIM/Camera can run to hundreds of KB, and read_line goes a byte at a time.
    let mut body = Vec::new();
    let mut buf = vec![0u8; 64 * 1024];
    // Ends with a blank line: "\n" alone for an empty folder, "…\n\n" otherwise.
    while body != b"\n" && !body.ends_with(b"\n\n") {
        let n = s.read(&mut buf)?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&buf[..n]);
        if body.len() > 32 * 1024 * 1024 {
            bail!("folder listing too large");
        }
    }
    let mut entries = Vec::new();
    for line in String::from_utf8_lossy(&body).lines() {
        if line.is_empty() {
            break;
        }
        let mut f = line.splitn(4, '\t');
        let (Some(kind), Some(size), Some(modified), Some(name)) = (f.next(), f.next(), f.next(), f.next()) else { continue };
        entries.push(Entry {
            dir: kind == "d",
            size: size.parse().unwrap_or(0),
            modified_ms: modified.parse().unwrap_or(0),
            name: name.to_string(),
        });
    }
    s.close();
    Ok((resolved, entries))
}

/// Everything under `dir` (all of shared storage when empty) whose name
/// contains every word. Names come back as paths below the resolved `dir`.
pub fn find(secret: &str, dir: &str, words: &str) -> Result<(String, Vec<Entry>)> {
    let words = words.replace(['\t', '\n', '\r'], " ");
    entries(secret, &format!("FIND {dir}\t{words}\n"), Duration::from_secs(30))
}

/// The user's Downloads folder: where files from the phone land unless another was chosen.
pub fn downloads_dir() -> PathBuf {
    chosen_downloads().unwrap_or_else(|| {
        std::env::var(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).map(|h| PathBuf::from(h).join("Downloads")).unwrap_or_else(|_| PathBuf::from("."))
    })
}

/// Where Windows says it is: it can be moved to another drive, or into OneDrive.
#[cfg(windows)]
fn chosen_downloads() -> Option<PathBuf> {
    use windows::Win32::UI::Shell::{FOLDERID_Downloads, SHGetKnownFolderPath, KF_FLAG_DEFAULT};
    unsafe {
        let path = SHGetKnownFolderPath(&FOLDERID_Downloads, KF_FLAG_DEFAULT, None).ok()?;
        let text = path.to_string().ok();
        windows::Win32::System::Com::CoTaskMemFree(Some(path.0 as *const _));
        text.map(PathBuf::from)
    }
}

/// Where the desktop says it is: in other languages it's "Téléchargements", "下载"…
#[cfg(target_os = "linux")]
fn chosen_downloads() -> Option<PathBuf> {
    let home = PathBuf::from(std::env::var_os("HOME")?);
    let config = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).unwrap_or_else(|| home.join(".config"));
    downloads_in(&std::fs::read_to_string(config.join("user-dirs.dirs")).ok()?, &home)
}

/// The line XDG_DOWNLOAD_DIR="$HOME/Downloads" in user-dirs.dirs. The home
/// folder itself means "none".
#[cfg(any(target_os = "linux", test))]
fn downloads_in(user_dirs: &str, home: &Path) -> Option<PathBuf> {
    let value = user_dirs.lines().find_map(|l| l.trim().strip_prefix("XDG_DOWNLOAD_DIR="))?.trim().trim_matches('"');
    let path = match value.strip_prefix("$HOME") {
        Some(rest) => home.join(rest.trim_start_matches('/')),
        None => PathBuf::from(value),
    };
    (path.is_absolute() && path != home).then_some(path)
}

/// "photo.jpg" → "photo (1).jpg" …, so a download never overwrites a file.
fn free_name(dir: &Path, name: &str) -> PathBuf {
    let candidate = dir.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let (stem, ext) = match name.rfind('.') {
        Some(i) if i > 0 => (&name[..i], &name[i..]),
        _ => (name, ""),
    };
    (1..).map(|i| dir.join(format!("{stem} ({i}){ext}"))).find(|p| !p.exists()).unwrap()
}

/// One name from the phone, made safe to use here: Android allows characters
/// (and names) that Windows doesn't, and other apps choose the names of files
/// shared to Bridge.
fn local_name(name: &str) -> String {
    let mut s: String = name.chars().map(|c| if c.is_control() || "<>:\"/\\|?*".contains(c) { '_' } else { c }).collect();
    s.truncate(s.trim_end_matches(['.', ' ']).len());
    let stem = s.split('.').next().unwrap_or_default().to_ascii_uppercase();
    let numbered = stem.len() == 4 && (stem.starts_with("COM") || stem.starts_with("LPT")) && stem.ends_with(|c: char| c.is_ascii_digit());
    if s.is_empty() || numbered || ["CON", "PRN", "AUX", "NUL"].contains(&stem.as_str()) {
        s.insert(0, '_');
    }
    s
}

/// A path below a phone folder, made safe to create below a folder here.
fn safe_relative(name: &str) -> Option<PathBuf> {
    let parts: Vec<&str> = name.split('/').filter(|p| !p.is_empty()).collect();
    if parts.is_empty() || parts.iter().any(|p| *p == ".." || *p == ".") {
        return None;
    }
    Some(parts.iter().map(|p| local_name(p)).collect())
}

// MARK: - One transfer at a time, and Cancel

/// Cancel stops everything queued so far: each job has a number, and one whose
/// number has passed stops at its next chunk.
static LAST_JOB: AtomicU64 = AtomicU64::new(0);
static CANCELLED_UP_TO: AtomicU64 = AtomicU64::new(0);

pub fn new_job() -> u64 {
    LAST_JOB.fetch_add(1, Ordering::SeqCst) + 1
}

pub fn cancel_all() {
    CANCELLED_UP_TO.store(LAST_JOB.load(Ordering::SeqCst), Ordering::SeqCst);
}

fn check(job: u64) -> Result<()> {
    if job <= CANCELLED_UP_TO.load(Ordering::SeqCst) { Err(Refused("Cancelled".into()).into()) } else { Ok(()) }
}

/// The phone said no (out of space, not allowed…), or this PC did, or you
/// cancelled: trying again won't help.
#[derive(Debug)]
struct Refused(String);
impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { f.write_str(&self.0) }
}
impl std::error::Error for Refused {}

/// Something about this one file. The others can go on, unlike when the phone
/// is full or you pressed Cancel.
fn only_this_file(e: &anyhow::Error) -> bool {
    e.downcast_ref::<Refused>().is_some_and(|r| {
        ["couldn't save", "bad name", "not a readable file", "can't read", "changed while"].iter().any(|w| r.0.contains(w))
    })
}

/// ", but not a.txt, b.txt and 3 more"
fn left_out(names: &[String]) -> String {
    if names.is_empty() {
        return String::new();
    }
    let more = if names.len() > 3 { format!(" and {} more", names.len() - 3) } else { String::new() };
    format!(", but not {}{more}", names[..names.len().min(3)].join(", "))
}

/// A phone app from before 0.4.0 doesn't know SEND, RECV or TREE.
#[derive(Debug)]
struct Unsupported;
impl std::fmt::Display for Unsupported {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result { f.write_str("update Bridge on the phone first") }
}
impl std::error::Error for Unsupported {}

fn refused(reply: &str) -> anyhow::Error {
    if reply.contains("unknown command") { Unsupported.into() } else { Refused(format!("phone: {reply}")).into() }
}

fn here(what: impl std::fmt::Display, e: std::io::Error) -> anyhow::Error {
    Refused(format!("{what}: {e}")).into()
}

/// Runs one transfer, and again after a dropped connection: each try picks up
/// where the last one stopped. Gives up after two minutes without progress.
fn persist<T>(job: u64, mut attempt: impl FnMut() -> Result<T>) -> Result<T> {
    let mut stalled = Instant::now();
    loop {
        let moved = crate::session::last_transfer_ms();
        match attempt() {
            Ok(v) => return Ok(v),
            Err(e) if e.is::<Refused>() || e.is::<Unsupported>() => return Err(e),
            Err(e) => {
                if crate::session::last_transfer_ms() != moved {
                    stalled = Instant::now();
                }
                if stalled.elapsed() > Duration::from_secs(120) {
                    return Err(e);
                }
                for _ in 0..10 {
                    check(job)?;
                    std::thread::sleep(Duration::from_millis(200));
                }
            }
        }
    }
}

/// "done of total" for the progress bar, a few times a second at most.
struct Ticker<'a> {
    last: Instant,
    report: &'a mut dyn FnMut(u64, u64),
}

impl<'a> Ticker<'a> {
    fn new(report: &'a mut dyn FnMut(u64, u64)) -> Self {
        Ticker { last: Instant::now(), report }
    }

    /// After each chunk.
    fn moved(&mut self, done: u64, total: u64) {
        crate::session::note_transfer();
        crate::session::yield_to_video();
        if self.last.elapsed() > Duration::from_millis(250) {
            (self.report)(done, total);
            self.last = Instant::now();
        }
    }
}

// MARK: - Phone → here

/// What to fetch: a file, or a folder with everything in it.
#[derive(Clone, Debug)]
pub struct Wanted {
    pub path: String,
    pub dir: bool,
    pub size: u64,
    pub modified_ms: i64,
}

impl Wanted {
    fn name(&self) -> &str {
        self.path.rsplit('/').find(|n| !n.is_empty()).unwrap_or("phone-file")
    }
}

/// Copies files and whole folders off the phone into `into`. `report` gets
/// what's moving, and how far it is.
pub fn fetch_all(secret: &str, job: u64, wanted: &[Wanted], into: &Path, report: &mut dyn FnMut(&str, u64, u64)) -> Result<String> {
    std::fs::create_dir_all(into).map_err(|e| here(format!("can't use {}", into.display()), e))?;
    // The last one: whether it's part of a folder, which keeps its files' own dates.
    let mut files: Vec<(Wanted, PathBuf, bool)> = Vec::new();
    for w in wanted {
        check(job)?;
        if !w.dir {
            files.push((w.clone(), into.join(local_name(w.name())), false));
            continue;
        }
        let top = free_name(into, &local_name(w.name()));
        std::fs::create_dir_all(&top).map_err(|e| here(format!("can't create {}", top.display()), e))?;
        let (_, inside) = persist(job, || entries(secret, &format!("TREE {}\n", w.path), Duration::from_secs(60)))?;
        for e in inside {
            let Some(relative) = safe_relative(&e.name) else { continue };
            files.push((
                Wanted { path: format!("{}/{}", w.path.trim_end_matches('/'), e.name), dir: false, size: e.size, modified_ms: e.modified_ms },
                top.join(relative),
                true,
            ));
        }
    }
    let count = files.len();
    // The bar is for all of them together; the label says which one it's on.
    let all: u64 = files.iter().map(|(w, _, _)| w.size).sum();
    let mut before = 0;
    let mut saved = String::new();
    let mut failed = Vec::new();
    for (i, (w, target, keep_date)) in files.iter().enumerate() {
        let base = before;
        before += w.size;
        let parent = target.parent().unwrap_or(into);
        std::fs::create_dir_all(parent).map_err(|e| here(format!("can't create {}", parent.display()), e))?;
        let target = free_name(parent, &target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
        let label = if count > 1 { format!("{} of {count} · {}", i + 1, w.name()) } else { w.name().to_string() };
        let ask = |from: u64| format!("RECV {from}\t{}\t{}\t{}\n", w.size, w.modified_ms, w.path);
        match persist(job, || receive(secret, job, w.size, w.modified_ms, *keep_date, &target, &ask, &mut |d, _| report(&label, base + d, all))) {
            Ok(()) => {}
            Err(e) if e.is::<Unsupported>() => pull(secret, job, &w.path, &target, &mut |d, _| report(&label, base + d, all))?,
            Err(e) if count > 1 && only_this_file(&e) => {
                failed.push(w.name().to_string()); // deleted there meanwhile, say
                continue;
            }
            Err(e) => return Err(e),
        }
        saved = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    }
    let place = into.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| into.display().to_string());
    Ok(if count == 1 { format!("Saved {saved} to {place}") } else { format!("Saved {} files to {place}{}", count - failed.len(), left_out(&failed)) })
}

/// The whole name plus the rest could be too long for the disk, so part of it
/// and a hash.
fn part_name(name: &str, size: u64, modified_ms: i64) -> String {
    use sha2::Digest;
    let start: String = name.chars().take(30).collect();
    format!(".{start}-{}.{size}-{modified_ms}.bridge-part", hex::encode(&sha2::Sha256::digest(name.as_bytes())[..6]))
}

/// Copies one phone file to `target`, going on from its part file if there is
/// one. `ask` makes the command that requests the bytes from an offset on.
fn receive(secret: &str, job: u64, size: u64, modified_ms: i64, keep_date: bool, target: &Path, ask: &dyn Fn(u64) -> String, report: &mut dyn FnMut(u64, u64)) -> Result<()> {
    check(job)?;
    // The size and date are in the name: a changed file starts afresh.
    let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let part = target.with_file_name(part_name(&name, size, modified_ms));
    let mut out = std::fs::OpenOptions::new().create(true).append(false).truncate(false).write(true).open(&part).map_err(|e| here(format!("can't write {}", part.display()), e))?;
    let have = out.metadata()?.len();
    let mut s = Stream::open(secret, Duration::from_secs(60))?;
    s.write_all(ask(have).as_bytes())?;
    let head = s.read_line()?;
    let answer = head.strip_prefix("OK ").map(|r| r.split('\t').map(|n| n.parse::<u64>().unwrap_or(0)).collect::<Vec<_>>());
    let Some([total, _, from]) = answer.as_deref().and_then(|a| <[u64; 3]>::try_from(a).ok()) else {
        if have == 0 {
            drop(out);
            let _ = std::fs::remove_file(&part);
        }
        return Err(refused(&head));
    };
    out.set_len(from)?;
    out.seek(SeekFrom::Start(from))?;
    let mut done = from;
    let mut buf = vec![0u8; 128 * 1024];
    let mut ticker = Ticker::new(report);
    while done < total {
        if let Err(e) = check(job) {
            // You stopped it: don't leave half a file behind. (A lost
            // connection does keep it, to go on from.)
            drop(out);
            let _ = std::fs::remove_file(&part);
            return Err(e);
        }
        let want = buf.len().min((total - done) as usize);
        let n = s.read(&mut buf[..want])?;
        if n == 0 {
            bail!("the phone stopped sending at {done} of {total} bytes");
        }
        out.write_all(&buf[..n]).map_err(|e| here(format!("can't write {}", part.display()), e))?;
        done += n as u64;
        ticker.moved(done, total);
    }
    // A single file is dated now, like any other download: with its own date, a
    // year-old video ended up far down in Downloads, where nobody found it.
    if keep_date && modified_ms > 0 {
        let _ = out.set_modified(std::time::UNIX_EPOCH + Duration::from_millis(modified_ms as u64));
    }
    drop(out);
    std::fs::rename(&part, target).map_err(|e| here(format!("can't save {}", target.display()), e))?;
    s.close();
    report(total, total);
    Ok(())
}

/// The same from a phone app before 0.4.0: always from the start.
fn pull(secret: &str, job: u64, remote: &str, target: &Path, report: &mut dyn FnMut(u64, u64)) -> Result<()> {
    let mut s = Stream::open(secret, Duration::from_secs(60))?;
    s.write_all(format!("PULL {remote}\n").as_bytes())?;
    let head = s.read_line()?;
    let total: u64 = head.strip_prefix("OK ").and_then(|n| n.trim().parse().ok()).ok_or_else(|| anyhow!("phone: {head}"))?;
    let part = target.with_file_name(format!(".{}.bridge-part", target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()));
    let result = (|| -> Result<()> {
        let mut out = std::fs::File::create(&part).with_context(|| format!("creating {}", part.display()))?;
        let mut buf = vec![0u8; 128 * 1024];
        let mut done = 0u64;
        let mut ticker = Ticker::new(report);
        while done < total {
            check(job)?;
            let want = buf.len().min((total - done) as usize);
            let n = s.read(&mut buf[..want])?;
            if n == 0 {
                bail!("the phone stopped sending at {done} of {total} bytes");
            }
            out.write_all(&buf[..n])?;
            done += n as u64;
            ticker.moved(done, total);
        }
        drop(out);
        Ok(std::fs::rename(&part, target)?)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&part);
    }
    result
}

// MARK: - Files shared to Bridge from other phone apps (SharedFiles.kt)

pub struct Shared {
    id: String,
    pub size: u64,
    pub name: String,
}

/// What's waiting on the phone for this computer.
pub fn shared(secret: &str, computer: &str) -> Result<Vec<Shared>> {
    let mut s = Stream::open(secret, Duration::from_secs(20))?;
    s.write_all(format!("SHAR LIST\t{computer}\n").as_bytes())?;
    let head = s.read_line()?;
    if head != "OK" {
        return Err(refused(&head));
    }
    let mut out = Vec::new();
    loop {
        let line = s.read_line()?;
        if line.is_empty() {
            return Ok(out);
        }
        let mut f = line.splitn(3, '\t');
        if let (Some(id), Some(Ok(size)), Some(name)) = (f.next(), f.next().map(str::parse), f.next()) {
            out.push(Shared { id: id.into(), size, name: name.into() });
        }
    }
}

/// Collects one shared file into `into`, and tells the phone it's saved.
pub fn collect(secret: &str, job: u64, file: &Shared, into: &Path, report: &mut dyn FnMut(u64, u64)) -> Result<PathBuf> {
    std::fs::create_dir_all(into).map_err(|e| here(format!("can't use {}", into.display()), e))?;
    // The name comes from another app: never a hidden file.
    let name = local_name(&file.name);
    let name = if name.starts_with('.') { format!("phone-file{name}") } else { name };
    let target = free_name(into, &name);
    let ask = |from: u64| format!("SHAR GET\t{}\t{from}\n", file.id);
    persist(job, || receive(secret, job, file.size, 0, false, &target, &ask, report))?;
    let _ = crate::tunnel::control(secret, &format!("SHAR DONE\t{}", file.id), Duration::from_secs(15));
    Ok(target)
}

// MARK: - Here → phone

/// Sends files and whole folders into `dir` on the phone (empty: Download).
pub fn send_all(secret: &str, job: u64, paths: &[PathBuf], dir: &str, report: &mut dyn FnMut(&str, u64, u64)) -> Result<String> {
    let mut files: Vec<(PathBuf, String)> = Vec::new();
    for path in paths {
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "pc-file".into());
        if path.is_dir() {
            walk(path, &name, &mut files);
        } else {
            files.push((path.clone(), name));
        }
    }
    if files.is_empty() {
        return Err(Refused("There's nothing in it to send".into()).into());
    }
    let count = files.len();
    let sizes: Vec<u64> = files.iter().map(|(p, _)| p.metadata().map(|m| m.len()).unwrap_or(0)).collect();
    let all: u64 = sizes.iter().sum();
    let mut before = 0;
    let mut reply = String::new();
    let mut failed = Vec::new();
    for (i, (path, name)) in files.iter().enumerate() {
        let base = before;
        before += sizes[i];
        let short = name.rsplit('/').next().unwrap_or(name);
        let label = if count > 1 { format!("{} of {count} · {short}", i + 1) } else { short.to_string() };
        reply = match persist(job, || send(secret, job, path, dir, name, &mut |d, _| report(&label, base + d, all))) {
            Err(e) if e.is::<Unsupported>() && !name.contains('/') => push(secret, job, path, &mut |d, _| report(&label, base + d, all))?,
            Err(e) if count > 1 && only_this_file(&e) => {
                failed.push(short.to_string());
                continue;
            }
            other => other?,
        };
    }
    Ok(if count == 1 { format!("{}: {reply}", files[0].1) } else { format!("Sent {} files{}", count - failed.len(), left_out(&failed)) })
}

/// Every ordinary file below `dir`, named "folder/sub/file". Hidden files and
/// links stay behind.
fn walk(dir: &Path, name: &str, out: &mut Vec<(PathBuf, String)>) {
    let Ok(inside) = std::fs::read_dir(dir) else { return };
    for e in inside.flatten() {
        let n = e.file_name().to_string_lossy().into_owned();
        let Ok(kind) = e.file_type() else { continue };
        if n.starts_with('.') || n.eq_ignore_ascii_case("desktop.ini") || n.eq_ignore_ascii_case("thumbs.db") {
            continue;
        }
        if kind.is_dir() {
            walk(&e.path(), &format!("{name}/{n}"), out);
        } else if kind.is_file() {
            out.push((e.path(), format!("{name}/{n}")));
        }
    }
}

/// Names this exact file, so the phone finds the part of it that it already has.
fn transfer_key(path: &Path, size: u64, modified: u128, dir: &str, name: &str) -> String {
    use sha2::Digest;
    let digest = sha2::Sha256::digest(format!("{}\t{size}\t{modified}\t{dir}\t{name}", path.display()).as_bytes());
    hex::encode(&digest[..16])
}

/// Sends one file, going on from what the phone already has of it.
fn send(secret: &str, job: u64, local: &Path, dir: &str, name: &str, report: &mut dyn FnMut(u64, u64)) -> Result<String> {
    check(job)?;
    let mut file = std::fs::File::open(local).map_err(|e| here(format!("can't read {}", local.display()), e))?;
    let meta = file.metadata()?;
    let total = meta.len();
    let modified = meta.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_millis()).unwrap_or(0);
    let clean = |s: &str| s.chars().filter(|c| !c.is_control()).collect::<String>();
    let mut s = Stream::open(secret, Duration::from_secs(60))?;
    s.write_all(format!("SEND {total}\t{}\t{}\t{}\n", transfer_key(local, total, modified, dir, name), clean(dir), clean(name)).as_bytes())?;
    let head = s.read_line()?;
    let mut done = head.strip_prefix("OK ").and_then(|n| n.trim().parse::<u64>().ok()).filter(|d| *d <= total).ok_or_else(|| refused(&head))?;
    file.seek(SeekFrom::Start(done))?;
    let mut buf = vec![0u8; 128 * 1024];
    let mut ticker = Ticker::new(report);
    while done < total {
        check(job)?;
        let want = buf.len().min((total - done) as usize);
        let n = file.read(&mut buf[..want]).map_err(|e| here(format!("can't read {}", local.display()), e))?;
        if n == 0 {
            return Err(Refused(format!("{name} changed while it was being sent")).into());
        }
        s.write_all(&buf[..n])?;
        done += n as u64;
        ticker.moved(done, total);
    }
    // The phone answers once the file is in place.
    s.set_timeout(Duration::from_secs(120));
    let reply = s.read_line()?;
    s.close();
    reply.strip_prefix("OK ").map(String::from).ok_or_else(|| refused(&reply))
}

/// The same to a phone app before 0.4.0: into Download, always from the start.
fn push(secret: &str, job: u64, local: &Path, report: &mut dyn FnMut(u64, u64)) -> Result<String> {
    let mut file = std::fs::File::open(local).with_context(|| format!("opening {}", local.display()))?;
    let total = file.metadata()?.len();
    if total == 0 {
        bail!("{} is empty", local.display());
    }
    // The name rides on the command line: one plain line, no path.
    let name: String = local
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "pc-file".into())
        .chars()
        .filter(|c| !c.is_control())
        .collect();
    let mut s = Stream::open(secret, Duration::from_secs(60))?;
    s.write_all(format!("PUSH {total} {name}\n").as_bytes())?;
    let mut buf = vec![0u8; 128 * 1024];
    let mut done = 0u64;
    let mut ticker = Ticker::new(report);
    loop {
        check(job)?;
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        s.write_all(&buf[..n])?;
        done += n as u64;
        ticker.moved(done, total);
    }
    s.set_timeout(Duration::from_secs(120));
    let reply = s.read_line()?;
    s.close();
    match reply.strip_prefix("OK ") {
        Some(r) => Ok(r.to_string()),
        None => bail!("phone: {reply}"),
    }
}

// MARK: - Previews

/// Files the phone can make a preview of.
pub fn has_preview(name: &str) -> bool {
    let ext = name.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase()).unwrap_or_default();
    ["jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "heif", "avif", "dng", "mp4", "mov", "mkv", "webm", "3gp", "m4v"].contains(&ext.as_str())
}

/// Fetches previews over one stream (opening one takes several round trips)
/// until `paths` closes or the phone goes away.
pub fn previews(secret: &str, paths: std::sync::mpsc::Receiver<String>, events: std::sync::mpsc::Sender<crate::event::Event>) {
    let _ = (|| -> Result<()> {
        let mut s = Stream::open(secret, Duration::from_secs(60))?;
        s.write_all(b"THUM\n")?;
        if s.read_line()? != "OK" {
            // An older phone app: take the questions, so nobody asks again.
            for _ in paths {}
            return Ok(());
        }
        for path in paths {
            s.write_all(format!("{path}\n").as_bytes())?;
            let mut len = [0u8; 4];
            s.read_exact(&mut len)?;
            let len = u32::from_be_bytes(len) as usize;
            if len > 4 << 20 {
                bail!("preview too large");
            }
            let mut jpeg = vec![0u8; len];
            s.read_exact(&mut jpeg)?;
            events.send(crate::event::Event::Preview(path, crate::clipboard::decode_picture(&jpeg).ok()))?;
        }
        s.close();
        Ok(())
    })();
}

/// "3.2 MB", "870 KB" …
pub fn human_size(bytes: u64) -> String {
    let b = bytes as f64;
    if b >= 1e9 {
        format!("{:.1} GB", b / 1e9)
    } else if b >= 1e6 {
        format!("{:.1} MB", b / 1e6)
    } else if b >= 1e3 {
        format!("{:.0} KB", b / 1e3)
    } else {
        format!("{bytes} B")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_downloads_folder_in_any_language() {
        let home = Path::new("/home/x");
        let dirs = |line: &str| downloads_in(&format!("# made by xdg-user-dirs-update\nXDG_DESKTOP_DIR=\"$HOME/Bureau\"\n{line}\n"), home);
        if cfg!(not(windows)) {
            assert_eq!(dirs("XDG_DOWNLOAD_DIR=\"$HOME/T\u{e9}l\u{e9}chargements\""), Some(home.join("T\u{e9}l\u{e9}chargements")));
            assert_eq!(dirs("XDG_DOWNLOAD_DIR=\"/data/dl\""), Some(PathBuf::from("/data/dl")));
        }
        assert_eq!(dirs("XDG_DOWNLOAD_DIR=\"$HOME/\""), None);
        assert_eq!(dirs(""), None);
    }

    #[test]
    fn names_from_the_phone_are_safe_here() {
        assert_eq!(local_name("a:b?.jpg"), "a_b_.jpg");
        assert_eq!(local_name("con.txt"), "_con.txt");
        assert_eq!(local_name("COM1"), "_COM1");
        assert_eq!(local_name("Komodo. "), "Komodo");
        assert_eq!(local_name("..."), "_");
        assert_eq!(local_name("Übung é.pdf"), "Übung é.pdf");
        assert!(safe_relative("../x").is_none());
        assert!(safe_relative("a/../../x").is_none());
        assert_eq!(safe_relative("Trip/day 1/a.jpg"), Some(["Trip", "day 1", "a.jpg"].iter().collect()));
        assert_eq!(safe_relative("a\\..\\b"), Some(PathBuf::from("a_.._b")));
    }

    #[test]
    fn cancel_stops_only_what_was_queued() {
        let before = new_job();
        cancel_all();
        assert!(check(before).is_err());
        assert!(check(new_job()).is_ok());
    }
}
