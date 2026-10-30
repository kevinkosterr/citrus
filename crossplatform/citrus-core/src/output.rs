//! Where output goes: a new copy beside the original (or in the folder from Settings), never over an
//! existing file. Mirrors `OutputLocation` in the macOS app.

use crate::Result;
use crate::settings::{self, OutputMode};
use std::path::{Path, PathBuf};

/// `photo.heic` → `photo<suffix>.<ext>` in the output folder, numbered if taken.
pub fn path_for(source: &Path, ext: &str, suffix: &str) -> PathBuf {
    let base = format!("{}{}", stem(source), suffix);
    unique(&directory_for(source), &base, ext)
}

pub fn directory_for(source: &Path) -> PathBuf {
    let s = settings::current();
    match s.output_mode {
        OutputMode::BesideOriginal => source.parent().map(Path::to_path_buf).unwrap_or_default(),
        OutputMode::Folder => s.output_folder.clone(),
    }
}

/// `dir/base.ext`, or `dir/base 2.ext`, `dir/base 3.ext`… when taken. An empty `ext` makes a bare name.
pub fn unique(dir: &Path, base: &str, ext: &str) -> PathBuf {
    let name = |b: &str| if ext.is_empty() { b.to_string() } else { format!("{b}.{ext}") };
    let mut candidate = dir.join(name(base));
    let mut n = 2;
    while candidate.exists() {
        candidate = dir.join(name(&format!("{base} {n}")));
        n += 1;
    }
    candidate
}

/// A new, empty folder `<stem><suffix>` for output that is several files.
pub fn unique_folder(source: &Path, suffix: &str) -> Result<PathBuf> {
    let p = path_for(source, "", suffix);
    std::fs::create_dir_all(&p)?;
    Ok(p)
}

/// A private scratch folder, removed when dropped.
pub struct TempDir(pub PathBuf);

impl TempDir {
    pub fn new() -> Result<TempDir> {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
        let p = std::env::temp_dir().join(format!("Citrus-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&p)?;
        Ok(TempDir(p))
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// The file name without its last extension; a folder keeps its whole name.
pub fn stem(p: &Path) -> String {
    if p.is_dir() {
        return p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    }
    p.file_stem().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numbers_names_that_are_taken() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("dot.png");
        std::fs::write(&src, b"x").unwrap();
        assert_eq!(path_for(&src, "jpg", ""), d.path().join("dot.jpg"));
        std::fs::write(d.path().join("dot.jpg"), b"x").unwrap();
        assert_eq!(path_for(&src, "jpg", ""), d.path().join("dot 2.jpg"));
        assert_eq!(path_for(&src, "png", " small"), d.path().join("dot small.png"));
    }
}
