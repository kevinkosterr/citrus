//! The app: one transparent, always-on-top window that is the wheel while one is open, plus the toast,
//! the dialogs and the tray. On Wayland the wheel and the toast are on the overlay instead (see
//! `overlay`) and this window only stands behind the dialogs; where there is no overlay it is also the
//! drop bubble. The flow mirrors `DragMonitor`,
//! `HotKey` and `WheelController` on macOS.

use crate::dialogs::{Dialogs, Prompt};
use crate::editors;
use crate::jobs::Jobs;
use crate::overlay::{Link, Picked};
use crate::settings_view::SettingsWindow;
use crate::shelf::Shelf;
use crate::wheel::{self, Hub, Reveal, Slice};
use citrus_core::settings::{self, Modifier};
use citrus_core::{WheelItem, WheelKind, wheel as wheels};
use citrus_localsend::{Device, Discovery};
use citrus_platform::hotkey::HotKey;
use citrus_platform::{DragWatcher, Mods, actions};
use egui::{Pos2, Vec2};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Shown {
    Wheel(WheelKind),
    /// The nested LocalSend wheel.
    Devices,
}

impl Shown {
    pub fn id(self) -> &'static str {
        match self {
            Shown::Wheel(k) => k.id(),
            Shown::Devices => "devices",
        }
    }
    pub fn title(self) -> &'static str {
        match self {
            Shown::Wheel(k) => k.title(),
            Shown::Devices => "Send to",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    /// Opened during a drag: dropping on a slice picks it.
    Drop,
    /// Opened with files already in hand (bubble, file manager menu, nested wheel): click or keys.
    Click,
}

struct Open {
    shown: Shown,
    files: Vec<PathBuf>,
    items: Vec<WheelItem>,
    highlighted: Option<usize>,
    mode: Mode,
    /// Centre in logical screen points.
    center: Pos2,
    opened: Instant,
    /// Grow in from the centre (the setting, read when the wheel opened).
    animate: bool,
    /// Opened by the keyboard shortcut: a slice is always highlighted, as in keyboard mode on macOS.
    keyboard: bool,
    /// The wheel whose key was held on the last frame; a wheel switches when this changes.
    held: Option<WheelKind>,
}

/// "← → choose · ⏎ apply", as on macOS, with icons for the keys (the text font lacks those glyphs).
static KEYBOARD_HINT: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
    use egui_phosphor::regular::{ARROW_ELBOW_DOWN_LEFT, ARROW_LEFT, ARROW_RIGHT};
    format!("{ARROW_LEFT} {ARROW_RIGHT} choose · {ARROW_ELBOW_DOWN_LEFT} apply")
});

/// A key held when the wheel opens (the shortcut's own Ctrl, say) is not a request to switch wheels.
const HELD_KEY_GRACE: Duration = Duration::from_millis(400);

/// LocalSend devices answer within this, as on macOS.
pub const SEARCH_TIME: Duration = Duration::from_secs(6);

pub struct Options {
    pub demo: Option<(PathBuf, WheelKind, PathBuf)>,
    pub wheel: Option<(WheelKind, Vec<PathBuf>)>,
    /// Started with `--keyboard`.
    pub keyboard: bool,
    /// Set unless this is a demo run; see `instance::claim`.
    pub listener: Option<std::net::TcpListener>,
    /// Wayland with layer-shell: the overlay, which has the wheel and the panels.
    pub overlay: Option<Link>,
    /// Whether the window starts out visible.
    pub visible: bool,
    pub jobs: Jobs,
    pub shelf: Shelf,
}

