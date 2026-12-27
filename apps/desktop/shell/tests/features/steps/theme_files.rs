//! Theme files going in and themes going out, past the first import of
//! theme_library.rs: what a file may hold and why it is refused, VS Code
//! themes read as HAL-C2's, batches, the import dialog itself, and removing
//! a theme that is in use (features/navigation/theme-editor.feature).

use hal_c2_shell::controllers::theme::canonical_color;
use hal_c2_shell::theme;
use serde_json::{Map, Value, json};

use super::settings::publish_themes;
use super::theme::{choose, choose_half, ensure_standard_theme, set_mode};
use super::theme_library::{
    Library, NORD_CANVAS, alias, appearance_list, canvas_of, click_key, color, contrast, describe,
    editing, editor, editor_open, ensure_theme, focus, import_conflicts, import_error, is_true,
    keyboard, opened, part_aliases, part_qml, pretty, removes_theme, roles, saved, saved_named,
    settings, shown_or, takes_keys, text_of, theme_file, themes, type_char, write_file,
};
use super::{plugin, turn};
use crate::brick::Brick;
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::world::World;
use crate::{expect, fail};

const FILE_CANVAS: &str = "#102030";
const FILE_ACCENT: &str = "#ff8800";

#[derive(Default)]
struct Files {
    /// The theme drawn before the import, by id.
    active: String,
    /// Every problem the imports of one step were told, in order.
    told: Vec<String>,
    /// The labels the imports of one step added, in order.
    added: Vec<String>,
    /// Whether Save could be chosen with a name, without one, and with one
    /// of spaces only.
    savable: Vec<bool>,
}

fn library(world: &mut World) -> &mut Library {
    world.part::<Library>()
}

/// The import dialog on screen, as Settings › Appearance opens it.
fn importer(world: &mut World) -> Outcome<Brick> {
    let qml = format!(
        "import QtQuick\nimport HalC2.Bricks\nimport HalC2.Shell\n\
         Item {{ width: 640; height: 620; {}\
           Component.onCompleted: Themes.importOpen = true\n\
           {} }}\n",
        part_aliases(true),
        part_qml()
    );
    let brick = shown_or(world, &qml, 640.0, 620.0)?;
    themes(world, |t, _| t.import_error())?;
    Ok(brick)
}

/// Chooses `files` in the dialog's file picker: what its `onAccepted` does.
fn import(world: &mut World, files: &[(&str, Vec<u8>)]) -> Outcome {
    let brick = importer(world)?;
    // An import that goes in closes the dialog; the next one opens it again.
    themes(world, |t, e| t.set_import_open(e, true))?;
    world.wait_for_with(
        |w| opened(w, &brick, "importer"),
        |_| "the import dialog to open".to_owned(),
    )?;
    let before = saved(world);
    library(world).before = before.clone();
    let active = themes(world, |t, _| t.resolved_id())?;
    let mut paths = Vec::new();
    for (name, body) in files {
        paths.push(write_file(world, name, body)?);
    }
    themes(world, |t, e| t.import_files(e, &paths))?;
    let dialog = alias(world, &brick, "importer")?;
    if let Err(error) =
        world
            .engine()
            .invoke_by_name(dialog, "finish", &[ljos::prelude::Value::Bool(true)])
    {
        fail!("finish: {error}");
    }
    world.pump()?;
    let told = import_error(world);
    let added = saved(world)
        .iter()
        .filter(|theme| !before.contains(theme))
        .map(|theme| text(&theme["label"]))
        .collect();
    let state = world.part::<Files>();
    state.active = active;
    state.told.push(told);
    state.added = added;
    Ok(())
}

fn import_one(world: &mut World, name: &str, file: &Value) -> Outcome {
    import(world, &[(name, pretty(file))])
}

/// The one theme an import added.
fn added(world: &mut World) -> Outcome<Value> {
    let labels = world.part::<Files>().added.clone();
    let [label] = labels.as_slice() else {
        fail!(
            "the import added {}; {}",
            show(&json!(labels)),
            describe(world)
        );
    };
    match saved_named(world, label) {
        Some(theme) => Ok(theme),
        None => fail!("{}", describe(world)),
    }
}

/// A theme's colours as the app would draw them: its own over the defaults.
fn colors_of(world: &World, id: &str) -> Outcome<Map<String, Value>> {
    let draft = themes(world, |t, e| t.draft(e, id))?;
    Ok(draft
        .get("colors")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default())
}

/// A VS Code colour theme as an extension ships it.
fn vs_code(colors: Value) -> Value {
    json!({"name": "aurora", "displayName": "Aurora", "type": "dark",
        "colors": colors, "tokenColors": []})
}

