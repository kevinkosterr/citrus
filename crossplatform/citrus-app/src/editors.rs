//! The Crop, Trim and Add background windows, after `Tools/Editors` on macOS. Each function runs on
//! the job's thread, shows its window, and does the work with what was chosen. They return false when
//! everything was cancelled.

use crate::dialogs::{Dialog, Dialogs, Next, buttons};
use citrus_core::convert::load_image;
use citrus_core::tools::background::{self, Background, RATIOS, Style};
use citrus_core::tools::{image as images, media};
use citrus_core::{FileKind, Result};
use egui::{Color32, Pos2, Rect, Sense, TextureHandle, Vec2, vec2};
use image::{DynamicImage, RgbaImage};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};

type Progress<'a> = &'a (dyn Fn(f64) + Sync);

/// Larger pictures are shown scaled down; a texture has a maximum size.
const SHOWN: u32 = 1600;
/// The background editor renders its preview at most this large.
const PREVIEW: u32 = 900;

pub fn crop(files: &[PathBuf], dialogs: &Dialogs, progress: Progress) -> Result<bool> {
    each(files, FileKind::Image, progress, |file, _| {
        let image = load_image(file)?;
        let (full, small) = ((image.width(), image.height()), shrink(&image, SHOWN));
        drop(image);
        let rect = dialogs.ask(|answer| Crop { image: small, texture: None, full, start: None, selection: Rect::NOTHING, answer });
        rect.map(|rect| images::crop(file, rect)).transpose()
    })
}

pub fn trim(files: &[PathBuf], dialogs: &Dialogs, progress: Progress) -> Result<bool> {
    let kind = files.first().map(|f| FileKind::of(f)).unwrap_or(FileKind::Video);
    each(files, kind, progress, |file, progress| {
        let duration = media::duration(file)?;
        let range = dialogs.ask(|answer| Trim { name: name(file), duration, start: 0.0, end: duration, answer });
        range.map(|(start, end)| media::trim(file, start, end, progress)).transpose()
    })
}

pub fn add_background(files: &[PathBuf], dialogs: &Dialogs, progress: Progress) -> Result<bool> {
    let files: Vec<PathBuf> = files.iter().filter(|f| FileKind::of(f) == FileKind::Image).cloned().collect();
    let Some(first) = files.first() else { return Ok(false) };
    let image = load_image(first)?;
    let (full, small) = ((image.width(), image.height()), shrink(&image, PREVIEW));
    drop(image);
    let chosen = dialogs.ask(|answer| BackgroundEditor::new(name(first), files.len() - 1, full, small, answer));
    let Some(settings) = chosen else { return Ok(false) };
    background::apply(&files, &settings, progress)?;
    Ok(true)
}

/// Runs `edit` on the files of `kind` in turn; cancelling one goes on to the next.
fn each(files: &[PathBuf], kind: FileKind, progress: Progress, edit: impl Fn(&Path, Progress) -> Result<Option<PathBuf>>) -> Result<bool> {
    let files: Vec<&PathBuf> = files.iter().filter(|f| FileKind::of(f) == kind).collect();
    let mut any = false;
    for (i, file) in files.iter().enumerate() {
        let part = |p: f64| progress((i as f64 + p) / files.len() as f64);
        any |= edit(file, &part)?.is_some();
        part(1.0);
    }
    Ok(any)
}

