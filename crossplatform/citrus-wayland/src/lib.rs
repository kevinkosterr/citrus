//! The wheel on Wayland, where another app's drag cannot be watched from outside. Two standard pieces
//! stand in for the polling the other desktops allow:
//!
//! 1. The GlobalShortcuts portal says when a wheel's key goes down and up, whoever has the keyboard.
//! 2. On key down a transparent layer-shell surface covers the screen. Being the surface under the
//!    pointer, it is offered the drag like any drop target: the position, the files (readable before
//!    the drop) and finally the drop itself.
//!
//! The wheel is drawn into that surface where the drag entered it, and dropping on a slice picks it.
//! Nothing here is specific to one compositor; it needs `wlr-layer-shell` and a portal backend with
//! GlobalShortcuts.

pub mod raster;

#[cfg(target_os = "linux")]
mod overlay;
#[cfg(target_os = "linux")]
mod portal;

use std::path::PathBuf;

/// A key the portal is asked to bind, one per wheel.
#[derive(Debug, Clone)]
pub struct Shortcut {
    pub id: String,
    /// Shown by the desktop where the user picks or reviews the keys.
    pub description: String,
    /// In the XDG shortcut format (`SHIFT`, `CTRL+ALT+c`). A wish only: the desktop or the user decides.
    pub preferred_trigger: Option<String>,
}

/// What the overlay shows and reports; implemented by the app, which owns the wheel's look and contents.
pub trait Wheel: Send + 'static {
    fn fonts(&self) -> egui::FontDefinitions;
    /// The side of the square the wheel is painted in, in points.
    fn size(&self) -> f32;
    /// Files are being dragged with this shortcut held: lay the wheel out. False when there is nothing to show.
    fn open(&mut self, shortcut: &str, files: &[PathBuf]) -> bool;
    /// The slice at a point, measured from the wheel's centre.
    fn hit(&self, from_centre: egui::Vec2) -> Option<usize>;
    fn paint(&self, painter: &egui::Painter, centre: egui::Pos2, highlighted: Option<usize>);
    /// The files were dropped on a slice.
    fn picked(&mut self, slice: usize, files: Vec<PathBuf>);
}

/// Starts watching for the shortcuts. `Err` says what this desktop lacks; the caller then falls back
/// to whatever it did before. Asking the user for keys (on desktops that do) happens in the background.
#[cfg(target_os = "linux")]
pub fn start(wheel: impl Wheel, shortcuts: Vec<Shortcut>) -> Result<(), String> {
    let events = overlay::spawn(Box::new(wheel))?;
    let session = portal::Session::create()?;
    session.listen(shortcuts, move |id, down| events.send(overlay::Msg::Key { id, down }).is_ok());
    Ok(())
}

#[cfg(not(target_os = "linux"))]
pub fn start(_wheel: impl Wheel, _shortcuts: Vec<Shortcut>) -> Result<(), String> {
    Err("only Wayland desktops need this".into())
}