/// The file each rule row names; two where the row names two ways.
fn rule_breakers(problem: &str) -> Outcome<Vec<Value>> {
    let good = || theme_file("Aurora", FILE_CANVAS, "");
    let with = |key: &str, value: Value| {
        let mut file = good();
        file[key] = value;
        file
    };
    Ok(match problem {
        "is not a JSON object" => vec![json!(["Aurora"])],
        "has a different version than the app reads" => vec![with("version", json!(2))],
        "has no name or one over 48 characters" => {
            vec![
                with("name", json!("  ")),
                with("name", json!("a".repeat(49))),
            ]
        }
        "has an appearance other than light or dark" => vec![with("appearance", json!("dim"))],
        "has no colors" => {
            let mut without = good();
            if let Some(file) = without.as_object_mut() {
                file.remove("colors");
            }
            vec![with("colors", json!({})), without]
        }
        "has an id with capitals or spaces" => {
            vec![
                with("id", json!("Aurora")),
                with("id", json!("aurora night")),
            ]
        }
        "takes the id of the standard theme" => vec![with("id", json!("hal-c2"))],
        "has a variant that repeats the base appearance" => {
            vec![with("variants", json!({"dark": {"canvas": "#000000"}}))]
        }
        // On its own, beside colours the app has, and in the other appearance.
        "names a color the app does not have" => vec![
            with("colors", json!({"background": "#000000"})),
            with(
                "colors",
                json!({"canvas": "#000000", "background": "#000000"}),
            ),
            with("variants", json!({"light": {"background": "#ffffff"}})),
        ],
        "uses a color that is not a literal CSS color" => vec![
            with("colors", json!({"accent": "var(--accent)"})),
            with("colors", json!({"canvas": "#000000", "accent": "nonsense"})),
            with("variants", json!({"light": {"accent": 7}})),
        ],
        other => fail!("no theme file that {other}"),
    })
}

fn is_told(world: &mut World, told: &str) -> Outcome {
    let wanted = told.to_owned();
    let shown = told.to_owned();
    world.wait_for_with(
        move |w| turn::tells(w, &wanted),
        move |w| format!("\"{shown}\"; {}", describe(w)),
    )
}

/// The label the dialog shows by that object name, "" while hidden.
fn dialog_label(world: &World, brick: &Brick, name: &str) -> Outcome<String> {
    let label = brick.item(world, name)?;
    Ok(if is_true(world, label, "visible") {
        text_of(world, label, "text")
    } else {
        String::new()
    })
}

/// Puts `json` in the dialog's field and presses its Add theme.
fn paste_and_add(world: &mut World, brick: &Brick, json: &str) -> Outcome {
    let field = brick.item(world, "json")?;
    brick.write(world, field, "text", ljos::prelude::Value::from(json))?;
    let button = brick.item(world, "import")?;
    let reads = text_of(world, button, "text");
    expect!(reads == "Add theme", "the button reads \"{reads}\"");
    brick.click(world, "import")
}

/// Both halves' themes chosen, as the pictures in Settings › Appearance do.
fn halves(world: &mut World, light: &str, dark: &str) -> Outcome {
    ensure_standard_theme(world, light)?;
    ensure_standard_theme(world, dark)?;
    choose_half(world, "light", light)?;
    choose_half(world, "dark", dark)
}

fn no_letters(world: &mut World, name: &str) -> Outcome {
    let draft = json!({"id": "", "label": name, "appearance": "dark",
        "colors": {"canvas": FILE_CANVAS, "accent": FILE_ACCENT}});
    let draft = draft.as_object().cloned().unwrap_or_default();
    let id = themes(world, |t, e| t.save_custom(e, &draft))?;
    expect!(!id.is_empty(), "{}", settings(world).device_error());
    world.pump()
}

pub fn register(steps: &mut Steps) {
    editor_steps(steps);
    file_steps(steps);
    vs_code_steps(steps);
    batch_steps(steps);
    dialog_steps(steps);
    removal_steps(steps);
    library_steps(steps);
}

