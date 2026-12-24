//! The files the keyboard shortcut acts on. macOS asks Finder for its selection; no Linux file
//! manager offers that, so here it is the files last copied (Ctrl+C) in any of them.

use std::path::PathBuf;

/// The copied files, empty when the clipboard holds something else.
pub fn copied_files() -> Vec<PathBuf> {
    let mut files = imp::copied_files();
    files.retain(|f| f.exists());
    files.dedup();
    files
}

/// Nautilus and Nemo put `copy` or `cut` on the first line of `x-special/gnome-copied-files`;
/// `parse_uri_list` skips it along with anything else that is not a file URI.
#[cfg(any(target_os = "linux", test))]
fn parse(clipboard: &str) -> Vec<PathBuf> {
    crate::parse_uri_list(clipboard)
}

#[cfg(target_os = "linux")]
mod imp {
    use std::path::PathBuf;
    use std::process::{Command, Stdio};

    const TYPES: [&str; 2] = ["text/uri-list", "x-special/gnome-copied-files"];

    fn run(program: &str, args: &[&str]) -> Option<String> {
        let out = Command::new(program).args(args).stdin(Stdio::null()).stderr(Stdio::null()).output().ok()?;
        out.status.success().then(|| String::from_utf8_lossy(&out.stdout).into_owned())
    }

    pub fn copied_files() -> Vec<PathBuf> {
        // The Wayland clipboard first: XWayland only mirrors it while an X11 window has the keyboard.
        if std::env::var_os("WAYLAND_DISPLAY").is_some() {
            for t in TYPES {
                let files = run("wl-paste", &["--no-newline", "--type", t]).map(|s| super::parse(&s)).unwrap_or_default();
                if !files.is_empty() {
                    return files;
                }
            }
        }
        if std::env::var_os("DISPLAY").is_some() {
            for t in TYPES {
                let files = run("xclip", &["-o", "-selection", "clipboard", "-t", t]).map(|s| super::parse(&s)).unwrap_or_default();
                if !files.is_empty() {
                    return files;
                }
            }
        }
        arboard::Clipboard::new().and_then(|mut c| c.get().file_list()).unwrap_or_default()
    }
}

#[cfg(not(target_os = "linux"))]
mod imp {
    pub fn copied_files() -> Vec<std::path::PathBuf> {
        arboard::Clipboard::new().and_then(|mut c| c.get().file_list()).unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_both_clipboard_formats() {
        assert_eq!(parse("file:///tmp/a%20b.png\r\nfile:///tmp/c.pdf\r\n"), vec![PathBuf::from("/tmp/a b.png"), PathBuf::from("/tmp/c.pdf")]);
        assert_eq!(parse("copy\nfile:///tmp/a.png\nfile:///tmp/c.pdf"), vec![PathBuf::from("/tmp/a.png"), PathBuf::from("/tmp/c.pdf")]);
        assert!(parse("just some text").is_empty());
    }
}
