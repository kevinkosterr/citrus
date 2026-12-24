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
| `citrus-platform` | Drag detection, the Actions wheel, the file manager menu, the global shortcut, launch at login. |
| `citrus-app` | The tray app: the wheel window, the job toast, Settings, the drop bubble. |

## How the wheel opens

| Desktop | While dragging | Without dragging |
| --- | --- | --- |
| Windows 10/11 | Hold **⇧ Shift** / **Ctrl** / **Alt** while dragging; the wheel appears under the cursor and you drop on a slice. No permissions or hooks are needed. | Explorer context menu › Citrus › Convert / Tools / Actions |
| Linux, X11 | The same: the drag is read from the XDND selection. | Nautilus scripts › Citrus, Dolphin › Citrus |
| Linux, Wayland | Wayland keeps other apps' drags private, so the wheel cannot appear mid-drag. Drop files on the **floating bubble** instead, then hold a wheel's key to switch to it and click a slice. Apps running under XWayland still work like X11. | The keyboard shortcut below, and the same file manager entries |

### From the keyboard (Linux)

Copy files in the file manager (Ctrl+C) and press **Ctrl+Enter**: the Convert wheel opens with a slice
highlighted, as it does on macOS for Finder's selection. Hold the Tools or Actions key to switch wheels,
Tab and Shift+Tab cycle them, the arrow keys choose, Enter applies and Escape cancels. The key is chosen
in Settings (Ctrl+Enter, Alt+Enter, Shift+Super+Enter or off).

The shortcut is registered through the XDG GlobalShortcuts portal (KDE Plasma, GNOME 48 and later,
Hyprland). The desktop asks once to confirm the key and can change it afterwards. Where there is no such
portal (Sway, older GNOME, most X11 sessions), bind a key to `citrus-app --keyboard` in the desktop's
keyboard settings; it does the same on every OS. Reading the clipboard uses `wl-paste` (wl-clipboard) on
Wayland and `xclip` on X11.

Linux file managers do not tell other apps what is selected, which is why the files are taken from the
clipboard instead; and Wayland does not say where the cursor is, so there the wheel opens mid-screen.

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
- A global shortcut on Windows and on X11 without a portal; `citrus-app --keyboard` bound to a key covers it.
- LocalSend receivers that ask for a PIN decline; there is no PIN prompt yet.
- Office automation over COM on Windows (Word, Excel, PowerPoint) for higher-fidelity documents and slides; LibreOffice does it today.
- Installers (MSIX/winget, AppImage/Flatpak) that bundle ffmpeg and the other helpers. The release workflow uploads plain archives.
- This code has been built and unit-tested on macOS and cross-checked to compile for Windows and Linux; the drag
  detection, tray, Explorer menu, Wayland bubble and portal shortcut have not yet been run on real Windows or Linux desktops.
