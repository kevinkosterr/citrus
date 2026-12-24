//! Citrus on Wayland, where another app's drag cannot be watched from outside. Two standard pieces
//! stand in for the polling the other desktops allow:
//!
//! 1. The GlobalShortcuts portal says when a wheel's key goes down and up, whoever has the keyboard.
//! 2. On key down a transparent layer-shell surface covers the screen. Being the surface under the
//!    pointer, it is offered the drag like any drop target: the position, the files (readable before
//!    the drop) and finally the drop itself.
//!
//! The wheel is drawn into that surface where the drag entered it, and dropping on a slice picks it.
//! The same overlay shows the wheels that are clicked or driven by the keyboard, and the panels (the
//! toast, the Float shelf), so none of them is a window the compositor would tile or decorate.
//! Nothing here is specific to one compositor; it needs `wlr-layer-shell`, and for drags a portal
//! backend with GlobalShortcuts.

pub mod raster;

#[cfg(target_os = "linux")]
mod overlay;
#[cfg(target_os = "linux")]
mod panel;
#[cfg(target_os = "linux")]
mod portal;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::AtomicBool;
use std::time::Duration;

/// A key the portal is asked to bind, one per wheel.
#[derive(Debug, Clone)]
pub struct Shortcut {
    pub id: String,
    /// Shown by the desktop where the user picks or reviews the keys.
    pub description: String,
    /// In the XDG shortcut format (`SHIFT`, `CTRL+ALT+c`). A wish only: the desktop or the user decides.
    pub preferred_trigger: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModifierKey {
    Shift,
    Control,
    Alt,
    Super,
}

/// A request, from the keyboard, for another wheel in place of the open one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Switch {
    Next,
    Previous,
    /// This key went down.
    Held(ModifierKey),
}

/// What picking a slice led to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// It runs; the wheel closes.
    Done,
    /// The slice is greyed out. A drop closes the wheel, a key press leaves it up.
    Refused,
    /// The wheel now shows other slices, to be clicked.
    Nested,
}

/// The state of the wheel at one moment, for painting it.
#[derive(Debug, Clone, Copy)]
pub struct View {
    pub highlighted: Option<usize>,
    /// Since the wheel opened.
    pub elapsed: Duration,
    /// Clicked or driven by the keys, rather than dropped on.
    pub click: bool,
}

/// What the overlay shows and reports; implemented by the app, which owns the wheel's look and contents.
pub trait Wheel: Send + 'static {
    /// The side of the square the wheel is painted in, in points.
    fn size(&self) -> f32;
    /// Lay the wheel `shortcut` out for these files. False when there is nothing to show.
    fn open(&mut self, shortcut: &str, files: &[PathBuf]) -> bool;
    /// How many slices there are.
    fn slices(&self) -> usize;
    /// The slice the keyboard starts on.
    fn first_usable(&self) -> usize;
    /// The slice at a point, measured from the wheel's centre.
    fn hit(&self, from_centre: egui::Vec2) -> Option<usize>;
    fn paint(&self, painter: &egui::Painter, centre: egui::Pos2, view: View);
    /// When the wheel has to be painted again without anything having happened, for animations.
    fn next_frame(&self, elapsed: Duration) -> Option<Duration>;
    /// A slice was dropped on, clicked or confirmed with Enter.
    fn pick(&mut self, slice: usize, files: &[PathBuf]) -> Outcome;
    /// Swap in another wheel for the same files. False leaves things as they are.
    fn switch(&mut self, to: Switch, files: &[PathBuf]) -> bool;
    /// `Handle::refresh` was called: take up the new slices, and say where the highlight went.
    fn refresh(&mut self, highlighted: Option<usize>) -> Option<usize>;
    /// The wheel is gone, however it closed.
    fn closed(&mut self);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Corner {
    TopRight,
    BottomLeft,
    BottomRight,
}

