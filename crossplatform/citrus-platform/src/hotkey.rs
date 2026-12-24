//! The system-wide shortcut that opens the wheel from the keyboard, like `HotKey` on macOS.
//!
//! Linux asks the desktop for it through the XDG GlobalShortcuts portal, the only way a Wayland app
//! gets a key while another window has the keyboard. The desktop confirms the key with the user once
//! and may let them pick another. Desktops without that portal bind a key to `citrus-app --keyboard`
//! in their own keyboard settings, which does the same thing.

use std::sync::{Arc, Mutex};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Status {
    Off,
    /// Waiting for the desktop (it may be asking the user to confirm the key).
    Starting,
    /// Bound; the text is the key as the desktop describes it.
    Listening(String),
    Unavailable(String),
}

/// The choices Settings offers, as stored in `Settings::hot_key`. They match the macOS app's
/// ⌃ Return, ⌥ Return and ⇧⌘ Return.
pub const CHOICES: [&str; 3] = ["Ctrl+Enter", "Alt+Enter", "Shift+Super+Enter"];

/// `Ctrl+Enter` → `CTRL+Return`, the portal's spelling (modifiers, then an XKB key name).
pub fn portal_trigger(choice: &str) -> Option<String> {
    let mut parts: Vec<&str> = choice.split('+').map(str::trim).filter(|p| !p.is_empty()).collect();
    let key = parts.pop()?;
    let mut out: Vec<String> = Vec::new();
    for m in parts {
        out.push(
            match m.to_ascii_lowercase().as_str() {
                "ctrl" | "control" => "CTRL",
                "alt" | "option" => "ALT",
                "shift" => "SHIFT",
                "super" | "meta" | "win" | "cmd" | "logo" => "LOGO",
                _ => return None,
            }
            .to_string(),
        );
    }
    out.push(match key.to_ascii_lowercase().as_str() {
        "enter" | "return" => "Return".to_string(),
        "space" => "space".to_string(),
        "esc" | "escape" => "Escape".to_string(),
        "tab" => "Tab".to_string(),
        _ if key.chars().count() == 1 => key.to_ascii_lowercase(),
        _ => key.to_string(),
    });
    Some(out.join("+"))
}

pub struct HotKey {
    on_press: Arc<dyn Fn() + Send + Sync>,
    status: Arc<Mutex<Status>>,
    applied: Option<Option<String>>,
    session: Option<imp::Session>,
}

impl HotKey {
    /// `on_press` runs on a background thread each time the shortcut is pressed.
    pub fn new(on_press: impl Fn() + Send + Sync + 'static) -> HotKey {
        HotKey { on_press: Arc::new(on_press), status: Arc::new(Mutex::new(Status::Off)), applied: None, session: None }
    }

    /// Binds `choice` (`None` turns the shortcut off). Calling it again with the same choice does nothing.
    pub fn apply(&mut self, choice: Option<&str>) {
        let choice = choice.map(str::to_string);
        if self.applied.as_ref() == Some(&choice) {
            return;
        }
        self.applied = Some(choice.clone());
        // Each binding reports into its own slot, so one being torn down cannot overwrite the next.
        self.status = Arc::new(Mutex::new(Status::Off));
        if let Some(old) = self.session.take() {
            old.close();
        }
        let Some(choice) = choice else { return };
        let Some(trigger) = portal_trigger(&choice) else {
            *self.status.lock().unwrap() = Status::Unavailable(format!("“{choice}” is not a key Citrus understands."));
            return;
        };
        *self.status.lock().unwrap() = Status::Starting;
        self.session = imp::start(trigger, self.status.clone(), self.on_press.clone());
    }

    pub fn status(&self) -> Status {
        self.status.lock().unwrap().clone()
    }
}

