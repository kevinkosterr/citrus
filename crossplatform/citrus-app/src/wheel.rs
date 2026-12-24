//! The radial wheel: geometry, hit testing and drawing. Proportions and colours follow
//! `RadialWheelView` on macOS.

use crate::icons;
use egui::{Color32, FontId, Pos2, Shape, Stroke, Vec2};
use std::f32::consts::{PI, TAU};

pub const OUTER: f32 = 190.0;
pub const INNER: f32 = 70.0;
/// The window is the wheel plus room for its shadow.
pub const SIZE: f32 = OUTER * 2.0 + 24.0;

/// #F42937, the citrus red the highlight is a wash of.
const CITRUS: Color32 = Color32::from_rgb(0xF4, 0x29, 0x37);

/// A slice as the wheel shows it.
#[derive(Clone, Debug, PartialEq)]
pub struct Slice {
    pub id: String,
    pub title: String,
    pub subtitle: Option<String>,
    pub symbol: String,
    pub disabled: bool,
}

/// The slice under `p` (relative to the centre), or `None` over the hub and outside the ring.
/// Slice 0 is centred at the top, the rest follow clockwise.
pub fn hit(p: Vec2, n: usize) -> Option<usize> {
    if n == 0 {
        return None;
    }
    let d = p.length();
    if !(INNER..=OUTER + 24.0).contains(&d) {
        return None;
    }
    let step = TAU / n as f32;
    // 0 at the top, growing clockwise (screen y points down).
    let a = (p.y.atan2(p.x) + PI / 2.0 + step / 2.0).rem_euclid(TAU);
    Some(((a / step) as usize).min(n - 1))
}

pub fn highlight(dark: bool) -> Color32 {
    CITRUS.gamma_multiply(if dark { 0.12 } else { 0.07 })
}

/// Text on the highlight: citrus deepened over light glass, paled over dark glass.
pub fn on_accent(dark: bool) -> Color32 {
    if dark { lerp(CITRUS, Color32::WHITE, 0.75) } else { lerp(CITRUS, Color32::BLACK, 0.55) }
}

fn lerp(a: Color32, b: Color32, t: f32) -> Color32 {
    let m = |x: u8, y: u8| (x as f32 + (y as f32 - x as f32) * t).round() as u8;
    Color32::from_rgb(m(a.r(), b.r()), m(a.g(), b.g()), m(a.b(), b.b()))
}

fn ring_segment(c: Pos2, r0: f32, r1: f32, a0: f32, a1: f32) -> Vec<Pos2> {
    let steps = (((a1 - a0) / TAU) * 96.0).ceil().max(4.0) as usize;
    let at = |r: f32, a: f32| c + Vec2::new(a.cos(), a.sin()) * r;
    let mut pts: Vec<Pos2> = (0..=steps).map(|i| at(r1, a0 + (a1 - a0) * i as f32 / steps as f32)).collect();
    pts.extend((0..=steps).rev().map(|i| at(r0, a0 + (a1 - a0) * i as f32 / steps as f32)));
    pts
}

/// How far the opening animation has got, from the seconds since the wheel appeared. Follows the
/// spring on macOS: the disc grows from 40% with a small overshoot while untwisting the logo's 12°
/// tilt, then the labels fade in one after another, clockwise from the top.
#[derive(Clone, Copy, Debug)]
pub struct Reveal {
    pub elapsed: f32,
}

impl Reveal {
    pub const DONE: Reveal = Reveal { elapsed: f32::INFINITY };
    const GROW: f32 = 0.38;
    const FADE: f32 = 0.15;
    const LABEL: f32 = 0.25;

    fn grown(self) -> f32 {
        ease_out_back((self.elapsed / Self::GROW).clamp(0.0, 1.0))
    }

    pub fn scale(self) -> f32 {
        0.4 + 0.6 * self.grown()
    }

    /// Added to every slice angle, in radians; negative is counterclockwise.
    pub fn spin(self) -> f32 {
        -12f32.to_radians() * (1.0 - self.grown())
    }

    /// Until the last of `n` labels has faded in.
    pub fn length(n: usize) -> std::time::Duration {
        std::time::Duration::from_secs_f32((Self::label_start(n) + Self::LABEL).max(Self::GROW))
    }

    pub fn opacity(self) -> f32 {
        (self.elapsed / Self::FADE).clamp(0.0, 1.0)
    }

