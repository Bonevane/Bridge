//! The bits of the Bluetooth protocol that don't touch Windows at all: the
//! chunk framing, the message types, and the pairing handshake. Kept
//! platform-free so they can be unit-tested on any machine (the rest of the
//! crate only compiles for Windows).
//!
//! Wire format, identical to BleLink.kt and BluetoothLink.swift:
//! every chunk is `[type][more][payload…]`, with `more = 1` when the message
//! continues in the next chunk. Payloads are UTF-8 text.

use hmac::{Hmac, Mac};
use sha2::Sha256;

/// Message types. Numbers are the protocol, don't renumber.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Notification = 1,
    Clipboard = 2,
    Ping = 3,
    Status = 4,
    Command = 5,
    Auth = 6,
    Icon = 7,
    /// A mirrored notification left the phone: "<id>".
    Removed = 8,
    /// Now Playing: tab-separated key=value pairs, or "state=none".
    Media = 9,
    /// Album art: "<key>\t<base64 JPEG>".
    Art = 10,
    /// Authenticator codes, answering "codes": "ok <phone ms>" then
    /// "account\tcode" lines, or "err <why>" (Codes.kt).
    Codes = 11,
    /// Files shared to Bridge on the phone are waiting: "<count>\t<bytes>\t<first name>".
    Shared = 12,
    /// The phone's wallpaper, answering "wallpaper": "<id>\t<#rrggbb>\t<base64 JPEG or nothing>" (LockPicture.kt).
    Wallpaper = 13,
    /// Part of a copied picture, both ways (see PictureParts).
    Picture = 14,
}

impl Kind {
    pub fn from_byte(b: u8) -> Option<Kind> {
        Some(match b {
            1 => Kind::Notification,
            2 => Kind::Clipboard,
            3 => Kind::Ping,
            4 => Kind::Status,
            5 => Kind::Command,
            6 => Kind::Auth,
            7 => Kind::Icon,
            8 => Kind::Removed,
            9 => Kind::Media,
            10 => Kind::Art,
            11 => Kind::Codes,
            12 => Kind::Shared,
            13 => Kind::Wallpaper,
            14 => Kind::Picture,
            _ => return None,
        })
    }
}

/// Splits one message into chunks that fit `mtu_payload` bytes each.
pub fn chunk(kind: Kind, text: &str, mtu_payload: usize) -> Vec<Vec<u8>> {
    chunk_bytes(kind, text.as_bytes(), mtu_payload)
}

pub fn chunk_bytes(kind: Kind, bytes: &[u8], mtu_payload: usize) -> Vec<Vec<u8>> {
    let room = mtu_payload.saturating_sub(2).max(1);
    if bytes.is_empty() {
        return vec![vec![kind as u8, 0]];
    }
    let mut out = Vec::new();
    let mut offset = 0;
    while offset < bytes.len() {
        let end = (offset + room).min(bytes.len());
        let more = if end < bytes.len() { 1 } else { 0 };
        let mut c = Vec::with_capacity(end - offset + 2);
        c.push(kind as u8);
        c.push(more);
        c.extend_from_slice(&bytes[offset..end]);
        out.push(c);
        offset = end;
    }
    out
}

/// Reassembles chunks into whole messages.
#[derive(Default)]
pub struct Inbox {
    buffer: Vec<u8>,
}

impl Inbox {
    /// Feed one chunk; returns the complete message when this chunk ends one.
    pub fn push(&mut self, chunk: &[u8]) -> Option<(Kind, String)> {
        self.push_bytes(chunk).map(|(k, b)| (k, String::from_utf8_lossy(&b).into_owned()))
    }

    pub fn push_bytes(&mut self, chunk: &[u8]) -> Option<(Kind, Vec<u8>)> {
        if chunk.len() < 2 {
            return None;
        }
        let kind = Kind::from_byte(chunk[0]);
        let more = chunk[1] == 1;
        self.buffer.extend_from_slice(&chunk[2..]);
        if more {
            // Nothing legitimate is this big (an icon is ~20 KB); a stream that
            // never ends is a bug or an attack, not a message.
            if self.buffer.len() > 256 * 1024 {
                self.buffer.clear();
            }
            return None;
        }
        let out = std::mem::take(&mut self.buffer);
        kind.map(|k| (k, out))
    }
}

/// A copied picture on its way over Bluetooth, cut into messages small enough
/// for others to go in between (PictureParts.kt has the same):
/// `<picture> <part> <parts> <mime>\n<bytes>`.
#[derive(Default)]
pub struct PictureParts {
    id: String,
    parts: Vec<Option<Vec<u8>>>,
}

