//! `org.freedesktop.portal.GlobalShortcuts`: the one way a Wayland app hears about a key while
//! another app has the keyboard. The compositor sends `Activated` when a bound shortcut goes down and
//! `Deactivated` when it is let go, during a drag too.

use crate::Shortcut;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, Ordering};
use zbus::blocking::{Connection, Proxy};
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};

const DESKTOP: &str = "org.freedesktop.portal.Desktop";
const PATH: &str = "/org/freedesktop/portal/desktop";
const INTERFACE: &str = "org.freedesktop.portal.GlobalShortcuts";

fn text(error: impl std::fmt::Display) -> String {
    error.to_string()
}

fn token() -> String {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    format!("citrus_{}_{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed))
}

pub struct Session {
    conn: Connection,
    portal: Proxy<'static>,
    /// Our bus name the way portal object paths spell it: `:1.42` is `1_42`.
    sender: String,
    path: String,
}

impl Session {
    pub fn create() -> Result<Session, String> {
        let conn = Connection::session().map_err(text)?;
        let portal = Proxy::new(&conn, DESKTOP, PATH, INTERFACE).map_err(text)?;
        let sender = conn.unique_name().ok_or("no D-Bus name")?.as_str().trim_start_matches(':').replace('.', "_");
        let (request, session) = (token(), token());
        let options: HashMap<&str, Value> =
            HashMap::from([("handle_token", Value::from(request.as_str())), ("session_handle_token", Value::from(session.as_str()))]);
        respond(&conn, &sender, &request, || portal.call_method("CreateSession", &(options,))).map_err(|e| format!("no GlobalShortcuts portal: {e}"))?;
        let path = format!("{PATH}/session/{sender}/{session}");
        Ok(Session { conn, portal, sender, path })
    }

    /// Binds the shortcuts, then calls `on_key(id, down)` for each press and release until it
    /// returns false. Binding can wait on the user (some desktops ask for the keys), so all of it runs
    /// on a thread of its own.
    pub fn listen(self, shortcuts: Vec<Shortcut>, mut on_key: impl FnMut(String, bool) -> bool + Send + 'static) {
        let spawned = std::thread::Builder::new().name("citrus-shortcuts".into()).spawn(move || {
            // Subscribed before binding, so a key pressed right after is not missed.
            let signals = match self.portal.receive_all_signals() {
                Ok(signals) => signals,
                Err(e) => return eprintln!("Citrus: cannot listen for shortcuts: {e}"),
            };
            if let Err(e) = self.bind(&shortcuts) {
                return eprintln!("Citrus: the wheel shortcuts were not bound: {e}");
            }
            for message in signals {
                let header = message.header();
                let down = match header.member().map(|m| m.as_str()) {
                    Some("Activated") => true,
                    Some("Deactivated") => false,
                    _ => continue,
                };
                let body = message.body();
                let Ok((session, id, _time, _options)) = body.deserialize::<(OwnedObjectPath, String, u64, HashMap<String, OwnedValue>)>() else { continue };
                if session.as_str() == self.path && !on_key(id, down) {
                    break;
                }
            }
        });
        if let Err(e) = spawned {
            eprintln!("Citrus: cannot listen for shortcuts: {e}");
        }
    }

    fn bind(&self, shortcuts: &[Shortcut]) -> Result<(), String> {
        let session = ObjectPath::try_from(self.path.as_str()).map_err(text)?;
        let list: Vec<(&str, HashMap<&str, Value>)> = shortcuts
            .iter()
            .map(|s| {
                let mut about = HashMap::from([("description", Value::from(s.description.as_str()))]);
                if let Some(trigger) = &s.preferred_trigger {
                    about.insert("preferred_trigger", Value::from(trigger.as_str()));
                }
                (s.id.as_str(), about)
            })
            .collect();
        let request = token();
        let options: HashMap<&str, Value> = HashMap::from([("handle_token", Value::from(request.as_str()))]);
        respond(&self.conn, &self.sender, &request, || self.portal.call_method("BindShortcuts", &(session, list, "", options)))
    }
}

/// A portal call answers twice: the method returns at once, and the outcome arrives as a `Response`
/// signal on a request object whose path follows from our name and the token we chose.
fn respond(conn: &Connection, sender: &str, token: &str, call: impl FnOnce() -> zbus::Result<zbus::Message>) -> Result<(), String> {
    let request = Proxy::new(conn, DESKTOP, format!("{PATH}/request/{sender}/{token}"), "org.freedesktop.portal.Request").map_err(text)?;
    let mut responses = request.receive_signal("Response").map_err(text)?;
    call().map_err(text)?;
    let message = responses.next().ok_or("the portal dropped the request")?;
    let body = message.body();
    let (code, _results) = body.deserialize::<(u32, HashMap<String, OwnedValue>)>().map_err(text)?;
    match code {
        0 => Ok(()),
        1 => Err("cancelled".into()),
        _ => Err("refused".into()),
    }
}
