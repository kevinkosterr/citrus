# Citrus for Windows and Linux

The same idea as the macOS app (drag a file, hold a key, drop it on a slice), built in Rust. The macOS
app stays native Swift; both builds share **`spec/`**: the catalog of what every wheel offers
(`spec/catalog.json`), the command-line contract (`spec/cli.md`) and a conformance suite that runs
against either build (`scripts/conformance.py`).

| Crate | What it does |
| --- | --- |
| `citrus-core` | File kinds, output naming, settings, every conversion and tool. Reads the catalog at build time. |
| `citrus-cli` | `citrus --list / --convert / --tool / --localsend-devices / --localsend-send`, headless. |
| `citrus-localsend` | Sending to LocalSend apps (protocol v2), the stand-in for AirDrop. Interoperates with the macOS app. |
| `citrus-platform` | Drag detection, the Actions wheel, the file manager menu, launch at login. |
| `citrus-app` | The tray app: the wheel window, the job toast, Settings, the drop bubble. |

## How the wheel opens

| Desktop | While dragging | Without dragging |
| --- | --- | --- |
| Windows 10/11 | Hold **⇧ Shift** / **Ctrl** / **Alt** while dragging; the wheel appears under the cursor and you drop on a slice. No permissions or hooks are needed. | Explorer context menu › Citrus › Convert / Tools / Actions |
| Linux, X11 | The same: the drag is read from the XDND selection. | Nautilus scripts › Citrus, Dolphin › Citrus |
| Linux, [Tileception](https://github.com/robinvandernoord/tileception) | The same as macOS, for every app: Citrus asks Tileception's command socket (`tileception msg drag`) what is being dragged, where the pointer is and which keys are held, opens the wheel under the cursor, and runs the slice the pointer is over when you let go. Needs a Tileception with the `drag` command (see below); older ones behave like any other Wayland desktop. | Same file manager entries |
| Linux, Wayland | Wayland keeps other apps' drags private, so the wheel cannot appear mid-drag. Drop files on the **floating bubble** instead, holding a key to pick the wheel; then click a slice. Apps running under XWayland still work like X11. | Same file manager entries |

### Tileception

Tileception answers one-line commands on a socket (`$TILECEPTION_SOCKET`, or `tileception-$WAYLAND_DISPLAY.sock`
in `$XDG_RUNTIME_DIR`). Citrus sends `drag` about 60 times a second during a drag (20 otherwise) and expects:

```text
dragging yes
pointer 812.0,430.5
mods shift ctrl
uri file:///home/me/My%20File.txt
```

with one `uri` line per file and any of `shift ctrl alt super` after `mods`. The command is proposed in
[robinvandernoord/tileception#44](https://github.com/robinvandernoord/tileception/pull/44); until Tileception
ships it, [`contrib/tileception-drag-command.patch`](contrib/tileception-drag-command.patch) adds it (made
against Tileception `913a8d7`, v0.13.0). The wheel window is an X11 override-redirect window there, so
Tileception does not tile it; such a window gets no keys, so a wheel opened from the file manager menu is
picked with a click and closes when the pointer moves away from it.

Keys can be changed in Settings. On Windows, Explorer also reads Shift/Ctrl/Alt to choose move, copy or
link; Citrus is the drop target, so it always copies and never moves the original.

## Helpers

Everything in the core is built in except what needs an outside program. Missing helpers grey out the
slices that need them, with the reason in the toast; `citrus --helpers` lists what was found.

| Helper | Used for |
| --- | --- |
| ffmpeg (+ ffprobe) | All audio and video; reading HEIC/AVIF. Installers should ship it. |
| LibreOffice | Slides, DOC, nicer PDFs of documents and spreadsheets |
| pandoc | Richer document conversions (lists, tables, links survive) |
| pdftoppm (poppler) or mutool (MuPDF) | PDF → JPG/PNG/PPTX, PDF OCR |
| qpdf | PDF password, remove password, better compression |
| Tesseract | OCR |
| rembg | Remove BG |
| heif-enc (libheif) | Saving HEIC |
| 7-Zip or unar | Extracting RAR and 7z |

## Building and testing

```bash
cd crossplatform
cargo test --workspace
cargo build --release
python3 ../scripts/conformance.py --cli target/release/citrus
```

Linux needs the X11 and xkbcommon development headers (`libxcb1-dev libxkbcommon-dev` on Debian/Ubuntu).
`CITRUS_CONFIG=/some/file.toml` points the settings somewhere else, which tests and the conformance run use.

`citrus-app --demo <file> <convert|tools|actions> <out.png>` renders a wheel to a PNG and quits, on any OS.

## Not there yet

- The Crop, Trim and Add background editors, and the Float shelf, are greyed out. The PDF password prompt works.
- Keyboard mode (a global shortcut on the file manager's selection). The context menu entries cover the same need for now.
- LocalSend receivers that ask for a PIN decline; there is no PIN prompt yet.
- Office automation over COM on Windows (Word, Excel, PowerPoint) for higher-fidelity documents and slides; LibreOffice does it today.
- Installers (MSIX/winget, AppImage/Flatpak) that bundle ffmpeg and the other helpers. The release workflow uploads plain archives.
- This code has been built and unit-tested on macOS and cross-checked to compile for Windows and Linux; the drag
  detection, tray, Explorer menu and Wayland bubble have not yet been run on real Windows or Linux desktops.
- Tileception: the socket protocol is tested against a stand-in compositor; neither Citrus under a real
  Tileception nor the Tileception patch itself (Linux-only, not compiled here) has been run yet.