fn editor_steps(steps: &mut Steps) {
    steps.step(
        "the user is editing a theme name in Settings",
        |world, _, _| {
            let brick = plugin::shell(world)?;
            takes_keys(world, brick);
            world.dispatch("settings.navigate", json!({"to": "/settings/appearance"}))?;
            let id = ensure_theme(world, "My Theme", NORD_CANVAS)?;
            let draft = themes(world, |t, e| t.draft(e, &id))?;
            themes(world, |t, e| t.edit(e, draft))?;
            world.wait_for_with(
                |w| editor_open(w) && brick.focused_named(w, "name").unwrap_or(false),
                |_| "the theme's name to take the keyboard".to_owned(),
            )
        },
    );
    steps.step(
        "the theme editor closes and Settings stays open",
        |world, _, _| {
            world.wait_for_with(
                |w| !editor_open(w),
                |_| "the theme editor to close".to_owned(),
            )?;
            let route = world.state("route");
            expect!(
                at(&route, "kind") == &json!("settings")
                    && at(&route, "section") == &json!("/settings/appearance"),
                "the window shows {}",
                show(&route)
            );
            Ok(())
        },
    );
    steps.step(
        &format!(
            "the theme {Q} is (the standard theme|a theme that ships with HAL-C2|published by the environment)"
        ),
        |world, c, _| {
            let id = c[0].to_lowercase();
            if c[1] == "published by the environment" {
                if !world.mc.connected() {
                    world.connect()?;
                }
                let environment = world.mc.environment_id.clone();
                let theme = json!({"id": id, "name": c[0], "appearance": "dark",
                    "canvas": "#111111", "accent": FILE_ACCENT});
                publish_themes(&mut world.mc, &environment, vec![theme]);
            }
            let source = match c[1].as_str() {
                "the standard theme" => return Ok(()),
                "published by the environment" => "environment",
                _ => "builtIn",
            };
            let wanted = json!(id);
            world.wait_for_with(
                move |w| {
                    themes(w, |t, _| t.available()).is_ok_and(|list| {
                        list.iter()
                            .any(|t| t["id"] == wanted && t["source"] == json!(source))
                    })
                },
                |w| format!("the theme to be offered; {}", describe(w)),
            )
        },
    );
    steps.step(&format!("{Q} offers duplicating"), |world, c, _| {
        let list = appearance_list(world)?;
        let name = format!("duplicate:{}", c[0].to_lowercase());
        let button = list.item(world, &name)?;
        expect!(
            is_true(world, button, "visible") && is_true(world, button, "enabled"),
            "{} cannot be duplicated",
            c[0]
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} offers no editing, exporting or removing"),
        |world, c, _| {
            let list = appearance_list(world)?;
            for action in ["edit", "export", "remove"] {
                let name = format!("{action}:{}", c[0].to_lowercase());
                let button = list.item(world, &name)?;
                expect!(!is_true(world, button, "visible"), "{name} is offered");
            }
            Ok(())
        },
    );
    steps.step("the advanced colors are shown", |world, _, _| {
        if !editor_open(world) {
            let draft = themes(world, |t, e| t.draft(e, ""))?;
            themes(world, |t, e| t.edit(e, draft))?;
        }
        let brick = editor(world)?;
        brick.click(world, "advanced")
    });
    steps.step(
        "the user filters the colors for a name nothing matches",
        |world, _, _| {
            let brick = editor(world)?;
            expect!(
                !brick.shows(world, "No matches.")?,
                "the editor says so before anything is filtered"
            );
            let filter = brick.item(world, "filter")?;
            focus(world, filter)?;
            for ch in "zebra".chars() {
                type_char(world, ch)?;
            }
            Ok(())
        },
    );
    steps.step(&format!("the editor says {Q}"), |world, c, _| {
        let brick = editor(world)?;
        let said = c[0].clone();
        let shown = said.clone();
        world.wait_for_with(
            move |w| brick.shows(w, &said).unwrap_or(false),
            move |_| format!("the editor to say \"{shown}\""),
        )
    });
    steps.step(
        "the user clears the theme name or types only spaces",
        |world, _, _| {
            let brick = editor(world)?;
            let (name, save) = (brick.item(world, "name")?, brick.item(world, "save")?);
            let mut savable = Vec::new();
            focus(world, name)?;
            for typed in ["x", "", "  "] {
                click_key(world, "mod+a")?;
                click_key(world, "backspace")?;
                for ch in typed.chars() {
                    type_char(world, ch)?;
                }
                let held = text(editing(world).get("label").unwrap_or(&Value::Null));
                expect!(held == typed, "the name is \"{held}\", not \"{typed}\"");
                savable.push(is_true(world, save, "enabled"));
            }
            world.part::<Files>().savable = savable;
            Ok(())
        },
    );
    steps.step("saving the theme cannot be chosen", |world, _, _| {
        let savable = world.part::<Files>().savable.clone();
        expect!(
            savable == [true, false, false],
            "Save with a name, none, and only spaces: {savable:?}"
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} is installed with only a dark palette"),
        |world, c, _| no_letters(world, &c[0]),
    );
    steps.step(
        &format!("the user creates a dark theme named {Q} and saves it"),
        |world, c, _| no_letters(world, &c[0]),
    );
    steps.step(&format!("{Q} and {Q} are both installed"), |world, c, _| {
        let (Some(first), Some(second)) = (saved_named(world, &c[0]), saved_named(world, &c[1]))
        else {
            fail!("{}", describe(world));
        };
        expect!(
            saved(world).len() == 2 && first["id"] != second["id"],
            "{}",
            describe(world)
        );
        Ok(())
    });
    steps.step(
        &format!("saving {Q} again keeps it the same theme"),
        |world, c, _| {
            let before = saved(world);
            let id = saved_named(world, &c[0]).map(|theme| text(&theme["id"]));
            let id = id.unwrap_or_default();
            let draft = themes(world, |t, e| t.draft(e, &id))?;
            let again = themes(world, |t, e| t.save_custom(e, &draft))?;
            world.pump()?;
            let ids = |list: &[Value]| -> Vec<(String, String)> {
                list.iter()
                    .map(|t| (text(&t["id"]), text(&t["label"])))
                    .collect()
            };
            expect!(
                again == id && ids(&saved(world)) == ids(&before),
                "it was saved as \"{again}\"; {}",
                describe(world)
            );
            Ok(())
        },
    );
}

fn file_steps(steps: &mut Steps) {
    steps.step(
        "the user imports a theme file that (is not a JSON object|has a different version than the app reads|has no name or one over 48 characters|has an appearance other than light or dark|has no colors|has an id with capitals or spaces|takes the id of the standard theme|has a variant that repeats the base appearance|names a color the app does not have|uses a color that is not a literal CSS color)",
        |world, c, _| {
            for file in rule_breakers(&c[0])? {
                import_one(world, "aurora.json", &file)?;
            }
            // Every way the row names is refused for the same reason.
            let told = world.part::<Files>().told.clone();
            expect!(
                told.iter().all(|t| !t.is_empty() && *t == told[0]),
                "the imports were told {told:?}"
            );
            Ok(())
        },
    );
    // The messages that quote a word, which `the user is told "…"` cannot take.
    steps.step(
        "the user is told \"(Theme files need an appearance of .*|The theme id .*|Theme variants must not .*|\"background\" is not .*|The color for .*)\"",
        |world, c, _| is_told(world, &c[0]),
    );
    steps.step("the user is told '(.*)'", |world, c, _| {
        is_told(world, &c[0])
    });
    steps.step("nothing is added", |world, _, _| {
        let before = library(world).before.clone();
        expect!(saved(world) == before, "{}", describe(world));
        Ok(())
    });
    steps.step(
        &format!("the user imports a theme file whose accent is {Q}"),
        |world, c, _| {
            let mut file = theme_file("Aurora", FILE_CANVAS, "");
            file["colors"]["accent"] = json!(c[0]);
            library(world).accent = c[0].clone();
            import_one(world, "aurora.json", &file)
        },
    );
    steps.step("the theme is added with that accent", |world, _, _| {
        // Worked out apart from the app: CSS Color 4's own conversions.
        let wanted = match library(world).accent.as_str() {
            "#abcd" => "#aabbccdd",
            "oklch(62% 0.2 280deg / 50%)" => "#7370fa80",
            "rebeccapurple" => "#663399",
            "rgb(10 20 30 / 50%)" => "#0a141e80",
            "hsl(350 80% 50%)" => "#e6193c",
            "color(display-p3 0.8 0.2 0.3)" => "#de1849",
            "transparent" => "#00000000",
            other => fail!("no colour is known for {other}"),
        };
        let theme = added(world)?;
        let held = text(&theme["colors"]["accent"]);
        expect!(
            held == wanted && color(&theme["colors"]["accent"]).is_some(),
            "the accent is {held}, not {wanted}"
        );
        Ok(())
    });
    steps.step(
        "the user imports a theme file with a name, an appearance and one color",
        |world, _, _| {
            let file = json!({"version": 1, "name": "Aurora", "appearance": "dark",
                "colors": {"accent": FILE_ACCENT}});
            import_one(world, "aurora.json", &file)
        },
    );
    steps.step(
        "every other color comes from the built-in palette of that appearance",
        |world, _, _| {
            let id = text(&added(world)?["id"]);
            let built_in: Value =
                serde_json::from_str(include_str!("../../../../../../packages/qml/themes.json"))
                    .unwrap_or_default();
            let drawn = colors_of(world, &id)?;
            let mut compared = 0;
            for (role, value) in built_in["defaults"]["dark"]
                .as_object()
                .into_iter()
                .flatten()
            {
                let wanted = if role == "accent" {
                    theme::parse_css_color(FILE_ACCENT)
                } else {
                    // The palette is written in oklch.
                    canonical_color(&text(value)).and_then(|hex| theme::parse_css_color(&hex))
                };
                let held = color(drawn.get(role).unwrap_or(&Value::Null));
                expect!(
                    held.is_some() && held == wanted,
                    "{role} is {held:?}, not {wanted:?}"
                );
                compared += 1;
            }
            expect!(compared > 20, "only {compared} colours were compared");
            Ok(())
        },
    );
    steps.step(
        "the user imports a theme file that has light colors and a dark variant",
        |world, _, _| {
            let file = json!({"version": 1, "name": "Aurora", "appearance": "light",
                "colors": {"canvas": "#f0f4f8", "accent": FILE_ACCENT},
                "variants": {"dark": {"canvas": FILE_CANVAS, "accent": FILE_ACCENT}}});
            import_one(world, "aurora.json", &file)
        },
    );
    steps.step(
        "one theme is added that has both a light and a dark palette",
        |world, _, _| {
            let id = text(&added(world)?["id"]);
            for (mode, canvas) in [("light", "#f0f4f8"), ("dark", FILE_CANVAS)] {
                set_mode(world, mode)?;
                let (drawn, appearance) = themes(world, |t, _| (t.resolved_id(), t.appearance()))?;
                expect!(
                    drawn == id
                        && appearance == mode
                        && theme::drawn_color(world.engine(), "canvas")
                            == theme::parse_css_color(canvas),
                    "in {mode} the app draws {drawn} ({appearance})"
                );
            }
            Ok(())
        },
    );
}

fn vs_code_steps(steps: &mut Steps) {
    steps.step(
        "the user imports a VS Code theme whose type is (light|hc-light|dark|hc-black|missing)",
        |world, c, _| {
            // A background of the other kind, so only the type can decide.
            let (bright, dim) = ("#f4f4f4", "#181818");
            let mut files = Vec::new();
            if &c[0] == "missing" {
                for (name, background) in [("Bright", bright), ("Dim", dim)] {
                    let mut file = vs_code(json!({"editor.background": background}));
                    file["displayName"] = json!(name);
                    if let Some(file) = file.as_object_mut() {
                        file.remove("type");
                    }
                    files.push(file);
                }
            } else {
                let background = if c[0].contains("light") { dim } else { bright };
                let mut file = vs_code(json!({"editor.background": background}));
                file["type"] = json!(c[0]);
                files.push(file);
            }
            for file in files {
                import_one(world, "aurora-color-theme.json", &file)?;
            }
            Ok(())
        },
    );
    steps.step("the theme is a (light|dark) theme", |world, c, _| {
        let theme = added(world)?;
        expect!(
            theme["appearance"] == json!(c[0]),
            "it is a {} theme",
            text(&theme["appearance"])
        );
        Ok(())
    });
    steps.step(
        "the theme is a light or dark by how bright its editor background is theme",
        |world, _, _| {
            for (name, appearance) in [("Bright", "light"), ("Dim", "dark")] {
                let theme = saved_named(world, name).unwrap_or_default();
                expect!(
                    theme["appearance"] == json!(appearance),
                    "{name} is not {appearance}; {}",
                    describe(world)
                );
            }
            Ok(())
        },
    );
    steps.step(
        "the user imports a VS Code theme that has no editor background color",
        |world, _, _| {
            let file = vs_code(json!({"editor.foreground": "#d8dee9"}));
            import_one(world, "aurora-color-theme.json", &file)
        },
    );
    steps.step(
        "the user imports a VS Code theme that only sets the editor background and a few other colors",
        |world, _, _| {
            let file = vs_code(json!({"editor.background": FILE_CANVAS,
                "focusBorder": "#88c0d0", "sideBar.background": "#0c1622",
                "editorWidget.background": "#1a2c40"}));
            import_one(world, "aurora-color-theme.json", &file)
        },
    );
    steps.step(
        "the surfaces and accent come from the theme",
        |world, _, _| {
            let theme = added(world)?;
            for (role, wanted) in [
                ("canvas", FILE_CANVAS),
                ("accent", "#88c0d0"),
                ("sidebar", "#0c1622"),
                ("surface", "#1a2c40"),
                ("surfaceRaised", "#1a2c40"),
            ] {
                expect!(
                    color(&theme["colors"][role]) == theme::parse_css_color(wanted),
                    "{role} is {}, not {wanted}",
                    text(&theme["colors"][role])
                );
            }
            Ok(())
        },
    );
    steps.step(
        "every color it omits gets a readable derived value",
        |world, _, _| {
            let id = text(&added(world)?["id"]);
            let drawn = colors_of(world, &id)?;
            let pick = |role: &str| color(drawn.get(role).unwrap_or(&Value::Null));
            for role in roles(world) {
                expect!(pick(&role).is_some(), "{role} has no colour");
            }
            for (ink, surface) in [
                ("text", "canvas"),
                ("textMuted", "canvas"),
                ("sidebarForeground", "sidebar"),
                ("terminalForeground", "terminalBackground"),
                ("accentForeground", "accent"),
                ("messageForeground", "messageSurface"),
                ("codeForeground", "codeBackground"),
            ] {
                let (Some(on), Some(under)) = (pick(ink), pick(surface)) else {
                    fail!("{ink} or {surface} has no colour");
                };
                let ratio = contrast(on, under);
                expect!(ratio >= 4.5, "{ink} reads {ratio:.2}:1 on {surface}");
            }
            Ok(())
        },
    );
    steps.step(
        "the user imports a VS Code theme whose foreground cannot be read on its own background",
        |world, _, _| {
            let file = vs_code(json!({"editor.background": "#202020",
                "editor.foreground": "#383838"}));
            import_one(world, "aurora-color-theme.json", &file)
        },
    );
    steps.step(
        "the imported theme uses a readable text color instead",
        |world, _, _| {
            let theme = added(world)?;
            let pick = |role: &str| color(&theme["colors"][role]);
            let (Some(ink), Some(canvas)) = (pick("text"), pick("canvas")) else {
                fail!("{}", show(&theme));
            };
            expect!(
                Some(canvas) == theme::parse_css_color("#202020") && contrast(ink, canvas) >= 4.5,
                "the text reads {:.2}:1",
                contrast(ink, canvas)
            );
            Ok(())
        },
    );
    steps.step(
        "the user imports a VS Code theme that uses colors with transparency",
        |world, _, _| {
            let file = vs_code(json!({"editor.background": "#000000",
                "sideBar.background": "#ffffff33",
                "list.hoverBackground": "#ffffff80",
                "panel.border": "#ff000080"}));
            import_one(world, "aurora-color-theme.json", &file)
        },
    );
    steps.step(
        "the imported colors are opaque and match what the surface shows",
        |world, _, _| {
            let theme = added(world)?;
            for (role, value) in theme["colors"].as_object().into_iter().flatten() {
                // Not from the file: the app's own veil behind its dialogs,
                // and no indicator on the open row.
                if role == "scrim" || role == "sidebarActiveIndicator" {
                    continue;
                }
                let alpha = color(value).map(|c| c.to_rgba8()[3]);
                expect!(alpha == Some(255), "{role} is {}", text(value));
            }
            // A fifth of white over black; then half of white over that, for
            // the row under the pointer; half of red over black.
            for (role, wanted) in [
                ("sidebar", [51, 51, 51]),
                ("sidebarRowHover", [153, 153, 153]),
                ("border", [128, 0, 0]),
            ] {
                let held = color(&theme["colors"][role]).map(|c| c.to_rgba8());
                let near = held.is_some_and(|held| {
                    (0..3).all(|at| i32::from(held[at]).abs_diff(wanted[at]) <= 1)
                });
                expect!(near, "{role} is {held:?}, not {wanted:?}");
            }
            Ok(())
        },
    );
    steps.step(
        "the user imports a VS Code theme with (a display name|only a file-style name \"solar-dusk\"|no name at all|a name longer than 48 characters)",
        |world, c, _| {
            let mut file = vs_code(json!({"editor.background": FILE_CANVAS}));
            let long = "Aurora over the northern sea in the last days of winter";
            match c[0].as_str() {
                "a display name" => file["displayName"] = json!("Aurora Borealis"),
                "a name longer than 48 characters" => file["displayName"] = json!(long),
                other => {
                    let Some(fields) = file.as_object_mut() else {
                        fail!("the theme is no object");
                    };
                    fields.remove("displayName");
                    fields.remove("name");
                    if other.starts_with("only") {
                        fields.insert("name".into(), json!("solar-dusk"));
                    }
                }
            }
            import_one(world, "aurora-color-theme.json", &file)
        },
    );
    steps.step(&format!("the theme is named {Q}"), |world, c, _| {
        let wanted = match c[0].as_str() {
            "the display name" => "Aurora Borealis",
            "the first 48 characters" => "Aurora over the northern sea in the last days of",
            name => name,
        };
        let label = text(&added(world)?["label"]);
        expect!(label == wanted, "it is named \"{label}\"");
        Ok(())
    });
}

fn batch_steps(steps: &mut Steps) {
    steps.step(
        &format!(
            "the user imports \"Dawn.json\", a changed {Q} and a file that cannot be read, together"
        ),
        |world, c, _| {
            use std::os::unix::fs::PermissionsExt;
            let name = c[0].trim_end_matches(".json").to_owned();
            let id = saved_named(world, &name).map(|t| text(&t["id"]));
            let locked = write_file(world, "locked.json", b"{}")?;
            let permit = |mode: u32| {
                std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(mode))
            };
            let _ = std::fs::remove_file(&locked);
            // A folder by that name: nothing reads as a file there.
            if std::fs::create_dir(&locked).is_err() || permit(0o700).is_err() {
                fail!("cannot make {locked}");
            }
            let changed = theme_file(&name, FILE_CANVAS, &id.unwrap_or_default());
            let brick = importer(world)?;
            let before = saved(world);
            library(world).before = before;
            let paths = vec![
                write_file(
                    world,
                    "Dawn.json",
                    &pretty(&theme_file("Dawn", FILE_CANVAS, "")),
                )?,
                write_file(world, &c[0], &pretty(&changed))?,
                locked,
            ];
            themes(world, |t, e| t.import_files(e, &paths))?;
            let dialog = alias(world, &brick, "importer")?;
            let _ = world.engine().invoke_by_name(
                dialog,
                "finish",
                &[ljos::prelude::Value::Bool(true)],
            );
            world.pump()
        },
    );
    steps.step(&format!("{Q} is added(?: at once)?"), |world, c, _| {
        let had = library(world)
            .before
            .iter()
            .any(|theme| theme["label"] == json!(c[0]));
        let theme = saved_named(world, &c[0]);
        expect!(
            !had && theme.as_ref().and_then(canvas_of) == theme::parse_css_color(FILE_CANVAS),
            "{}",
            describe(world)
        );
        Ok(())
    });
    steps.step(
        "the user is told why the unreadable file failed",
        |world, _, _| {
            is_told(
                world,
                "locked.json: Could not read that file. Paste the JSON below instead.",
            )
        },
    );
    steps.step(
        &format!("the user is asked to update {Q} or keep both"),
        |world, c, _| {
            let brick = importer(world)?;
            let asked = dialog_label(world, &brick, "importConflict")?;
            let (update, both) = (
                brick.item(world, "updateExisting")?,
                brick.item(world, "keepBoth")?,
            );
            let kept = saved_named(world, &c[0]);
            expect!(
                asked == format!("{} is already installed.", c[0])
                    && is_true(world, update, "visible")
                    && is_true(world, both, "visible")
                    && kept.as_ref().and_then(canvas_of) == theme::parse_css_color(NORD_CANVAS),
                "the dialog says \"{asked}\"; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step("the dialog stays open", |world, _, _| {
        let brick = importer(world)?;
        world.sync()?;
        expect!(opened(world, &brick, "importer"), "the dialog closed");
        Ok(())
    });
    steps.step(
        "the user imports three theme files and one of them is invalid",
        |world, _, _| {
            import(
                world,
                &[
                    ("dawn.json", pretty(&theme_file("Dawn", FILE_CANVAS, ""))),
                    ("broken.json", b"{ \"version\": 1,".to_vec()),
                    ("dusk.json", pretty(&theme_file("Dusk", FILE_CANVAS, ""))),
                ],
            )
        },
    );
    steps.step(
        "the other two themes are added without becoming active",
        |world, _, _| {
            let (added, active) = {
                let state = world.part::<Files>();
                (state.added.clone(), state.active.clone())
            };
            let now = themes(world, |t, _| t.resolved_id())?;
            expect!(
                added == ["Dawn", "Dusk"] && now == active,
                "{now} is drawn; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the user is told which file failed and why",
        |world, _, _| is_told(world, "broken.json: That theme file is invalid."),
    );
    steps.step(
        &format!("the user imports several files and {Q} is larger than 256 KB"),
        |world, c, _| {
            let mut big = pretty(&theme_file("Huge", FILE_CANVAS, ""));
            big.extend(std::iter::repeat_n(b' ', 257 * 1024));
            import(
                world,
                &[
                    ("dawn.json", pretty(&theme_file("Dawn", FILE_CANVAS, ""))),
                    (&c[0], big),
                    ("dusk.json", pretty(&theme_file("Dusk", FILE_CANVAS, ""))),
                ],
            )
        },
    );
    steps.step("the other files are still added", |world, _, _| {
        let added = world.part::<Files>().added.clone();
        expect!(added == ["Dawn", "Dusk"], "{}", describe(world));
        Ok(())
    });
    steps.step(&format!("{Q} and {Q} are installed"), |world, c, _| {
        ensure_theme(world, &c[0], NORD_CANVAS)?;
        ensure_theme(world, &c[1], NORD_CANVAS)?;
        Ok(())
    });
    steps.step(
        &format!("the user imports {Q}, {Q} and a new theme {Q} together"),
        |world, c, _| {
            let mut files = Vec::new();
            for name in c.iter().take(3) {
                let id = name.to_lowercase();
                files.push((
                    format!("{id}.json"),
                    pretty(&theme_file(name, FILE_CANVAS, &id)),
                ));
            }
            let files: Vec<(&str, Vec<u8>)> = files
                .iter()
                .map(|(name, body)| (name.as_str(), body.clone()))
                .collect();
            import(world, &files)
        },
    );
    steps.step(
        &format!("the user is told {Q} are already installed"),
        |world, c, _| {
            let brick = importer(world)?;
            let asked = dialog_label(world, &brick, "importConflict")?;
            expect!(
                asked == format!("{} are already installed.", c[0]),
                "the dialog says \"{asked}\""
            );
            Ok(())
        },
    );
    steps.step("the user chooses Update existing", |world, _, _| {
        let brick = importer(world)?;
        brick.click(world, "updateExisting")
    });
    steps.step(
        &format!("both installed themes are replaced and the user is told {Q}"),
        |world, c, _| {
            for name in ["Nord", "Dusk"] {
                let theme = saved_named(world, name);
                expect!(
                    theme.as_ref().and_then(canvas_of) == theme::parse_css_color(FILE_CANVAS),
                    "{name} was not replaced; {}",
                    describe(world)
                );
            }
            expect!(
                saved(world).len() == 3 && import_conflicts(world).is_empty(),
                "{}",
                describe(world)
            );
            is_told(world, &c[0])
        },
    );
    steps.step(
        &format!("{Q} is installed as part of the {Q} collection"),
        |world, c, _| {
            let mut file = theme_file(&c[0], NORD_CANVAS, "");
            file["collection"] = json!({"id": "acme.collection", "label": c[1]});
            let path = write_file(world, "variant.json", &pretty(&file))?;
            themes(world, |t, e| t.import_files(e, &[path]))?;
            world.pump()?;
            let now = saved(world);
            expect!(
                now.len() == 1 && now[0]["collection"]["label"] == json!(c[1]),
                "{}",
                describe(world)
            );
            library(world).before = now;
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is replaced and is still part of the {Q} collection"),
        |world, c, _| {
            let theme = saved_named(world, &c[0]).unwrap_or_default();
            let offered = themes(world, |t, _| t.available())?
                .iter()
                .any(|t| t["label"] == json!(c[0]) && t["collection"] == json!(c[1]));
            expect!(
                saved(world).len() == 1
                    && canvas_of(&theme) == theme::parse_css_color(FILE_CANVAS)
                    && theme["collection"] == json!({"id": "acme.collection", "label": c[1]})
                    && offered,
                "{}",
                describe(world)
            );
            Ok(())
        },
    );
}

fn dialog_steps(steps: &mut Steps) {
    steps.step(
        "the user pastes more than 256 KB of text and chooses Add theme",
        |world, _, _| {
            let brick = importer(world)?;
            let mut big = pretty(&theme_file("Huge", FILE_CANVAS, ""));
            big.extend(std::iter::repeat_n(b' ', 257 * 1024));
            paste_and_add(world, &brick, &String::from_utf8_lossy(&big))
        },
    );
    steps.step(
        "the user is told the pasted text is too large and the limit is 256 KB",
        |world, _, _| {
            let brick = importer(world)?;
            let said = dialog_label(world, &brick, "importError")?;
            expect!(
                said.starts_with("That text is 257 KB.") && said.contains("(limit 256 KB)"),
                "the dialog says \"{said}\""
            );
            Ok(())
        },
    );
    steps.step(
        "the user closed the add-theme dialog with JSON and an error showing",
        |world, _, _| {
            let brick = keyboard(world)?;
            themes(world, |t, e| t.set_import_open(e, true))?;
            world.wait_for_with(
                |w| opened(w, &brick, "importer"),
                |_| "the import dialog to open".to_owned(),
            )?;
            paste_and_add(world, &brick, "{ not a theme")?;
            let said = dialog_label(world, &brick, "importError")?;
            expect!(said == "That theme file is invalid.", "it says \"{said}\"");
            click_key(world, "escape")?;
            world.wait_for_with(
                |w| !opened(w, &brick, "importer"),
                |_| "the import dialog to close".to_owned(),
            )
        },
    );
    steps.step(
        "the user opens the add-theme dialog again",
        |world, _, _| {
            let brick = keyboard(world)?;
            themes(world, |t, e| t.set_import_open(e, true))?;
            world.wait_for_with(
                |w| opened(w, &brick, "importer"),
                |_| "the import dialog to open".to_owned(),
            )
        },
    );
    steps.step("no JSON, file name or error is shown", |world, _, _| {
        let brick = keyboard(world)?;
        let json = brick.item(world, "json")?;
        let pasted = text_of(world, json, "text");
        let said = dialog_label(world, &brick, "importError")?;
        expect!(
            pasted.is_empty() && said.is_empty(),
            "the dialog holds \"{pasted}\" and says \"{said}\""
        );
        Ok(())
    });
}

fn removal_steps(steps: &mut Steps) {
    steps.step(
        "the user is told it can be brought back anytime by importing its JSON file",
        |world, _, _| {
            let question = world.state("confirmation");
            expect!(
                question["description"]
                    == json!("You can bring it back anytime by importing its JSON file."),
                "{}",
                show(&question)
            );
            Ok(())
        },
    );
    steps.step(&format!("{Q} is the active theme"), |world, c, _| {
        ensure_standard_theme(world, &c[0])?;
        choose(world, &c[0])?;
        // Not the mode the app starts in, so losing it shows.
        set_mode(world, "dark")
    });
    steps.step(
        &format!("the user removes {Q} and confirms"),
        |world, c, _| {
            let asked = removes_theme(world, &c[0])?;
            expect!(asked, "Settings › Appearance is not open");
            plugin::answer_question(world, true)?;
            world.pump()
        },
    );
    steps.step("the appearance mode is unchanged", |world, _, _| {
        let (mode, id, halves) = themes(world, |t, _| (t.mode().name(), t.theme_id(), t.halves()))?;
        expect!(mode == "dark", "the appearance is {mode}");
        // What is stored too: an id no theme has also draws the standard look.
        let left = themes(world, |t, _| t.available())?;
        expect!(
            (id.is_empty() || left.iter().any(|t| t["id"] == json!(id))) && halves.is_empty(),
            "the removed theme is still chosen: {id}, {halves:?}"
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} is the light theme and {Q} is the dark theme"),
        |world, c, _| halves(world, &c[0], &c[1]),
    );
    steps.step(
        "the dark appearance falls back to the base theme",
        |world, _, _| {
            set_mode(world, "dark")?;
            let (id, halves) = themes(world, |t, _| (t.resolved_id(), t.halves()))?;
            expect!(
                id == "hal-c2" && !halves.contains_key("dark"),
                "the app draws {id} in the dark"
            );
            Ok(())
        },
    );
    steps.step(&format!("{Q} is still the light theme"), |world, c, _| {
        set_mode(world, "light")?;
        let id = themes(world, |t, _| t.resolved_id())?;
        expect!(id == c[0], "the app draws {id} in the light");
        Ok(())
    });
}

fn library_steps(steps: &mut Steps) {
    let store = |world: &mut World, list: Value| -> Outcome {
        let written = settings(world).write_device(world.engine(), "customThemes", list);
        expect!(written, "{}", settings(world).device_error());
        world.pump()
    };
    let named = |id: &str, label: &str| {
        json!({"id": id, "label": label, "appearance": "dark",
            "colors": {"canvas": NORD_CANVAS, "accent": FILE_ACCENT}})
    };
    steps.step(
        "the stored themes include one entry that is malformed",
        move |world, _, _| {
            store(
                world,
                json!([named("dawn", "Dawn"), {"id": 7, "colors": "none"}, named("dusk", "Dusk")]),
            )
        },
    );
    steps.step(
        "a stored theme reuses the id of a built-in theme",
        move |world, _, _| {
            store(
                world,
                json!([named("ocean", "Not Ocean"), named("dusk", "Dusk")]),
            )
        },
    );
    steps.step("the app lists the installed themes", |world, _, _| {
        appearance_list(world).map(drop)
    });
    steps.step("every valid theme is listed", |world, _, _| {
        let list = appearance_list(world)?;
        for (id, label) in [("dawn", "Dawn"), ("dusk", "Dusk")] {
            let row = list.item(world, &format!("use:{id}"))?;
            expect!(
                is_true(world, row, "visible") && list.shows(world, label)?,
                "{label} is not listed"
            );
        }
        let own = themes(world, |t, _| t.available())?
            .iter()
            .filter(|theme| theme["source"] == json!("custom"))
            .count();
        expect!(own == 2, "{own} of this device's themes are listed");
        Ok(())
    });
    steps.step(
        "the malformed entry is not written back over the others",
        |world, _, _| {
            // The next change saves the whole list again.
            ensure_theme(world, "Noon", NORD_CANVAS)?;
            no_letters(world, "Night")?;
            for label in ["Dawn", "Dusk", "Noon", "Night"] {
                let theme = saved_named(world, label);
                expect!(
                    theme.as_ref().and_then(canvas_of).is_some(),
                    "{label} is gone; {}",
                    describe(world)
                );
            }
            Ok(())
        },
    );
    steps.step("that stored theme is not listed", |world, _, _| {
        let list = appearance_list(world)?;
        expect!(
            list.shows(world, "Dusk")? && list.shows(world, "Ocean")?,
            "the list is missing its other themes"
        );
        let offered = themes(world, |t, _| t.available())?;
        let ocean: Vec<String> = offered
            .iter()
            .filter(|theme| theme["id"] == json!("ocean"))
            .map(|theme| text(&theme["source"]))
            .collect();
        expect!(
            !list.shows(world, "Not Ocean")? && ocean == ["builtIn"],
            "the stored theme is listed; ocean is offered as {ocean:?}"
        );
        Ok(())
    });
}
