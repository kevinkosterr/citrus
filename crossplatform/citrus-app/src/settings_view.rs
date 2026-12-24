//! Settings, with the same sections as `SettingsView` on macOS. Every change is saved at once.

use crate::dialogs::{Dialog, Next};
use citrus_core::WheelKind;
use citrus_core::settings::{self, Modifier, OutputMode, Settings};
use citrus_platform::hotkey::{self, Status};
use citrus_wayland::{Handle, Keys};
use std::sync::{Arc, Mutex};

pub struct SettingsWindow {
    /// Set where the wheel keys are global shortcuts of the desktop.
    pub overlay: Option<Handle>,
    /// The keyboard shortcut's state, where this desktop has one.
    pub hotkey: Arc<Mutex<Option<Status>>>,
}

impl Dialog for SettingsWindow {
    fn title(&self) -> String {
        "Citrus Settings".into()
    }
    fn size(&self) -> egui::Vec2 {
        egui::vec2(440.0, 720.0)
    }

    fn ui(&mut self, ui: &mut egui::Ui) -> Next {
        let before = settings::current();
        let mut s = before.clone();
        egui::ScrollArea::vertical().show(ui, |ui| {
            ui.set_width(ui.available_width());
            ui.heading("Keys");
            ui.label("Hold a key while dragging a file to open its wheel.");
            egui::Grid::new("keys").num_columns(2).spacing([16.0, 8.0]).show(ui, |ui| {
                modifier(ui, "Convert", &mut s.convert_modifier);
                modifier(ui, "Tools", &mut s.tools_modifier);
                modifier(ui, "Actions", &mut s.actions_modifier);
            });
            if let Some(overlay) = &self.overlay {
                wheel_keys(ui, overlay, &mut s.drop_bubble);
            } else if citrus_platform::session() == citrus_platform::Session::Wayland {
                ui.checkbox(&mut s.drop_bubble, "Show the drop bubble (this desktop cannot show the wheel while dragging)");
            }
            if let Some(status) = &*self.hotkey.lock().unwrap() {
                ui.add_space(4.0);
                ui.horizontal(|ui| {
                    ui.label("Open wheel from the keyboard");
                    egui::ComboBox::from_id_salt("hotkey").selected_text(s.hot_key.as_deref().unwrap_or("Off")).show_ui(ui, |ui| {
                        for choice in hotkey::CHOICES {
                            ui.selectable_value(&mut s.hot_key, Some(choice.to_string()), choice);
                        }
                        ui.selectable_value(&mut s.hot_key, None, "Off");
                    });
                });
                match status {
                    Status::Off => {}
                    Status::Starting => {
                        ui.small("Waiting for the desktop to confirm the key…");
                    }
                    Status::Listening(key) => {
                        ui.small(format!("Active: {key}. The desktop's own keyboard settings can change it."));
                    }
                    Status::Unavailable(why) => {
                        ui.small(why);
                    }
                }
                ui.small(
                    "Copy files in your file manager (Ctrl+C) and press the key: the Convert wheel opens. Hold the Tools or Actions key \
                     to switch wheels, use the arrow keys to choose, Enter to apply and Escape to cancel.",
                );
            }
            ui.separator();

            ui.heading("Output");
            ui.radio_value(&mut s.output_mode, OutputMode::BesideOriginal, "Beside the original");
            ui.horizontal(|ui| {
                ui.radio_value(&mut s.output_mode, OutputMode::Folder, "In a folder:");
                ui.label(s.output_folder.display().to_string());
                if ui.button("Choose…").clicked()
                    && let Some(dir) = rfd::FileDialog::new().pick_folder()
                {
                    s.output_folder = dir;
                    s.output_mode = OutputMode::Folder;
                }
            });
            ui.add(egui::Slider::new(&mut s.image_quality, 0.3..=1.0).text("Image quality"));
            ui.separator();

            ui.heading("Helpers");
            let h = citrus_core::helpers::current();
            ui.horizontal(|ui| {
                ui.label("ffmpeg:");
                ui.label(h.ffmpeg.as_ref().map(|p| p.display().to_string()).unwrap_or_else(|| "not found".into()));
                if ui.button("Choose…").clicked()
                    && let Some(f) = rfd::FileDialog::new().pick_file()
                {
                    s.ffmpeg_path = Some(f);
                }
            });
            for (name, found) in [
                ("LibreOffice", h.soffice.is_some()),
                ("pandoc", h.pandoc.is_some()),
                ("PDF renderer", h.pdf_render.is_some()),
                ("qpdf", h.qpdf.is_some()),
                ("Tesseract", h.tesseract.is_some()),
                ("7-Zip", h.sevenzip.is_some()),
            ] {
                ui.label(format!("{} {name}", if found { "✔" } else { "–" }));
            }
            ui.separator();

            ui.heading("LocalSend");
            ui.horizontal(|ui| {
                ui.label("Name others see:");
                ui.text_edit_singleline(&mut s.local_send_alias);
            });
            ui.separator();

            ui.heading("General");
            ui.checkbox(&mut s.animate_wheel, "Animate the wheel when it opens");
            if ui.checkbox(&mut s.launch_at_login, "Open Citrus at login").changed() {
                let _ = citrus_platform::autostart::set(s.launch_at_login);
            }
        });
        if changed(&before, &s) {
            let ffmpeg_changed = before.ffmpeg_path != s.ffmpeg_path;
            let _ = settings::update(|cur| *cur = s);
            if ffmpeg_changed {
                citrus_core::helpers::rescan();
            }
        }
        Next::Stay
    }
}