pub struct CitrusApp {
    watcher: Option<DragWatcher>,
    open: Option<Open>,
    /// The wheel the held key last opened during this drag (re-armed when the key goes up).
    armed_kind: Option<WheelKind>,
    drag_ended_at: Option<Instant>,
    jobs: Jobs,
    shelf: Shelf,
    dialogs: Dialogs,
    /// The LocalSend search, and since when.
    discovery: Option<(Discovery, Instant)>,
    devices: Arc<Mutex<Vec<Device>>>,
    bubble: bool,
    /// Whether the window is visible.
    shown: bool,
    overlay: Option<Link>,
    demo: Option<(PathBuf, u32)>,
    tray: Option<crate::tray::Tray>,
    last_size: Vec2,
    /// Platform cursor from the last poll, in physical pixels.
    cursor: Option<(i32, i32)>,
    instance: Option<crate::instance::Instance>,
    /// The global shortcut (Linux), and the flag its listener raises when the key is pressed.
    hotkey: Option<HotKey>,
    hotkey_pressed: Arc<AtomicBool>,
    /// For Settings.
    hotkey_status: Arc<Mutex<Option<citrus_platform::hotkey::Status>>>,
}

impl CitrusApp {
    pub fn new(cc: &eframe::CreationContext, mut options: Options) -> CitrusApp {
        let mut fonts = egui::FontDefinitions::default();
        egui_phosphor::add_to_fonts(&mut fonts, egui_phosphor::Variant::Regular);
        cc.egui_ctx.set_fonts(fonts);
        let session = citrus_platform::session();
        let wayland = session == citrus_platform::Session::Wayland && options.demo.is_none();
        let overlay = options.overlay.take();
        if let Some(link) = &overlay {
            let _ = link.wake.set(cc.egui_ctx.clone());
        }
        let hotkey_pressed = Arc::new(AtomicBool::new(options.keyboard));
        let hotkey = (cfg!(target_os = "linux") && options.demo.is_none()).then(|| {
            let (pressed, repaint) = (hotkey_pressed.clone(), cc.egui_ctx.clone());
            HotKey::new(move || {
                pressed.store(true, Ordering::Relaxed);
                repaint.request_repaint();
            })
        });
        let mut app = CitrusApp {
            watcher: if options.demo.is_some() || overlay.is_some() { None } else { DragWatcher::new() },
            open: None,
            armed_kind: None,
            drag_ended_at: None,
            jobs: options.jobs,
            shelf: options.shelf,
            dialogs: Dialogs::new(cc.egui_ctx.clone()),
            discovery: None,
            devices: Arc::default(),
            shown: options.visible,
            bubble: wayland && overlay.is_none() && settings::current().drop_bubble,
            overlay,
            demo: None,
            tray: if options.demo.is_some() { None } else { crate::tray::Tray::new() },
            last_size: Vec2::ZERO,
            cursor: None,
            instance: options.listener.take().map(|l| crate::instance::Instance::listen(l, cc.egui_ctx.clone())),
            hotkey,
            hotkey_pressed,
            hotkey_status: Arc::default(),
        };
        let screen_center = |ctx: &egui::Context| ctx.input(|i| i.viewport().monitor_size).map(|s| (s / 2.0).to_pos2()).unwrap_or(Pos2::new(640.0, 400.0));
        if let Some((file, kind, snapshot)) = options.demo {
            let c = screen_center(&cc.egui_ctx);
            app.show(&cc.egui_ctx, Shown::Wheel(kind), vec![file], c, Mode::Click);
            if let Some(o) = &mut app.open {
                o.highlighted = Some(0);
                // CITRUS_DEMO_KEYS=1 renders keyboard mode, as on macOS.
                o.keyboard = std::env::var_os("CITRUS_DEMO_KEYS").is_some();
            }
            app.demo = Some((snapshot, 0));
        } else if let Some((kind, files)) = options.wheel {
            app.open_on(&cc.egui_ctx, kind, files);
        }
        app
    }

    fn open_settings(&self) {
        let overlay = self.overlay.as_ref().map(|link| link.handle.clone());
        self.dialogs.open("settings", SettingsWindow { overlay, hotkey: self.hotkey_status.clone() });
    }

    fn kind_for(mods: Mods) -> Option<WheelKind> {
        let s = settings::current();
        let pairs: [(Modifier, WheelKind); 3] =
            [(s.convert_modifier, WheelKind::Convert), (s.tools_modifier, WheelKind::Tools), (s.actions_modifier, WheelKind::Actions)];
        pairs.into_iter().find(|(m, _)| mods.has(*m)).map(|(_, k)| k)
    }