fn name(file: &Path) -> String {
    file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

fn shrink(image: &DynamicImage, side: u32) -> RgbaImage {
    if image.width().max(image.height()) > side { image.thumbnail(side, side).to_rgba8() } else { image.to_rgba8() }
}

fn texture(ctx: &egui::Context, image: &RgbaImage) -> TextureHandle {
    let size = [image.width() as usize, image.height() as usize];
    ctx.load_texture("citrus-editor", egui::ColorImage::from_rgba_unmultiplied(size, image.as_raw()), egui::TextureOptions::LINEAR)
}

/// The largest rectangle with these proportions in `area`, centred, never larger than `size` itself.
fn fit(area: Rect, size: Vec2) -> Rect {
    let scale = (area.width() / size.x).min(area.height() / size.y).min(1.0);
    Rect::from_center_size(area.center(), size * scale)
}

const WHOLE: Rect = Rect { min: Pos2::ZERO, max: Pos2 { x: 1.0, y: 1.0 } };

struct Crop {
    image: RgbaImage,
    texture: Option<TextureHandle>,
    /// The file's own size, which the answer is in.
    full: (u32, u32),
    start: Option<Pos2>,
    /// As fractions of the picture, so it survives resizing the window.
    selection: Rect,
    answer: Sender<(u32, u32, u32, u32)>,
}

impl Crop {
    fn pixels(&self) -> Option<(u32, u32, u32, u32)> {
        let (w, h) = (self.full.0 as f32, self.full.1 as f32);
        if !self.selection.is_positive() {
            return None;
        }
        let (x, y) = ((self.selection.min.x * w).floor() as u32, (self.selection.min.y * h).floor() as u32);
        let (right, bottom) = (((self.selection.max.x * w).ceil() as u32).min(self.full.0), ((self.selection.max.y * h).ceil() as u32).min(self.full.1));
        (right > x && bottom > y).then(|| (x, y, right - x, bottom - y))
    }
}

impl Dialog for Crop {
    fn title(&self) -> String {
        "Crop".into()
    }
    fn size(&self) -> Vec2 {
        vec2(720.0, 560.0)
    }
    fn resizable(&self) -> bool {
        true
    }

    fn ui(&mut self, ui: &mut egui::Ui) -> Next {
        let texture = self.texture.get_or_insert_with(|| texture(ui.ctx(), &self.image)).id();
        ui.vertical_centered(|ui| ui.strong("Drag to select the area to keep"));
        ui.add_space(6.0);
        let (area, response) = ui.allocate_exact_size(vec2(ui.available_width(), (ui.available_height() - 40.0).max(80.0)), Sense::drag());
        let shown = fit(area, vec2(self.full.0 as f32, self.full.1 as f32));
        let fraction = |p: Pos2| {
            let p = shown.clamp(p);
            egui::pos2((p.x - shown.min.x) / shown.width(), (p.y - shown.min.y) / shown.height())
        };
        if response.drag_started() {
            self.start = ui.input(|i| i.pointer.press_origin()).map(fraction);
        }
        if let (Some(start), Some(now)) = (self.start, response.interact_pointer_pos())
            && response.dragged()
        {
            self.selection = Rect::from_two_pos(start, fraction(now));
        }
        let painter = ui.painter();
        painter.image(texture, shown, WHOLE, Color32::WHITE);
        let kept = Rect::from_min_max(shown.lerp_inside(self.selection.min.to_vec2()), shown.lerp_inside(self.selection.max.to_vec2()));
        let selected = self.selection.is_positive() && kept.width() >= 2.0 && kept.height() >= 2.0;
        if selected {
            let dim = Color32::from_black_alpha(115);
            for part in [
                Rect::from_min_max(shown.min, egui::pos2(shown.max.x, kept.min.y)),
                Rect::from_min_max(egui::pos2(shown.min.x, kept.max.y), shown.max),
                Rect::from_min_max(egui::pos2(shown.min.x, kept.min.y), egui::pos2(kept.min.x, kept.max.y)),
                Rect::from_min_max(egui::pos2(kept.max.x, kept.min.y), egui::pos2(shown.max.x, kept.max.y)),
            ] {
                painter.rect_filled(part, 0.0, dim);
            }
            painter.rect_stroke(kept, 0.0, egui::Stroke::new(1.5, Color32::WHITE), egui::StrokeKind::Middle);
        }
        ui.add_space(8.0);
        let pixels = self.pixels().filter(|_| selected);
        let (w, h) = pixels.map_or(self.full, |(_, _, w, h)| (w, h));
        let choice = ui
            .horizontal(|ui| {
                ui.weak(format!("{w} × {h}"));
                buttons(ui, "Crop", selected)
            })
            .inner;
        match (choice, pixels) {
            (Some(true), Some(pixels)) => {
                let _ = self.answer.send(pixels);
                Next::Close
            }
            (Some(false), _) => Next::Close,
            _ => Next::Stay,
        }
    }
}

struct Trim {
    name: String,
    duration: f64,
    start: f64,
    end: f64,
    answer: Sender<(f64, f64)>,
}

fn time(t: f64) -> String {
    format!("{}:{:02}.{}", t as u64 / 60, t as u64 % 60, (t.fract() * 10.0) as u64)
}

impl Dialog for Trim {
    fn title(&self) -> String {
        "Trim".into()
    }
    fn size(&self) -> Vec2 {
        vec2(380.0, 210.0)
    }

    fn ui(&mut self, ui: &mut egui::Ui) -> Next {
        ui.add(egui::Label::new(egui::RichText::new(&self.name).strong()).truncate());
        ui.spacing_mut().slider_width = ui.available_width();
        ui.add_space(6.0);
        let mut slider = |label: &str, value: &mut f64| {
            ui.horizontal(|ui| {
                ui.label(label);
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| ui.monospace(time(*value)));
            });
            ui.add(egui::Slider::new(value, 0.0..=self.duration).show_value(false)).changed()
        };
        if slider("Start", &mut self.start) {
            self.end = self.end.max(self.start);
        }
        if slider("End", &mut self.end) {
            self.start = self.start.min(self.end);
        }
        ui.weak(format!("Keeps {} of {}", time(self.end - self.start), time(self.duration)));
        ui.add_space(8.0);
        match buttons(ui, "Trim", self.end - self.start >= 0.1) {
            Some(true) => {
                let _ = self.answer.send((self.start, self.end));
                Next::Close
            }
            Some(false) => Next::Close,
            None => Next::Stay,
        }
    }
}

