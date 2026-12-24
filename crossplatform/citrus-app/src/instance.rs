//! One Citrus at a time. A second launch hands its request to the running one over a localhost
//! socket and exits; requests that arrive close together (Explorer starts one process per selected
//! file) are gathered into a single wheel.

use citrus_core::WheelKind;
use std::io::{BufRead, BufReader, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Next to LocalSend's 53317; only ever bound on loopback.
const PORT: u16 = 53319;
/// Requests this close together open one wheel.
const GATHER: Duration = Duration::from_millis(350);

#[derive(Default)]
struct Pending {
    kind: Option<WheelKind>,
    files: Vec<PathBuf>,
    first: Option<Instant>,
    settings: bool,
    keyboard: bool,
}

impl Pending {
    /// Takes in a line `forward` sent.
    fn read(&mut self, line: &str) {
        let mut parts = line.trim_end_matches('\n').split('\t');
        match parts.next() {
            Some("wheel") => {
                let id = parts.next();
                self.kind = self.kind.or(WheelKind::ALL.into_iter().find(|k| Some(k.id()) == id));
                self.files.extend(parts.filter(|s| !s.is_empty()).map(PathBuf::from));
                self.first.get_or_insert_with(Instant::now);
            }
            Some("settings") => self.settings = true,
            Some("keyboard") => self.keyboard = true,
            _ => {}
        }
    }
}

#[derive(Clone)]
pub struct Instance {
    pending: Arc<Mutex<Pending>>,
}

pub enum Request {
    Wheel(WheelKind, Vec<PathBuf>),
    /// The keyboard shortcut: a wheel on the copied files, driven by the keys.
    Keyboard,
    Settings,
}

/// What this launch was started for.
pub enum Launch<'a> {
    /// No arguments: run in the tray, or open Settings in the Citrus that already is.
    Plain,
    Wheel(WheelKind, &'a [PathBuf]),
    Keyboard,
}

/// Becomes the running Citrus, or hands the request to the one that already is. `None` means this
/// process should exit. Binding is what decides it, so two launches at once cannot both win.
pub fn claim(launch: &Launch) -> Option<TcpListener> {
    for _ in 0..10 {
        if let Ok(listener) = TcpListener::bind((Ipv4Addr::LOCALHOST, PORT)) {
            return Some(listener);
        }
        if forward(launch) {
            return None;
        }
        // The other one is still starting up, or just quit.
        std::thread::sleep(Duration::from_millis(200));
    }
    eprintln!("Citrus is already running, or port {PORT} is taken by another program.");
    None
}

/// Sends the request to a running Citrus. `true` means it was taken.
fn forward(launch: &Launch) -> bool {
    let Ok(mut s) = TcpStream::connect_timeout(&(Ipv4Addr::LOCALHOST, PORT).into(), Duration::from_millis(300)) else { return false };
    let line = match launch {
        Launch::Wheel(k, files) => format!("wheel\t{}\t{}\n", k.id(), files.iter().map(|f| f.display().to_string()).collect::<Vec<_>>().join("\t")),
        Launch::Keyboard => "keyboard\n".to_string(),
        Launch::Plain => "settings\n".to_string(),
    };
    s.write_all(line.as_bytes()).is_ok()
}

impl Instance {
    /// Listens for later launches on the socket `claim` bound.
    pub fn listen(listener: TcpListener, ctx: egui::Context) -> Instance {
        let me = Instance { pending: Arc::default() };
        let pending = me.pending.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut line = String::new();
                if BufReader::new(stream).read_line(&mut line).is_err() {
                    continue;
                }
                let mut p = pending.lock().unwrap();
                p.read(&line);
                let wait = if p.keyboard { Duration::ZERO } else { GATHER };
                drop(p);
                ctx.request_repaint_after(wait);
            }
        });
        me
    }

    /// A request, once the gathering window has passed.
    pub fn take(&self) -> Option<Request> {
        let mut p = self.pending.lock().unwrap();
        if std::mem::take(&mut p.settings) {
            return Some(Request::Settings);
        }
        if std::mem::take(&mut p.keyboard) {
            return Some(Request::Keyboard);
        }
        if p.first.is_some_and(|t| t.elapsed() >= GATHER) {
            let taken = std::mem::take(&mut *p);
            let mut files = taken.files;
            files.dedup();
            return Some(Request::Wheel(taken.kind.unwrap_or(WheelKind::Convert), files));
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_arrive_whole_and_gather_files() {
        for kind in WheelKind::ALL {
            let mut p = Pending::default();
            p.read(&format!("wheel\t{}\t/tmp/a.png\t/tmp/b.png\n", kind.id()));
            p.read(&format!("wheel\t{}\t/tmp/c.png\n", kind.id()));
            assert_eq!(p.kind, Some(kind));
            assert_eq!(p.files, ["/tmp/a.png", "/tmp/b.png", "/tmp/c.png"].map(PathBuf::from));
        }
    }
}
