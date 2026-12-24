//! What the Wayland overlay shows (see `citrus-wayland`): the wheel, in all its forms, and the toast,
//! shelf and bubble panels. The slices and the painting are the window's; a pick is handed to the app, which
//! runs it like any other.

use crate::app::{Shown, device_items, file_label, hint, slices_of, wheel_items};
use crate::jobs::{self, Jobs};
use crate::shelf::Shelf;
use crate::wheel::{self, Hub, Reveal};
use citrus_core::settings::{self, Modifier};
use citrus_core::{WheelItem, WheelKind};
use citrus_localsend::{Device, Discovery};
use citrus_wayland::{Corner, Handle, Keys, ModifierKey, Outcome, Panel, Setup, Shortcut, Switch, View};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

pub enum Picked {
    Item { kind: WheelKind, item: WheelItem, files: Vec<PathBuf> },
    Device { device: Device, files: Vec<PathBuf> },
}

struct OverlayWheel {
    shown: Shown,
    items: Vec<WheelItem>,
    label: String,
    dark: Arc<AtomicBool>,
    picked: Sender<Picked>,
    jobs: Jobs,
    /// Wakes the app, whose window is hidden, to run the pick.
    app: Wake,
    /// Set right after the start; the LocalSend search reports through it.
    handle: Arc<OnceLock<Handle>>,
    devices: Arc<Mutex<Vec<Device>>>,
    search: Option<(Discovery, Instant)>,
}

/// The app's context, set once its window exists.
pub type Wake = Arc<OnceLock<egui::Context>>;

/// What the app keeps.
pub struct Link {
    pub handle: Handle,
    pub picked: Receiver<Picked>,
    /// Whether the desktop is dark, kept current by the overlay.
    pub dark: Arc<AtomicBool>,
    pub wake: Wake,
}

/// Starts the overlay; `Err` says why this desktop cannot have it.
pub fn start(jobs: &Jobs, shelf: &Shelf) -> Result<Link, String> {
    let (picked, receiver) = channel();
    let dark = Arc::new(AtomicBool::new(true));
    let handle = Arc::new(OnceLock::new());
    let wake = Wake::default();
    let wheel = OverlayWheel {
        shown: Shown::Wheel(WheelKind::Convert),
        items: Vec::new(),
        label: String::new(),
        dark: dark.clone(),
        picked,
        jobs: jobs.clone(),
        app: wake.clone(),
        handle: handle.clone(),
        devices: Arc::default(),
        search: None,
    };
    let mut fonts = egui::FontDefinitions::default();
    egui_phosphor::add_to_fonts(&mut fonts, egui_phosphor::Variant::Regular);
    let started = citrus_wayland::start(Setup {
        wheel: Box::new(wheel),
        panels: vec![Box::new(Toast(jobs.clone())), Box::new(shelf.clone()), Box::new(Bubble(handle.clone()))],
        fonts,
        dark: dark.clone(),
        shortcuts: shortcuts(),
    })?;
    let _ = handle.set(started.clone());
    for on_change in [jobs.on_change(), shelf.on_change()] {
        let handle = started.clone();
        let _ = on_change.set(Box::new(move || handle.refresh()));
    }
    Ok(Link { handle: started, picked: receiver, dark, wake })
}

/// One shortcut per wheel. The keys from Settings go along as the preferred ones; the desktop (or
/// the user, where it asks) has the last word.
fn shortcuts() -> Vec<Shortcut> {
    let trigger = |m: Modifier| match m {
        Modifier::Shift => "SHIFT",
        Modifier::Control => "CTRL",
        Modifier::Alt => "ALT",
        Modifier::Meta => "LOGO",
    };
    WheelKind::ALL
        .into_iter()
        .map(|kind| Shortcut {
            id: kind.id().to_string(),
            description: format!("{} wheel while dragging a file", kind.title()),
            preferred_trigger: Some(trigger(key_of(kind)).to_string()),
        })
        .collect()
}

fn key_of(kind: WheelKind) -> Modifier {
    let s = settings::current();
    match kind {
        WheelKind::Convert => s.convert_modifier,
        WheelKind::Tools => s.tools_modifier,
        WheelKind::Actions => s.actions_modifier,
    }
}

impl OverlayWheel {
    fn show(&mut self, kind: WheelKind, files: &[PathBuf]) {
        self.shown = Shown::Wheel(kind);
        self.items = wheel_items(kind, files, true);
        self.label = file_label(files);
    }

    fn search(&mut self) {
        self.shown = Shown::Devices;
        self.items.clear();
        self.devices.lock().unwrap().clear();
        let (devices, handle) = (self.devices.clone(), self.handle.clone());
        let discovery = Discovery::start(move |found| {
            *devices.lock().unwrap() = found;
            if let Some(handle) = handle.get() {
                handle.refresh();
            }
        });
        self.search = Some((discovery, Instant::now()));
    }

    fn hand_over(&self, pick: Picked) {
        if self.picked.send(pick).is_ok()
            && let Some(app) = self.app.get()
        {
            app.request_repaint();
        }
    }
}

