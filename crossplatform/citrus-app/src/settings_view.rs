//! Settings, with the same sections as `SettingsView` on macOS. Every change is saved at once.

use citrus_core::settings::{self, Modifier, OutputMode, Settings};
use citrus_platform::hotkey::{self, Status};

/// Draws the window; returns false once it was closed. `portal_keys` is set where the wheel keys are
/// global shortcuts (the Wayland overlay); `hotkey` is the keyboard shortcut's state, where this
/// desktop has one.
pub fn show(ctx: &egui::Context, portal_keys: bool, hotkey: Option<Status>) -> bool {
    let mut open = true;
    let builder = egui::ViewportBuilder::default().with_title("Citrus Settings").with_inner_size([440.0, 660.0]).with_resizable(false);
    ctx.show_viewport_immediate(egui::ViewportId::from_hash_of("citrus-settings"), builder, |ui, _| {
        if ui.input(|i| i.viewport().close_requested()) {
            open = false;
        }
        let before = settings::current();
        let mut s = before.clone();
        egui::CentralPanel::default().show(ui, |ui| {
            ui.heading("Keys");
            ui.label("Hold a key while dragging a file to open its wheel.");
            egui::Grid::new("keys").num_columns(2).spacing([16.0, 8.0]).show(ui, |ui| {
                modifier(ui, "Convert", &mut s.convert_modifier);
                modifier(ui, "Tools", &mut s.tools_modifier);
                modifier(ui, "Actions", &mut s.actions_modifier);
            });
            if portal_keys {
                ui.label("On this desktop the keys are global shortcuts: these are the ones Citrus asks for, and the system's shortcut settings decide.");
            } else if citrus_platform::session() == citrus_platform::Session::Wayland {
                ui.checkbox(&mut s.drop_bubble, "Show the drop bubble (this desktop cannot show the wheel while dragging)");
            }
            if let Some(status) = &hotkey {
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
    });
    open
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
        Modifier::Shift => "⇧ Shift",
        Modifier::Control => "Ctrl",
        Modifier::Alt => "Alt",
        Modifier::Meta => {
            if cfg!(windows) {
                "⊞ Win"
            } else {
                "Super"
            }
        }
    }
}
