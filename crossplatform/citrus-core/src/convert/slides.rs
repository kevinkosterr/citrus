//! Slides need LibreOffice off macOS (there is no Keynote or PowerPoint to drive over Apple events).
//! On Windows the platform crate can add PowerPoint over COM; this is the portable route.

use super::document::office_convert;
use super::{Converter, pdf};
use crate::catalog::Entry;
use crate::kind::extension;
use crate::{Progress, Result, helpers, output};
use std::path::{Path, PathBuf};

pub struct SlidesConverter;

impl Converter for SlidesConverter {
    fn availability(&self, file: &Path, format: &Entry) -> std::result::Result<Option<String>, String> {
        let h = helpers::current();
        if extension(file) == "key" {
            return Err("Keynote decks can only be opened on a Mac.".into());
        }
        if h.soffice.is_none() {
            return Err("Needs LibreOffice.".into());
        }
        if ["jpg", "png"].contains(&format.id.as_str()) && h.pdf_render.is_none() {
            return Err("Needs a PDF renderer: install poppler (pdftoppm) or MuPDF (mutool).".into());
        }
        Ok(Some("LibreOffice".into()))
    }

    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let soffice = helpers::current().soffice.ok_or_else(|| crate::Error::new("Needs LibreOffice"))?;
        match format.id.as_str() {
            "pdf" | "pptx" => {
                let out = output::path_for(file, &format.ext, "");
                office_convert(&soffice, file, &format.ext, &out)?;
                progress(1.0);
                Ok(vec![out])
            }
            _ => {
                // Deck → PDF → one image per slide, named after the deck.
                let tmp = output::TempDir::new()?;
                let named = tmp.path().join(file.file_name().unwrap_or_default());
                std::fs::copy(file, &named)?;
                let pdf_path = named.with_extension("pdf");
                office_convert(&soffice, &named, "pdf", &pdf_path)?;
                progress(0.5);
                pdf::rasterise(&pdf_path, file, &format.ext, 150, &|p| progress(0.5 + p * 0.5))
            }
        }
    }
}
