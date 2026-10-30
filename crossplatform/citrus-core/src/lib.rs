//! The platform-neutral half of Citrus for Windows and Linux: what the wheels offer for a file and the
//! conversions and tools behind each slice. The window, the drag detection and the Actions wheel live in
//! the platform crates; this crate only needs files and helper programs.
//!
//! What it offers is read from `spec/catalog.json`, the same catalog the macOS app is tested against.

pub mod catalog;
pub mod convert;
mod error;
pub mod helpers;
pub mod kind;
pub mod output;
pub mod settings;
pub mod textdoc;
pub mod tools;
pub mod wheel;

pub use error::{Error, Result};
pub use kind::FileKind;
pub use wheel::{WheelItem, WheelKind};

/// Reports a job's progress as 0…1.
pub type Progress<'a> = &'a dyn Fn(f64);
