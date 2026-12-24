//! Running slices off the UI thread and the toast that shows them, like `JobCenter` on macOS.

use crate::shelf::OnChange;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq)]
pub enum Status {
    Running(f64),
    Done,
    /// Also a slice that could not run at all.
    Failed(String),
}

#[derive(Debug, Clone)]
pub struct Job {
    pub id: u64,
    pub title: String,
    pub files: Vec<PathBuf>,
    pub status: Status,
    pub finished_at: Option<Instant>,
}

impl Job {
    /// The file it was for, or how many.
    fn what(&self) -> String {
        match self.files.as_slice() {
            [one] => one.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            many => format!("{} files", many.len()),
        }
    }
}

#[derive(Clone, Default)]
pub struct Jobs {
    inner: Arc<Mutex<(u64, Vec<Job>)>>,
    on_change: OnChange,
}

/// How long the toast stays once everything in it is done.
const LINGER: Duration = Duration::from_secs(4);

impl Jobs {
    /// Runs whenever a row is added or changes.
    pub fn on_change(&self) -> OnChange {
        self.on_change.clone()
    }

    fn changed(&self) {
        if let Some(changed) = self.on_change.get() {
            changed();
        }
    }

    /// The toast's ✕. Running jobs finish on their own.
    pub fn dismiss(&self) {
        self.inner.lock().unwrap().1.clear();
        self.changed();
    }

    /// Runs `work` on a thread; `progress` updates the row as it goes. `Ok(false)` means the user
    /// cancelled, which needs no row.
    pub fn run(
        &self,
        title: String,
        files: Vec<PathBuf>,
        ctx: egui::Context,
        work: impl FnOnce(&(dyn Fn(f64) + Sync)) -> citrus_core::Result<bool> + Send + 'static,
    ) {
        let id = self.add(title, files, Status::Running(0.0));
        let jobs = self.clone();
        std::thread::spawn(move || {
            let repaint = ctx.clone();
            let report = |p: f64| {
                jobs.set(id, Status::Running(p));
                repaint.request_repaint();
            };
            let result = work(&report);
            match result {
                Ok(true) => jobs.set(id, Status::Done),
                Ok(false) => jobs.remove(id),
                Err(e) => jobs.set(id, Status::Failed(e.to_string())),
            }
            ctx.request_repaint();
        });
    }

    pub fn notice(&self, title: impl Into<String>, message: impl Into<String>) {
        self.add(title.into(), Vec::new(), Status::Failed(message.into()));
    }

    fn add(&self, title: String, files: Vec<PathBuf>, status: Status) -> u64 {
        let id = {
            let mut g = self.inner.lock().unwrap();
            g.0 += 1;
            let id = g.0;
            let finished_at = if matches!(status, Status::Running(_)) { None } else { Some(Instant::now()) };
            g.1.push(Job { id, title, files, status, finished_at });
            id
        };
        self.changed();
        id
    }

    fn remove(&self, id: u64) {
        self.inner.lock().unwrap().1.retain(|j| j.id != id);
        self.changed();
    }

    fn set(&self, id: u64, status: Status) {
        if let Some(j) = self.inner.lock().unwrap().1.iter_mut().find(|j| j.id == id) {
            if !matches!(status, Status::Running(_)) && j.finished_at.is_none() {
                j.finished_at = Some(Instant::now());
            }
            j.status = status;
        }
        self.changed();
    }

    /// The rows to show. They go together, a few seconds after the last one is done; a failure keeps
    /// them up until it is dismissed.
    pub fn visible(&self) -> Vec<Job> {
        let mut g = self.inner.lock().unwrap();
        if g.1.iter().all(|j| j.status == Status::Done && j.finished_at.is_some_and(|t| t.elapsed() >= LINGER)) {
            g.1.clear();
        }
        g.1.clone()
    }
}

/// The toast's width, as on macOS.
pub const WIDTH: f32 = 320.0;

