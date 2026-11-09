//! Watching for a file drag anywhere on screen, polled about 60 times a second like the macOS app's
//! `DragMonitor`. No backend needs a permission or an input hook: Windows and X11 are polled directly,
//! and Tileception (a Wayland compositor) answers a `drag` command on its socket.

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
    /// The dragged files when the backend can read them before the drop (X11, Tileception). On
    /// Windows they arrive when the drag enters the wheel window.
    pub files: Vec<PathBuf>,
    pub mods: Mods,
    /// Cursor in physical screen pixels.
    pub cursor: (i32, i32),
}

pub trait Backend: Send {
    fn poll(&mut self) -> DragState;

    /// The drag ending is the drop: the wheel window is not told about it, so the slice under the
    /// cursor when the button goes up is the one picked.
    fn release_is_drop(&self) -> bool {
        false
    }
}

/// Polls the platform backend; `None` on desktops where drags cannot be seen (other Wayland
/// compositors, macOS).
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

    pub fn release_is_drop(&self) -> bool {
        self.backend.release_is_drop()
    }
}

#[cfg(windows)]
fn backend() -> Option<Box<dyn Backend>> {
    Some(Box::new(windows_backend::Win::default()))
}

#[cfg(target_os = "linux")]
fn backend() -> Option<Box<dyn Backend>> {
    if crate::session() == crate::Session::Tileception {
        return tileception::Tileception::connect().map(|b| Box::new(b) as Box<dyn Backend>);
    }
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

/// Tileception shows no other program a drag through Wayland itself, but its command socket (the one
/// `tileception msg` uses) answers `drag` with what is dragged, the pointer and the held keys:
///
/// ```text
/// dragging yes
/// pointer 812.0,430.5
/// mods shift ctrl
/// uri file:///home/me/My%20File.txt
/// ```
///
/// One `uri` line per file; `mods` lists any of `shift ctrl alt super`. A Tileception without the
/// command replies `error: …`, and Citrus then behaves as on any other Wayland desktop.
#[cfg(unix)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) mod tileception {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::net::UnixStream;
    use std::time::{Duration, Instant};

    /// How often to ask while nothing is dragged; during a drag every poll asks.
    const IDLE_INTERVAL: Duration = Duration::from_millis(50);
    /// The compositor answers from its event loop; never let a stuck one freeze Citrus.
    const TIMEOUT: Duration = Duration::from_millis(200);

    /// `$TILECEPTION_SOCKET`, which Tileception sets for the programs it starts, else the socket
    /// named after `$WAYLAND_DISPLAY` in the runtime directory.
    pub fn socket() -> Option<PathBuf> {
        if let Some(path) = std::env::var_os("TILECEPTION_SOCKET").filter(|p| !p.is_empty()) {
            return Some(PathBuf::from(path));
        }
        let display = std::env::var("WAYLAND_DISPLAY").ok()?;
        let path = PathBuf::from(std::env::var_os("XDG_RUNTIME_DIR")?).join(format!("tileception-{display}.sock"));
        path.exists().then_some(path)
    }

    /// Sends one command and returns the reply, as `tileception msg` does.
    pub fn request(socket: &std::path::Path, command: &str) -> std::io::Result<String> {
        let mut stream = UnixStream::connect(socket)?;
        stream.set_read_timeout(Some(TIMEOUT))?;
        stream.set_write_timeout(Some(TIMEOUT))?;
        stream.write_all(format!("{command}\n").as_bytes())?;
        let mut reply = String::new();
        stream.read_to_string(&mut reply)?;
        Ok(reply)
    }

    /// `None` for an error reply or anything that is not the `drag` report.
    pub fn parse(reply: &str) -> Option<DragState> {
        let mut state = DragState::default();
        let mut dragging = None;
        let mut uris = String::new();
        for line in reply.lines() {
            let (key, rest) = line.split_once(' ').unwrap_or((line, ""));
            match key {
                "dragging" => dragging = Some(rest.trim() == "yes"),
                "pointer" => {
                    let (x, y) = rest.trim().split_once(',')?;
                    state.cursor = (x.parse::<f64>().ok()?.round() as i32, y.parse::<f64>().ok()?.round() as i32);
                }
                "mods" => {
                    for held in rest.split_whitespace() {
                        match held {
                            "shift" => state.mods.shift = true,
                            "ctrl" => state.mods.control = true,
                            "alt" => state.mods.alt = true,
                            "super" => state.mods.meta = true,
                            _ => {}
                        }
                    }
                }
                "uri" => {
                    uris.push_str(rest);
                    uris.push('\n');
                }
                _ => {}
            }
        }
        state.files = if dragging? { parse_uri_list(&uris) } else { Vec::new() };
        // Text, links and pictures out of a browser are drags too; only files open a wheel.
        state.dragging = !state.files.is_empty();
        Some(state)
    }

    /// Whether the Tileception behind `socket` knows the `drag` command.
    pub fn supported(socket: &std::path::Path) -> bool {
        request(socket, "drag").is_ok_and(|reply| parse(&reply).is_some())
    }

    pub struct Tileception {
        socket: PathBuf,
        last: DragState,
        asked: Option<Instant>,
    }

    impl Tileception {
        pub fn connect() -> Option<Tileception> {
            Some(Tileception::at(socket()?))
        }

        pub fn at(socket: PathBuf) -> Tileception {
            Tileception { socket, last: DragState::default(), asked: None }
        }
    }

    impl Backend for Tileception {
        fn poll(&mut self) -> DragState {
            let idle = !self.last.dragging && self.asked.is_some_and(|t| t.elapsed() < IDLE_INTERVAL);
            if !idle {
                self.asked = Some(Instant::now());
                // A compositor that went away or stopped answering reads as "no drag", keeping the cursor.
                self.last = request(&self.socket, "drag")
                    .ok()
                    .and_then(|reply| parse(&reply))
                    .unwrap_or(DragState { cursor: self.last.cursor, ..DragState::default() });
            }
            self.last.clone()
        }

        fn release_is_drop(&self) -> bool {
            true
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

    #[cfg(unix)]
    #[test]
    fn parses_tileception_drag_reports() {
        let st = tileception::parse("dragging yes\npointer 812.4,430.6\nmods shift super\nuri file:///home/me/My%20File.txt\nuri file:///tmp/b.png\n").unwrap();
        assert!(st.dragging);
        assert_eq!(st.cursor, (812, 431));
        assert_eq!(st.mods, Mods { shift: true, control: false, alt: false, meta: true });
        assert_eq!(st.files, vec![PathBuf::from("/home/me/My File.txt"), PathBuf::from("/tmp/b.png")]);

        // Nothing dragged: the pointer and keys are still reported.
        let st = tileception::parse("dragging no\npointer 5,6\nmods ctrl alt\n").unwrap();
        assert!(!st.dragging && st.files.is_empty());
        assert_eq!((st.cursor, st.mods.control, st.mods.alt), ((5, 6), true, true));

        // Dragged text or a link is not a file drag, and neither is a list not read yet.
        assert!(!tileception::parse("dragging yes\npointer 1,1\nmods\n").unwrap().dragging);
        assert!(!tileception::parse("dragging yes\npointer 1,1\nmods shift\nuri https://example.com/x\n").unwrap().dragging);

        // A Tileception without the command, or some other reply.
        assert_eq!(tileception::parse("error: unknown command \"drag\"\n"), None);
        assert_eq!(tileception::parse("framed 1 overview false focus none\n"), None);
        assert_eq!(tileception::parse("dragging yes\npointer nowhere\n"), None);
    }

    /// A stand-in compositor: answers each connection's one command line with the next reply.
    #[cfg(unix)]
    fn fake_tileception(name: &str, replies: Vec<&'static str>) -> PathBuf {
        use std::io::{BufRead, BufReader, Write};
        let path = std::env::temp_dir().join(format!("citrus-test-{}-{name}.sock", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        std::thread::spawn(move || {
            for reply in replies {
                let Ok((mut stream, _)) = listener.accept() else { return };
                let mut line = String::new();
                BufReader::new(&stream).read_line(&mut line).unwrap();
                assert_eq!(line, "drag\n");
                stream.write_all(reply.as_bytes()).unwrap();
            }
        });
        path
    }

    #[cfg(unix)]
    #[test]
    fn polls_tileception_over_its_socket() {
        let drag = "dragging yes\npointer 100,200\nmods shift\nuri file:///tmp/a.png\n";
        let path = fake_tileception("poll", vec![drag, drag, "dragging no\npointer 110,210\nmods\n"]);
        assert!(tileception::supported(&path));
        let mut backend = tileception::Tileception::at(path.clone());
        assert!(backend.release_is_drop());
        let st = backend.poll();
        assert!(st.dragging && st.mods.shift);
        assert_eq!((st.cursor, st.files), ((100, 200), vec![PathBuf::from("/tmp/a.png")]));
        // During a drag every poll asks again, so the drop is seen at once.
        let st = backend.poll();
        assert!(!st.dragging && st.files.is_empty());
        assert_eq!(st.cursor, (110, 210));
        // The compositor is gone: no drag, and the cursor stays where it was.
        std::thread::sleep(std::time::Duration::from_millis(60));
        let st = backend.poll();
        assert!(!st.dragging);
        assert_eq!(st.cursor, (110, 210));
        let _ = std::fs::remove_file(path);
    }

    #[cfg(unix)]
    #[test]
    fn an_older_tileception_is_not_supported() {
        let path = fake_tileception("old", vec!["error: unknown command \"drag\"\n"]);
        assert!(!tileception::supported(&path));
        let _ = std::fs::remove_file(path);
    }
}
