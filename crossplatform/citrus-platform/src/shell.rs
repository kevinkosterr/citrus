//! "Citrus ▸ Convert / Tools / Actions" in the file manager's context menu, so a wheel can open on
//! selected files without dragging (and on Wayland, where drags cannot be seen). Each entry runs
//! `citrus-app --wheel <kind> <files…>`.

use citrus_core::Result;

const WHEELS: [(&str, &str); 3] = [("convert", "Convert"), ("tools", "Tools"), ("actions", "Actions")];

/// Adds or refreshes the menu entries for the current user. Safe to call on every launch.
pub fn install() -> Result<()> {
    let exe = std::env::current_exe()?;
    imp::install(&exe)
}

pub fn uninstall() -> Result<()> {
    imp::uninstall()
}

#[cfg(windows)]
mod imp {
    use super::WHEELS;
    use windows::Win32::System::Registry::{HKEY_CURRENT_USER, REG_SZ, RegDeleteTreeW, RegSetKeyValueW};
    use windows::core::{HSTRING, PCWSTR};

    /// `*` covers every file type, `Directory` folders. Per-user keys need no administrator.
    const ROOTS: [&str; 2] = [r"Software\Classes\*\shell\Citrus", r"Software\Classes\Directory\shell\Citrus"];

    fn set(key: &str, name: Option<&str>, value: &str) -> citrus_core::Result<()> {
        let k = HSTRING::from(key);
        let n = name.map(HSTRING::from);
        let v: Vec<u16> = value.encode_utf16().chain([0]).collect();
        unsafe {
            RegSetKeyValueW(
                HKEY_CURRENT_USER,
                PCWSTR(k.as_ptr()),
                n.as_ref().map_or(PCWSTR::null(), |n| PCWSTR(n.as_ptr())),
                REG_SZ.0,
                Some(v.as_ptr() as _),
                (v.len() * 2) as u32,
            )
            .ok()?;
        }
        Ok(())
    }

    pub fn install(exe: &std::path::Path) -> citrus_core::Result<()> {
        for root in ROOTS {
            set(root, Some("MUIVerb"), "Citrus")?;
            set(root, Some("Icon"), &exe.display().to_string())?;
            set(root, Some("SubCommands"), "")?;
            // Explorer starts one process per selected file; the app gathers them into one wheel.
            set(root, Some("MultiSelectModel"), "Player")?;
            for (i, (id, title)) in WHEELS.iter().enumerate() {
                let item = format!(r"{root}\shell\{i}{id}");
                set(&item, Some("MUIVerb"), title)?;
                set(&format!(r"{item}\command"), None, &format!("\"{}\" --wheel {id} \"%1\"", exe.display()))?;
            }
        }
        Ok(())
    }

    pub fn uninstall() -> citrus_core::Result<()> {
        for root in ROOTS {
            let k = HSTRING::from(root);
            let _ = unsafe { RegDeleteTreeW(HKEY_CURRENT_USER, PCWSTR(k.as_ptr())) };
        }
        Ok(())
    }
}

#[cfg(not(windows))]
mod imp {
    use super::WHEELS;
    use std::path::PathBuf;

    fn data_home() -> PathBuf {
        std::env::var_os("XDG_DATA_HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".local/share"))
    }

    fn nautilus_dir() -> PathBuf {
        data_home().join("nautilus/scripts/Citrus")
    }

    fn dolphin_file() -> PathBuf {
        data_home().join("kio/servicemenus/citrus.desktop")
    }

    pub fn install(exe: &std::path::Path) -> citrus_core::Result<()> {
        let exe = std::env::var("APPIMAGE").map(PathBuf::from).unwrap_or_else(|_| exe.to_path_buf());
        // Nautilus (and Nemo, which reads the same folder layout): one script per wheel.
        let dir = nautilus_dir();
        std::fs::create_dir_all(&dir)?;
        for (id, title) in WHEELS {
            let script = dir.join(title);
            std::fs::write(
                &script,
                format!(
                    "#!/bin/sh\n# Opens the Citrus {title} wheel on the selected files.\nIFS='\n'\nexec \"{}\" --wheel {id} $NAUTILUS_SCRIPT_SELECTED_FILE_PATHS\n",
                    exe.display()
                ),
            )?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755))?;
            }
        }
        // Dolphin: a service menu with a Citrus submenu.
        let file = dolphin_file();
        std::fs::create_dir_all(file.parent().unwrap())?;
        let mut menu = String::from("[Desktop Entry]\nType=Service\nMimeType=all/all;\nActions=convert;tools;actions;\nX-KDE-Submenu=Citrus\n");
        for (id, title) in WHEELS {
            menu += &format!("\n[Desktop Action {id}]\nName={title}\nIcon=citrus\nExec=\"{}\" --wheel {id} %F\n", exe.display());
        }
        std::fs::write(&file, menu)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755))?;
        }
        Ok(())
    }

    pub fn uninstall() -> citrus_core::Result<()> {
        let _ = std::fs::remove_dir_all(nautilus_dir());
        let _ = std::fs::remove_file(dolphin_file());
        Ok(())
    }
}
