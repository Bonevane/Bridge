//! Bridge from the Microsoft Store, next to Bridge from the zip.
//!
//! It's the same Bridge.exe. When Windows started it from a Store package it
//! has a "package identity", and then a few things work differently:
//! - The Store updates it, so Bridge's own updater stays off (maintenance.rs).
//! - "Open at login" is a startup task instead of a registry key, which
//!   Windows would keep in a private copy nothing reads (settings.rs).
//! - Its files live in the package's own folder. Writing to %APPDATA% would
//!   go to a hidden copy that notifications and Notepad can't see (store.rs).
//! - Notifications come from Bridge itself (notify.rs).

/// Whether this Bridge came from the Store.
#[cfg(not(windows))]
pub fn is() -> bool {
    false
}

#[cfg(windows)]
pub use windows_only::*;

#[cfg(windows)]
mod windows_only {
    use std::path::PathBuf;
    use std::sync::OnceLock;
    use windows::core::{w, Result, HSTRING, PWSTR};
    use windows::ApplicationModel::Activation::ActivationKind;
    use windows::ApplicationModel::{AppInstance, StartupTask, StartupTaskState};
    use windows::Win32::Foundation::ERROR_INSUFFICIENT_BUFFER;
    use windows::Win32::Storage::Packaging::Appx::GetCurrentPackageFullName;
    use windows::Storage::ApplicationData;

    /// The startup task's name in store/AppxManifest.xml.
    const TASK: &str = "BridgeAtLogin";

    /// Whether this Bridge came from the Store.
    pub fn is() -> bool {
        static IS: OnceLock<bool> = OnceLock::new();
        *IS.get_or_init(|| unsafe {
            let mut length = 0;
            GetCurrentPackageFullName(&mut length, PWSTR::null()) == ERROR_INSUFFICIENT_BUFFER
        })
    }

    /// The package's folder for Bridge's own files. Uninstalling removes it.
    pub fn data_dir() -> Option<PathBuf> {
        static DIR: OnceLock<Option<PathBuf>> = OnceLock::new();
        DIR.get_or_init(|| {
            if !is() {
                return None;
            }
            let folder = ApplicationData::Current().and_then(|d| d.LocalFolder()).and_then(|f| f.Path()).ok()?;
            let dir = PathBuf::from(folder.to_string()).join("Bridge");
            bring_over(&dir);
            Some(dir)
        })
        .clone()
    }

    /// The first start on a PC that already had Bridge from the zip: keep its
    /// phone and settings. (Reading %APPDATA% does reach the real folder.)
    fn bring_over(dir: &std::path::Path) {
        if dir.exists() {
            return;
        }
        let _ = std::fs::create_dir_all(dir);
        let Some(old) = std::env::var_os("APPDATA").map(|d| PathBuf::from(d).join("Bridge")) else { return };
        for file in ["credentials", "settings.json", "counted"] {
            let _ = std::fs::copy(old.join(file), dir.join(file));
        }
    }

    /// Started by Windows at login, so Bridge stays in the tray. The registry
    /// key says so with --tray, but a startup task can't pass anything along.
    pub fn started_at_login() -> bool {
        is() && AppInstance::GetActivatedEventArgs().and_then(|a| a.Kind()).is_ok_and(|k| k == ActivationKind::StartupTask)
    }

    fn task() -> Result<StartupTask> {
        StartupTask::GetAsync(&HSTRING::from(TASK))?.get()
    }

    fn is_on(state: StartupTaskState) -> bool {
        state == StartupTaskState::Enabled || state == StartupTaskState::EnabledByPolicy
    }

    /// Also right when it was switched in Windows' own Settings.
    pub fn launch_at_login() -> bool {
        task().and_then(|t| t.State()).is_ok_and(is_on)
    }

    /// Returns whether it's on now. Once someone has switched it off in
    /// Windows' Settings or Task Manager, only they can switch it on again there.
    pub fn set_launch_at_login(on: bool) -> bool {
        let done = task().and_then(|t| {
            if !on {
                t.Disable()?;
                return Ok(false);
            }
            Ok(is_on(t.RequestEnableAsync()?.get()?))
        });
        done.unwrap_or_else(|e| {
            crate::log!("", "couldn't change opening at login: {e}");
            launch_at_login()
        })
    }

    /// Windows' own list of apps that open at login.
    pub fn open_startup_settings() {
        use windows::Win32::UI::Shell::ShellExecuteW;
        use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
        unsafe { ShellExecuteW(None, w!("open"), w!("ms-settings:startupapps"), None, None, SW_SHOWNORMAL) };
    }
}