/// The rows, in their rounded frame.
pub fn ui(ui: &mut egui::Ui, jobs: &Jobs) {
    use egui_phosphor::regular::{ARROWS_CLOCKWISE, CHECK_CIRCLE, WARNING, X_CIRCLE};
    let rows = jobs.visible();
    if rows.iter().all(|j| j.status == Status::Done) {
        // Come back when they are due to go.
        ui.ctx().request_repaint_after(LINGER);
    }
    let margin = egui::Margin { left: 12, right: 32, top: 12, bottom: 12 };
    let frame = egui::Frame::window(ui.style()).shadow(egui::Shadow::NONE).corner_radius(14.0).inner_margin(margin).show(ui, |ui| {
        ui.set_width(ui.available_width());
        ui.spacing_mut().item_spacing.y = 3.0;
        for (i, job) in rows.iter().enumerate() {
            if i > 0 {
                ui.add_space(7.0);
            }
            let (icon, color) = match &job.status {
                Status::Running(_) => (ARROWS_CLOCKWISE, ui.visuals().text_color()),
                Status::Done => (CHECK_CIRCLE, egui::Color32::from_rgb(0x2E, 0xA0, 0x43)),
                Status::Failed(_) => (WARNING, egui::Color32::from_rgb(0xF0, 0x8A, 0x24)),
            };
            ui.horizontal_top(|ui| {
                let (rect, _) = ui.allocate_exact_size(egui::vec2(22.0, 34.0), egui::Sense::hover());
                ui.painter().text(rect.center(), egui::Align2::CENTER_CENTER, icon, egui::FontId::proportional(20.0), color);
                let show = (job.status == Status::Done).then(|| job.files.first()).flatten();
                let width = ui.available_width() - if show.is_some() { 52.0 } else { 0.0 };
                ui.allocate_ui(egui::vec2(width, 0.0), |ui| {
                    ui.vertical(|ui| {
                        ui.set_width(width);
                        ui.add(egui::Label::new(egui::RichText::new(&job.title).strong()).truncate());
                        match &job.status {
                            Status::Running(p) => {
                                ui.add(egui::ProgressBar::new(*p as f32).desired_height(5.0));
                            }
                            Status::Done => {
                                let what = crate::wheel::truncate_middle(&job.what(), 34);
                                ui.add(egui::Label::new(egui::RichText::new(what).small().weak()).truncate());
                            }
                            Status::Failed(why) => {
                                ui.label(egui::RichText::new(why).small());
                            }
                        }
                    });
                });
                if let Some(file) = show
                    && ui.add_sized([44.0, 22.0], egui::Button::new("Show").small()).clicked()
                {
                    let folder = citrus_core::output::directory_for(file);
                    std::thread::spawn(move || citrus_platform::actions::open_folder(&folder));
                }
            });
        }
    });
    let corner = egui::Rect::from_center_size(frame.response.rect.right_top() + egui::vec2(-17.0, 17.0), egui::Vec2::splat(20.0));
    if ui.put(corner, egui::Button::new(egui::RichText::new(X_CIRCLE).size(16.0).weak()).frame(false)).on_hover_text("Dismiss").clicked() {
        jobs.dismiss();
    }
}

/// The toast as a window at the bottom right of the screen, where there is no overlay to put it on.
pub fn show(ctx: &egui::Context, jobs: &Jobs) {
    let rows = jobs.visible().len();
    if rows == 0 {
        return;
    }
    let height = 24.0 + 48.0 * rows as f32;
    let screen = ctx.input(|i| i.viewport().monitor_size).unwrap_or(egui::vec2(1280.0, 800.0));
    let builder = egui::ViewportBuilder::default()
        .with_title("Citrus")
        .with_decorations(false)
        .with_transparent(true)
        .with_always_on_top()
        .with_taskbar(false)
        .with_resizable(false)
        .with_active(false)
        .with_inner_size([WIDTH, height])
        .with_position([screen.x - WIDTH - 20.0, screen.y - height - 60.0]);
    let jobs = jobs.clone();
    // Deferred, like every window of ours: eframe cannot open an immediate one from a hidden parent.
    ctx.show_viewport_deferred(egui::ViewportId::from_hash_of("citrus-toast"), builder, move |ui, _| self::ui(ui, &jobs));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failures_stay_until_dismissed() {
        let jobs = Jobs::default();
        jobs.notice("Combine", "Drag two or more images.");
        jobs.add("JPG".into(), vec!["/tmp/a.png".into()], Status::Done);
        for job in &mut jobs.inner.lock().unwrap().1 {
            job.finished_at = Some(Instant::now() - LINGER * 2);
        }
        assert_eq!(jobs.visible().len(), 2);
        jobs.dismiss();
        assert!(jobs.visible().is_empty());
        jobs.add("JPG".into(), vec!["/tmp/a.png".into()], Status::Done);
        assert_eq!(jobs.visible()[0].what(), "a.png");
        jobs.inner.lock().unwrap().1[0].finished_at = Some(Instant::now() - LINGER * 2);
        assert!(jobs.visible().is_empty());
    }
}