#[cfg(target_os = "linux")]
mod imp {
    use super::Status;
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicU32, Ordering};
    use std::sync::{Arc, Mutex};
    use zbus::blocking::{Connection, Proxy};
    use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};

    const PORTAL: &str = "org.freedesktop.portal.Desktop";
    const PATH: &str = "/org/freedesktop/portal/desktop";
    const SHORTCUTS: &str = "org.freedesktop.portal.GlobalShortcuts";
    /// The window's app id, which is also the name of the desktop entry.
    const APP_ID: &str = "org.citrus_app.Citrus";
    const SHORTCUT_ID: &str = "open-wheel";
    const NO_PORTAL: &str = "This desktop has no global shortcut service. Bind a key to “citrus-app --keyboard” in its keyboard settings instead.";

    type Dict = HashMap<String, OwnedValue>;

    pub struct Session(Connection);

    impl Session {
        /// Closing the connection ends the portal session and the listening thread with it.
        pub fn close(self) {
            let _ = self.0.close();
        }
    }

    pub fn start(trigger: String, status: Arc<Mutex<Status>>, on_press: Arc<dyn Fn() + Send + Sync>) -> Option<Session> {
        let conn = match Connection::session() {
            Ok(c) => c,
            Err(_) => {
                *status.lock().unwrap() = Status::Unavailable(NO_PORTAL.into());
                return None;
            }
        };
        let thread_conn = conn.clone();
        std::thread::spawn(move || {
            if let Err(e) = listen(&thread_conn, &trigger, &status, &*on_press) {
                let mut s = status.lock().unwrap();
                // A closed connection is the shortcut being changed or turned off, not a failure.
                if !thread_conn.is_closed() {
                    *s = Status::Unavailable(describe(&e));
                }
            }
        });
        Some(Session(conn))
    }

    fn describe(e: &zbus::Error) -> String {
        match e {
            zbus::Error::MethodError(name, _, _)
                if matches!(
                    name.as_str(),
                    "org.freedesktop.DBus.Error.ServiceUnknown"
                        | "org.freedesktop.DBus.Error.UnknownMethod"
                        | "org.freedesktop.DBus.Error.UnknownInterface"
                        | "org.freedesktop.DBus.Error.UnknownObject"
                        | "org.freedesktop.DBus.Error.NameHasNoOwner"
                ) =>
            {
                NO_PORTAL.into()
            }
            zbus::Error::Failure(m) => m.clone(),
            other => format!("The desktop refused the shortcut ({other})."),
        }
    }

    fn token() -> String {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        format!("citrus_{}_{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed))
    }

    /// Makes one portal call and waits for its `Response`. `body` gets the request's handle token.
    /// The request object's path is known beforehand, so the signal is subscribed to before the call.
    fn request<B>(conn: &Connection, shortcuts: &Proxy, method: &str, body: impl FnOnce(&str) -> B) -> zbus::Result<Dict>
    where
        B: serde::Serialize + zbus::zvariant::DynamicType,
    {
        let token = token();
        let sender = conn.unique_name().map(|n| n.trim_start_matches(':').replace('.', "_")).unwrap_or_default();
        let request = Proxy::new(conn, PORTAL, format!("{PATH}/request/{sender}/{token}"), "org.freedesktop.portal.Request")?;
        let mut responses = request.receive_signal("Response")?;
        shortcuts.call_method(method, &body(&token))?;
        let msg = responses.next().ok_or_else(|| zbus::Error::Failure("The desktop did not answer.".into()))?;
        let (code, results): (u32, Dict) = msg.body().deserialize()?;
        match code {
            0 => Ok(results),
            1 => Err(zbus::Error::Failure("The shortcut was declined in the desktop's dialog.".into())),
            _ => Err(zbus::Error::Failure("The desktop could not set up the shortcut.".into())),
        }
    }

    fn listen(conn: &Connection, trigger: &str, status: &Mutex<Status>, on_press: &(dyn Fn() + Send + Sync)) -> zbus::Result<()> {
        // Outside a sandbox the portal cannot tell which app is calling unless it is told. Older
        // portals have no registry and work it out themselves, so a failure here is fine.
        let _ = conn.call_method(Some(PORTAL), PATH, Some("org.freedesktop.host.portal.Registry"), "Register", &(APP_ID, HashMap::<&str, Value>::new()));

        let shortcuts = Proxy::new(conn, PORTAL, PATH, SHORTCUTS)?;
        let activated = shortcuts.receive_signal("Activated")?;

        let session_token = token();
        let created = request(conn, &shortcuts, "CreateSession", |handle| {
            (HashMap::from([("handle_token", Value::from(handle.to_string())), ("session_handle_token", Value::from(session_token.clone()))]),)
        })?;
        // The portal sends the handle as a string, though it is an object path.
        let session = match created.get("session_handle").map(|v| &**v) {
            Some(Value::Str(s)) => s.to_string(),
            Some(Value::ObjectPath(p)) => p.to_string(),
            _ => return Err(zbus::Error::Failure("The desktop did not open a shortcut session.".into())),
        };
        let session = ObjectPath::try_from(session).map_err(|e| zbus::Error::Failure(e.to_string()))?;

        let bound = request(conn, &shortcuts, "BindShortcuts", |handle| {
            let shortcut: HashMap<&str, Value> = HashMap::from([
                ("description", Value::from("Open the Citrus wheel for the copied files")),
                ("preferred_trigger", Value::from(trigger.to_string())),
            ]);
            (session.clone(), vec![(SHORTCUT_ID, shortcut)], "", HashMap::from([("handle_token", Value::from(handle.to_string()))]))
        })?;
        *status.lock().unwrap() = Status::Listening(trigger_description(&bound).unwrap_or_else(|| trigger.to_string()));

        for msg in activated {
            let Ok((from, id, _time, _options)) = msg.body().deserialize::<(OwnedObjectPath, String, u64, Dict)>() else { continue };
            if from.as_str() == session.as_str() && id == SHORTCUT_ID {
                on_press();
            }
        }
        Ok(())
    }

    /// The key the desktop actually bound, which the user may have changed in its dialog.
    fn trigger_description(bound: &Dict) -> Option<String> {
        let list = bound.get("shortcuts")?.try_clone().ok()?;
        let list = Vec::<(String, Dict)>::try_from(list).ok()?;
        let (_, props) = list.into_iter().find(|(id, _)| id == SHORTCUT_ID)?;
        match &**props.get("trigger_description")? {
            Value::Str(s) if !s.is_empty() => Some(s.to_string()),
            _ => None,
        }
    }
}

