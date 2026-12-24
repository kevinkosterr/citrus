//! The surface that covers the screen while a wheel's key is held or a wheel is up.
//!
//! It is a `wlr-layer-shell` surface on the overlay layer, transparent and as large as the output, so
//! a drag under way enters it on the pointer's next move. From then on it is an ordinary drop target:
//! `wl_data_device` reports where the drag is, the offer hands over the file list before the drop, and
//! the drop itself picks the slice under it. The wheel lives in a subsurface placed where the drag
//! came in; once it is up, only the wheel's square takes input, so the drag can leave it for the
//! windows underneath.
//!
//! A wheel that is not dropped on (LocalSend's devices, the keyboard shortcut) uses the same surface:
//! it then takes the whole screen's clicks and the keyboard until a slice is picked or it is dismissed.

use crate::panel::PanelSurface;
use crate::{ModifierKey, Outcome, Panel, Switch, View, Wheel, raster};
use smithay_client_toolkit::compositor::{CompositorHandler, CompositorState, Region};
use smithay_client_toolkit::data_device_manager::data_device::{DataDevice, DataDeviceHandler};
use smithay_client_toolkit::data_device_manager::data_offer::{DataOfferHandler, DragOffer, receive_to_fd};
use smithay_client_toolkit::data_device_manager::data_source::{DataSourceHandler, DragSource};
use smithay_client_toolkit::data_device_manager::{DataDeviceManagerState, WritePipe};
use smithay_client_toolkit::output::{OutputHandler, OutputState};
use smithay_client_toolkit::reexports::calloop::EventLoop;
use smithay_client_toolkit::reexports::calloop::channel::{self, Event, Sender};
use smithay_client_toolkit::reexports::calloop_wayland_source::WaylandSource;
use smithay_client_toolkit::reexports::client::globals::registry_queue_init;
use smithay_client_toolkit::reexports::client::protocol::wl_data_device::WlDataDevice;
use smithay_client_toolkit::reexports::client::protocol::wl_data_device_manager::DndAction;
use smithay_client_toolkit::reexports::client::protocol::wl_data_source::WlDataSource;
use smithay_client_toolkit::reexports::client::protocol::wl_subsurface::WlSubsurface;
use smithay_client_toolkit::reexports::client::protocol::{wl_keyboard, wl_output, wl_pointer, wl_seat, wl_shm, wl_surface};
use smithay_client_toolkit::reexports::client::{Connection, Dispatch, QueueHandle, WEnum};
use smithay_client_toolkit::registry::{ProvidesRegistryState, RegistryState};
use smithay_client_toolkit::seat::pointer::{CursorIcon, PointerData, PointerEvent, PointerEventKind, PointerHandler, ThemeSpec, ThemedPointer};
use smithay_client_toolkit::seat::{Capability, SeatHandler, SeatState};
use smithay_client_toolkit::shell::WaylandSurface;
use smithay_client_toolkit::shell::wlr_layer::{Anchor, KeyboardInteractivity, Layer, LayerShell, LayerShellHandler, LayerSurface, LayerSurfaceConfigure};
use smithay_client_toolkit::shm::slot::{Buffer, SlotPool};
use smithay_client_toolkit::shm::{Shm, ShmHandler};
use smithay_client_toolkit::subcompositor::SubcompositorState;
use smithay_client_toolkit::{
    delegate_compositor, delegate_data_device, delegate_layer, delegate_output, delegate_pointer, delegate_registry, delegate_seat, delegate_shm,
    delegate_subcompositor, registry_handlers,
};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

const URI_LIST: &str = "text/uri-list";
/// How long the wheel stays up once the drag has left it. Wayland does not say what became of the
/// drag out there, so it cannot stay for as long as the drag lasts, as it does on macOS.
const LINGER: Duration = Duration::from_millis(1500);
/// evdev's code for the left mouse button.
const LEFT: u32 = 0x110;

pub type Events = Sender<Msg>;

pub enum Msg {
    /// A shortcut went down or up (from the portal).
    Key { id: String, down: bool },
    /// The file list of drag number `drag` was read.
    Files { drag: u64, files: Vec<PathBuf> },
    /// Open a wheel to be clicked or driven by the keyboard.
    Open { id: String, files: Vec<PathBuf> },
    /// The slices, a panel's contents or the colours changed.
    Refresh,
}

fn text(error: impl std::fmt::Display) -> String {
    error.to_string()
}