const SWATCHES: [(&str, [u8; 4]); 8] = [
    ("White", [255, 255, 255, 255]),
    ("Black", [18, 18, 20, 255]),
    ("Grey", [237, 237, 240, 255]),
    ("Cream", [250, 242, 224, 255]),
    ("Sky", [204, 227, 250, 255]),
    ("Mint", [209, 242, 222, 255]),
    ("Citrus", [244, 41, 55, 255]),
    ("Clear", [255, 255, 255, 0]),
];

struct Rendered {
    image: std::result::Result<RgbaImage, String>,
    /// The cutout and the backdrop, kept for the next render.
    cutout: Option<RgbaImage>,
    backdrop: Option<(PathBuf, RgbaImage)>,
}

struct BackgroundEditor {
    name: String,
    /// How many more photos get the same background.
    others: usize,
    full: (u32, u32),
    small: RgbaImage,
    cutout: Option<RgbaImage>,
    backdrop: Option<(PathBuf, RgbaImage)>,
    settings: Background,
    /// What the preview shows, or is being rendered to show.
    asked: Option<Background>,
    rendering: Option<Receiver<Rendered>>,
    preview: Option<TextureHandle>,
    error: Option<String>,
    answer: Sender<Background>,
}

impl BackgroundEditor {
    fn new(name: String, others: usize, full: (u32, u32), small: RgbaImage, answer: Sender<Background>) -> BackgroundEditor {
        BackgroundEditor {
            name,
            others,
            full,
            small,
            cutout: None,
            backdrop: None,
            settings: Background::default(),
            asked: None,
            rendering: None,
            preview: None,
            error: None,
            answer,
        }
    }

    /// Takes in a finished preview and starts the next one if the settings moved on since. One at a
    /// time, so dragging a slider does not queue them up.
    fn update_preview(&mut self, ctx: &egui::Context) {
        if let Some(rendered) = self.rendering.as_ref().and_then(|r| r.try_recv().ok()) {
            self.rendering = None;
            (self.cutout, self.backdrop) = (rendered.cutout, rendered.backdrop);
            match rendered.image {
                Ok(image) => {
                    self.preview = Some(texture(ctx, &image));
                    self.error = None;
                }
                Err(e) => {
                    self.error = Some(e);
                    // Nothing to lift off: go back to the whole photo, and keep saying why.
                    if self.settings.cutout {
                        self.settings.cutout = false;
                        self.asked = Some(self.settings.clone());
                    }
                }
            }
        }
        if self.rendering.is_some() || self.asked.as_ref() == Some(&self.settings) {
            return;
        }
        self.asked = Some(self.settings.clone());
        let (small, settings, ctx) = (self.small.clone(), self.settings.clone(), ctx.clone());
        let (mut cutout, mut backdrop) = (self.cutout.take(), self.backdrop.take());
        let (done, rendering) = channel();
        self.rendering = Some(rendering);
        let viewport = ctx.viewport_id();
        std::thread::spawn(move || {
            let image = render_preview(&small, &settings, &mut cutout, &mut backdrop).map_err(|e| e.to_string());
            let _ = done.send(Rendered { image, cutout, backdrop });
            ctx.request_repaint_of(viewport);
        });
    }