impl citrus_wayland::Wheel for OverlayWheel {
    fn size(&self) -> f32 {
        wheel::SIZE
    }

    fn open(&mut self, shortcut: &str, files: &[PathBuf]) -> bool {
        let Some(kind) = WheelKind::ALL.into_iter().find(|k| k.id() == shortcut) else { return false };
        self.show(kind, files);
        !self.items.is_empty()
    }

    fn slices(&self) -> usize {
        self.items.len()
    }

    fn first_usable(&self) -> usize {
        self.items.iter().position(|i| i.disabled_reason.is_none()).unwrap_or(0)
    }

    fn hit(&self, from_centre: egui::Vec2) -> Option<usize> {
        wheel::hit(from_centre, self.items.len())
    }

    fn paint(&self, painter: &egui::Painter, centre: egui::Pos2, view: View) {
        let searching = self.search.as_ref().map(|(_, since)| since.elapsed());
        let hint = hint(self.shown, view.click, view.click, self.items.is_empty(), searching);
        let hub = Hub { kind: self.shown.id(), title: self.shown.title(), file_label: self.label.clone(), hint };
        let reveal = if settings::current().animate_wheel { Reveal { elapsed: view.elapsed.as_secs_f32() } } else { Reveal::DONE };
        wheel::paint_growing(painter, centre, &slices_of(&self.items), view.highlighted, &hub, self.dark.load(Ordering::Relaxed), reveal);
    }

    fn next_frame(&self, elapsed: Duration) -> Option<Duration> {
        if settings::current().animate_wheel && elapsed < Reveal::length(self.items.len()) {
            return Some(Duration::from_millis(16));
        }
        // "Searching…" gives way to "No devices found".
        let (_, since) = self.search.as_ref().filter(|_| self.items.is_empty())?;
        crate::app::SEARCH_TIME.checked_sub(since.elapsed()).map(|left| left + Duration::from_millis(20))
    }

    fn pick(&mut self, slice: usize, files: &[PathBuf]) -> Outcome {
        let Some(item) = self.items.get(slice).cloned() else { return Outcome::Done };
        if let Some(reason) = item.disabled_reason {
            self.jobs.notice(item.title, reason);
            return Outcome::Refused;
        }
        match self.shown {
            Shown::Wheel(_) if item.nested.is_some() => {
                self.search();
                return Outcome::Nested;
            }
            Shown::Wheel(kind) => self.hand_over(Picked::Item { kind, item, files: files.to_vec() }),
            Shown::Devices => {
                let device = self.devices.lock().unwrap().iter().find(|d| d.info.fingerprint == item.id).cloned();
                if let Some(device) = device {
                    self.hand_over(Picked::Device { device, files: files.to_vec() });
                }
            }
        }
        Outcome::Done
    }

    fn switch(&mut self, to: Switch, files: &[PathBuf]) -> bool {
        let Shown::Wheel(now) = self.shown else { return false };
        let at = WheelKind::ALL.iter().position(|k| *k == now).unwrap_or(0);
        let kind = match to {
            Switch::Next => WheelKind::ALL[(at + 1) % 3],
            Switch::Previous => WheelKind::ALL[(at + 2) % 3],
            Switch::Held(key) => {
                let key = match key {
                    ModifierKey::Shift => Modifier::Shift,
                    ModifierKey::Control => Modifier::Control,
                    ModifierKey::Alt => Modifier::Alt,
                    ModifierKey::Super => Modifier::Meta,
                };
                match WheelKind::ALL.into_iter().find(|k| key_of(*k) == key) {
                    Some(kind) if kind != now => kind,
                    _ => return false,
                }
            }
        };
        self.show(kind, files);
        true
    }

    fn refresh(&mut self, highlighted: Option<usize>) -> Option<usize> {
        if self.shown != Shown::Devices {
            return highlighted;
        }
        // The highlight stays on the same device, wherever it moved to.
        let id = highlighted.and_then(|h| self.items.get(h)).map(|i| i.id.clone());
        self.items = device_items(&self.devices.lock().unwrap());
        self.items.iter().position(|i| Some(&i.id) == id.as_ref())
    }

    fn closed(&mut self) {
        self.search = None;
        self.items.clear();
    }
}

struct Toast(Jobs);

impl Panel for Toast {
    fn corner(&self) -> Corner {
        Corner::BottomRight
    }
    fn width(&self) -> f32 {
        jobs::WIDTH
    }
    fn visible(&self) -> bool {
        !self.0.visible().is_empty()
    }
    fn ui(&mut self, ui: &mut egui::Ui) {
        jobs::ui(ui, &self.0);
    }
}

/// Where the desktop has no global shortcuts, nothing says that a wheel's key went down during a drag.
/// There the files are dropped here first, and the wheel opens on them.
struct Bubble(Arc<OnceLock<Handle>>);

