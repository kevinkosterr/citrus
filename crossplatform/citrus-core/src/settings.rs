//! Settings, stored as TOML in the platform config folder. The keys mirror `Preferences` on macOS.

use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::{OnceLock, RwLock};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Modifier {
    Shift,
    Control,
    Alt,
    /// The Windows key or Super.
    Meta,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OutputMode {
    BesideOriginal,
    Folder,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    pub convert_modifier: Modifier,
    pub tools_modifier: Modifier,
    pub actions_modifier: Modifier,
    /// `None` turns the keyboard shortcut off.
    pub hot_key: Option<String>,
    pub output_mode: OutputMode,
    pub output_folder: PathBuf,
    pub ffmpeg_path: Option<PathBuf>,
    pub image_quality: f64,
    /// Grow the wheel out of the cursor when it appears, instead of showing it at once.
    pub animate_wheel: bool,
    pub launch_at_login: bool,
    pub local_send_alias: String,
    pub local_send_port: u16,
    /// A random id, made once, so peers can tell this computer apart and it ignores its own announcements.
    pub local_send_fingerprint: String,
    /// Wayland only: show the floating drop bubble.
    pub drop_bubble: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            convert_modifier: Modifier::Shift,
            tools_modifier: Modifier::Control,
            actions_modifier: Modifier::Alt,
            hot_key: Some("Ctrl+Enter".into()),
            output_mode: OutputMode::BesideOriginal,
            output_folder: dirs::download_dir().unwrap_or_else(std::env::temp_dir),
            ffmpeg_path: None,
            image_quality: 0.85,
            animate_wheel: true,
            launch_at_login: true,
            local_send_alias: String::new(),
            local_send_port: 53317,
            local_send_fingerprint: String::new(),
            drop_bubble: true,
        }
    }
}

fn slot() -> &'static RwLock<Settings> {
    static SETTINGS: OnceLock<RwLock<Settings>> = OnceLock::new();
    SETTINGS.get_or_init(|| RwLock::new(load()))
}

pub fn current() -> Settings {
    slot().read().unwrap().clone()
}

/// Applies a change and saves it.
pub fn update(change: impl FnOnce(&mut Settings)) -> crate::Result<()> {
    let mut s = slot().write().unwrap();
    change(&mut s);
    save(&s)
}

/// `CITRUS_CONFIG` overrides the file, so tests and the conformance run never touch real settings.
pub fn path() -> PathBuf {
    std::env::var_os("CITRUS_CONFIG")
        .map(PathBuf::from)
        .unwrap_or_else(|| dirs::config_dir().unwrap_or_else(std::env::temp_dir).join("Citrus").join("settings.toml"))
}

fn load() -> Settings {
    std::fs::read_to_string(path()).ok().and_then(|s| toml::from_str(&s).ok()).unwrap_or_default()
}

fn save(s: &Settings) -> crate::Result<()> {
    let p = path();
    if let Some(dir) = p.parent() {
        std::fs::create_dir_all(dir)?;
    }
    std::fs::write(p, toml::to_string_pretty(s)?)?;
    Ok(())
}
