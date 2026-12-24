use super::{each, needs_editor};
use crate::convert::{load_image, save_image};
use crate::kind::extension;
use crate::{Progress, Result, bail, helpers, output, settings};
use image::DynamicImage;
use std::path::{Path, PathBuf};

pub fn run(id: &str, files: &[PathBuf], progress: Progress) -> Result<()> {
    let quality = settings::current().image_quality;
    let transform = |suffix: &str, f: &dyn Fn(DynamicImage) -> DynamicImage| {
        each(files, progress, |file, p| {
            let img = f(load_image(file)?);
            save_image(&img, &output::path_for(file, &output_ext(file), suffix), quality)?;
            p(1.0);
            Ok(())
        })
    };
    match id {
        "compress" => each(files, progress, |file, p| {
            let img = load_image(file)?;
            let img = if img.width().max(img.height()) > 2048 { img.resize(2048, 2048, image::imageops::FilterType::Lanczos3) } else { img };
            // JPEG unless there is transparency to keep (HEIC does that on macOS; PNG is portable).
            let ext = if img.color().has_alpha() && has_transparency(&img) { "png" } else { "jpg" };
            save_image(&img, &output::path_for(file, ext, " compressed"), quality.min(0.75))?;
            p(1.0);
            Ok(())
        }),
        "resize" => transform(" small", &|i| i.resize_exact((i.width() / 2).max(1), (i.height() / 2).max(1), image::imageops::FilterType::Lanczos3)),
        "rotate" => transform(" rotated", &|i| i.rotate90()),
        "flip" => transform(" flipped", &|i| i.fliph()),
        "gray" => transform(" gray", &|i| match i.color().has_alpha() {
            true => DynamicImage::ImageLumaA8(i.to_luma_alpha8()),
            false => DynamicImage::ImageLuma8(i.to_luma8()),
        }),
        // Decoding and re-encoding writes none of the original's EXIF, GPS or XMP.
        "strip" => transform(" clean", &|i| i),
        "nobg" => each(files, progress, |file, p| {
            remove_background(&load_image(file)?)?.save(output::path_for(file, "png", " cutout"))?;
            p(1.0);
            Ok(())
        }),
        "ocr" => each(files, progress, |file, p| {
            let text = ocr(file)?;
            if text.trim().is_empty() {
                bail!("No text found in the image");
            }
            std::fs::write(output::path_for(file, "txt", ""), text)?;
            p(1.0);
            Ok(())
        }),
        "combine" => {
            let mut sorted = files.to_vec();
            sorted.sort_by_key(|f| natural_key(f));
            let pages = sorted.iter().map(|f| load_image(f)).collect::<Result<Vec<_>>>()?;
            crate::convert::image_pdf(&pages, &output::path_for(&sorted[0], "pdf", " combined"))?;
            progress(1.0);
            Ok(())
        }
        "crop" => Err(needs_editor("Crop")),
        "background" => Err(needs_editor("Add background")),
        other => bail!("No image tool '{other}'"),
    }
}

/// The subject on transparency, lifted off its background by rembg.
pub fn remove_background(img: &DynamicImage) -> Result<DynamicImage> {
    let rembg = helpers::current().rembg.ok_or_else(|| crate::Error::new("Removing backgrounds needs rembg (pip install rembg)."))?;
    let tmp = output::TempDir::new()?;
    let (input, out) = (tmp.path().join("in.png"), tmp.path().join("out.png"));
    img.save(&input)?;
    helpers::run(&rembg, crate::args!["i", &input, &out])?;
    Ok(image::open(&out)?)
}

/// Crops to `(x, y, width, height)` in image pixels; called by the crop window.
pub fn crop(file: &Path, rect: (u32, u32, u32, u32)) -> Result<PathBuf> {
    let img = load_image(file)?.crop_imm(rect.0, rect.1, rect.2.max(1), rect.3.max(1));
    let out = output::path_for(file, &output_ext(file), " cropped");
    save_image(&img, &out, settings::current().image_quality)?;
    Ok(out)
}

/// Tesseract prints recognised text on stdout with `-` as the output base.
pub fn ocr(file: &Path) -> Result<String> {
    let tesseract = helpers::current().tesseract.ok_or_else(|| crate::Error::new("OCR needs Tesseract"))?;
    let tmp = output::TempDir::new()?;
    let input = tmp.path().join("page.png");
    load_image(file)?.save(&input)?;
    helpers::run(&tesseract, crate::args![&input, "-", "--psm", "3"])
}

/// Keeps the original format when Citrus can write it; SVG, HEIC and others become PNG.
pub(crate) fn output_ext(file: &Path) -> String {
    let ext = extension(file);
    match ext.as_str() {
        "jpg" | "jpeg" | "png" | "webp" | "tiff" | "tif" | "bmp" | "gif" => ext,
        _ => "png".into(),
    }
}

fn has_transparency(img: &DynamicImage) -> bool {
    img.to_rgba8().pixels().any(|p| p[3] < 255)
}

/// "img 2" sorts before "img 10", as Finder and Explorer sort.
pub(crate) fn natural_key(p: &Path) -> Vec<(String, u64)> {
    let name = p.file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
    let mut out = Vec::new();
    let mut text = String::new();
    let mut num = String::new();
    for c in name.chars() {
        if c.is_ascii_digit() {
            num.push(c);
        } else {
            if !num.is_empty() {
                out.push((std::mem::take(&mut text), num.parse().unwrap_or(0)));
                num.clear();
            }
            text.push(c);
        }
    }
    out.push((text, num.parse().unwrap_or(0)));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn natural_order() {
        let mut v = vec![PathBuf::from("img 10.png"), PathBuf::from("img 2.png"), PathBuf::from("img 1.png")];
        v.sort_by_key(|p| natural_key(p));
        assert_eq!(v, vec![PathBuf::from("img 1.png"), PathBuf::from("img 2.png"), PathBuf::from("img 10.png")]);
    }

    #[test]
    fn transforms_write_suffixed_copies() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("dot.png");
        DynamicImage::ImageRgb8(image::RgbImage::new(64, 48)).save(&src).unwrap();
        for (id, name, size) in [("resize", "dot small.png", (32, 24)), ("rotate", "dot rotated.png", (48, 64)), ("gray", "dot gray.png", (64, 48))] {
            run(id, &[src.clone()], &|_| {}).unwrap();
            let out = image::open(d.path().join(name)).unwrap();
            assert_eq!((out.width(), out.height()), size, "{id}");
        }
        assert_eq!(crop(&src, (10, 10, 20, 5)).unwrap(), d.path().join("dot cropped.png"));
    }
}
