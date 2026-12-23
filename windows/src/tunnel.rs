//! The internet tunnel to the phone and the one-line control protocol over
//! it. Same shape as the Mac: a bundled `dumbpipe.exe` listens on
//! 127.0.0.1:7555 and forwards every connection over iroh to the phone's
//! ControlProxy. Every stream opens with `AUTH <secret>\n` (see Pairing.kt).
//!
//! dumbpipe is a separate process rather than iroh-in-process for now: it is
//! proven against the phone, and this client can't be run on the machine it
//! is written on, so fewer moving parts wins. Swapping in the iroh crate
//! later changes only this file.

use anyhow::{anyhow, bail, Context, Result};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

pub const LOCAL_PORT: u16 = 7555;

/// iroh's wording when dumbpipe loses its relay. dumbpipe keeps running and
/// keeps the local port open when that happens, so the process looking alive
/// says nothing: the app asks the phone something instead (see
/// `App::watch_session`).
const RELAY_TROUBLE: [&str; 5] = [
    "Lost connection to relay server",
    "Failed to connect to relay server",
    "Failed to handshake with relay server",
    "Failed to connect to the home relay",
    "Ping timeout",
];

/// iroh reports those as warnings, and dumbpipe prints only errors unless
/// asked: this asks, for the relay code alone.
const LOG_FILTER: &str = "error,iroh::socket::transports::relay=warn";

pub struct Tunnel {
    child: Child,
    relay_trouble: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl Tunnel {
    /// dumbpipe next to Bridge (the CI build puts it there), or on PATH.
    fn dumbpipe() -> Result<std::path::PathBuf> {
        let name = format!("dumbpipe{}", std::env::consts::EXE_SUFFIX);
        let beside = crate::updater::install_path().with_file_name(&name);
        if beside.exists() {
            return Ok(beside);
        }
        Ok(std::path::PathBuf::from(name))
    }

    pub fn start(ticket: &str) -> Result<Tunnel> {
        let exe = Self::dumbpipe()?;
        let mut command = Command::new(&exe);
        command
            .args(["connect-tcp", "--addr", &format!("127.0.0.1:{LOCAL_PORT}"), ticket])
            .env("RUST_LOG", LOG_FILTER)
            .env("NO_COLOR", "1") // no terminal colour codes in the log
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .creation_flags_no_window();
        die_with_this_thread(&mut command);
        let mut child = command.spawn().with_context(|| format!("starting {}", exe.display()))?;
        tie_to_this_process(&child);
        crate::log!("tunnel", "dumbpipe started");
        let relay_trouble = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        if let Some(stderr) = child.stderr.take() {
            let flag = relay_trouble.clone();
            std::thread::spawn(move || {
                for line in BufReader::new(stderr).lines().map_while(Result::ok) {
                    // dumbpipe prints this machine's own iroh key on start; keep it out of the log.
                    let line = if line.starts_with("using secret key") { "using secret key (redacted)".to_string() } else { line };
                    crate::log!("tunnel", "{line}");
                    if RELAY_TROUBLE.iter().any(|t| line.contains(t)) {
                        crate::log!("tunnel", "lost the relay server; checking whether the phone still answers");
                        flag.store(true, std::sync::atomic::Ordering::SeqCst);
                    }
                }
            });
        }
        Ok(Tunnel { child, relay_trouble })
    }

    /// True once after dumbpipe reported losing its relay.
    pub fn take_relay_trouble(&self) -> bool {
        self.relay_trouble.swap(false, std::sync::atomic::Ordering::SeqCst)
    }

    pub fn is_running(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn stop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        crate::log!("tunnel", "dumbpipe stopped");
    }
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        let _ = self.child.kill();
    }
}

/// Linux's version of the job object below: the kernel kills dumbpipe when
/// Bridge goes, however it goes. It's tied to the *thread* that started it,
/// which is why this must only run on the UI thread (it lives as long as Bridge).
#[cfg(target_os = "linux")]
fn die_with_this_thread(command: &mut Command) {
    use std::os::unix::process::CommandExt;
    unsafe {
        command.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        });
    }
}

#[cfg(windows)]
fn die_with_this_thread(_command: &mut Command) {}

#[cfg(target_os = "linux")]
fn tie_to_this_process(_child: &Child) {}