/// Connects to the compositor on a thread of its own and returns once it is known to have what the
/// overlay needs. The thread ends when every sender is gone.
pub fn spawn(wheel: Box<dyn Wheel>, panels: Vec<Box<dyn Panel>>, fonts: egui::FontDefinitions, dark: Arc<AtomicBool>) -> Result<Events, String> {
    let (ready, started) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("citrus-overlay".into())
        .spawn(move || {
            if let Err(e) = run(wheel, panels, fonts, dark, &ready) {
                // Before the hand-over this reaches `spawn`; after it, nobody listens any more.
                if ready.send(Err(e.clone())).is_err() {
                    eprintln!("Citrus: the drag overlay stopped: {e}");
                }
            }
        })
        .map_err(text)?;
    started.recv().map_err(|_| "the overlay thread died".to_string())?
}

fn run(
    wheel: Box<dyn Wheel>,
    panels: Vec<Box<dyn Panel>>,
    fonts: egui::FontDefinitions,
    dark: Arc<AtomicBool>,
    ready: &std::sync::mpsc::Sender<Result<Events, String>>,
) -> Result<(), String> {
    let conn = Connection::connect_to_env().map_err(text)?;
    let (globals, queue) = registry_queue_init::<App>(&conn).map_err(text)?;
    let qh = queue.handle();
    let compositor = CompositorState::bind(&globals, &qh).map_err(text)?;
    let subcompositor = SubcompositorState::bind(compositor.wl_compositor().clone(), &globals, &qh).map_err(text)?;
    let layer_shell = LayerShell::bind(&globals, &qh).map_err(|_| "this compositor has no wlr-layer-shell".to_string())?;
    let shm = Shm::bind(&globals, &qh).map_err(text)?;
    let data = DataDeviceManagerState::bind(&globals, &qh).map_err(text)?;
    let pool = SlotPool::new(4096, &shm).map_err(text)?;

    let mut event_loop: EventLoop<App> = EventLoop::try_new().map_err(text)?;
    let (events, incoming) = channel::channel();
    WaylandSource::new(conn, queue).insert(event_loop.handle()).map_err(text)?;
    event_loop
        .handle()
        .insert_source(incoming, |event, _, app: &mut App| match event {
            Event::Msg(msg) => app.message(msg),
            Event::Closed => app.exit = true,
        })
        .map_err(text)?;

    let egui = egui::Context::default();
    egui.set_fonts(fonts.clone());
    let mut app = App {
        registry: RegistryState::new(&globals),
        seats: SeatState::new(&globals, &qh),
        outputs: OutputState::new(&globals, &qh),
        compositor,
        subcompositor,
        layer_shell,
        shm,
        data,
        pool,
        qh,
        events: events.clone(),
        devices: Vec::new(),
        pointers: Vec::new(),
        keyboards: Vec::new(),
        wheel,
        panels: panels.into_iter().map(|p| PanelSurface::new(p, fonts.clone())).collect(),
        dark,
        egui,
        textures: raster::Textures::default(),
        held: None,
        shift: false,
        overlay: None,
        up: None,
        drag: None,
        drags: 0,
        panel_drop: None,
        outgoing: None,
        exit: false,
    };
    ready.send(Ok(events)).map_err(text)?;
    while !app.exit {
        let wait = app.next_deadline().map(|at| at.saturating_duration_since(Instant::now()));
        event_loop.dispatch(wait, &mut app).map_err(text)?;
        app.tick();
    }
    Ok(())
}

struct Overlay {
    layer: LayerSurface,
    /// The wheel's own surface, a child of the layer surface.
    wheel: wl_surface::WlSurface,
    placement: WlSubsurface,
    scale: i32,
    /// The output's, once the compositor has said so.
    size: Option<(i32, i32)>,
    /// Kept so the compositor's copies stay valid while they are shown.
    backdrop: Option<Buffer>,
    picture: Option<Buffer>,
}

/// The wheel that is showing.
struct Up {
    files: Vec<PathBuf>,
    /// `None` until the overlay's size is known, when it opens mid-screen.
    centre: Option<(f64, f64)>,
    highlighted: Option<usize>,
    opened: Instant,
    /// Clicked or driven by the keyboard. The drag that opened it, if any, is over.
    click: bool,
    /// When the drag left it.
    left: Option<Instant>,
}

/// A drag that came onto the overlay.
struct Drag {
    number: u64,
    /// Where it is now, in the overlay's coordinates.
    pointer: (f64, f64),
    files: Option<Vec<PathBuf>>,
}

/// A drag of files over a panel that takes them.
struct PanelDrop {
    panel: usize,
    number: u64,
    files: Option<Vec<PathBuf>>,
    /// Set by the drop, which can come before the file list has been read.
    dropped: Option<DragOffer>,
}