    fn items_for(&self, shown: Shown, files: &[PathBuf]) -> Vec<WheelItem> {
        match shown {
            Shown::Wheel(k) => wheel_items(k, files, false),
            Shown::Devices => device_items(&self.devices.lock().unwrap()),
        }
    }

    /// Opens a wheel mid-screen on files that are already in hand.
    fn open_on(&mut self, ctx: &egui::Context, kind: WheelKind, files: Vec<PathBuf>) {
        if let Some(link) = &self.overlay {
            link.handle.open(kind.id(), files);
            return;
        }
        let center = ctx.input(|i| i.viewport().monitor_size).map(|s| (s / 2.0).to_pos2()).unwrap_or(Pos2::new(640.0, 400.0));
        self.show(ctx, Shown::Wheel(kind), files, center, Mode::Click);
    }

    fn show(&mut self, ctx: &egui::Context, shown: Shown, files: Vec<PathBuf>, center: Pos2, mode: Mode) {
        let items = self.items_for(shown, &files);
        // Only a wheel that was not already up grows in; switching wheels swaps in place.
        let animate = self.open.is_none() && settings::current().animate_wheel;
        self.open = Some(Open { shown, files, items, highlighted: None, mode, center, opened: Instant::now(), animate, keyboard: false, held: None });
        self.shown = true;
        ctx.send_viewport_cmd(egui::ViewportCommand::Visible(true));
        ctx.send_viewport_cmd(egui::ViewportCommand::Focus);
    }

    /// Opens the Convert wheel on the copied files, driven by the keys: `showForKeyboard` on macOS,
    /// with the clipboard standing in for Finder's selection.
    fn show_for_keyboard(&mut self, ctx: &egui::Context) {
        let files = citrus_platform::selection::copied_files();
        if files.is_empty() {
            self.jobs.notice("Nothing copied", "Copy one or more files in your file manager (Ctrl+C), then press the key again.");
            return;
        }
        if self.overlay.is_some() {
            self.open_on(ctx, WheelKind::Convert, files);
            return;
        }
        let center = self.keyboard_center(ctx);
        self.show(ctx, Shown::Wheel(WheelKind::Convert), files, center, Mode::Click);
        self.enter_keyboard_mode(None);
    }

    /// Under the cursor where the desktop tells us where that is, kept on screen; Wayland does not,
    /// so there the wheel opens in the middle of the screen.
    fn keyboard_center(&self, ctx: &egui::Context) -> Pos2 {
        let screen = ctx.input(|i| i.viewport().monitor_size).unwrap_or(Vec2::new(1280.0, 800.0));
        let middle = (screen / 2.0).to_pos2();
        let half = wheel::SIZE / 2.0;
        match self.cursor {
            Some((x, y)) if citrus_platform::session() != citrus_platform::Session::Wayland => {
                let ppp = ctx.pixels_per_point();
                let p = Pos2::new(x as f32 / ppp, y as f32 / ppp);
                // Only the monitor the window is on is known; leave a cursor on another one alone.
                let on_this_monitor = (0.0..=screen.x).contains(&p.x) && (0.0..=screen.y).contains(&p.y);
                if on_this_monitor && screen.x > wheel::SIZE && screen.y > wheel::SIZE {
                    Pos2::new(p.x.clamp(half, screen.x - half), p.y.clamp(half, screen.y - half))
                } else {
                    p
                }
            }
            _ => middle,
        }
    }

    /// Marks the open wheel as keyboard-driven and highlights its first usable slice.
    fn enter_keyboard_mode(&mut self, held: Option<WheelKind>) {
        if let Some(o) = &mut self.open {
            o.keyboard = true;
            o.held = held;
            o.highlighted = Some(o.items.iter().position(|i| i.disabled_reason.is_none()).unwrap_or(0));
        }
    }

    /// Swaps the open wheel for another one in place (Tab, or holding that wheel's key).
    fn switch(&mut self, ctx: &egui::Context, kind: WheelKind) {
        let Some(open) = &self.open else { return };
        let (files, center, keyboard, held) = (open.files.clone(), open.center, open.keyboard, open.held);
        self.show(ctx, Shown::Wheel(kind), files, center, Mode::Click);
        if keyboard {
            self.enter_keyboard_mode(held);
        } else if let Some(o) = &mut self.open {
            o.held = held;
        }
    }

