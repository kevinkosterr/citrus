//! A plain document (headings and paragraphs) with readers and writers for the formats Citrus offers.
//! On macOS `NSAttributedString` does this; here it is built in, and pandoc takes over when installed
//! because it keeps far more formatting (lists, tables, links, images).

use crate::{Result, bail};
use std::io::{Read, Write};
use std::path::Path;

#[derive(Debug, Clone, PartialEq)]
pub enum Block {
    Heading(u8, String),
    Para(String),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Doc {
    pub title: String,
    pub blocks: Vec<Block>,
}

impl Doc {
    pub fn from_paragraphs(title: &str, text: &str) -> Doc {
        let blocks = text.replace("\r\n", "\n").split("\n\n").map(|p| p.trim().to_string()).filter(|p| !p.is_empty()).map(Block::Para).collect();
        Doc { title: title.to_string(), blocks }
    }

    pub fn plain_text(&self) -> String {
        self.blocks
            .iter()
            .map(|b| match b {
                Block::Heading(_, t) | Block::Para(t) => t.as_str(),
            })
            .collect::<Vec<_>>()
            .join("\n\n")
            + "\n"
    }
}

// MARK: Reading

pub fn read(path: &Path) -> Result<Doc> {
    let title = crate::output::stem(path);
    let ext = crate::kind::extension(path);
    let doc = match ext.as_str() {
        "txt" | "text" => Doc::from_paragraphs(&title, &std::fs::read_to_string(path)?),
        "md" | "markdown" => from_markdown(&title, &std::fs::read_to_string(path)?),
        "html" | "htm" => from_html(&title, &std::fs::read_to_string(path)?),
        "rtf" => from_rtf(&title, &std::fs::read_to_string(path)?),
        "docx" => from_docx(&title, &zip_entry(path, "word/document.xml")?),
        "odt" => from_odt(&title, &zip_entry(path, "content.xml")?),
        "epub" => from_epub(&title, path)?,
        _ => bail!("Citrus cannot read {} documents without pandoc or LibreOffice", ext.to_uppercase()),
    };
    Ok(doc)
}

pub fn from_markdown(title: &str, md: &str) -> Doc {
    use pulldown_cmark::{Event, HeadingLevel, Parser, Tag, TagEnd};
    let mut blocks = Vec::new();
    let mut text = String::new();
    let mut level: Option<u8> = None;
    for event in Parser::new(md) {
        match event {
            Event::Start(Tag::Heading { level: l, .. }) => {
                level = Some(match l {
                    HeadingLevel::H1 => 1,
                    HeadingLevel::H2 => 2,
                    HeadingLevel::H3 => 3,
                    _ => 4,
                })
            }
            Event::Text(t) | Event::Code(t) => text.push_str(&t),
            Event::SoftBreak => text.push(' '),
            Event::HardBreak => text.push('\n'),
            Event::End(TagEnd::Heading(_) | TagEnd::Paragraph | TagEnd::Item | TagEnd::CodeBlock) => {
                let t = std::mem::take(&mut text).trim().to_string();
                if !t.is_empty() {
                    blocks.push(match level.take() {
                        Some(l) => Block::Heading(l, t),
                        None => Block::Para(t),
                    });
                }
            }
            _ => {}
        }
    }
    Doc { title: title.to_string(), blocks }
}

pub fn from_html(title: &str, html: &str) -> Doc {
    let mut blocks = Vec::new();
    let mut text = String::new();
    let mut level: Option<u8> = None;
    let mut skip = false;
    let mut rest = html;
    let flush = |text: &mut String, level: &mut Option<u8>, blocks: &mut Vec<Block>| {
        let t = text.split_whitespace().collect::<Vec<_>>().join(" ");
        text.clear();
        if !t.is_empty() {
            blocks.push(match level.take() {
                Some(l) => Block::Heading(l, decode_entities(&t)),
                None => Block::Para(decode_entities(&t)),
            });
        }
    };
    while let Some(lt) = rest.find('<') {
        if !skip {
            text.push_str(&rest[..lt]);
        }
        let Some(gt) = rest[lt..].find('>') else { break };
        let tag = rest[lt + 1..lt + gt].trim().to_lowercase();
        rest = &rest[lt + gt + 1..];
        let closing = tag.starts_with('/');
        let name: String = tag.trim_start_matches('/').chars().take_while(|c| c.is_ascii_alphanumeric()).collect();
        match name.as_str() {
            "script" | "style" | "head" => skip = !closing,
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                flush(&mut text, &mut level, &mut blocks);
                if !closing {
                    level = name[1..].parse().ok();
                }
            }
            "p" | "div" | "li" | "tr" | "br" | "section" | "article" | "blockquote" | "pre" => flush(&mut text, &mut level, &mut blocks),
            "td" | "th" => text.push(' '),
            _ => {}
        }
    }
    if !skip {
        text.push_str(rest);
    }
    flush(&mut text, &mut level, &mut blocks);
    Doc { title: title.to_string(), blocks }
}

