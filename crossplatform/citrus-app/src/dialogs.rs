//! The ordinary windows: Settings, the prompts and the editors. A job that needs an answer first asks
//! for it with `Dialogs::ask` and waits on its own thread, like the continuations on macOS.

use std::sync::mpsc::{Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Next {
    Stay,
    Close,
}

pub trait Dialog: Send + 'static {
    fn title(&self) -> String;
    fn size(&self) -> egui::Vec2;
    fn resizable(&self) -> bool {
        false
    }
    fn ui(&mut self, ui: &mut egui::Ui) -> Next;
}

struct Window {
    id: egui::ViewportId,
    builder: egui::ViewportBuilder,
    /// `None` once it closed; dropping the dialog is what tells `ask` that nothing was chosen.
    dialog: Mutex<Option<Box<dyn Dialog>>>,
}

#[derive(Clone)]
pub struct Dialogs {
    windows: Arc<Mutex<Vec<Arc<Window>>>>,
    ctx: egui::Context,
}

impl Dialogs {
    pub fn new(ctx: egui::Context) -> Dialogs {
        Dialogs { windows: Arc::default(), ctx }
    }

    fn windows(&self) -> MutexGuard<'_, Vec<Arc<Window>>> {
        self.windows.lock().unwrap()
    }

    /// Opens a window, or brings the one with this name forward.
    pub fn open(&self, name: impl std::hash::Hash + std::fmt::Debug, dialog: impl Dialog) {
        let id = egui::ViewportId::from_hash_of(name);
        let mut windows = self.windows();
        if windows.iter().any(|w| w.id == id && w.dialog.lock().unwrap().is_some()) {
            self.ctx.send_viewport_cmd_to(id, egui::ViewportCommand::Focus);
            return;
        }
        let builder = egui::ViewportBuilder::default()
            .with_title(dialog.title())
            .with_app_id("org.citrus_app.Citrus")
            .with_inner_size(dialog.size())
            .with_resizable(dialog.resizable())
            // Tiling window managers float dialogs.
            .with_window_type(egui::X11WindowType::Dialog);
        windows.push(Arc::new(Window { id, builder, dialog: Mutex::new(Some(Box::new(dialog))) }));
        self.ctx.request_repaint_of(egui::ViewportId::ROOT);
    }

    /// Shows the dialog `make` builds and waits for what it sends; `None` when it was closed instead.
    /// Not for the UI thread, which has to keep drawing it.
    pub fn ask<T, D: Dialog>(&self, make: impl FnOnce(Sender<T>) -> D) -> Option<T> {
        static COUNT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let (answer, answered) = channel();
        self.open(("ask", COUNT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)), make(answer));
        answered.recv().ok()
    }

    pub fn any(&self) -> bool {
        self.windows().iter().any(|w| w.dialog.lock().unwrap().is_some())
    }

    /// Declares the windows that are open; called on every pass of the root window.
    pub fn show(&self) {
        let mut windows = self.windows();
        windows.retain(|w| w.dialog.lock().unwrap().is_some());
        for window in windows.iter().cloned() {
            let (id, builder) = (window.id, window.builder.clone());
            // Deferred: eframe cannot open an immediate window from a hidden parent, it panics.
            self.ctx.show_viewport_deferred(id, builder, move |ui, _| {
                let mut slot = window.dialog.lock().unwrap();
                let Some(dialog) = slot.as_mut() else { return };
                let mut next = Next::Stay;
                egui::CentralPanel::default().show(ui, |ui| next = dialog.ui(ui));
                if next == Next::Close || ui.input(|i| i.viewport().close_requested()) {
                    *slot = None;
                    ui.ctx().request_repaint_of(egui::ViewportId::ROOT);
                }
            });
        }
    }
}

/// The row of buttons at the bottom right of a dialog. `Some(true)` is the default button or Enter,
/// `Some(false)` Cancel or Escape.
pub fn buttons(ui: &mut egui::Ui, confirm: &str, enabled: bool) -> Option<bool> {
    let mut choice = None;
    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
        let accent = egui::Button::new(egui::RichText::new(confirm).color(egui::Color32::WHITE)).fill(egui::Color32::from_rgb(0xF4, 0x29, 0x37));
        if ui.add_enabled(enabled, accent).clicked() || (enabled && ui.input(|i| i.key_pressed(egui::Key::Enter))) {
            choice = Some(true);
        }
        if ui.button("Cancel").clicked() || ui.input(|i| i.key_pressed(egui::Key::Escape)) {
            choice = Some(false);
        }
    });
    choice
}

/// One line of text: a PDF's password or a receiver's PIN.
pub struct Prompt {
    pub title: String,
    pub message: String,
    pub confirm: &'static str,
    pub secret: bool,
    pub text: String,
    pub answer: Sender<String>,
}

impl Dialog for Prompt {
    fn title(&self) -> String {
        self.title.clone()
    }

    fn size(&self) -> egui::Vec2 {
        egui::vec2(340.0, 120.0)
    }

    fn ui(&mut self, ui: &mut egui::Ui) -> Next {
        ui.label(&self.message);
        ui.add_space(4.0);
        ui.add(egui::TextEdit::singleline(&mut self.text).password(self.secret).desired_width(f32::INFINITY)).request_focus();
        ui.add_space(6.0);
        match buttons(ui, self.confirm, !self.text.is_empty()) {
            Some(true) => {
                let _ = self.answer.send(std::mem::take(&mut self.text));
                Next::Close
            }
            Some(false) => Next::Close,
            None => Next::Stay,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn asking_waits_for_the_answer_or_the_close() {
        let dialogs = Dialogs::new(egui::Context::default());
        let prompt = |answer| Prompt { title: "t".into(), message: "m".into(), confirm: "OK", secret: true, text: "1234".into(), answer };
        for answers in [true, false] {
            let asking = {
                let dialogs = dialogs.clone();
                std::thread::spawn(move || dialogs.ask(prompt))
            };
            while !dialogs.any() {
                std::thread::yield_now();
            }
            let window = dialogs.windows()[0].clone();
            let key = if answers { egui::Key::Enter } else { egui::Key::Escape };
            let events = vec![egui::Event::Key { key, physical_key: None, pressed: true, repeat: false, modifiers: egui::Modifiers::NONE }];
            let mut next = Next::Stay;
            let mut out = egui::Context::default().run_ui(egui::RawInput { events, ..Default::default() }, |ui| {
                next = window.dialog.lock().unwrap().as_mut().unwrap().ui(ui);
            });
            out.textures_delta.clear();
            assert_eq!(next, Next::Close);
            *window.dialog.lock().unwrap() = None;
            assert_eq!(asking.join().unwrap(), answers.then(|| "1234".to_string()));
            dialogs.windows().clear();
        }
    }
}
