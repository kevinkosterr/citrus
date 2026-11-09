#!/usr/bin/env python3
"""Run spec/conformance/cases.json against any Citrus CLI.

    python3 scripts/conformance.py --cli macos/.build/debug/Citrus           # macOS app binary
    python3 scripts/conformance.py --cli crossplatform/target/debug/citrus

Fixtures are made here with the standard library (and ffmpeg for media), so the repo carries no
binaries. Each case runs in its own temp folder; output is expected beside the original.
"""
import argparse, fnmatch, io, json, math, os, shutil, struct, subprocess, sys, tarfile, tempfile, wave, zipfile, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PLATFORM = {"darwin": "macos", "win32": "windows"}.get(sys.platform, "linux")


# MARK: Fixtures

def png(path, w=64, h=48):
    rows = b"".join(b"\x00" + b"".join(bytes((x * 4 % 256, y * 5 % 256, 128)) for x in range(w)) for y in range(h))
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def pdf(path, pages=("Page one", "Page two")):
    objs = ["<< /Type /Catalog /Pages 2 0 R >>", None, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Title (Citrus Fixture) /Author (Citrus Fixture Author) >>"]
    kids = []
    for text in pages:
        stream = f"BT /F1 24 Tf 72 700 Td ({text}) Tj ET".encode()
        objs.append(f"<< /Length {len(stream)} >>\nstream\n{stream.decode()}\nendstream")
        objs.append(f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {len(objs)} 0 R >>")
        kids.append(f"{len(objs)} 0 R")
    objs[1] = f"<< /Type /Pages /Kids [{' '.join(kids)}] /Count {len(kids)} >>"
    out, offsets = io.BytesIO(), []
    out.write(b"%PDF-1.4\n")
    for i, o in enumerate(objs, 1):
        offsets.append(out.tell()); out.write(f"{i} 0 obj\n{o}\nendobj\n".encode())
    xref = out.tell()
    out.write(f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode())
    for off in offsets: out.write(f"{off:010d} 00000 n \n".encode())
    out.write(f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R /Info 4 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
    open(path, "wb").write(out.getvalue())


def tone(path, seconds=1.0, rate=44100):
    with wave.open(path, "wb") as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(rate)
        frames = b"".join(struct.pack("<hh", s, s) for s in (int(8000 * math.sin(2 * math.pi * 440 * i / rate)) for i in range(int(seconds * rate))))
        w.writeframes(frames)


def clip(path):
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=320x240:rate=25:duration=1",
                    "-f", "lavfi", "-i", "sine=frequency=440:duration=1", "-c:v", "libx264", "-pix_fmt", "yuv420p",
                    "-c:a", "aac", "-shortest", path], check=True)


SRT = "1\n00:00:01,000 --> 00:00:02,500\n<i>Hello there</i>\n\n2\n00:00:03,000 --> 00:00:04,000\nGeneral Kenobi\n"
VTT = "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nHello there\n\n00:00:03.000 --> 00:00:04.000\nGeneral Kenobi\n"


def make_fixture(name, d):
    p = os.path.join(d, name.rstrip("/"))
    if name == "folder/":
        os.makedirs(os.path.join(p, "sub"))
        open(os.path.join(p, "a.txt"), "w").write("a\n"); open(os.path.join(p, "sub", "b.txt"), "w").write("b\n")
    elif name == "talk.srt": open(p, "w").write(SRT)
    elif name == "talk.vtt": open(p, "w").write(VTT)
    elif name == "people.csv": open(p, "w", newline="").write('name,age\nAda,36\n"Grace, Brewster",85\n')
    elif name == "notes.txt": open(p, "w").write("Some notes.\n")
    elif name == "blob.citrusdata": open(p, "wb").write(bytes(range(256)))
    elif name == "readme.md": open(p, "w").write("# Citrus\n\nDrag a file and **drop it** on a slice.\n")
    elif name == "bundle.zip":
        with zipfile.ZipFile(p, "w") as z: z.writestr("inner.txt", "zipped\n"); z.writestr("second.txt", "two\n")
    elif name == "dot.png": png(p)
    elif name == "two.pdf": pdf(p)
    elif name == "tone.wav": tone(p)
    elif name == "clip.mp4": clip(p)
    else: raise SystemExit(f"no recipe for fixture {name}")
    return p


# MARK: Checks

def probe(path, entry):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", entry, "-of", "default=nw=1:nk=1", path],
                         capture_output=True, text=True).stdout.split()
    return out[0] if out else None


def image_size(data):
    if data[:8] == b"\x89PNG\r\n\x1a\n": return list(struct.unpack(">II", data[16:24]))
    if data[:3] == b"GIF": return list(struct.unpack("<HH", data[6:10]))
    if data[:2] == b"BM": return [struct.unpack("<i", data[18:22])[0], abs(struct.unpack("<i", data[22:26])[0])]
    if data[:2] == b"\xff\xd8":
        i = 2
        while i < len(data):
            marker, length = data[i + 1], struct.unpack(">H", data[i + 2:i + 4])[0]
            if marker in (0xC0, 0xC1, 0xC2): h, w = struct.unpack(">HH", data[i + 5:i + 9]); return [w, h]
            i += 2 + length
    return None