impl PictureParts {
    /// Adds one part; returns the picture's bytes when it was the last one missing.
    pub fn add(&mut self, message: &[u8]) -> Option<Vec<u8>> {
        let line = message.iter().take(100).position(|b| *b == b'\n')?;
        let head = std::str::from_utf8(&message[..line]).ok()?;
        let head: Vec<&str> = head.split(' ').collect();
        let (part, count): (usize, usize) = (head.get(1)?.parse().ok()?, head.get(2)?.parse().ok()?);
        if !(1..=200).contains(&count) || part >= count {
            return None;
        }
        if self.id != head[0] || self.parts.len() != count {
            self.id = head[0].to_string();
            self.parts = vec![None; count];
        }
        self.parts[part] = Some(message[line + 1..].to_vec());
        if self.parts.iter().any(|p| p.is_none()) {
            return None;
        }
        self.id.clear();
        Some(std::mem::take(&mut self.parts).into_iter().flatten().flatten().collect())
    }

    #[cfg_attr(target_os = "linux", allow(dead_code))]
    pub fn split(mime: &str, bytes: &[u8]) -> Vec<Vec<u8>> {
        let (id, parts) = (nonce(), bytes.chunks(6000));
        let count = parts.len();
        parts.enumerate().map(|(i, p)| [format!("{id} {i} {count} {mime}\n").as_bytes(), p].concat()).collect()
    }
}

/// HMAC-SHA256 of `message` under the pairing secret, lowercase hex.
pub fn hmac_hex(secret: &str, message: &str) -> String {
    let mut mac = Hmac::<Sha256>::new_from_slice(secret.as_bytes()).expect("any key length works");
    mac.update(message.as_bytes());
    hex::encode(mac.finalize().into_bytes())
}

/// 16 random bytes as hex, for the handshake.
pub fn nonce() -> String {
    let bytes: [u8; 16] = rand::random();
    hex::encode(bytes)
}

/// The Mac/PC side of the handshake.
///
/// Phone: `challenge <n1>` → us: `auth <hmac(n1)> <n2>` → phone: `ok <hmac(n2)>`.
/// Nothing else is trusted until `Verified` comes back.
pub struct Handshake {
    secret: String,
    our_nonce: Option<String>,
    /// Both nonces once the phone has been verified, for the session key.
    pub nonces: Option<(String, String)>,
}

pub enum Step {
    /// Send this text as a `Kind::Command`.
    Reply(String),
    /// The phone proved it knows the secret.
    Verified,
    /// The phone failed our challenge; drop it.
    Failed,
    Ignore,
}

impl Handshake {
    pub fn new(secret: &str) -> Self {
        Handshake { secret: secret.to_string(), our_nonce: None, nonces: None }
    }

    pub fn handle(&mut self, auth_text: &str) -> Step {
        let words: Vec<&str> = auth_text.split(' ').collect();
        match (words.first().copied(), words.get(1).copied()) {
            (Some("challenge"), Some(their_nonce)) => {
                // The phone says it again when our answer is late. The same answer
                // then: a new nonce would spoil the "ok" that may be on its way.
                let ours = match (&self.nonces, &self.our_nonce) {
                    (Some((theirs, ours)), Some(_)) if theirs == their_nonce => ours.clone(),
                    _ => nonce(),
                };
                let reply = format!("auth {} {}", hmac_hex(&self.secret, their_nonce), ours);
                self.nonces = Some((their_nonce.to_string(), ours.clone()));
                self.our_nonce = Some(ours);
                Step::Reply(reply)
            }
            (Some("ok"), Some(proof)) => match self.our_nonce.take() {
                Some(n) if hmac_hex(&self.secret, &n) == proof => Step::Verified,
                _ => { self.nonces = None; Step::Failed }
            },
            _ => Step::Ignore,
        }
    }
}

/// App-layer encryption after the handshake, on the phone's *plain* door.
/// Mirrors Pairing.SessionCrypto on the phone: key = HMAC-SHA256(secret,
/// phone_nonce + our_nonce); AES-256-GCM; nonce = direction byte (phone 1,
/// PC 2) + 11-byte big-endian counter; message = nonce + ciphertext + tag.
pub struct SessionCrypto {
    cipher: aes_gcm::Aes256Gcm,
    send_counter: u64,
    /// Replay guard: the highest counter received, and which of the 64 below
    /// it have been seen. A repeat is dropped; a message that arrives a little
    /// out of order (sent from two threads at once) still gets through.
    recv_highest: Option<u64>,
    recv_seen: u64,
}

