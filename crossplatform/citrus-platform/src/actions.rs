//! The Actions wheel's system half. Float, Move… and LocalSend need windows, so the app runs those.

use citrus_core::{Result, bail, output};
use std::path::{Path, PathBuf};
use std::process::Command;

/// Runs an action that needs no window. Returns false when the id is one the app must handle.
pub fn perform(id: &str, files: &[PathBuf]) -> Result<bool> {
    match id {
        "copy" => copy_files(files)?,
        "path" => {
            let text = files.iter().map(|p| p.display().to_string()).collect::<Vec<_>>().join(if cfg!(windows) { "\r\n" } else { "\n" });
            arboard::Clipboard::new()?.set_text(text)?;
        }
        "terminal" => open_terminal(&folder_of(&files[0]))?,
        "reveal" => reveal(files)?,
        "trash" => trash::delete_all(files)?,
        _ => return Ok(false),
    }
    Ok(true)
}

/// Move… after the user picked `dest`: names that are taken get a number, like every other output.
pub fn move_to(files: &[PathBuf], dest: &Path) -> Result<Vec<PathBuf>> {
    let mut out = Vec::new();
    for f in files {
        let ext = if f.is_dir() { String::new() } else { citrus_core::kind::extension(f) };
        let target = output::unique(dest, &output::stem(f), &ext);
        if std::fs::rename(f, &target).is_err() {
            // Across drives: copy, then remove the original.
            copy_recursively(f, &target)?;
            if f.is_dir() { std::fs::remove_dir_all(f)? } else { std::fs::remove_file(f)? }
        }
        out.push(target);
    }
    Ok(out)
}

fn copy_recursively(from: &Path, to: &Path) -> Result<()> {
    if from.is_dir() {
        std::fs::create_dir_all(to)?;
        for e in std::fs::read_dir(from)? {
            let e = e?;
            copy_recursively(&e.path(), &to.join(e.file_name()))?;
        }
    } else {
        std::fs::copy(from, to)?;
    }
    Ok(())
}

fn folder_of(p: &Path) -> PathBuf {
    if p.is_dir() { p.to_path_buf() } else { p.parent().map(Path::to_path_buf).unwrap_or_default() }
}

fn spawn(program: &str, args: &[&std::ffi::OsStr]) -> bool {
    Command::new(program).args(args).spawn().is_ok()
}

#[cfg(windows)]
fn open_terminal(dir: &Path) -> Result<()> {
    if spawn("wt.exe", citrus_core::args!["-d", dir]) {
        return Ok(());
    }
    // `start` gives cmd its own window instead of borrowing ours.
    if spawn("cmd.exe", citrus_core::args!["/C", "start", "cmd.exe", "/K", "cd", "/d", dir]) {
        return Ok(());
    }
    bail!("Could not open a terminal")
}

#[cfg(not(windows))]
fn open_terminal(dir: &Path) -> Result<()> {
    if let Ok(t) = std::env::var("TERMINAL")
        && Command::new(&t).current_dir(dir).spawn().is_ok()
    {
        return Ok(());
    }
    let flags: [(&str, &str); 7] = [
        ("x-terminal-emulator", ""),
        ("gnome-terminal", "--working-directory"),
        ("konsole", "--workdir"),
        ("xfce4-terminal", "--working-directory"),
        ("kitty", "--directory"),
        ("alacritty", "--working-directory"),
        ("xterm", ""),
    ];
    for (program, flag) in flags {
        let mut cmd = Command::new(program);
        cmd.current_dir(dir);
        if !flag.is_empty() {
            cmd.arg(flag).arg(dir);
        }
        if cmd.spawn().is_ok() {
            return Ok(());
        }
    }
    bail!("No terminal found. Set $TERMINAL to your terminal's command.")
}

#[cfg(windows)]
fn reveal(files: &[PathBuf]) -> Result<()> {
    // Explorer selects one item per window; the first is what people expect.
    let arg = format!("/select,\"{}\"", files[0].display());
    use std::os::windows::process::CommandExt;
    Command::new("explorer.exe").raw_arg(arg).spawn()?;
    Ok(())
}

#[cfg(not(windows))]
fn reveal(files: &[PathBuf]) -> Result<()> {
    // The FileManager1 D-Bus interface selects the items in Nautilus, Dolphin, Nemo, Thunar…
    let uris: Vec<String> = file_uris(files).iter().map(|uri| format!("\"{uri}\"")).collect();
    let array = format!("[{}]", uris.join(","));
    let ok = Command::new("gdbus")
        .args([
            "call",
            "--session",
            "--dest",
            "org.freedesktop.FileManager1",
            "--object-path",
            "/org/freedesktop/FileManager1",
            "--method",
            "org.freedesktop.FileManager1.ShowItems",
            &array,
            "",
        ])
        .status()
        .is_ok_and(|s| s.success());
    if ok || spawn("xdg-open", citrus_core::args![folder_of(&files[0])]) {
        return Ok(());
    }
    bail!("Could not open the file manager")
}