    /// The window hides itself once nothing needs it, see `logic`.
    fn close(&mut self, ctx: &egui::Context) {
        if self.open.as_ref().is_some_and(|o| o.shown == Shown::Devices) {
            self.discovery = None;
        }
        self.open = None;
        ctx.request_repaint();
    }

    /// Runs the picked slice on `files`.
    fn choose(&mut self, ctx: &egui::Context, index: usize, files: Vec<PathBuf>) {
        let Some(open) = &self.open else { return };
        let Some(item) = open.items.get(index).cloned() else { return };
        let (shown, center) = (open.shown, open.center);
        if let Some(reason) = item.disabled_reason {
            self.jobs.notice(item.title, reason);
            self.close(ctx);
            return;
        }
        match shown {
            Shown::Wheel(_) if item.nested.is_some() => self.start_devices(ctx, files, center),
            Shown::Wheel(kind) => {
                self.close(ctx);
                self.run_item(ctx, kind, item, files);
            }
            Shown::Devices => {
                let device = self.devices.lock().unwrap().iter().find(|d| d.info.fingerprint == item.id).cloned();
                self.close(ctx);
                if let Some(device) = device {
                    self.send(ctx, device, files);
                }
            }
        }
    }

    fn send(&self, ctx: &egui::Context, device: Device, files: Vec<PathBuf>) {
        let dialogs = self.dialogs.clone();
        self.jobs.run(format!("Sending to {}", device.alias()), files.clone(), ctx.clone(), move |p| {
            let pin = || {
                dialogs.ask(|answer| Prompt {
                    title: format!("PIN for {}", device.alias()),
                    message: "This device asks for a PIN before it accepts files.".into(),
                    confirm: "Send",
                    secret: false,
                    text: String::new(),
                    answer,
                })
            };
            citrus_localsend::send(&files, &device, &pin, &|x| p(x)).map(|()| true)
        });
    }

    /// Runs a slice of the wheel `kind`.
    fn run_item(&mut self, ctx: &egui::Context, kind: WheelKind, item: WheelItem, files: Vec<PathBuf>) {
        if item.perform.is_none() {
            self.action(&item, files);
            return;
        }
        let dialogs = self.dialogs.clone();
        self.jobs.run(item.title.clone(), files.clone(), ctx.clone(), move |p| match (kind, item.id.as_str()) {
            (WheelKind::Tools, "crop") => editors::crop(&files, &dialogs, p),
            (WheelKind::Tools, "trim") => editors::trim(&files, &dialogs, p),
            (WheelKind::Tools, "background") => editors::add_background(&files, &dialogs, p),
            (WheelKind::Tools, id @ ("password" | "unlock")) => password(id == "password", &files, &dialogs, p),
            _ => item.run(&files, &|x| p(x)).map(|()| true),
        });
    }

    fn action(&mut self, item: &WheelItem, files: Vec<PathBuf>) {
        let result = match item.id.as_str() {
            "move" => match rfd::FileDialog::new().set_title(format!("Move {} item{} to…", files.len(), if files.len() == 1 { "" } else { "s" })).pick_folder()
            {
                Some(dest) => actions::move_to(&files, &dest).map(|_| true),
                None => Ok(true),
            },
            "float" => {
                self.shelf.show(files);
                Ok(true)
            }
            id => actions::perform(id, &files),
        };
        match result {
            Ok(true) => {}
            Ok(false) => self.jobs.notice(item.title.clone(), "Not available on this platform yet."),
            Err(e) => self.jobs.notice(item.title.clone(), e.to_string()),
        }
    }

    fn start_devices(&mut self, ctx: &egui::Context, files: Vec<PathBuf>, center: Pos2) {
        let devices = self.devices.clone();
        devices.lock().unwrap().clear();
        let repaint = ctx.clone();
        let discovery = Discovery::start(move |found| {
            *devices.lock().unwrap() = found;
            repaint.request_repaint();
        });
        self.discovery = Some((discovery, Instant::now()));
        self.show(ctx, Shown::Devices, files, center, Mode::Click);
    }

