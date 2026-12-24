//! The desktop portal. `GlobalShortcuts` is the one way a Wayland app hears about a key while another
//! app has the keyboard: the compositor sends `Activated` when a bound shortcut goes down and
//! `Deactivated` when it is let go, during a drag too. `Settings` tells light from dark.

use crate::Shortcut;
use crate::overlay::{Events, Msg};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use zbus::blocking::{Connection, Proxy};
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};

const DESKTOP: &str = "org.freedesktop.portal.Desktop";
const PATH: &str = "/org/freedesktop/portal/desktop";
const INTERFACE: &str = "org.freedesktop.portal.GlobalShortcuts";
/// The window's app id, which is also the name of the desktop entry.
const APP_ID: &str = "org.citrus_app.Citrus";

type Dict = HashMap<String, OwnedValue>;

fn text(error: impl std::fmt::Display) -> String {
    error.to_string()
}

fn token() -> String {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    format!("citrus_{}_{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed))
}

pub struct Keys {
    pub state: crate::Keys,
    pub session: Option<Session>,
}

#[derive(Clone)]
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
        // Outside a sandbox the portal cannot tell which app is calling unless it is told. Older
        // portals have no registry and work it out themselves, so a failure here is fine.
        let _ = conn.call_method(Some(DESKTOP), PATH, Some("org.freedesktop.host.portal.Registry"), "Register", &(APP_ID, HashMap::<&str, Value>::new()));
        let portal = Proxy::new(&conn, DESKTOP, PATH, INTERFACE).map_err(text)?;
        let sender = conn.unique_name().ok_or("no D-Bus name")?.as_str().trim_start_matches(':').replace('.', "_");
        let (request, session) = (token(), token());
        let options: HashMap<&str, Value> =
            HashMap::from([("handle_token", Value::from(request.as_str())), ("session_handle_token", Value::from(session.as_str()))]);
        respond(&conn, &sender, &request, || portal.call_method("CreateSession", &(options,))).map_err(|e| format!("no GlobalShortcuts portal: {e}"))?;
        let path = format!("{PATH}/session/{sender}/{session}");
        Ok(Session { conn, portal, sender, path })
    }

    /// Binds the shortcuts, then passes each press and release on until the overlay is gone. Binding
    /// can wait on the user (some desktops ask for the keys), so all of it runs on its own thread.
    pub fn listen(self, shortcuts: Vec<Shortcut>, keys: Arc<Mutex<Keys>>, events: Events) {
        let failed = keys.clone();
        let spawned = std::thread::Builder::new().name("citrus-shortcuts".into()).spawn(move || {
            let unavailable = |e: String| {
                eprintln!("Citrus: the wheel shortcuts were not bound: {e}");
                keys.lock().unwrap().state = crate::Keys::Unavailable(e);
                let _ = events.send(Msg::Refresh);
            };
            // Subscribed before binding, so a key pressed right after is not missed.
            let signals = match self.portal.receive_all_signals() {
                Ok(signals) => signals,
                Err(e) => return unavailable(text(e)),
            };
            match self.bind(&shortcuts) {
                Ok(bound) => *keys.lock().unwrap() = Keys { state: crate::Keys::Bound(bound), session: Some(self.clone()) },
                Err(e) => return unavailable(e),
            }
            for message in signals {
                let header = message.header();
                let body = message.body();
                let down = match header.member().map(|m| m.as_str()) {
                    Some("Activated") => true,
                    Some("Deactivated") => false,
                    Some("ShortcutsChanged") => {
                        if let Ok((session, list)) = body.deserialize::<(OwnedObjectPath, Vec<(String, Dict)>)>()
                            && session.as_str() == self.path
                        {
                            keys.lock().unwrap().state = crate::Keys::Bound(named(list));
                        }
                        continue;
                    }
                    _ => continue,
                };
                let Ok((session, id, _time, _options)) = body.deserialize::<(OwnedObjectPath, String, u64, Dict)>() else { continue };
                if session.as_str() == self.path && events.send(Msg::Key { id, down }).is_err() {
                    break;
                }
            }
        });
        if let Err(e) = spawned {
            failed.lock().unwrap().state = crate::Keys::Unavailable(text(e));
        }
    }

    fn bind(&self, shortcuts: &[Shortcut]) -> Result<Vec<(String, String)>, String> {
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
        let mut results = respond(&self.conn, &self.sender, &request, || self.portal.call_method("BindShortcuts", &(session, list, "", options)))?;
        let bound = results.remove("shortcuts").and_then(|v| Vec::<(String, Dict)>::try_from(v).ok()).unwrap_or_default();
        Ok(named(bound))
    }

    /// Has the desktop ask for other keys (version 2 of the portal). `ShortcutsChanged` follows.
    pub fn configure(&self) -> bool {
        let Ok(session) = ObjectPath::try_from(self.path.as_str()) else { return false };
        self.portal.call_method("ConfigureShortcuts", &(session, "", HashMap::<&str, Value>::new())).is_ok()
    }
}

