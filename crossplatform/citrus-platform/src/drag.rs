//! Watching for a file drag anywhere on screen, polled about 60 times a second like the macOS app's
//! `DragMonitor`. Neither backend needs a permission or an input hook.

use std::path::PathBuf;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Mods {
    pub shift: bool,
    pub control: bool,
    pub alt: bool,
    pub meta: bool,
}

impl Mods {
    pub fn has(&self, m: citrus_core::settings::Modifier) -> bool {
        use citrus_core::settings::Modifier::*;
        match m {
            Shift => self.shift,
            Control => self.control,
            Alt => self.alt,
            Meta => self.meta,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct DragState {
    /// A drag is under way (left button held and moving, or an XDND drag is owned).
    pub dragging: bool,
    /// The dragged files when the backend can read them before the drop (X11). On Windows they
    /// arrive when the drag enters the wheel window.
    pub files: Vec<PathBuf>,
    pub mods: Mods,
    /// Cursor in physical screen pixels.
    pub cursor: (i32, i32),
}

pub trait Backend: Send {
    fn poll(&mut self) -> DragState;
}

/// Polls the platform backend; `None` on desktops where drags cannot be seen (Wayland, macOS).
pub struct DragWatcher {
    backend: Box<dyn Backend>,
}

impl DragWatcher {
    pub fn new() -> Option<DragWatcher> {
        backend().map(|backend| DragWatcher { backend })
    }

    pub fn poll(&mut self) -> DragState {
        self.backend.poll()
    }
}

#[cfg(windows)]
fn backend() -> Option<Box<dyn Backend>> {
    Some(Box::new(windows_backend::Win::default()))
}

#[cfg(target_os = "linux")]
fn backend() -> Option<Box<dyn Backend>> {
    if crate::session() == crate::Session::Wayland && std::env::var_os("DISPLAY").is_none() {
        return None;
    }
    x11_backend::X11::connect().map(|b| Box::new(b) as Box<dyn Backend>)
}

#[cfg(not(any(windows, target_os = "linux")))]
fn backend() -> Option<Box<dyn Backend>> {
    None
}

#[cfg(windows)]
mod windows_backend {
    use super::*;
    use windows::Win32::Foundation::POINT;
    use windows::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_CONTROL, VK_LBUTTON, VK_LWIN, VK_MENU, VK_RWIN, VK_SHIFT};
    use windows::Win32::UI::WindowsAndMessaging::GetCursorPos;

    /// The left button counts as dragging once it moved this far from where it went down.
    const DRAG_SLOP: i32 = 6;

    #[derive(Default)]
    pub struct Win {
        down_at: Option<(i32, i32)>,
        dragging: bool,
    }

    fn held(vk: u16) -> bool {
        unsafe { (GetAsyncKeyState(vk as i32) as u16 & 0x8000) != 0 }
    }

    impl Backend for Win {
        fn poll(&mut self) -> DragState {
            let mut p = POINT::default();
            let _ = unsafe { GetCursorPos(&mut p) };
            let button = held(VK_LBUTTON.0);
            match (button, self.down_at) {
                (true, None) => self.down_at = Some((p.x, p.y)),
                (true, Some((x, y))) if (p.x - x).abs() > DRAG_SLOP || (p.y - y).abs() > DRAG_SLOP => self.dragging = true,
                (false, _) => {
                    self.down_at = None;
                    self.dragging = false;
                }
                _ => {}
            }
            DragState {
                dragging: self.dragging,
                files: Vec::new(),
                mods: Mods { shift: held(VK_SHIFT.0), control: held(VK_CONTROL.0), alt: held(VK_MENU.0), meta: held(VK_LWIN.0) || held(VK_RWIN.0) },
                cursor: (p.x, p.y),
            }
        }
    }
}

#[cfg(target_os = "linux")]
mod x11_backend {
    use super::*;
    use x11rb::NONE;
    use x11rb::connection::Connection;
    use x11rb::protocol::Event;
    use x11rb::protocol::xproto::{Atom, AtomEnum, ConnectionExt, CreateWindowAux, EventMask, KeyButMask, Window, WindowClass};
    use x11rb::rust_connection::RustConnection;

    pub struct X11 {
        conn: RustConnection,
        root: Window,
        /// A hidden window that receives the converted selection.
        sink: Window,
        xdnd_selection: Atom,
        uri_list: Atom,
        property: Atom,
        /// The drag owner whose file list we already read.
        read_for: Option<Window>,
        files: Vec<PathBuf>,
    }

    impl X11 {
        pub fn connect() -> Option<X11> {
            let (conn, screen) = x11rb::connect(None).ok()?;
            let root = conn.setup().roots[screen].root;
            let sink = conn.generate_id().ok()?;
            conn.create_window(0, sink, root, -10, -10, 1, 1, 0, WindowClass::INPUT_ONLY, 0, &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE))
                .ok()?;
            let atom = |name: &[u8]| conn.intern_atom(false, name).ok()?.reply().ok().map(|r| r.atom);
            let (xdnd_selection, uri_list, property) = (atom(b"XdndSelection")?, atom(b"text/uri-list")?, atom(b"CITRUS_DRAG")?);
            conn.flush().ok()?;
            Some(X11 { conn, root, sink, xdnd_selection, uri_list, property, read_for: None, files: Vec::new() })
        }

        /// Asks the drag source for `text/uri-list` and waits briefly for it.
        fn read_files(&mut self) -> Vec<PathBuf> {
            let ok = self.conn.convert_selection(self.sink, self.xdnd_selection, self.uri_list, self.property, x11rb::CURRENT_TIME).is_ok();
            if !ok || self.conn.flush().is_err() {
                return Vec::new();
            }
            let deadline = std::time::Instant::now() + std::time::Duration::from_millis(150);
            while std::time::Instant::now() < deadline {
                match self.conn.poll_for_event() {
                    Ok(Some(Event::SelectionNotify(e))) if e.requestor == self.sink => {
                        if e.property == NONE {
                            return Vec::new();
                        }
                        let Ok(reply) = self.conn.get_property(true, self.sink, self.property, AtomEnum::ANY, 0, 1 << 20).map(|c| c.reply()) else {
                            return Vec::new();
                        };
                        return reply.map(|r| parse_uri_list(&String::from_utf8_lossy(&r.value))).unwrap_or_default();
                    }
                    Ok(Some(_)) => {}
                    Ok(None) => std::thread::sleep(std::time::Duration::from_millis(5)),
                    Err(_) => return Vec::new(),
                }
            }
            Vec::new()
        }
    }

    impl Backend for X11 {
        fn poll(&mut self) -> DragState {
            let owner = self.conn.get_selection_owner(self.xdnd_selection).ok().and_then(|c| c.reply().ok()).map(|r| r.owner).unwrap_or(NONE);
            let pointer = self.conn.query_pointer(self.root).ok().and_then(|c| c.reply().ok());
            let (mask, cursor) = pointer.map(|p| (p.mask, (p.root_x as i32, p.root_y as i32))).unwrap_or((KeyButMask::default(), (0, 0)));
            let button = mask.contains(KeyButMask::BUTTON1);
            // XdndSelection stays owned after many drags end; only a held button means one is live.
            let dragging = owner != NONE && button;
            if dragging && self.read_for != Some(owner) {
                self.files = self.read_files();
                self.read_for = Some(owner);
            } else if !dragging {
                self.read_for = None;
                self.files.clear();
            }
            DragState {
                dragging: dragging && !self.files.is_empty(),
                files: self.files.clone(),
                mods: Mods {
                    shift: mask.contains(KeyButMask::SHIFT),
                    control: mask.contains(KeyButMask::CONTROL),
                    alt: mask.contains(KeyButMask::MOD1),
                    meta: mask.contains(KeyButMask::MOD4),
                },
                cursor,
            }
        }
    }
}

/// `file:///home/me/My%20File.txt` lines → paths. Comments (`#`) and non-file URIs are skipped.
pub fn parse_uri_list(list: &str) -> Vec<PathBuf> {
    list.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .filter_map(|l| l.strip_prefix("file://"))
        .map(|rest| {
            // Drop a host part ("file://localhost/…").
            let path = if rest.starts_with('/') { rest } else { rest.find('/').map(|i| &rest[i..]).unwrap_or(rest) };
            PathBuf::from(percent_decode(path))
        })
        .collect()
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(b) = u8::from_str_radix(&s[i + 1..i + 3], 16)
        {
            out.push(b);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_uri_lists() {
        let list = "# from Nautilus\r\nfile:///home/me/My%20File.txt\r\nfile://localhost/tmp/a%25b\r\nhttps://example.com/x\r\n";
        assert_eq!(parse_uri_list(list), vec![PathBuf::from("/home/me/My File.txt"), PathBuf::from("/tmp/a%b")]);
    }
}
