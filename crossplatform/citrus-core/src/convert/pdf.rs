//! PDF in. Text comes from lopdf; page images need a renderer (poppler's pdftoppm or MuPDF's mutool),
//! since there is no PDFKit to draw pages with.

use super::{Converter, pptx, table};
use crate::catalog::Entry;
use crate::textdoc::{self, Block, Doc};
use crate::{Progress, Result, bail, helpers, output, settings};
use std::path::{Path, PathBuf};

pub struct PdfConverter;

impl Converter for PdfConverter {
    fn availability(&self, _file: &Path, format: &Entry) -> std::result::Result<Option<String>, String> {
        if ["jpg", "png", "pptx"].contains(&format.id.as_str()) && helpers::current().pdf_render.is_none() {
            return Err("Needs a PDF renderer: install poppler (pdftoppm) or MuPDF (mutool).".into());
        }
        Ok(None)
    }

    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let title = output::stem(file);
        match format.id.as_str() {
            "jpg" | "png" => rasterise(file, file, &format.ext, 300, progress),
            "pptx" => {
                let tmp = output::TempDir::new()?;
                let pages = render_pages(file, tmp.path(), "jpg", 150, &|p| progress(p * 0.7))?;
                let size = page_size(file).unwrap_or((720.0, 540.0));
                let out = output::path_for(file, "pptx", "");
                pptx::write(&pages, size, &out)?;
                progress(1.0);
                Ok(vec![out])
            }
            "xlsx" => {
                let rows: table::Rows = page_texts(file)?.iter().flat_map(|t| t.lines()).filter(|l| !l.trim().is_empty()).map(row_of).collect();
                let out = output::path_for(file, "xlsx", "");
                table::write_xlsx(&rows, &out)?;
                Ok(vec![out])
            }
            "txt" => {
                let out = output::path_for(file, "txt", "");
                std::fs::write(&out, page_texts(file)?.join("\n\u{c}\n"))?;
                Ok(vec![out])
            }
            "md" => {
                let mut md = format!("# {title}\n\n");
                for (i, t) in page_texts(file)?.iter().enumerate() {
                    md += &format!("## Page {}\n\n{}\n\n", i + 1, t.trim());
                }
                let out = output::path_for(file, "md", "");
                std::fs::write(&out, md)?;
                Ok(vec![out])
            }
            _ => {
                let doc = to_doc(&title, &page_texts(file)?);
                let out = output::path_for(file, &format.ext, "");
                textdoc::write(&doc, &out)?;
                progress(1.0);
                Ok(vec![out])
            }
        }
    }
}

/// Text of each page, in order.
pub fn page_texts(file: &Path) -> Result<Vec<String>> {
    let doc = lopdf::Document::load(file)?;
    if doc.is_encrypted() {
        bail!("The PDF is password protected");
    }
    let pages: Vec<u32> = doc.get_pages().keys().copied().collect();
    Ok(pages.iter().map(|n| doc.extract_text(&[*n]).unwrap_or_default()).collect())
}

fn to_doc(title: &str, pages: &[String]) -> Doc {
    let mut blocks = Vec::new();
    for t in pages {
        let doc = Doc::from_paragraphs(title, t);
        blocks.extend(doc.blocks.into_iter().map(|b| match b {
            Block::Para(p) => Block::Para(p.replace('\n', " ")),
            h => h,
        }));
    }
    Doc { title: title.to_string(), blocks }
}

/// Columns split on runs of two or more spaces or tabs, the way text rows come out of a table.
fn row_of(line: &str) -> Vec<String> {
    line.split('\t').flat_map(|p| p.split("  ")).map(str::trim).filter(|c| !c.is_empty()).map(String::from).collect()
}

/// The first page's media box in points.
pub fn page_size(file: &Path) -> Option<(f32, f32)> {
    let doc = lopdf::Document::load(file).ok()?;
    let (_, id) = doc.get_pages().into_iter().next()?;
    let page = doc.get_dictionary(id).ok()?;
    let mb = page.get(b"MediaBox").ok()?.as_array().ok()?;
    let n = |i: usize| mb.get(i).and_then(|o| o.as_float().ok().or_else(|| o.as_i64().ok().map(|v| v as f32)));
    Some((n(2)? - n(0)?, n(3)? - n(1)?))
}

/// Renders every page into `dir` as `page-001.<ext>`… and returns them in order.
pub fn render_pages(file: &Path, dir: &Path, ext: &str, dpi: u32, progress: Progress) -> Result<Vec<PathBuf>> {
    let Some(renderer) = helpers::current().pdf_render else { bail!("Needs pdftoppm or mutool") };
    let dpi_s = dpi.to_string();
    let is_mutool = renderer.file_stem().is_some_and(|s| s.to_string_lossy().starts_with("mutool"));
    if is_mutool {
        let pattern = dir.join(format!("page-%03d.{}", if ext == "jpg" { "png" } else { ext }));
        helpers::run(&renderer, crate::args!["draw", "-q", "-r", dpi_s, "-o", pattern, file])?;
    } else {
        let flag = if ext == "jpg" { "-jpeg" } else { "-png" };
        helpers::run(&renderer, crate::args![flag, "-r", dpi_s, file, dir.join("page")])?;
    }
    let mut pages: Vec<PathBuf> = std::fs::read_dir(dir)?.filter_map(|e| e.ok().map(|e| e.path())).filter(|p| p.is_file()).collect();
    pages.sort();
    // mutool only writes PNG; make JPEGs where they were asked for.
    if ext == "jpg" {
        for p in pages.iter_mut().filter(|p| crate::kind::extension(p) == "png") {
            let jpg = p.with_extension("jpg");
            super::save_image(&super::load_image(p)?, &jpg, 0.9)?;
            std::fs::remove_file(&*p)?;
            *p = jpg;
        }
    }
    progress(1.0);
    Ok(pages)
}

/// One page → `name.png` beside `named_after`; several → a `name pages` folder of `name-001.png`….
pub fn rasterise(file: &Path, named_after: &Path, ext: &str, dpi: u32, progress: Progress) -> Result<Vec<PathBuf>> {
    let tmp = output::TempDir::new()?;
    let pages = render_pages(file, tmp.path(), ext, dpi, progress)?;
    let base = output::stem(named_after);
    let file = named_after;
    let quality = settings::current().image_quality;
    if pages.len() == 1 {
        let out = output::path_for(file, ext, "");
        super::save_image(&super::load_image(&pages[0])?, &out, quality)?;
        return Ok(vec![out]);
    }
    let dir = output::unique_folder(file, " pages")?;
    for (i, p) in pages.iter().enumerate() {
        std::fs::copy(p, dir.join(format!("{base}-{:03}.{ext}", i + 1)))?;
    }
    Ok(vec![dir])
}