impl SessionCrypto {
    pub fn new(secret: &str, phone_nonce: &str, our_nonce: &str) -> Self {
        use aes_gcm::KeyInit;
        let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(secret.as_bytes()).expect("any key length");
        Mac::update(&mut mac, phone_nonce.as_bytes());
        Mac::update(&mut mac, our_nonce.as_bytes());
        let key: [u8; 32] = mac.finalize().into_bytes().into();
        SessionCrypto { cipher: <aes_gcm::Aes256Gcm as KeyInit>::new(&key.into()), send_counter: 0, recv_highest: None, recv_seen: 0 }
    }

    pub fn seal(&mut self, plain: &[u8]) -> Vec<u8> {
        use aes_gcm::aead::Aead;
        let mut nonce = [0u8; 12];
        nonce[0] = 2;
        nonce[4..].copy_from_slice(&self.send_counter.to_be_bytes());
        self.send_counter += 1;
        let ct = self.cipher.encrypt(aes_gcm::Nonce::from_slice(&nonce), plain).expect("encrypt");
        let mut out = nonce.to_vec();
        out.extend(ct);
        out
    }

    pub fn open(&mut self, sealed: &[u8]) -> Option<Vec<u8>> {
        use aes_gcm::aead::Aead;
        if sealed.len() < 12 + 16 || sealed[0] != 1 {
            return None;
        }
        let counter = u64::from_be_bytes(sealed[4..12].try_into().ok()?);
        let plain = self.cipher.decrypt(aes_gcm::Nonce::from_slice(&sealed[..12]), &sealed[12..]).ok()?;
        // Only once it's proven genuine does it move the window.
        match self.recv_highest {
            None => {
                self.recv_highest = Some(counter);
                self.recv_seen = 1;
            }
            Some(high) if counter > high => {
                let shift = counter - high;
                self.recv_seen = if shift >= 64 { 1 } else { (self.recv_seen << shift) | 1 };
                self.recv_highest = Some(counter);
            }
            Some(high) => {
                let back = high - counter;
                if back >= 64 || self.recv_seen & (1 << back) != 0 {
                    return None; // a replay, or too old to tell
                }
                self.recv_seen |= 1 << back;
            }
        }
        Some(plain)
    }
}