fn decode_entities(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp..];
        let Some(semi) = after.find(';').filter(|&i| i < 10) else {
            out.push('&');
            rest = &after[1..];
            continue;
        };
        let ent = &after[1..semi];
        let ch = match ent {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            "nbsp" => Some(' '),
            _ if ent.starts_with("#x") => u32::from_str_radix(&ent[2..], 16).ok().and_then(char::from_u32),
            _ if ent.starts_with('#') => ent[1..].parse().ok().and_then(char::from_u32),
            _ => None,
        };
        match ch {
            Some(c) => out.push(c),
            None => out.push_str(&after[..=semi]),
        }
        rest = &after[semi + 1..];
    }
    out.push_str(rest);
    out
}

/// Text of every `<open …>…</close>` element, with inner tags removed.
fn elements<'a>(xml: &'a str, open: &str, close: &str) -> Vec<(&'a str, String)> {
    let mut out = Vec::new();
    let mut rest = xml;
    while let Some(start) = rest.find(open) {
        let after = &rest[start + open.len()..];
        if !after.starts_with([' ', '>', '/']) {
            rest = after;
            continue;
        }
        let Some(gt) = after.find('>') else { break };
        let attrs = &after[..gt];
        if attrs.ends_with('/') {
            rest = &after[gt + 1..];
            continue;
        }
        let body_start = &after[gt + 1..];
        let end = body_start.find(close).unwrap_or(body_start.len());
        out.push((attrs, body_start[..end].to_string()));
        rest = &body_start[end..];
    }
    out
}

fn strip_tags(xml: &str) -> String {
    let mut out = String::new();
    let mut in_tag = false;
    for c in xml.chars() {
        match c {
            '<' => in_tag = true,
            '>' => in_tag = false,
            _ if !in_tag => out.push(c),
            _ => {}
        }
    }
    decode_entities(&out)
}

fn from_docx(title: &str, xml: &str) -> Doc {
    let blocks = elements(xml, "<w:p", "</w:p>")
        .into_iter()
        .filter_map(|(_, body)| {
            let body = body.replace("<w:tab/>", "\t").replace("<w:br/>", "\n");
            let text: String = elements(&body, "<w:t", "</w:t>").into_iter().map(|(_, t)| decode_entities(&t)).collect();
            let text = text.trim().to_string();
            if text.is_empty() {
                return None;
            }
            let heading = body.find("w:pStyle w:val=\"Heading").and_then(|i| body[i + 23..].chars().next()?.to_digit(10)).map(|d| d as u8);
            Some(match heading {
                Some(l) => Block::Heading(l, text),
                None => Block::Para(text),
            })
        })
        .collect();
    Doc { title: title.to_string(), blocks }
}