    fn controls(&mut self, ui: &mut egui::Ui) {
        let s = &mut self.settings;
        let slider = |ui: &mut egui::Ui, label: &str, value: &mut f64, range: std::ops::RangeInclusive<f64>, step: f64| {
            ui.label(label);
            ui.add(egui::Slider::new(value, range).step_by(step).show_value(false));
            ui.end_row();
        };
        let color = |ui: &mut egui::Ui, label: &str, value: &mut [u8; 4]| {
            ui.label(label);
            ui.color_edit_button_srgba_unmultiplied(value);
            ui.end_row();
        };
        ui.spacing_mut().slider_width = 170.0;
        let grid = |id: &str| egui::Grid::new(id.to_string()).num_columns(2).min_col_width(70.0).spacing([12.0, 8.0]);
        ui.strong("Background");
        grid("style").show(ui, |ui| {
            ui.label("Style");
            let now = Style::ALL.iter().find(|(style, _)| *style == s.style).map_or("", |(_, name)| name);
            egui::ComboBox::from_id_salt("style").selected_text(now).show_ui(ui, |ui| {
                for (style, name) in Style::ALL {
                    ui.selectable_value(&mut s.style, style, name);
                }
            });
            ui.end_row();
            match s.style {
                Style::Color => {
                    color(ui, "Colour", &mut s.color);
                    ui.label("");
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 4.0;
                        for (name, rgba) in SWATCHES {
                            if swatch(ui, rgba, s.color == rgba).on_hover_text(name).clicked() {
                                s.color = rgba;
                            }
                        }
                    });
                    ui.end_row();
                }
                Style::Gradient => {
                    color(ui, "From", &mut s.gradient_start);
                    color(ui, "To", &mut s.gradient_end);
                    slider(ui, "Angle", &mut s.gradient_angle, 0.0..=360.0, 15.0);
                }
                Style::Blur => slider(ui, "Blur", &mut s.blur, 0.0..=100.0, 0.0),
                Style::Image => {
                    ui.label("Image");
                    ui.horizontal(|ui| {
                        if ui.button("Choose…").clicked()
                            && let Some(file) = rfd::FileDialog::new().set_title("Choose the image to put behind the photo").pick_file()
                        {
                            s.image = Some(file);
                        }
                        ui.weak(s.image.as_deref().map_or("None".into(), |f| crate::wheel::truncate_middle(&name(f), 18)));
                    });
                    ui.end_row();
                }
            }
        });
        ui.add_space(10.0);
        ui.strong("Layout");
        grid("layout").show(ui, |ui| {
            ui.label("Canvas");
            let now = RATIOS.iter().find(|(_, ratio)| *ratio == s.ratio).map_or("", |(name, _)| name);
            egui::ComboBox::from_id_salt("ratio").selected_text(now).show_ui(ui, |ui| {
                for (name, ratio) in RATIOS {
                    ui.selectable_value(&mut s.ratio, ratio, name);
                }
            });
            ui.end_row();
            slider(ui, "Padding", &mut s.padding, 0.0..=0.5, 0.0);
            slider(ui, "Corners", &mut s.corner, 0.0..=0.25, 0.0);
        });
        ui.checkbox(&mut s.shadow, "Drop shadow");
        ui.add_space(10.0);
        ui.strong("Subject");
        ui.checkbox(&mut s.cutout, "Cut out the subject first");
        ui.small("Lifts people, pets and objects off the photo's own background before placing them on the new one.");
        if let Some(e) = &self.error {
            ui.colored_label(ui.visuals().warn_fg_color, e);
        }
    }
}

