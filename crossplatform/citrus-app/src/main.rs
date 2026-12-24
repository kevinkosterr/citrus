//! Citrus for Windows and Linux: drag a file, hold a key, drop it on a slice.
//!
//!   citrus-app                         run in the tray
//!   citrus-app --wheel <kind> <file>…  open a wheel on files (file manager menu entries call this)
//!   citrus-app --keyboard              open the Convert wheel on the copied files, driven by the keys
//!                                      (what the global shortcut does; bind a key to it where there is none)
//!   citrus-app --demo <file> <kind> <snapshot.png>   render a wheel to a PNG and quit
//!
//! The headless commands (`--convert`, `--tool`, `--list`) are the `citrus` CLI.

#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod app;
mod dialogs;
mod editors;
mod icons;
mod instance;
mod jobs;
mod overlay;
mod settings_view;
mod shelf;
mod tray;
mod wheel;

use citrus_core::WheelKind;
use std::path::PathBuf;

fn kind(s: &str) -> WheelKind {
    WheelKind::ALL.into_iter().find(|k| k.id() == s).unwrap_or(WheelKind::Convert)
}

/// winit only delivers file drops on X11, so a native Wayland window never receives one and the drop
/// bubble did nothing. Run through XWayland whenever it is there; the compositor hands drags from
/// Wayland apps on to X11 windows.
#[cfg(target_os = "linux")]
fn backend() -> Option<eframe::EventLoopBuilderHook> {
    use winit::platform::x11::EventLoopBuilderExtX11;
    std::env::var_os("DISPLAY")?;
    Some(Box::new(|builder| {
        builder.with_x11();
    }))
}

#[cfg(not(target_os = "linux"))]
fn backend() -> Option<eframe::EventLoopBuilderHook> {
    None
}

fn main() -> eframe::Result {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut options = app::Options {
        demo: None,
        wheel: None,
        keyboard: false,
        listener: None,
        overlay: None,
        visible: false,
        jobs: jobs::Jobs::default(),
        shelf: shelf::Shelf::default(),
    };
    match args.first().map(String::as_str) {
        Some("--demo") if args.len() >= 4 => options.demo = Some((PathBuf::from(&args[1]), kind(&args[2]), PathBuf::from(&args[3]))),
        Some("--wheel") if args.len() >= 3 => options.wheel = Some((kind(&args[1]), args[2..].iter().map(PathBuf::from).collect())),
        Some("--keyboard") => options.keyboard = true,
        Some("--background") | None => {}
        Some(other) => {
            eprintln!("Unknown option {other}. Use the `citrus` command for --convert, --tool and --list.");
            std::process::exit(2);
        }
    }
    // Hand the request to a Citrus that is already running.
    if options.demo.is_none() {
        let launch = match &options.wheel {
            Some((k, files)) => instance::Launch::Wheel(*k, files),
            None if options.keyboard => instance::Launch::Keyboard,
            None => instance::Launch::Plain,
        };
        let Some(listener) = instance::claim(&launch) else { return Ok(()) };
        options.listener = Some(listener);
        let _ = citrus_platform::shell::install();
    }
    if citrus_core::settings::current().launch_at_login && !citrus_platform::autostart::is_enabled() && options.demo.is_none() {
        let _ = citrus_platform::autostart::set(true);
    }
    if options.demo.is_none() && citrus_platform::session() == citrus_platform::Session::Wayland {
        match overlay::start(&options.jobs, &options.shelf) {
            Ok(link) => options.overlay = Some(link),
            Err(e) => eprintln!("Citrus: no wheel while dragging here ({e}); using the drop bubble."),
        }
        // Without the overlay the window is the bubble.
        options.visible = options.overlay.is_none() && citrus_core::settings::current().drop_bubble;
    }
    options.visible |= options.demo.is_some() || (options.overlay.is_none() && options.wheel.is_some());
    let (visible, overlaid) = (options.visible, options.overlay.is_some());
    let mut viewport = egui::ViewportBuilder::default()
        .with_title("Citrus")
        .with_app_id("org.citrus_app.Citrus")
        .with_decorations(false)
        .with_transparent(true)
        .with_always_on_top()
        .with_taskbar(false)
        .with_resizable(false)
        .with_visible(visible)
        .with_drag_and_drop(true)
        .with_inner_size([wheel::SIZE, wheel::SIZE]);
    if overlaid {
        // Everything but the dialogs is on the overlay. Their parent is one clear pixel that the window
        // manager leaves alone, so it neither tiles nor flashes by.
        viewport = viewport.with_override_redirect(true).with_inner_size([1.0, 1.0]);
    }
    let native = eframe::NativeOptions { viewport, event_loop_builder: backend(), ..Default::default() };
    eframe::run_native("Citrus", native, Box::new(move |cc| Ok(Box::new(app::CitrusApp::new(cc, options)))))
}
