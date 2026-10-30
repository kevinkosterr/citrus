//! Sending files to LocalSend apps (protocol v2, github.com/localsend/protocol), the same way the
//! macOS app does: announce on multicast, collect who answers, then prepare-upload and upload.
//! Citrus only sends; anyone asking to send to it gets a 403.

mod discovery;
mod server;

pub use discovery::Discovery;

use citrus_core::{Error, Result, bail, settings};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

pub const DEFAULT_PORT: u16 = 53317;
pub const MULTICAST_GROUP: [u8; 4] = [224, 0, 0, 167];
pub const API: &str = "/api/localsend/v2";
pub const VERSION: &str = "2.0";

/// The body of an announcement, a `/register` call and `prepare-upload`'s `info`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo {
    pub alias: String,
    #[serde(default = "version")]
    pub version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_model: Option<String>,
    /// Unknown values read as "desktop", as the official app does.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_type: Option<String>,
    pub fingerprint: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub protocol: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub download: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub announce: Option<bool>,
}

fn version() -> String {
    VERSION.into()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct FileEntry {
    id: String,
    file_name: String,
    size: u64,
    file_type: String,
}

#[derive(Serialize)]
struct PrepareUpload<'a> {
    info: DeviceInfo,
    files: &'a HashMap<String, FileEntry>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Prepared {
    session_id: String,
    files: HashMap<String, String>,
}

/// A peer found on the network: who it is, and how to reach it.
#[derive(Debug, Clone, PartialEq)]
pub struct Device {
    pub host: String,
    pub port: u16,
    /// "http" or "https"
    pub scheme: String,
    pub info: DeviceInfo,
}

impl Device {
    pub fn alias(&self) -> &str {
        &self.info.alias
    }

    /// The SF Symbol name the wheel shows (the UI maps it to its own icon).
    pub fn symbol(&self) -> &'static str {
        match self.info.device_type.as_deref() {
            Some("mobile") => "iphone",
            Some("web") => "globe",
            Some("headless") | Some("server") => "server.rack",
            _ => "desktopcomputer",
        }
    }

    fn base(&self) -> String {
        let host = if self.host.contains(':') { format!("[{}]", self.host) } else { self.host.clone() };
        format!("{}://{host}:{}{API}", self.scheme, self.port)
    }
}

/// Our id, made once and kept in settings.
pub fn fingerprint() -> String {
    let current = settings::current().local_send_fingerprint;
    if !current.is_empty() {
        return current;
    }
    let mut bytes = [0u8; 32];
    let _ = getrandom::fill(&mut bytes);
    let f: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    let _ = settings::update(|s| s.local_send_fingerprint = f.clone());
    f
}

pub fn our_info(port: Option<u16>, announce: Option<bool>) -> DeviceInfo {
    let alias = settings::current().local_send_alias.trim().to_string();
    DeviceInfo {
        alias: if alias.is_empty() { host_name() } else { alias },
        version: VERSION.into(),
        device_model: Some(if cfg!(windows) { "Windows".into() } else { "Linux".into() }),
        device_type: Some("desktop".into()),
        fingerprint: fingerprint(),
        port,
        protocol: Some("http".into()),
        download: Some(false),
        announce,
    }
}

fn host_name() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .ok()
        .or_else(|| std::fs::read_to_string("/etc/hostname").ok().map(|s| s.trim().to_string()))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Citrus".into())
}

/// Peers use self-signed certificates and are identified by fingerprint, so, like the official app,
/// the client accepts whatever certificate a peer shows.
pub(crate) fn agent(timeout: Option<Duration>) -> ureq::Agent {
    let tls = ureq::tls::TlsConfig::builder().disable_verification(true).build();
    ureq::Agent::config_builder().tls_config(tls).timeout_global(timeout).http_status_as_error(false).build().into()
}

