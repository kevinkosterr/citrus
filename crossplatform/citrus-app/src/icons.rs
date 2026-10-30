//! The catalog names slices with SF Symbols (what the macOS app draws); here each maps to the closest
//! Phosphor icon.

use egui_phosphor::regular as ph;

pub fn icon(symbol: &str) -> &'static str {
    match symbol {
        "photo" | "photo.on.rectangle" => ph::IMAGE,
        "photo.stack" => ph::IMAGE_SQUARE,
        "film" | "video" => ph::FILM_STRIP,
        "music.note" => ph::MUSIC_NOTE,
        "music.note.list" => ph::MUSIC_NOTES,
        "waveform" | "waveform.path" | "waveform.badge.plus" => ph::WAVEFORM,
        "doc" | "doc.text" | "doc.plaintext" | "doc.append" => ph::FILE_TEXT,
        "doc.richtext" => ph::FILE_DOC,
        "doc.zipper" => ph::FILE_ZIP,
        "doc.on.doc" => ph::COPY,
        "doc.text.magnifyingglass" | "text.viewfinder" => ph::SCAN,
        "archivebox" => ph::ARCHIVE,
        "shippingbox.and.arrow.backward" => ph::PACKAGE,
        "arrow.down.right.and.arrow.up.left" => ph::ARROWS_IN,
        "arrow.down.left.and.arrow.up.right.rectangle" => ph::ARROWS_OUT,
        "arrow.left.and.right.righttriangle.left.righttriangle.right" => ph::FLIP_HORIZONTAL,
        "rotate.right" => ph::ARROW_CLOCKWISE,
        "circle.lefthalf.filled" => ph::CIRCLE_HALF,
        "person.crop.rectangle.badge.plus" => ph::USER_SQUARE,
        "rectangle.fill.on.rectangle.fill" => ph::PAINT_BUCKET,
        "rectangle.on.rectangle" | "play.rectangle" => ph::PRESENTATION,
        "crop" => ph::CROP,
        "eye.slash" => ph::EYE_SLASH,
        "lock.doc" => ph::LOCK,
        "lock.open.doc" => ph::LOCK_OPEN,
        "square.split.2x1" => ph::SPLIT_HORIZONTAL,
        "square.stack.3d.down.right" => ph::STACK,
        "square.grid.3x3" => ph::SQUARES_FOUR,
        "scissors" => ph::SCISSORS,
        "speaker.slash" => ph::SPEAKER_SLASH,
        "speaker.wave.1" => ph::SPEAKER_SIMPLE_LOW,
        "captions.bubble" => ph::SUBTITLES,
        "tablecells" | "tablecells.badge.ellipsis" => ph::TABLE,
        "list.bullet.rectangle" | "list.bullet.indent" => ph::LIST_BULLETS,
        "curlybraces" | "chevron.left.forwardslash.chevron.right" => ph::CODE,
        "number" => ph::HASH,
        "book" => ph::BOOK,
        "text.alignleft" => ph::TEXT_ALIGN_LEFT,
        "text.quote" => ph::QUOTES,
        "globe" => ph::GLOBE,
        "wifi" => ph::WIFI_HIGH,
        "tray.and.arrow.down" => ph::TRAY,
        "folder.badge.plus" => ph::FOLDER_PLUS,
        "terminal" => ph::TERMINAL_WINDOW,
        "magnifyingglass" => ph::MAGNIFYING_GLASS,
        "trash" => ph::TRASH,
        "wrench" => ph::WRENCH,
        "desktopcomputer" => ph::DESKTOP,
        "iphone" => ph::DEVICE_MOBILE,
        "server.rack" => ph::BROADCAST,
        "a.square" | "apple.logo" => ph::FILE_IMAGE,
        "m.square" | "w.square" => ph::FILE_VIDEO,
        "w.circle" | "o.circle" | "circle.grid.cross" => ph::FILE_AUDIO,
        _ => ph::QUESTION,
    }
}

/// The hub's small wheel icon.
pub fn wheel(kind: &str) -> &'static str {
    match kind {
        "convert" => ph::ARROWS_CLOCKWISE,
        "tools" => ph::WRENCH,
        "actions" => ph::LIGHTNING,
        _ => ph::BROADCAST,
    }
}