/// A small surface in a corner of the screen, above the windows. It is as high as its contents.
pub trait Panel: Send + 'static {
    fn corner(&self) -> Corner;
    fn width(&self) -> f32;
    fn visible(&self) -> bool;
    fn ui(&mut self, ui: &mut egui::Ui);
    /// Files the user started dragging out of the panel in the last `ui`.
    fn dragged_out(&mut self) -> Option<Vec<PathBuf>> {
        None
    }
    fn takes_drops(&self) -> bool {
        false
    }
    fn dropped(&mut self, _files: Vec<PathBuf>) {}
}

/// What the app hands over at the start.
pub struct Setup {
    pub wheel: Box<dyn Wheel>,
    pub panels: Vec<Box<dyn Panel>>,
    pub fonts: egui::FontDefinitions,
    /// Whether to draw for a dark desktop. Kept in step with the desktop's colour scheme.
    pub dark: Arc<AtomicBool>,
    pub shortcuts: Vec<Shortcut>,
}

/// The running overlay. Dropping every handle ends it.
#[derive(Clone)]
pub struct Handle {
    #[cfg(target_os = "linux")]
    events: overlay::Events,
    #[cfg(target_os = "linux")]
    keys: Arc<std::sync::Mutex<portal::Keys>>,
}

/// What became of the wheel keys.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Keys {
    /// The desktop may be asking the user for them.
    Asking,
    /// Shortcut id and the desktop's name for its keys. Shortcuts the user skipped are missing.
    Bound(Vec<(String, String)>),
    Unavailable(String),
}

#[cfg(target_os = "linux")]
impl Handle {
    /// Opens a wheel mid-screen, driven by the keyboard or the mouse.
    pub fn open(&self, shortcut: &str, files: Vec<PathBuf>) {
        let _ = self.events.send(overlay::Msg::Open { id: shortcut.to_string(), files });
    }

    /// The wheel's slices or a panel's contents changed.
    pub fn refresh(&self) {
        let _ = self.events.send(overlay::Msg::Refresh);
    }

    /// Whether a drag can open the wheel here, which takes the GlobalShortcuts portal.
    pub fn keys(&self) -> Keys {
        self.keys.lock().unwrap().state.clone()
    }

    /// Has the desktop ask for new keys. False when it cannot.
    pub fn change_keys(&self) -> bool {
        let session = self.keys.lock().unwrap().session.clone();
        session.is_some_and(|s| s.configure())
    }
}

/// Never constructed: `start` fails here.
#[cfg(not(target_os = "linux"))]
impl Handle {
    pub fn open(&self, _shortcut: &str, _files: Vec<PathBuf>) {}
    pub fn refresh(&self) {}
    pub fn keys(&self) -> Keys {
        Keys::Unavailable(String::new())
    }
    pub fn change_keys(&self) -> bool {
        false
    }
}

/// Starts the overlay. `Err` says what this desktop lacks; the caller then falls back to windows. The
/// keys may still turn out unavailable (`Handle::keys`), which only costs the wheel during a drag.
#[cfg(target_os = "linux")]
pub fn start(setup: Setup) -> Result<Handle, String> {
    let Setup { wheel, panels, fonts, dark, shortcuts } = setup;
    let events = overlay::spawn(wheel, panels, fonts, dark.clone())?;
    portal::follow_colour_scheme(dark, events.clone());
    let keys = Arc::new(std::sync::Mutex::new(portal::Keys { state: Keys::Asking, session: None }));
    match portal::Session::create() {
        Ok(session) => session.listen(shortcuts, keys.clone(), events.clone()),
        Err(e) => {
            keys.lock().unwrap().state = Keys::Unavailable(e);
            let _ = events.send(overlay::Msg::Refresh);
        }
    }
    Ok(Handle { events, keys })
}

#[cfg(not(target_os = "linux"))]
pub fn start(_setup: Setup) -> Result<Handle, String> {
    Err("only Wayland desktops need this".into())
}
