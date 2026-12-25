//! "Report a problem": what you typed goes to Bridge's maker (reports/ in the
//! repository), with the versions and, if you leave that on, the end of the
//! log. Only when you click Send.
//!
//! And, once per install, that there is one: "windows" or "linux", Bridge's
//! version and the system's. No name, no id.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

const SERVER: &str = "https://bridge-reports.fly.dev/report";
/// Where reports go now, so it can move without an update. SERVER is the one we know.
const ADDRESSES: &str = "https://raw.githubusercontent.com/Bonevane/Bridge/main/reports/address.txt";

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Outcome { Sent, Kept, Refused }

/// What goes along by itself; the form shows it.
pub fn facts(system: &str, phone: &HashMap<String, String>) -> String {
    let mut facts = format!("{system}, Bridge {}", env!("CARGO_PKG_VERSION"));
    if let Some(model) = phone.get("model").filter(|m| !m.is_empty()) {
        facts += &format!("\n{}", model.replace('_', " "));
        if let Some(sdk) = phone.get("sdk") {
            facts += &format!(", Android API {sdk}");
        }
        if let Some(ver) = phone.get("ver") {
            facts += &format!(", Bridge {ver}");
        }
    }
    facts
}

/// Blocking. What can't be sent now is kept, and [start_retrying] sends it later.
pub fn send(message: &str, contact: &str, facts: &str, with_log: bool) -> Outcome {
    let log = if with_log {
        let path = crate::store::data_dir().join("Bridge.log");
        tail(&tidy(&tail(&String::from_utf8_lossy(&std::fs::read(path).unwrap_or_default()), 40_000)), 20_000)
    } else {
        String::new()
    };
    let body = serde_json::json!({
        "message": message.chars().take(5000).collect::<String>(),
        "contact": contact.chars().take(200).collect::<String>(),
        "facts": facts,
        "log": log,
    });
    let body = body.to_string();
    let outcome = deliver(&body, "report");
    if outcome == Outcome::Kept {
        keep(&folder(), &body);
    }
    outcome
}

/// Counts the install and sends what couldn't be sent before: now, and then every hour.
pub fn start_retrying() {
    std::thread::spawn(|| loop {
        count_install();
        for file in kept(&folder()) {
            let age = file.metadata().and_then(|m| m.modified()).ok().and_then(|t| t.elapsed().ok()).unwrap_or_default();
            if age < Duration::from_secs(30 * 86_400) {
                let Ok(body) = std::fs::read_to_string(&file) else { continue };
                if deliver(&body, "report") == Outcome::Kept {
                    break; // still no way through
                }
                crate::log!("", "sent a problem report that was waiting");
            }
            let _ = std::fs::remove_file(&file);
        }
        std::thread::sleep(Duration::from_secs(3600));
    });
}

fn count_install() {
    let counted = crate::store::data_dir().join("counted");
    if counted.exists() || std::env::var_os("CI").is_some() {
        return; // or a build machine trying it out
    }
    let body = serde_json::json!({
        "app": if cfg!(windows) { "windows" } else { "linux" },
        "bridge": env!("CARGO_PKG_VERSION"),
        "system": plain_system(&crate::system_name()),
    });
    if deliver(&body.to_string(), "installed") != Outcome::Kept {
        let _ = std::fs::create_dir_all(crate::store::data_dir());
        let _ = std::fs::write(counted, "");
    }
}

/// "Windows 10.0.26100", "Fedora Linux 43": without the build's last number or the desktop.
fn plain_system(name: &str) -> String {
    let name = match name.split_once("[Version ") {
        Some((before, version)) => format!("{before}{}", version.trim_end_matches(']').split('.').take(3).collect::<Vec<_>>().join(".")),
        None => name.split(" (").next().unwrap_or(name).to_string(),
    };
    let name: String = name.chars().filter(|c| c.is_ascii_alphanumeric() || " .-_".contains(*c)).take(48).collect();
    if name.trim().is_empty() { "unknown".into() } else { name.trim().into() }
}

fn folder() -> PathBuf {
    crate::store::data_dir().join("reports")
}

fn kept(folder: &Path) -> Vec<PathBuf> {
    let mut files: Vec<_> = std::fs::read_dir(folder).into_iter().flatten().flatten().map(|f| f.path())
        .filter(|p| p.extension().is_some_and(|e| e == "json")).collect();
    files.sort();
    files
}

fn keep(folder: &Path, body: &str) {
    let _ = std::fs::create_dir_all(folder);
    let old = kept(folder);
    for file in &old[..old.len().saturating_sub(4)] {
        let _ = std::fs::remove_file(file);
    }
    let _ = std::fs::write(folder.join(format!("{}.json", chrono::Utc::now().timestamp_millis())), body);
}