#[cfg(not(target_os = "linux"))]
mod imp {
    use super::Status;
    use std::sync::{Arc, Mutex};

    pub struct Session;

    impl Session {
        pub fn close(self) {}
    }

    pub fn start(_trigger: String, status: Arc<Mutex<Status>>, _on_press: Arc<dyn Fn() + Send + Sync>) -> Option<Session> {
        *status.lock().unwrap() = Status::Unavailable("Bind a key to “citrus-app --keyboard” to open the wheel from the keyboard.".into());
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn choices_become_portal_triggers() {
        assert_eq!(portal_trigger("Ctrl+Enter").as_deref(), Some("CTRL+Return"));
        assert_eq!(portal_trigger("Alt+Enter").as_deref(), Some("ALT+Return"));
        assert_eq!(portal_trigger("Shift+Super+Enter").as_deref(), Some("SHIFT+LOGO+Return"));
        assert_eq!(portal_trigger("ctrl + alt + K").as_deref(), Some("CTRL+ALT+k"));
        assert_eq!(portal_trigger("Hyper+Enter"), None);
        assert_eq!(portal_trigger(""), None);
        for c in CHOICES {
            assert!(portal_trigger(c).is_some(), "{c}");
        }
    }

    #[test]
    fn applying_the_same_choice_twice_keeps_the_binding() {
        let mut key = HotKey::new(|| {});
        assert_eq!(key.status(), Status::Off);
        key.apply(None);
        assert_eq!(key.status(), Status::Off);
        key.apply(Some("Hyper+Enter"));
        assert!(matches!(key.status(), Status::Unavailable(_)));
    }
}
