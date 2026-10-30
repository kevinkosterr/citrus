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
}

#[derive(Clone)]
pub struct Instance {
    pending: Arc<Mutex<Pending>>,
}

pub enum Request {
    Wheel(WheelKind, Vec<PathBuf>),
    Settings,
}

/// Sends the request to a running Citrus. `true` means it was taken and this process can exit.
pub fn forward(kind: Option<WheelKind>, files: &[PathBuf]) -> bool {
    let Ok(mut s) = TcpStream::connect_timeout(&(Ipv4Addr::LOCALHOST, PORT).into(), Duration::from_millis(300)) else { return false };
    let line = match kind {
        Some(k) => format!("wheel\t{}\t{}\n", k.id(), files.iter().map(|f| f.display().to_string()).collect::<Vec<_>>().join("\t")),
        None => "settings\n".to_string(),
    };
    s.write_all(line.as_bytes()).is_ok()
}

impl Instance {
    /// Listens for later launches; `None` if the port is busy.
    pub fn listen(ctx: egui::Context) -> Option<Instance> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, PORT)).ok()?;
        let me = Instance { pending: Arc::default() };
        let pending = me.pending.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut line = String::new();
                if BufReader::new(stream).read_line(&mut line).is_err() {
                    continue;
                }
                let mut parts = line.trim_end_matches('\n').split('\t');
                let mut p = pending.lock().unwrap();
                match parts.next() {
                    Some("wheel") => {
                        let kind = WheelKind::ALL.into_iter().find(|k| Some(k.id()) == parts.next());
                        p.kind = p.kind.or(kind);
                        p.files.extend(parts.filter(|s| !s.is_empty()).map(PathBuf::from));
                        p.first.get_or_insert_with(Instant::now);
                    }
                    Some("settings") => p.settings = true,
                    _ => {}
                }
                drop(p);
                ctx.request_repaint_after(GATHER);
            }
        });
        Some(me)
    }

    /// A request, once the gathering window has passed.
    pub fn take(&self) -> Option<Request> {
        let mut p = self.pending.lock().unwrap();
        if std::mem::take(&mut p.settings) {
            return Some(Request::Settings);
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