fn deliver(body: &str, what: &str) -> Outcome {
    let listed = crate::updater::agent(3).get(ADDRESSES).timeout(Duration::from_secs(6)).call().ok().and_then(|r| r.into_string().ok());
    let mut list = read_addresses(&listed.unwrap_or_default());
    if !list.iter().any(|a| a == SERVER) {
        list.push(SERVER.into());
    }
    for address in list {
        let address = address.strip_suffix("report").map(|base| format!("{base}{what}")).unwrap_or(address);
        // It may have to wake up first.
        match crate::updater::agent(0).post(&address).timeout(Duration::from_secs(30)).set("Content-Type", "application/json").send_string(body) {
            Ok(r) if r.status() == 200 => return Outcome::Sent,
            Err(ureq::Error::Status(400 | 413, _)) => return Outcome::Refused, // it won't get better by waiting
            Err(e) => crate::log!("", "report not sent: {e}"),
            Ok(r) => crate::log!("", "report not sent: {}", r.status()),
        }
    }
    Outcome::Kept
}

fn read_addresses(text: &str) -> Vec<String> {
    text.lines().map(str::trim).filter(|l| l.starts_with("https://") && !l.contains(' ')).take(3).map(String::from).collect()
}

fn tail(text: &str, most: usize) -> String {
    let skip = text.chars().count().saturating_sub(most);
    text.chars().skip(skip).collect()
}

/// The log without what's nobody's business: keys, tickets, serial numbers,
/// email addresses and your account's name.
fn tidy(log: &str) -> String {
    let home = std::env::var(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).unwrap_or_default();
    let mut out = String::with_capacity(log.len());
    for line in log.lines() {
        let line = if home.len() > 3 { line.replace(&home, "~") } else { line.to_string() };
        let line = match (line.find("setting up "), line.rfind(" (")) {
            (Some(at), Some(end)) if at < end => line[..end].to_string(),
            _ => line,
        };
        let words: Vec<String> = line.split(' ').map(tidy_word).collect();
        out += &words.join(" ");
        out.push('\n');
    }
    out
}

fn tidy_word(word: &str) -> String {
    if word.find('@').is_some_and(|at| at > 0 && word[at..].contains('.')) {
        return "(email)".into();
    }
    let mut out = String::new();
    let mut run = String::new();
    for c in word.chars().chain(std::iter::once('\0')) {
        if c.is_ascii_alphanumeric() {
            run.push(c);
            continue;
        }
        if run.starts_with("endpoint") && run.len() >= 28 {
            out += "endpoint…";
        } else if run.len() >= 32 && run.chars().all(|c| c.is_ascii_hexdigit()) {
            out.push('…');
        } else {
            out += &run;
        }
        run.clear();
        if c != '\0' {
            out.push(c);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_log_goes_without_keys_and_addresses() {
        let key = "0123456789abcdef".repeat(4);
        let log = format!("connect-tcp endpointabc123def456ghi789jkl012 key={key}, from someone@example.com port 45813\n[usb] setting up Pixel 9 Pro (4B1234567)");
        assert_eq!(tidy(&log), "connect-tcp endpoint… key=…, from (email) port 45813\n[usb] setting up Pixel 9 Pro\n");
    }

    #[test]
    fn only_secure_addresses() {
        assert_eq!(read_addresses("# moved\nhttps://new.example/report\r\n\nhttp://plain.example/report\n https://old.example/report \n"),
            ["https://new.example/report", "https://old.example/report"]);
    }

    #[test]
    fn systems_without_details() {
        assert_eq!(plain_system("Windows [Version 10.0.26100.4349]"), "Windows 10.0.26100");
        assert_eq!(plain_system("Fedora Linux 43 (KDE Plasma) (KDE, wayland)"), "Fedora Linux 43");
        assert_eq!(plain_system(""), "unknown");
    }

    #[test]
    fn keeps_the_last_five() {
        let folder = std::env::temp_dir().join(format!("bridge-reports-test-{}", std::process::id()));
        for i in 0..7 {
            keep(&folder, &i.to_string());
            std::thread::sleep(Duration::from_millis(3));
        }
        let left: Vec<_> = kept(&folder).iter().map(|f| std::fs::read_to_string(f).unwrap()).collect();
        let _ = std::fs::remove_dir_all(&folder);
        assert_eq!(left, ["2", "3", "4", "5", "6"]);
    }

    #[test]
    fn facts_name_the_versions_only() {
        let phone = [("model", "Pixel_9_Pro"), ("sdk", "37"), ("ver", "0.4.0"), ("ticket", "secret")]
            .map(|(k, v)| (k.to_string(), v.to_string())).into();
        let said = facts("Fedora Linux 43", &phone);
        assert!(said.ends_with("\nPixel 9 Pro, Android API 37, Bridge 0.4.0") && !said.contains("secret"));
    }
}
