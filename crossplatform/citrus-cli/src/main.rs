//! `citrus --list/--convert/--tool`: the headless half of Citrus on Windows and Linux, following
//! `spec/cli.md` so `scripts/conformance.py` can drive it like the macOS binary.

use citrus_core::{FileKind, WheelKind, helpers, wheel};
use std::path::PathBuf;
use std::process::exit;

const USAGE: &str = "Citrus – drag-and-drop file converter

  citrus --list <file>               show what the wheels would offer for a file
  citrus --convert <fmt> <file>…     e.g. --convert png photo.webp
  citrus --tool <id> <file>…         e.g. --tool compress clip.mp4
  citrus --helpers                   show which optional helper programs were found
  citrus --localsend-devices [seconds]   list LocalSend devices on the network
  citrus --localsend-send <host[:port]> <file>…   send files to a LocalSend device

  CITRUS_PASSWORD=…                  password for --tool password / unlock
  CITRUS_CONFIG=<file>               use another settings file";

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let Some(cmd) = args.first().map(String::as_str) else {
        println!("{USAGE}");
        exit(2)
    };
    match cmd {
        "--help" | "-h" => println!("{USAGE}"),
        "--list" => {
            let Some(file) = args.get(1) else { usage() };
            let files = vec![PathBuf::from(file)];
            println!("Kind: {}", FileKind::of(&files[0]).title());
            for kind in WheelKind::ALL {
                let items = wheel::build(kind, &files);
                let ids: Vec<String> =
                    items.iter().map(|i| if i.disabled_reason.is_some() { format!("{} (unavailable)", i.id) } else { i.id.clone() }).collect();
                println!("{}: {}", kind.title(), ids.join(", "));
            }
        }
        "--convert" | "--tool" => {
            if args.len() < 3 {
                usage()
            }
            let id = &args[1];
            let files: Vec<PathBuf> = args[2..].iter().map(PathBuf::from).collect();
            let kind = if cmd == "--convert" { WheelKind::Convert } else { WheelKind::Tools };
            let Some(item) = wheel::build(kind, &files).into_iter().find(|i| &i.id == id) else {
                eprintln!("No {} item '{id}' for these files. Try --list.", kind.title().to_lowercase());
                exit(1)
            };
            if let Some(r) = &item.disabled_reason {
                eprintln!("Unavailable: {r}");
                exit(1)
            }
            match item.run(&files, &|_| {}) {
                Ok(()) => println!("Done: {}", item.title),
                Err(e) => {
                    eprintln!("Failed: {e}");
                    exit(1)
                }
            }
        }
        "--helpers" => {
            let h = helpers::current();
            let show = |name: &str, p: &Option<PathBuf>| println!("{name:<11} {}", p.as_ref().map(|p| p.display().to_string()).unwrap_or_else(|| "–".into()));
            show("ffmpeg", &h.ffmpeg);
            show("ffprobe", &h.ffprobe);
            show("pandoc", &h.pandoc);
            show("LibreOffice", &h.soffice);
            show("unar", &h.unar);
            show("7-Zip", &h.sevenzip);
            show("tar", &h.tar);
            show("Tesseract", &h.tesseract);
            show("PDF render", &h.pdf_render);
            show("qpdf", &h.qpdf);
            show("heif-enc", &h.heif_enc);
            show("rembg", &h.rembg);
        }
        "--localsend-devices" => {
            let seconds: u64 = args.get(1).and_then(|s| s.parse().ok()).unwrap_or(4);
            let discovery = citrus_localsend::Discovery::start(|_| {});
            std::thread::sleep(std::time::Duration::from_secs(seconds));
            let devices = discovery.devices();
            if devices.is_empty() {
                println!("No LocalSend devices found in {seconds} s.");
            }
            for d in devices {
                println!("{}\t{}://{}:{}\t{}\t{}", d.alias(), d.scheme, d.host, d.port, d.info.device_model.as_deref().unwrap_or(""), d.info.fingerprint);
            }
        }
        "--localsend-send" => {
            if args.len() < 3 {
                usage()
            }
            let (host, port) = match args[1].rsplit_once(':') {
                Some((h, p)) if !h.contains(':') || h.starts_with('[') => {
                    (h.trim_matches(['[', ']']).to_string(), p.parse().unwrap_or(citrus_localsend::DEFAULT_PORT))
                }
                _ => (args[1].clone(), citrus_localsend::DEFAULT_PORT),
            };
            let files: Vec<PathBuf> = args[2..].iter().map(PathBuf::from).collect();
            let result = citrus_localsend::lookup(&host, port).and_then(|device| {
                println!("Sending to {}…", device.alias());
                let last = std::sync::atomic::AtomicU64::new(u64::MAX);
                citrus_localsend::send(
                    &files,
                    &device,
                    &|| {
                        print!("PIN: ");
                        let _ = std::io::Write::flush(&mut std::io::stdout());
                        let mut s = String::new();
                        std::io::stdin().read_line(&mut s).ok().map(|_| s.trim().to_string())
                    },
                    &|p| {
                        let pct = (p * 100.0) as u64;
                        if last.swap(pct / 10, std::sync::atomic::Ordering::Relaxed) != pct / 10 {
                            println!("{pct}%");
                        }
                    },
                )?;
                println!("Done: sent {} item{} to {}", files.len(), if files.len() == 1 { "" } else { "s" }, device.alias());
                Ok(())
            });
            if let Err(e) = result {
                eprintln!("Failed: {e}");
                exit(1)
            }
        }
        _ => usage(),
    }
}

fn usage() -> ! {
    println!("{USAGE}");
    exit(2)
}