/// Each shortcut with the keys the desktop gave it.
fn named(list: Vec<(String, Dict)>) -> Vec<(String, String)> {
    list.into_iter()
        .map(|(id, about)| {
            let keys = about.get("trigger_description").and_then(|v| <&str>::try_from(v).ok()).unwrap_or_default().to_string();
            (id, keys)
        })
        .collect()
}

/// A portal call answers twice: the method returns at once, and the outcome arrives as a `Response`
/// signal on a request object whose path follows from our name and the token we chose.
fn respond(conn: &Connection, sender: &str, token: &str, call: impl FnOnce() -> zbus::Result<zbus::Message>) -> Result<Dict, String> {
    let request = Proxy::new(conn, DESKTOP, format!("{PATH}/request/{sender}/{token}"), "org.freedesktop.portal.Request").map_err(text)?;
    let mut responses = request.receive_signal("Response").map_err(text)?;
    call().map_err(text)?;
    let message = responses.next().ok_or("the portal dropped the request")?;
    let body = message.body();
    let (code, results) = body.deserialize::<(u32, Dict)>().map_err(text)?;
    match code {
        0 => Ok(results),
        1 => Err("cancelled".into()),
        _ => Err("refused".into()),
    }
}

/// Keeps `dark` in step with the desktop's light or dark setting. Without the portal it stays as it is.
pub fn follow_colour_scheme(dark: Arc<AtomicBool>, events: Events) {
    const SETTINGS: &str = "org.freedesktop.portal.Settings";
    const NAMESPACE: &str = "org.freedesktop.appearance";
    const KEY: &str = "color-scheme";
    // 1 is "prefer dark", 2 "prefer light", 0 no preference.
    fn is_dark(value: &Value) -> Option<bool> {
        match value {
            Value::Value(inner) => is_dark(inner),
            Value::U32(n) => Some(*n == 1),
            _ => None,
        }
    }
    let _ = std::thread::Builder::new().name("citrus-colours".into()).spawn(move || -> zbus::Result<()> {
        let conn = Connection::session()?;
        let settings = Proxy::new(&conn, DESKTOP, PATH, SETTINGS)?;
        let changes = settings.receive_signal("SettingChanged")?;
        let set = |value: &Value| {
            if let Some(now) = is_dark(value) {
                dark.store(now, Ordering::Relaxed);
            }
            events.send(Msg::Refresh).is_ok()
        };
        if let Ok(value) = settings.call::<_, _, OwnedValue>("Read", &(NAMESPACE, KEY)) {
            set(&value);
        }
        for message in changes {
            let body = message.body();
            let Ok((namespace, key, value)) = body.deserialize::<(String, String, OwnedValue)>() else { continue };
            if namespace == NAMESPACE && key == KEY && !set(&value) {
                break;
            }
        }
        Ok(())
    });
}
