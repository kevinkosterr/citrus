//! The Float shelf: holds files so you can drag them somewhere else later, like `FloatShelf` on macOS.
//! It lives on the Wayland overlay, which can both take drops and start drags.

use citrus_wayland::{Corner, Panel};
use egui_phosphor::regular::{FILE, TRAY_ARROW_DOWN, X, X_CIRCLE};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

#[derive(Default)]
struct State {
    open: bool,
    files: Vec<PathBuf>,
}

pub type OnChange = Arc<OnceLock<Box<dyn Fn() + Send + Sync>>>;

#[derive(Clone, Default)]
pub struct Shelf {
    state: Arc<Mutex<State>>,
    on_change: OnChange,
    dragged: Option<Vec<PathBuf>>,
}

impl Shelf {
    /// Runs whenever the contents change from outside.
    pub fn on_change(&self) -> OnChange {
        self.on_change.clone()
    }

    pub fn show(&self, files: Vec<PathBuf>) {
        {
            let mut s = self.state.lock().unwrap();
            s.open = true;
            for f in files {
                if !s.files.contains(&f) {
                    s.files.push(f);
                }
            }
        }
        if let Some(changed) = self.on_change.get() {
            changed();
        }
    }
}

impl Panel for Shelf {
    fn corner(&self) -> Corner {
        Corner::TopRight
    }

    fn width(&self) -> f32 {
        260.0
    }

    fn visible(&self) -> bool {
        self.state.lock().unwrap().open
    }

    fn ui(&mut self, ui: &mut egui::Ui) {
        let mut state = self.state.lock().unwrap();
        egui::Frame::window(ui.style()).shadow(egui::Shadow::NONE).corner_radius(12.0).show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.horizontal(|ui| {
                ui.strong("Citrus Shelf");
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if ui.add(egui::Button::new(X).frame(false)).on_hover_text("Close").clicked() {
                        state.open = false;
                    }
                });
            });
            ui.add_space(4.0);
            if state.files.is_empty() {
                ui.vertical_centered(|ui| {
                    ui.add_space(24.0);
                    ui.weak(egui::RichText::new(TRAY_ARROW_DOWN).size(24.0));
                    ui.weak("Drop files here");
                    ui.add_space(24.0);
                });
                return;
            }
            let mut remove = None;
            egui::ScrollArea::vertical()
                .max_height(320.0)
                .scroll_source(egui::scroll_area::ScrollSource::SCROLL_BAR | egui::scroll_area::ScrollSource::MOUSE_WHEEL)
                .show(ui, |ui| {
                    for (i, file) in state.files.iter().enumerate() {
                        let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                        let (row, response) = ui.allocate_exact_size(egui::vec2(ui.available_width(), 30.0), egui::Sense::drag());
                        let close = egui::Rect::from_center_size(row.right_center() - egui::vec2(16.0, 0.0), egui::Vec2::splat(22.0));
                        let fill = ui.visuals().text_color().gamma_multiply(if response.hovered() { 0.12 } else { 0.06 });
                        ui.painter().rect_filled(row, 6.0, fill);
                        let line = egui::Rect::from_min_max(row.min + egui::vec2(8.0, 0.0), egui::pos2(close.left(), row.bottom()));
                        let text = format!("{FILE}  {}", crate::wheel::truncate_middle(&name, 28));
                        ui.painter().with_clip_rect(line).text(
                            line.left_center(),
                            egui::Align2::LEFT_CENTER,
                            text,
                            egui::FontId::proportional(13.0),
                            ui.visuals().text_color(),
                        );
                        if ui.put(close, egui::Button::new(egui::RichText::new(X_CIRCLE).weak()).frame(false)).clicked() {
                            remove = Some(i);
                        }
                        if response.drag_started() {
                            self.dragged = Some(vec![file.clone()]);
                        }
                        ui.add_space(4.0);
                    }
                });
            if let Some(i) = remove {
                state.files.remove(i);
            }
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Min), |ui| {
                if ui.small_button("Clear").clicked() {
                    state.files.clear();
                }
            });
        });
    }

    fn dragged_out(&mut self) -> Option<Vec<PathBuf>> {
        self.dragged.take()
    }

    fn takes_drops(&self) -> bool {
        true
    }

    fn dropped(&mut self, files: Vec<PathBuf>) {
        self.show(files);
    }
}