fn post_json(agent: &ureq::Agent, url: &str, body: &str) -> Result<(u16, String)> {
    let mut resp = agent.post(url).header("Content-Type", "application/json").send(body).map_err(|e| Error::new(format!("Could not reach the device: {e}")))?;
    let status = resp.status().as_u16();
    let text = resp.body_mut().read_to_string().unwrap_or_default();
    Ok((status, text))
}

/// `POST /register` on an address the user typed, https first, then http.
pub fn lookup(host: &str, port: u16) -> Result<Device> {
    let body = serde_json::to_string(&our_info(None, None))?;
    let agent = agent(Some(Duration::from_secs(3)));
    for scheme in ["https", "http"] {
        let device = Device { host: host.into(), port, scheme: scheme.into(), info: our_info(None, None) };
        if let Ok((200, text)) = post_json(&agent, &format!("{}/register", device.base()), &body)
            && let Ok(info) = serde_json::from_str(&text)
        {
            return Ok(Device { info, ..device });
        }
    }
    bail!("Could not reach {host}:{port}.")
}

/// Folders go as their files, named by their path inside the dropped folder.
fn outgoing(paths: &[PathBuf]) -> Vec<(PathBuf, FileEntry)> {
    fn walk(p: &Path, root: &Path, out: &mut Vec<(PathBuf, FileEntry)>) {
        if p.is_dir() {
            let mut children: Vec<PathBuf> = std::fs::read_dir(p).into_iter().flatten().filter_map(|e| e.ok().map(|e| e.path())).collect();
            children.sort();
            for c in children.into_iter().filter(|c| !c.file_name().is_some_and(|n| n.to_string_lossy().starts_with('.'))) {
                walk(&c, root, out);
            }
            return;
        }
        let name = p.strip_prefix(root).unwrap_or(p).to_string_lossy().replace('\\', "/");
        if out.iter().any(|(_, e)| e.file_name == name) {
            return;
        }
        let size = std::fs::metadata(p).map(|m| m.len()).unwrap_or(0);
        let file_type = mime_guess::from_path(p).first_or_octet_stream().to_string();
        out.push((p.to_path_buf(), FileEntry { id: format!("f{}", out.len() + 1), file_name: name, size, file_type }));
    }
    let mut out = Vec::new();
    for p in paths {
        walk(p, p.parent().unwrap_or(Path::new("")), &mut out);
    }
    out
}

