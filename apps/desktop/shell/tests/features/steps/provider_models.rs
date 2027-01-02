//! A provider's models and what its card saves, driven on the Providers
//! settings page itself (ProvidersSettings.qml with ProviderModelList and
//! ProviderCustomModels): the models scenarios of
//! features/settings/providers-panel.feature, and those that ask before an
//! instance's saved settings go. The MC's side is `provider_settings`'.

use std::rc::Rc;

use hal_c2_shell::controllers::settings::Settings;
use ljos::prelude::{ObjectId, Value as JsValue};
use serde_json::{Map, Value, json};

use super::provider_settings::{
    CUSTOM_MODEL, act, add_custom_model, answer, boolean_option, choose_custom_model,
    draft_options, editor_choice, editor_option, entry, fake, offer, pane, picker_instance,
    provider, reasoning, save_custom_model, saved_instance, saved_instance_peek, seed_instance,
    seed_work, wait_for_entry,
};
use super::settings::{fake_config, release_writes, save_elsewhere};
use crate::brick::{Brick, Shown};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

/// What the scenario seeded, for the steps after it.
#[derive(Default)]
struct Models {
    /// The instance whose models list the scenario is about, and its name.
    instance_id: String,
    name: String,
    /// Its own models, as (slug, name).
    reported: Vec<(String, String)>,
    /// How tall the page is shown; 0 for tall enough to hold a whole card.
    height: f64,
    /// Which binary path an instance was given, by instance id.
    binary: String,
}

const TALL: f64 = 2400.0;

pub(super) fn page(world: &mut World) -> Outcome<Brick> {
    let height = match world.part::<Models>().height {
        0.0 => TALL,
        height => height,
    };
    pane(world, height)
}

/// The item `name` the instance's card shows.
pub(super) fn on_card(
    world: &World,
    brick: &Brick,
    id: &str,
    name: &str,
) -> Outcome<Option<ObjectId>> {
    let card = brick.item(world, &format!("provider_{id}"))?;
    brick.visible_in(world, card, name)
}

fn number(world: &World, brick: &Brick, item: ObjectId, name: &str) -> f64 {
    match brick.read(world, item, name) {
        JsValue::Int(n) => f64::from(n),
        JsValue::Real(n) => n,
        _ => 0.0,
    }
}

/// Scrolls the page until `item` is in the window, as the wheel would.
pub(super) fn reveal(world: &mut World, brick: &Brick, item: ObjectId) -> Outcome {
    let (_, y) = brick.at(world, item, 0.5, 0.5)?;
    let (_, height) = brick.size(world);
    if y > 40.0 && y < height - 40.0 {
        return Ok(());
    }
    let scroll = brick.item(world, "providersScroll")?;
    let last =
        number(world, brick, scroll, "contentHeight") - number(world, brick, scroll, "height");
    let top = number(world, brick, scroll, "contentY") + y - height / 2.0;
    brick.write(
        world,
        scroll,
        "contentY",
        JsValue::from(top.min(last).max(0.0)),
    )
}

/// The user clicks `name` on the instance's card.
pub(super) fn click_on(world: &mut World, id: &str, name: &str) -> Outcome {
    let brick = page(world)?;
    let Some(item) = on_card(world, &brick, id, name)? else {
        fail!("{id}'s card has no {name}");
    };
    expect!(
        brick.flag(world, item, "enabled"),
        "{id}'s {name} cannot be clicked"
    );
    reveal(world, &brick, item)?;
    let (x, y) = brick.at(world, item, 0.5, 0.5)?;
    world.click_at(x, y)
}

/// The user types `typed` in the card's field `name`, over what it held.
pub(super) fn type_in(world: &mut World, id: &str, name: &str, typed: &str) -> Outcome {
    click_on(world, id, name)?;
    let brick = page(world)?;
    brick.press(world, "mod+a")?;
    brick.press(world, "backspace")?;
    if !typed.is_empty() {
        world.type_text(typed)?;
    }
    world.pump()
}

/// Opens the instance's settings on its card, unless they are open.
pub(super) fn open_card(world: &mut World, id: &str) -> Outcome {
    let brick = page(world)?;
    if on_card(world, &brick, id, "editor")?.is_none() {
        click_on(world, id, "configure")?;
    }
    let brick = page(world)?;
    expect!(
        on_card(world, &brick, id, "editor")?.is_some(),
        "{id}'s settings do not open"
    );
    Ok(())
}

fn field_text(world: &mut World, id: &str, name: &str) -> Outcome<String> {
    let brick = page(world)?;
    match on_card(world, &brick, id, name)? {
        Some(field) => Ok(brick.text_of(world, field, "text")),
        None => fail!("{id}'s card has no {name}"),
    }
}

fn models_of(reported: &[(String, String)]) -> Vec<Value> {
    reported
        .iter()
        .map(|(slug, name)| json!({"slug": slug, "name": name}))
        .collect()
}

/// The instance's saved custom models, listed after its own as the MC does.
fn list_saved(world: &mut World) {
    let models = world.part::<Models>();
    let (id, name) = (models.instance_id.clone(), models.name.clone());
    let mut listed = models_of(&models.reported);
    let saved = saved_instance_peek(world, &id).unwrap_or(Value::Null);
    for model in saved["config"]["customModels"]
        .as_array()
        .into_iter()
        .flatten()
    {
        let slug = text(if model.is_string() {
            model
        } else {
            &model["slug"]
        });
        let shown = model.get("name").map_or_else(|| slug.clone(), text);
        listed.push(json!({"slug": slug, "name": shown, "isCustom": true}));
    }
    offer(world, provider(&id, &id, &name, json!({"models": listed})));
}

