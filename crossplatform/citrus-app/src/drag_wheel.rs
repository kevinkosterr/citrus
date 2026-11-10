//! The wheel as the Wayland overlay shows it during a drag (see `citrus-wayland`): the same slices and
//! painting as the window's wheel, laid out when the dragged files are known. A pick is handed to the
//! app, which runs it like any other.

use crate::app::{file_label, slices_of, unsupported_here};
use crate::wheel::{self, Hub, Reveal, Slice};
use citrus_core::settings::{self, Modifier};
use citrus_core::{WheelItem, WheelKind, wheel as wheels};
use citrus_wayland::Shortcut;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};

pub struct Picked {
    pub kind: WheelKind,
    pub item: WheelItem,
    pub files: Vec<PathBuf>,
}

pub struct DragWheel {
    kind: WheelKind,
    items: Vec<WheelItem>,
    slices: Vec<Slice>,
    label: String,
    dark: Arc<AtomicBool>,
    picked: Sender<Picked>,
    /// Wakes the app, whose window is hidden, to run the pick.
    app: egui::Context,
}

/// What the app keeps: the picks, and the theme flag it keeps current for the overlay.
pub struct Link {
    pub picked: Receiver<Picked>,
    pub dark: Arc<AtomicBool>,
}

/// Starts the overlay; `Err` says why this desktop cannot have it.
pub fn start(app: &egui::Context) -> Result<Link, String> {
    let (picked, receiver) = channel();
    let dark = Arc::new(AtomicBool::new(app.theme() == egui::Theme::Dark));
    let wheel =
        DragWheel { kind: WheelKind::Convert, items: Vec::new(), slices: Vec::new(), label: String::new(), dark: dark.clone(), picked, app: app.clone() };
    citrus_wayland::start(wheel, shortcuts())?;
    Ok(Link { picked: receiver, dark })
}

/// One shortcut per wheel. The keys from Settings go along as the preferred ones; the desktop (or
/// the user, where it asks) has the last word.
fn shortcuts() -> Vec<Shortcut> {
    let s = settings::current();
    let trigger = |m: Modifier| match m {
        Modifier::Shift => "SHIFT",
        Modifier::Control => "CTRL",
        Modifier::Alt => "ALT",
        Modifier::Meta => "LOGO",
    };
    [(WheelKind::Convert, s.convert_modifier), (WheelKind::Tools, s.tools_modifier), (WheelKind::Actions, s.actions_modifier)]
        .into_iter()
        .map(|(kind, modifier)| Shortcut {
            id: kind.id().to_string(),
            description: format!("{} wheel while dragging a file", kind.title()),
            preferred_trigger: Some(trigger(modifier).to_string()),
        })
        .collect()
}

impl citrus_wayland::Wheel for DragWheel {
    fn fonts(&self) -> egui::FontDefinitions {
        let mut fonts = egui::FontDefinitions::default();
        egui_phosphor::add_to_fonts(&mut fonts, egui_phosphor::Variant::Regular);
        fonts
    }

    fn size(&self) -> f32 {
        wheel::SIZE
    }

    fn open(&mut self, shortcut: &str, files: &[PathBuf]) -> bool {
        let Some(kind) = WheelKind::ALL.into_iter().find(|k| k.id() == shortcut) else { return false };
        let mut items = wheels::build(kind, files);
        for item in &mut items {
            if item.disabled_reason.is_none() {
                item.disabled_reason = unsupported_here(&item.id, kind);
            }
        }
        self.kind = kind;
        self.slices = slices_of(&items);
        self.label = file_label(files);
        self.items = items;
        !self.items.is_empty()
    }

    fn hit(&self, from_centre: egui::Vec2) -> Option<usize> {
        wheel::hit(from_centre, self.items.len())
    }

    fn paint(&self, painter: &egui::Painter, centre: egui::Pos2, highlighted: Option<usize>) {
        let hub = Hub { kind: self.kind.id(), title: self.kind.title(), file_label: self.label.clone(), hint: None };
        wheel::paint(painter, centre, &self.slices, highlighted, &hub, self.dark.load(Ordering::Relaxed), Reveal::DONE);
    }

    fn picked(&mut self, slice: usize, files: Vec<PathBuf>) {
        let Some(item) = self.items.get(slice).cloned() else { return };
        if self.picked.send(Picked { kind: self.kind, item, files }).is_ok() {
            self.app.request_repaint();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use citrus_wayland::{Wheel, raster};

    /// The overlay's path end to end, minus Wayland: lay a wheel out, paint it with the CPU renderer,
    /// and pick a slice.
    #[test]
    fn the_overlay_wheel_renders_and_picks() {
        let ctx = egui::Context::default();
        let (picked, receiver) = channel();
        let mut wheel = DragWheel {
            kind: WheelKind::Convert,
            items: Vec::new(),
            slices: Vec::new(),
            label: String::new(),
            dark: Arc::new(AtomicBool::new(true)),
            picked,
            app: ctx.clone(),
        };
        assert!(!wheel.open("nonsense", &[PathBuf::from("/tmp/photo.png")]));
        assert!(wheel.open("tools", &[PathBuf::from("/tmp/photo.png")]));
        assert_eq!(wheel.kind, WheelKind::Tools);

        let egui = egui::Context::default();
        egui.set_fonts(wheel.fonts());
        let mut textures = raster::Textures::default();
        let side = wheel.size();
        let canvas = raster::render(&egui, &mut textures, side, 1.0, |painter, rect| wheel.paint(painter, rect.center(), Some(0)));
        let inked = canvas.pixels.iter().filter(|p| p[3] > 0).count();
        assert!(inked > canvas.pixels.len() / 3, "{inked} of {} pixels drawn", canvas.pixels.len());
        assert_eq!(canvas.pixel(1, 1)[3], 0, "the corners stay clear");
        if let Some(path) = std::env::var_os("CITRUS_TEST_SNAPSHOT") {
            let bytes: Vec<u8> = canvas.pixels.iter().flat_map(|p| *p).collect();
            image::RgbaImage::from_raw(canvas.width as u32, canvas.height as u32, bytes).unwrap().save(path).unwrap();
        }

        // Straight up from the centre is on a slice; dropping there hands the pick to the app.
        let slice = wheel.hit(egui::vec2(0.0, -(wheel::INNER + wheel::OUTER) / 2.0)).expect("a slice");
        wheel.picked(slice, vec![PathBuf::from("/tmp/photo.png")]);
        let pick = receiver.try_recv().expect("a pick");
        assert_eq!((pick.kind, pick.item.id.as_str()), (WheelKind::Tools, wheel.items[slice].id.as_str()));
        assert_eq!(wheel.hit(egui::vec2(0.0, 0.0)), None);
    }
}