/// Asks `device` to accept the files, then uploads them. `pin` is asked when the receiver wants one;
/// `None` gives up. Any failure tells the receiver to forget the session.
pub fn send(paths: &[PathBuf], device: &Device, pin: &dyn Fn() -> Option<String>, progress: &(dyn Fn(f64) + Sync)) -> Result<()> {
    let files = outgoing(paths);
    if files.is_empty() {
        bail!("Nothing to send.");
    }
    let entries: HashMap<String, FileEntry> = files.iter().map(|(_, e)| (e.id.clone(), e.clone())).collect();
    let body = serde_json::to_string(&PrepareUpload { info: our_info(None, None), files: &entries })?;
    // prepare-upload waits for a person to tap Accept.
    let http = agent(Some(Duration::from_secs(300)));
    let mut pin_value: Option<String> = None;
    let mut prepared: Option<Prepared> = None;
    for attempt in 0..4 {
        let mut url = format!("{}/prepare-upload", device.base());
        if let Some(p) = &pin_value {
            url += &format!("?pin={p}");
        }
        let (status, text) = post_json(&http, &url, &body)?;
        match status {
            200 => {
                prepared = Some(serde_json::from_str(&text).map_err(|_| Error::new("The receiver sent an unexpected reply."))?);
                break;
            }
            204 => bail!("Nothing to send."),
            401 if attempt < 3 => match pin().filter(|p| !p.is_empty()) {
                Some(p) => pin_value = Some(p),
                None => bail!("A PIN is required."),
            },
            401 => bail!("A PIN is required."),
            403 => bail!("{} declined the files.", device.alias()),
            409 => bail!("{} is busy with another transfer.", device.alias()),
            429 => bail!("Too many attempts. Try again in a moment."),
            code => bail!("The receiver answered with an error ({code})."),
        }
    }
    let Some(prepared) = prepared else { bail!("A PIN is required.") };
    let accepted: Vec<&(PathBuf, FileEntry)> = files.iter().filter(|(_, e)| prepared.files.contains_key(&e.id)).collect();
    if accepted.is_empty() {
        bail!("{} declined the files.", device.alias());
    }
    let total = accepted.iter().map(|(_, e)| e.size).sum::<u64>().max(1);
    let sent = Arc::new(AtomicU64::new(0));
    let upload_agent = agent(None);
    for (path, entry) in accepted {
        let token = &prepared.files[&entry.id];
        let url = format!("{}/upload?sessionId={}&fileId={}&token={}", device.base(), prepared.session_id, entry.id, token);
        let mut reader = Counting { inner: std::fs::File::open(path)?, sent: sent.clone(), total, progress };
        let result = upload_agent
            .post(&url)
            .header("Content-Type", "application/octet-stream")
            .header("Content-Length", entry.size.to_string())
            .send(ureq::SendBody::from_reader(&mut reader));
        let status = result.as_ref().map(|r| r.status().as_u16()).unwrap_or(0);
        if !(status == 200 || status == 204) {
            let _ = agent_short().post(&format!("{}/cancel?sessionId={}", device.base(), prepared.session_id)).send_empty();
            match status {
                0 => bail!("Could not reach {}.", device.alias()),
                403 => bail!("The receiver rejected the upload."),
                409 => bail!("{} is busy with another transfer.", device.alias()),
                422 => bail!("The receiver reported a checksum mismatch."),
                code => bail!("The receiver answered with an error ({code})."),
            }
        }
    }
    progress(1.0);
    Ok(())
}

fn agent_short() -> ureq::Agent {
    agent(Some(Duration::from_secs(5)))
}

struct Counting<'a> {
    inner: std::fs::File,
    sent: Arc<AtomicU64>,
    total: u64,
    progress: &'a (dyn Fn(f64) + Sync),
}

/// Reports bytes as ureq reads the file, so big videos stream instead of sitting in memory.
impl Read for Counting<'_> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.inner.read(buf)?;
        let done = self.sent.fetch_add(n as u64, Ordering::Relaxed) + n as u64;
        (self.progress)((done as f64 / self.total as f64).min(0.99));
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folders_go_as_their_files() {
        let d = std::env::temp_dir().join(format!("citrus-ls-{}", std::process::id()));
        std::fs::create_dir_all(d.join("trip/day 1")).unwrap();
        std::fs::write(d.join("trip/a.jpg"), "a").unwrap();
        std::fs::write(d.join("trip/day 1/b.mp4"), "bb").unwrap();
        std::fs::write(d.join("trip/.DS_Store"), "x").unwrap();
        let files = outgoing(&[d.join("trip")]);
        let names: Vec<&str> = files.iter().map(|(_, e)| e.file_name.as_str()).collect();
        assert_eq!(names, vec!["trip/a.jpg", "trip/day 1/b.mp4"]);
        assert_eq!(files[0].1.file_type, "image/jpeg");
        assert_eq!(files[1].1.size, 2);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn device_info_matches_the_wire_format() {
        let json = r#"{"alias":"Phone","version":"2.1","deviceModel":"Pixel","deviceType":"mobile","fingerprint":"abc","port":53317,"protocol":"https","download":true}"#;
        let info: DeviceInfo = serde_json::from_str(json).unwrap();
        assert_eq!(info.device_model.as_deref(), Some("Pixel"));
        let d = Device { host: "fe80::1".into(), port: 53317, scheme: "https".into(), info };
        assert_eq!(d.base(), "https://[fe80::1]:53317/api/localsend/v2");
        assert_eq!(d.symbol(), "iphone");
    }
}
