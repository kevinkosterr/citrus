//! `spec/catalog.json`, embedded at build time and filtered to the platform this build runs on.

use serde::Deserialize;
use std::collections::BTreeMap;
use std::sync::OnceLock;

/// The platform name the catalog's `platforms` lists use.
pub const PLATFORM: &str = if cfg!(target_os = "macos") {
    "macos"
} else if cfg!(target_os = "windows") {
    "windows"
} else {
    "linux"
};

#[derive(Debug, Deserialize)]
pub struct Catalog {
    pub kinds: Vec<KindEntry>,
    pub converters: Vec<ConverterEntry>,
    pub tools: BTreeMap<String, Vec<Entry>>,
    pub actions: Vec<Entry>,
    pub wheels: Vec<WheelEntry>,
    pub samples: Vec<Sample>,
}

#[derive(Debug, Deserialize)]
pub struct KindEntry {
    pub id: String,
    pub title: String,
    pub extensions: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct ConverterEntry {
    pub id: String,
    pub kinds: Vec<String>,
    pub omit_own_extension: bool,
    pub formats: Vec<Entry>,
}

/// A format, tool or action: one slice on a wheel.
#[derive(Debug, Clone, Deserialize)]
pub struct Entry {
    pub id: String,
    pub title: String,
    pub symbol: String,
    #[serde(default)]
    pub subtitle: Option<String>,
    /// Formats only: the extension written, empty for "Extract".
    #[serde(default)]
    pub ext: String,
    #[serde(default)]
    pub aliases: Vec<String>,
    #[serde(default)]
    pub platforms: Option<Vec<String>>,
    #[serde(default)]
    pub requires: Option<String>,
    #[serde(default)]
    pub only_kinds: Option<Vec<String>>,
    #[serde(default)]
    pub suffix: String,
    #[serde(default)]
    pub editor: bool,
    #[serde(default)]
    pub min_files: Option<usize>,
    #[serde(default)]
    pub nested: Option<String>,
}

impl Entry {
    pub fn on_this_platform(&self) -> bool {
        self.platforms.as_ref().is_none_or(|p| p.iter().any(|p| p == PLATFORM))
    }
}

#[derive(Debug, Deserialize)]
pub struct WheelEntry {
    pub id: String,
    pub title: String,
    pub default_modifier: BTreeMap<String, String>,
}

#[derive(Debug, Deserialize)]
pub struct Sample {
    pub file: String,
    pub kind: String,
    pub convert: Vec<String>,
}

pub fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| serde_json::from_str(include_str!("../../../spec/catalog.json")).expect("spec/catalog.json is valid"))
}

impl Catalog {
    pub fn tools_for(&self, kind: &str) -> Vec<&Entry> {
        self.tools.get(kind).map(|t| t.iter().filter(|e| e.on_this_platform()).collect()).unwrap_or_default()
    }

    pub fn actions(&self) -> Vec<&Entry> {
        self.actions.iter().filter(|e| e.on_this_platform()).collect()
    }

    pub fn converter_for(&self, kind: &str) -> Option<&ConverterEntry> {
        self.converters.iter().find(|c| c.kinds.iter().any(|k| k == kind))
    }
}
