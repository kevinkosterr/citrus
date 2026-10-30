use super::Converter;
use crate::catalog::Entry;
use crate::kind::extension;
use crate::{Progress, Result, bail, helpers, output, settings};
use image::{DynamicImage, ImageFormat};
use std::io::BufWriter;
use std::path::{Path, PathBuf};

pub struct ImageConverter;

impl Converter for ImageConverter {
    fn availability(&self, file: &Path, format: &Entry) -> std::result::Result<Option<String>, String> {
        let h = helpers::current();
        if ["heic", "heif", "avif"].contains(&extension(file).as_str()) && h.ffmpeg.is_none() {
            return Err(format!("Reading {} needs ffmpeg.", extension(file).to_uppercase()));
        }
        match format.id.as_str() {
            "heic" if h.heif_enc.is_none() => Err("Saving HEIC needs libheif (heif-enc).".into()),
            "heic" => Ok(Some("libheif".into())),
            _ => Ok(None),
        }
    }

    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let img = load_image(file)?;
        let out = output::path_for(file, &format.ext, "");
        if format.id == "pdf" {
            write_pdf(&[img], &out)?;
        } else {
            save_image(&img, &out, settings::current().image_quality)?;
        }
        progress(1.0);
        Ok(vec![out])
    }
}

/// Decodes anything the wheel offers: the `image` crate's formats, SVG through resvg, and HEIC/AVIF
/// through ffmpeg (there is no system decoder for them on Windows or Linux without extras).
pub fn load_image(path: &Path) -> Result<DynamicImage> {
    let ext = extension(path);
    if ext == "svg" {
        return load_svg(path);
    }
    match image::ImageReader::open(path)?.with_guessed_format()?.decode() {
        Ok(img) => Ok(img),
        Err(first) => {
            let Some(ffmpeg) = helpers::current().ffmpeg else { bail!("Cannot read {}: {first}", file_name(path)) };
            let tmp = output::TempDir::new()?;
            let png = tmp.path().join("frame.png");
            helpers::run(&ffmpeg, crate::args!["-v", "error", "-y", "-i", path, "-frames:v", "1", &png])?;
            Ok(image::open(&png)?)
        }
    }
}

fn load_svg(path: &Path) -> Result<DynamicImage> {
    use resvg::{tiny_skia, usvg};
    let mut opt = usvg::Options { resources_dir: path.parent().map(Path::to_path_buf), ..Default::default() };
    opt.fontdb_mut().load_system_fonts();
    let tree = usvg::Tree::from_data(&std::fs::read(path)?, &opt)?;
    let size = tree.size().to_int_size();
    // Small icons are rasterised at 2x so the copy is not blurry.
    let scale = if size.width().max(size.height()) < 512 { 2.0 } else { 1.0 };
    let (w, h) = ((size.width() as f32 * scale) as u32, (size.height() as f32 * scale) as u32);
    let mut pixmap = tiny_skia::Pixmap::new(w.max(1), h.max(1)).ok_or_else(|| crate::Error::new("SVG has no size"))?;
    resvg::render(&tree, tiny_skia::Transform::from_scale(scale, scale), &mut pixmap.as_mut());
    let rgba = image::RgbaImage::from_raw(pixmap.width(), pixmap.height(), pixmap.data().to_vec()).ok_or_else(|| crate::Error::new("SVG render failed"))?;
    // tiny-skia stores premultiplied alpha.
    let mut rgba = rgba;
    for p in rgba.pixels_mut() {
        let a = p[3] as u32;
        if a > 0 && a < 255 {
            for c in 0..3 {
                p[c] = ((p[c] as u32 * 255 + a / 2) / a).min(255) as u8;
            }
        }
    }
    Ok(DynamicImage::ImageRgba8(rgba))
}

