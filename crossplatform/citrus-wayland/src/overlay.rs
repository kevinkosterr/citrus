//! The drop target that covers the screen while a wheel's key is held.
//!
//! It is a `wlr-layer-shell` surface on the overlay layer, transparent and as large as the output, so
//! a drag under way enters it on the pointer's next move. From then on it is an ordinary drop target:
//! `wl_data_device` reports where the drag is, the offer hands over the file list before the drop, and
//! the drop itself picks the slice under it. The wheel lives in a subsurface placed where the drag
//! came in; once it is up, only the wheel's square takes input, so the drag can leave it for the
//! windows underneath.

use crate::{Wheel, raster};
use smithay_client_toolkit::compositor::{CompositorHandler, CompositorState, Region};
use smithay_client_toolkit::data_device_manager::data_device::{DataDevice, DataDeviceHandler};
use smithay_client_toolkit::data_device_manager::data_offer::{DataOfferHandler, DragOffer, receive_to_fd};
use smithay_client_toolkit::data_device_manager::data_source::DataSourceHandler;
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
use smithay_client_toolkit::reexports::client::protocol::{wl_output, wl_pointer, wl_seat, wl_shm, wl_surface};
use smithay_client_toolkit::reexports::client::{Connection, QueueHandle};
use smithay_client_toolkit::registry::{ProvidesRegistryState, RegistryState};
use smithay_client_toolkit::seat::pointer::{PointerEvent, PointerEventKind, PointerHandler};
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
use std::io::Read;
use std::path::PathBuf;

const URI_LIST: &str = "text/uri-list";

pub enum Msg {
    /// A shortcut went down or up (from the portal).
    Key { id: String, down: bool },
    /// The file list of drag number `drag` was read.
    Files { drag: u64, files: Vec<PathBuf> },
}

fn text(error: impl std::fmt::Display) -> String {
    error.to_string()
}

/// Connects to the compositor on a thread of its own and returns once it is known to have what the
/// overlay needs. The thread ends when every sender is gone.
pub fn spawn(wheel: Box<dyn Wheel>) -> Result<Sender<Msg>, String> {
    let (ready, started) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("citrus-overlay".into())
        .spawn(move || {
            if let Err(e) = run(wheel, &ready) {
                // Before the hand-over this reaches `spawn`; after it, nobody listens any more.
                if ready.send(Err(e.clone())).is_err() {
                    eprintln!("Citrus: the drag overlay stopped: {e}");
                }
            }
        })
        .map_err(text)?;
    started.recv().map_err(|_| "the overlay thread died".to_string())?
}

fn run(wheel: Box<dyn Wheel>, ready: &std::sync::mpsc::Sender<Result<Sender<Msg>, String>>) -> Result<(), String> {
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
    egui.set_fonts(wheel.fonts());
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
        wheel,
        egui,
        textures: raster::Textures::default(),
        held: None,
        overlay: None,
        drag: None,
        drags: 0,
        exit: false,
    };
    ready.send(Ok(events)).map_err(text)?;
    while !app.exit {
        event_loop.dispatch(None, &mut app).map_err(text)?;
    }
    Ok(())
}

struct Overlay {
    layer: LayerSurface,
    /// The wheel's own surface, a child of the layer surface.
    wheel: wl_surface::WlSurface,
    placement: WlSubsurface,
    scale: i32,
    /// Kept so the compositor's copies stay valid while they are shown.
    backdrop: Option<Buffer>,
    picture: Option<Buffer>,
}

/// A drag that came onto the overlay.
struct Drag {
    number: u64,
    /// Where it is now, in the overlay's coordinates.
    pointer: (f64, f64),
    files: Option<Vec<PathBuf>>,
    /// The wheel's centre once it is up.
    centre: Option<(f64, f64)>,
    highlighted: Option<usize>,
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
    events: Sender<Msg>,
    devices: Vec<(wl_seat::WlSeat, DataDevice)>,
    pointers: Vec<(wl_seat::WlSeat, wl_pointer::WlPointer)>,
    wheel: Box<dyn Wheel>,
    egui: egui::Context,
    textures: raster::Textures,
    /// The shortcut that is down.
    held: Option<String>,
    overlay: Option<Overlay>,
    drag: Option<Drag>,
    drags: u64,
    exit: bool,
}

