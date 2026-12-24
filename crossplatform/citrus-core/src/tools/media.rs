use super::{each, needs_editor};
use crate::convert::{ffmpeg, probe_duration};
use crate::kind::{FileKind, extension};
use crate::{Progress, Result, bail, helpers, output};
use std::path::{Path, PathBuf};

pub fn run(kind: FileKind, id: &str, files: &[PathBuf], progress: Progress) -> Result<()> {
    let video = kind == FileKind::Video;
    let (ext, suffix, args): (&str, &str, Vec<&str>) = match (video, id) {
        (_, "trim") => return Err(needs_editor("Trim")),
        (true, "compress") => (
            "mp4",
            " compressed",
            vec![
                "-vf",
                "scale=-2:'min(720,ih)'",
                "-c:v",
                "libx264",
                "-crf",
                "26",
                "-preset",
                "medium",
                "-pix_fmt",
                "yuv420p",
                "-c:a",
                "aac",
                "-b:a",
                "128k",
                "-movflags",
                "+faststart",
            ],
        ),
        (true, "audio") => ("m4a", "", vec!["-vn", "-c:a", "aac", "-b:a", "192k"]),
        (true, "mute") => ("mp4", " muted", vec!["-an", "-c:v", "copy"]),
        (true, "frame") => ("jpg", " frame", vec!["-ss", "1", "-frames:v", "1", "-q:v", "2"]),
        (true, "rotate") => ("", " rotated", vec!["-vf", "transpose=1", "-c:a", "copy"]),
        (_, "strip") => ("", " clean", vec!["-map_metadata", "-1", "-map_chapters", "-1", "-c", "copy"]),
        (false, "compress") => ("m4a", " compressed", vec!["-vn", "-c:a", "aac", "-b:a", "96k", "-ac", "2", "-ar", "44100"]),
        (false, "mono") => ("m4a", " mono", vec!["-vn", "-c:a", "aac", "-b:a", "128k", "-ac", "1", "-ar", "44100"]),
        (false, "normalize") => ("", " normalized", vec!["-af", "loudnorm=I=-16:TP=-1.5:LRA=11"]),
        (_, other) => bail!("No {} tool '{other}'", kind.title().to_lowercase()),
    };
    each(files, progress, |file, p| {
        let out_ext = if ext.is_empty() { extension(file) } else { ext.to_string() };
        let out = output::path_for(file, &out_ext, suffix);
        // A clip a second long or shorter has no frame at 1 s; take the first one instead. Newer
        // ffmpeg fails there, older releases (6.x) exit cleanly without writing anything.
        if id == "frame" {
            let wrote = ffmpeg(file, &out, &args, p).is_ok() && std::fs::metadata(&out).is_ok_and(|m| m.len() > 0);
            if wrote {
                return Ok(());
            }
            return ffmpeg(file, &out, &["-frames:v", "1", "-q:v", "2"], p);
        }
        ffmpeg(file, &out, &args, p)
    })
}

/// The length in seconds, for the trim window.
pub fn duration(file: &Path) -> Result<f64> {
    let ffprobe = helpers::current().ffprobe.ok_or_else(|| crate::Error::new("Trimming needs ffprobe, which comes with ffmpeg."))?;
    match probe_duration(&ffprobe, file) {
        Some(d) if d > 0.0 => Ok(d),
        _ => bail!("Cannot read duration"),
    }
}

/// Keeps `start…end` seconds; called by the trim window. Re-encodes, as macOS does: copying the
/// streams could only cut at the nearest keyframe.
pub fn trim(file: &Path, start: f64, end: f64, progress: Progress) -> Result<PathBuf> {
    if end <= start {
        bail!("The end must come after the start");
    }
    let video = FileKind::of(file) == FileKind::Video;
    let out = output::path_for(file, if video { "mp4" } else { "m4a" }, " trimmed");
    let (ss, t) = (format!("{start:.3}"), format!("{:.3}", end - start));
    let mut args = vec!["-ss", &ss, "-t", &t];
    if video {
        args.extend(["-c:v", "libx264", "-crf", "18", "-preset", "medium", "-pix_fmt", "yuv420p", "-movflags", "+faststart"]);
    } else {
        args.push("-vn");
    }
    args.extend(["-c:a", "aac", "-b:a", "192k"]);
    ffmpeg(file, &out, &args, progress)?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trimming_keeps_the_chosen_seconds() {
        let Some(ffmpeg) = helpers::current().ffmpeg.filter(|_| helpers::current().ffprobe.is_some()) else { return };
        let d = tempfile::tempdir().unwrap();
        for (name, source) in [("a.mp4", "testsrc=d=4:s=64x48"), ("a.wav", "sine=d=4")] {
            let src = d.path().join(name);
            helpers::run(&ffmpeg, crate::args!["-v", "error", "-f", "lavfi", "-i", source, &src]).unwrap();
            assert!((duration(&src).unwrap() - 4.0).abs() < 0.1);
            let out = trim(&src, 1.0, 2.5, &|_| {}).unwrap();
            assert!((duration(&out).unwrap() - 1.5).abs() < 0.15, "{}", out.display());
        }
    }
}
