//! The "Add background" tool's renderer and settings, after `BackgroundComposer` on macOS: the photo
//! (or its cutout) centred on a new canvas of a colour, a gradient, a blurred copy of itself or another
//! image. The editor window lives in the app.

use super::image::{output_ext, remove_background};
use crate::convert::{load_image, save_image};
use crate::{Progress, Result, output, settings};
use image::{DynamicImage, Rgba, RgbaImage, imageops};
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Style {
    Color,
    Gradient,
    Blur,
    Image,
}

impl Style {
    pub const ALL: [(Style, &'static str); 4] =
        [(Style::Color, "Colour"), (Style::Gradient, "Gradient"), (Style::Blur, "Blurred photo"), (Style::Image, "Image")];
}

/// The canvas shapes on offer, as width ÷ height; `None` keeps the subject's own proportions.
pub const RATIOS: [(&str, Option<f64>); 5] =
    [("Original", None), ("1:1", Some(1.0)), ("4:5", Some(4.0 / 5.0)), ("9:16", Some(9.0 / 16.0)), ("16:9", Some(16.0 / 9.0))];

/// Everything the editor lets you choose. Colours are RGBA with straight alpha.
#[derive(Debug, Clone, PartialEq)]
pub struct Background {
    pub style: Style,
    pub color: [u8; 4],
    pub gradient_start: [u8; 4],
    pub gradient_end: [u8; 4],
    /// Degrees, 0 = left→right, 90 = bottom→top.
    pub gradient_angle: f64,
    /// 0…100, scaled with the canvas so the preview and the full-size output match.
    pub blur: f64,
    pub image: Option<PathBuf>,
    /// Space around the subject as a fraction of its longer side, 0…0.5.
    pub padding: f64,
    pub ratio: Option<f64>,
    /// Lift the subject off its own background first.
    pub cutout: bool,
    /// Corner radius as a fraction of the subject's shorter side, 0…0.25.
    pub corner: f64,
    pub shadow: bool,
}

impl Default for Background {
    fn default() -> Self {
        Background {
            style: Style::Color,
            color: [255, 255, 255, 255],
            gradient_start: [250, 140, 89, 255],
            gradient_end: [245, 41, 56, 255],
            gradient_angle: 45.0,
            blur: 35.0,
            image: None,
            padding: 0.08,
            ratio: None,
            cutout: false,
            corner: 0.0,
            shadow: false,
        }
    }
}

impl Background {
    /// True when the output can have see-through pixels, which forces PNG.
    pub fn has_transparency(&self) -> bool {
        self.style == Style::Color && self.color[3] < 255
    }

    pub fn canvas_size(&self, width: u32, height: u32) -> (u32, u32) {
        let (sw, sh) = (f64::from(width), f64::from(height));
        let pad = self.padding * sw.max(sh);
        let (mut w, mut h) = (sw + 2.0 * pad, sh + 2.0 * pad);
        if let Some(r) = self.ratio {
            if w / h < r { w = h * r } else { h = w / r }
        }
        (w.ceil().max(1.0) as u32, h.ceil().max(1.0) as u32)
    }
}

/// `subject` goes on top, `original` is the untouched photo (for the blurred style) and `backdrop` the
/// picked image (for the image style).
pub fn render(subject: &RgbaImage, original: &RgbaImage, backdrop: Option<&RgbaImage>, s: &Background) -> RgbaImage {
    let (w, h) = s.canvas_size(subject.width(), subject.height());
    let mut canvas = match s.style {
        Style::Color => RgbaImage::from_pixel(w, h, Rgba(s.color)),
        Style::Gradient => gradient(w, h, s),
        Style::Blur => {
            let filled = fill(original, w, h);
            let sigma = (s.blur / 1000.0 * f64::from(w.max(h))) as f32;
            if sigma > 0.0 { imageops::fast_blur(&filled, sigma) } else { filled }
        }
        Style::Image => fill(backdrop.unwrap_or(original), w, h),
    };
    if s.style != Style::Color {
        // Only a colour may be see-through; anything else sits on black, as an opaque canvas does.
        for p in canvas.pixels_mut() {
            let a = u32::from(p[3]);
            *p = Rgba([(u32::from(p[0]) * a / 255) as u8, (u32::from(p[1]) * a / 255) as u8, (u32::from(p[2]) * a / 255) as u8, 255]);
        }
    }

    let (left, top) = ((w - subject.width()) / 2, (h - subject.height()) / 2);
    let radius = s.corner * f64::from(subject.width().min(subject.height()));
    let coverage = |x: u32, y: u32| rounded(x, y, subject.width(), subject.height(), radius);
    if s.shadow {
        let spread = 0.04 * f64::from(subject.width().max(subject.height()));
        let mut mask = image::GrayImage::new(w, h);
        for (x, y, p) in subject.enumerate_pixels() {
            mask.put_pixel(left + x, top + y, image::Luma([(f32::from(p[3]) * coverage(x, y)) as u8]));
        }
        let mask = imageops::fast_blur(&mask, (spread / 2.0).max(0.1) as f32);
        let drop = (spread * 0.4).round() as u32;
        for (x, y, dst) in canvas.enumerate_pixels_mut().filter(|(_, y, _)| *y >= drop) {
            over(dst, [0; 3], f32::from(mask.get_pixel(x, y - drop)[0]) / 255.0 * 0.4);
        }
    }
    for (x, y, p) in subject.enumerate_pixels() {
        over(canvas.get_pixel_mut(left + x, top + y), [p[0], p[1], p[2]], f32::from(p[3]) / 255.0 * coverage(x, y));
    }
    canvas
}

/// Blends a colour onto a pixel that may itself be see-through (straight alpha throughout).
fn over(dst: &mut Rgba<u8>, src: [u8; 3], a: f32) {
    let below = f32::from(dst[3]) / 255.0 * (1.0 - a);
    let alpha = a + below;
    if alpha <= 0.0 {
        return;
    }
    for c in 0..3 {
        dst[c] = ((f32::from(src[c]) * a + f32::from(dst[c]) * below) / alpha).round() as u8;
    }
    dst[3] = (alpha * 255.0).round() as u8;
}

/// How much of pixel (x, y) a rounded rectangle of this size covers, 0…1.
fn rounded(x: u32, y: u32, w: u32, h: u32, radius: f64) -> f32 {
    if radius <= 0.0 {
        return 1.0;
    }
    let (px, py) = (f64::from(x) + 0.5, f64::from(y) + 0.5);
    let dx = (radius - px).max(px - (f64::from(w) - radius)).max(0.0);
    let dy = (radius - py).max(py - (f64::from(h) - radius)).max(0.0);
    (radius - dx.hypot(dy) + 0.5).clamp(0.0, 1.0) as f32
}

fn gradient(w: u32, h: u32, s: &Background) -> RgbaImage {
    let a = s.gradient_angle.to_radians();
    // Image rows run downwards, the angle counts upwards.
    let (dx, dy) = (a.cos(), -a.sin());
    let half = ((dx.abs() * f64::from(w) + dy.abs() * f64::from(h)) / 2.0).max(0.5);
    let (cx, cy) = (f64::from(w) / 2.0, f64::from(h) / 2.0);
    RgbaImage::from_fn(w, h, |x, y| {
        let along = (f64::from(x) + 0.5 - cx) * dx + (f64::from(y) + 0.5 - cy) * dy;
        let t = ((along / half + 1.0) / 2.0).clamp(0.0, 1.0);
        Rgba(std::array::from_fn(|c| (f64::from(s.gradient_start[c]) * (1.0 - t) + f64::from(s.gradient_end[c]) * t).round() as u8))
    })
}

/// Scales `img` to cover the canvas, cropping the overflow around the centre.
fn fill(img: &RgbaImage, w: u32, h: u32) -> RgbaImage {
    DynamicImage::ImageRgba8(img.clone()).resize_to_fill(w, h, imageops::FilterType::Triangle).into_rgba8()
}

/// Gives every image the chosen background; called by the editor window.
pub fn apply(files: &[PathBuf], s: &Background, progress: Progress) -> Result<()> {
    let backdrop = match (&s.style, &s.image) {
        (Style::Image, Some(p)) => Some(load_image(p)?.into_rgba8()),
        _ => None,
    };
    super::each(files, progress, |file, p| {
        let img = load_image(file)?;
        let subject = if s.cutout { remove_background(&img)?.into_rgba8() } else { img.to_rgba8() };
        p(0.3);
        let result = render(&subject, &img.into_rgba8(), backdrop.as_ref(), s);
        let ext = if s.has_transparency() { "png".into() } else { output_ext(file) };
        save_image(&DynamicImage::ImageRgba8(result), &output::path_for(file, &ext, " with background"), settings::current().image_quality)?;
        p(1.0);
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn photo() -> RgbaImage {
        RgbaImage::from_pixel(100, 50, Rgba([10, 20, 200, 255]))
    }

    #[test]
    fn the_canvas_follows_padding_and_ratio() {
        let mut s = Background { padding: 0.1, ..Default::default() };
        assert_eq!(s.canvas_size(100, 50), (120, 70));
        s.ratio = Some(1.0);
        assert_eq!(s.canvas_size(100, 50), (120, 120));
        s.ratio = Some(16.0 / 9.0);
        assert_eq!(s.canvas_size(100, 50), (125, 70));
    }

    #[test]
    fn colour_surrounds_the_photo_and_corners_are_cut() {
        let s = Background { padding: 0.1, color: [255, 0, 0, 255], corner: 0.25, ..Default::default() };
        let out = render(&photo(), &photo(), None, &s);
        assert_eq!(out.get_pixel(2, 2).0, [255, 0, 0, 255]);
        assert_eq!(out.get_pixel(60, 35).0, [10, 20, 200, 255]);
        // The photo starts at (10, 10), but its rounded corner shows the background.
        assert_eq!(out.get_pixel(10, 10).0, [255, 0, 0, 255]);
    }

    #[test]
    fn a_clear_background_stays_clear_and_the_shadow_shows() {
        let s = Background { padding: 0.1, color: [255, 255, 255, 0], ..Default::default() };
        assert!(s.has_transparency());
        assert_eq!(render(&photo(), &photo(), None, &s).get_pixel(1, 1)[3], 0);
        let shadowed = render(&photo(), &photo(), None, &Background { shadow: true, ..s });
        let below = shadowed.get_pixel(60, 61);
        assert!(below[3] > 20 && below[0] == 0, "{below:?}");
    }

    #[test]
    fn gradients_run_along_their_angle() {
        let s = Background { style: Style::Gradient, gradient_start: [0, 0, 0, 255], gradient_end: [255; 4], gradient_angle: 0.0, ..Default::default() };
        let g = gradient(100, 20, &s);
        assert!(g.get_pixel(0, 5)[0] < 5 && g.get_pixel(99, 5)[0] > 250);
        let up = gradient(20, 100, &Background { gradient_angle: 90.0, ..s });
        assert!(up.get_pixel(5, 99)[0] < 5 && up.get_pixel(5, 0)[0] > 250);
    }

    #[test]
    fn apply_writes_a_copy_beside_the_original() {
        let d = tempfile::tempdir().unwrap();
        let src = d.path().join("dot.png");
        photo().save(&src).unwrap();
        for style in [Style::Blur, Style::Image] {
            apply(std::slice::from_ref(&src), &Background { style, padding: 0.1, ..Default::default() }, &|_| {}).unwrap();
        }
        assert_eq!(image::open(d.path().join("dot with background.png")).unwrap().width(), 120);
        assert!(d.path().join("dot with background 2.png").exists());
    }
}