fn render_preview(small: &RgbaImage, settings: &Background, cutout: &mut Option<RgbaImage>, backdrop: &mut Option<(PathBuf, RgbaImage)>) -> Result<RgbaImage> {
    if settings.cutout && cutout.is_none() {
        *cutout = Some(images::remove_background(&DynamicImage::ImageRgba8(small.clone()))?.to_rgba8());
    }
    if let Some(file) = settings.image.as_ref().filter(|_| settings.style == Style::Image)
        && backdrop.as_ref().is_none_or(|(loaded, _)| loaded != file)
    {
        *backdrop = Some((file.clone(), shrink(&load_image(file)?, PREVIEW)));
    }
    let subject = cutout.as_ref().filter(|_| settings.cutout).unwrap_or(small);
    let behind = (settings.style == Style::Image).then(|| backdrop.as_ref().map_or(small, |(_, image)| image));
    Ok(background::render(subject, small, behind, settings))
}

fn swatch(ui: &mut egui::Ui, [r, g, b, a]: [u8; 4], chosen: bool) -> egui::Response {
    let (rect, response) = ui.allocate_exact_size(Vec2::splat(20.0), Sense::click());
    let painter = ui.painter();
    painter.circle(rect.center(), 9.5, Color32::from_rgba_unmultiplied(r, g, b, a), egui::Stroke::new(1.0, ui.visuals().text_color().gamma_multiply(0.3)));
    let light = a < 255 || 0.2126 * f32::from(r) + 0.7152 * f32::from(g) + 0.0722 * f32::from(b) > 153.0;
    if a == 0 {
        // The usual sign for "none": a line through it.
        let d = Vec2::angled(-std::f32::consts::FRAC_PI_4) * 9.0;
        painter.line_segment([rect.center() - d, rect.center() + d], egui::Stroke::new(1.5, Color32::from_rgb(0xF4, 0x29, 0x37)));
    }
    if chosen {
        let ink = if light && !(a == 0 && ui.visuals().dark_mode) { Color32::BLACK } else { Color32::WHITE };
        painter.text(rect.center(), egui::Align2::CENTER_CENTER, egui_phosphor::regular::CHECK, egui::FontId::proportional(12.0), ink);
    }
    response
}

/// Grey-and-white squares, the usual way to show transparency.
fn checkerboard(ui: &egui::Ui, rect: Rect) {
    const SIDE: f32 = 10.0;
    let painter = ui.painter().with_clip_rect(rect);
    painter.rect_filled(rect, 8.0, ui.visuals().extreme_bg_color);
    let ink = ui.visuals().text_color().gamma_multiply(0.08);
    for y in 0..(rect.height() / SIDE).ceil() as u32 {
        for x in (y % 2..(rect.width() / SIDE).ceil() as u32).step_by(2) {
            painter.rect_filled(Rect::from_min_size(rect.min + vec2(x as f32, y as f32) * SIDE, Vec2::splat(SIDE)), 0.0, ink);
        }
    }
}

impl Dialog for BackgroundEditor {
    fn title(&self) -> String {
        "Add background".into()
    }
    fn size(&self) -> Vec2 {
        vec2(860.0, 560.0)
    }
    fn resizable(&self) -> bool {
        true
    }