/// Opens a folder in the file manager.
pub fn open_folder(dir: &Path) {
    let program = if cfg!(windows) {
        "explorer.exe"
    } else if cfg!(target_os = "macos") {
        "open"
    } else {
        "xdg-open"
    };
    spawn(program, citrus_core::args![dir]);
}

/// Files on the clipboard the way the file manager puts them there, so Paste copies them.
#[cfg(windows)]
fn copy_files(files: &[PathBuf]) -> Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows::Win32::Foundation::{HANDLE, HGLOBAL};
    use windows::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
    use windows::Win32::System::Memory::{GMEM_MOVEABLE, GMEM_ZEROINIT, GlobalAlloc, GlobalLock, GlobalUnlock};
    use windows::Win32::System::Ole::CF_HDROP;
    use windows::Win32::UI::Shell::DROPFILES;

    // DROPFILES, then each path as UTF-16 with a terminating NUL, then one more NUL.
    let mut wide: Vec<u16> = Vec::new();
    for f in files {
        wide.extend(f.as_os_str().encode_wide());
        wide.push(0);
    }
    wide.push(0);
    let header = std::mem::size_of::<DROPFILES>();
    let bytes = header + wide.len() * 2;
    unsafe {
        let mem: HGLOBAL = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, bytes)?;
        let ptr = GlobalLock(mem) as *mut u8;
        if ptr.is_null() {
            bail!("Could not lock clipboard memory");
        }
        let df = ptr as *mut DROPFILES;
        (*df).pFiles = header as u32;
        (*df).fWide = true.into();
        std::ptr::copy_nonoverlapping(wide.as_ptr() as *const u8, ptr.add(header), wide.len() * 2);
        let _ = GlobalUnlock(mem);
        OpenClipboard(None)?;
        let _ = EmptyClipboard();
        let set = SetClipboardData(CF_HDROP.0 as u32, Some(HANDLE(mem.0)));
        let _ = CloseClipboard();
        set?;
    }
    Ok(())
}

#[cfg(not(windows))]
fn copy_files(files: &[PathBuf]) -> Result<()> {
    use std::io::Write;
    // Nautilus and Nemo read x-special/gnome-copied-files; Dolphin and the rest text/uri-list.
    let uris = file_uris(files);
    let attempts: [(&str, Vec<&str>, String); 3] = [
        ("wl-copy", vec!["--type", "text/uri-list"], uris.join("\r\n")),
        ("xclip", vec!["-selection", "clipboard", "-t", "x-special/gnome-copied-files"], format!("copy\n{}", uris.join("\n"))),
        ("xclip", vec!["-selection", "clipboard", "-t", "text/uri-list"], uris.join("\r\n")),
    ];
    for (program, args, data) in attempts {
        if program == "wl-copy" && std::env::var_os("WAYLAND_DISPLAY").is_none() {
            continue;
        }
        if let Ok(mut child) = Command::new(program).args(&args).stdin(std::process::Stdio::piped()).spawn() {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(data.as_bytes());
            }
            if child.wait().is_ok_and(|s| s.success()) {
                return Ok(());
            }
        }
    }
    // Last resort: the paths as text, which most apps still paste sensibly.
    arboard::Clipboard::new()?.set_text(files.iter().map(|f| f.display().to_string()).collect::<Vec<_>>().join("\n"))?;
    Ok(())
}

/// The files as `file://` URIs, percent-encoded.
#[cfg(not(windows))]
pub fn file_uris(files: &[PathBuf]) -> Vec<String> {
    files.iter().map(|f| format!("file://{}", encode_path(f))).collect()
}

#[cfg(not(windows))]
fn encode_path(p: &Path) -> String {
    p.to_string_lossy()
        .bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'/' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn move_numbers_taken_names() {
        let d = std::env::temp_dir().join(format!("citrus-move-{}", std::process::id()));
        let dest = d.join("dest");
        std::fs::create_dir_all(&dest).unwrap();
        std::fs::write(d.join("a.txt"), "1").unwrap();
        std::fs::write(dest.join("a.txt"), "old").unwrap();
        let moved = move_to(&[d.join("a.txt")], &dest).unwrap();
        assert_eq!(moved, vec![dest.join("a 2.txt")]);
        assert!(!d.join("a.txt").exists());
        std::fs::remove_dir_all(d).unwrap();
    }

    #[cfg(not(windows))]
    #[test]
    fn paths_are_uri_encoded() {
        assert_eq!(encode_path(Path::new("/home/me/My File#1.txt")), "/home/me/My%20File%231.txt");
    }
}