    /// Polls the drag watcher, like `DragMonitor.tick`.
    fn track_drag(&mut self, ctx: &egui::Context) -> Option<(i32, i32)> {
        let watcher = self.watcher.as_mut()?;
        let st = watcher.poll();
        if !st.dragging {
            self.armed_kind = None;
            if self.open.as_ref().is_some_and(|o| o.mode == Mode::Drop) {
                // Give a drop on the wheel a moment to land before tearing it down.
                let t = *self.drag_ended_at.get_or_insert_with(Instant::now);
                if t.elapsed() > Duration::from_millis(250) {
                    self.drag_ended_at = None;
                    self.close(ctx);
                }
            }
            return Some(st.cursor);
        }
        self.drag_ended_at = None;
        let ppp = ctx.pixels_per_point();
        let cursor = Pos2::new(st.cursor.0 as f32 / ppp, st.cursor.1 as f32 / ppp);
        match Self::kind_for(st.mods) {
            Some(kind) if self.armed_kind != Some(kind) => {
                self.armed_kind = Some(kind);
                self.show(ctx, Shown::Wheel(kind), st.files.clone(), cursor, Mode::Drop);
            }
            Some(_) => {}
            // Letting go of the key arms it again: pressing it re-shows the wheel under the cursor.
            None => self.armed_kind = None,
        }
        Some(st.cursor)
    }