impl Panel for Bubble {
    fn corner(&self) -> Corner {
        Corner::BottomLeft
    }
    fn width(&self) -> f32 {
        64.0
    }
    fn visible(&self) -> bool {
        settings::current().drop_bubble && self.0.get().is_some_and(|h| matches!(h.keys(), Keys::Unavailable(_)))
    }
    fn ui(&mut self, ui: &mut egui::Ui) {
        let (rect, _) = ui.allocate_exact_size(egui::Vec2::splat(64.0), egui::Sense::hover());
        wheel::paint_bubble(ui.painter(), rect.center(), ui.visuals().dark_mode);
    }
    fn takes_drops(&self) -> bool {
        true
    }
    fn dropped(&mut self, files: Vec<PathBuf>) {
        if let Some(handle) = self.0.get() {
            handle.open(WheelKind::Convert.id(), files);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use citrus_wayland::{Wheel, raster};

    fn wheel() -> (OverlayWheel, Receiver<Picked>) {
        let (picked, receiver) = channel();
        let wheel = OverlayWheel {
            shown: Shown::Wheel(WheelKind::Convert),
            items: Vec::new(),
            label: String::new(),
            dark: Arc::new(AtomicBool::new(true)),
            picked,
            jobs: Jobs::default(),
            app: Wake::default(),
            handle: Arc::default(),
            devices: Arc::default(),
            search: None,
        };
        (wheel, receiver)
    }

    /// The overlay's path end to end, minus Wayland: lay a wheel out, paint it with the CPU renderer,
    /// and pick a slice.
    #[test]
    fn the_overlay_wheel_renders_and_picks() {
        let (mut wheel, receiver) = wheel();
        let files = [PathBuf::from("/tmp/photo.png")];
        assert!(!wheel.open("nonsense", &files));
        assert!(wheel.open("tools", &files));
        assert_eq!(wheel.shown, Shown::Wheel(WheelKind::Tools));

        let egui = egui::Context::default();
        let mut fonts = egui::FontDefinitions::default();
        egui_phosphor::add_to_fonts(&mut fonts, egui_phosphor::Variant::Regular);
        egui.set_fonts(fonts);
        let mut textures = raster::Textures::default();
        let side = wheel.size();
        let mut inked = |elapsed| {
            let view = View { highlighted: Some(0), elapsed, click: false };
            let canvas = raster::render(&egui, &mut textures, side, 1.0, |painter, rect| wheel.paint(painter, rect.center(), view));
            assert_eq!(canvas.pixel(1, 1)[3], 0, "the corners stay clear");
            canvas.pixels.iter().filter(|p| p[3] > 0).count()
        };
        // It grows out of the pointer to full size.
        let (small, full) = (inked(Duration::from_millis(40)), inked(Duration::from_secs(1)));
        assert!(full > (side * side) as usize / 3, "{full} pixels drawn");
        assert!(small < full * 3 / 4, "{small} of {full} pixels while growing");
        assert!(wheel.next_frame(Duration::from_millis(40)).is_some());
        assert!(wheel.next_frame(Duration::from_secs(1)).is_none());

        // Straight up from the centre is on a slice; dropping there hands the pick to the app.
        let slice = wheel.hit(egui::vec2(0.0, -(wheel::INNER + wheel::OUTER) / 2.0)).expect("a slice");
        assert_eq!(wheel.pick(slice, &files), Outcome::Done);
        let Ok(Picked::Item { kind, item, files: dropped }) = receiver.try_recv() else { panic!("no pick") };
        assert_eq!((kind, item.id.as_str(), dropped.as_slice()), (WheelKind::Tools, wheel.items[slice].id.as_str(), files.as_slice()));
        assert_eq!(wheel.hit(egui::vec2(0.0, 0.0)), None);
    }

    #[test]
    fn greyed_out_slices_say_why_and_keys_switch_wheels() {
        let (mut wheel, receiver) = wheel();
        let files = [PathBuf::from("/tmp/photo.png")];
        wheel.open("tools", &files);
        let combine = wheel.items.iter().position(|i| i.id == "combine").unwrap();
        assert_eq!(wheel.pick(combine, &files), Outcome::Refused);
        assert!(receiver.try_recv().is_err());
        assert_eq!(wheel.jobs.visible().len(), 1);

        assert!(wheel.switch(Switch::Next, &files));
        assert_eq!(wheel.shown, Shown::Wheel(WheelKind::Actions));
        assert!(wheel.switch(Switch::Previous, &files));
        assert_eq!(wheel.shown, Shown::Wheel(WheelKind::Tools));
        assert!(!wheel.switch(Switch::Held(ModifierKey::Super), &files), "no wheel has that key");
    }

    #[test]
    fn the_highlight_follows_a_device_as_others_appear() {
        let (mut wheel, _receiver) = wheel();
        let device = |name: &str| {
            let mut info = citrus_localsend::our_info(Some(1), None);
            (info.alias, info.fingerprint) = (name.into(), name.into());
            Device { host: "10.0.0.2".into(), port: 1, scheme: "http".into(), info }
        };
        wheel.shown = Shown::Devices;
        *wheel.devices.lock().unwrap() = vec![device("b")];
        assert_eq!(wheel.refresh(None), None);
        *wheel.devices.lock().unwrap() = vec![device("a"), device("b")];
        assert_eq!(wheel.refresh(Some(0)), Some(1));
        assert_eq!(wheel.slices(), 2);
    }
}
