use super::{each, image::natural_key, needs_editor};
use crate::convert::{page_texts, render_pages};
use crate::{Progress, Result, bail, helpers, output};
use lopdf::{Document, Object, ObjectId, dictionary};
use std::path::{Path, PathBuf};

pub fn run(id: &str, files: &[PathBuf], progress: Progress) -> Result<()> {
    match id {
        "merge" => {
            let mut sorted = files.to_vec();
            sorted.sort_by_key(|f| natural_key(f));
            let out = output::path_for(&sorted[0], "pdf", " merged");
            merge(&sorted, &out)?;
            progress(1.0);
            Ok(())
        }
        "split" => each(files, progress, |file, p| {
            let doc = load(file)?;
            let dir = output::unique_folder(file, " pages")?;
            let base = output::stem(file);
            let pages: Vec<u32> = doc.get_pages().keys().copied().collect();
            for (i, n) in pages.iter().enumerate() {
                let mut single = doc.clone();
                let others: Vec<u32> = pages.iter().copied().filter(|o| o != n).collect();
                single.delete_pages(&others);
                single.prune_objects();
                single.save(dir.join(format!("{base}-{:03}.pdf", i + 1)))?;
                p((i + 1) as f64 / pages.len() as f64);
            }
            Ok(())
        }),
        "compress" => each(files, progress, |file, p| {
            let out = output::path_for(file, "pdf", " compressed");
            if let Some(qpdf) = helpers::current().qpdf {
                helpers::run(&qpdf, crate::args!["--object-streams=generate", "--recompress-flate", "--compression-level=9", file, &out])?;
            } else {
                let mut doc = load(file)?;
                doc.prune_objects();
                doc.compress();
                doc.save(&out)?;
            }
            p(1.0);
            Ok(())
        }),
        "images" => each(files, progress, |file, p| {
            std::fs::write(output::path_for(file, "txt", ""), page_texts(file)?.join("\n\u{c}\n"))?;
            p(1.0);
            Ok(())
        }),
        "rotate" => each(files, progress, |file, p| {
            let mut doc = load(file)?;
            let ids: Vec<ObjectId> = doc.get_pages().values().copied().collect();
            for id in ids {
                let current = inherited(&doc, id, b"Rotate").and_then(|o| o.as_i64().ok()).unwrap_or(0);
                doc.get_dictionary_mut(id)?.set("Rotate", (current + 90) % 360);
            }
            doc.save(output::path_for(file, "pdf", " rotated"))?;
            p(1.0);
            Ok(())
        }),
        "ocr" => each(files, progress, |file, p| {
            let tmp = output::TempDir::new()?;
            let pages = render_pages(file, tmp.path(), "png", 300, &|x| p(x * 0.3))?;
            let mut text = String::new();
            for (i, page) in pages.iter().enumerate() {
                text += &super::image::ocr(page)?;
                text.push('\u{c}');
                p(0.3 + 0.7 * (i + 1) as f64 / pages.len() as f64);
            }
            std::fs::write(output::path_for(file, "txt", ""), text)?;
            Ok(())
        }),
        "password" => match std::env::var("CITRUS_PASSWORD") {
            Ok(pw) => each(files, progress, |file, p| {
                protect(file, &pw)?;
                p(1.0);
                Ok(())
            }),
            Err(_) => Err(needs_editor("Password")),
        },
        "unlock" => match std::env::var("CITRUS_PASSWORD") {
            Ok(pw) => each(files, progress, |file, p| {
                if is_encrypted(file) {
                    unlock(file, &pw)?;
                }
                p(1.0);
                Ok(())
            }),
            Err(_) => Err(needs_editor("Remove password")),
        },
        "strip" => each(files, progress, |file, p| {
            let mut doc = load(file)?;
            doc.trailer.remove(b"Info");
            if let Ok(root) = doc.trailer.get(b"Root").and_then(Object::as_reference) {
                doc.get_dictionary_mut(root)?.remove(b"Metadata");
            }
            doc.prune_objects();
            doc.save(output::path_for(file, "pdf", " clean"))?;
            p(1.0);
            Ok(())
        }),
        other => bail!("No PDF tool '{other}'"),
    }
}

/// A copy that asks for `password` when opened (AES-256).
pub fn protect(file: &Path, password: &str) -> Result<PathBuf> {
    let qpdf = helpers::current().qpdf.ok_or_else(|| crate::Error::new("PDF passwords need qpdf"))?;
    let out = output::path_for(file, "pdf", " locked");
    helpers::run(&qpdf, crate::args!["--encrypt", password, password, "256", "--", file, &out])?;
    Ok(out)
}

