//! Bridge's settings, the same set as the Mac's Settings window, kept as
//! JSON in %APPDATA%\Bridge\settings.json. "Launch at login" is a Run key.

use std::path::PathBuf;

#[derive(Clone, Debug, PartialEq)]
pub struct Settings {
    pub launch_at_login: bool,
    pub use_bluetooth: bool,
    pub mirror_notifications: bool,
    pub notifications_anywhere: bool,
    pub sync_clipboard: bool,
    pub background_clipboard: bool,
    pub keep_ready: bool,
    /// Unix millis of the last change, for last-write-wins with the phone.
    pub keep_ready_changed_at: i64,
    pub max_size: i32,
    pub bitrate_mbps: i32,
    pub turn_screen_off: bool,
    pub mute_phone: bool,
    /// Clearing a notification on one side clears it on the other.
    pub sync_dismiss: bool,
    /// Check GitHub for a new Bridge once a day (see updater.rs).
    pub update_checks: bool,
    /// Unix millis: the last check, and "GitHub asked us to wait until".
    pub update_checked_at: i64,
    pub update_retry_after: i64,
    /// The newest version already announced in a notification.
    pub update_announced: String,
    /// Phone files: sort by 0 name · 1 date · 2 size · 3 kind, which way, folders on top.
    pub files_sort: i32,
    pub files_sort_desc: bool,
    pub files_folders_first: bool,
    /// Where files from the phone land; empty: Downloads.
    pub download_dir: String,
    /// The phone window's place and size, "x,y,width,height" in pixels.
    pub mirror_place: String,
}

impl Default for Settings {
    fn default() -> Self {
        // Free things on, paid things off; keep ready on (see the Mac).
        Settings {
            launch_at_login: false,
            use_bluetooth: true,
            mirror_notifications: true,
            notifications_anywhere: false,
            sync_clipboard: true,
            background_clipboard: false,
            keep_ready: true,
            keep_ready_changed_at: 0,
            max_size: 1280,
            bitrate_mbps: 1, // H.264 here, which needs more than the Mac's H.265 (0.6)
            turn_screen_off: false,
            mute_phone: false,
            sync_dismiss: true,
            update_checks: true,
            update_checked_at: 0,
            update_retry_after: 0,
            update_announced: String::new(),
            files_sort: 0,
            files_sort_desc: false,
            files_folders_first: true,
            download_dir: String::new(),
            mirror_place: String::new(),
        }
    }
}

/// A JSON string and back (a Windows path is full of backslashes).
fn quote(s: &str) -> String {
    serde_json::Value::from(s).to_string()
}

fn unquote(v: &str) -> String {
    serde_json::from_str(v).unwrap_or_default()
}

fn path() -> PathBuf {
    crate::store::data_dir().join("settings.json")
}

impl Settings {
    pub fn load() -> Settings {
        #[allow(unused_mut)]
        let mut s = Settings::read();
        // From the Store, Windows keeps this one.
        #[cfg(windows)]
        if crate::packaged::is() {
            s.launch_at_login = crate::packaged::launch_at_login();
        }
        s
    }

    fn read() -> Settings {
        let Ok(text) = std::fs::read_to_string(path()) else { return Settings::default() };
        let mut s = Settings::default();
        // A tiny hand parser: `"key": value,` lines. Enough for flat bools/ints,
        // and no dependency for it.
        for line in text.lines() {
            let line = line.trim().trim_end_matches(',');
            let Some((k, v)) = line.split_once(':') else { continue };
            let k = k.trim().trim_matches('"');
            let v = v.trim();
            let b = v == "true";
            let n = v.parse::<i64>().unwrap_or(0);
            match k {
                "launch_at_login" => s.launch_at_login = b,
                "use_bluetooth" => s.use_bluetooth = b,
                "mirror_notifications" => s.mirror_notifications = b,
                "notifications_anywhere" => s.notifications_anywhere = b,
                "sync_clipboard" => s.sync_clipboard = b,
                "background_clipboard" => s.background_clipboard = b,
                "keep_ready" => s.keep_ready = b,
                "keep_ready_changed_at" => s.keep_ready_changed_at = n,
                "max_size" => s.max_size = n as i32,
                "bitrate_mbps" => s.bitrate_mbps = n as i32,
                "turn_screen_off" => s.turn_screen_off = b,
                "mute_phone" => s.mute_phone = b,
                "sync_dismiss" => s.sync_dismiss = b,
                "update_checks" => s.update_checks = b,
                "update_checked_at" => s.update_checked_at = n,
                "update_retry_after" => s.update_retry_after = n,
                "update_announced" => s.update_announced = v.trim_matches('"').to_string(),
                "files_sort" => s.files_sort = (n as i32).clamp(0, 3),
                "files_sort_desc" => s.files_sort_desc = b,
                "files_folders_first" => s.files_folders_first = b,
                "download_dir" => s.download_dir = unquote(v),
                "mirror_place" => s.mirror_place = unquote(v),
                _ => {}
            }
        }
        s
    }