/// Puts a child in a job object that Windows kills when Bridge exits, for
/// whatever reason (quit, crash, Task Manager). That's what keeps a stray
/// dumbpipe from holding the port after a crash. It replaces running
/// `taskkill /F /IM dumbpipe.exe` before every start, which is the kind of
/// "kill processes by name" behaviour antivirus heuristics flag.
#[cfg(windows)]
fn tie_to_this_process(child: &Child) {
    use std::os::windows::io::AsRawHandle;
    use std::sync::OnceLock;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    // One job for the app's lifetime; its handle closes when the process ends.
    static JOB: OnceLock<Option<usize>> = OnceLock::new();
    let job = JOB.get_or_init(|| unsafe {
        let job = CreateJobObjectW(None, windows::core::PCWSTR::null()).ok()?;
        let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            &info as *const _ as *const _,
            std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )
        .ok()?;
        Some(job.0 as usize)
    });
    if let Some(job) = job {
        unsafe {
            if let Err(e) = AssignProcessToJobObject(HANDLE(*job as *mut _), HANDLE(child.as_raw_handle() as *mut _)) {
                crate::log!("tunnel", "couldn't tie dumbpipe to Bridge's lifetime: {e}");
            }
        }
    }
}

/// Hides the console window a child process would otherwise flash open.
pub(crate) trait NoWindow {
    fn creation_flags_no_window(&mut self) -> &mut Self;
}
impl NoWindow for Command {
    #[cfg(windows)]
    fn creation_flags_no_window(&mut self) -> &mut Self {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        self.creation_flags(CREATE_NO_WINDOW)
    }
    #[cfg(not(windows))]
    fn creation_flags_no_window(&mut self) -> &mut Self {
        self
    }
}

/// One connection through the tunnel, already authenticated.
pub struct Stream {
    inner: TcpStream,
}

impl Stream {
    pub fn open(secret: &str, timeout: Duration) -> Result<Stream> {
        let addr = format!("127.0.0.1:{LOCAL_PORT}").parse().unwrap();
        let mut inner = TcpStream::connect_timeout(&addr, Duration::from_secs(5)).context("tunnel not listening")?;
        inner.set_read_timeout(Some(timeout))?;
        inner.set_nodelay(true)?;
        inner.write_all(format!("AUTH {secret}\n").as_bytes())?;
        Ok(Stream { inner })
    }

    pub fn write_all(&mut self, bytes: &[u8]) -> Result<()> {
        Ok(self.inner.write_all(bytes)?)
    }

    pub fn read_line(&mut self) -> Result<String> {
        self.read_long_line(4096)
    }

    pub fn read_long_line(&mut self, limit: usize) -> Result<String> {
        let mut line = Vec::new();
        let mut byte = [0u8; 1];
        loop {
            let n = self.inner.read(&mut byte)?;
            if n == 0 {
                bail!("connection closed");
            }
            if byte[0] == b'\n' {
                break;
            }
            line.push(byte[0]);
            if line.len() > limit {
                bail!("line too long");
            }
        }
        Ok(String::from_utf8_lossy(&line).into_owned())
    }

    /// Whatever is available, up to `buf.len()`; 0 means the phone closed it.
    pub fn read(&mut self, buf: &mut [u8]) -> Result<usize> {
        Ok(self.inner.read(buf)?)
    }

    pub fn set_timeout(&self, timeout: Duration) {
        let _ = self.inner.set_read_timeout(Some(timeout));
    }

    /// For streams where silence is normal.
    pub fn wait_forever(&self) {
        let _ = self.inner.set_read_timeout(None);
    }

    pub fn read_exact(&mut self, buf: &mut [u8]) -> Result<()> {
        Ok(self.inner.read_exact(buf)?)
    }

    pub fn close(&self) {
        let _ = self.inner.shutdown(Shutdown::Both);
    }

    /// A second handle on the same socket, so one thread can read device
    /// messages while another writes control messages.
    pub fn try_clone_for_read(&self) -> Result<Stream> {
        let inner = self.inner.try_clone()?;
        inner.set_read_timeout(None)?;
        Ok(Stream { inner })
    }
}

/// Whether dumbpipe is taking connections yet. (Says nothing about the phone.)
pub fn listening() -> bool {
    let addr = format!("127.0.0.1:{LOCAL_PORT}").parse().unwrap();
    TcpStream::connect_timeout(&addr, Duration::from_millis(300)).is_ok()
}

/// One-line command → one-line reply ("OK …" / "ERR …").
pub fn control(secret: &str, command: &str, timeout: Duration) -> Result<String> {
    let mut s = Stream::open(secret, timeout)?;
    s.write_all(format!("{command}\n").as_bytes())?;
    let reply = s.read_line()?;
    s.close();
    if reply.is_empty() {
        return Err(anyhow!("no reply"));
    }
    Ok(reply)
}