fn from_odt(title: &str, xml: &str) -> Doc {
    let xml = xml.replace("<text:s/>", " ").replace("<text:tab/>", "\t").replace("<text:line-break/>", "\n");
    let mut blocks = Vec::new();
    let mut rest = xml.as_str();
    loop {
        let p = rest.find("<text:p");
        let h = rest.find("<text:h");
        let (at, heading) = match (p, h) {
            (Some(p), Some(h)) if h < p => (h, true),
            (Some(p), _) => (p, false),
            (None, Some(h)) => (h, true),
            (None, None) => break,
        };
        let close = if heading { "</text:h>" } else { "</text:p>" };
        let Some(gt) = rest[at..].find('>') else { break };
        let open_tag = &rest[at..at + gt];
        let body_start = at + gt + 1;
        if open_tag.ends_with('/') {
            rest = &rest[body_start..];
            continue;
        }
        let end = rest[body_start..].find(close).map(|e| body_start + e).unwrap_or(rest.len());
        let text = strip_tags(&rest[body_start..end]).trim().to_string();
        if !text.is_empty() {
            let level = open_tag.find("outline-level=\"").and_then(|i| open_tag[i + 15..].chars().next()?.to_digit(10)).unwrap_or(1) as u8;
            blocks.push(if heading { Block::Heading(level, text) } else { Block::Para(text) });
        }
        rest = &rest[end.min(rest.len())..];
    }
    Doc { title: title.to_string(), blocks }
}

fn from_epub(title: &str, path: &Path) -> Result<Doc> {
    let mut zip = zip::ZipArchive::new(std::fs::File::open(path)?)?;
    let mut names: Vec<String> = zip
        .file_names()
        .filter_map(|n| n.ok().map(|n| n.into_owned()))
        .filter(|n| n.ends_with(".xhtml") || n.ends_with(".html") || n.ends_with(".htm"))
        .collect();
    names.retain(|n| !n.ends_with("nav.xhtml"));
    // Reading order is the spine; file order is close enough for the books Citrus writes and most others.
    names.sort();
    let mut doc = Doc { title: title.to_string(), blocks: Vec::new() };
    for n in names {
        let mut s = String::new();
        zip.by_name(&n)?.read_to_string(&mut s)?;
        doc.blocks.extend(from_html(title, &s).blocks);
    }
    Ok(doc)
}

fn from_rtf(title: &str, rtf: &str) -> Doc {
    let mut out = String::new();
    let mut chars = rtf.chars().peekable();
    // Depth at which a destination we skip (font table, info, …) started.
    let mut skip_from: Option<usize> = None;
    let mut depth = 0usize;
    while let Some(c) = chars.next() {
        match c {
            '{' => depth += 1,
            '}' => {
                if skip_from == Some(depth) {
                    skip_from = None;
                }
                depth = depth.saturating_sub(1);
            }
            '\\' => {
                let mut word = String::new();
                while let Some(&n) = chars.peek() {
                    if n.is_ascii_alphabetic() {
                        word.push(n);
                        chars.next();
                    } else {
                        break;
                    }
                }
                if word.is_empty() {
                    match chars.next() {
                        Some('\'') => {
                            let hex: String = chars.by_ref().take(2).collect();
                            if skip_from.is_none()
                                && let Ok(b) = u8::from_str_radix(&hex, 16)
                            {
                                out.push(b as char)
                            }
                        }
                        Some('*') => skip_from = skip_from.or(Some(depth)),
                        Some(other) if skip_from.is_none() && "\\{}".contains(other) => out.push(other),
                        _ => {}
                    }
                    continue;
                }
                let mut num = String::new();
                while let Some(&n) = chars.peek() {
                    if n.is_ascii_digit() || (n == '-' && num.is_empty()) {
                        num.push(n);
                        chars.next();
                    } else {
                        break;
                    }
                }
                if chars.peek() == Some(&' ') {
                    chars.next();
                }
                if ["fonttbl", "colortbl", "stylesheet", "info", "pict", "header", "footer"].contains(&word.as_str()) {
                    skip_from = skip_from.or(Some(depth));
                } else if skip_from.is_none() {
                    match word.as_str() {
                        "par" | "line" => out.push('\n'),
                        "tab" => out.push('\t'),
                        "u" => {
                            if let Some(ch) = num.parse::<i32>().ok().and_then(|n| char::from_u32(n.rem_euclid(65536) as u32)) {
                                out.push(ch)
                            }
                            if chars.peek() == Some(&'?') {
                                chars.next();
                            }
                        }
                        _ => {}
                    }
                }
            }
            '\r' | '\n' => {}
            _ if skip_from.is_none() => out.push(c),
            _ => {}
        }
    }
    let blocks = out.lines().map(str::trim).filter(|l| !l.is_empty()).map(|l| Block::Para(l.to_string())).collect();
    Doc { title: title.to_string(), blocks }
}

