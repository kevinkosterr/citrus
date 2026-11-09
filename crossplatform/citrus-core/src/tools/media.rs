use super::{each, needs_editor};
use crate::convert::ffmpeg;
use crate::kind::{FileKind, extension};
use crate::{Progress, Result, bail, output};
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

/// Keeps `start…end` seconds without re-encoding when it can; called by the trim window.
pub fn trim(file: &Path, start: f64, end: f64, progress: Progress) -> Result<PathBuf> {
    if end <= start {
        bail!("The end must come after the start");
    }
    let out = output::path_for(file, &extension(file), " trimmed");
    let (ss, to) = (format!("{start:.3}"), format!("{:.3}", end - start));
    ffmpeg(file, &out, &["-ss", &ss, "-t", &to, "-c", "copy", "-avoid_negative_ts", "make_zero"], progress)?;
    Ok(out)
}
