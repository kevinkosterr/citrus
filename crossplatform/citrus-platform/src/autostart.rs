//! Open at login: the per-user `Run` key on Windows, an XDG autostart entry on Linux.

use citrus_core::Result;

const NAME: &str = "Citrus";

pub fn set(enabled: bool) -> Result<()> {
    let exe = std::env::current_exe()?;
    imp::set(enabled, &exe)
}

pub fn is_enabled() -> bool {
    imp::is_enabled()
}

#[cfg(windows)]
mod imp {
    use super::NAME;
    use windows::Win32::System::Registry::{HKEY_CURRENT_USER, REG_SZ, RRF_RT_REG_SZ, RegDeleteKeyValueW, RegGetValueW, RegSetKeyValueW};
    use windows::core::{HSTRING, PCWSTR};

    const RUN: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";

    pub fn set(enabled: bool, exe: &std::path::Path) -> citrus_core::Result<()> {
        let key = HSTRING::from(RUN);
        let name = HSTRING::from(NAME);
        unsafe {
            if enabled {
                let value: Vec<u16> = format!("\"{}\" --background", exe.display()).encode_utf16().chain([0]).collect();
                RegSetKeyValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()), REG_SZ.0, Some(value.as_ptr() as _), (value.len() * 2) as u32)
                    .ok()?;
            } else {
                let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()));
            }
        }
        Ok(())
    }

    pub fn is_enabled() -> bool {
        let key = HSTRING::from(RUN);
        let name = HSTRING::from(NAME);
        unsafe { RegGetValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()), RRF_RT_REG_SZ, None, None, None).is_ok() }
    }
}

#[cfg(not(windows))]
mod imp {
    use super::NAME;
    use std::path::PathBuf;

    fn entry() -> PathBuf {
        let base = std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".config"));
        base.join("autostart").join("citrus.desktop")
    }

    pub fn set(enabled: bool, exe: &std::path::Path) -> citrus_core::Result<()> {
        let path = entry();
        if !enabled {
            let _ = std::fs::remove_file(path);
            return Ok(());
        }
        // Inside a Flatpak or AppImage the launcher, not the inner binary, must be started.
        let exec = std::env::var("APPIMAGE").map(PathBuf::from).unwrap_or_else(|_| exe.to_path_buf());
        let exec = if std::env::var_os("FLATPAK_ID").is_some() { "flatpak run org.citrus_app.Citrus".to_string() } else { format!("\"{}\"", exec.display()) };
        std::fs::create_dir_all(path.parent().unwrap())?;
        std::fs::write(
            path,
            format!("[Desktop Entry]\nType=Application\nName={NAME}\nExec={exec} --background\nIcon=citrus\nX-GNOME-Autostart-enabled=true\nNoDisplay=true\n"),
        )?;
        Ok(())
    }

    pub fn is_enabled() -> bool {
        entry().exists()
    }
}
