use crate::catalog::{Entry, catalog};
use crate::{Progress, Result, convert, tools};
use std::path::PathBuf;
use std::sync::Arc;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WheelKind {
    Convert,
    Tools,
    Actions,
}

impl WheelKind {
    pub const ALL: [WheelKind; 3] = [WheelKind::Convert, WheelKind::Tools, WheelKind::Actions];

    pub fn id(self) -> &'static str {
        match self {
            WheelKind::Convert => "convert",
            WheelKind::Tools => "tools",
            WheelKind::Actions => "actions",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            WheelKind::Convert => "Convert",
            WheelKind::Tools => "Tools",
            WheelKind::Actions => "Actions",
        }
    }
}

/// Runs a slice on the dropped files.
pub type Perform = Arc<dyn Fn(&[PathBuf], Progress) -> Result<()> + Send + Sync>;

/// One slice of a wheel.
#[derive(Clone)]
pub struct WheelItem {
    pub id: String,
    pub title: String,
    pub subtitle: Option<String>,
    pub symbol: String,
    /// `None` = available; otherwise a short reason the slice is greyed out.
    pub disabled_reason: Option<String>,
    /// Opens a window (crop, trim, password…) before it runs.
    pub editor: bool,
    /// Picking it opens a nested wheel (LocalSend devices) instead of running.
    pub nested: Option<String>,
    /// `None` for the Actions wheel: the platform layer supplies those.
    pub perform: Option<Perform>,
}

impl WheelItem {
    pub fn from_entry(e: &Entry) -> WheelItem {
        WheelItem {
            id: e.id.clone(),
            title: e.title.clone(),
            subtitle: e.subtitle.clone(),
            symbol: e.symbol.clone(),
            disabled_reason: None,
            editor: e.editor,
            nested: e.nested.clone(),
            perform: None,
        }
    }

    pub fn placeholder(id: &str, title: &str, symbol: &str, reason: String) -> WheelItem {
        WheelItem {
            id: id.into(),
            title: title.into(),
            subtitle: None,
            symbol: symbol.into(),
            disabled_reason: Some(reason),
            editor: false,
            nested: None,
            perform: None,
        }
    }

    pub fn run(&self, files: &[PathBuf], progress: Progress) -> Result<()> {
        if let Some(r) = &self.disabled_reason {
            crate::bail!("Unavailable: {r}");
        }
        match &self.perform {
            Some(p) => p(files, progress),
            None => crate::bail!("{} is not available here", self.title),
        }
    }
}

impl std::fmt::Debug for WheelItem {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WheelItem").field("id", &self.id).field("disabled_reason", &self.disabled_reason).finish()
    }
}

/// The slices a wheel shows for these files. Actions come back without `perform`.
pub fn build(kind: WheelKind, files: &[PathBuf]) -> Vec<WheelItem> {
    match kind {
        WheelKind::Convert => convert::wheel_items(files),
        WheelKind::Tools => tools::wheel_items(files),
        WheelKind::Actions => catalog().actions().into_iter().map(WheelItem::from_entry).collect(),
    }
}