/// Codex reporting `slugs`, with `custom` ones saved on it.
fn seed_codex(world: &mut World, slugs: &[&str], custom: &[&str]) -> Outcome {
    let reported: Vec<_> = slugs
        .iter()
        .map(|slug| ((*slug).to_owned(), slug.to_uppercase()))
        .collect();
    let mut models = models_of(&reported);
    models.extend(
        custom
            .iter()
            .map(|slug| json!({"slug": slug, "name": slug, "isCustom": true})),
    );
    let state = world.part::<Models>();
    state.instance_id = "codex".into();
    state.name = "Codex".into();
    state.reported = reported;
    seed_instance(
        world,
        "codex",
        json!({"driver": "codex", "enabled": true, "config": {"customModels": custom}}),
        provider("codex", "codex", "Codex", json!({"models": models})),
    )
}

/// What this device keeps of the instance's models.
fn prefer(world: &mut World, id: &str, favorites: &[&str], hidden: &[&str]) {
    let favorites: Vec<Value> = favorites
        .iter()
        .map(|model| json!({"provider": id, "model": model}))
        .collect();
    let engine = world.engine();
    let device = Settings::of(engine);
    device.write_device(engine, "favorites", Value::Array(favorites));
    device.write_device(
        engine,
        "providerModelPreferences",
        json!({id: {"hiddenModels": hidden}}),
    );
}

fn preferences(world: &World, id: &str) -> (Vec<String>, Vec<String>) {
    let device = Value::Object(Settings::of(world.engine()).device());
    let favorites = device["favorites"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|favorite| favorite["provider"] == json!(id))
        .map(|favorite| text(&favorite["model"]))
        .collect();
    let hidden = device["providerModelPreferences"][id]["hiddenModels"]
        .as_array()
        .into_iter()
        .flatten()
        .map(text)
        .collect();
    (favorites, hidden)
}

/// The models the instance's card lists, top to bottom as it draws them.
fn drawn(world: &mut World, id: &str) -> Outcome<Vec<String>> {
    open_card(world, id)?;
    let brick = page(world)?;
    let mut rows = Vec::new();
    for model in panel_models(world, id) {
        let slug = text(&model["slug"]);
        // Each row ends in its picker switch.
        if let Some(item) = on_card(world, &brick, id, &format!("modelHidden-{slug}"))? {
            rows.push((brick.at(world, item, 0.5, 0.5)?.1, slug));
        }
    }
    rows.sort_by(|a, b| a.0.total_cmp(&b.0));
    Ok(rows.into_iter().map(|(_, slug)| slug).collect())
}

fn panel_models(world: &World, id: &str) -> Vec<Value> {
    world.state("providerSettings")["providers"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|row| row["instanceId"] == json!(id))
        .and_then(|row| row["models"].as_array().cloned())
        .unwrap_or_default()
}

/// The models the composer's picker offers for the instance.
fn offered(world: &World, id: &str) -> Vec<String> {
    picker_instance(world, id)["models"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|model| text(&model["slug"]))
        .collect()
}

fn wait_offered(world: &mut World, id: &str, expected: &[&str]) -> Outcome {
    world.wait_for_with(
        |w| {
            let mut found = offered(w, id);
            found.sort();
            found == expected
        },
        |w| {
            format!(
                "the picker to offer {}; it offers {}",
                expected.join(", "),
                offered(w, id).join(", ")
            )
        },
    )
}

/// Closes and opens the app, on the settings the MC still has.
fn restart(world: &mut World) -> Outcome {
    world.part::<Shown>().0 = None;
    world.restart()?;
    world.connect()?;
    world.sync()?;
    let id = world.part::<Models>().instance_id.clone();
    let instance = saved_instance(world, &id);
    let models = world.part::<Models>();
    let (name, listed) = (models.name.clone(), models_of(&models.reported));
    seed_instance(
        world,
        &id,
        instance,
        provider(&id, &id, &name, json!({"models": listed})),
    )
}

/// The models list's own answer to "the user moves <model> up or down",
/// where the scenario has one; false leaves the words to threads.
pub fn move_model(world: &mut World, slug: &str, direction: &str) -> Outcome<bool> {
    let id = world.part::<Models>().instance_id.clone();
    if id.is_empty() {
        return Ok(false);
    }
    open_card(world, &id)?;
    act(
        world,
        "modelMove",
        json!({"instanceId": id, "slug": slug, "by": if direction == "up" { -1 } else { 1 }}),
    )?;
    world.sync()?;
    Ok(true)
}

/// "The list says" of a models list with nothing in it.
pub fn empty_list_says(world: &mut World, said: &str) -> Outcome<bool> {
    let id = world.part::<Models>().instance_id.clone();
    if id.is_empty() || !panel_models(world, &id).is_empty() {
        return Ok(false);
    }
    open_card(world, &id)?;
    let read = field_text(world, &id, "modelsEmpty")?;
    expect!(read == said, "the list says \"{read}\"");
    Ok(true)
}

/// Adds `my-model` to Claude, which reports `models`, and opens it to edit.
fn edit_claude_model(world: &mut World, models: Value) -> Outcome {
    seed_instance(
        world,
        "claudeAgent",
        json!({"driver": "claudeAgent", "enabled": true, "config": {"customModels": [CUSTOM_MODEL]}}),
        provider(
            "claudeAgent",
            "claudeAgent",
            "Claude",
            json!({"models": models}),
        ),
    )?;
    act(
        world,
        "editModel",
        json!({"instanceId": "claudeAgent", "slug": CUSTOM_MODEL}),
    )?;
    wait_for_entry(
        world,
        "Claude",
        |_, found| found["modelDraft"]["slug"] == json!(CUSTOM_MODEL),
        "to edit my-model",
    )
    .map(drop)
}

