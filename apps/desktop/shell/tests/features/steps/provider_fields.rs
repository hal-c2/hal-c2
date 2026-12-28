//! An instance's settings and variables as its card edits them, and which
//! providers the Providers settings show and open: the scenarios of
//! features/settings/providers-panel.feature about a refused or cleared
//! setting, a switch at its default, a stored secret's rename, a link to an
//! instance and an environment that went away. The MC's side is
//! `provider_settings`' and `settings`'.

use std::rc::Rc;

use hal_c2_shell::controllers::navigation::{Navigation, PROVIDERS_SECTION, Route};
use ljos::prelude::ObjectId;
use serde_json::{Value, json};

use super::provider_models::{click_on, on_card, open_card, page, reveal};
use super::provider_settings::{
    entry, join_environment, open_panel, panel, picker_instance, provider, saved_instance,
    saved_instance_peek, seed_instance, seed_work, show_environment,
};
use super::settings::{fake_config, publish_providers, save_elsewhere, send_config};
use crate::brick::Shown;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const WORK: &str = "claudeAgent_work";
const STORED: &str = "Stored secret, enter a new value to replace";
const TOLD_RENAME: &str = "Enter a new value to rename it or make it plain text.";

/// What the scenario seeded, for the steps after it.
#[derive(Default)]
struct Fields {
    /// The instance and the setting of it the scenario is about.
    instance_id: String,
    key: String,
    /// How many settings writes the MC had before the user's edit.
    writes: usize,
    /// The instance a followed link names, until the settings open.
    link: String,
    /// The environment it names: this machine when empty.
    link_on: String,
    /// Whether the settings are open already when the link is followed.
    already_open: bool,
    /// Whether the scenario chose an environment that may go away.
    chose: bool,
}

/// The item `name` of the instance's setting `key`.
fn in_field(world: &mut World, id: &str, key: &str, name: &str) -> Outcome<Option<ObjectId>> {
    open_card(world, id)?;
    let brick = page(world)?;
    let Some(field) = on_card(world, &brick, id, &format!("field_{key}"))? else {
        fail!("{id}'s card has no setting {key}");
    };
    brick.visible_in(world, field, name)
}

fn click_item(world: &mut World, item: ObjectId) -> Outcome {
    let brick = page(world)?;
    reveal(world, &brick, item)?;
    let (x, y) = brick.at(world, item, 0.5, 0.5)?;
    world.click_at(x, y)
}

/// The user types `typed` over what the field `item` held.
fn type_over(world: &mut World, item: ObjectId, typed: &str) -> Outcome {
    click_item(world, item)?;
    let brick = page(world)?;
    brick.press(world, "mod+a")?;
    brick.press(world, "backspace")?;
    world.type_text(typed)?;
    world.pump()
}

fn enter(world: &mut World) -> Outcome {
    page(world)?.press(world, "enter")?;
    world.sync()?;
    world.sync()
}

/// The scenario's setting gets `typed` and Enter.
fn enter_setting(world: &mut World, typed: &str) -> Outcome {
    let (id, key) = subject(world);
    let Some(input) = in_field(world, &id, &key, "input")? else {
        fail!("{key} has nothing to type in");
    };
    type_over(world, input, typed)?;
    enter(world)
}

fn subject(world: &mut World) -> (String, String) {
    let fields = world.part::<Fields>();
    (fields.instance_id.clone(), fields.key.clone())
}

/// `instance_id` with one declared setting, holding `stored`.
fn seed_setting(
    world: &mut World,
    driver: &str,
    name: &str,
    declared: Value,
    stored: Option<Value>,
) -> Outcome {
    let key = text(&declared["key"]);
    let mut config = json!({"binaryPath": "/opt/bin/agent"});
    if let Some(stored) = stored {
        config[&key] = stored;
    }
    let fields = world.part::<Fields>();
    fields.instance_id = driver.to_owned();
    fields.key = key;
    seed_instance(
        world,
        driver,
        json!({"driver": driver, "enabled": true, "config": config}),
        provider(
            driver,
            driver,
            name,
            json!({"instanceSettings": [declared]}),
        ),
    )
}

fn writes(world: &mut World) -> usize {
    fake_config(&mut world.mc).writes.len()
}

