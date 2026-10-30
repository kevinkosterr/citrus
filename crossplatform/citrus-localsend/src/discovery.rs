use crate::{API, DEFAULT_PORT, Device, DeviceInfo, MULTICAST_GROUP, agent, fingerprint, our_info, server};
use citrus_core::settings;
use socket2::{Domain, Protocol, Socket, Type};
use std::collections::BTreeMap;
use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

type OnChange = Arc<dyn Fn(Vec<Device>) + Send + Sync>;

struct Shared {
    stop: AtomicBool,
    devices: Mutex<BTreeMap<String, Device>>,
    on_change: OnChange,
    own: String,
    port: u16,
}

/// Finds LocalSend devices while it lives: announces on multicast, listens for replies and other
/// apps' announcements, answers `/register`, and knocks on the local /24 if nobody answered.
pub struct Discovery {
    shared: Arc<Shared>,
    listener_port: u16,
}

impl Discovery {
    pub fn start(on_change: impl Fn(Vec<Device>) + Send + Sync + 'static) -> Discovery {
        let port = settings::current().local_send_port;
        let shared = Arc::new(Shared {
            stop: AtomicBool::new(false),
            devices: Mutex::new(BTreeMap::new()),
            on_change: Arc::new(on_change),
            own: fingerprint(),
            port: if port == 0 { DEFAULT_PORT } else { port },
        });
        let (s, stop) = (shared.clone(), shared.clone());
        let listener_port = server::start(
            port,
            move || stop.stop.load(Ordering::Relaxed),
            move |info, host| {
                // A peer that registers says how to reach it.
                let (port, scheme) = (info.port, info.protocol.clone());
                found(&s, info, host, port, scheme)
            },
        )
        .unwrap_or(0);
        let s = shared.clone();
        std::thread::spawn(move || multicast(&s, listener_port));
        let s = shared.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs(1));
            if !s.stop.load(Ordering::Relaxed) && s.devices.lock().unwrap().is_empty() {
                scan(&s, listener_port);
            }
        });
        Discovery { shared, listener_port }
    }

    pub fn devices(&self) -> Vec<Device> {
        sorted(&self.shared)
    }

    pub fn listener_port(&self) -> u16 {
        self.listener_port
    }
}

impl Drop for Discovery {
    fn drop(&mut self) {
        self.shared.stop.store(true, Ordering::Relaxed);
    }
}

fn sorted(s: &Shared) -> Vec<Device> {
    let mut v: Vec<Device> = s.devices.lock().unwrap().values().cloned().collect();
    v.sort_by_key(|d| (d.info.alias.to_lowercase(), d.info.fingerprint.clone()));
    v.truncate(12);
    v
}

fn found(s: &Shared, info: DeviceInfo, host: String, port: Option<u16>, scheme: Option<String>) {
    if info.fingerprint == s.own {
        return;
    }
    let changed = {
        let mut devices = s.devices.lock().unwrap();
        let old = devices.get(&info.fingerprint);
        let device = Device {
            host,
            port: port.or(old.map(|o| o.port)).unwrap_or(s.port),
            scheme: scheme.or(old.map(|o| o.scheme.clone())).unwrap_or_else(|| "https".into()),
            info,
        };
        if old == Some(&device) {
            false
        } else {
            devices.insert(device.info.fingerprint.clone(), device);
            true
        }
    };
    if changed {
        (s.on_change)(sorted(s));
    }
}

fn multicast(s: &Arc<Shared>, listener_port: u16) {
    let Ok(sock) = multicast_socket(s.port) else { return };
    let group = SocketAddrV4::new(Ipv4Addr::from(MULTICAST_GROUP), s.port);
    if let Ok(announcement) = serde_json::to_vec(&our_info(Some(listener_port), Some(true))) {
        let sender = sock.try_clone().ok();
        std::thread::spawn(move || {
            for delay in [0, 500, 1000] {
                std::thread::sleep(Duration::from_millis(delay));
                if let Some(sock) = &sender {
                    let _ = sock.send_to(&announcement, group);
                }
            }
        });
    }
    let mut buf = vec![0u8; 64 * 1024];
    while !s.stop.load(Ordering::Relaxed) {
        let Ok((n, from)) = sock.recv_from(&mut buf) else { continue };
        if let Ok(info) = serde_json::from_slice::<DeviceInfo>(&buf[..n]) {
            let (port, scheme, announce) = (info.port, info.protocol.clone(), info.announce == Some(true));
            let host = from.ip().to_string();
            if announce && info.fingerprint != s.own {
                // Answer an announcement by registering with the sender, as LocalSend apps do.
                let url = format!("{}://{host}:{}{API}/register", scheme.as_deref().unwrap_or("https"), port.unwrap_or(s.port));
                let body = serde_json::to_string(&our_info(Some(listener_port), None)).unwrap_or_default();
                std::thread::spawn(move || {
                    let _ = agent(Some(Duration::from_secs(2))).post(&url).header("Content-Type", "application/json").send(&body);
                });
            }
            found(s, info, host, port, scheme);
        }
    }
}

fn multicast_socket(port: u16) -> std::io::Result<UdpSocket> {
    let sock = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
    sock.set_reuse_address(true)?;
    #[cfg(all(unix, not(target_os = "solaris")))]
    sock.set_reuse_port(true)?;
    sock.bind(&SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, port).into())?;
    sock.set_multicast_loop_v4(false)?;
    sock.join_multicast_v4(&Ipv4Addr::from(MULTICAST_GROUP), &Ipv4Addr::UNSPECIFIED)?;
    sock.set_read_timeout(Some(Duration::from_millis(300)))?;
    Ok(sock.into())
}

/// `POST /register` on every address of each local /24, 32 at a time.
fn scan(s: &Arc<Shared>, listener_port: u16) {
    let mut hosts: Vec<Ipv4Addr> = Vec::new();
    for iface in if_addrs::get_if_addrs().unwrap_or_default() {
        let if_addrs::IfAddr::V4(v4) = iface.addr else { continue };
        if v4.ip.is_loopback() || v4.ip.is_link_local() {
            continue;
        }
        let ip = u32::from(v4.ip);
        let base = ip & u32::from(v4.netmask).max(0xffff_ff00);
        hosts.extend((1..255).map(|h| base | h).filter(|&a| a != ip).map(Ipv4Addr::from));
    }
    let queue = Arc::new(Mutex::new(hosts));
    let body = serde_json::to_string(&our_info(Some(listener_port), None)).unwrap_or_default();
    let workers: Vec<_> = (0..32)
        .map(|_| {
            let (queue, s, body) = (queue.clone(), s.clone(), body.clone());
            std::thread::spawn(move || {
                let agent = agent(Some(Duration::from_millis(1500)));
                while !s.stop.load(Ordering::Relaxed) {
                    let Some(host) = queue.lock().unwrap().pop() else { break };
                    for scheme in ["https", "http"] {
                        let url = format!("{scheme}://{host}:{}{API}/register", s.port);
                        let Ok(mut resp) = agent.post(&url).header("Content-Type", "application/json").send(&body) else { continue };
                        if resp.status() != 200 {
                            continue;
                        }
                        if let Ok(info) = resp.body_mut().read_json::<DeviceInfo>() {
                            found(&s, info, host.to_string(), Some(s.port), Some(scheme.into()));
                            break;
                        }
                    }
                }
            })
        })
        .collect();
    for w in workers {
        let _ = w.join();
    }
}
