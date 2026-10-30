use super::Converter;
use crate::catalog::Entry;
use crate::{Progress, Result, output};
use std::path::{Path, PathBuf};

pub struct SubtitleConverter;

impl Converter for SubtitleConverter {
    fn convert(&self, file: &Path, format: &Entry, progress: Progress) -> Result<Vec<PathBuf>> {
        let cues = parse(&std::fs::read_to_string(file)?);
        let out = output::path_for(file, &format.ext, "");
        let s = match format.id.as_str() {
            "srt" => srt(&cues),
            "vtt" => vtt(&cues),
            _ => cues.iter().map(|c| plain(&c.text)).collect::<Vec<_>>().join("\n"),
        };
        std::fs::write(&out, s)?;
        progress(1.0);
        Ok(vec![out])
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Cue {
    pub start: f64,
    pub end: f64,
    pub text: String,
}

/// SRT and VTT share a shape: blocks split by blank lines, each with a `start --> end` line.
pub fn parse(text: &str) -> Vec<Cue> {
    let text = text.replace("\r\n", "\n");
    let mut cues = Vec::new();
    for block in text.split("\n\n") {
        let lines: Vec<&str> = block.split('\n').filter(|l| !l.is_empty()).collect();
        let Some(ti) = lines.iter().position(|l| l.contains("-->")) else { continue };
        let parts: Vec<&str> = lines[ti].split("-->").collect();
        let (Some(s), Some(e)) = (parts.first().and_then(|p| time(p)), parts.get(1).and_then(|p| time(p))) else { continue };
        if parts.len() != 2 {
            continue;
        }
        cues.push(Cue { start: s, end: e, text: lines[ti + 1..].join("\n") });
    }
    cues
}

fn time(raw: &str) -> Option<f64> {
    let t = raw.trim().split(' ').next().unwrap_or("").replace(',', ".");
    let comps: Vec<&str> = t.split(':').collect();
    let mut total: f64 = comps.last()?.parse().ok()?;
    if comps.len() >= 2 {
        total += comps[comps.len() - 2].parse::<f64>().ok()? * 60.0;
    }
    if comps.len() >= 3 {
        total += comps[comps.len() - 3].parse::<f64>().ok()? * 3600.0;
    }
    Some(total)
}

/// Works in whole milliseconds so 61.123 does not print as 122 ms.
fn stamp(t: f64, sep: char) -> String {
    let total = (t.max(0.0) * 1000.0).round() as u64;
    let (h, m, s, ms) = (total / 3_600_000, total % 3_600_000 / 60_000, total % 60_000 / 1000, total % 1000);
    format!("{h:02}:{m:02}:{s:02}{sep}{ms:03}")
}

/// Cue text without `<i>`, `<b>`, `<c.class>` and similar markup.
fn plain(text: &str) -> String {
    let mut out = String::new();
    let mut in_tag = false;
    for c in text.chars() {
        match c {
            '<' => in_tag = true,
            '>' if in_tag => in_tag = false,
            _ if !in_tag => out.push(c),
            _ => {}
        }
    }
    out
}

fn srt(cues: &[Cue]) -> String {
    cues.iter()
        .enumerate()
        .map(|(i, c)| format!("{}\n{} --> {}\n{}\n", i + 1, stamp(c.start, ','), stamp(c.end, ','), plain(&c.text)))
        .collect::<Vec<_>>()
        .join("\n")
}

fn vtt(cues: &[Cue]) -> String {
    "WEBVTT\n\n".to_string() + &cues.iter().map(|c| format!("{} --> {}\n{}\n", stamp(c.start, '.'), stamp(c.end, '.'), c.text)).collect::<Vec<_>>().join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_srt_and_writes_vtt() {
        let cues = parse("1\r\n00:00:01,000 --> 00:00:02,500\r\n<i>Hi</i>\r\n\r\n2\r\n01:01:01,123 --> 01:01:02,000\r\nBye\r\n");
        assert_eq!(cues.len(), 2);
        assert_eq!(cues[1].start, 3661.123);
        assert!(vtt(&cues).starts_with("WEBVTT\n\n00:00:01.000 --> 00:00:02.500\n<i>Hi</i>\n"));
        assert!(srt(&cues).contains("2\n01:01:01,123 --> 01:01:02,000\nBye\n"));
    }

    #[test]
    fn vtt_settings_after_the_end_time_are_ignored() {
        let cues = parse("WEBVTT\n\n00:01.000 --> 00:02.000 align:start\nHello\n");
        assert_eq!(cues, vec![Cue { start: 1.0, end: 2.0, text: "Hello".into() }]);
    }
}
