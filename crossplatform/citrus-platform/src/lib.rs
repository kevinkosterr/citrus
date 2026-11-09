//! The parts of Citrus that differ per operating system: noticing a file drag anywhere on screen,
//! the Actions wheel, the file manager menu, the keyboard shortcut, and opening at login. Everything here is used by `citrus-app`.

pub mod actions;
pub mod autostart;
mod drag;
pub mod hotkey;
pub mod selection;
pub mod shell;

pub use drag::{DragState, DragWatcher, Mods, parse_uri_list};

/// How the wheel gets opened on this desktop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Session {
    /// Windows: polling the mouse and keys works for every app, with no permission.
    Windows,
    /// X11 (also XWayland apps): the drag's data is readable while the drag lasts.
    X11,
    /// Wayland: other apps' drags are private, so the wheel opens from the keyboard shortcut or the drop bubble instead.
    Wayland,
    Other,
}

pub fn session() -> Session {
    if cfg!(windows) {
        Session::Windows
    } else if cfg!(target_os = "linux") {
        let wayland = std::env::var_os("WAYLAND_DISPLAY").is_some() || std::env::var("XDG_SESSION_TYPE").is_ok_and(|t| t == "wayland");
        // Under Wayland, XWayland still shows drags that start in X11 apps; native ones need the bubble.
        if wayland { Session::Wayland } else { Session::X11 }
    } else {
        Session::Other
    }
}