/// A drag the user started from a panel.
struct Outgoing {
    source: DragSource,
    files: Vec<PathBuf>,
}

struct App {
    registry: RegistryState,
    seats: SeatState,
    outputs: OutputState,
    compositor: CompositorState,
    subcompositor: SubcompositorState,
    layer_shell: LayerShell,
    shm: Shm,
    data: DataDeviceManagerState,
    pool: SlotPool,
    qh: QueueHandle<App>,
    events: Events,
    devices: Vec<(wl_seat::WlSeat, DataDevice)>,
    pointers: Vec<(wl_seat::WlSeat, ThemedPointer<PointerData>)>,
    keyboards: Vec<(wl_seat::WlSeat, wl_keyboard::WlKeyboard)>,
    wheel: Box<dyn Wheel>,
    panels: Vec<PanelSurface>,
    dark: Arc<AtomicBool>,
    egui: egui::Context,
    textures: raster::Textures,
    /// The shortcut that is down.
    held: Option<String>,
    /// Shift, as the keyboard-driven wheel sees it.
    shift: bool,
    overlay: Option<Overlay>,
    up: Option<Up>,
    drag: Option<Drag>,
    drags: u64,
    panel_drop: Option<PanelDrop>,
    outgoing: Option<Outgoing>,
    exit: bool,
}

impl App {
    fn message(&mut self, msg: Msg) {
        match msg {
            Msg::Key { id, down: true } => {
                self.held = Some(id);
                if self.up.as_ref().is_some_and(|up| up.click) {
                    // No drag can be under way: this wheel has the pointer.
                } else if self.drag.as_ref().is_some_and(|d| d.files.is_some()) {
                    // Another wheel's key during the same drag: swap it in under the pointer.
                    self.show_wheel();
                } else if self.drag.is_none() {
                    // Start over, also when a wheel the drag has left is still up: a new surface
                    // covers the whole screen, so the drag comes onto it wherever it is.
                    self.unmap();
                    self.map(false);
                }
            }
            Msg::Key { id, down: false } => {
                if self.held.as_deref() == Some(id.as_str()) {
                    self.held = None;
                    // A wheel that is up stays; an overlay still waiting for a drag goes with the key.
                    if self.up.is_none() {
                        self.unmap();
                    }
                }
            }
            Msg::Files { drag, files } => self.files_read(drag, files),
            Msg::Open { id, files } => {
                self.unmap();
                if self.wheel.open(&id, &files) {
                    let highlighted = Some(self.wheel.first_usable());
                    self.up = Some(Up { files, centre: None, highlighted, opened: Instant::now(), click: true, left: None });
                    self.map(true);
                }
            }
            Msg::Refresh => {
                if let Some(up) = self.up.as_mut() {
                    up.highlighted = self.wheel.refresh(up.highlighted);
                    self.render();
                }
                for panel in &mut self.panels {
                    panel.due = Some(Instant::now());
                }
            }
        }
    }

    fn files_read(&mut self, number: u64, files: Vec<PathBuf>) {
        if let Some(over) = self.panel_drop.as_mut().filter(|p| p.number == number) {
            over.files = Some(files);
            self.finish_panel_drop();
            return;
        }
        let Some(drag) = self.drag.as_mut().filter(|d| d.number == number) else { return };
        if files.is_empty() {
            // Links or text, not files: none of our business.
            self.unmap();
            return;
        }
        // The drag may just be back on the wheel it opened.
        let back = self.up.as_ref().is_some_and(|up| up.files == files);
        drag.files = Some(files);
        if !back {
            self.show_wheel();
        }
    }

    /// The highest scale among the outputs, for a surface that is not on one yet.
    fn output_scale(&self) -> i32 {
        self.outputs.outputs().filter_map(|o| self.outputs.info(&o)).map(|i| i.scale_factor).max().unwrap_or(1).max(1)
    }

    /// Covers the output with a transparent surface. It gets its size, and its first buffer, in `configure`.
    fn map(&mut self, keyboard: bool) {
        let surface = self.compositor.create_surface(&self.qh);
        let layer = self.layer_shell.create_layer_surface(&self.qh, surface, Layer::Overlay, Some("citrus-wheel"), None);
        layer.set_anchor(Anchor::TOP | Anchor::BOTTOM | Anchor::LEFT | Anchor::RIGHT);
        layer.set_exclusive_zone(-1);
        layer.set_keyboard_interactivity(if keyboard { KeyboardInteractivity::Exclusive } else { KeyboardInteractivity::None });
        layer.set_size(0, 0);
        let (placement, wheel) = self.subcompositor.create_subsurface(layer.wl_surface().clone(), &self.qh);
        // The wheel's surface takes no input of its own: every event lands on the layer surface, in
        // one coordinate space.
        if let Ok(nothing) = Region::new(&self.compositor) {
            wheel.set_input_region(Some(nothing.wl_region()));
        }
        wheel.commit();
        layer.commit();
        self.overlay = Some(Overlay { layer, wheel, placement, scale: self.output_scale(), size: None, backdrop: None, picture: None });
    }

