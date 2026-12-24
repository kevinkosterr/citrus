//! A small CPU renderer for egui's output. The overlay is a bare Wayland surface with no GPU context,
//! and all it ever shows is one wheel, so the tessellated triangles are filled straight into a pixel
//! buffer: vertex colour times texture, blended as premultiplied alpha, which is what egui hands out.

use egui::epaint::{ClippedPrimitive, ImageData, Primitive, Vertex};
use egui::{Color32, TextureId, TexturesDelta};
use std::collections::HashMap;
use std::time::Duration;

/// Premultiplied RGBA, row by row.
pub struct Canvas {
    pub width: usize,
    pub height: usize,
    pub pixels: Vec<[u8; 4]>,
}

impl Canvas {
    pub fn new(width: usize, height: usize) -> Canvas {
        Canvas { width, height, pixels: vec![[0; 4]; width * height] }
    }

    pub fn pixel(&self, x: usize, y: usize) -> [u8; 4] {
        self.pixels[y * self.width + x]
    }

    /// The pixels as `wl_shm`'s ARGB8888 wants them: B, G, R, A in memory.
    pub fn write_argb8888(&self, out: &mut [u8]) {
        for (px, out) in self.pixels.iter().zip(out.as_chunks_mut::<4>().0) {
            *out = [px[2], px[1], px[0], px[3]];
        }
    }
}

struct Texture {
    size: [usize; 2],
    pixels: Vec<Color32>,
}

/// The textures egui has handed out so far (in practice: the font atlas).
#[derive(Default)]
pub struct Textures(HashMap<TextureId, Texture>);

impl Textures {
    pub fn update(&mut self, delta: &TexturesDelta) {
        for (id, deltas) in &delta.set {
            for delta in deltas {
                let ImageData::Color(image) = &delta.image;
                match delta.pos {
                    None => {
                        self.0.insert(*id, Texture { size: image.size, pixels: image.pixels.clone() });
                    }
                    Some([left, top]) => {
                        let Some(texture) = self.0.get_mut(id) else { continue };
                        for row in 0..image.size[1] {
                            let (y, w) = (top + row, image.size[0]);
                            if y >= texture.size[1] || left + w > texture.size[0] {
                                break;
                            }
                            texture.pixels[y * texture.size[0] + left..][..w].copy_from_slice(&image.pixels[row * w..][..w]);
                        }
                    }
                }
            }
        }
        for id in &delta.free {
            self.0.remove(id);
        }
    }

    /// Nearest texel; the atlas is drawn 1:1, so nothing is gained by filtering.
    fn sample(&self, id: TextureId, u: f32, v: f32) -> [f32; 4] {
        let Some(texture) = self.0.get(&id) else { return [255.0; 4] };
        let x = ((u * texture.size[0] as f32) as usize).min(texture.size[0].saturating_sub(1));
        let y = ((v * texture.size[1] as f32) as usize).min(texture.size[1].saturating_sub(1));
        texture.pixels.get(y * texture.size[0] + x).map_or([255.0; 4], |c| c.to_array().map(f32::from))
    }
}

/// Fills `canvas` with what egui tessellated, positions being in points.
pub fn paint(canvas: &mut Canvas, textures: &Textures, primitives: &[ClippedPrimitive], pixels_per_point: f32) {
    for clipped in primitives {
        let Primitive::Mesh(mesh) = &clipped.primitive else { continue };
        let clip = clipped.clip_rect;
        let x0 = ((clip.min.x * pixels_per_point).floor().max(0.0)) as usize;
        let y0 = ((clip.min.y * pixels_per_point).floor().max(0.0)) as usize;
        let x1 = ((clip.max.x * pixels_per_point).ceil().max(0.0) as usize).min(canvas.width);
        let y1 = ((clip.max.y * pixels_per_point).ceil().max(0.0) as usize).min(canvas.height);
        for triangle in mesh.indices.as_chunks::<3>().0 {
            let corner = |i: usize| mesh.vertices.get(triangle[i] as usize).copied();
            let (Some(a), Some(b), Some(c)) = (corner(0), corner(1), corner(2)) else { continue };
            fill(canvas, textures, mesh.texture_id, [a, b, c], pixels_per_point, (x0, y0, x1, y1));
        }
    }
}

fn fill(canvas: &mut Canvas, textures: &Textures, texture: TextureId, tri: [Vertex; 3], scale: f32, (x0, y0, x1, y1): (usize, usize, usize, usize)) {
    let p = tri.map(|v| (v.pos.x * scale, v.pos.y * scale));
    let edge = |a: (f32, f32), b: (f32, f32), q: (f32, f32)| (b.0 - a.0) * (q.1 - a.1) - (b.1 - a.1) * (q.0 - a.0);
    let area = edge(p[0], p[1], p[2]);
    if area == 0.0 || !area.is_finite() {
        return;
    }
    let min_x = (p.iter().map(|q| q.0).fold(f32::INFINITY, f32::min).floor().max(x0 as f32)) as usize;
    let min_y = (p.iter().map(|q| q.1).fold(f32::INFINITY, f32::min).floor().max(y0 as f32)) as usize;
    let max_x = (p.iter().map(|q| q.0).fold(f32::NEG_INFINITY, f32::max).ceil().max(0.0) as usize).min(x1);
    let max_y = (p.iter().map(|q| q.1).fold(f32::NEG_INFINITY, f32::max).ceil().max(0.0) as usize).min(y1);
    let colors = tri.map(|v| v.color.to_array().map(f32::from));
    // Solid shapes all point at the atlas's one white texel: look it up once.
    let flat = (tri[0].uv == tri[1].uv && tri[1].uv == tri[2].uv).then(|| textures.sample(texture, tri[0].uv.x, tri[0].uv.y));
    for y in min_y..max_y {
        for x in min_x..max_x {
            // Sampled a hair off the pixel centre, so a sample never sits exactly on the edge two
            // triangles share and gets blended twice.
            let q = (x as f32 + 0.5 + 0.0057, y as f32 + 0.5 + 0.0093);
            let w = [edge(p[1], p[2], q) / area, edge(p[2], p[0], q) / area, edge(p[0], p[1], q) / area];
            if w.iter().any(|w| *w < 0.0) {
                continue;
            }
            let texel = flat.unwrap_or_else(|| {
                let u = w[0] * tri[0].uv.x + w[1] * tri[1].uv.x + w[2] * tri[2].uv.x;
                let v = w[0] * tri[0].uv.y + w[1] * tri[1].uv.y + w[2] * tri[2].uv.y;
                textures.sample(texture, u, v)
            });
            let mut src = [0.0f32; 4];
            for (ch, out) in src.iter_mut().enumerate() {
                let color = w[0] * colors[0][ch] + w[1] * colors[1][ch] + w[2] * colors[2][ch];
                *out = color * texel[ch] / 255.0;
            }
            let dst = &mut canvas.pixels[y * canvas.width + x];
            let keep = 1.0 - src[3] / 255.0;
            for ch in 0..4 {
                dst[ch] = (src[ch] + f32::from(dst[ch]) * keep).round().clamp(0.0, 255.0) as u8;
            }
        }
    }
}

