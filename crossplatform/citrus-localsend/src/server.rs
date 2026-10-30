//! What Citrus answers while it looks for devices: peers `register` with us, anyone asking to send
//! gets a polite 403. Plain HTTP on the LocalSend port (or any free one), one short request per connection.

use crate::{API, DeviceInfo, our_info};
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::time::Duration;

/// Starts the listener and returns the port it got.
pub fn start(port: u16, should_stop: impl Fn() -> bool + Send + 'static, on_register: impl Fn(DeviceInfo, String) + Send + 'static) -> Option<u16> {
    let listener = TcpListener::bind(("0.0.0.0", port)).or_else(|_| TcpListener::bind(("0.0.0.0", 0))).ok()?;
    let actual = listener.local_addr().ok()?.port();
    listener.set_nonblocking(true).ok()?;
    std::thread::spawn(move || {
        while !should_stop() {
            match listener.accept() {
                Ok((stream, peer)) => {
                    let _ = handle(stream, &peer.ip().to_string(), actual, &on_register);
                }
                Err(_) => std::thread::sleep(Duration::from_millis(50)),
            }
        }
    });
    Some(actual)
}

fn handle(mut stream: TcpStream, peer: &str, port: u16, on_register: &dyn Fn(DeviceInfo, String)) -> std::io::Result<()> {
    stream.set_nonblocking(false)?;
    stream.set_read_timeout(Some(Duration::from_secs(3)))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    let mut parts = line.split_whitespace();
    let (method, target) = (parts.next().unwrap_or("").to_string(), parts.next().unwrap_or("").to_string());
    let path = target.split('?').next().unwrap_or("");
    let mut length = 0usize;
    loop {
        let mut h = String::new();
        if reader.read_line(&mut h)? == 0 || h == "\r\n" || h == "\n" {
            break;
        }
        if let Some((k, v)) = h.split_once(':')
            && k.eq_ignore_ascii_case("content-length")
        {
            length = v.trim().parse().unwrap_or(0).min(1 << 20);
        }
    }
    let mut body = vec![0u8; length];
    reader.read_exact(&mut body)?;
    let ours = || serde_json::to_string(&our_info(Some(port), None)).unwrap_or_default();
    let (status, text) = match (method.as_str(), path.strip_prefix(API).unwrap_or("")) {
        ("POST", "/register") => match serde_json::from_slice::<DeviceInfo>(&body) {
            Ok(info) => {
                on_register(info, peer.to_string());
                (200, ours())
            }
            Err(_) => (400, r#"{"message":"Invalid body"}"#.into()),
        },
        ("GET", "/info") => (200, ours()),
        ("POST", "/prepare-upload") | ("POST", "/prepare-download") => (403, r#"{"message":"Citrus only sends files"}"#.into()),
        _ => (404, r#"{"message":"Not found"}"#.into()),
    };
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        _ => "Not Found",
    };
    write!(stream, "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}", text.len())?;
    stream.flush()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    #[test]
    fn answers_register_and_refuses_uploads() {
        let (tx, rx) = mpsc::channel();
        let port = start(0, || false, move |info, host| tx.send((info.alias, host)).unwrap()).unwrap();
        let agent = crate::agent(Some(Duration::from_secs(3)));
        let peer = r#"{"alias":"Phone","fingerprint":"zzz","port":53317,"protocol":"https"}"#;
        let mut r = agent.post(format!("http://127.0.0.1:{port}{API}/register")).header("Content-Type", "application/json").send(peer).unwrap();
        assert_eq!(r.status(), 200);
        let me: DeviceInfo = r.body_mut().read_json().unwrap();
        assert_eq!(me.port, Some(port));
        assert_eq!(rx.recv_timeout(Duration::from_secs(2)).unwrap(), ("Phone".to_string(), "127.0.0.1".to_string()));
        let r = agent.post(format!("http://127.0.0.1:{port}{API}/prepare-upload")).send("{}").unwrap();
        assert_eq!(r.status(), 403);
    }
}