impl App {
    fn message(&mut self, msg: Msg) {
        match msg {
            Msg::Key { id, down: true } => {
                self.held = Some(id);
                if self.overlay.is_none() {
                    self.map();
                } else if self.drag.as_ref().is_some_and(|d| d.files.is_some()) {
                    // Another wheel's key during the same drag: swap it in under the pointer.
                    self.show_wheel();
                }
            }
            Msg::Key { id, down: false } => {
                if self.held.as_deref() == Some(id.as_str()) {
                    self.held = None;
                    // A wheel that is up stays until the drag leaves it or drops; an overlay still
                    // waiting for a drag goes away with the key.
                    if self.drag.as_ref().is_none_or(|d| d.centre.is_none()) {
                        self.unmap();
                    }
                }
            }
            Msg::Files { drag, files } => {
                let Some(current) = self.drag.as_mut().filter(|d| d.number == drag) else { return };
                if files.is_empty() {
                    // Links or text, not files: none of our business.
                    self.unmap();
                    return;
                }
                current.files = Some(files);
                self.show_wheel();
            }
        }
    }

    /// Covers the output with a transparent surface. It gets its size, and its first buffer, in `configure`.
    fn map(&mut self) {
        let surface = self.compositor.create_surface(&self.qh);
        let layer = self.layer_shell.create_layer_surface(&self.qh, surface, Layer::Overlay, Some("citrus-wheel"), None);
        layer.set_anchor(Anchor::TOP | Anchor::BOTTOM | Anchor::LEFT | Anchor::RIGHT);
        layer.set_exclusive_zone(-1);
        layer.set_keyboard_interactivity(KeyboardInteractivity::None);
        layer.set_size(0, 0);
        let (placement, wheel) = self.subcompositor.create_subsurface(layer.wl_surface().clone(), &self.qh);
        // The wheel's surface takes no input of its own: every event lands on the layer surface, in
        // one coordinate space.
        if let Ok(nothing) = Region::new(&self.compositor) {
            wheel.set_input_region(Some(nothing.wl_region()));
        }
        wheel.commit();
        layer.commit();
        self.overlay = Some(Overlay { layer, wheel, placement, scale: 1, backdrop: None, picture: None });
    }

    fn unmap(&mut self) {
        self.drag = None;
        if let Some(overlay) = self.overlay.take() {
            overlay.placement.destroy();
            overlay.wheel.destroy();
            // Dropping the layer surface destroys it and its `wl_surface`.
        }
    }

    /// Lays the held wheel out for the drag's files and puts it under the pointer.
    fn show_wheel(&mut self) {
        let (Some(id), Some(overlay), Some(drag)) = (self.held.clone(), self.overlay.as_ref(), self.drag.as_mut()) else { return };
        let Some(files) = &drag.files else { return };
        if !self.wheel.open(&id, files) {
            self.unmap();
            return;
        }
        let (x, y) = drag.pointer;
        drag.centre = Some((x, y));
        drag.highlighted = None;
        // From here on only the wheel's square is a drop target.
        let side = self.wheel.size();
        if let Ok(square) = Region::new(&self.compositor) {
            square.add((x - f64::from(side) / 2.0).round() as i32, (y - f64::from(side) / 2.0).round() as i32, side.ceil() as i32, side.ceil() as i32);
            overlay.layer.wl_surface().set_input_region(Some(square.wl_region()));
        }
        self.render();
    }

