//! The tray icon (notification area on Windows, StatusNotifierItem on Linux) with Settings and Quit.

use tray_icon::menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem};
use tray_icon::{Icon, TrayIcon, TrayIconBuilder};

pub enum Command {
    Settings,
    Quit,
}

pub struct Tray {
    _icon: TrayIcon,
    settings: tray_icon::menu::MenuId,
    quit: tray_icon::menu::MenuId,
}

impl Tray {
    /// `None` where there is no tray (GNOME without the AppIndicator extension, for one).
    pub fn new() -> Option<Tray> {
        let settings = MenuItem::new("Settings…", true, None);
        let quit = MenuItem::new("Quit Citrus", true, None);
        let menu = Menu::new();
        menu.append_items(&[&settings, &PredefinedMenuItem::separator(), &quit]).ok()?;
        let icon = TrayIconBuilder::new().with_menu(Box::new(menu)).with_tooltip("Citrus").with_icon(icon()).build().ok()?;
        Some(Tray { _icon: icon, settings: settings.id().clone(), quit: quit.id().clone() })
    }

    pub fn poll(&self) -> Option<Command> {
        let e = MenuEvent::receiver().try_recv().ok()?;
        if e.id == self.settings {
            Some(Command::Settings)
        } else if e.id == self.quit {
            Some(Command::Quit)
        } else {
            None
        }
    }
}

/// A citrus-red wedge on transparency, drawn here so there is no image file to ship.
fn icon() -> Icon {
    let n = 32u32;
    let mut rgba = vec![0u8; (n * n * 4) as usize];
    let c = (n as f32 - 1.0) / 2.0;
    for y in 0..n {
        for x in 0..n {
            let (dx, dy) = (x as f32 - c, y as f32 - c);
            let d = (dx * dx + dy * dy).sqrt();
            let i = ((y * n + x) * 4) as usize;
            if d <= c {
                let rind = d > c - 3.0;
                // Segment lines every 60°.
                let a = dy.atan2(dx).to_degrees().rem_euclid(60.0);
                let line = !rind && d > 3.0 && !(3.0..=57.0).contains(&a);
                let (r, g, b) = if rind {
                    (0xF4, 0x29, 0x37)
                } else if line {
                    (0xFF, 0xF4, 0xF0)
                } else {
                    (0xFF, 0x8A, 0x7A)
                };
                rgba[i..i + 4].copy_from_slice(&[r, g, b, 255]);
            }
        }
    }
    Icon::from_rgba(rgba, n, n).expect("a valid 32×32 icon")
}
