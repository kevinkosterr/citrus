//! Running slices off the UI thread and the toast that shows them, like `JobCenter` on macOS.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq)]
pub enum Status {
    Running(f64),
    Done,
    Failed(String),
    Notice(String),
}

#[derive(Debug, Clone)]
pub struct Job {
    pub id: u64,
    pub title: String,
    pub status: Status,
    pub finished_at: Option<Instant>,
}

#[derive(Clone, Default)]
pub struct Jobs {
    inner: Arc<Mutex<(u64, Vec<Job>)>>,
}

/// How long a finished row stays in the toast.
const LINGER: Duration = Duration::from_secs(4);

impl Jobs {
    /// Runs `work` on a thread; `progress` updates the row as it goes.
    pub fn run(&self, title: String, ctx: egui::Context, work: impl FnOnce(&(dyn Fn(f64) + Sync)) -> citrus_core::Result<()> + Send + 'static) {
        let id = self.add(title, Status::Running(0.0));
        let jobs = self.clone();
        std::thread::spawn(move || {
            let repaint = ctx.clone();
            let report = |p: f64| {
                jobs.set(id, Status::Running(p));
                repaint.request_repaint();
            };
            let result = work(&report);
            jobs.set(
                id,
                match result {
                    Ok(()) => Status::Done,
                    Err(e) => Status::Failed(e.to_string()),
                },
            );
            ctx.request_repaint();
        });
    }

    pub fn notice(&self, title: impl Into<String>, message: impl Into<String>) {
        self.add(title.into(), Status::Notice(message.into()));
    }

    fn add(&self, title: String, status: Status) -> u64 {
        let mut g = self.inner.lock().unwrap();
        g.0 += 1;
        let id = g.0;
        let finished_at = if matches!(status, Status::Running(_)) { None } else { Some(Instant::now()) };
        g.1.push(Job { id, title, status, finished_at });
        id
    }

    fn set(&self, id: u64, status: Status) {
        let mut g = self.inner.lock().unwrap();
        if let Some(j) = g.1.iter_mut().find(|j| j.id == id) {
            if !matches!(status, Status::Running(_)) && j.finished_at.is_none() {
                j.finished_at = Some(Instant::now());
            }
            j.status = status;
        }
    }

    /// The rows to show; finished ones drop out after a few seconds.
    pub fn visible(&self) -> Vec<Job> {
        let mut g = self.inner.lock().unwrap();
        g.1.retain(|j| j.finished_at.is_none_or(|t| t.elapsed() < LINGER));
        g.1.clone()
    }
}

/// The toast, bottom right of the screen.
pub fn show(ctx: &egui::Context, jobs: &[Job]) {
    if jobs.is_empty() {
        return;
    }
    let height = 22.0 + 46.0 * jobs.len() as f32;
    let screen = ctx.input(|i| i.viewport().monitor_size).unwrap_or(egui::vec2(1280.0, 800.0));
    let builder = egui::ViewportBuilder::default()
        .with_title("Citrus")
        .with_decorations(false)
        .with_transparent(true)
        .with_always_on_top()
        .with_taskbar(false)
        .with_resizable(false)
        .with_inner_size([320.0, height])
        .with_position([screen.x - 340.0, screen.y - height - 60.0]);
    ctx.show_viewport_immediate(egui::ViewportId::from_hash_of("citrus-toast"), builder, |ui, _| {
        let frame = egui::Frame::window(ui.style()).corner_radius(14.0);
        egui::CentralPanel::default().frame(frame).show(ui, |ui| {
            for j in jobs {
                ui.horizontal(|ui| {
                    let (icon, color) = match &j.status {
                        Status::Running(_) => (egui_phosphor::regular::ARROWS_CLOCKWISE, ui.visuals().text_color()),
                        Status::Done => (egui_phosphor::regular::CHECK_CIRCLE, egui::Color32::from_rgb(0x2E, 0xA0, 0x43)),
                        Status::Failed(_) => (egui_phosphor::regular::WARNING_CIRCLE, egui::Color32::from_rgb(0xF4, 0x29, 0x37)),
                        Status::Notice(_) => (egui_phosphor::regular::INFO, ui.visuals().text_color()),
                    };
                    ui.label(egui::RichText::new(icon).size(18.0).color(color));
                    ui.vertical(|ui| {
                        ui.label(egui::RichText::new(&j.title).strong());
                        match &j.status {
                            Status::Running(p) => {
                                ui.add(egui::ProgressBar::new(*p as f32).desired_width(240.0).desired_height(6.0));
                            }
                            Status::Done => {
                                ui.label(egui::RichText::new("Done").small());
                            }
                            Status::Failed(m) | Status::Notice(m) => {
                                ui.label(egui::RichText::new(m).small());
                            }
                        }
                    });
                });
            }
        });
    });
}