fn secret_of(world: &mut World, key: &str) -> Option<String> {
    fake_config(&mut world.mc).secrets.get(key).cloned()
}

/// The setting shows a stored secret, not its value.
fn shows_stored(world: &mut World) -> Outcome<bool> {
    let (id, key) = subject(world);
    let Some(input) = in_field(world, &id, &key, "input")? else {
        return Ok(false);
    };
    let brick = page(world)?;
    Ok(brick.text_of(world, input, "placeholderText") == STORED
        && brick.text_of(world, input, "text").is_empty())
}

/// "Its value is stored as a secret" of a scenario about a setting; false
/// leaves the words to variables.
pub fn setting_is_sealed(world: &mut World) -> Outcome<bool> {
    let (id, key) = subject(world);
    if key.is_empty() {
        return Ok(false);
    }
    let sealed = secret_of(world, &format!("{id}/config/{key}"));
    expect!(
        sealed.as_deref() == Some("first-token"),
        "the secret store holds {sealed:?}"
    );
    let saved = saved_instance(world, &id);
    expect!(
        !show(&saved).contains("first-token"),
        "the settings hold the value: {}",
        show(&saved)
    );
    Ok(true)
}

/// "The page shows it as a stored secret that a new value replaces", the
/// same way.
pub fn setting_shows_stored(world: &mut World) -> Outcome<bool> {
    let (id, key) = subject(world);
    if key.is_empty() {
        return Ok(false);
    }
    expect!(
        shows_stored(world)?,
        "{key} does not show a stored secret; the card is {}",
        show(&entry(world, "Grok"))
    );
    enter_setting(world, "second-token")?;
    let secret = format!("{id}/config/{key}");
    world.sync()?;
    let sealed = secret_of(world, &secret);
    expect!(
        sealed.as_deref() == Some("second-token"),
        "the secret store holds {sealed:?}"
    );
    expect!(shows_stored(world)?, "{key} shows the new value");
    Ok(true)
}

/// Each variable row the instance's card shows: its row, name and value as
/// they stand in the fields.
fn variable_rows(world: &mut World, id: &str) -> Outcome<Vec<(ObjectId, String, String)>> {
    open_card(world, id)?;
    let brick = page(world)?;
    let mut rows = Vec::new();
    while let Some(row) = on_card(world, &brick, id, &format!("variable_{}", rows.len()))? {
        let mut said = [String::new(), String::new()];
        for (said, name) in said.iter_mut().zip(["variableName", "variableValue"]) {
            let Some(field) = brick.visible_in(world, row, name)? else {
                fail!("a variable row has no {name}");
            };
            *said = brick.text_of(world, field, "text");
        }
        let [name, value] = said;
        rows.push((row, name, value));
    }
    Ok(rows)
}

fn in_variable(world: &mut World, id: &str, variable: &str, name: &str) -> Outcome<ObjectId> {
    let rows = variable_rows(world, id)?;
    let Some((row, ..)) = rows.iter().find(|(_, shown, _)| shown == variable) else {
        let shown: Vec<_> = rows.iter().map(|(_, name, _)| name.as_str()).collect();
        fail!("no row is {variable}; the rows are {}", shown.join(", "));
    };
    match page(world)?.visible_in(world, *row, name)? {
        Some(item) => Ok(item),
        None => fail!("{variable} has no {name}"),
    }
}

/// "<name> is listed" of a scenario about variables; false leaves the words
/// to the other lists.
pub fn variable_listed(world: &mut World, name: &str) -> Outcome<bool> {
    let id = subject(world).0;
    if id != WORK {
        return Ok(false);
    }
    in_variable(world, WORK, name, "variableName")?;
    // What was being typed is saved beside it.
    let value = in_variable(world, WORK, "API_URL", "variableValue")?;
    click_item(world, value)?;
    enter(world)?;
    let saved = saved_instance(world, WORK);
    let names: Vec<String> = saved["environment"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|variable| text(&variable["name"]))
        .collect();
    expect!(
        names.contains(&"API_URL".to_owned()) && names.contains(&name.to_owned()),
        "saved are {}",
        names.join(", ")
    );
    let kept = secret_of(world, &format!("{WORK}/API_URL"));
    expect!(
        kept.as_deref() == Some("https://api.example"),
        "API_URL is saved as {kept:?}"
    );
    Ok(true)
}