    fn handle_input(&mut self, ctx: &egui::Context, cursor: Option<(i32, i32)>) {
        let (hovered, dropped, mods, pointer, keys) = ctx.input(|i| {
            let hovered: Vec<PathBuf> = i.raw.hovered_files.iter().filter_map(|f| f.path.clone()).collect();
            let dropped: Vec<PathBuf> = i.raw.dropped_files.iter().map(|f| f.path().to_path_buf()).filter(|p| !p.as_os_str().is_empty()).collect();
            let keys = (
                i.key_pressed(egui::Key::Escape),
                i.key_pressed(egui::Key::Enter),
                i.key_pressed(egui::Key::ArrowRight) || i.key_pressed(egui::Key::ArrowDown),
                i.key_pressed(egui::Key::ArrowLeft) || i.key_pressed(egui::Key::ArrowUp),
                i.key_pressed(egui::Key::Tab).then_some(!i.modifiers.shift),
                i.pointer.primary_clicked(),
            );
            // A pointer resting on a slice must not take the highlight back from the arrow keys.
            let pointer = i.pointer.hover_pos().map(|p| (p, i.pointer.delta() != Vec2::ZERO || i.pointer.any_pressed()));
            (hovered, dropped, i.modifiers, pointer, keys)
        });
        let (esc, enter, next, prev, tab, clicked) = keys;
        let ppp = ctx.pixels_per_point();
        let window_origin = ctx.input(|i| i.viewport().outer_rect.map(|r| r.min)).unwrap_or(Pos2::ZERO);

        // Bubble: files dropped on it open the wheel for the key held at the drop.
        let held = Self::kind_for(Mods { shift: mods.shift, control: mods.ctrl, alt: mods.alt, meta: mods.command && !mods.ctrl });
        if self.open.is_none() && !dropped.is_empty() {
            let kind = held.unwrap_or(WheelKind::Convert);
            let c = window_origin + Vec2::splat(32.0);
            self.show(ctx, Shown::Wheel(kind), dropped, c, Mode::Click);
            return;
        }
        let Some(open) = &mut self.open else { return };

        // Windows: the dragged files arrive when the drag enters the wheel window.
        if open.files.is_empty() && !hovered.is_empty() {
            let shown = open.shown;
            let items = self.items_for(shown, &hovered);
            let open = self.open.as_mut().unwrap();
            open.files = hovered;
            open.items = items;
        }
        let open = self.open.as_mut().unwrap();
        // Where the pointer is relative to the wheel's centre: the platform cursor during a drag (the
        // window gets no pointer events then), egui's pointer otherwise.
        // A demo keeps its highlight wherever the real pointer happens to be.
        let pointer = if self.demo.is_some() { None } else { pointer };
        let (rel, moved) = match (open.mode, cursor, pointer) {
            (Mode::Drop, Some((x, y)), _) => (Some(Pos2::new(x as f32 / ppp, y as f32 / ppp) - open.center), true),
            (_, _, Some((p, moved))) => (Some(p - Pos2::new(wheel::SIZE / 2.0, wheel::SIZE / 2.0)), moved),
            _ => (None, false),
        };
        let n = open.items.len();
        if let Some(rel) = rel
            && moved
        {
            let h = wheel::hit(rel, n);
            if h.is_some() || open.mode == Mode::Drop {
                open.highlighted = h;
            }
        }
        if next && n > 0 {
            open.highlighted = Some(open.highlighted.map_or(0, |h| (h + 1) % n));
        }
        if prev && n > 0 {
            open.highlighted = Some(open.highlighted.map_or(n - 1, |h| (h + n - 1) % n));
        }

        if !dropped.is_empty() {
            match open.highlighted {
                Some(i) => self.choose(ctx, i, dropped),
                None => self.close(ctx),
            }
            return;
        }
        if esc {
            self.close(ctx);
            return;
        }
        if let Some(forward) = tab {
            if let Shown::Wheel(k) = open.shown {
                let i = WheelKind::ALL.iter().position(|w| *w == k).unwrap();
                self.switch(ctx, WheelKind::ALL[(i + if forward { 1 } else { 2 }) % 3]);
            }
            return;
        }
        // Holding another wheel's key switches to it, like `flagsChanged` on macOS: only a key that
        // goes down while the wheel is up counts.
        if open.mode == Mode::Click && held != open.held {
            open.held = held;
            if let (Some(k), Shown::Wheel(cur)) = (held, open.shown)
                && k != cur
                && open.opened.elapsed() > HELD_KEY_GRACE
            {
                self.switch(ctx, k);
                return;
            }
        }
        // Enter on a greyed-out slice says why and leaves the wheel up.
        if enter
            && let Some(item) = open.highlighted.and_then(|i| open.items.get(i))
            && let Some(reason) = &item.disabled_reason
        {
            self.jobs.notice(item.title.clone(), reason.clone());
            return;
        }
        let picked =
            (enter || (clicked && open.mode == Mode::Click && open.opened.elapsed() > Duration::from_millis(150))).then_some(open.highlighted).flatten();
        if let Some(i) = picked {
            let files = open.files.clone();
            self.choose(ctx, i, files);
        } else if clicked && open.mode == Mode::Click && rel.is_some_and(|r| r.length() > wheel::OUTER + 24.0) {
            self.close(ctx);
        }
    }

    fn place_window(&mut self, ctx: &egui::Context) {
        let (size, origin) = match &self.open {
            Some(o) => (Vec2::splat(wheel::SIZE), Some(o.center - Vec2::splat(wheel::SIZE / 2.0))),
            None if self.bubble => (Vec2::splat(64.0), None),
            // Only there because the dialogs need a parent.
            None => (Vec2::splat(1.0), None),
        };
        if size != self.last_size {
            ctx.send_viewport_cmd(egui::ViewportCommand::InnerSize(size));
            self.last_size = size;
        }
        if let Some(origin) = origin {
            ctx.send_viewport_cmd(egui::ViewportCommand::OuterPosition(origin));
        }
    }

