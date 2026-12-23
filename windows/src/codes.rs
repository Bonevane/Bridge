//! Codes: sign-in codes from the phone's texts and email (they arrive inside
//! notifications, see protocol::PhoneNotification), and Google
//! Authenticator's codes, which the phone's helper reads on request (Codes.kt
//! and Daemon.authCodes). Only with the phone's "Share codes with computers"
//! on: the phone sends nothing code-shaped otherwise.

use crate::{CodeItem, CodesState, PhoneState, PhoneWindow};
use slint::ComponentHandle;
use std::time::{Duration, Instant};

/// How long a code from a text or email stays in Recent and on the card.
const RECENT_LIFETIME: Duration = Duration::from_secs(10 * 60);

pub struct RecentCode {
    pub code: String,
    pub from: String,
    pub app: String,
    pub at: Instant,
}

#[derive(Clone, PartialEq)]
pub enum Load {
    Idle,
    Loading(Instant),
    Ready,
    Failed(String),
}

pub struct Codes {
    pub window: PhoneWindow,
    pub recent: Vec<RecentCode>,
    /// Authenticator's accounts: its label ("Issuer: account") and code.
    pub accounts: Vec<(String, String)>,
    pub load: Load,
    /// The phone's clock when it read them, and ours when they arrived: the
    /// countdown runs on the phone's clock.
    phone_ms: i64,
    received: Instant,
    pub search: String,
    /// The phone's "Share codes with computers", from its status.
    pub sharing: bool,
    copied: Option<(String, Instant)>,
    /// Take this code off the clipboard at this time, if it's still there.
    pub clear_at: Option<(String, Instant)>,
    last_tick: Instant,
}

impl Codes {
    pub fn new(window: PhoneWindow) -> Self {
        Codes {
            window,
            recent: Vec::new(),
            accounts: Vec::new(),
            load: Load::Idle,
            phone_ms: 0,
            received: Instant::now(),
            search: String::new(),
            sharing: false,
            copied: None,
            clear_at: None,
            last_tick: Instant::now(),
        }
    }

    pub fn add_recent(&mut self, code: &str, from: &str, app: &str) {
        self.recent.retain(|c| c.code != code);
        let from = if from.is_empty() { app } else { from };
        self.recent.insert(0, RecentCode { code: code.into(), from: from.into(), app: app.into(), at: Instant::now() });
        self.recent.truncate(8);
    }

    /// The newest code, while it's fresh enough to be the one you're waiting for.
    pub fn latest(&self) -> Option<&RecentCode> {
        self.recent.first().filter(|c| c.at.elapsed() < RECENT_LIFETIME)
    }

    fn phone_now_ms(&self) -> i64 {
        self.phone_ms + self.received.elapsed().as_millis() as i64
    }

    pub fn seconds_left(&self) -> i32 {
        30 - ((self.phone_now_ms() / 1000) % 30) as i32
    }

    pub fn is_stale(&self) -> bool {
        self.phone_ms == 0 || self.phone_now_ms() / 30_000 != self.phone_ms / 30_000
    }

    /// The phone's answer: "ok <ms>\naccount\tcode…" or "err <why>".
    pub fn receive(&mut self, text: &str) {
        let mut lines = text.lines().filter(|l| !l.is_empty());
        let first = lines.next().unwrap_or("err failed");
        if let Some(ms) = first.strip_prefix("ok ") {
            self.phone_ms = ms.trim().parse().unwrap_or(0);
            self.received = Instant::now();
            self.accounts = lines
                .filter_map(|l| l.split_once('\t'))
                .map(|(n, c)| (n.to_string(), c.to_string()))
                .collect();
            self.load = Load::Ready;
        } else {
            let why = first.strip_prefix("err ").unwrap_or("failed").trim().to_string();
            if why == "off" {
                self.sharing = false;
            }
            self.load = Load::Failed(why);
        }
    }

    pub fn mark_copied(&mut self, code: &str) {
        self.copied = Some((code.to_string(), Instant::now()));
        self.clear_at = Some((code.to_string(), Instant::now() + Duration::from_secs(60)));
    }