/// Writes by extension. `quality` (0…1) applies to JPEG and AVIF.
pub fn save_image(img: &DynamicImage, out: &Path, quality: f64) -> Result<()> {
    let q = (quality.clamp(0.05, 1.0) * 100.0).round() as u8;
    match extension(out).as_str() {
        "jpg" | "jpeg" => {
            let rgb = flatten(img);
            let w = BufWriter::new(std::fs::File::create(out)?);
            image::codecs::jpeg::JpegEncoder::new_with_quality(w, q).encode_image(&rgb)?;
        }
        "avif" => {
            let w = BufWriter::new(std::fs::File::create(out)?);
            use image::ImageEncoder;
            image::codecs::avif::AvifEncoder::new_with_speed_quality(w, 8, q).write_image(
                img.to_rgba8().as_raw(),
                img.width(),
                img.height(),
                image::ExtendedColorType::Rgba8,
            )?;
        }
        "heic" | "heif" => {
            let enc = helpers::current().heif_enc.ok_or_else(|| crate::Error::new("Saving HEIC needs libheif (heif-enc)"))?;
            let tmp = output::TempDir::new()?;
            let png = tmp.path().join("in.png");
            img.save_with_format(&png, ImageFormat::Png)?;
            helpers::run(&enc, crate::args!["-q", q.to_string(), "-o", out, &png])?;
        }
        "bmp" => DynamicImage::ImageRgb8(flatten(img)).save_with_format(out, ImageFormat::Bmp)?,
        "gif" => img.to_rgba8().save_with_format(out, ImageFormat::Gif)?,
        "tif" | "tiff" => img.save_with_format(out, ImageFormat::Tiff)?,
        "webp" => DynamicImage::ImageRgba8(img.to_rgba8()).save_with_format(out, ImageFormat::WebP)?,
        "png" => img.save_with_format(out, ImageFormat::Png)?,
        other => bail!("Cannot write {} images", other.to_uppercase()),
    }
    Ok(())
}

/// Transparent pixels over white, for formats without alpha.
fn flatten(img: &DynamicImage) -> image::RgbImage {
    let rgba = img.to_rgba8();
    image::RgbImage::from_fn(rgba.width(), rgba.height(), |x, y| {
        let p = rgba.get_pixel(x, y);
        let a = p[3] as u32;
        image::Rgb([0, 1, 2].map(|c| ((p[c] as u32 * a + 255 * (255 - a)) / 255) as u8))
    })
}

/// One page per image, each page the size of its image at 72 dpi, images stored as JPEG.
pub fn write_pdf(images: &[DynamicImage], out: &Path) -> Result<()> {
    use lopdf::{Document, Object, Stream, dictionary};
    let mut pdf = Document::with_version("1.5");
    let pages_id = pdf.new_object_id();
    let mut kids = Vec::new();
    for img in images {
        let rgb = flatten(img);
        let mut jpeg = Vec::new();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, 92).encode_image(&rgb)?;
        let (w, h) = (rgb.width() as i64, rgb.height() as i64);
        let xobj = pdf.add_object(Stream::new(
            dictionary! { "Type" => "XObject", "Subtype" => "Image", "Width" => w, "Height" => h, "ColorSpace" => "DeviceRGB", "BitsPerComponent" => 8, "Filter" => "DCTDecode" },
            jpeg,
        ));
        let content = pdf.add_object(Stream::new(dictionary! {}, format!("q {w} 0 0 {h} 0 0 cm /Im0 Do Q").into_bytes()));
        let page = pdf.add_object(dictionary! {
            "Type" => "Page", "Parent" => pages_id, "MediaBox" => vec![0.into(), 0.into(), w.into(), h.into()],
            "Resources" => dictionary! { "XObject" => dictionary! { "Im0" => xobj } }, "Contents" => content,
        });
        kids.push(Object::Reference(page));
    }
    let count = kids.len() as i64;
    pdf.objects.insert(pages_id, Object::Dictionary(dictionary! { "Type" => "Pages", "Kids" => kids, "Count" => count }));
    let catalog = pdf.add_object(dictionary! { "Type" => "Catalog", "Pages" => pages_id });
    pdf.trailer.set("Root", catalog);
    pdf.save(out)?;
    Ok(())
}

fn file_name(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_every_builtin_format() {
        let d = tempfile::tempdir().unwrap();
        let img = DynamicImage::ImageRgba8(image::RgbaImage::from_fn(20, 10, |x, _| image::Rgba([x as u8 * 10, 0, 0, 200])));
        for ext in ["jpg", "png", "webp", "tiff", "bmp", "gif", "avif"] {
            let p = d.path().join(format!("i.{ext}"));
            save_image(&img, &p, 0.8).unwrap();
            if ext != "avif" {
                let back = load_image(&p).unwrap();
                assert_eq!((back.width(), back.height()), (20, 10), "{ext}");
            }
        }
        write_pdf(&[img], &d.path().join("i.pdf")).unwrap();
        assert_eq!(lopdf::Document::load(d.path().join("i.pdf")).unwrap().get_pages().len(), 1);
    }

    #[test]
    fn rasterises_svg() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("dot.svg");
        std::fs::write(&p, r#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="30"><circle cx="20" cy="15" r="10" fill="red"/></svg>"#).unwrap();
        let img = load_image(&p).unwrap();
        assert_eq!((img.width(), img.height()), (80, 60));
    }
}