def check(case, d, proc, have):
    e = case["expect"]
    problems = []
    if "exit" in e:
        if proc.returncode != e["exit"]: problems.append(f"exit {proc.returncode}, expected {e['exit']}")
        return problems
    if proc.returncode != 0:
        return [f"exit {proc.returncode}: {proc.stderr.strip() or proc.stdout.strip()}"]
    for s in e.get("stdout_contains", []):
        if s not in proc.stdout: problems.append(f"stdout lacks {s!r}")
    if "file" not in e: return problems
    out = os.path.join(d, e["file"])
    if not os.path.exists(out):
        made = sorted(os.listdir(d))
        return problems + [f"no {e['file']!r}; folder has {made}"]
    data = open(out, "rb").read()
    text = data.decode("utf-8", "replace")
    if "starts_with" in e and not text.startswith(e["starts_with"]): problems.append(f"does not start with {e['starts_with']!r}")
    for s in e.get("contains", []):
        if s not in text: problems.append(f"lacks {s!r}")
    for s in e.get("not_contains", []):
        if s in text: problems.append(f"still has {s!r}")
    for s in e.get("not_contains_bytes", []):
        if s.encode() in data: problems.append(f"still has bytes {s!r}")
    if "magic" in e and not data.hex().startswith(e["magic"]): problems.append(f"magic {data[:4].hex()}, expected {e['magic']}")
    if "magic_any" in e and not any(data.hex().startswith(m) for m in e["magic_any"]): problems.append(f"magic {data[:4].hex()}")
    if "image_size" in e and image_size(data) not in (None, e["image_size"]): problems.append(f"size {image_size(data)}, expected {e['image_size']}")
    if "json" in e and json.loads(text) != e["json"]: problems.append(f"json {text[:120]!r}")
    if "zip_contains" in e:
        names = zipfile.ZipFile(out).namelist()
        problems += [f"zip lacks {n}" for n in e["zip_contains"] if n not in names]
    if "tar_contains" in e:
        names = [n.lstrip("./") for n in tarfile.open(out).getnames()]
        problems += [f"tar lacks {n}" for n in e["tar_contains"] if n not in names]
    if "pdf_pages" in e:
        n = data.count(b"/Type /Page") - data.count(b"/Type /Pages") or data.count(b"/Type/Page") - data.count(b"/Type/Pages")
        if n != e["pdf_pages"]: problems.append(f"{n} pages, expected {e['pdf_pages']}")
    if "duration" in e and have("ffprobe"):
        want, tol = e["duration"]
        got = float(probe(out, "format=duration") or 0)
        if abs(got - want) > tol: problems.append(f"duration {got:.2f}s, expected {want}±{tol}")
    if "channels" in e and have("ffprobe"):
        got = int(probe(out, "stream=channels") or 0)
        if got != e["channels"]: problems.append(f"{got} channels, expected {e['channels']}")
    return problems


def main():
    # Windows consoles default to a legacy code page that has no ✔ or ✘.
    for stream in (sys.stdout, sys.stderr): stream.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--cli", required=True, help="path to the Citrus binary")
    ap.add_argument("--only", help="run cases whose id matches this glob")
    ap.add_argument("--platform", default=PLATFORM, help="platform to evaluate `platforms`/`@platform` against")
    args = ap.parse_args()
    cli = os.path.abspath(args.cli)
    have = lambda tool: tool == f"@{args.platform}" or (not tool.startswith("@") and shutil.which(tool) is not None)
    cases = json.load(open(os.path.join(ROOT, "spec", "conformance", "cases.json")))["cases"]
    passed = failed = skipped = 0
    for case in cases:
        if args.only and not fnmatch.fnmatch(case["id"], args.only): continue
        why = None
        if args.platform not in case.get("platforms", [args.platform]): why = "not on this platform"
        elif "requires" in case and not have(case["requires"]): why = f"needs {case['requires']}"
        elif "requires_any" in case and not any(map(have, case["requires_any"])): why = f"needs one of {case['requires_any']}"
        elif case["fixture"] == "clip.mp4" and not have("ffmpeg"): why = "needs ffmpeg for the fixture"
        if why:
            skipped += 1; print(f"- {case['id']}: skipped ({why})"); continue
        with tempfile.TemporaryDirectory(prefix="citrus-conf-") as d:
            src = make_fixture(case["fixture"], d)
            for name in case.get("before", []): open(os.path.join(d, name), "wb").write(b"taken")
            try:
                proc = subprocess.run([cli] + case["run"] + [src], capture_output=True, text=True, timeout=120, cwd=d)
                problems = check(case, d, proc, have)
            except subprocess.TimeoutExpired:
                problems = ["timed out after 120 s"]
            if problems:
                failed += 1; print(f"✘ {case['id']}: " + "; ".join(problems))
            else:
                passed += 1; print(f"✔ {case['id']}")
    print(f"\n{passed} passed, {failed} failed, {skipped} skipped")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
