//! The Theme editor as a plugin (features/plugins/theme-editor.feature): the
//! real package in plugins/theme-editor, run by a fake MC part that does
//! nothing (the plugin has no MC code), and core without it — themes still
//! picked and drawn, the editor's entry points gone. The editor's own
//! behaviour is theme_library's (features/navigation/theme-editor.feature),
//! whose Background runs the plugin headlessly here.

use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::mc_plugin;
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::theme::Themes;
use ljos::prelude::Engine;
use serde_json::{Value, json};

use super::mc_plugin::{
    FakePluginPart, change, entry_of, fake_plugin_part, manifest, named, package, run_fake_plugin,
    run_fake_plugin_headless, wait_status,
};
use super::plugin::shell;
use crate::brick::Brick;
use crate::expect;
use crate::harness::{Outcome, Q, Steps, text};
use crate::world::World;

const ID: &str = "theme-editor";

fn run_plugin(world: &mut World, headless: bool) -> Outcome {
    let package = package(ID);
    let read = manifest(&package)?;
    let part = FakePluginPart {
        package,
        ..FakePluginPart::default()
    };
    let entry = entry_of(ID, &read, &json!({}));
    if headless {
        run_fake_plugin_headless(world, entry, part)?;
    } else {
        run_fake_plugin(world, entry, part)?;
    }
    // The editor is offered once its part has come, not when the plugin
    // is listed running.
    world.wait_for_with(
        |w| mc_plugin::slot_ready(w.engine(), ID, "window.overlays"),
        |_| "the Theme editor's window part to load".to_owned(),
    )
}

fn themes<R>(world: &World, f: impl FnOnce(&mut Themes, &Engine) -> R) -> Outcome<R> {
    world.with::<Themes, R>(f)
}

/// Settings → Appearance as the page draws it, over this world's state: tall
/// enough that every theme's row is in the window and can take a click.
fn appearance(world: &mut World) -> Outcome<Brick> {
    Brick::show(
        world,
        "import QtQuick\nimport HalC2.Bricks\nAppearanceSettings { width: 720; height: 2400 }\n",
        720.0,
        2400.0,
    )?;
    crate::brick::shown(world)
}

fn visible(world: &World, brick: Brick, object_name: &str) -> bool {
    brick
        .find_visible(world, object_name)
        .ok()
        .flatten()
        .is_some()
}

/// Every object name the editor adds to a theme's row, and the heading's.
fn editor_names(world: &World) -> Vec<String> {
    let mut names = vec![
        "newTheme".to_owned(),
        "importTheme".to_owned(),
        "duplicate:hal-c2".to_owned(),
        "removeSelected".to_owned(),
    ];
    if let Ok(available) = themes(world, |t, _| t.available()) {
        for theme in available {
            let id = text(&theme["id"]);
            for action in ["duplicate", "edit", "export", "remove", "select"] {
                names.push(format!("{action}:{id}"));
            }
        }
    }
    names
}

fn palette_has(world: &World, title: &str) -> bool {
    Commands::of(world.engine())
        .rows()
        .iter()
        .any(|row| row.title == title && row.listed && row.enabled)
}

