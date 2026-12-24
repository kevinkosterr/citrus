//! A panel's surface: a `wlr-layer-shell` surface in a corner of the screen with an egui context of
//! its own, fed by the pointer and painted on the CPU.

use crate::{Corner, Panel, raster};
use smithay_client_toolkit::compositor::CompositorState;
use smithay_client_toolkit::reexports::client::protocol::{wl_shm, wl_surface};
use smithay_client_toolkit::reexports::client::{Dispatch, QueueHandle};
use smithay_client_toolkit::seat::pointer::{PointerEvent, PointerEventKind};
use smithay_client_toolkit::shell::WaylandSurface;
use smithay_client_toolkit::shell::wlr_layer::{Anchor, KeyboardInteractivity, Layer, LayerShell, LayerSurface};
use smithay_client_toolkit::shm::slot::{Buffer, SlotPool};
use std::time::{Duration, Instant};

/// From the screen's edges, as on macOS.
const MARGIN: i32 = 16;
/// evdev's code for the left mouse button.
const LEFT: u32 = 0x110;
/// How far one notch of the wheel scrolls, against the ~10–15 the compositor reports.
const SCROLL: f64 = 3.0;

pub struct PanelSurface {
    pub panel: Box<dyn Panel>,
    egui: egui::Context,
    textures: raster::Textures,
    layer: Option<LayerSurface>,
    /// The size asked for, and whether the compositor has granted a size yet.
    size: egui::Vec2,
    configured: bool,
    scale: i32,
    buffer: Option<Buffer>,
    events: Vec<egui::Event>,
    /// The last press, which starting a drag has to quote.
    pub press: Option<u32>,
    started: Instant,
    /// When to paint again.
    pub due: Option<Instant>,
}

impl PanelSurface {
    pub fn new(panel: Box<dyn Panel>, fonts: egui::FontDefinitions) -> PanelSurface {
        let egui = egui::Context::default();
        egui.set_fonts(fonts);
        PanelSurface {
            panel,
            egui,
            textures: raster::Textures::default(),
            layer: None,
            size: egui::Vec2::ZERO,
            configured: false,
            scale: 1,
            buffer: None,
            events: Vec::new(),
            press: None,
            started: Instant::now(),
            due: None,
        }
    }

    pub fn is(&self, surface: &wl_surface::WlSurface) -> bool {
        self.surface().is_some_and(|s| s == surface)
    }

    pub fn is_layer(&self, layer: &LayerSurface) -> bool {
        self.layer.as_ref() == Some(layer)
    }

    pub fn surface(&self) -> Option<&wl_surface::WlSurface> {
        self.layer.as_ref().map(|l| l.wl_surface())
    }

    pub fn close(&mut self) {
        self.layer = None;
        self.buffer = None;
        self.configured = false;
        self.size = egui::Vec2::ZERO;
        self.events.clear();
        self.due = None;
    }

    pub fn rescale(&mut self, scale: i32) {
        if scale != self.scale {
            self.scale = scale;
            self.due = Some(Instant::now());
        }
    }

    /// The compositor granted a size (always the one asked for, as only corners are anchored).
    pub fn configure(&mut self) {
        self.configured = true;
        self.due = Some(Instant::now());
    }

    pub fn pointer(&mut self, event: &PointerEvent) {
        let pos = egui::pos2(event.position.0 as f32, event.position.1 as f32);
        let button = |pressed| egui::Event::PointerButton { pos, button: egui::PointerButton::Primary, pressed, modifiers: egui::Modifiers::NONE };
        match event.kind {
            PointerEventKind::Enter { .. } | PointerEventKind::Motion { .. } => self.events.push(egui::Event::PointerMoved(pos)),
            PointerEventKind::Leave { .. } => self.events.push(egui::Event::PointerGone),
            PointerEventKind::Press { button: LEFT, serial, .. } => {
                self.press = Some(serial);
                self.events.push(button(true));
            }
            PointerEventKind::Release { button: LEFT, .. } => self.events.push(button(false)),
            PointerEventKind::Axis { horizontal, vertical, .. } => self.events.push(egui::Event::MouseWheel {
                unit: egui::MouseWheelUnit::Point,
                delta: egui::vec2(-(horizontal.absolute * SCROLL) as f32, -(vertical.absolute * SCROLL) as f32),
                modifiers: egui::Modifiers::NONE,
                phase: egui::TouchPhase::Move,
            }),
            _ => return,
        }
        self.due = Some(Instant::now());
    }

