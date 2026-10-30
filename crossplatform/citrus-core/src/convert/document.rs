//! Documents: pandoc when installed (keeps lists, tables, links), LibreOffice for DOC and for PDFs of
//! office files, the built-in reader and writers (`textdoc`) otherwise.

use super::Converter;
use crate::catalog::Entry;
use crate::kind::extension;
use crate::{Progress, Result, bail, helpers, output, textdoc};
use std::path::{Path, PathBuf};

pub struct DocumentConverter;

/// What the built-in reader understands.
const BUILTIN_READS: [&str; 8] = ["txt", "md", "markdown", "html", "htm", "rtf", "docx", "odt"];
const PANDOC_READS: [&str; 9] = ["md", "markdown", "html", "htm", "docx", "odt", "epub", "rtf", "txt"];

impl Converter for DocumentConverter {
    fn availability(&self, file: &Path, format: &Entry) -> std::result::Result<Option<String>, String> {
        let h = helpers::current();
        let ext = extension(file);
        match ext.as_str() {
            "pages" => return Err("Pages documents can only be opened on a Mac.".into()),
            "textclipping" | "webarchive" | "rtfd" => return Err(format!("{} files are a macOS format.", ext.to_uppercase())),
            "doc" if h.soffice.is_none() => return Err("Opening DOC needs LibreOffice.".into()),
            _ => {}
        }
        if ext == "epub" || ext == "doc" || BUILTIN_READS.contains(&ext.as_str()) {
            let via = if h.pandoc.is_some() && PANDOC_READS.contains(&ext.as_str()) && format.id != "txt" {
                Some("pandoc".to_string())
            } else if h.soffice.is_some() && (ext == "doc" || format.id == "pdf") {
                Some("LibreOffice".to_string())
            } else {
                None
            };
            return Ok(via);
        }
        Err(format!("Cannot read {} documents.", ext.to_uppercase()))
    }

    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let out = output::path_for(file, &format.ext, "");
        let h = helpers::current();
        let ext = extension(file);
        if let (Some(soffice), true) = (&h.soffice, ext == "doc" || (format.id == "pdf" && ["docx", "odt", "rtf"].contains(&ext.as_str()))) {
            office_convert(soffice, file, &format.ext, &out)?;
        } else if let (Some(pandoc), true) = (&h.pandoc, PANDOC_READS.contains(&ext.as_str()) && format.id != "txt" && format.id != "pdf") {
            let from = pandoc_format(&ext);
            helpers::run(pandoc, crate::args!["-s", "-f", from, "-o", &out, "--metadata", format!("title={}", output::stem(file)), file])?;
        } else {
            textdoc::write(&textdoc::read(file)?, &out)?;
        }
        progress(1.0);
        Ok(vec![out])
    }
}

fn pandoc_format(ext: &str) -> &'static str {
    match ext {
        "md" | "markdown" => "markdown",
        "html" | "htm" => "html",
        "docx" => "docx",
        "odt" => "odt",
        "epub" => "epub",
        "rtf" => "rtf",
        _ => "plain",
    }
}

/// `soffice --convert-to` writes `<stem>.<ext>` into a folder; we move it to `out`.
pub fn office_convert(soffice: &Path, file: &Path, ext: &str, out: &Path) -> Result<()> {
    let tmp = output::TempDir::new()?;
    // A private profile, so a running LibreOffice window does not swallow the request.
    let profile = format!("-env:UserInstallation=file:///{}", tmp.path().join("profile").display().to_string().replace('\\', "/").trim_start_matches('/'));
    helpers::run(soffice, crate::args![profile, "--headless", "--convert-to", ext, "--outdir", tmp.path(), file])?;
    let made = tmp.path().join(format!("{}.{ext}", output::stem(file)));
    if !made.exists() {
        bail!("LibreOffice did not produce a {}", ext.to_uppercase());
    }
    std::fs::copy(&made, out)?;
    Ok(())
}