pub fn unlock(file: &Path, password: &str) -> Result<PathBuf> {
    let qpdf = helpers::current().qpdf.ok_or_else(|| crate::Error::new("PDF passwords need qpdf"))?;
    let out = output::path_for(file, "pdf", " unlocked");
    helpers::run(&qpdf, crate::args![format!("--password={password}"), "--decrypt", file, &out]).map_err(|_| crate::Error::new("Wrong password"))?;
    Ok(out)
}

pub fn is_encrypted(file: &Path) -> bool {
    std::fs::read(file).is_ok_and(|b| b.windows(8).any(|w| w == b"/Encrypt"))
}

fn load(file: &Path) -> Result<Document> {
    if is_encrypted(file) {
        bail!("{} is password protected", file.file_name().unwrap_or_default().to_string_lossy());
    }
    Ok(Document::load(file)?)
}

/// A page attribute, looking up the page tree when the page inherits it.
fn inherited(doc: &Document, page: ObjectId, key: &[u8]) -> Option<Object> {
    let mut id = page;
    for _ in 0..32 {
        let dict = doc.get_dictionary(id).ok()?;
        if let Ok(v) = dict.get(key) {
            return Some(v.clone());
        }
        id = dict.get(b"Parent").and_then(Object::as_reference).ok()?;
    }
    None
}

/// All pages of every file, in order, under one new page tree.
pub fn merge(files: &[PathBuf], out: &Path) -> Result<()> {
    let mut merged = Document::with_version("1.5");
    let mut next_id = 1;
    let mut pages: Vec<ObjectId> = Vec::new();
    for f in files {
        let mut doc = load(f)?;
        doc.renumber_objects_with(next_id);
        next_id = doc.max_id + 1;
        let ids: Vec<ObjectId> = doc.get_pages().values().copied().collect();
        // Pages lose their old tree, so copy down what they inherited from it.
        for &id in &ids {
            for key in [&b"Resources"[..], b"MediaBox", b"CropBox", b"Rotate"] {
                if doc.get_dictionary(id)?.get(key).is_err()
                    && let Some(v) = inherited(&doc, id, key)
                {
                    doc.get_dictionary_mut(id)?.set(key, v);
                }
            }
        }
        pages.extend(&ids);
        for (id, obj) in doc.objects {
            let kind = obj.as_dict().ok().and_then(|d| d.get(b"Type").ok()).and_then(|t| t.as_name().ok()).map(<[u8]>::to_vec);
            if matches!(kind.as_deref(), Some(b"Catalog") | Some(b"Pages")) {
                continue;
            }
            merged.objects.insert(id, obj);
        }
    }
    merged.max_id = next_id;
    let pages_id = merged.new_object_id();
    for &id in &pages {
        merged.get_dictionary_mut(id)?.set("Parent", pages_id);
    }
    let kids: Vec<Object> = pages.iter().map(|&id| Object::Reference(id)).collect();
    let count = kids.len() as i64;
    merged.objects.insert(pages_id, Object::Dictionary(dictionary! { "Type" => "Pages", "Kids" => kids, "Count" => count }));
    let catalog = merged.add_object(dictionary! { "Type" => "Catalog", "Pages" => pages_id });
    merged.trailer.set("Root", catalog);
    merged.prune_objects();
    merged.compress();
    merged.save(out)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::textdoc::{Block, Doc};

    fn pdf(dir: &Path, name: &str, pages: usize) -> PathBuf {
        let p = dir.join(name);
        let blocks = (0..pages).map(|i| Block::Para(format!("Page {}{}", i + 1, "\n".repeat(60)))).collect();
        crate::textdoc::write_pdf(&Doc { title: name.into(), blocks }, &p).unwrap();
        p
    }

    #[test]
    fn merge_split_rotate_strip() {
        let d = tempfile::tempdir().unwrap();
        let a = pdf(d.path(), "a.pdf", 2);
        let b = pdf(d.path(), "b.pdf", 1);
        let pages_of = |p: &Path| Document::load(p).unwrap().get_pages().len();
        let (na, nb) = (pages_of(&a), pages_of(&b));
        assert!(na >= 2);
        run("merge", &[b.clone(), a.clone()], &|_| {}).unwrap();
        assert_eq!(pages_of(&d.path().join("a merged.pdf")), na + nb);
        run("split", &[a.clone()], &|_| {}).unwrap();
        assert_eq!(pages_of(&d.path().join("a pages/a-002.pdf")), 1);
        run("rotate", &[a.clone()], &|_| {}).unwrap();
        let rotated = Document::load(d.path().join("a rotated.pdf")).unwrap();
        let first = *rotated.get_pages().values().next().unwrap();
        assert_eq!(rotated.get_dictionary(first).unwrap().get(b"Rotate").unwrap().as_i64().unwrap(), 90);
        run("strip", &[a.clone()], &|_| {}).unwrap();
        assert_eq!(pages_of(&d.path().join("a clean.pdf")), na);
    }
}