    fn label_start(i: usize) -> f32 {
        0.07 + i as f32 * 0.025
    }

    pub fn label(self, i: usize) -> f32 {
        let t = ((self.elapsed - Self::label_start(i)) / Self::LABEL).clamp(0.0, 1.0);
        1.0 - (1.0 - t).powi(3)
    }
}

/// Overshoots by about 4% before settling (a gentler `easeOutBack`).
fn ease_out_back(t: f32) -> f32 {
    const C1: f32 = 1.0;
    const C3: f32 = C1 + 1.0;
    1.0 + C3 * (t - 1.0).powi(3) + C1 * (t - 1.0).powi(2)
}

pub struct Hub<'a> {
    pub kind: &'a str,
    pub title: &'a str,
    pub file_label: String,
    pub hint: Option<&'a str>,
}

/// Paints the wheel centred on `c`. The caller scales the layer by `reveal.scale()`.
pub fn paint(painter: &egui::Painter, c: Pos2, slices: &[Slice], highlighted: Option<usize>, hub: &Hub, dark: bool, reveal: Reveal) {
    let mut painter = painter.clone();
    painter.multiply_opacity(reveal.opacity());
    let painter = &painter;
    let glass = if dark { Color32::from_rgba_unmultiplied(28, 28, 32, 235) } else { Color32::from_rgba_unmultiplied(246, 246, 248, 240) };
    let primary = if dark { Color32::from_gray(235) } else { Color32::from_gray(25) };
    let secondary = primary.gamma_multiply(0.35);
    let hairline = Stroke::new(1.0, primary.gamma_multiply(0.08));

    // Soft shadow, then the disc.
    for (i, a) in [(10.0, 10u8), (6.0, 16), (3.0, 22)] {
        painter.circle_filled(c + Vec2::new(0.0, 3.0), OUTER + i, Color32::from_black_alpha(a));
    }
    painter.circle(c, OUTER, glass, hairline);

    let n = slices.len().max(1);
    let step = TAU / n as f32;
    for (i, s) in slices.iter().enumerate() {
        let a0 = -PI / 2.0 - step / 2.0 + i as f32 * step + reveal.spin();
        let a1 = a0 + step;
        let on = highlighted == Some(i);
        let pts = ring_segment(c, INNER, OUTER - 2.0, a0, a1);
        if on {
            painter.add(Shape::convex_polygon(pts.clone(), highlight(dark).gamma_multiply(if s.disabled { 0.5 } else { 1.0 }), Stroke::NONE));
        }
        painter.add(Shape::closed_line(pts, hairline));

        let mid = a0 + step / 2.0;
        let pos = c + Vec2::new(mid.cos(), mid.sin()) * ((INNER + OUTER) / 2.0);
        let color = if on {
            on_accent(dark)
        } else if s.disabled {
            secondary
        } else {
            primary
        }
        .gamma_multiply(reveal.label(i));
        let has_sub = s.subtitle.is_some();
        let top = pos.y - if has_sub { 20.0 } else { 14.0 };
        painter.text(Pos2::new(pos.x, top), egui::Align2::CENTER_TOP, icons::icon(&s.symbol), FontId::proportional(22.0), color);
        painter.text(Pos2::new(pos.x, top + 26.0), egui::Align2::CENTER_TOP, &s.title, FontId::proportional(12.5), color);
        if let Some(sub) = &s.subtitle {
            painter.text(Pos2::new(pos.x, top + 42.0), egui::Align2::CENTER_TOP, sub, FontId::proportional(9.5), color.gamma_multiply(0.7));
        }
    }

    // Hub: the file, then the wheel's name, then a hint.
    let ink = on_accent(dark);
    painter.circle_filled(c, INNER - 4.0, highlight(dark).gamma_multiply(1.6));
    painter.text(c + Vec2::new(0.0, -26.0), egui::Align2::CENTER_CENTER, egui_phosphor::regular::FILE, FontId::proportional(30.0), ink);
    painter.text(c + Vec2::new(0.0, 0.0), egui::Align2::CENTER_CENTER, truncate_middle(&hub.file_label, 18), FontId::proportional(10.5), ink);
    let title = format!("{} {}", icons::wheel(hub.kind), spaced(&hub.title.to_uppercase()));
    painter.text(c + Vec2::new(0.0, 16.0), egui::Align2::CENTER_CENTER, title, FontId::proportional(9.5), ink.gamma_multiply(0.85));
    if let Some(h) = hub.hint {
        painter.text(c + Vec2::new(0.0, 31.0), egui::Align2::CENTER_CENTER, h, FontId::proportional(8.5), ink.gamma_multiply(0.7));
    }
}