fn zip_entry(path: &Path, name: &str) -> Result<String> {
    let mut zip = zip::ZipArchive::new(std::fs::File::open(path)?)?;
    let mut s = String::new();
    zip.by_name(name)?.read_to_string(&mut s)?;
    Ok(s)
}

// MARK: Writing

pub fn write(doc: &Doc, path: &Path) -> Result<()> {
    match crate::kind::extension(path).as_str() {
        "txt" => std::fs::write(path, doc.plain_text())?,
        "md" => std::fs::write(path, to_markdown(doc))?,
        "html" => std::fs::write(path, to_html(doc))?,
        "rtf" => std::fs::write(path, to_rtf(doc))?,
        "docx" => write_docx(doc, path)?,
        "odt" => write_odt(doc, path)?,
        "epub" => write_epub(doc, path)?,
        "pdf" => write_pdf(doc, path)?,
        other => bail!("Citrus cannot write {} documents", other.to_uppercase()),
    }
    Ok(())
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

pub fn to_markdown(doc: &Doc) -> String {
    doc.blocks
        .iter()
        .map(|b| match b {
            Block::Heading(l, t) => format!("{} {}", "#".repeat(*l as usize), t),
            Block::Para(t) => t.clone(),
        })
        .collect::<Vec<_>>()
        .join("\n\n")
        + "\n"
}

fn body_html(doc: &Doc) -> String {
    doc.blocks
        .iter()
        .map(|b| match b {
            Block::Heading(l, t) => format!("<h{l}>{}</h{l}>", esc(t)),
            Block::Para(t) => format!("<p>{}</p>", esc(t).replace('\n', "<br/>")),
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub fn to_html(doc: &Doc) -> String {
    format!("<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>{}</title></head><body>\n{}\n</body></html>\n", esc(&doc.title), body_html(doc))
}

pub fn to_rtf(doc: &Doc) -> String {
    let enc = |t: &str| {
        t.chars()
            .map(|c| match c {
                '\\' | '{' | '}' => format!("\\{c}"),
                '\n' => "\\line ".into(),
                c if (c as u32) < 128 => c.to_string(),
                c => format!("\\u{}?", c as u32 as i16),
            })
            .collect::<String>()
    };
    let mut s = String::from("{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0 Helvetica;}}\\f0\\fs24\n");
    for b in &doc.blocks {
        match b {
            Block::Heading(l, t) => s += &format!("{{\\b\\fs{} {}}}\\par\\par\n", 40 - 4 * (*l as i32).min(4), enc(t)),
            Block::Para(t) => s += &format!("{}\\par\\par\n", enc(t)),
        }
    }
    s + "}\n"
}

/// Writes a zip; entries flagged `true` are stored, which EPUB and ODT need for their `mimetype`.
fn write_zip(path: &Path, entries: &[(&str, &[u8], bool)]) -> Result<()> {
    let mut zip = zip::ZipWriter::new(std::fs::File::create(path)?);
    for (name, data, stored) in entries {
        let method = if *stored { zip::CompressionMethod::Stored } else { zip::CompressionMethod::Deflated };
        zip.start_file(*name, zip::write::SimpleFileOptions::default().compression_method(method))?;
        zip.write_all(data)?;
    }
    zip.finish()?;
    Ok(())
}

fn write_docx(doc: &Doc, path: &Path) -> Result<()> {
    let paras: String = doc
        .blocks
        .iter()
        .map(|b| match b {
            Block::Heading(l, t) => format!(
                "<w:p><w:pPr><w:pStyle w:val=\"Heading{l}\"/></w:pPr><w:r><w:rPr><w:b/><w:sz w:val=\"{}\"/></w:rPr><w:t xml:space=\"preserve\">{}</w:t></w:r></w:p>",
                40 - 4 * (*l as i32).min(4),
                esc(t)
            ),
            Block::Para(t) => format!("<w:p><w:r><w:t xml:space=\"preserve\">{}</w:t></w:r></w:p>", esc(t)),
        })
        .collect();
    let document = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>{paras}</w:body></w:document>"
    );
    write_zip(path, &[
        ("[Content_Types].xml", br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>"#, false),
        ("_rels/.rels", br#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>"#, false),
        ("word/document.xml", document.as_bytes(), false),
    ])
}

fn write_odt(doc: &Doc, path: &Path) -> Result<()> {
    let body: String = doc
        .blocks
        .iter()
        .map(|b| match b {
            Block::Heading(l, t) => format!("<text:h text:outline-level=\"{l}\">{}</text:h>", esc(t)),
            Block::Para(t) => format!("<text:p>{}</text:p>", esc(t)),
        })
        .collect();
    let content = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<office:document-content xmlns:office=\"urn:oasis:names:tc:opendocument:xmlns:office:1.0\" xmlns:text=\"urn:oasis:names:tc:opendocument:xmlns:text:1.0\" office:version=\"1.2\"><office:body><office:text>{body}</office:text></office:body></office:document-content>"
    );
    write_zip(path, &[
        ("mimetype", b"application/vnd.oasis.opendocument.text", true),
        ("META-INF/manifest.xml", br#"<?xml version="1.0" encoding="UTF-8"?>
<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2"><manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.text"/><manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/></manifest:manifest>"#, false),
        ("content.xml", content.as_bytes(), false),
    ])
}

fn write_epub(doc: &Doc, path: &Path) -> Result<()> {
    let title = esc(&doc.title);
    let chapter = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>{title}</title></head><body>\n{}\n</body></html>",
        body_html(doc)
    );
    let nav = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\"><head><title>{title}</title></head><body><nav epub:type=\"toc\"><ol><li><a href=\"chapter.xhtml\">{title}</a></li></ol></nav></body></html>"
    );
    let id = format!("urn:citrus:{}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0));
    let opf = format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<package xmlns=\"http://www.idpf.org/2007/opf\" version=\"3.0\" unique-identifier=\"id\"><metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><dc:identifier id=\"id\">{id}</dc:identifier><dc:title>{title}</dc:title><dc:language>en</dc:language><meta property=\"dcterms:modified\">2000-01-01T00:00:00Z</meta></metadata><manifest><item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/><item id=\"c1\" href=\"chapter.xhtml\" media-type=\"application/xhtml+xml\"/></manifest><spine><itemref idref=\"c1\"/></spine></package>"
    );
    write_zip(path, &[
        ("mimetype", b"application/epub+zip", true),
        ("META-INF/container.xml", br#"<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#, false),
        ("OEBPS/content.opf", opf.as_bytes(), false),
        ("OEBPS/nav.xhtml", nav.as_bytes(), false),
        ("OEBPS/chapter.xhtml", chapter.as_bytes(), false),
    ])
}

// MARK: PDF

/// Lines laid out on Letter pages in a standard font. Characters outside Latin-1 print as "?", since
/// the standard fonts carry no others; pandoc or LibreOffice give proper PDFs when installed.
pub struct TextPdf {
    pub font: &'static str,
    pub lines: Vec<(f32, String)>,
}

impl TextPdf {
    pub fn from_doc(doc: &Doc) -> TextPdf {
        let mut lines = Vec::new();
        for b in &doc.blocks {
            let (size, text) = match b {
                Block::Heading(l, t) => (22.0 - 2.0 * (*l as f32).min(4.0), t),
                Block::Para(t) => (11.0, t),
            };
            for para_line in text.lines() {
                for l in wrap(para_line, (468.0 / (size * 0.5)) as usize) {
                    lines.push((size, l));
                }
            }
            lines.push((size * 0.6, String::new()));
        }
        TextPdf { font: "Helvetica", lines }
    }

    pub fn write(&self, path: &Path) -> Result<()> {
        use lopdf::{Document, Object, Stream, dictionary};
        let mut pdf = Document::with_version("1.5");
        let pages_id = pdf.new_object_id();
        let font = pdf.add_object(dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => self.font, "Encoding" => "WinAnsiEncoding" });
        let mut kids = Vec::new();
        let mut page_lines: Vec<Vec<&(f32, String)>> = vec![Vec::new()];
        let mut y = 720.0;
        for l in &self.lines {
            if y - l.0 * 1.3 < 72.0 {
                page_lines.push(Vec::new());
                y = 720.0;
            }
            y -= l.0 * 1.3;
            page_lines.last_mut().unwrap().push(l);
        }
        for lines in page_lines {
            let mut ops = String::new();
            let mut y = 720.0;
            for (size, text) in lines {
                y -= size * 1.3;
                if !text.is_empty() {
                    ops += &format!("BT /F1 {size} Tf 72 {y:.1} Td ({}) Tj ET\n", pdf_string(text));
                }
            }
            let content = pdf.add_object(Stream::new(dictionary! {}, latin1(&ops)));
            let page = pdf.add_object(dictionary! {
                "Type" => "Page", "Parent" => pages_id, "MediaBox" => vec![0.into(), 0.into(), 612.into(), 792.into()],
                "Resources" => dictionary! { "Font" => dictionary! { "F1" => font } }, "Contents" => content,
            });
            kids.push(Object::Reference(page));
        }
        let count = kids.len() as i64;
        pdf.objects.insert(pages_id, Object::Dictionary(dictionary! { "Type" => "Pages", "Kids" => kids, "Count" => count }));
        let catalog = pdf.add_object(dictionary! { "Type" => "Catalog", "Pages" => pages_id });
        pdf.trailer.set("Root", catalog);
        pdf.compress();
        pdf.save(path)?;
        Ok(())
    }
}

pub fn write_pdf(doc: &Doc, path: &Path) -> Result<()> {
    TextPdf::from_doc(doc).write(path)
}

pub fn wrap(line: &str, width: usize) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for word in line.split(' ') {
        if !cur.is_empty() && cur.chars().count() + 1 + word.chars().count() > width {
            out.push(std::mem::take(&mut cur));
        }
        if !cur.is_empty() {
            cur.push(' ');
        }
        cur.push_str(word);
    }
    out.push(cur);
    out
}

fn pdf_string(s: &str) -> String {
    s.replace('\\', "\\\\").replace('(', "\\(").replace(')', "\\)")
}

fn latin1(s: &str) -> Vec<u8> {
    s.chars().map(|c| if (c as u32) < 256 { c as u8 } else { b'?' }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Doc {
        Doc { title: "Notes".into(), blocks: vec![Block::Heading(1, "Citrus".into()), Block::Para("Drag a file & drop it.".into())] }
    }

    #[test]
    fn round_trips_through_every_writable_format() {
        let d = tempfile::tempdir().unwrap();
        for ext in ["txt", "md", "html", "rtf", "docx", "odt", "epub"] {
            let p = d.path().join(format!("notes.{ext}"));
            write(&sample(), &p).unwrap();
            let back = read(&p).unwrap();
            let text = back.plain_text();
            assert!(text.contains("Citrus"), "{ext}: {text}");
            assert!(text.contains("Drag a file & drop it."), "{ext}: {text}");
        }
    }

    #[test]
    fn markdown_keeps_headings() {
        let doc = from_markdown("x", "# Title\n\nSome *body* text.\n");
        assert_eq!(doc.blocks, vec![Block::Heading(1, "Title".into()), Block::Para("Some body text.".into())]);
    }

    #[test]
    fn writes_a_pdf() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("notes.pdf");
        write(&sample(), &p).unwrap();
        assert!(std::fs::read(&p).unwrap().starts_with(b"%PDF"));
    }
}