    /// The compositor took the pointer for a drag: as far as egui goes, the button was let go outside.
    pub fn end_press(&mut self) {
        let button = egui::Event::PointerButton {
            pos: egui::pos2(-100.0, -100.0),
            button: egui::PointerButton::Primary,
            pressed: false,
            modifiers: egui::Modifiers::NONE,
        };
        self.events.extend([button, egui::Event::PointerGone]);
        self.due = Some(Instant::now());
    }

    /// Shows, resizes, repaints or hides the surface, whatever the panel's contents call for.
    pub fn update<D>(&mut self, compositor: &CompositorState, shell: &LayerShell, pool: &mut SlotPool, qh: &QueueHandle<D>, dark: bool, scale: i32)
    where
        D: Dispatch<wl_surface::WlSurface, smithay_client_toolkit::compositor::SurfaceData>
            + Dispatch<
                smithay_client_toolkit::reexports::protocols_wlr::layer_shell::v1::client::zwlr_layer_surface_v1::ZwlrLayerSurfaceV1,
                smithay_client_toolkit::shell::wlr_layer::LayerSurfaceData,
            > + 'static,
    {
        self.due = None;
        if !self.panel.visible() {
            if self.layer.is_some() {
                self.close();
            }
            return;
        }
        self.egui.set_theme(if dark { egui::Theme::Dark } else { egui::Theme::Light });
        let width = self.panel.width();
        let input = egui::RawInput {
            // Tall enough for whatever the panel holds; the surface is then made as high as that.
            screen_rect: Some(egui::Rect::from_min_size(egui::Pos2::ZERO, egui::vec2(width, 2000.0))),
            time: Some(self.started.elapsed().as_secs_f64()),
            events: std::mem::take(&mut self.events),
            ..Default::default()
        };
        let mut height = 0.0f32;
        let panel = &mut self.panel;
        let frame = raster::run(&self.egui, &mut self.textures, input, self.scale as f32, |ui| {
            panel.ui(ui);
            height = ui.min_rect().height();
        });
        let size = egui::vec2(width, height.ceil().max(1.0));
        if frame.repaint_after < Duration::from_secs(60) {
            self.due = Some(Instant::now() + frame.repaint_after.max(Duration::from_millis(16)));
        }

        if self.layer.is_none() {
            self.scale = scale;
            let layer = shell.create_layer_surface(qh, compositor.create_surface(qh), Layer::Overlay, Some("citrus-panel"), None);
            layer.set_anchor(match self.panel.corner() {
                Corner::TopRight => Anchor::TOP | Anchor::RIGHT,
                Corner::BottomLeft => Anchor::BOTTOM | Anchor::LEFT,
                Corner::BottomRight => Anchor::BOTTOM | Anchor::RIGHT,
            });
            layer.set_margin(MARGIN, MARGIN, MARGIN, MARGIN);
            layer.set_keyboard_interactivity(KeyboardInteractivity::None);
            self.layer = Some(layer);
        }
        let Some(layer) = &self.layer else { return };
        if size != self.size {
            self.size = size;
            layer.set_size(size.x as u32, size.y as u32);
            if !self.configured {
                layer.commit();
            }
        }
        if !self.configured {
            return;
        }
        let canvas = frame.canvas(&self.textures, size);
        let (w, h) = (canvas.width as i32, canvas.height as i32);
        let Ok((buffer, bytes)) = pool.create_buffer(w, h, w * 4, wl_shm::Format::Argb8888) else { return };
        canvas.write_argb8888(bytes);
        let surface = layer.wl_surface();
        if buffer.attach_to(surface).is_ok() {
            surface.set_buffer_scale(self.scale);
            surface.damage_buffer(0, 0, w, h);
            layer.commit();
            self.buffer = Some(buffer);
        }
    }
}