fn draft(world: &World) -> Vec<Value> {
    entry(world, "Claude")["modelDraft"]["options"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn ids(values: &Value) -> Vec<String> {
    values
        .as_array()
        .into_iter()
        .flatten()
        .map(|value| text(&value["id"]))
        .collect()
}

fn question(world: &World) -> String {
    text(&world.state("confirmation")["description"])
}

/// The Codex picker offers `name` and nothing else.
pub fn expect_only_offered(world: &mut World, name: &str) -> Outcome {
    let found = offered(world, "codex");
    expect!(found == [name], "the picker offers {}", found.join(", "));
    Ok(())
}

pub fn register(steps: &mut Steps) {
    // The models list.
    steps.step("the provider has not reported any models", |world, _, _| {
        seed_codex(world, &[], &[])
    });
    steps.step(
        &format!("the user filtered the models by {Q}"),
        |world, c, _| {
            let slugs: Vec<String> = (1..=9).map(|n| format!("model-{n}")).collect();
            let slugs: Vec<&str> = slugs.iter().map(String::as_str).collect();
            seed_codex(world, &slugs, &[])?;
            open_card(world, "codex")?;
            type_in(world, "codex", "modelFilter", &c[0])
        },
    );
    steps.step("the user opens the provider's models", |world, _, _| {
        let id = world.part::<Models>().instance_id.clone();
        open_card(world, &id)
    });
    steps.step(
        &format!("Codex has the models {Q}, {Q} and {Q}, {Q} is a favourite and {Q} is hidden"),
        |world, c, _| {
            seed_codex(world, &[&c[0], &c[1], &c[2]], &[])?;
            prefer(world, "codex", &[&c[3]], &[&c[4]]);
            Ok(())
        },
    );
    steps.step(
        &format!("the list shows {Q}, then {Q}, then {Q}"),
        |world, c, _| {
            let expected = [c[0].clone(), c[1].clone(), c[2].clone()];
            world.wait_for_with(
                |w| {
                    panel_models(w, "codex")
                        .iter()
                        .map(|model| text(&model["slug"]))
                        .eq(expected.iter().cloned())
                },
                |w| {
                    format!(
                        "{}; Codex lists {}",
                        expected.join(", "),
                        show(&Value::Array(panel_models(w, "codex")))
                    )
                },
            )?;
            let rows = drawn(world, "codex")?;
            expect!(rows == expected, "the page draws {}", rows.join(", "));
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is the last visible model and {Q} is hidden below it"),
        |world, c, _| {
            // Listed as the provider reports them: the hidden one is last.
            seed_codex(world, &["first", &c[0], &c[1]], &[])?;
            prefer(world, "codex", &[], &[&c[1]]);
            let rows = drawn(world, "codex")?;
            expect!(
                rows == ["first", &c[0], &c[1]],
                "the page draws {}",
                rows.join(", ")
            );
            Ok(())
        },
    );
    steps.step(&format!("{Q} stays above {Q}"), |world, c, _| {
        let rows = drawn(world, "codex")?;
        expect!(
            rows == ["first", &c[0], &c[1]],
            "the page draws {}",
            rows.join(", ")
        );
        // Nothing is left to move it to: its button says so.
        let brick = page(world)?;
        let row = brick.item(world, &format!("modelRow-{}", c[0]))?;
        let down = brick.find_under(world, row, "modelDown")?;
        expect!(
            down.is_some_and(|down| !brick.flag(world, down, "enabled")),
            "{} can still be moved down",
            c[0]
        );
        Ok(())
    });
    steps.step("the order is kept on this device", |world, _, _| {
        // One that does move within its group, over a restart.
        let brick = page(world)?;
        let row = brick.item(world, "modelRow-first")?;
        let Some(down) = brick.find_under(world, row, "modelDown")? else {
            fail!("the first model has no button to move it down");
        };
        let (x, y) = brick.at(world, down, 0.5, 0.5)?;
        world.click_at(x, y)?;
        let expected = ["b", "first", "a"];
        let rows = drawn(world, "codex")?;
        expect!(
            rows == expected,
            "moved, the page draws {}",
            rows.join(", ")
        );
        let writes = fake_config(&mut world.mc).writes.len();
        expect!(writes == 0, "the environment was sent {writes} writes");
        restart(world)?;
        let rows = drawn(world, "codex")?;
        expect!(
            rows == expected,
            "after a restart the page draws {}",
            rows.join(", ")
        );
        Ok(())
    });
    steps.step(
        &format!(
            "Codex has built-in models {Q} and {Q}, a custom model {Q} and a hidden entry for a model that is gone"
        ),
        |world, c, _| {
            world.open_draft("shop")?;
            seed_codex(world, &[&c[0], &c[1]], &[&c[2]])?;
            prefer(world, "codex", &[], &["gone"]);
            wait_offered(world, "codex", &[&c[0], &c[1], &c[2]])
        },
    );
    steps.step("the user (disables|enables) all models", |world, c, _| {
        open_card(world, "codex")?;
        let button = if c[0] == "disables" {
            "hideModels"
        } else {
            "showModels"
        };
        click_on(world, "codex", button)
    });
    steps.step(
        &format!("{Q} and {Q} are hidden from the picker"),
        |world, _, _| wait_offered(world, "codex", &["mine"]),
    );
    steps.step(&format!("{Q} is still offered"), |world, c, _| {
        expect_only_offered(world, &c[0])
    });
    steps.step(&format!("{Q} and {Q} are offered again"), |world, c, _| {
        wait_offered(world, "codex", &[&c[0], &c[1], "mine"])
    });
    steps.step(
        "the hidden entry for the model that is gone is kept",
        |world, _, _| {
            let (_, hidden) = preferences(world, "codex");
            expect!(
                hidden == ["gone"],
                "this device hides {}",
                hidden.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        "the user looks at the picker switch of a custom model",
        |world, _, _| {
            seed_codex(world, &["gpt-5"], &["mine"])?;
            open_card(world, "codex")?;
            let brick = page(world)?;
            let Some(item) = on_card(world, &brick, "codex", "modelHidden-mine")? else {
                fail!("the custom model has no switch");
            };
            let (x, y) = brick.at(world, item, 0.5, 0.5)?;
            world.hover_at(x, y)
        },
    );
    steps.step(
        "the switch is on and cannot be turned off",
        |world, _, _| {
            let brick = page(world)?;
            let item = brick.item(world, "modelHidden-mine")?;
            expect!(
                brick.flag(world, item, "checked") && !brick.flag(world, item, "enabled"),
                "the switch is on {}, can be turned {}",
                brick.flag(world, item, "checked"),
                brick.flag(world, item, "enabled")
            );
            let (_, hidden) = preferences(world, "codex");
            expect!(hidden.is_empty(), "this device hides {}", hidden.join(", "));
            Ok(())
        },
    );
    steps.step(
        "it is explained that custom models are always shown in the picker",
        |world, _, _| {
            let brick = page(world)?;
            let said = "Custom models are always shown in the picker.";
            expect!(
                brick.shows(world, said)?,
                "the page does not say \"{said}\""
            );
            Ok(())
        },
    );
    steps.step(
        "Codex reports (eight|a ninth|twelve) models?",
        |world, c, _| {
            let count = match c[0].as_str() {
                "eight" => 8,
                "twelve" => 12,
                _ => 9,
            };
            let slugs: Vec<String> = (1..=count).map(|n| format!("model-{n}")).collect();
            let slugs: Vec<&str> = slugs.iter().map(String::as_str).collect();
            seed_codex(world, &slugs, &[])
        },
    );
    steps.step("the models (can|cannot) be filtered", |world, c, _| {
        open_card(world, "codex")?;
        let brick = page(world)?;
        let filter = on_card(world, &brick, "codex", "modelFilter")?;
        if c[0] == "cannot" {
            expect!(filter.is_none(), "the page offers a filter");
            return Ok(());
        }
        expect!(filter.is_some(), "the page offers no filter");
        type_in(world, "codex", "modelFilter", "model-9")?;
        let rows = drawn(world, "codex")?;
        expect!(
            rows == ["model-9"],
            "filtered, it lists {}",
            rows.join(", ")
        );
        Ok(())
    });
    steps.step(
        &format!("Codex reports twelve models and the user filtered them by {Q}"),
        |world, c, _| {
            let slugs: Vec<String> = (1..=12)
                .map(|n| {
                    if n <= 2 {
                        format!("mini-{n}")
                    } else {
                        format!("model-{n}")
                    }
                })
                .collect();
            let slugs: Vec<&str> = slugs.iter().map(String::as_str).collect();
            // A window that holds only part of the list.
            world.part::<Models>().height = 420.0;
            seed_codex(world, &slugs, &[])?;
            open_card(world, "codex")?;
            type_in(world, "codex", "modelFilter", &c[0])?;
            let rows = drawn(world, "codex")?;
            expect!(rows == ["mini-1", "mini-2"], "it lists {}", rows.join(", "));
            Ok(())
        },
    );
    steps.step(
        &format!("the user adds the custom model {Q} to Codex"),
        |world, c, _| {
            type_in(world, "codex", "newModel", &c[0])?;
            click_on(world, "codex", "addModel")?;
            wait_saved(world, &c[0])?;
            list_saved(world);
            world.sync()
        },
    );
    steps.step("the filter is cleared", |world, _, _| {
        let filter = field_text(world, "codex", "modelFilter")?;
        let rows = drawn(world, "codex")?.len();
        expect!(
            filter.is_empty() && rows == 13,
            "the filter is \"{filter}\", over {rows} rows"
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} is listed and brought into view"),
        |world, c, _| {
            world.sync()?;
            let brick = page(world)?;
            let Some(row) = on_card(world, &brick, "codex", &format!("modelHidden-{}", c[0]))?
            else {
                fail!("{} is not listed", c[0]);
            };
            let (_, top) = brick.at(world, row, 0.0, 0.0)?;
            let (_, bottom) = brick.at(world, row, 1.0, 1.0)?;
            let (_, height) = brick.size(world);
            expect!(
                top >= 0.0 && bottom <= height,
                "its row is at {top} to {bottom} in a window {height} tall"
            );
            Ok(())
        },
    );
    steps.step("the user opens Antigravity's models", |world, _, _| {
        seed_instance(
            world,
            "antigravity",
            json!({"driver": "antigravity", "enabled": true}),
            provider("antigravity", "antigravity", "Antigravity", Value::Null),
        )?;
        open_card(world, "antigravity")?;
        let brick = page(world)?;
        expect!(
            on_card(
                world,
                &brick,
                "antigravity",
                "modelHidden-antigravity-model"
            )?
            .is_some(),
            "Antigravity's models are not listed"
        );
        Ok(())
    });
    steps.step("no custom model can be added", |world, _, _| {
        let brick = page(world)?;
        expect!(
            on_card(world, &brick, "antigravity", "newModel")?.is_none()
                && on_card(world, &brick, "antigravity", "addModel")?.is_none(),
            "the card offers a custom model"
        );
        Ok(())
    });

    // Drafts of custom models, over saves that are slow or refused.
    steps.step(
        "the user renamed a custom model and the settings update has not arrived yet",
        |world, _, _| {
            seed_codex(world, &["gpt-5"], &[CUSTOM_MODEL])?;
            let instance = json!({"instanceId": "codex", "slug": CUSTOM_MODEL});
            act(world, "editModel", instance.clone())?;
            act(
                world,
                "modelDraft",
                json!({"instanceId": "codex", "name": "Renamed"}),
            )?;
            fake_config(&mut world.mc).hold_updates = true;
            act(world, "saveModel", instance)?;
            world.wait_for_with(
                |w| saved_names(w).contains(&(CUSTOM_MODEL.into(), "Renamed".into())),
                |w| format!("the new name to be saved; Codex holds {:?}", saved_names(w)),
            )?;
            let shown = entry(world, "Codex")["customModels"].clone();
            expect!(
                shown[0]["name"] == json!(""),
                "the panel already shows {}",
                show(&shown)
            );
            Ok(())
        },
    );
    steps.step(
        "the user saves another custom model on the same provider",
        |world, _, _| {
            act(
                world,
                "addModel",
                json!({"instanceId": "codex", "slug": "second-model"}),
            )?;
            wait_saved(world, "second-model")
        },
    );
    steps.step(
        "both the new name and the added model are saved",
        |world, _, _| {
            let saved = saved_names(world);
            expect!(
                saved
                    == [
                        (CUSTOM_MODEL.into(), "Renamed".into()),
                        ("second-model".into(), String::new())
                    ],
                "Codex holds {saved:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the user cancelled a pending addition and began entering another model",
        |world, _, _| {
            seed_codex(world, &["gpt-5"], &[])?;
            open_card(world, "codex")?;
            fake_config(&mut world.mc).hold_writes = true;
            type_in(world, "codex", "newModel", "first-model")?;
            click_on(world, "codex", "addModel")?;
            world.wait_for("the save to be on its way", |w| {
                w.mc.peek::<super::settings::FakeConfig>()
                    .is_some_and(|fake| !fake.held_writes.is_empty())
            })?;
            type_in(world, "codex", "newModel", "")?;
            world.type_text("second-mod")
        },
    );
    steps.step("the earlier save finishes", |world, _, _| {
        release_writes(&mut world.mc)?;
        wait_saved(world, "first-model")?;
        list_saved(world);
        wait_for_entry(
            world,
            "Codex",
            |_, found| found["customModels"][0]["slug"] == json!("first-model"),
            "to list the first model",
        )?;
        world.sync()
    });
    steps.step("the new draft remains open and unchanged", |world, _, _| {
        // Still under the user's keys, too.
        world.type_text("el")?;
        let typed = field_text(world, "codex", "newModel")?;
        expect!(typed == "second-model", "the field holds \"{typed}\"");
        Ok(())
    });
    steps.step(
        &format!("the user adds {Q} and saving fails"),
        |world, c, _| {
            seed_codex(world, &["gpt-5"], &[])?;
            open_card(world, "codex")?;
            fake_config(&mut world.mc).refuse_writes = "The disk is full.".into();
            type_in(world, "codex", "newModel", &c[0])?;
            click_on(world, "codex", "addModel")?;
            world.wait_for("the user to be told", |w| {
                w.state("toasts").to_string().contains("The disk is full.")
            })
        },
    );
    steps.step(
        &format!("the draft still contains {Q} ready to retry"),
        |world, c, _| {
            let typed = field_text(world, "codex", "newModel")?;
            expect!(typed == c[0], "the field holds \"{typed}\"");
            fake_config(&mut world.mc).refuse_writes.clear();
            click_on(world, "codex", "addModel")?;
            wait_saved(world, &c[0])
        },
    );

    // What a custom model may be, and what its options say.
    steps.step(
        r"the user adds a custom model to Claude whose id has (\d+) characters",
        |world, c, _| {
            let length: usize = c[0].parse().unwrap_or(0);
            seed_instance(
                world,
                "claudeAgent",
                json!({
                    "driver": "claudeAgent",
                    "enabled": true,
                    "config": {"customModels": [CUSTOM_MODEL]},
                }),
                provider("claudeAgent", "claudeAgent", "Claude", Value::Null),
            )?;
            told_by_card(world, "Claude");
            act(
                world,
                "addModel",
                json!({"instanceId": "claudeAgent", "slug": "m".repeat(length)}),
            )?;
            world.sync()
        },
    );
    steps.step(
        &format!("the custom model {Q} has the options {Q} and {Q}"),
        |world, c, _| {
            add_custom_model(world)?;
            let low = || vec![editor_choice("low")];
            draft_options(
                world,
                json!([
                    editor_option(&c[1], "Effort", low()),
                    editor_option(&c[2], "Effort", low()),
                ]),
            )
        },
    );
    steps.step(
        &format!("the custom model {Q} has the options {Q} with the choices {Q} and {Q}"),
        |world, c, _| {
            add_custom_model(world)?;
            let choices = vec![editor_choice(&c[2]), editor_choice(&c[3])];
            draft_options(world, json!([editor_option(&c[1], "Effort", choices)]))
        },
    );
    steps.step(
        &format!("the custom model {Q} has the options {Q} with a choice that has no value"),
        |world, c, _| {
            add_custom_model(world)?;
            let choices = vec![editor_choice("low"), editor_choice("")];
            draft_options(world, json!([editor_option(&c[1], "Effort", choices)]))
        },
    );
    // The ids it names are quoted within the message.
    steps.step(
        "the user is told \"(Option \\d+: (?:id|choice) \"[^\"]*\" is used twice\\.)\"",
        |world, c, _| {
            let told = entry(world, "Codex")["modelError"].clone();
            expect!(told == json!(c[0]), "the user is told {}", show(&told));
            open_card(world, "codex")?;
            let brick = page(world)?;
            expect!(
                brick.shows(world, &c[0])?,
                "the page does not say \"{}\"",
                c[0]
            );
            Ok(())
        },
    );
    steps.step("the user saves the custom model", |world, _, _| {
        told_by_card(world, "Codex");
        save_custom_model(world)?;
        world.sync()
    });
    steps.step(
        &format!("the user adds the custom model {Q} and leaves its name empty"),
        |world, _, _| {
            add_custom_model(world)?;
            act(
                world,
                "modelDraft",
                json!({"instanceId": "codex", "name": "  "}),
            )?;
            save_custom_model(world)?;
            wait_for_entry(
                world,
                "Codex",
                |_, found| {
                    found["modelDraft"].is_null()
                        || found["modelDraft"]
                            .as_object()
                            .is_some_and(serde_json::Map::is_empty)
                },
                "to have saved my-model",
            )
            .map(drop)
        },
    );
    steps.step(&format!("the model is listed as {Q}"), |world, c, _| {
        open_card(world, "codex")?;
        let brick = page(world)?;
        let row = brick.item(world, &format!("model_{CUSTOM_MODEL}"))?;
        expect!(
            brick.shows_under(world, row, &c[0])?,
            "its row does not say \"{}\"",
            c[0]
        );
        choose_custom_model(world)?;
        let shown = picker_instance(world, "codex")["models"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|model| model["slug"] == json!(CUSTOM_MODEL))
            .map(|model| text(&model["name"]))
            .unwrap_or_default();
        expect!(shown == c[0], "the picker lists it as \"{shown}\"");
        Ok(())
    });
    steps.step(
        &format!("the user adds a choice with the value {Q} and no label to a custom option"),
        |world, c, _| {
            add_custom_model(world)?;
            let mut choice = editor_choice(&c[0]);
            choice["label"] = json!("");
            let option = editor_option("reasoningEffort", "Reasoning", vec![choice]);
            draft_options(world, json!([option]))?;
            save_options(world)
        },
    );
    steps.step(
        &format!("the composer lists that choice as {Q}"),
        |world, c, _| {
            choose_custom_model(world)?;
            let options = world.state("composer")["options"].clone();
            let choices = options[0]["choices"].clone();
            expect!(
                ids(&choices) == [c[0].clone()] && choices[0]["label"] == json!(c[0]),
                "the composer offers {}",
                show(&options)
            );
            Ok(())
        },
    );
    steps.step(
        "the user adds a custom option that is on or off",
        |world, _, _| {
            add_custom_model(world)?;
            draft_options(world, json!([boolean_option("fastMode", "Fast Mode")]))?;
            save_options(world)
        },
    );
    steps.step("the composer offers it as a switch", |world, _, _| {
        choose_custom_model(world)?;
        let options = world.state("composer")["options"].clone();
        expect!(
            ids(&options) == ["fastMode"]
                && options[0]["type"] == json!("boolean")
                && options[0]["label"] == json!("Fast Mode"),
            "the composer offers {}",
            show(&options)
        );
        Ok(())
    });
    steps.step(
        "the user adds an option to a custom Claude model",
        |world, _, _| edit_claude_model(world, json!([{"slug": "claude-opus", "name": "Opus"}])),
    );
    steps.step(
        "the suggested options are reasoning, fast mode and thinking",
        |world, _, _| {
            open_card(world, "claudeAgent")?;
            let brick = page(world)?;
            let mut drawn = Vec::new();
            for preset in entry(world, "Claude")["modelPresets"]
                .as_array()
                .cloned()
                .unwrap_or_default()
            {
                let name = format!("preset_{}", text(&preset["id"]));
                let Some(button) = on_card(world, &brick, "claudeAgent", &name)? else {
                    fail!("the editor does not offer {name}");
                };
                drawn.push(brick.text_of(world, button, "text"));
            }
            expect!(
                drawn == ["Reasoning", "Fast Mode", "Thinking"],
                "the editor suggests {}",
                drawn.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        "an option with any other id is saved as typed",
        |world, _, _| {
            let option = editor_option("tone_OfVoice", "Tone", vec![editor_choice("dry")]);
            act(
                world,
                "modelDraft",
                json!({"instanceId": "claudeAgent", "options": [option]}),
            )?;
            act(
                world,
                "saveModel",
                json!({"instanceId": "claudeAgent", "slug": CUSTOM_MODEL}),
            )?;
            let saved = |w: &World| {
                saved_instance_peek(w, "claudeAgent").unwrap_or(Value::Null)["config"]
                    ["customModels"][0]["capabilities"]["optionDescriptors"]
                    .clone()
            };
            world.wait_for_with(
                |w| ids(&saved(w)) == ["tone_OfVoice"],
                |w| format!("the option to be saved; Claude holds {}", show(&saved(w))),
            )
        },
    );
    steps.step(
        &format!("a built-in Claude model offers an {Q} reasoning choice and a context window"),
        |world, c, _| {
            let mut effort = reasoning();
            effort["id"] = json!("effort");
            let choice = json!({"id": c[0], "label": c[0]});
            if let Some(choices) = effort["options"].as_array_mut() {
                choices.push(choice);
            }
            effort["promptInjectedValues"] = json!([c[0]]);
            let window = json!({
                "id": "contextWindow", "label": "Context window", "type": "select",
                "options": [{"id": "200k", "label": "200k"}, {"id": "1m", "label": "1M"}],
            });
            edit_claude_model(
                world,
                json!([{
                    "slug": "claude-opus",
                    "name": "Opus",
                    "capabilities": {"optionDescriptors": [effort, window]},
                }]),
            )
        },
    );
    steps.step(
        "the user copies the options of that model into a custom model",
        |world, _, _| {
            // Claude is listed before its models are; copying from one not listed does nothing.
            wait_for_entry(
                world,
                "Claude",
                |_, found| {
                    found["copyFrom"].as_array().is_some_and(|models| {
                        models.iter().any(|m| m["slug"] == json!("claude-opus"))
                    })
                },
                "to offer claude-opus to copy from",
            )?;
            act(
                world,
                "modelDraft",
                json!({"instanceId": "claudeAgent", "copyFrom": "claude-opus"}),
            )?;
            world.wait_for("the options to be copied", |w| !draft(w).is_empty())
        },
    );
    steps.step(
        &format!("the copy offers the reasoning choices except {Q}"),
        |world, _, _| {
            let copied = draft(world);
            expect!(
                copied[0]["id"] == json!("effort")
                    && ids(&copied[0]["choices"]) == ["low", "medium", "high"],
                "the copy has {}",
                show(&Value::Array(copied.clone()))
            );
            Ok(())
        },
    );
    steps.step(
        "the copy does not offer the context window",
        |world, _, _| {
            let copied = draft(world);
            expect!(
                copied.len() == 1,
                "the copy has {}",
                show(&Value::Array(copied.clone()))
            );
            Ok(())
        },
    );

    // What asks before an instance's saved settings go, and what they leave.
    steps.step(
        &format!("the (built-in|custom) {Q} has the binary path {Q}"),
        |world, c, _| {
            let id = if c[0] == "custom" {
                "codex_work"
            } else {
                &c[1]
            };
            let name = if c[0] == "custom" { &c[1] } else { "Codex" };
            {
                let state = world.part::<Models>();
                state.instance_id = id.into();
                state.binary = c[2].clone();
            }
            seed_instance(
                world,
                id,
                json!({
                    "driver": "codex", "displayName": name, "enabled": true,
                    "config": {"binaryPath": c[2]},
                }),
                provider(id, "codex", name, Value::Null),
            )
        },
    );
    steps.step(
        "Antigravity, which is off by default, is turned on and edited",
        |world, _, _| {
            world.part::<Models>().instance_id = "antigravity".into();
            seed_instance(
                world,
                "antigravity",
                json!({
                    "driver": "antigravity", "enabled": true,
                    "config": {"binaryPath": "/opt/agy"},
                }),
                provider("antigravity", "antigravity", "Antigravity", Value::Null),
            )
        },
    );
    steps.step("the user chooses to (reset|delete) it", |world, c, _| {
        let id = world.part::<Models>().instance_id.clone();
        open_card(world, &id)?;
        let button = if c[0] == "reset" {
            "resetInstance"
        } else {
            "delete"
        };
        click_on(world, &id, button)?;
        world.answer_question = Some(Rc::new(answer));
        world.sync()
    });
    steps.step(
        "the user is asked to confirm that its saved settings, the binary path included, will be removed",
        |world, _, _| {
            let said = question(world);
            expect!(
                said.contains("saved settings, including any custom binary path, will be removed"),
                "the user is asked \"{said}\""
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the (?:built-in|custom) {Q} keeps the binary path {Q}"),
        |world, c, _| {
            world.sync()?;
            let id = world.part::<Models>().instance_id.clone();
            let saved = saved_instance(world, &id);
            let writes = fake_config(&mut world.mc).writes.len();
            expect!(
                saved["config"]["binaryPath"] == json!(c[1]) && writes == 0,
                "{id} holds {} after {writes} writes",
                show(&saved)
            );
            Ok(())
        },
    );
    steps.step(
        "the confirmation says Antigravity will be turned off",
        |world, _, _| {
            let said = question(world);
            expect!(
                said.contains("Antigravity is off by default, so it will be turned off."),
                "the user is asked \"{said}\""
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user favourited and hid models of {Q} on this device"),
        |world, _, _| {
            seed_codex(world, &["gpt-5", "gpt-5-mini"], &["mine"])?;
            prefer(world, "codex", &["gpt-5"], &["gpt-5-mini"]);
            Ok(())
        },
    );
    steps.step(
        &format!("the user resets {Q} to its defaults"),
        |world, c, _| {
            act(world, "reset", json!({"instanceId": c[0]}))?;
            answer(world, true)?;
            let id = c[0].clone();
            world.wait_for_with(
                |w| saved_instance_peek(w, &id).is_none_or(|saved| saved["config"].is_null()),
                |w| {
                    format!(
                        "its settings to go; it holds {}",
                        show(&saved_instance_peek(w, &id).unwrap_or(Value::Null))
                    )
                },
            )?;
            world.sync()
        },
    );
    steps.step(
        "the favourite and hidden models are kept on this device",
        |world, _, _| {
            let kept = preferences(world, "codex");
            expect!(
                kept == (vec!["gpt-5".into()], vec!["gpt-5-mini".into()]),
                "this device keeps {kept:?}"
            );
            Ok(())
        },
    );

    // What a field and a switch leave of the instance's other settings.
    steps.step(
        &format!("an OpenCode instance has the server URL {Q}"),
        |world, c, _| {
            seed_instance(
                world,
                "opencode",
                json!({
                    "driver": "opencode", "enabled": true,
                    "config": {"serverUrl": c[0], "binaryPath": "/opt/opencode", "futureSetting": {"kept": true}},
                    "futureEntry": 7,
                }),
                provider("opencode", "opencode", "OpenCode", Value::Null),
            )
        },
    );
    steps.step("the user empties the server URL", |world, _, _| {
        open_card(world, "opencode")?;
        let brick = page(world)?;
        let Some(field) = on_card(world, &brick, "opencode", "field_serverUrl")? else {
            fail!("OpenCode's card has no server URL");
        };
        let Some(input) = brick.visible_in(world, field, "input")? else {
            fail!("the server URL cannot be typed");
        };
        reveal(world, &brick, input)?;
        let (x, y) = brick.at(world, input, 0.5, 0.5)?;
        world.click_at(x, y)?;
        brick.press(world, "mod+a")?;
        brick.press(world, "backspace")?;
        brick.press(world, "enter")?;
        world.sync()
    });
    steps.step(
        "the instance no longer stores a server URL",
        |world, _, _| {
            world.wait_for_with(
                |w| {
                    saved_instance_peek(w, "opencode")
                        .is_some_and(|saved| saved["config"].get("serverUrl").is_none())
                },
                |w| {
                    format!(
                        "the server URL to go; OpenCode holds {}",
                        show(&saved_instance_peek(w, "opencode").unwrap_or(Value::Null))
                    )
                },
            )
        },
    );
    steps.step(
        "the settings the panel does not show are kept as they were",
        |world, _, _| {
            let saved = saved_instance(world, "opencode");
            expect!(
                saved["config"]
                    == json!({"binaryPath": "/opt/opencode", "futureSetting": {"kept": true}})
                    && saved["futureEntry"] == json!(7),
                "OpenCode holds {}",
                show(&saved)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("another client changed the display name of {Q} after this panel loaded"),
        |world, _, _| {
            seed_codex(world, &["gpt-5"], &[])?;
            seed_work(world, "Claude Work", Value::Null)?;
            let mut instances = instances(world);
            instances["claudeAgent_work"]["displayName"] = json!("Claude Elsewhere");
            save_elsewhere(
                &mut world.mc,
                "providerInstances",
                Value::Object(instances),
                true,
            );
            expect!(
                !entry(world, "Claude Work").is_null(),
                "this panel already heard of the change"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user turns {Q} off in this panel"),
        |world, c, _| {
            click_on(world, &c[0], "enabled")?;
            let id = c[0].clone();
            world.wait_for_with(
                |w| {
                    saved_instance_peek(w, &id)
                        .is_some_and(|saved| saved["enabled"] == json!(false))
                },
                |w| {
                    format!(
                        "{id} to be off; it is {}",
                        show(&saved_instance_peek(w, &id).unwrap_or(Value::Null))
                    )
                },
            )
        },
    );
    steps.step(&format!("only {Q} changes"), |world, c, _| {
        let mut saved = instances(world);
        saved.remove(&c[0]);
        expect!(
            saved.len() == 1
                && saved["claudeAgent_work"]
                    == json!({"driver": "claudeAgent", "displayName": "Claude Elsewhere", "enabled": true}),
            "the others are {}",
            show(&Value::Object(saved.clone()))
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} keeps the name the other client saved"),
        |world, c, _| {
            let saved = saved_instance(world, &c[0]);
            expect!(
                saved["displayName"] == json!("Claude Elsewhere"),
                "it is {}",
                show(&saved)
            );
            Ok(())
        },
    );
}

/// Saves my-model's options, once the MC has them.
fn save_options(world: &mut World) -> Outcome {
    save_custom_model(world)?;
    let saved = |w: &World| {
        saved_instance_peek(w, "codex").unwrap_or(Value::Null)["config"]["customModels"][0]
            ["capabilities"]["optionDescriptors"]
            .clone()
    };
    world.wait_for_with(
        |w| {
            saved(w)
                .as_array()
                .is_some_and(|options| options.len() == 1)
        },
        |w| format!("the option to be saved; Codex holds {}", show(&saved(w))),
    )
}

pub(super) fn instances(world: &mut World) -> Map<String, Value> {
    fake_config(&mut world.mc)
        .settings
        .get("providerInstances")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default()
}

/// Codex's saved custom models, as (slug, name).
fn saved_names(world: &World) -> Vec<(String, String)> {
    saved_instance_peek(world, "codex").unwrap_or(Value::Null)["config"]["customModels"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|model| {
            if model.is_string() {
                (text(model), String::new())
            } else {
                (
                    text(&model["slug"]),
                    model.get("name").map(text).unwrap_or_default(),
                )
            }
        })
        .collect()
}

fn wait_saved(world: &mut World, slug: &str) -> Outcome {
    world.wait_for_with(
        |w| saved_names(w).iter().any(|(saved, _)| saved == slug),
        |w| format!("{slug} to be saved; Codex holds {:?}", saved_names(w)),
    )
}

/// What the page says beside a custom model is what the user is told next.
fn told_by_card(world: &mut World, name: &'static str) {
    fake(world).writes_before = fake_config(&mut world.mc).writes.len();
    world.told_in_place = Some(Rc::new(move |w: &World| {
        vec![text(&entry(w, name)["modelError"])]
    }));
}