/// One egui frame, ready to be painted.
pub struct Frame {
    primitives: Vec<ClippedPrimitive>,
    pixels_per_point: f32,
    /// How soon egui wants to run again.
    pub repaint_after: Duration,
}

/// Runs one egui frame at `scale` pixels per point.
pub fn run(ctx: &egui::Context, textures: &mut Textures, input: egui::RawInput, scale: f32, mut draw: impl FnMut(&mut egui::Ui)) -> Frame {
    ctx.set_pixels_per_point(scale);
    let mut output = ctx.run_ui(input, |ui| draw(ui));
    textures.update(&output.textures_delta);
    output.textures_delta.clear();
    let repaint_after = output.viewport_output.get(&egui::ViewportId::ROOT).map_or(Duration::MAX, |v| v.repaint_delay);
    Frame { primitives: ctx.tessellate(output.shapes, output.pixels_per_point), pixels_per_point: output.pixels_per_point, repaint_after }
}

impl Frame {
    /// Paints the frame into pixels covering `size` points.
    pub fn canvas(&self, textures: &Textures, size: egui::Vec2) -> Canvas {
        let side = |points: f32| (points * self.pixels_per_point).ceil() as usize;
        let mut canvas = Canvas::new(side(size.x), side(size.y));
        paint(&mut canvas, textures, &self.primitives, self.pixels_per_point);
        canvas
    }
}

/// Runs one frame of a square of `size` points and returns it as pixels.
pub fn render(ctx: &egui::Context, textures: &mut Textures, size: f32, scale: f32, mut draw: impl FnMut(&egui::Painter, egui::Rect)) -> Canvas {
    let rect = egui::Rect::from_min_size(egui::Pos2::ZERO, egui::Vec2::splat(size));
    let input = egui::RawInput { screen_rect: Some(rect), ..Default::default() };
    run(ctx, textures, input, scale, |ui| draw(ui.painter(), rect)).canvas(textures, rect.size())
}

#[cfg(test)]
mod tests {
    use super::*;
    use egui::{Align2, FontId, Pos2, Stroke};

    #[test]
    fn renders_shapes_and_text() {
        let ctx = egui::Context::default();
        let mut textures = Textures::default();
        let canvas = render(&ctx, &mut textures, 100.0, 2.0, |painter, rect| {
            painter.circle(rect.center(), 30.0, Color32::from_rgb(200, 40, 20), Stroke::NONE);
            painter.text(Pos2::new(50.0, 90.0), Align2::CENTER_CENTER, "Citrus", FontId::proportional(14.0), Color32::WHITE);
        });
        assert_eq!((canvas.width, canvas.height), (200, 200));
        // Solid inside the circle, clear outside it, and something where the text went.
        assert_eq!(canvas.pixel(100, 100), [200, 40, 20, 255]);
        assert_eq!(canvas.pixel(4, 4), [0, 0, 0, 0]);
        assert_eq!(canvas.pixel(100, 30), [0, 0, 0, 0]);
        let inked = (160..200).flat_map(|y| (40..160).map(move |x| (x, y))).filter(|(x, y)| canvas.pixel(*x, *y)[3] > 128).count();
        assert!(inked > 40, "only {inked} text pixels");
        // The edge is anti-aliased, not a staircase of full pixels.
        let soft = (0..200).filter(|x| matches!(canvas.pixel(*x, 100)[3], 1..=254)).count();
        assert!(soft >= 2, "{soft} soft pixels");

        let mut bytes = vec![0u8; 200 * 200 * 4];
        canvas.write_argb8888(&mut bytes);
        assert_eq!(&bytes[(100 * 200 + 100) * 4..][..4], &[20, 40, 200, 255]);
    }

    #[test]
    fn translucent_shapes_are_blended_once() {
        let ctx = egui::Context::default();
        let mut textures = Textures::default();
        let canvas = render(&ctx, &mut textures, 40.0, 1.0, |painter, rect| {
            painter.rect_filled(rect.shrink(4.0), 0.0, Color32::from_rgba_unmultiplied(255, 255, 255, 128));
        });
        // The two triangles of the square meet on its diagonal; no pixel there is drawn twice.
        for i in 8..32 {
            assert_eq!(canvas.pixel(i, i)[3], 128, "at {i}");
        }
    }
}