    fn draw(&mut self, ui: &mut egui::Ui) {
        let ctx = ui.ctx().clone();
        let dark = ui.style().visuals.dark_mode;
        egui::CentralPanel::default().frame(egui::Frame::NONE).show(ui, |ui| {
            let rect = ui.max_rect();
            let painter = ui.painter();
            match &self.open {
                Some(open) => {
                    let slices = slices_of(&open.items);
                    let file_label = file_label(&open.files);
                    let searching = self.discovery.as_ref().map(|(_, since)| since.elapsed());
                    let hint = hint(open.shown, open.mode == Mode::Click, open.keyboard, open.items.is_empty(), searching);
                    let hub = Hub { kind: open.shown.id(), title: open.shown.title(), file_label, hint };
                    // Demo snapshots are taken a few frames in, so they skip the animation.
                    let reveal = if open.animate && self.demo.is_none() { Reveal { elapsed: open.opened.elapsed().as_secs_f32() } } else { Reveal::DONE };
                    wheel::paint_growing(painter, rect.center(), &slices, open.highlighted, &hub, dark, reveal);
                }
                None if self.bubble => {
                    wheel::paint_bubble(painter, rect.center(), dark);
                    // The bubble is the drag handle for moving it around.
                    let resp = ui.interact(rect, ui.id().with("bubble"), egui::Sense::drag());
                    if resp.drag_started() {
                        ctx.send_viewport_cmd(egui::ViewportCommand::StartDrag);
                    }
                }
                None => {}
            }
        });
    }

    fn snapshot(&mut self, ctx: &egui::Context) {
        let Some((path, frames)) = &mut self.demo else { return };
        *frames += 1;
        if *frames == 8 {
            ctx.send_viewport_cmd(egui::ViewportCommand::Screenshot(egui::UserData::default()));
        }
        let shot = ctx.input(|i| i.raw.events.iter().find_map(|e| if let egui::Event::Screenshot { image, .. } = e { Some(image.clone()) } else { None }));
        if let Some(image) = shot {
            let [w, h] = image.size;
            let bytes: Vec<u8> = image.pixels.iter().flat_map(|c| c.to_array()).collect();
            match citrus_core::convert::save_image(&image::DynamicImage::ImageRgba8(image::RgbaImage::from_raw(w as u32, h as u32, bytes).unwrap()), path, 1.0)
            {
                Ok(()) => println!("Snapshot: {}", path.display()),
                Err(e) => eprintln!("Snapshot failed: {e}"),
            }
            ctx.send_viewport_cmd(egui::ViewportCommand::Close);
        }
    }
}

pub(crate) fn slices_of(items: &[WheelItem]) -> Vec<Slice> {
    items
        .iter()
        .map(|i| Slice {
            id: i.id.clone(),
            title: i.title.clone(),
            subtitle: i.subtitle.clone(),
            symbol: i.symbol.clone(),
            disabled: i.disabled_reason.is_some(),
        })
        .collect()
}

/// The hub's line for what is being acted on.
pub(crate) fn file_label(files: &[PathBuf]) -> String {
    match files.len() {
        0 => String::new(),
        1 => files[0].file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
        n => format!("{n} items"),
    }
}

pub(crate) fn wheel_items(kind: WheelKind, files: &[PathBuf], overlay: bool) -> Vec<WheelItem> {
    if files.is_empty() {
        return Vec::new();
    }
    let mut items = wheels::build(kind, files);
    for item in &mut items {
        // The shelf has to start drags, which only the overlay can.
        if kind == WheelKind::Actions && item.id == "float" && !overlay && item.disabled_reason.is_none() {
            item.disabled_reason = Some("The Float shelf is not available on this desktop yet.".into());
        }
    }
    items
}

pub(crate) fn device_items(devices: &[Device]) -> Vec<WheelItem> {
    devices
        .iter()
        .map(|d| WheelItem {
            id: d.info.fingerprint.clone(),
            title: d.alias().to_string(),
            subtitle: d.info.device_model.clone(),
            symbol: d.symbol().to_string(),
            disabled_reason: None,
            editor: false,
            nested: None,
            perform: None,
        })
        .collect()
}

/// The hub's last line: what to do next. `searching` is how long the LocalSend search has run.
pub(crate) fn hint(shown: Shown, click: bool, keyboard: bool, empty: bool, searching: Option<Duration>) -> Option<&'static str> {
    match shown {
        Shown::Devices if !empty => Some("click a device · esc cancel"),
        Shown::Devices if searching.is_some_and(|t| t >= SEARCH_TIME) => Some("No devices found"),
        Shown::Devices => Some("Searching…"),
        Shown::Wheel(_) if keyboard => Some(KEYBOARD_HINT.as_str()),
        Shown::Wheel(_) if click => Some("click · arrows · enter · tab"),
        Shown::Wheel(_) => None,
    }
}