/// The keys the desktop bound, which it (or the user, when it asked) has the last word on.
fn wheel_keys(ui: &mut egui::Ui, overlay: &Handle, drop_bubble: &mut bool) {
    match overlay.keys() {
        Keys::Asking => {
            ui.small("Waiting for the desktop to confirm the keys. It may be asking you to press them.");
        }
        Keys::Bound(bound) => {
            ui.small("Citrus asks the desktop for the keys above; the desktop decides. In use now:");
            for kind in WheelKind::ALL {
                let keys = bound.iter().find(|(id, _)| id == kind.id()).map(|(_, keys)| keys.as_str()).filter(|k| !k.is_empty());
                ui.small(format!("{}: {}", kind.title(), keys.unwrap_or("not set")));
            }
            if ui.button("Change keys…").clicked() && !overlay.change_keys() {
                ui.ctx().data_mut(|d| d.insert_temp(egui::Id::new("no-key-change"), true));
            }
            if ui.ctx().data(|d| d.get_temp(egui::Id::new("no-key-change")).unwrap_or(false)) {
                ui.small(
                    "The desktop's portal cannot ask for them again from here. Change them in the desktop's keyboard settings. On Tileception: \
                     log out, remove Citrus from ~/.local/state/tileception/shortcuts.toml, and it asks again.",
                );
            }
        }
        Keys::Unavailable(why) => {
            ui.small(format!("This desktop cannot open the wheel during a drag ({why})."));
            ui.checkbox(drop_bubble, "Show the drop bubble: drop files on it to open the wheel");
        }
    }
}

fn changed(a: &Settings, b: &Settings) -> bool {
    toml::to_string(a).ok() != toml::to_string(b).ok()
}

fn modifier(ui: &mut egui::Ui, label: &str, value: &mut Modifier) {
    ui.label(label);
    egui::ComboBox::from_id_salt(label).selected_text(name(*value)).show_ui(ui, |ui| {
        for m in [Modifier::Shift, Modifier::Control, Modifier::Alt, Modifier::Meta] {
            ui.selectable_value(value, m, name(m));
        }
    });
    ui.end_row();
}

fn name(m: Modifier) -> &'static str {
    match m {
        Modifier::Shift => "Shift",
        Modifier::Control => "Ctrl",
        Modifier::Alt => "Alt",
        Modifier::Meta => {
            if cfg!(windows) {
                "Win"
            } else {
                "Super"
            }
        }
    }
}
