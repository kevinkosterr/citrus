use super::Converter;
use crate::catalog::Entry;
use crate::kind::extension;
use crate::{Progress, Result, bail, helpers, output};
use std::fs::File;
use std::io::{BufReader, BufWriter};
use std::path::{Path, PathBuf};

pub struct ArchiveConverter;

impl Converter for ArchiveConverter {
    fn availability(&self, file: &Path, format: &Entry) -> std::result::Result<Option<String>, String> {
        let h = helpers::current();
        let ext = extension(file);
        if format.id == "extract" {
            if ["rar", "7z"].contains(&ext.as_str()) && h.unar.is_none() && h.sevenzip.is_none() {
                return Err(format!("Extracting {} needs 7-Zip or unar.", ext.to_uppercase()));
            }
            if ["bz2", "xz"].contains(&ext.as_str()) && h.tar.is_none() {
                return Err(format!("Extracting {} needs tar.", ext.to_uppercase()));
            }
        }
        Ok(None)
    }

    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let out = match format.id.as_str() {
            "zip" => {
                let out = output::path_for(file, "zip", "");
                zip_path(file, &out)?;
                out
            }
            "tar" => {
                let out = output::path_for(file, "tar", "");
                tar_path(file, BufWriter::new(File::create(&out)?))?;
                out
            }
            "gz" if file.is_dir() => {
                let out = output::path_for(file, "tar.gz", "");
                let gz = flate2::write::GzEncoder::new(BufWriter::new(File::create(&out)?), flate2::Compression::default());
                tar_path(file, gz)?.finish()?;
                out
            }
            "gz" => {
                // `notes.txt` → `notes.txt.gz`: gzip keeps the whole name.
                let out = output::unique(&output::directory_for(file), &name, "gz");
                let mut gz = flate2::write::GzEncoder::new(BufWriter::new(File::create(&out)?), flate2::Compression::default());
                std::io::copy(&mut File::open(file)?, &mut gz)?;
                gz.finish()?;
                out
            }
            "extract" => extract(file, &name)?,
            other => bail!("Unknown archive target {other}"),
        };
        progress(1.0);
        Ok(vec![out])
    }
}

/// A folder goes in under its own name; a single file without the folder it sits in.
fn zip_path(src: &Path, out: &Path) -> Result<()> {
    use std::io::Write;
    let mut zip = zip::ZipWriter::new(BufWriter::new(File::create(out)?));
    let opts = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    let base = src.parent().unwrap_or(Path::new(""));
    for entry in walk(src)? {
        let rel = entry.strip_prefix(base).unwrap_or(&entry).to_string_lossy().replace('\\', "/");
        if entry.is_dir() {
            zip.add_directory(format!("{rel}/"), opts)?;
        } else {
            zip.start_file(rel, opts)?;
            std::io::copy(&mut File::open(&entry)?, &mut zip)?;
        }
    }
    zip.finish()?.flush()?;
    Ok(())
}

fn tar_path<W: std::io::Write>(src: &Path, w: W) -> Result<W> {
    let mut tar = tar::Builder::new(w);
    let name = src.file_name().unwrap_or_default();
    if src.is_dir() {
        tar.append_dir_all(name, src)?;
    } else {
        tar.append_path_with_name(src, name)?;
    }
    Ok(tar.into_inner()?)
}

fn walk(p: &Path) -> Result<Vec<PathBuf>> {
    let mut out = vec![p.to_path_buf()];
    if p.is_dir() {
        let mut children: Vec<PathBuf> = std::fs::read_dir(p)?.filter_map(|e| e.ok().map(|e| e.path())).collect();
        children.sort();
        for c in children {
            out.extend(walk(&c)?);
        }
    }
    Ok(out)
}

