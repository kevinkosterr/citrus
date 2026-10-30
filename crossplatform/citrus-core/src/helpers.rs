//! Optional command-line helpers. Installers bundle ffmpeg; the rest are used when found.

use crate::settings;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{OnceLock, RwLock};

#[derive(Debug, Clone, Default)]
pub struct Helpers {
    pub ffmpeg: Option<PathBuf>,
    pub ffprobe: Option<PathBuf>,
    pub pandoc: Option<PathBuf>,
    pub soffice: Option<PathBuf>,
    pub unar: Option<PathBuf>,
    pub sevenzip: Option<PathBuf>,
    pub tesseract: Option<PathBuf>,
    /// Renders PDF pages: `pdftoppm` (poppler) or `mutool` (MuPDF).
    pub pdf_render: Option<PathBuf>,
    pub qpdf: Option<PathBuf>,
    pub heif_enc: Option<PathBuf>,
    /// Background removal: the `rembg` command (an ONNX segmentation model).
    pub rembg: Option<PathBuf>,
    pub tar: Option<PathBuf>,
}

fn slot() -> &'static RwLock<Helpers> {
    static HELPERS: OnceLock<RwLock<Helpers>> = OnceLock::new();
    HELPERS.get_or_init(|| RwLock::new(scan_now()))
}

pub fn current() -> Helpers {
    slot().read().unwrap().clone()
}

/// Looks again, e.g. after the ffmpeg path changed in Settings.
pub fn rescan() {
    *slot().write().unwrap() = scan_now();
}

fn scan_now() -> Helpers {
    let custom = settings::current().ffmpeg_path.clone();
    let ffmpeg = custom.filter(|p| p.is_file()).or_else(|| find("ffmpeg"));
    let ffprobe =
        ffmpeg.as_ref().map(|f| f.with_file_name(if cfg!(windows) { "ffprobe.exe" } else { "ffprobe" })).filter(|p| p.is_file()).or_else(|| find("ffprobe"));
    Helpers {
        ffmpeg,
        ffprobe,
        pandoc: find("pandoc"),
        soffice: find("soffice").or_else(|| find("libreoffice")),
        unar: find("unar"),
        sevenzip: find("7z").or_else(|| find("7zz")).or_else(|| find("7za")),
        tesseract: find("tesseract"),
        pdf_render: find("pdftoppm").or_else(|| find("mutool")),
        qpdf: find("qpdf"),
        heif_enc: find("heif-enc"),
        rembg: find("rembg"),
        tar: find("tar"),
    }
}

/// Next to our own executable first (installers put helpers there), then PATH, then the usual places.
pub fn find(name: &str) -> Option<PathBuf> {
    let exe = if cfg!(windows) { format!("{name}.exe") } else { name.to_string() };
    if let Some(dir) = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf)) {
        for d in [dir.clone(), dir.join("helpers")] {
            let p = d.join(&exe);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    if let Ok(p) = which::which(name) {
        return Some(p);
    }
    extra_dirs().into_iter().map(|d| d.join(&exe)).find(|p| p.is_file())
}

fn extra_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    if cfg!(windows) {
        for var in ["ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"] {
            if let Some(base) = std::env::var_os(var).map(PathBuf::from) {
                for sub in ["ffmpeg\\bin", "LibreOffice\\program", "Pandoc", "7-Zip", "Tesseract-OCR", "qpdf\\bin", "poppler\\bin"] {
                    dirs.push(base.join(sub));
                }
            }
        }
    } else {
        for d in ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/snap/bin", "/var/lib/flatpak/exports/bin"] {
            dirs.push(PathBuf::from(d));
        }
    }
    dirs
}

/// Runs a helper to completion; a non-zero exit becomes an error carrying the helper's last stderr line.
pub fn run(program: &Path, args: &[&std::ffi::OsStr]) -> crate::Result<String> {
    let out = Command::new(program).args(args).stdin(Stdio::null()).output()?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let line = err.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("failed").trim().to_string();
        let name = program.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
        crate::bail!("{name}: {line}");
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// `args!["-i", path, "-y"]` builds the `&[&OsStr]` that `run` takes from strings and paths.
#[macro_export]
macro_rules! args {
    ($($a:expr),* $(,)?) => { &[$(::std::convert::AsRef::<::std::ffi::OsStr>::as_ref(&$a)),*] };
}