    fn unmap(&mut self) {
        self.drag = None;
        if self.up.take().is_some() {
            self.wheel.closed();
        }
        if let Some(overlay) = self.overlay.take() {
            overlay.placement.destroy();
            overlay.wheel.destroy();
            // Dropping the layer surface destroys it and its `wl_surface`.
        }
    }

    /// The wheel's centre for a pointer at (x, y): there, unless part of the wheel would be off screen.
    fn on_screen(&self, (x, y): (f64, f64)) -> (f64, f64) {
        let side = f64::from(self.wheel.size());
        let clamp = |v: f64, extent: i32| if f64::from(extent) > side { v.clamp(side / 2.0, f64::from(extent) - side / 2.0) } else { v };
        self.overlay.as_ref().and_then(|o| o.size).map_or((x, y), |(w, h)| (clamp(x, w), clamp(y, h)))
    }

    /// Lays the held wheel out for the drag's files and puts it under the pointer.
    fn show_wheel(&mut self) {
        let (Some(id), Some(drag)) = (self.held.clone(), self.drag.as_ref()) else { return };
        let (Some(files), pointer) = (drag.files.clone(), drag.pointer) else { return };
        if self.overlay.is_none() || !self.wheel.open(&id, &files) {
            self.unmap();
            return;
        }
        let centre = self.on_screen(pointer);
        // Only a wheel that was not already up grows in; switching wheels swaps in place.
        let opened = self.up.as_ref().map_or_else(Instant::now, |up| up.opened);
        let highlighted = self.wheel.hit(egui::vec2((pointer.0 - centre.0) as f32, (pointer.1 - centre.1) as f32));
        self.up = Some(Up { files, centre: Some(centre), highlighted, opened, click: false, left: None });
        self.take_input(false);
        self.render();
    }

    /// Takes input on the wheel's square only, so the drag can go elsewhere, or on the whole screen.
    fn take_input(&self, everywhere: bool) {
        let (Some(overlay), Some((x, y))) = (&self.overlay, self.up.as_ref().and_then(|up| up.centre)) else { return };
        let surface = overlay.layer.wl_surface();
        if everywhere {
            surface.set_input_region(None);
        } else if let Ok(square) = Region::new(&self.compositor) {
            let side = f64::from(self.wheel.size());
            square.add((x - side / 2.0).round() as i32, (y - side / 2.0).round() as i32, side.ceil() as i32, side.ceil() as i32);
            surface.set_input_region(Some(square.wl_region()));
        }
    }

    /// The drop is done, but its slice opened another wheel: keep it up, now for clicks and keys.
    fn become_clickable(&mut self) {
        if let Some(up) = &mut self.up {
            up.click = true;
            up.highlighted = None;
            up.left = None;
        }
        self.take_input(true);
        if let Some(overlay) = &self.overlay {
            overlay.layer.set_keyboard_interactivity(KeyboardInteractivity::Exclusive);
        }
        self.render();
    }

    fn render(&mut self) {
        let (Some(overlay), Some(up)) = (self.overlay.as_mut(), self.up.as_ref()) else { return };
        let Some((x, y)) = up.centre else { return };
        let (side, scale) = (self.wheel.size(), overlay.scale.max(1));
        let view = View { highlighted: up.highlighted, elapsed: up.opened.elapsed(), click: up.click };
        let wheel = &self.wheel;
        let canvas = raster::render(&self.egui, &mut self.textures, side, scale as f32, |painter, rect| wheel.paint(painter, rect.center(), view));
        let pixels = canvas.width as i32;
        let Ok((buffer, bytes)) = self.pool.create_buffer(pixels, pixels, pixels * 4, wl_shm::Format::Argb8888) else { return };
        canvas.write_argb8888(bytes);
        if buffer.attach_to(&overlay.wheel).is_err() {
            return;
        }
        overlay.wheel.set_buffer_scale(scale);
        overlay.wheel.damage_buffer(0, 0, pixels, pixels);
        overlay.placement.set_position((x - f64::from(side) / 2.0).round() as i32, (y - f64::from(side) / 2.0).round() as i32);
        overlay.wheel.commit();
        overlay.picture = Some(buffer);
        // A subsurface's state is applied with its parent's.
        overlay.layer.commit();
    }