pub fn register(steps: &mut Steps) {
    steps.step("the Theme editor plugin is running", |world, _, _| {
        run_plugin(world, true)
    });
    steps.step("the Theme editor plugin starts running", |world, _, _| {
        run_plugin(world, false)
    });
    // Every file of the package refused, the window part's among them.
    steps.step(
        "the Theme editor plugin runs but the MC cannot give its window part",
        |world, _, _| {
            let package = package(ID);
            let read = manifest(&package)?;
            let part = FakePluginPart {
                package: format!("{package}/not-there"),
                ..FakePluginPart::default()
            };
            run_fake_plugin(world, entry_of(ID, &read, &json!({})), part)?;
            world.wait_for_with(
                |w| !text(&super::mc_plugin::listed(w, ID, "")["filesError"]).is_empty(),
                |_| "the Theme editor to say its part did not load".to_owned(),
            )
        },
    );
    steps.step(
        "the MC can give the Theme editor's window part again",
        |world, _, _| {
            fake_plugin_part(&mut world.mc, ID)?.package = package(ID);
            Ok(())
        },
    );
    // Nothing to fake: no environment in these steps runs it until one does.
    steps.step("the Theme editor plugin is not running", |world, _, _| {
        shell(world).map(|_| ())
    });
    steps.step(
        "no environment runs the Theme editor plugin",
        |world, _, _| shell(world).map(|_| ()),
    );

    steps.step(&format!("the user made the theme {Q}"), |world, c, _| {
        let settings = Settings::of(world.engine());
        let mut custom = settings
            .device()
            .get("customThemes")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let id = c[0].to_lowercase().replace(' ', "-");
        custom.push(json!({"id": id, "label": c[0], "appearance": "dark",
            "colors": {"canvas": "#102030", "accent": "#88c0d0"}}));
        let written = settings.write_device(world.engine(), "customThemes", Value::Array(custom));
        expect!(written, "{}", settings.device_error());
        world.pump()
    });

    steps.step(
        &format!("{Q} can be picked and the app draws with it"),
        |world, c, _| {
            let id = c[0].to_lowercase().replace(' ', "-");
            // The theme the user made is dark only, so picking it picks it
            // for dark: the app draws with it while it draws dark.
            super::theme::set_system_dark(world, true)?;
            // The page is the window's root now, so it places the click
            // (the shell's brick would map the row to the wrong point).
            let brick = appearance(world)?;
            brick.click(world, &format!("use:{id}"))?;
            world.wait_for_with(
                move |w| themes(w, |t, _| t.resolved_id()).unwrap_or_default() == id,
                |w| {
                    format!(
                        "the shell draws {}",
                        themes(w, |t, _| t.resolved_id()).unwrap_or_default()
                    )
                },
            )
        },
    );

    steps.step(
        "Appearance offers no way to create, edit, duplicate, import, export or remove a theme",
        |world, _, _| {
            let brick = appearance(world)?;
            world.sync()?;
            let offered: Vec<String> = editor_names(world)
                .into_iter()
                .filter(|name| visible(world, brick, name))
                .collect();
            expect!(
                offered.is_empty(),
                "Appearance still offers {}",
                offered.join(", ")
            );
            Ok(())
        },
    );

    steps.step(&format!("{Q} can be edited"), |world, c, _| {
        let id = c[0].to_lowercase().replace(' ', "-");
        let brick = appearance(world)?;
        let edit = format!("edit:{id}");
        world.wait_for_with(
            move |w| visible(w, brick, &edit),
            |_| "the theme's Edit to show".to_owned(),
        )
    });

    steps.step(&format!("the command palette has no {Q}"), |world, c, _| {
        world.sync()?;
        expect!(
            !palette_has(world, &c[0]),
            "the palette still lists {}",
            c[0]
        );
        Ok(())
    });
    steps.step(&format!("the command palette has {Q}"), |world, c, _| {
        let title = c[0].clone();
        world.wait_for_with(
            move |w| palette_has(w, &title),
            |_| "the palette to list the editor's toggle".to_owned(),
        )
    });

    steps.step("the user toggles the theme editor", |world, _, _| {
        let ran = Commands::of(world.engine()).run(world.engine(), "themeEditor.toggle");
        expect!(ran, "themeEditor.toggle is not registered");
        world.pump()
    });
    steps.step("the editor is drawn over the window", |world, _, _| {
        let brick = shell(world)?;
        world.wait_for_with(
            move |w| {
                named(w, brick, "themeEditor").is_some_and(|editor| brick.flag(w, editor, "opened"))
            },
            |_| "the theme editor to open over the window".to_owned(),
        )
    });

    // The import dialog in the plugin's part over the window, opened as
    // Appearance's Import theme opens it.
    steps.step("the user opened the theme import dialog", |world, _, _| {
        let brick = shell(world)?;
        themes(world, |t, engine| t.set_import_open(engine, true))?;
        world.wait_for_with(
            move |w| import_dialog_opened(w, brick),
            |_| "the theme import dialog to open".to_owned(),
        )
    });
    steps.step(
        "the Theme editor plugin is turned back on",
        |world, _, _| {
            change(world, ID, |entry| entry["status"] = json!("running"))?;
            wait_status(world, ID, "running")?;
            // Its part is back over the window.
            let brick = shell(world)?;
            world.wait_for_with(
                move |w| named(w, brick, "themeImport").is_some(),
                |_| "the plugin's part to be back over the window".to_owned(),
            )
        },
    );
    steps.step("the theme import dialog is closed", |world, _, _| {
        let brick = shell(world)?;
        world.sync()?;
        let open = themes(world, |t, engine| t.import_open(engine))?;
        let shown = import_dialog_opened(world, brick);
        expect!(
            !open && !shown,
            "the import dialog is {} (Themes.importOpen is {open})",
            if shown { "open" } else { "closed" }
        );
        Ok(())
    });
}

fn import_dialog_opened(world: &World, brick: Brick) -> bool {
    named(world, brick, "themeImport").is_some_and(|dialog| brick.flag(world, dialog, "opened"))
}