/// The user follows the scenario's link, if it has one: from elsewhere in
/// the app, as the model picker's "Open provider setup" goes.
pub fn follow_link(world: &mut World) -> Outcome {
    let instance_id = std::mem::take(&mut world.part::<Fields>().link);
    if instance_id.is_empty() {
        return Ok(());
    }
    if !world.part::<Fields>().already_open {
        world.part::<Shown>().0 = None;
        world.with::<Navigation, _>(|n, engine| n.open(engine, Route::Home))?;
        world.sync()?;
    }
    let mut environment = std::mem::take(&mut world.part::<Fields>().link_on);
    if environment.is_empty() {
        environment = world.mc.environment_id.clone();
    }
    world.dispatch(
        "settings.openResult",
        json!({
            "to": PROVIDERS_SECTION,
            "targetId": format!("provider:{environment}/{instance_id}"),
        }),
    )?;
    page(world)?;
    world.sync()?;
    world.pump()
}

/// "The Providers settings are shown" once an environment went away; false
/// leaves the words to the settings window's own scenarios.
pub fn shown_after_removal(world: &mut World) -> Outcome<bool> {
    if !world.part::<Fields>().chose {
        return Ok(false);
    }
    world.wait_for_with(
        |w| panel(w)["open"] == json!(true) && panel(w)["status"] == json!("ready"),
        |w| {
            format!(
                "the providers to be ready; the panel is {}",
                show(&panel(w))
            )
        },
    )?;
    Ok(true)
}

/// The environment a scenario names: this machine by those words.
pub fn environment_named(world: &World, name: &str) -> String {
    if name == "This machine" {
        world.mc.environment_id.clone()
    } else {
        name.to_owned()
    }
}

/// This machine leaves the cluster the client follows.
fn remove_this_machine(world: &mut World) {
    let id = world.mc.subscribers("shell").first().copied().unwrap_or(0);
    let name = world.mc.name.clone();
    world
        .mc
        .send(&json!({"t": "shell.mc", "id": id, "mc": name, "online": false, "removed": true}));
}

fn editors_open(world: &mut World, ids: &[&str]) -> Outcome<Vec<String>> {
    let brick = page(world)?;
    let mut open = Vec::new();
    for id in ids {
        // An environment lists its own instances only.
        if brick.find(world, &format!("provider_{id}"))?.is_some()
            && on_card(world, &brick, id, "editor")?.is_some()
        {
            open.push((*id).to_owned());
        }
    }
    Ok(open)
}

/// The Codex an environment lists, as `the providers of "..." are shown` reads it.
fn codex_on(environment: &str) -> Value {
    provider(
        "codex",
        "codex",
        &format!("Codex on {environment}"),
        Value::Null,
    )
}

fn seed_several(world: &mut World) -> Outcome {
    for (id, name) in [("codex", "Codex"), ("claudeAgent", "Claude")] {
        seed_instance(
            world,
            id,
            json!({"driver": id, "enabled": true}),
            provider(id, id, name, Value::Null),
        )?;
    }
    Ok(())
}