    /// Highlights the slice at a point of the overlay.
    fn point_at(&mut self, x: f64, y: f64) {
        let Some(up) = self.up.as_mut() else { return };
        let Some((cx, cy)) = up.centre else { return };
        let highlighted = self.wheel.hit(egui::vec2((x - cx) as f32, (y - cy) as f32));
        if highlighted != up.highlighted {
            up.highlighted = highlighted;
            self.render();
        }
    }

    /// Runs the highlighted slice of a wheel that is clicked or driven by the keyboard.
    fn pick(&mut self, clicked: bool) {
        let Some(up) = &self.up else { return };
        let Some(slice) = up.highlighted.filter(|h| *h < self.wheel.slices()) else {
            // A click beside the wheel dismisses it.
            if clicked {
                self.unmap();
            }
            return;
        };
        let files = up.files.clone();
        match self.wheel.pick(slice, &files) {
            Outcome::Done => self.unmap(),
            Outcome::Refused => {}
            Outcome::Nested => self.become_clickable(),
        }
    }

    /// A key went down while a wheel has the keyboard; `code` is evdev's.
    fn key(&mut self, code: u32) {
        let Some(up) = self.up.as_mut().filter(|up| up.click) else { return };
        let n = self.wheel.slices();
        let step = |up: &mut Up, by: usize| up.highlighted = Some(up.highlighted.map_or(0, |h| (h + by) % n));
        let switch = match code {
            1 => return self.unmap(),           // Escape
            28 | 96 => return self.pick(false), // Enter
            105 | 103 if n > 0 => {
                step(up, n - 1); // ← ↑
                return self.render();
            }
            106 | 108 if n > 0 => {
                step(up, 1); // → ↓
                return self.render();
            }
            15 if self.shift => Switch::Previous,
            15 => Switch::Next,
            42 | 54 => {
                self.shift = true;
                Switch::Held(ModifierKey::Shift)
            }
            29 | 97 => Switch::Held(ModifierKey::Control),
            56 | 100 => Switch::Held(ModifierKey::Alt),
            125 | 126 => Switch::Held(ModifierKey::Super),
            _ => return,
        };
        if self.wheel.switch(switch, &up.files) {
            up.highlighted = Some(self.wheel.first_usable());
            self.render();
        }
    }

    /// When something has to happen without an event.
    fn next_deadline(&self) -> Option<Instant> {
        let up = self.up.as_ref();
        let leaves = up.and_then(|up| up.left).filter(|_| self.held.is_none()).map(|at| at + LINGER);
        let frame = up.filter(|up| up.centre.is_some()).and_then(|up| Some(Instant::now() + self.wheel.next_frame(up.opened.elapsed())?));
        self.panels.iter().filter_map(|p| p.due).chain(leaves).chain(frame).min()
    }

    fn tick(&mut self) {
        let now = Instant::now();
        // While the key is held the wheel waits for the drag to come back.
        if self.held.is_none() && self.up.as_ref().and_then(|up| up.left).is_some_and(|at| now >= at + LINGER) {
            self.unmap();
        }
        if self.up.as_ref().is_some_and(|up| up.centre.is_some() && self.wheel.next_frame(up.opened.elapsed()).is_some()) {
            self.render();
        }
        let (dark, scale) = (self.dark.load(Ordering::Relaxed), self.output_scale());
        for i in 0..self.panels.len() {
            if self.panels[i].due.is_some_and(|at| now >= at) {
                self.panels[i].update(&self.compositor, &self.layer_shell, &mut self.pool, &self.qh, dark, scale);
                if let Some(files) = self.panels[i].panel.dragged_out() {
                    self.drag_out(i, files);
                }
            }
        }
    }

    /// Starts a drag of `files` out of a panel, from the press that is still held.
    fn drag_out(&mut self, panel: usize, files: Vec<PathBuf>) {
        let surface = self.panels[panel].surface().cloned();
        let (Some(surface), Some(serial), Some((_, device))) = (surface, self.panels[panel].press.take(), self.devices.first()) else { return };
        let source = self.data.create_drag_and_drop_source(&self.qh, [URI_LIST], DndAction::Copy);
        source.start_drag(device, &surface, None, serial);
        self.outgoing = Some(Outgoing { source, files });
        self.panels[panel].end_press();
    }

    fn end_outgoing(&mut self, source: &WlDataSource) {
        if self.outgoing.as_ref().is_some_and(|o| o.source.inner() == source) {
            self.outgoing = None;
        }
        source.destroy();
    }