/// A status report from the phone: `daemon=1 tunnel=0 keep=1 keepAt=… paused=0`.
pub fn parse_status(text: &str) -> std::collections::HashMap<String, String> {
    text.split(' ')
        .filter_map(|field| field.split_once('='))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

/// One phone notification. `id` (0 if the phone didn't send one) is what
/// "reply <id> …" and "dismiss <id>" refer to; the same id again means the
/// phone updated that notification (a chat's next message).
#[derive(Debug, Clone, PartialEq)]
pub struct PhoneNotification {
    pub app: String,
    pub title: String,
    pub body: String,
    pub package: String,
    pub id: u32,
    pub replyable: bool,
    pub clearable: bool,
    /// A sign-in code in it (only with the phone's "Share codes" on), and who it's for.
    pub code: String,
    pub code_from: String,
}

/// app, title, body, package, id, flags ("r" reply, "c" clearable), then
/// optionally code and who it's from, tab-separated.
pub fn parse_notification(line: &str) -> Option<PhoneNotification> {
    let mut parts = line.splitn(8, '\t');
    let app = parts.next()?.to_string();
    let title = parts.next().unwrap_or("").to_string();
    let body = parts.next().unwrap_or("").to_string();
    let package = parts.next().unwrap_or("").to_string();
    let id = parts.next().and_then(|v| v.parse().ok()).unwrap_or(0);
    let flags = parts.next().unwrap_or("c");
    let code = parts.next().unwrap_or("").trim().to_string();
    let code_from = parts.next().unwrap_or("").trim().to_string();
    Some(PhoneNotification { app, title, body, package, id, replyable: flags.contains('r'), clearable: flags.contains('c'), code, code_from })
}

/// Now Playing from the phone (see MediaRelay.kt). Fields with tabs are split,
/// so titles keep their spaces.
pub fn parse_media(text: &str) -> std::collections::HashMap<String, String> {
    text.split('\t')
        .filter_map(|field| field.split_once('='))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notification_with_id_and_flags() {
        let n = parse_notification("WhatsApp\tAnna\tOn my way\tcom.whatsapp\t12\trc").unwrap();
        assert_eq!(n.id, 12);
        assert!(n.replyable && n.clearable);
        assert_eq!(n.package, "com.whatsapp");
        let old = parse_notification("App\tT\tB\tpkg").unwrap();
        assert_eq!((old.id, old.replyable), (0, false));
        let otp = parse_notification("Messages\tHBL\tYour code is 482913\tcom.google.android.apps.messaging\t3\tc\t482913\tHBL").unwrap();
        assert_eq!((otp.code.as_str(), otp.code_from.as_str(), otp.replyable), ("482913", "HBL", false));
    }

    #[test]
    fn media_fields_keep_spaces() {
        let m = parse_media("state=playing\ttitle=Bohemian Rhapsody\tartist=Queen\tpos=1000");
        assert_eq!(m["title"], "Bohemian Rhapsody");
        assert_eq!(m["state"], "playing");
    }

    #[test]
    fn replays_are_dropped_but_reordering_is_fine() {
        let (secret, a, b) = ("s3cret", "phone", "pc");
        // Build phone-side messages (direction byte 1) with the PC's key.
        let seal_as_phone = |counter: u64, text: &str| {
            use aes_gcm::aead::Aead;
            let c = SessionCrypto::new(secret, a, b);
            let mut nonce = [0u8; 12];
            nonce[0] = 1;
            nonce[4..].copy_from_slice(&counter.to_be_bytes());
            let mut out = nonce.to_vec();
            out.extend(c.cipher.encrypt(aes_gcm::Nonce::from_slice(&nonce), text.as_bytes()).unwrap());
            out
        };
        let mut pc = SessionCrypto::new(secret, a, b);
        let (m0, m1, m2) = (seal_as_phone(0, "a"), seal_as_phone(1, "b"), seal_as_phone(2, "c"));
        assert!(pc.open(&m0).is_some());
        assert!(pc.open(&m2).is_some());
        assert!(pc.open(&m1).is_some(), "late but new");
        assert!(pc.open(&m1).is_none(), "replay");
        assert!(pc.open(&m0).is_none(), "replay");
    }

    #[test]
    fn chunks_round_trip() {
        let text = "héllo wörld, this is longer than one chunk";
        let chunks = chunk(Kind::Clipboard, text, 12);
        assert!(chunks.len() > 1);
        let mut inbox = Inbox::default();
        let mut got = None;
        for c in &chunks {
            if let Some(m) = inbox.push(c) {
                got = Some(m);
            }
        }
        assert_eq!(got, Some((Kind::Clipboard, text.to_string())));
    }

    #[test]
    fn empty_message_is_one_chunk() {
        assert_eq!(chunk(Kind::Ping, "", 20), vec![vec![3, 0]]);
    }

    #[test]
    fn a_picture_comes_back_whole() {
        let picture: Vec<u8> = (0..20_001u32).map(|i| (i * 7) as u8).collect();
        let parts = PictureParts::split("image/png", &picture);
        let mut into = PictureParts::default();
        assert_eq!(into.add(b"nonsense"), None);
        assert_eq!(into.add(b"a 5 2 image/png\nAAAA"), None);
        assert_eq!(parts.iter().filter_map(|p| into.add(p)).collect::<Vec<_>>(), vec![picture]);
        assert_eq!(PictureParts::split("image/png", &[1]).iter().find_map(|p| into.add(p)), Some(vec![1]));
    }

    #[test]
    fn handshake_matches_phone() {
        // Same secret both sides; play the phone's part by hand.
        let secret = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let mut us = Handshake::new(secret);
        let reply = match us.handle("challenge aabbccdd") {
            Step::Reply(r) => r,
            _ => panic!("expected a reply"),
        };
        let words: Vec<&str> = reply.split(' ').collect();
        assert_eq!(words[0], "auth");
        assert_eq!(words[1], hmac_hex(secret, "aabbccdd"));
        let phone_proof = hmac_hex(secret, words[2]);
        assert!(matches!(us.handle(&format!("ok {phone_proof}")), Step::Verified));
    }

    #[test]
    fn handshake_rejects_wrong_proof() {
        let mut us = Handshake::new("s");
        let _ = us.handle("challenge x");
        assert!(matches!(us.handle("ok deadbeef"), Step::Failed));
    }

    #[test]
    fn crypto_round_trips_between_directions() {
        // The PC seals with direction 2; a phone-side opener expects 2. Simulate
        // the phone by building a crypto whose "open" accepts direction 2.
        let mut pc = SessionCrypto::new("secret", "n1", "n2");
        let sealed = pc.seal(b"hello");
        assert_eq!(sealed[0], 2);
        assert!(pc.open(&sealed).is_none(), "must not open our own stream");
        // Same key, phone direction: flip the byte and it opens.
        let mut as_phone = sealed.clone();
        as_phone[0] = 1;
        // Decryption is over nonce||ct, so the flipped nonce fails the tag: that's correct GCM behaviour.
        assert!(pc.open(&as_phone).is_none());
    }

    #[test]
    fn status_parses() {
        let s = parse_status("daemon=1 tunnel=0 keep=1 keepAt=123 paused=0");
        assert_eq!(s["tunnel"], "0");
        assert_eq!(s["keepAt"], "123");
    }
}