    pub fn save(&self) {
        let _ = std::fs::create_dir_all(crate::store::data_dir());
        let text = format!(
            "{{\n  \"launch_at_login\": {},\n  \"use_bluetooth\": {},\n  \"mirror_notifications\": {},\n  \"notifications_anywhere\": {},\n  \"sync_clipboard\": {},\n  \"background_clipboard\": {},\n  \"keep_ready\": {},\n  \"keep_ready_changed_at\": {},\n  \"max_size\": {},\n  \"bitrate_mbps\": {},\n  \"turn_screen_off\": {},\n  \"mute_phone\": {},\n  \"sync_dismiss\": {},\n  \"update_checks\": {},\n  \"update_checked_at\": {},\n  \"update_retry_after\": {},\n  \"update_announced\": \"{}\",\n  \"files_sort\": {},\n  \"files_sort_desc\": {},\n  \"files_folders_first\": {},\n  \"download_dir\": {},\n  \"mirror_place\": {}\n}}\n",
            self.launch_at_login, self.use_bluetooth, self.mirror_notifications, self.notifications_anywhere,
            self.sync_clipboard, self.background_clipboard, self.keep_ready, self.keep_ready_changed_at,
            self.max_size, self.bitrate_mbps, self.turn_screen_off, self.mute_phone, self.sync_dismiss,
            self.update_checks, self.update_checked_at, self.update_retry_after,
            self.update_announced.replace('"', ""),
            self.files_sort, self.files_sort_desc, self.files_folders_first,
            quote(&self.download_dir), quote(&self.mirror_place)
        );
        let _ = std::fs::write(path(), text);
        // From the Store, only the switch itself changes it (main.rs): it can
        // be switched off in Windows too, and saving mustn't undo that.
        if !crate::packaged::is() {
            apply_launch_at_login(self.launch_at_login);
        }
    }
}

#[cfg(target_os = "linux")]
fn apply_launch_at_login(on: bool) {
    crate::desktop::set_launch_at_login(crate::updater::install_path(), on);
}

/// HKCU\Software\Microsoft\Windows\CurrentVersion\Run, the per-user autostart list.
///
/// Written with the registry API, and only when the choice changes. It used
/// to run a hidden `reg.exe add …\Run` on every settings save: exactly the
/// "spawns a hidden process to install itself at startup" pattern antivirus
/// heuristics look for, and part of why Bridge.exe was flagged.
#[cfg(windows)]
fn apply_launch_at_login(on: bool) {
    use std::sync::Mutex;
    use windows::core::{HSTRING, PCWSTR};
    use windows::Win32::System::Registry::{RegDeleteKeyValueW, RegSetKeyValueW, HKEY_CURRENT_USER, REG_SZ};
    static APPLIED: Mutex<Option<bool>> = Mutex::new(None);
    let mut applied = APPLIED.lock().unwrap();
    if *applied == Some(on) {
        return;
    }
    let key = HSTRING::from(r"Software\Microsoft\Windows\CurrentVersion\Run");
    let name = HSTRING::from("Bridge");
    unsafe {
        if on {
            let Ok(exe) = std::env::current_exe() else { return };
            // --tray: start in the tray without opening the window (see main.rs).
            let value: Vec<u16> = format!("\"{}\" --tray", exe.display()).encode_utf16().chain(Some(0)).collect();
            let _ = RegSetKeyValueW(
                HKEY_CURRENT_USER,
                PCWSTR(key.as_ptr()),
                PCWSTR(name.as_ptr()),
                REG_SZ.0,
                Some(value.as_ptr() as *const _),
                (value.len() * 2) as u32,
            );
        } else {
            let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()));
        }
    }
    *applied = Some(on);
}

/// Bridge was moved to another folder: login should start the one that's
/// running. Only if there is an entry, and only when it's wrong.
#[cfg(windows)]
pub fn move_launch_at_login() {
    if crate::packaged::is() {
        return; // the startup task always knows where it is
    }
    use windows::core::{w, HSTRING};
    use windows::Win32::System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_SZ};
    let Ok(exe) = std::env::current_exe() else { return };
    let mut now = [0u16; 1024];
    let mut size = (now.len() * 2) as u32;
    let key = HSTRING::from(r"Software\Microsoft\Windows\CurrentVersion\Run");
    let found = unsafe { RegGetValueW(HKEY_CURRENT_USER, &key, w!("Bridge"), RRF_RT_REG_SZ, None, Some(now.as_mut_ptr() as *mut _), Some(&mut size)) }.is_ok();
    let now = String::from_utf16_lossy(&now[..(size as usize / 2).min(now.len())]);
    if found && !now.to_lowercase().contains(&format!("\"{}\"", exe.display()).to_lowercase()) {
        apply_launch_at_login(true);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paths_survive_saving() {
        let path = r#"C:\Users\me\My "phone", files"#;
        assert_eq!(unquote(&quote(path)), path);
        assert!(!quote(path).contains('\n'));
    }
}