    /// Gives a panel the files dropped on it, once both the drop and the file list are in.
    fn finish_panel_drop(&mut self) {
        let ready = self.panel_drop.take_if(|p| p.dropped.is_some() && p.files.is_some());
        let Some(PanelDrop { panel, files: Some(files), dropped: Some(offer), .. }) = ready else { return };
        finish(&offer);
        if !files.is_empty() {
            self.panels[panel].panel.dropped(files);
            self.panels[panel].due = Some(Instant::now());
        }
    }

    /// Asks the dragging program for its files; the answer comes back as `Msg::Files`.
    fn read_files(&self, offer: &DragOffer, drag: u64) {
        let Ok((mut reader, writer)) = std::io::pipe() else { return };
        receive_to_fd(offer.inner(), URI_LIST.to_string(), writer.into());
        let events = self.events.clone();
        let spawned = std::thread::Builder::new().name("citrus-drag-files".into()).spawn(move || {
            let mut bytes = Vec::new();
            let _ = reader.by_ref().take(1 << 20).read_to_end(&mut bytes);
            let files = citrus_platform::parse_uri_list(&String::from_utf8_lossy(&bytes));
            let _ = events.send(Msg::Files { drag, files });
        });
        if spawned.is_err() {
            eprintln!("Citrus: cannot read the dragged files");
        }
    }

    fn drag_offer(&self, device: &WlDataDevice) -> Option<DragOffer> {
        self.devices.iter().find(|(_, d)| d.inner() == device)?.1.data().drag_offer()
    }
}

/// Says yes to a drag. As a copy: agreeing to a move lets the source delete its files once we finish.
/// A source that only offers a move is taken at its word but never told the move was done (`finish`).
fn accept(offer: &DragOffer) {
    offer.accept_mime_type(offer.serial, Some(URI_LIST.to_string()));
    let action =
        if offer.source_actions.contains(DndAction::Copy) || !offer.source_actions.contains(DndAction::Move) { DndAction::Copy } else { DndAction::Move };
    offer.set_actions(action, action);
}

/// Ends a drop that was used.
fn finish(offer: &DragOffer) {
    // `finish` is only allowed for a drop the compositor matched an action for.
    if offer.selected_action == DndAction::Copy {
        offer.finish();
    }
    offer.destroy();
}

impl DataDeviceHandler for App {
    fn enter(&mut self, _: &Connection, _: &QueueHandle<Self>, device: &WlDataDevice, x: f64, y: f64, surface: &wl_surface::WlSurface) {
        let offer = self.drag_offer(device).filter(|o| o.with_mime_types(|mimes| mimes.iter().any(|m| m == URI_LIST)));
        if let Some(panel) = self.panels.iter().position(|p| p.is(surface)) {
            // A drag that came from a panel has nothing to bring back to it.
            if let Some(offer) = offer.filter(|_| self.outgoing.is_none() && self.panels[panel].panel.takes_drops()) {
                accept(&offer);
                self.drags += 1;
                self.read_files(&offer, self.drags);
                self.panel_drop = Some(PanelDrop { panel, number: self.drags, files: None, dropped: None });
            }
            return;
        }
        if self.overlay.as_ref().is_none_or(|o| o.layer.wl_surface() != surface) {
            return;
        }
        let Some(offer) = offer else {
            // Not a drag of files: get out of its way.
            self.unmap();
            return;
        };
        accept(&offer);
        self.drags += 1;
        self.read_files(&offer, self.drags);
        self.drag = Some(Drag { number: self.drags, pointer: (x, y), files: None });
        if let Some(up) = &mut self.up {
            up.left = None;
            self.point_at(x, y);
        }
    }

    fn leave(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataDevice) {
        self.panel_drop.take_if(|p| p.dropped.is_none());
        if self.drag.take().is_none() {
            return;
        }
        // Off the wheel, or the drag was called off. The wheel waits a moment for it to come back.
        match &mut self.up {
            Some(up) => {
                up.left = Some(Instant::now());
                up.highlighted = None;
                self.render();
            }
            None => self.unmap(),
        }
    }

    fn motion(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataDevice, x: f64, y: f64) {
        if let Some(drag) = self.drag.as_mut() {
            drag.pointer = (x, y);
            self.point_at(x, y);
        }
    }

    fn selection(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataDevice) {}

