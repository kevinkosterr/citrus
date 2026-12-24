//! The Tools wheel: edits that produce a new copy beside the original. Slices come from the catalog;
//! tools that need a window first (`"editor": true`) expose their real work as functions the UI calls
//! once the user has chosen (crop rectangle, trim range, password).

pub mod background;
pub mod image;
pub mod media;
pub mod pdf;

use crate::catalog::catalog;
use crate::kind::FileKind;
use crate::wheel::WheelItem;
use crate::{Progress, Result, helpers};
use std::path::PathBuf;
use std::sync::Arc;

pub fn wheel_items(files: &[PathBuf]) -> Vec<WheelItem> {
    let Some(first) = files.first() else { return Vec::new() };
    let kind = FileKind::of(first);
    let entries = catalog().tools_for(kind.id());
    if entries.is_empty() {
        let reason = format!("Citrus has no tools for {} files yet.", kind.title().to_lowercase());
        return vec![WheelItem::placeholder("none", "No tools", "wrench", reason)];
    }
    let same: Vec<PathBuf> = files.iter().filter(|f| FileKind::of(f) == kind).cloned().collect();
    entries
        .into_iter()
        .map(|e| {
            let mut item = WheelItem::from_entry(e);
            if let Some(min) = e.min_files {
                if same.len() > 1 {
                    item.subtitle = Some(format!("{} {}", same.len(), if kind == FileKind::Image { "images" } else { "files" }));
                }
                if same.len() < min {
                    item.disabled_reason = Some(match kind {
                        FileKind::Image => "Drag two or more images to combine them into one PDF.".into(),
                        _ => "Drag two or more PDFs to merge them.".into(),
                    });
                }
            }
            if item.disabled_reason.is_none() {
                item.disabled_reason = unavailable(kind, &e.id, e.requires.as_deref(), &same);
            }
            let id = e.id.clone();
            item.perform = Some(Arc::new(move |files: &[PathBuf], progress: Progress| {
                let same: Vec<PathBuf> = files.iter().filter(|f| FileKind::of(f) == kind).cloned().collect();
                run(kind, &id, &same, progress)
            }));
            item
        })
        .collect()
}

fn unavailable(kind: FileKind, id: &str, requires: Option<&str>, files: &[PathBuf]) -> Option<String> {
    let h = helpers::current();
    let media = matches!(kind, FileKind::Audio | FileKind::Video);
    if (media || requires == Some("ffmpeg")) && h.ffmpeg.is_none() {
        return Some("Needs ffmpeg. Install it or set its path in Settings.".into());
    }
    match (kind, id, requires) {
        (_, _, Some("ocr")) if h.tesseract.is_none() => Some("OCR needs Tesseract.".into()),
        (FileKind::Pdf, "ocr", _) if h.pdf_render.is_none() => Some("OCR of PDFs needs pdftoppm or mutool.".into()),
        (_, _, Some("segmentation")) if h.rembg.is_none() => Some("Removing backgrounds needs rembg (pip install rembg).".into()),
        (FileKind::Pdf, "password" | "unlock", _) if h.qpdf.is_none() => Some("PDF passwords need qpdf.".into()),
        (FileKind::Pdf, "unlock", _) if !files.iter().any(|f| pdf::is_encrypted(f)) => Some("This PDF has no password.".into()),
        _ => None,
    }
}

/// Runs a tool that needs no further input. Editor tools fail here; the UI calls their functions.
pub fn run(kind: FileKind, id: &str, files: &[PathBuf], progress: Progress) -> Result<()> {
    match kind {
        FileKind::Image => image::run(id, files, progress),
        FileKind::Pdf => pdf::run(id, files, progress),
        FileKind::Audio | FileKind::Video => media::run(kind, id, files, progress),
        _ => crate::bail!("No tool '{id}' for these files"),
    }
}

/// Runs `body` on each file, spreading progress across them.
pub(crate) fn each(files: &[PathBuf], progress: Progress, mut body: impl FnMut(&PathBuf, Progress) -> Result<()>) -> Result<()> {
    let n = files.len().max(1) as f64;
    for (i, f) in files.iter().enumerate() {
        body(f, &|p| progress((i as f64 + p) / n))?;
    }
    progress(1.0);
    Ok(())
}

pub(crate) fn needs_editor(title: &str) -> crate::Error {
    crate::Error::new(format!("{title} opens an editor window; use the app, not the command line"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::wheel::{WheelKind, build};

    #[test]
    fn tools_wheel_lists_the_catalog_tools() {
        for (kind, entries) in &catalog().tools {
            let ext = &catalog().kinds.iter().find(|k| &k.id == kind).unwrap().extensions[0];
            let ids: Vec<String> = build(WheelKind::Tools, &[PathBuf::from(format!("/nowhere/a.{ext}"))]).into_iter().map(|i| i.id).collect();
            let want: Vec<String> = entries.iter().filter(|e| e.on_this_platform()).map(|e| e.id.clone()).collect();
            assert_eq!(ids, want, "{kind}");
        }
    }

    #[test]
    fn combining_needs_two_images() {
        let one = wheel_items(&[PathBuf::from("/x/a.png")]);
        assert!(one.iter().find(|i| i.id == "combine").unwrap().disabled_reason.is_some());
        let two = wheel_items(&[PathBuf::from("/x/a.png"), PathBuf::from("/x/b.jpg")]);
        let combine = two.iter().find(|i| i.id == "combine").unwrap();
        assert_eq!(combine.subtitle.as_deref(), Some("2 images"));
        assert!(combine.disabled_reason.is_none());
    }
}
