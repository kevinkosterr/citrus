//! The Convert wheel. Which formats a file gets comes from the catalog; each converter only says
//! whether a format can be produced here and how.

mod archive;
mod document;
mod image;
mod media;
mod pdf;
mod pptx;
mod slides;
mod subtitle;
pub mod table;

use crate::catalog::{ConverterEntry, Entry, catalog};
use crate::kind::{FileKind, extension};
use crate::wheel::WheelItem;
use crate::{Progress, Result, helpers};
use std::path::{Path, PathBuf};
use std::sync::Arc;

pub use self::image::{load_image, save_image, write_pdf as image_pdf};
pub use media::{ffmpeg, probe_duration};
pub use pdf::{page_texts, render_pages};

pub trait Converter: Send + Sync {
    /// `Err(reason)` greys the slice out; `Ok(Some(label))` shows which helper will do the work.
    fn availability(&self, _file: &Path, _format: &Entry) -> std::result::Result<Option<String>, String> {
        Ok(None)
    }
    /// Returns the files it produced.
    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>>;
}

fn implementation(id: &str) -> &'static dyn Converter {
    match id {
        "image" => &image::ImageConverter,
        "audio" | "video" => &media::MediaConverter,
        "pdf" => &pdf::PdfConverter,
        "document" => &document::DocumentConverter,
        "spreadsheet" => &table::TableConverter,
        "slides" => &slides::SlidesConverter,
        "subtitle" => &subtitle::SubtitleConverter,
        _ => &archive::ArchiveConverter,
    }
}

/// A target as the wheel shows it.
#[derive(Debug, Clone)]
pub struct Target {
    pub entry: Entry,
    pub subtitle: Option<String>,
    pub disabled_reason: Option<String>,
}

fn entry_for(kind: FileKind) -> Option<&'static ConverterEntry> {
    catalog().converter_for(kind.id())
}

pub fn targets(file: &Path) -> Vec<Target> {
    let kind = FileKind::of(file);
    let Some(conv) = entry_for(kind) else { return Vec::new() };
    let ext = extension(file);
    let imp = implementation(&conv.id);
    let h = helpers::current();
    conv.formats
        .iter()
        .filter(|f| f.on_this_platform())
        .filter(|f| f.only_kinds.as_ref().is_none_or(|k| k.iter().any(|k| k == kind.id())))
        .filter(|f| !conv.omit_own_extension || ext.is_empty() || (f.ext != ext && !f.aliases.contains(&ext)))
        .map(|f| {
            let mut t = Target { entry: f.clone(), subtitle: f.subtitle.clone(), disabled_reason: None };
            if f.requires.as_deref() == Some("ffmpeg") && h.ffmpeg.is_none() {
                t.disabled_reason = Some("Needs ffmpeg. Install it or set its path in Settings.".into());
                t.subtitle = Some("ffmpeg".into());
            } else {
                match imp.availability(file, f) {
                    Ok(Some(via)) => t.subtitle = t.subtitle.or(Some(via)),
                    Ok(None) => {}
                    Err(reason) => t.disabled_reason = Some(reason),
                }
            }
            t
        })
        .collect()
}

/// Converts one file; the format must be one of its `targets`.
pub fn convert(file: &Path, format_id: &str, progress: Progress) -> Result<Vec<PathBuf>> {
    let Some(t) = targets(file).into_iter().find(|t| t.entry.id == format_id) else {
        crate::bail!("No convert item '{format_id}' for {}", file.display());
    };
    if let Some(r) = t.disabled_reason {
        crate::bail!("Unavailable: {r}");
    }
    let conv = entry_for(FileKind::of(file)).expect("targets found a converter");
    implementation(&conv.id).convert(file, &t.entry, progress)
}

/// Formats every dropped file of the first file's kind supports, like the macOS wheel.
pub fn wheel_items(files: &[PathBuf]) -> Vec<WheelItem> {
    let Some(first) = files.first() else { return Vec::new() };
    let kind = FileKind::of(first);
    let mut list = targets(first);
    if list.is_empty() {
        return vec![WheelItem::placeholder("none", "No conversions", "questionmark.circle", "Citrus has no converter for this file type yet.".into())];
    }
    for f in files.iter().skip(1).filter(|f| FileKind::of(f) == kind) {
        let other: Vec<String> = targets(f).into_iter().map(|t| t.entry.id).collect();
        list.retain(|t| other.contains(&t.entry.id));
    }
    if list.is_empty() {
        return vec![WheelItem::placeholder("none", "Nothing to do", "questionmark.circle", "No shared target for these files.".into())];
    }
    list.into_iter()
        .map(|t| {
            let mut item = WheelItem::from_entry(&t.entry);
            item.subtitle = t.subtitle;
            item.disabled_reason = t.disabled_reason;
            let id = t.entry.id.clone();
            item.perform = Some(Arc::new(move |files: &[PathBuf], progress: Progress| {
                let same: Vec<&PathBuf> = files.iter().filter(|f| FileKind::of(f) == kind).collect();
                for (i, f) in same.iter().enumerate() {
                    let n = same.len() as f64;
                    convert(f, &id, &|p| progress((i as f64 + p) / n))?;
                }
                Ok(())
            }));
            item
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::PLATFORM;

    /// The catalog's samples list what macOS offers; this platform offers that minus Apple-only formats.
    #[test]
    fn convert_wheel_matches_the_catalog_samples() {
        for s in &catalog().samples {
            let p = PathBuf::from(format!("/nowhere/{}", s.file));
            assert_eq!(FileKind::of(&p).id(), s.kind, "{}", s.file);
            let conv = catalog().converter_for(&s.kind).unwrap();
            let expected: Vec<&str> =
                s.convert.iter().filter(|id| conv.formats.iter().find(|f| &f.id == *id).unwrap().on_this_platform()).map(String::as_str).collect();
            let got: Vec<String> = wheel_items(&[p]).into_iter().map(|i| i.id).collect();
            assert_eq!(got, expected, "{} on {PLATFORM}", s.file);
        }
    }
}