pub fn register(steps: &mut Steps) {
    // A setting the provider cannot take.
    steps.step(
        "the user is editing a Claude provider instance",
        |world, _, _| {
            // As the claudeAgent manifest declares it.
            seed_setting(
                world,
                "claudeAgent",
                "Claude",
                json!({
                    "key": "autoCompactWindow",
                    "label": "Auto-compact after",
                    "type": "text",
                    "pattern": "^(?:|[1-9][0-9]{5}|1000000)$",
                }),
                Some(json!("300000")),
            )?;
            open_card(world, "claudeAgent")
        },
    );
    steps.step(
        &format!("the user enters an invalid value such as {Q} for the auto-compact window"),
        |world, c, _| {
            let before = writes(world);
            world.part::<Fields>().writes = before;
            enter_setting(world, &c[0])
        },
    );
    steps.step(
        "the field rejects the value and leaves the saved provider configuration unchanged",
        |world, _, _| {
            let (id, key) = subject(world);
            let saved = saved_instance(world, &id)["config"][&key].clone();
            expect!(saved == json!("300000"), "saved is {}", show(&saved));
            let Some(error) = in_field(world, &id, &key, "fieldError")? else {
                fail!("the field says nothing");
            };
            let said = page(world)?.text_of(world, error, "text");
            expect!(
                said == "Auto-compact after cannot be \"300k\".",
                "the field says \"{said}\""
            );
            Ok(())
        },
    );
    steps.step(
        "Claude stays available instead of failing config validation",
        |world, _, _| {
            // The MC never gets a configuration it would refuse.
            let (before, now) = (world.part::<Fields>().writes, writes(world));
            expect!(now == before, "{} settings writes were sent", now - before);
            let offered = picker_instance(world, "claudeAgent");
            expect!(
                offered["models"].as_array().is_some_and(|m| !m.is_empty()),
                "the picker offers {}",
                show(&offered)
            );
            // One it takes is saved, and the refusal goes.
            enter_setting(world, "400000")?;
            let saved = saved_instance(world, "claudeAgent")["config"].clone();
            expect!(
                saved["autoCompactWindow"] == json!("400000"),
                "saved is {}",
                show(&saved)
            );
            expect!(
                in_field(world, "claudeAgent", "autoCompactWindow", "fieldError")?.is_none(),
                "the refusal still shows"
            );
            Ok(())
        },
    );

    // A switch at its default.
    steps.step(
        "a provider setting that is (on|off) by default and currently (on|off|unset)",
        |world, c, _| {
            let stored = match c[1].as_str() {
                "unset" => None,
                state => Some(json!(state == "on")),
            };
            seed_setting(
                world,
                "grok",
                "Grok",
                json!({
                    "key": "telemetry",
                    "label": "Telemetry",
                    "type": "boolean",
                    "default": c[0] == "on",
                }),
                stored,
            )
        },
    );
    steps.step("the user sets it to (on|off)", |world, c, _| {
        let (id, key) = subject(world);
        let Some(item) = in_field(world, &id, &key, "switch")? else {
            fail!("{key} has no switch");
        };
        let brick = page(world)?;
        expect!(
            brick.flag(world, item, "checked") != (c[0] == "on"),
            "the switch is already {}",
            c[0]
        );
        click_item(world, item)?;
        world.sync()?;
        world.sync()
    });
    steps.step(
        "the setting is (no longer stored|stored as off)",
        |world, c, _| {
            let (id, key) = subject(world);
            let wanted = (c[0] == "stored as off").then_some(json!(false));
            world.wait_for_with(
                |w| {
                    saved_instance_peek(w, &id).is_some_and(|saved| {
                        saved["config"].get(&key) == wanted.as_ref()
                            && saved["config"]["binaryPath"] == json!("/opt/bin/agent")
                    })
                },
                |w| {
                    format!(
                        "{key} to be {}; saved is {}",
                        c[0],
                        show(&saved_instance_peek(w, &id).unwrap_or(Value::Null))
                    )
                },
            )
        },
    );

    // A setting entered like a password.
    steps.step(
        "a provider offers a setting that is entered like a password",
        |world, _, _| {
            seed_setting(
                world,
                "grok",
                "Grok",
                json!({"key": "apiToken", "label": "API token", "type": "secret"}),
                None,
            )
        },
    );
    steps.step("the user saves a value for it", |world, _, _| {
        enter_setting(world, "first-token")
    });
    steps.step(
        "the OpenCode instance keeps a stored server password",
        |world, _, _| {
            fake_config(&mut world.mc)
                .secrets
                .insert("opencode/config/serverPassword".into(), "hunter2".into());
            seed_setting(
                world,
                "opencode",
                "OpenCode",
                json!({"key": "serverPassword", "label": "Server password", "type": "secret"}),
                Some(json!(super::settings::SEALED)),
            )?;
            expect!(
                shows_stored(world)?,
                "the password does not show as stored; the card is {}",
                show(&entry(world, "OpenCode"))
            );
            Ok(())
        },
    );
    steps.step("the user clears the server password", |world, _, _| {
        let Some(clear) = in_field(world, "opencode", "serverPassword", "clearField")? else {
            fail!("the password cannot be cleared");
        };
        click_item(world, clear)?;
        world.sync()?;
        world.sync()
    });
    steps.step(
        "the secret stored for the server password is forgotten",
        |world, _, _| {
            let kept = secret_of(world, "opencode/config/serverPassword");
            expect!(kept.is_none(), "it is still kept");
            let saved = saved_instance(world, "opencode")["config"].clone();
            expect!(
                saved.get("serverPassword").is_none(),
                "saved is {}",
                show(&saved)
            );
            Ok(())
        },
    );
    steps.step("the field asks for a new value", |world, _, _| {
        let (id, key) = subject(world);
        expect!(!shows_stored(world)?, "the field shows a stored secret");
        expect!(
            in_field(world, &id, &key, "clearField")?.is_none(),
            "there is still something to clear"
        );
        expect!(
            in_field(world, &id, &key, "input")?.is_some(),
            "there is nothing to enter a value in"
        );
        Ok(())
    });

    // A stored secret's rename.
    steps.step(
        &format!("the user tries to rename it to {Q} without entering a new value"),
        |world, c, _| {
            let before = writes(world);
            world.part::<Fields>().writes = before;
            let name = in_variable(world, WORK, "API_KEY", "variableName")?;
            type_over(world, name, &c[0])?;
            enter(world)
        },
    );
    steps.step(
        "the user tries to make it plain text without entering a new value",
        |world, _, _| {
            let before = writes(world);
            world.part::<Fields>().writes = before;
            let sensitive = in_variable(world, WORK, "API_KEY", "sensitive")?;
            click_item(world, sensitive)?;
            world.sync()?;
            world.sync()
        },
    );
    steps.step(
        "the user cannot until they enter a new value",
        |world, _, _| {
            let saved = saved_instance(world, WORK)["environment"].clone();
            expect!(
                saved
                    == json!([{"name": "API_KEY", "value": "", "sensitive": true, "valueRedacted": true}]),
                "saved is {}",
                show(&saved)
            );
            Ok(())
        },
    );
    steps.step(
        "the user is told to enter a new value to rename it or make it plain text",
        |world, _, _| {
            let brick = page(world)?;
            let Some(notice) = on_card(world, &brick, WORK, "variableNotice")? else {
                fail!("the row says nothing");
            };
            let said = brick.text_of(world, notice, "text");
            expect!(said == TOLD_RENAME, "the row says \"{said}\"");
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} still holds its stored value"),
        |world, c, _| {
            let kept = secret_of(world, &format!("{WORK}/{}", c[0]));
            expect!(
                kept.as_deref() == Some("sk-secret"),
                "{} holds {}",
                c[0],
                if kept.is_some() {
                    "another value"
                } else {
                    "nothing"
                }
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user enters a new value for {Q}"),
        |world, c, _| {
            let value = in_variable(world, WORK, &c[0], "variableValue")?;
            type_over(world, value, "sk-new")?;
            enter(world)?;
            let kept = secret_of(world, &format!("{WORK}/{}", c[0]));
            expect!(
                kept.as_deref() == Some("sk-new"),
                "{} is not stored under its new name",
                c[0]
            );
            Ok(())
        },
    );

    // A variable half typed.
    steps.step(
        &format!("the user is typing a new environment variable {Q} on the instance"),
        |world, c, _| {
            seed_work(world, "Claude Work", Value::Null)?;
            world.part::<Fields>().instance_id = WORK.into();
            open_card(world, WORK)?;
            click_on(world, WORK, "addVariable")?;
            world.pump()?;
            let name = in_variable(world, WORK, "", "variableName")?;
            type_over(world, name, &c[0])?;
            let value = in_variable(world, WORK, &c[0], "variableValue")?;
            type_over(world, value, "https://api.example")?;
            world.sync()
        },
    );
    steps.step(
        &format!("another client saves the variable {Q} on the same instance"),
        |world, c, _| {
            let mut saved = saved_instance(world, WORK);
            if !saved["environment"].is_array() {
                saved["environment"] = json!([]);
            }
            if let Some(environment) = saved["environment"].as_array_mut() {
                environment.push(json!({"name": c[0], "value": "theirs", "sensitive": false}));
            }
            save_elsewhere(
                &mut world.mc,
                "providerInstances",
                json!({WORK: saved}),
                false,
            );
            world.sync()?;
            world.pump()
        },
    );
    steps.step(
        &format!("the row {Q} still holds what the user typed"),
        |world, c, _| {
            let rows = variable_rows(world, WORK)?;
            let typed = rows.iter().find(|(_, name, _)| *name == c[0]);
            expect!(
                typed.is_some_and(|(_, _, value)| value == "https://api.example"),
                "the rows are {:?}",
                rows.iter()
                    .map(|(_, name, value)| (name, value))
                    .collect::<Vec<_>>()
            );
            Ok(())
        },
    );

    // A link to an instance.
    steps.step(
        &format!("the user follows a link to the instance {Q}"),
        |world, c, _| {
            seed_several(world)?;
            seed_work(world, "Claude Work", Value::Null)?;
            world.part::<Fields>().link = c[0].clone();
            Ok(())
        },
    );
    steps.step(
        &format!("the user follows a link to the instance {Q} on {Q}"),
        |world, c, _| {
            // The page has this machine's providers when the link comes.
            seed_several(world)?;
            open_panel(world)?;
            world.wait_for_with(
                |w| panel(w)["status"] == json!("ready"),
                |w| format!("this machine's providers; the panel is {}", show(&panel(w))),
            )?;
            let before = writes(world);
            let fields = world.part::<Fields>();
            fields.link = c[0].clone();
            fields.link_on = c[1].clone();
            fields.writes = before;
            Ok(())
        },
    );
    steps.step(
        "the Providers settings already show this machine's providers",
        |world, _, _| {
            seed_several(world)?;
            open_panel(world)?;
            world.wait_for_with(
                |w| {
                    panel(w)["status"] == json!("ready")
                        && panel(w)["environmentId"] == json!(w.mc.environment_id)
                },
                |w| format!("this machine's providers; the panel is {}", show(&panel(w))),
            )?;
            page(world)?;
            world.part::<Fields>().already_open = true;
            Ok(())
        },
    );
    steps.step(
        &format!("the environment {Q} is connected but has yet to list its providers"),
        |world, c, _| {
            world.mc.join_named(&c[0]);
            world.sync()
        },
    );
    steps.step(&format!("the environment {Q} connects"), |world, c, _| {
        join_environment(world, &c[0], vec![codex_on(&c[0])]);
        world.sync()
    });
    steps.step(&format!("{Q} lists its providers"), |world, c, _| {
        let config = json!({"providers": [codex_on(&c[0])], "settings": {}});
        if let Value::Object(config) = &config {
            fake_config(&mut world.mc)
                .elsewhere
                .insert(c[0].clone(), config.clone());
        }
        send_config(&world.mc, &c[0], json!({"t": "config", "config": config}));
        world.sync()
    });
    steps.step("this machine's providers stay shown", |world, _, _| {
        world.wait_for_with(
            |w| {
                panel(w)["environments"]
                    .as_array()
                    .is_some_and(|rows| rows.len() == 2)
            },
            |w| {
                format!(
                    "the other environment to be offered; the panel is {}",
                    show(&panel(w))
                )
            },
        )?;
        world.sync()?;
        let shown = text(&panel(world)["environmentId"]);
        expect!(shown == world.mc.environment_id, "{shown} is shown");
        Ok(())
    });
    steps.step(
        "no provider instance is open or said to be gone",
        |world, _, _| {
            let open = editors_open(world, &["codex", "claudeAgent"])?;
            expect!(open.is_empty(), "{} opened", open.join(", "));
            let brick = page(world)?;
            expect!(
                brick.find_visible(world, "providerGone")?.is_none(),
                "the page says it is gone"
            );
            Ok(())
        },
    );
    steps.step(
        "that instance no longer exists on this environment",
        |world, _, _| {
            let gone = world.part::<Fields>().link.clone();
            let config = fake_config(&mut world.mc);
            let mut instances = config.settings["providerInstances"].clone();
            if let Some(instances) = instances.as_object_mut() {
                instances.remove(&gone);
            }
            let providers = super::provider_settings::config_providers(world)
                .into_iter()
                .filter(|provider| provider["instanceId"] != json!(gone))
                .collect();
            save_elsewhere(&mut world.mc, "providerInstances", instances, false);
            publish_providers(&mut world.mc, providers);
            let before = writes(world);
            world.part::<Fields>().writes = before;
            world.sync()
        },
    );
    steps.step(
        "the user is told the provider instance is no longer available on this device",
        |world, _, _| {
            let brick = page(world)?;
            let Some(note) = brick.find_visible(world, "providerGone")? else {
                fail!("the page says nothing");
            };
            let said = brick.text_of(world, note, "text");
            expect!(
                said == "That provider instance is no longer available on this device.",
                "the page says \"{said}\""
            );
            Ok(())
        },
    );
    steps.step("no other instance is selected or changed", |world, _, _| {
        let open = editors_open(world, &["codex", "claudeAgent"])?;
        expect!(open.is_empty(), "{} opened", open.join(", "));
        let (before, now) = (world.part::<Fields>().writes, writes(world));
        expect!(now == before, "{} settings writes were sent", now - before);
        Ok(())
    });
    steps.step(&format!("{Q} is shown for editing"), |world, c, _| {
        let open = editors_open(world, &["codex", "claudeAgent", WORK])?;
        expect!(open == [c[0].clone()], "open are {}", open.join(", "));
        let brick = page(world)?;
        expect!(
            brick.find_visible(world, "providerGone")?.is_none(),
            "the page says it is gone"
        );
        Ok(())
    });

    // Which providers show.
    steps.step(
        "the environment has no provider instances",
        |world, _, _| {
            publish_providers(&mut world.mc, Vec::new());
            world.sync()
        },
    );
    steps.step(
        "the user is told no providers are configured",
        |world, _, _| {
            world.wait_for_with(
                |w| panel(w)["title"] == json!("No providers configured"),
                |w| format!("the page to say so; the panel is {}", show(&panel(w))),
            )?;
            let brick = page(world)?;
            expect!(
                brick.shows(world, "No providers configured")?,
                "the page does not show it"
            );
            Ok(())
        },
    );
    steps.step("the environments are still being read", |world, _, _| {
        // Paired for the first time: the MC's snapshot is on its way.
        world.start_unpaired()?;
        world.mc.hold_snapshot = true;
        let before = world.shell_subscriptions();
        world.connect()?;
        world.wait_for("the shell to subscribe", move |w| {
            w.shell_subscriptions() > before
        })?;
        world.told_in_place = Some(Rc::new(|w: &World| vec![text(&panel(w)["description"])]));
        Ok(())
    });
    steps.step(
        "the Providers settings list shows several providers",
        |world, _, _| seed_several(world),
    );
    steps.step(
        "the user clicks empty space inside a provider row",
        |world, _, _| {
            let brick = page(world)?;
            let Some(header) = on_card(world, &brick, "codex", "header")? else {
                fail!("codex has no row");
            };
            // Right of its name and version, left of its buttons.
            let (x, y) = brick.at(world, header, 0.5, 0.5)?;
            world.click_at(x, y)?;
            world.pump()
        },
    );
    steps.step(
        "that provider is selected and its details open",
        |world, _, _| {
            let open = editors_open(world, &["codex", "claudeAgent"])?;
            expect!(open == ["codex"], "open are {}", open.join(", "));
            Ok(())
        },
    );
    steps.step(
        "clicking the provider's enable switch toggles it without stealing row selection",
        |world, _, _| {
            click_on(world, "claudeAgent", "enabled")?;
            world.sync()?;
            world.sync()?;
            let saved = saved_instance(world, "claudeAgent");
            expect!(
                saved["enabled"] == json!(false),
                "saved is {}",
                show(&saved)
            );
            let open = editors_open(world, &["codex", "claudeAgent"])?;
            expect!(open == ["codex"], "open are {}", open.join(", "));
            Ok(())
        },
    );

    // The environment they are of.
    steps.step(
        &format!("the user chose to show the providers of {Q}"),
        |world, c, _| {
            open_panel(world)?;
            let codex = || vec![provider("codex", "codex", "Codex", Value::Null)];
            publish_providers(&mut world.mc, codex());
            super::provider_settings::join_environment(world, &c[0], codex());
            show_environment(world, &c[0])?;
            world.part::<Fields>().chose = true;
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} was removed and this machine is still there"),
        |world, c, _| {
            world.mc.remove(&c[0]);
            world.sync()
        },
    );
    steps.step(
        &format!("{Q} and this machine were removed and {Q} is left"),
        |world, c, _| {
            super::provider_settings::join_environment(
                world,
                &c[1],
                vec![provider("codex", "codex", "Codex", Value::Null)],
            );
            world.sync()?;
            world.mc.remove(&c[0]);
            remove_this_machine(world);
            world.sync()
        },
    );
}