    pub fn copied_code(&self) -> Option<&str> {
        self.copied.as_ref().filter(|(_, at)| at.elapsed() < Duration::from_millis(1500)).map(|(c, _)| c.as_str())
    }

    /// Once a second at most: true when it's time to redraw.
    pub fn due(&mut self) -> bool {
        if self.last_tick.elapsed() < Duration::from_millis(1000) {
            return false;
        }
        self.last_tick = Instant::now();
        self.recent.retain(|c| c.at.elapsed() < RECENT_LIFETIME);
        if let Load::Loading(since) = self.load {
            if since.elapsed() > Duration::from_secs(30) {
                self.load = Load::Failed("timeout".into());
            }
        }
        true
    }

    pub fn visible(&self) -> bool {
        self.window.window().is_visible() && self.window.global::<PhoneState>().get_section() == 2
    }

    pub fn render(&self) {
        let w = self.window.global::<CodesState>();
        let recent: Vec<CodeItem> = self
            .recent
            .iter()
            .map(|c| {
                let mins = c.at.elapsed().as_secs() / 60;
                CodeItem {
                    title: c.from.clone().into(),
                    detail: format!("{} · {}", c.app, if mins == 0 { "now".to_string() } else { format!("{mins} min ago") }).into(),
                    code: spaced(&c.code).into(),
                    seconds: -1,
                    mail: c.app.to_lowercase().contains("mail"),
                }
            })
            .collect();
        w.set_recent(std::rc::Rc::new(slint::VecModel::from(recent)).into());
        w.set_recent_empty(
            if self.sharing {
                "Codes from texts and email show up here"
            } else {
                "Turn on \u{201c}Share codes with computers\u{201d} in Bridge on your phone."
            }
            .into(),
        );

        let left = if self.is_stale() { 0 } else { self.seconds_left() };
        let needle = self.search.to_lowercase();
        let accounts: Vec<CodeItem> = self
            .accounts
            .iter()
            .filter(|(n, _)| needle.is_empty() || n.to_lowercase().contains(&needle))
            .map(|(n, c)| {
                let (issuer, account) = n.split_once(": ").unwrap_or((n.as_str(), ""));
                CodeItem { title: issuer.into(), detail: account.into(), code: spaced(c).into(), seconds: left, mail: false }
            })
            .collect();
        let shown = accounts.len();
        w.set_accounts(std::rc::Rc::new(slint::VecModel::from(accounts)).into());
        w.set_loading(matches!(self.load, Load::Loading(_)));
        let (note, retry) = match &self.load {
            Load::Failed(why) if self.accounts.is_empty() || why == "off" => (describe(why), why != "off"),
            Load::Idle | Load::Loading(_) if self.accounts.is_empty() => ("Reading Authenticator on the phone…".to_string(), false),
            _ if shown == 0 && !needle.is_empty() => (format!("No account matches \u{201c}{}\u{201d}", self.search), false),
            _ => (String::new(), false),
        };
        w.set_auth_note(note.into());
        w.set_can_retry(retry);
        w.set_copied(self.copied_code().map(spaced).unwrap_or_default().into());
    }
}

/// "482913" → "482 913", the way Authenticator shows it.
pub fn spaced(code: &str) -> String {
    if code.len() < 6 || !code.is_ascii() {
        return code.to_string();
    }
    let mid = code.len() / 2;
    format!("{} {}", &code[..mid], &code[mid..])
}

pub fn describe(why: &str) -> String {
    match why {
        "off" => "Turn on \u{201c}Share codes with computers\u{201d} in Bridge on your phone.",
        "helper" => "The phone\u{2019}s helper isn\u{2019}t running. Turn on Keep Ready on the phone, or mirror it once.",
        "noapp" => "Google Authenticator isn\u{2019}t installed on the phone.",
        "nocodes" => "Authenticator didn\u{2019}t show any codes. If it has its own screen lock, Bridge can\u{2019}t read it.",
        "unreachable" => "The phone isn\u{2019}t nearby. Codes come over Bluetooth, or over the tunnel while it\u{2019}s on.",
        "timeout" => "The phone didn\u{2019}t answer.",
        _ => "Couldn\u{2019}t read Authenticator on the phone.",
    }
    .to_string()
}