    fn ui(&mut self, ui: &mut egui::Ui) -> Next {
        self.update_preview(ui.ctx());
        let whole = ui.available_rect_before_wrap();
        let split = whole.right() - 290.0;
        let left = Rect::from_min_max(whole.min, egui::pos2(split - 12.0, whole.bottom()));
        let board = Rect::from_min_max(left.min, left.max - vec2(0.0, 28.0));
        checkerboard(ui, board);
        if let Some(preview) = &self.preview {
            // Unlike a crop, a small photo may be shown enlarged.
            let area = board.shrink(18.0);
            let size = preview.size_vec2();
            let scale = (area.width() / size.x).min(area.height() / size.y).max(0.0);
            ui.painter().image(preview.id(), Rect::from_center_size(area.center(), size * scale), WHOLE, Color32::WHITE);
        }
        let caption = Rect::from_min_max(egui::pos2(left.min.x, board.max.y + 8.0), left.max);
        ui.scope_builder(egui::UiBuilder::new().max_rect(caption), |ui| {
            ui.horizontal(|ui| {
                ui.label(crate::wheel::truncate_middle(&self.name, 40));
                if self.others > 0 {
                    ui.weak(format!("and {} more", self.others));
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if self.rendering.is_some() {
                        ui.spinner();
                    }
                    let (w, h) = self.settings.canvas_size(self.full.0, self.full.1);
                    ui.weak(format!("{w} × {h}"));
                });
            });
        });
        let footer = whole.bottom() - 30.0;
        let mut next = Next::Stay;
        ui.scope_builder(egui::UiBuilder::new().max_rect(Rect::from_min_max(egui::pos2(split, whole.top()), egui::pos2(whole.right(), footer - 8.0))), |ui| {
            egui::ScrollArea::vertical().show(ui, |ui| {
                ui.set_width(ui.available_width());
                self.controls(ui);
            });
        });
        ui.scope_builder(egui::UiBuilder::new().max_rect(Rect::from_min_max(egui::pos2(split, footer), whole.max)), |ui| {
            ui.horizontal(|ui| {
                if ui.button("Reset").clicked() {
                    self.settings = Background::default();
                }
                let confirm = if self.others > 0 { format!("Apply to {}", self.others + 1) } else { "Apply".into() };
                match buttons(ui, &confirm, self.preview.is_some()) {
                    Some(true) => {
                        let _ = self.answer.send(self.settings.clone());
                        next = Next::Close;
                    }
                    Some(false) => next = Next::Close,
                    None => {}
                }
            });
        });
        next
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_selection_maps_to_the_files_own_pixels() {
        let (answer, _rx) = channel();
        let mut crop = Crop { image: RgbaImage::new(4, 4), texture: None, full: (4000, 2000), start: None, selection: Rect::NOTHING, answer };
        assert_eq!(crop.pixels(), None);
        crop.selection = Rect::from_min_max(egui::pos2(0.25, 0.5), egui::pos2(1.0, 1.0));
        assert_eq!(crop.pixels(), Some((1000, 1000, 3000, 1000)));
        assert_eq!(fit(Rect::from_min_size(Pos2::ZERO, vec2(100.0, 100.0)), vec2(200.0, 100.0)), Rect::from_min_size(egui::pos2(0.0, 25.0), vec2(100.0, 50.0)));
    }

    #[test]
    fn times_read_like_a_clock() {
        assert_eq!(time(0.0), "0:00.0");
        assert_eq!(time(75.25), "1:15.2");
    }

    /// Every editor lays out without a window, and the background preview catches up with its settings.
    #[test]
    fn the_editors_draw() {
        let ctx = egui::Context::default();
        let mut fonts = egui::FontDefinitions::default();
        egui_phosphor::add_to_fonts(&mut fonts, egui_phosphor::Variant::Regular);
        ctx.set_fonts(fonts);
        let input = || egui::RawInput { screen_rect: Some(Rect::from_min_size(Pos2::ZERO, vec2(860.0, 560.0))), ..Default::default() };
        let (answer, _rx) = channel();
        let mut editor = BackgroundEditor::new("a.png".into(), 2, (40, 20), RgbaImage::new(40, 20), answer);
        for style in Style::ALL {
            editor.settings.style = style.0;
            while editor.asked.as_ref() != Some(&editor.settings) || editor.rendering.is_some() {
                ctx.run_ui(input(), |ui| assert_eq!(editor.ui(ui), Next::Stay)).textures_delta.clear();
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            assert!(editor.preview.is_some() && editor.error.is_none(), "{}", style.1);
        }
        let (answer, _rx) = channel();
        let mut trim = Trim { name: "a.mp4".into(), duration: 3.0, start: 0.0, end: 3.0, answer };
        ctx.run_ui(input(), |ui| assert_eq!(trim.ui(ui), Next::Stay)).textures_delta.clear();
    }
}