    fn drop_performed(&mut self, _: &Connection, _: &QueueHandle<Self>, device: &WlDataDevice) {
        let Some(offer) = self.drag_offer(device) else { return self.unmap() };
        if let Some(over) = self.panel_drop.as_mut() {
            over.dropped = Some(offer);
            self.finish_panel_drop();
            return;
        }
        let files = self.drag.take().and_then(|d| d.files);
        let slice = self.up.as_ref().and_then(|up| up.highlighted);
        let (Some(files), Some(slice)) = (files, slice) else {
            // On the hub, or before the wheel was up: nothing was chosen.
            offer.destroy();
            self.unmap();
            return;
        };
        finish(&offer);
        match self.wheel.pick(slice, &files) {
            Outcome::Nested => self.become_clickable(),
            Outcome::Done | Outcome::Refused => self.unmap(),
        }
    }
}

impl DataOfferHandler for App {
    fn source_actions(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &mut DragOffer, _: DndAction) {}
    fn selected_action(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &mut DragOffer, _: DndAction) {}
}

/// Drags out of a panel.
impl DataSourceHandler for App {
    fn accept_mime(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource, _: Option<String>) {}
    fn send_request(&mut self, _: &Connection, _: &QueueHandle<Self>, source: &WlDataSource, _: String, pipe: WritePipe) {
        let Some(outgoing) = self.outgoing.as_ref().filter(|o| o.source.inner() == source) else { return };
        let list: String = citrus_platform::actions::file_uris(&outgoing.files).iter().map(|uri| format!("{uri}\r\n")).collect();
        let mut pipe = std::fs::File::from(std::os::fd::OwnedFd::from(pipe));
        // On a thread, as the receiver may be slow to read.
        std::thread::spawn(move || pipe.write_all(list.as_bytes()));
    }
    fn cancelled(&mut self, _: &Connection, _: &QueueHandle<Self>, source: &WlDataSource) {
        self.end_outgoing(source);
    }
    fn dnd_dropped(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource) {}
    fn dnd_finished(&mut self, _: &Connection, _: &QueueHandle<Self>, source: &WlDataSource) {
        self.end_outgoing(source);
    }
    fn action(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource, _: DndAction) {}
}

impl LayerShellHandler for App {
    fn closed(&mut self, _: &Connection, _: &QueueHandle<Self>, layer: &LayerSurface) {
        match self.panels.iter_mut().find(|p| p.is_layer(layer)) {
            Some(panel) => panel.close(),
            None => self.unmap(),
        }
    }

    fn configure(&mut self, _: &Connection, _: &QueueHandle<Self>, layer: &LayerSurface, configure: LayerSurfaceConfigure, _serial: u32) {
        if let Some(panel) = self.panels.iter_mut().find(|p| p.is_layer(layer)) {
            panel.configure();
            return;
        }
        let Some(overlay) = self.overlay.as_mut().filter(|o| &o.layer == layer) else { return };
        let (width, height) = (configure.new_size.0 as i32, configure.new_size.1 as i32);
        if width <= 0 || height <= 0 || overlay.size == Some((width, height)) {
            return;
        }
        // A surface only exists for input once it has a buffer: one screenful of clear pixels.
        let Ok((buffer, bytes)) = self.pool.create_buffer(width, height, width * 4, wl_shm::Format::Argb8888) else { return };
        bytes.fill(0);
        if buffer.attach_to(layer.wl_surface()).is_ok() {
            layer.wl_surface().damage_buffer(0, 0, width, height);
            layer.commit();
            overlay.backdrop = Some(buffer);
            overlay.size = Some((width, height));
        }
        if let Some(up) = self.up.as_mut().filter(|up| up.centre.is_none()) {
            up.centre = Some((f64::from(width) / 2.0, f64::from(height) / 2.0));
            up.opened = Instant::now();
            self.render();
        }
    }
}

impl PointerHandler for App {
    fn pointer_frame(&mut self, conn: &Connection, _: &QueueHandle<Self>, pointer: &wl_pointer::WlPointer, events: &[PointerEvent]) {
        for event in events {
            let entered = matches!(event.kind, PointerEventKind::Enter { .. });
            if let Some(panel) = self.panels.iter_mut().find(|p| p.is(&event.surface)) {
                panel.pointer(event);
            } else if self.overlay.as_ref().is_none_or(|o| o.layer.wl_surface() != &event.surface) {
                continue;
            } else if self.up.as_ref().is_some_and(|up| up.click) {
                match event.kind {
                    PointerEventKind::Motion { .. } => self.point_at(event.position.0, event.position.1),
                    PointerEventKind::Press { button: LEFT, .. } => {
                        self.point_at(event.position.0, event.position.1);
                        self.pick(true);
                    }
                    _ => {}
                }
            } else if entered && self.drag.is_none() {
                // The pointer itself only gets here when nothing is being dragged: the key was pressed
                // for some other reason, or the drag has ended. The overlay must not swallow clicks.
                self.unmap();
                continue;
            }
            if entered && let Some((_, themed)) = self.pointers.iter().find(|(_, p)| p.pointer() == pointer) {
                let _ = themed.set_cursor(conn, CursorIcon::Default);
            }
        }
    }
}

