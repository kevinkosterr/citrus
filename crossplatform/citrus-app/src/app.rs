//! The app: one transparent, always-on-top window that is the wheel while one is open (and the drop
//! bubble on Wayland), plus the toast, Settings and the tray. The flow mirrors `DragMonitor`,
//! `HotKey` and `WheelController` on macOS.

use crate::jobs::Jobs;
use crate::wheel::{self, Hub, Reveal, Slice};
use citrus_core::settings::{self, Modifier};
use citrus_core::{WheelItem, WheelKind, wheel as wheels};
use citrus_localsend::{Device, Discovery};
use citrus_platform::hotkey::HotKey;
use citrus_platform::{DragWatcher, Mods, actions};
use egui::emath::TSTransform;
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
    fn id(self) -> &'static str {
        match self {
            Shown::Wheel(k) => k.id(),
            Shown::Devices => "devices",
        }
    }
    fn title(self) -> &'static str {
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

pub struct Options {
    pub demo: Option<(PathBuf, WheelKind, PathBuf)>,
    pub wheel: Option<(WheelKind, Vec<PathBuf>)>,
    /// Started with `--keyboard`.
    pub keyboard: bool,
    /// Set unless this is a demo run; see `instance::claim`.
    pub listener: Option<std::net::TcpListener>,
}

pub struct CitrusApp {
    watcher: Option<DragWatcher>,
    open: Option<Open>,
    /// The wheel the held key last opened during this drag (re-armed when the key goes up).
    armed_kind: Option<WheelKind>,
    drag_ended_at: Option<Instant>,
    jobs: Jobs,
    settings_open: bool,
    password: Option<(String, Vec<PathBuf>, String)>,
    discovery: Option<Discovery>,
    devices: Arc<Mutex<Vec<Device>>>,
    bubble: bool,
    /// Wayland with a GlobalShortcuts portal and layer-shell: drags get the wheel from the overlay.
    overlay: Option<crate::drag_wheel::Link>,
    demo: Option<(PathBuf, u32)>,
    tray: Option<crate::tray::Tray>,
    last_size: Vec2,
    /// Platform cursor from the last poll, in physical pixels.
    cursor: Option<(i32, i32)>,
    instance: Option<crate::instance::Instance>,
    /// The global shortcut (Linux), and the flag its listener raises when the key is pressed.
    hotkey: Option<HotKey>,
    hotkey_pressed: Arc<AtomicBool>,
}

impl CitrusApp {
    pub fn new(cc: &eframe::CreationContext, mut options: Options) -> CitrusApp {
        let mut fonts = egui::FontDefinitions::default();
        egui_phosphor::add_to_fonts(&mut fonts, egui_phosphor::Variant::Regular);
        cc.egui_ctx.set_fonts(fonts);
        let session = citrus_platform::session();
        let wayland = session == citrus_platform::Session::Wayland && options.demo.is_none();
        let overlay = if wayland {
            crate::drag_wheel::start(&cc.egui_ctx).map_err(|e| eprintln!("Citrus: no wheel while dragging here ({e}); using the drop bubble.")).ok()
        } else {
            None
        };
        if overlay.is_some() && options.wheel.is_none() {
            // The window was opened for the bubble; without one it stays away until a wheel needs it.
            cc.egui_ctx.send_viewport_cmd(egui::ViewportCommand::Visible(false));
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
            watcher: if options.demo.is_some() { None } else { DragWatcher::new() },
            open: None,
            armed_kind: None,
            drag_ended_at: None,
            jobs: Jobs::default(),
            settings_open: false,
            password: None,
            discovery: None,
            devices: Arc::default(),
            bubble: wayland && overlay.is_none() && settings::current().drop_bubble,
            overlay,
            demo: None,
            tray: if options.demo.is_some() { None } else { crate::tray::Tray::new() },
            last_size: Vec2::ZERO,
            cursor: None,
            instance: options.listener.take().map(|l| crate::instance::Instance::listen(l, cc.egui_ctx.clone())),
            hotkey,
            hotkey_pressed,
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
            let c = screen_center(&cc.egui_ctx);
            app.show(&cc.egui_ctx, Shown::Wheel(kind), files, c, Mode::Click);
        }
        app
    }

    fn kind_for(mods: Mods) -> Option<WheelKind> {
        let s = settings::current();
        let pairs: [(Modifier, WheelKind); 3] =
            [(s.convert_modifier, WheelKind::Convert), (s.tools_modifier, WheelKind::Tools), (s.actions_modifier, WheelKind::Actions)];
        pairs.into_iter().find(|(m, _)| mods.has(*m)).map(|(_, k)| k)
    }

    fn items_for(&self, shown: Shown, files: &[PathBuf]) -> Vec<WheelItem> {
        match shown {
            Shown::Wheel(k) if files.is_empty() => {
                let _ = k;
                Vec::new()
            }
            Shown::Wheel(k) => {
                let mut items = wheels::build(k, files);
                for item in &mut items {
                    if item.disabled_reason.is_none() {
                        item.disabled_reason = unsupported_here(&item.id, k);
                    }
                }
                items
            }
            Shown::Devices => self
                .devices
                .lock()
                .unwrap()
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
                .collect(),
        }
    }