/// `paint` on a layer of its own, scaled around the centre as the wheel grows.
pub fn paint_growing(painter: &egui::Painter, c: Pos2, slices: &[Slice], highlighted: Option<usize>, hub: &Hub, dark: bool, reveal: Reveal) {
    use egui::emath::TSTransform;
    let layer = egui::LayerId::new(egui::Order::Middle, egui::Id::new("citrus-wheel"));
    let around = c.to_vec2();
    let grow = TSTransform::from_translation(around) * TSTransform::from_scaling(reveal.scale()) * TSTransform::from_translation(-around);
    painter.ctx().set_transform_layer(layer, grow);
    paint(&painter.clone().with_layer_id(layer), c, slices, highlighted, hub, dark, reveal);
}

/// The drop bubble, for desktops where a drag cannot open the wheel by itself.
pub fn paint_bubble(painter: &egui::Painter, c: Pos2, dark: bool) {
    painter.circle(c, 28.0, highlight(dark).gamma_multiply(4.0), egui::Stroke::new(1.0, on_accent(dark).gamma_multiply(0.3)));
    painter.text(c, egui::Align2::CENTER_CENTER, egui_phosphor::regular::ORANGE_SLICE, egui::FontId::proportional(28.0), on_accent(dark));
}

/// Letter-spaced caps, like the hub label on macOS.
fn spaced(s: &str) -> String {
    s.chars().map(|c| c.to_string()).collect::<Vec<_>>().join("\u{2009}")
}

pub fn truncate_middle(s: &str, max: usize) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() <= max {
        return s.to_string();
    }
    let keep = (max - 1) / 2;
    format!("{}…{}", chars[..keep].iter().collect::<String>(), chars[chars.len() - (max - 1 - keep)..].iter().collect::<String>())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slices_start_at_the_top_and_go_clockwise() {
        let r = (INNER + OUTER) / 2.0;
        assert_eq!(hit(Vec2::new(0.0, -r), 4), Some(0));
        assert_eq!(hit(Vec2::new(r, 0.0), 4), Some(1));
        assert_eq!(hit(Vec2::new(0.0, r), 4), Some(2));
        assert_eq!(hit(Vec2::new(-r, 0.0), 4), Some(3));
        // Just left of the top still belongs to slice 0 (it is centred there).
        assert_eq!(hit(Vec2::new(-10.0, -r), 4), Some(0));
    }

    #[test]
    fn hub_and_outside_hit_nothing() {
        assert_eq!(hit(Vec2::new(0.0, 10.0), 6), None);
        assert_eq!(hit(Vec2::new(0.0, OUTER + 40.0), 6), None);
        assert_eq!(hit(Vec2::new(0.0, -100.0), 0), None);
    }

    #[test]
    fn reveal_grows_to_full_size_and_settles() {
        let start = Reveal { elapsed: 0.0 };
        assert!((start.scale() - 0.4).abs() < 1e-4);
        assert_eq!(start.opacity(), 0.0);
        assert_eq!(start.label(0), 0.0);
        let peak = (1..40).map(|i| Reveal { elapsed: i as f32 * 0.01 }.scale()).fold(0.0, f32::max);
        assert!(peak > 1.0 && peak < 1.05, "overshoot {peak}");
        assert!((Reveal { elapsed: 0.5 }.scale() - 1.0).abs() < 1e-4);
        assert!(Reveal { elapsed: 0.5 }.spin().abs() < 1e-4);
        assert!(Reveal { elapsed: 0.3 }.label(7) < 1.0);
        assert_eq!(Reveal { elapsed: 0.6 }.label(7), 1.0);
        assert_eq!(Reveal::DONE.label(7), 1.0);
    }

    #[test]
    fn truncates_long_names_in_the_middle() {
        assert_eq!(truncate_middle("holiday-photo-2026-final.heic", 12), "holid…l.heic");
        assert_eq!(truncate_middle("a.png", 12), "a.png");
    }
}