/// Protects the PDFs with a password asked for here, or takes it off.
fn password(protect: bool, files: &[PathBuf], dialogs: &Dialogs, progress: &(dyn Fn(f64) + Sync)) -> citrus_core::Result<bool> {
    let password = dialogs.ask(|answer| Prompt {
        title: if protect { "Protect PDF" } else { "Unlock PDF" }.into(),
        message: if protect { "Opening the copy will require this password." } else { "Enter the PDF's password to save an unlocked copy." }.into(),
        confirm: if protect { "Protect" } else { "Unlock" },
        secret: true,
        text: String::new(),
        answer,
    });
    let Some(password) = password else { return Ok(false) };
    for file in files {
        if protect {
            citrus_core::tools::pdf::protect(file, &password)?;
        } else {
            citrus_core::tools::pdf::unlock(file, &password)?;
        }
    }
    progress(1.0);
    Ok(true)
}

impl eframe::App for CitrusApp {
    fn clear_color(&self, _visuals: &egui::Visuals) -> [f32; 4] {
        [0.0; 4]
    }

    /// Runs while the window is hidden too, so drags are noticed when no wheel is up.
    fn logic(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        // Drags are polled for; with the overlay only the tray is.
        ctx.request_repaint_after(Duration::from_millis(if self.overlay.is_some() { 100 } else { 16 }));
        if let Some(tray) = &self.tray {
            match tray.poll() {
                Some(crate::tray::Command::Settings) => self.open_settings(),
                Some(crate::tray::Command::Quit) => ctx.send_viewport_cmd(egui::ViewportCommand::Close),
                None => {}
            }
        }
        match self.instance.as_ref().and_then(|i| i.take()) {
            Some(crate::instance::Request::Wheel(kind, files)) if !files.is_empty() => {
                self.open_on(ctx, kind, files);
            }
            Some(crate::instance::Request::Keyboard) => self.hotkey_pressed.store(true, Ordering::Relaxed),
            Some(crate::instance::Request::Settings) => self.open_settings(),
            _ => {}
        }
        if let Some(link) = &self.overlay {
            let theme = if link.dark.load(Ordering::Relaxed) { egui::Theme::Dark } else { egui::Theme::Light };
            if ctx.theme() != theme {
                ctx.set_theme(theme);
            }
            match link.picked.try_recv() {
                Ok(Picked::Item { kind, item, files }) => self.run_item(ctx, kind, item, files),
                Ok(Picked::Device { device, files }) => self.send(ctx, device, files),
                Err(_) => {}
            }
        }
        self.cursor = self.track_drag(ctx);
        if let Some(hotkey) = &mut self.hotkey {
            hotkey.apply(settings::current().hot_key.as_deref());
            *self.hotkey_status.lock().unwrap() = Some(hotkey.status());
        }
        if self.hotkey_pressed.swap(false, Ordering::Relaxed) {
            self.show_for_keyboard(ctx);
        }
        let device_count = self.devices.lock().unwrap().len();
        if self.open.as_ref().is_some_and(|o| o.shown == Shown::Devices && o.items.len() != device_count) {
            let items = self.items_for(Shown::Devices, &[]);
            let open = self.open.as_mut().unwrap();
            open.items = items;
            open.highlighted = open.highlighted.filter(|h| *h < open.items.len());
        }
        // Dialogs and the toast are only drawn while this window, their parent, is there; it is a
        // clear pixel then.
        let toast = self.overlay.is_none() && !self.jobs.visible().is_empty();
        let needed = self.open.is_some() || self.bubble || self.demo.is_some() || self.dialogs.any() || toast;
        if needed != self.shown {
            self.shown = needed;
            ctx.send_viewport_cmd(egui::ViewportCommand::Visible(needed));
        }
    }

    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        self.handle_input(&ctx, self.cursor);
        self.place_window(&ctx);
        self.draw(ui);
        if self.overlay.is_none() {
            crate::jobs::show(&ctx, &self.jobs);
        }
        self.dialogs.show();
        self.snapshot(&ctx);
    }
}