impl CompositorHandler for App {
    fn scale_factor_changed(&mut self, _: &Connection, _: &QueueHandle<Self>, surface: &wl_surface::WlSurface, factor: i32) {
        if let Some(panel) = self.panels.iter_mut().find(|p| p.is(surface)) {
            panel.rescale(factor);
            return;
        }
        let Some(overlay) = self.overlay.as_mut().filter(|o| o.layer.wl_surface() == surface || &o.wheel == surface) else { return };
        if factor > overlay.scale {
            overlay.scale = factor;
            self.render();
        }
    }
    fn transform_changed(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: wl_output::Transform) {}
    fn frame(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: u32) {}
    fn surface_enter(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: &wl_output::WlOutput) {}
    fn surface_leave(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_surface::WlSurface, _: &wl_output::WlOutput) {}
}

impl SeatHandler for App {
    fn seat_state(&mut self) -> &mut SeatState {
        &mut self.seats
    }
    fn new_seat(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_seat::WlSeat) {}
    fn new_capability(&mut self, _: &Connection, qh: &QueueHandle<Self>, seat: wl_seat::WlSeat, capability: Capability) {
        if !self.devices.iter().any(|(s, _)| s == &seat) {
            self.devices.push((seat.clone(), self.data.get_data_device(qh, &seat)));
        }
        if capability == Capability::Pointer && !self.pointers.iter().any(|(s, _)| s == &seat) {
            let cursor = self.compositor.create_surface(qh);
            if let Ok(pointer) = self.seats.get_pointer_with_theme(qh, &seat, self.shm.wl_shm(), cursor, ThemeSpec::default()) {
                self.pointers.push((seat, pointer));
            }
        } else if capability == Capability::Keyboard && !self.keyboards.iter().any(|(s, _)| s == &seat) {
            // Straight from the seat: the toolkit's keyboard needs libxkbcommon to name keys, and the
            // handful the wheel listens to sit at the same codes on every layout.
            let keyboard = seat.get_keyboard(qh, ());
            self.keyboards.push((seat, keyboard));
        }
    }
    fn remove_capability(&mut self, _: &Connection, _: &QueueHandle<Self>, seat: wl_seat::WlSeat, capability: Capability) {
        match capability {
            // Dropping the themed pointer releases it.
            Capability::Pointer => self.pointers.retain(|(s, _)| s != &seat),
            Capability::Keyboard => self.keyboards.retain(|(s, keyboard)| {
                if s == &seat {
                    keyboard.release();
                }
                s != &seat
            }),
            _ => {}
        }
    }
    fn remove_seat(&mut self, _: &Connection, _: &QueueHandle<Self>, seat: wl_seat::WlSeat) {
        self.devices.retain(|(s, _)| s != &seat);
    }
}

impl Dispatch<wl_keyboard::WlKeyboard, ()> for App {
    fn event(app: &mut Self, _: &wl_keyboard::WlKeyboard, event: wl_keyboard::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {
        if let wl_keyboard::Event::Key { key, state: WEnum::Value(wl_keyboard::KeyState::Pressed), .. } = event {
            app.key(key);
        } else if let wl_keyboard::Event::Key { key: 42 | 54, state: WEnum::Value(wl_keyboard::KeyState::Released), .. } | wl_keyboard::Event::Leave { .. } =
            event
        {
            app.shift = false;
        }
    }
}

impl OutputHandler for App {
    fn output_state(&mut self) -> &mut OutputState {
        &mut self.outputs
    }
    fn new_output(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {}
    fn update_output(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {}
    fn output_destroyed(&mut self, _: &Connection, _: &QueueHandle<Self>, _: wl_output::WlOutput) {}
}

impl ShmHandler for App {
    fn shm_state(&mut self) -> &mut Shm {
        &mut self.shm
    }
}

impl ProvidesRegistryState for App {
    fn registry(&mut self) -> &mut RegistryState {
        &mut self.registry
    }
    registry_handlers![OutputState, SeatState];
}

delegate_compositor!(App);
delegate_subcompositor!(App);
delegate_output!(App);
delegate_shm!(App);
delegate_seat!(App);
delegate_pointer!(App);
delegate_layer!(App);
delegate_data_device!(App);
delegate_registry!(App);
