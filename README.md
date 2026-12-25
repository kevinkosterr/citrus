<p align="center">
  <img src="macos/Support/Logo.svg" width="140" alt="Citrus logo: a grapefruit wedge">
</p>

<h1 align="center">Citrus</h1>

<p align="center">
  <strong>A local file converter utility for macOS, Windows and Linux.</strong><br>
  Drag a file, hold a modifier key, drop it on a slice.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white" alt="macOS 14 or later">
  <a href="crossplatform/README.md"><img src="https://img.shields.io/badge/Windows-10%20%7C%2011-0078D6?logo=windows&logoColor=white" alt="Windows 10 and 11"></a>
  <a href="crossplatform/README.md"><img src="https://img.shields.io/badge/Linux-X11%20%7C%20Wayland-FCC624?logo=linux&logoColor=black" alt="Linux on X11 and Wayland"></a>
  <img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white" alt="Swift 5">
  <img src="https://img.shields.io/badge/license-MIT-2ea44f" alt="MIT license">
</p>

Citrus turns a file into the format you need without opening an app, uploading anything, or
breaking your flow. It is an open-source alternative to [Tangerine](https://tangerineformac.com/):
the same idea (radial menus that appear around a file while you drag it) with its own look and
an open implementation built on Apple's frameworks. On macOS 26 and later the wheel is a
Liquid Glass ring that lets your desktop show through. Besides converting, it can hand files to
any phone or PC on your network through [LocalSend](#send-with-localsend), not only to Apple
devices over AirDrop.

<p align="center">
<img src=".github/docs/wheel.png" width="260" alt="Convert wheel on Liquid Glass in dark mode">
<img src=".github/docs/wheel-actions.png" width="260" alt="Actions wheel with the LocalSend slice, in dark mode">
</p>

| While dragging a file… | …a wheel appears |
| --- | --- |
| hold **⇧ Shift** | **Convert** – target formats for that kind of file |
| hold **⌘ Command** | **Tools** – crop, trim, compress, split, merge, remove background… |
| hold **⌃ Control** | **Actions** – AirDrop, LocalSend, Float, Copy, Move, Copy Path, Terminal, Reveal, Trash |

Output is always a new copy beside the original (or in a folder picked in Settings). Keys can
be remapped in Settings. Citrus opens at login by default; turn that off in Settings › General.

Select files in Finder and press **⌃ Return** to open the same wheel without a mouse: arrow keys
choose, Return applies, Tab or the Tools/Actions key switches wheels, Escape cancels. The key
can be changed or turned off in Settings › Keys.

## Send with LocalSend

<p align="center">
<img src=".github/docs/wheel-devices.png" width="260" alt="Send to wheel listing nearby LocalSend devices">
</p>

AirDrop only reaches Apple devices. The **LocalSend** slice of the Actions wheel sends files to
any phone or computer running [LocalSend](https://localsend.org) (Android, Windows, Linux, iOS)
over your own network. Drop on it and the wheel turns into a wheel of nearby devices; click one
and the other side asks whether to accept. Progress shows in the usual toast, where ✕ cancels the
transfer. Folders are sent as their files. Citrus only sends and never receives files; macOS asks
for local network access once. Set the name other devices see, and the port, in Settings › LocalSend.

## Building

Requires macOS 14 Sonoma or later and Xcode 16+. Citrus is a plain SwiftPM executable; there is
no Xcode project. It lives in `macos/`, next to the Windows and Linux port in `crossplatform/`, and
every command below runs from there. `scripts/bundle.sh` wraps the binary into an `.app` bundle.

```bash
git clone https://github.com/kevinkosterr/citrus && cd citrus/macos
make app          # release build → build/Citrus.app
make run          # make app && open build/Citrus.app
```

Optional helpers that unlock more formats (MP3, MKV, DOCX, RAR…) are found at runtime:

```bash
brew install ffmpeg webp pandoc unar
```

### Running while developing

Citrus is a menu bar agent, so it has no window to look for. The quickest loop is a debug build
driven from the command line, which runs the same engine without a mouse:

```bash
swift build
.build/debug/Citrus --list photo.heic            # what each wheel would offer for this file
.build/debug/Citrus --convert png photo.heic     # run a Convert slice by id
.build/debug/Citrus --tool compress clip.mp4     # run a Tools slice by id
```

Headless Localsend:

```bash
.build/debug/Citrus --localsend-devices          # list devices on the network (4 s)
.build/debug/Citrus --localsend-send 192.168.1.20 photo.heic clip.mp4
```

Set `CITRUS_DEMO_KEYS=1` with `--demo` to open the wheel in keyboard mode and walk it with
synthetic key presses.

To see a wheel on screen, launch the app with `--demo` and it renders one in the middle of
the display:

```bash
scripts/bundle.sh debug
build/Citrus.app/Contents/MacOS/Citrus --demo photo.heic tools
build/Citrus.app/Contents/MacOS/Citrus --demo photo.heic devices   # the Send to wheel, with made-up devices
```

Add a PNG path as the last argument to save a snapshot and quit; set `CITRUS_APPEARANCE=light`
or `dark` to force the appearance. `--demo-background photo.jpg [snapshot.png]` does the same for the
Add background editor, applies the chosen look and quits; `CITRUS_BACKGROUND=color|gradient|blur|cutout|clear`
picks a preset. The saved snapshot is rendered offscreen, where Liquid Glass
cannot sample what's behind the wheel, so it uses the frosted fallback; the README images are
screen captures of the live wheel instead.

### Running the tests

The unit tests live in `macos/Tests/CitrusTests` and run with the standard Swift Package Manager command:

```bash
swift test
```

The suite builds its own fixtures (images, PDFs, WAV and MP4 files, decks, archives) on the fly, so
it needs nothing besides Xcode. It exercises every converter and tool, the wheel's geometry and
keyboard mode, nested wheels, the job queue, the LocalSend protocol (parser, listener and a complete
send against a fake receiver on loopback) and the headless command line, which it drives through the
freshly built `.build/debug/Citrus` binary. Tests that depend on optional software (ffmpeg, Pages, Numbers,
Keynote, LibreOffice) adapt to what is installed, so a run passes with or without them. To run a
single group:

```bash
swift test --filter SubtitleTests
```

The same suite runs in GitHub Actions on every pull request and on every push to `main`
(see [.github/workflows/tests.yml](.github/workflows/tests.yml)).

## Releases

Releases are automated with [release-please](https://github.com/googleapis/release-please). It reads the
[conventional commits](https://www.conventionalcommits.org) on `main` and keeps a release pull request open
with the changelog and the next version. Merging that pull request tags the commit, builds the macOS,
Windows and Linux packages and publishes them as a GitHub release
(see [.github/workflows/release.yml](.github/workflows/release.yml)). All platforms share one version.

## AI disclaimer

Citrus was fully developed with AI (Claude Code). I don't personally know Swift, I just vibe-coded this tool for fun. Features are tested by a human, but it may still contain mistakes. Back up important files before converting them, and please [open an issue](https://github.com/kevinkosterr/citrus/issues) if you find any bugs.

## License

MIT. See [LICENSE](LICENSE).