fn extract(file: &Path, name: &str) -> Result<PathBuf> {
    let ext = extension(file);
    let lower = name.to_lowercase();
    let tarball = lower.ends_with(".tar.gz");
    if ext == "gz" && !tarball {
        // A single gzipped file ("notes.txt.gz") unpacks to that file, not to a folder.
        let inner = Path::new(file.file_stem().unwrap_or_default());
        let out = output::unique(&output::directory_for(file), &output::stem(inner), &extension(inner));
        std::io::copy(&mut flate2::read::GzDecoder::new(BufReader::new(File::open(file)?)), &mut File::create(&out)?)?;
        return Ok(out);
    }
    // "site.tar.gz" extracts into "site", not "site.tar".
    let named = if tarball { file.with_extension("") } else { file.to_path_buf() };
    let dest = output::unique_folder(&named, "")?;
    match ext.as_str() {
        "zip" => zip::ZipArchive::new(BufReader::new(File::open(file)?))?.extract(&dest)?,
        "tar" => tar::Archive::new(BufReader::new(File::open(file)?)).unpack(&dest)?,
        "gz" | "tgz" => tar::Archive::new(flate2::read::GzDecoder::new(BufReader::new(File::open(file)?))).unpack(&dest)?,
        "bz2" | "xz" => {
            let tar = helpers::current().tar.ok_or_else(|| crate::Error::new("Needs tar"))?;
            helpers::run(&tar, crate::args!["-xf", file, "-C", &dest])?;
        }
        _ => {
            let h = helpers::current();
            if let Some(unar) = h.unar {
                helpers::run(&unar, crate::args!["-q", "-o", &dest, file])?;
            } else if let Some(sz) = h.sevenzip {
                helpers::run(&sz, crate::args!["x", "-y", format!("-o{}", dest.display()), file])?;
            } else {
                bail!("Needs 7-Zip or unar");
            }
        }
    }
    Ok(flatten_single_folder(&dest))
}

/// An archive holding one folder unpacks to that folder, not to `archive/folder`.
fn flatten_single_folder(dest: &Path) -> PathBuf {
    let entries: Vec<PathBuf> = std::fs::read_dir(dest)
        .map(|r| r.filter_map(|e| e.ok().map(|e| e.path())).filter(|p| p.file_name().is_some_and(|n| n != "__MACOSX" && n != ".DS_Store")).collect())
        .unwrap_or_default();
    let [inner] = entries.as_slice() else { return dest.to_path_buf() };
    if !inner.is_dir() {
        return dest.to_path_buf();
    }
    let parent = dest.parent().unwrap_or(Path::new("."));
    let staging = parent.join(format!(".citrus-{}", std::process::id()));
    let moved = std::fs::rename(inner, &staging).and_then(|_| std::fs::remove_dir_all(dest));
    if moved.is_err() {
        return dest.to_path_buf();
    }
    let name = inner.file_name().unwrap_or_default().to_string_lossy().into_owned();
    let fin = output::unique(parent, &name, "");
    std::fs::rename(&staging, &fin).map(|_| fin).unwrap_or(staging)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::convert::convert;

    #[test]
    fn folder_round_trips_through_every_archive() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("site");
        std::fs::create_dir_all(src.join("sub")).unwrap();
        std::fs::write(src.join("a.txt"), "a").unwrap();
        std::fs::write(src.join("sub/b.txt"), "b").unwrap();
        for (fmt, made) in [("zip", "site.zip"), ("tar", "site.tar"), ("gz", "site.tar.gz")] {
            let out = convert(&src, fmt, &|_| {}).unwrap();
            assert_eq!(out, vec![d.path().join(made)]);
            let back = convert(&out[0], "extract", &|_| {}).unwrap();
            assert_eq!(std::fs::read_to_string(back[0].join("sub/b.txt")).unwrap(), "b", "{fmt}");
            std::fs::remove_dir_all(&back[0]).unwrap();
        }
    }

    #[test]
    fn single_file_gzip_keeps_its_name() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("blob.citrusdata");
        std::fs::write(&src, "data").unwrap();
        let out = convert(&src, "gz", &|_| {}).unwrap();
        assert_eq!(out[0], d.path().join("blob.citrusdata.gz"));
        std::fs::remove_file(&src).unwrap();
        let back = convert(&out[0], "extract", &|_| {}).unwrap();
        assert_eq!(back[0], src);
    }
}
