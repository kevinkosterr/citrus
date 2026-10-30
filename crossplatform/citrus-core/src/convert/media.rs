//! Audio and video. macOS uses AVFoundation; everywhere else ffmpeg does all of it, so installers ship it.

use super::Converter;
use crate::catalog::Entry;
use crate::kind::FileKind;
use crate::{Progress, Result, bail, helpers, output};
use std::ffi::OsString;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub struct MediaConverter;

impl Converter for MediaConverter {
    fn availability(&self, _file: &Path, _format: &Entry) -> std::result::Result<Option<String>, String> {
        if helpers::current().ffmpeg.is_none() {
            return Err("Needs ffmpeg. Install it or set its path in Settings.".into());
        }
        Ok(None)
    }

    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let out = output::path_for(file, &format.ext, "");
        let video = FileKind::of(file) == FileKind::Video;
        let args: Vec<&str> = match format.id.as_str() {
            "mp3" => vec!["-vn", "-c:a", "libmp3lame", "-q:a", "2"],
            "m4a" => vec!["-vn", "-c:a", "aac", "-b:a", "192k"],
            "wav" => vec!["-vn", "-c:a", "pcm_s16le"],
            "aiff" => vec!["-vn", "-c:a", "pcm_s16be"],
            "flac" => vec!["-vn", "-c:a", "flac"],
            "ogg" => vec!["-vn", "-c:a", "libvorbis", "-q:a", "5"],
            "opus" => vec!["-vn", "-c:a", "libopus", "-b:a", "128k"],
            "wma" => vec!["-vn", "-c:a", "wmav2", "-b:a", "192k"],
            "mp4" | "mov" => vec!["-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "medium", "-crf", "20", "-c:a", "aac", "-movflags", "+faststart"],
            "mkv" => vec!["-c:v", "libx264", "-crf", "20", "-c:a", "aac"],
            "webm" => vec!["-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-c:a", "libopus"],
            "avi" => vec!["-c:v", "mpeg4", "-q:v", "4", "-c:a", "libmp3lame"],
            "wmv" => vec!["-c:v", "wmv2", "-q:v", "4", "-c:a", "wmav2"],
            "gif" if video => vec!["-vf", "fps=12,scale='min(640,iw)':-2:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse", "-loop", "0"],
            other => bail!("Unknown media target {other}"),
        };
        ffmpeg(file, &out, &args, progress)?;
        Ok(vec![out])
    }
}

/// Runs ffmpeg on one input, reporting progress from its `-progress` output against the input duration.
pub fn ffmpeg(input: &Path, out: &Path, args: &[&str], progress: Progress) -> Result<()> {
    let h = helpers::current();
    let Some(ffmpeg) = h.ffmpeg else { bail!("Needs ffmpeg") };
    let duration = h.ffprobe.as_ref().and_then(|p| probe_duration(p, input)).unwrap_or(0.0);
    let mut cmd_args: Vec<OsString> = vec!["-v".into(), "error".into(), "-y".into(), "-i".into(), input.into()];
    cmd_args.extend(args.iter().map(OsString::from));
    cmd_args.extend(["-progress".into(), "pipe:1".into(), "-nostats".into(), out.into()]);
    let mut child = Command::new(&ffmpeg).args(&cmd_args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
    if let Some(stdout) = child.stdout.take() {
        for line in BufReader::new(stdout).lines().map_while(std::result::Result::ok) {
            if let Some(us) = line.strip_prefix("out_time_us=").and_then(|v| v.parse::<f64>().ok())
                && duration > 0.0
            {
                progress((us / 1e6 / duration).clamp(0.0, 1.0));
            }
        }
    }
    let result = child.wait_with_output()?;
    if !result.status.success() {
        let _ = std::fs::remove_file(out);
        let err = String::from_utf8_lossy(&result.stderr);
        bail!("ffmpeg: {}", err.lines().rev().find(|l| !l.trim().is_empty()).unwrap_or("failed").trim());
    }
    progress(1.0);
    Ok(())
}

pub fn probe_duration(ffprobe: &Path, input: &Path) -> Option<f64> {
    let out = helpers::run(ffprobe, crate::args!["-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", input]).ok()?;
    out.trim().parse().ok()
}