    fn render(&mut self) {
        let (Some(overlay), Some(drag)) = (self.overlay.as_mut(), self.drag.as_ref()) else { return };
        let Some((x, y)) = drag.centre else { return };
        let (side, scale, highlighted) = (self.wheel.size(), overlay.scale.max(1), drag.highlighted);
        let wheel = &self.wheel;
        let canvas = raster::render(&self.egui, &mut self.textures, side, scale as f32, |painter, rect| wheel.paint(painter, rect.center(), highlighted));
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

impl DataDeviceHandler for App {
    fn enter(&mut self, _: &Connection, _: &QueueHandle<Self>, device: &WlDataDevice, x: f64, y: f64, surface: &wl_surface::WlSurface) {
        if self.overlay.as_ref().is_none_or(|o| o.layer.wl_surface() != surface) {
            return;
        }
        let Some(offer) = self.drag_offer(device).filter(|o| o.with_mime_types(|mimes| mimes.iter().any(|m| m == URI_LIST))) else {
            // Not a drag of files: get out of its way.
            self.unmap();
            return;
        };
        offer.accept_mime_type(offer.serial, Some(URI_LIST.to_string()));
        // Copy only. Agreeing to a move would let the source delete the files once we finish.
        offer.set_actions(DndAction::Copy, DndAction::Copy);
        self.drags += 1;
        self.read_files(&offer, self.drags);
        self.drag = Some(Drag { number: self.drags, pointer: (x, y), files: None, centre: None, highlighted: None });
    }

    fn leave(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataDevice) {
        // Off the wheel (or the drag was called off). The overlay goes; the key brings it back.
        if self.drag.is_some() {
            self.unmap();
        }
    }

    fn motion(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataDevice, x: f64, y: f64) {
        let Some(drag) = self.drag.as_mut() else { return };
        drag.pointer = (x, y);
        let Some((cx, cy)) = drag.centre else { return };
        let highlighted = self.wheel.hit(egui::vec2((x - cx) as f32, (y - cy) as f32));
        if highlighted != drag.highlighted {
            drag.highlighted = highlighted;
            self.render();
        }
    }

    fn selection(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataDevice) {}

    fn drop_performed(&mut self, _: &Connection, _: &QueueHandle<Self>, device: &WlDataDevice) {
        let offer = self.drag_offer(device);
        let picked = self.drag.take().and_then(|d| Some((d.centre.and(d.highlighted)?, d.files?)));
        if let Some(offer) = offer {
            // `finish` is only allowed for a drop the compositor matched an action for.
            if picked.is_some() && !offer.selected_action.is_empty() {
                offer.finish();
            }
            offer.destroy();
        }
        self.unmap();
        if let Some((slice, files)) = picked {
            self.wheel.picked(slice, files);
        }
    }
}

impl DataOfferHandler for App {
    fn source_actions(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &mut DragOffer, _: DndAction) {}
    fn selected_action(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &mut DragOffer, _: DndAction) {}
}

/// Citrus never starts a drag here; the data device machinery wants the handler all the same.
impl DataSourceHandler for App {
    fn accept_mime(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource, _: Option<String>) {}
    fn send_request(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource, _: String, _: WritePipe) {}
    fn cancelled(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource) {}
    fn dnd_dropped(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource) {}
    fn dnd_finished(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource) {}
    fn action(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &WlDataSource, _: DndAction) {}
}

impl LayerShellHandler for App {
    fn closed(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &LayerSurface) {
        self.unmap();
    }

    fn configure(&mut self, _: &Connection, _: &QueueHandle<Self>, layer: &LayerSurface, configure: LayerSurfaceConfigure, _serial: u32) {
        let Some(overlay) = self.overlay.as_mut().filter(|o| &o.layer == layer) else { return };
        let (width, height) = (configure.new_size.0 as i32, configure.new_size.1 as i32);
        if width <= 0 || height <= 0 {
            return;
        }
        // A surface only exists for input once it has a buffer: one screenful of clear pixels.
        let Ok((buffer, bytes)) = self.pool.create_buffer(width, height, width * 4, wl_shm::Format::Argb8888) else { return };
        bytes.fill(0);
        if buffer.attach_to(layer.wl_surface()).is_ok() {
            layer.wl_surface().damage_buffer(0, 0, width, height);
            layer.commit();
            overlay.backdrop = Some(buffer);
        }
    }
}

impl PointerHandler for App {
    fn pointer_frame(&mut self, _: &Connection, _: &QueueHandle<Self>, _: &wl_pointer::WlPointer, events: &[PointerEvent]) {
        // The pointer itself only reaches the overlay when nothing is being dragged. Then the key was
        // pressed for some other reason, and the overlay must not swallow the clicks.
        let entered = events.iter().any(|e| matches!(e.kind, PointerEventKind::Enter { .. }));
        if entered && self.drag.is_none() {
            self.unmap();
        }
    }
}

impl CompositorHandler for App {
    fn scale_factor_changed(&mut self, _: &Connection, _: &QueueHandle<Self>, surface: &wl_surface::WlSurface, factor: i32) {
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
        if capability == Capability::Pointer
            && !self.pointers.iter().any(|(s, _)| s == &seat)
            && let Ok(pointer) = self.seats.get_pointer(qh, &seat)
        {
            self.pointers.push((seat, pointer));
        }
    }
    fn remove_capability(&mut self, _: &Connection, _: &QueueHandle<Self>, seat: wl_seat::WlSeat, capability: Capability) {
        if capability == Capability::Pointer {
            self.pointers.retain(|(s, pointer)| {
                if s == &seat {
                    pointer.release();
                }
                s != &seat
            });
        }
    }
    fn remove_seat(&mut self, _: &Connection, _: &QueueHandle<Self>, seat: wl_seat::WlSeat) {
        self.devices.retain(|(s, _)| s != &seat);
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
