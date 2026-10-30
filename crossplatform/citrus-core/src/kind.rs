use crate::catalog::catalog;
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FileKind {
    Image,
    Audio,
    Video,
    Pdf,
    Document,
    Slides,
    Spreadsheet,
    Subtitle,
    Archive,
    Folder,
    Other,
}

impl FileKind {
    pub const ALL: [FileKind; 11] = [
        FileKind::Image,
        FileKind::Audio,
        FileKind::Video,
        FileKind::Pdf,
        FileKind::Document,
        FileKind::Slides,
        FileKind::Spreadsheet,
        FileKind::Subtitle,
        FileKind::Archive,
        FileKind::Folder,
        FileKind::Other,
    ];

    /// The catalog id: "image", "pdf", …
    pub fn id(self) -> &'static str {
        match self {
            FileKind::Image => "image",
            FileKind::Audio => "audio",
            FileKind::Video => "video",
            FileKind::Pdf => "pdf",
            FileKind::Document => "document",
            FileKind::Slides => "slides",
            FileKind::Spreadsheet => "spreadsheet",
            FileKind::Subtitle => "subtitle",
            FileKind::Archive => "archive",
            FileKind::Folder => "folder",
            FileKind::Other => "other",
        }
    }

    pub fn from_id(id: &str) -> Option<FileKind> {
        Self::ALL.into_iter().find(|k| k.id() == id)
    }

    pub fn title(self) -> &'static str {
        catalog().kinds.iter().find(|k| k.id == self.id()).map(|k| k.title.as_str()).unwrap_or("File")
    }

    /// Folders by what they are, files by extension (there is no system type registry to ask, as UTType
    /// is on macOS), and extensionless files by their first bytes.
    pub fn of(path: &Path) -> FileKind {
        if path.is_dir() {
            return FileKind::Folder;
        }
        let ext = extension(path);
        if !ext.is_empty() {
            for k in &catalog().kinds {
                if k.extensions.contains(&ext) {
                    return FileKind::from_id(&k.id).unwrap_or(FileKind::Other);
                }
            }
            return FileKind::Other;
        }
        sniff(path).unwrap_or(FileKind::Other)
    }
}

/// The lowercased extension, "" when there is none.
pub fn extension(path: &Path) -> String {
    path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
}

fn sniff(path: &Path) -> Option<FileKind> {
    use std::io::Read;
    let mut head = [0u8; 12];
    let n = std::fs::File::open(path).ok()?.read(&mut head).ok()?;
    let h = &head[..n];
    let kind = if h.starts_with(b"%PDF") {
        FileKind::Pdf
    } else if h.starts_with(b"\x89PNG")
        || h.starts_with(b"\xff\xd8\xff")
        || h.starts_with(b"GIF8")
        || (h.len() >= 12 && &h[..4] == b"RIFF" && &h[8..12] == b"WEBP")
    {
        FileKind::Image
    } else if h.len() >= 12 && &h[..4] == b"RIFF" && &h[8..12] == b"WAVE" || h.starts_with(b"ID3") || h.starts_with(b"fLaC") {
        FileKind::Audio
    } else if h.starts_with(b"PK\x03\x04") || h.starts_with(b"\x1f\x8b") {
        FileKind::Archive
    } else {
        return None;
    };
    Some(kind)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::catalog::catalog;

    #[test]
    fn every_catalog_extension_maps_to_its_kind() {
        for k in &catalog().kinds {
            for ext in &k.extensions {
                assert_eq!(FileKind::of(Path::new(&format!("/nowhere/file.{ext}"))).id(), k.id, "{ext}");
            }
        }
    }

    #[test]
    fn extension_matching_ignores_case() {
        assert_eq!(FileKind::of(Path::new("/x/PHOTO.JPG")), FileKind::Image);
        assert_eq!(FileKind::of(Path::new("/x/Deck.PPTX")), FileKind::Slides);
    }

    #[test]
    fn unknown_is_other_and_folders_are_folders() {
        assert_eq!(FileKind::of(Path::new("/x/thing.citrusunknown")), FileKind::Other);
        assert_eq!(FileKind::of(&std::env::temp_dir()), FileKind::Folder);
    }

    #[test]
    fn extensionless_files_are_sniffed() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("scan");
        std::fs::write(&p, b"%PDF-1.4\n").unwrap();
        assert_eq!(FileKind::of(&p), FileKind::Pdf);
    }
}