    fn show(&mut self, ctx: &egui::Context, shown: Shown, files: Vec<PathBuf>, center: Pos2, mode: Mode) {
        let items = self.items_for(shown, &files);
        // Only a wheel that was not already up grows in; switching wheels swaps in place.
        let animate = self.open.is_none() && settings::current().animate_wheel;
        self.open = Some(Open { shown, files, items, highlighted: None, mode, center, opened: Instant::now(), animate, keyboard: false, held: None });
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

    fn close(&mut self, ctx: &egui::Context) {
        if self.open.as_ref().is_some_and(|o| o.shown == Shown::Devices) {
            self.discovery = None;
        }
        self.open = None;
        if !self.bubble {
            ctx.send_viewport_cmd(egui::ViewportCommand::Visible(false));
        }
    }

    /// Runs the picked slice on `files`.
    fn choose(&mut self, ctx: &egui::Context, index: usize, files: Vec<PathBuf>) {
        let Some(open) = &self.open else { return };
        let Some(item) = open.items.get(index).cloned() else { return };
        let (shown, center) = (open.shown, open.center);
        self.run_item(ctx, shown, item, files, center);
    }

    /// Runs `item` of the wheel `shown`; `center` is where a nested wheel opens.
    fn run_item(&mut self, ctx: &egui::Context, shown: Shown, item: WheelItem, files: Vec<PathBuf>, center: Pos2) {
        if let Some(reason) = &item.disabled_reason {
            self.jobs.notice(item.title.clone(), reason.clone());
            self.close(ctx);
            return;
        }
        if shown == Shown::Devices {
            let device = self.devices.lock().unwrap().iter().find(|d| d.info.fingerprint == item.id).cloned();
            self.close(ctx);
            if let Some(device) = device {
                self.jobs.run(format!("Sending to {}", device.alias()), ctx.clone(), move |p| {
                    // A PIN prompt needs a window of its own; until then PIN-protected receivers decline.
                    citrus_localsend::send(&files, &device, &|| None, &|x| p(x))
                });
            }
            return;
        }
        if item.nested.is_some() {
            self.start_devices(ctx, files, center);
            return;
        }
        self.close(ctx);
        if item.perform.is_none() {
            self.action(&item, files);
            return;
        }
        if matches!(item.id.as_str(), "password" | "unlock") && shown == Shown::Wheel(WheelKind::Tools) {
            self.password = Some((item.id.clone(), files, String::new()));
            return;
        }
        let title = item.title.clone();
        self.jobs.run(title, ctx.clone(), move |p| item.run(&files, &|x| p(x)));
    }

    fn action(&mut self, item: &WheelItem, files: Vec<PathBuf>) {
        let result = match item.id.as_str() {
            "move" => match rfd::FileDialog::new().set_title(format!("Move {} item{} to…", files.len(), if files.len() == 1 { "" } else { "s" })).pick_folder()
            {
                Some(dest) => actions::move_to(&files, &dest).map(|_| true),
                None => Ok(true),
            },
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
        self.discovery = Some(Discovery::start(move |found| {
            *devices.lock().unwrap() = found;
            repaint.request_repaint();
        }));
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
            None => return,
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
                    let hint = match (open.shown, open.mode, open.items.is_empty()) {
                        (Shown::Devices, _, true) => Some("Searching…"),
                        (Shown::Devices, _, false) => Some("click a device · esc cancel"),
                        (_, Mode::Click, _) if open.keyboard => Some(KEYBOARD_HINT.as_str()),
                        (_, Mode::Click, _) => Some("click · arrows · enter · tab"),
                        _ => None,
                    };
                    let hub = Hub { kind: open.shown.id(), title: open.shown.title(), file_label, hint };
                    // Demo snapshots are taken a few frames in, so they skip the animation.
                    let reveal = if open.animate && self.demo.is_none() { Reveal { elapsed: open.opened.elapsed().as_secs_f32() } } else { Reveal::DONE };
                    // The wheel has its own layer so it can be scaled around its centre as it grows.
                    let layer = egui::LayerId::new(egui::Order::Middle, egui::Id::new("citrus-wheel"));
                    let c = rect.center().to_vec2();
                    let grow = TSTransform::from_translation(c) * TSTransform::from_scaling(reveal.scale()) * TSTransform::from_translation(-c);
                    ctx.set_transform_layer(layer, grow);
                    wheel::paint(&painter.clone().with_layer_id(layer), rect.center(), &slices, open.highlighted, &hub, dark, reveal);
                }
                None if self.bubble => {
                    let c = rect.center();
                    painter.circle(c, 28.0, wheel::highlight(dark).gamma_multiply(4.0), egui::Stroke::new(1.0, wheel::on_accent(dark).gamma_multiply(0.3)));
                    painter.text(
                        c,
                        egui::Align2::CENTER_CENTER,
                        egui_phosphor::regular::ORANGE_SLICE,
                        egui::FontId::proportional(28.0),
                        wheel::on_accent(dark),
                    );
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

    fn password_prompt(&mut self, ctx: &egui::Context) {
        let Some((id, _, buf)) = &mut self.password else { return };
        let protect = id == "password";
        let mut done: Option<bool> = None;
        let builder = egui::ViewportBuilder::default()
            .with_title(if protect { "Protect PDF" } else { "Unlock PDF" })
            .with_inner_size([340.0, 130.0])
            .with_always_on_top()
            .with_resizable(false);
        ctx.show_viewport_immediate(egui::ViewportId::from_hash_of("citrus-password"), builder, |ui, _| {
            egui::CentralPanel::default().show(ui, |ui| {
                ui.label(if protect { "Opening the copy will require this password." } else { "Enter the PDF's password to save an unlocked copy." });
                ui.add(egui::TextEdit::singleline(buf).password(true).desired_width(f32::INFINITY)).request_focus();
                ui.horizontal(|ui| {
                    if ui.button("Cancel").clicked() || ui.input(|i| i.key_pressed(egui::Key::Escape)) {
                        done = Some(false);
                    }
                    if ui.button(if protect { "Protect" } else { "Unlock" }).clicked() || ui.input(|i| i.key_pressed(egui::Key::Enter)) {
                        done = Some(true);
                    }
                });
            });
            if ui.input(|i| i.viewport().close_requested()) {
                done = Some(false);
            }
        });
        let Some(go) = done else { return };
        let (_, files, pw) = self.password.take().unwrap();
        if !go || pw.is_empty() {
            return;
        }
        let title = if protect { "Password" } else { "Remove password" };
        self.jobs.run(title.into(), ctx.clone(), move |p| {
            for f in &files {
                if protect {
                    citrus_core::tools::pdf::protect(f, &pw)?;
                } else {
                    citrus_core::tools::pdf::unlock(f, &pw)?;
                }
            }
            p(1.0);
            Ok(())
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

/// Slices the macOS app has but this build cannot run yet (they need an editor window or a drag
/// source of our own).
pub(crate) fn unsupported_here(id: &str, kind: WheelKind) -> Option<String> {
    match (kind, id) {
        (WheelKind::Tools, "crop" | "trim" | "background") => Some("This editor is not available on Windows and Linux yet.".into()),
        (WheelKind::Actions, "float") => Some("The Float shelf is not available on Windows and Linux yet.".into()),
        _ => None,
    }
}

impl eframe::App for CitrusApp {
    fn clear_color(&self, _visuals: &egui::Visuals) -> [f32; 4] {
        [0.0; 4]
    }

    /// Runs while the window is hidden too, so drags are noticed when no wheel is up.
    fn logic(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        ctx.request_repaint_after(Duration::from_millis(16));
        if let Some(tray) = &self.tray {
            match tray.poll() {
                Some(crate::tray::Command::Settings) => self.settings_open = true,
                Some(crate::tray::Command::Quit) => ctx.send_viewport_cmd(egui::ViewportCommand::Close),
                None => {}
            }
        }
        match self.instance.as_ref().and_then(|i| i.take()) {
            Some(crate::instance::Request::Wheel(kind, files)) if !files.is_empty() => {
                let c = ctx.input(|i| i.viewport().monitor_size).map(|s| (s / 2.0).to_pos2()).unwrap_or(Pos2::new(640.0, 400.0));
                self.show(ctx, Shown::Wheel(kind), files, c, Mode::Click);
            }
            Some(crate::instance::Request::Keyboard) => self.hotkey_pressed.store(true, Ordering::Relaxed),
            Some(crate::instance::Request::Settings) => self.settings_open = true,
            _ => {}
        }
        if let Some(link) = &self.overlay {
            link.dark.store(ctx.theme() == egui::Theme::Dark, std::sync::atomic::Ordering::Relaxed);
            // A slice picked on the overlay; a nested wheel (LocalSend) opens mid-screen in the window.
            if let Ok(pick) = link.picked.try_recv() {
                let c = ctx.input(|i| i.viewport().monitor_size).map(|s| (s / 2.0).to_pos2()).unwrap_or(Pos2::new(640.0, 400.0));
                self.run_item(ctx, Shown::Wheel(pick.kind), pick.item, pick.files, c);
            }
        }
        self.cursor = self.track_drag(ctx);
        if let Some(hotkey) = &mut self.hotkey {
            hotkey.apply(settings::current().hot_key.as_deref());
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
    }

    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        self.handle_input(&ctx, self.cursor);
        self.place_window(&ctx);
        self.draw(ui);
        crate::jobs::show(&ctx, &self.jobs.visible());
        self.password_prompt(&ctx);
        if self.settings_open {
            self.settings_open = crate::settings_view::show(&ctx, self.overlay.is_some(), self.hotkey.as_ref().map(HotKey::status));
        }
        self.snapshot(&ctx);
    }
}
