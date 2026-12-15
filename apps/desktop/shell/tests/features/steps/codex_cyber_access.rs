//! Codex's Cyber Access choice (upstream #27928) on the desktop
//! (features/providers/codex.feature): the MC describes it as a model
//! option from Codex's catalog; the composer shows it with the model's
//! other options and sends the picked program with every turn.

use serde_json::{Value, json};

use crate::expect;
use crate::harness::{Outcome, Steps, show, text};
use crate::steps::composer_brick::composer_brick;
use crate::steps::settings::publish_providers;
use crate::steps::stream::THREAD;
use crate::steps::turn::open_turn_thread;
use crate::world::World;

const LUNA: &str = "gpt-6-luna";
const DAYBREAK_ONLY: &str = "gpt-6-luna-daybreak";
const CUSTOM: &str = "my-codex";

/// The descriptor the MC builds from a catalog model's
/// `availableAccessPrograms.cyber` (HalC2.Codex.Provider): `default` is
/// its current value.
fn cyber(programs: &[(&str, &str)], default: &str) -> Value {
    let options: Vec<Value> = programs
        .iter()
        .map(|(id, label)| {
            let mut option = json!({"id": id, "label": label});
            if *id == default {
                option["isDefault"] = json!(true);
            }
            option
        })
        .collect();
    json!({"id": "cyberAccessProgram", "label": "Cyber Access", "type": "select",
           "options": options, "currentValue": default})
}

fn all_programs() -> Vec<(&'static str, &'static str)> {
    vec![
        ("standard", "Standard"),
        ("daybreakBlue", "Daybreak Blue"),
        ("daybreakRed", "Daybreak Red"),
    ]
}

fn model(slug: &str, name: &str, descriptors: Vec<Value>, custom: bool) -> Value {
    json!({"slug": slug, "name": name, "isCustom": custom,
           "capabilities": {"optionDescriptors": descriptors}})
}

/// Codex as the MC offers it: `with_cyber` false is a login whose Codex
/// config turns the programs off, which the MC lists without the choice.
fn codex(with_cyber: bool) -> Value {
    let choice = |default: &str| {
        if with_cyber {
            vec![cyber(&all_programs(), default)]
        } else {
            vec![]
        }
    };
    json!({"instanceId": "codex", "driver": "codex", "displayName": "Codex",
    "enabled": true, "installed": true, "status": "ready",
    "models": [
        model(LUNA, "GPT-6 Luna", choice("standard"), false),
        model(DAYBREAK_ONLY, "GPT-6 Luna Daybreak", choice("daybreakBlue"), false),
        model("gpt-5.5", "GPT-5.5", vec![], false),
        model(CUSTOM, CUSTOM, vec![], true),
    ]})
}

fn composer(world: &World) -> Value {
    world.state("composer")
}

/// The composer's Cyber Access option, null when it shows none.
fn cyber_shown(world: &World) -> Value {
    composer(world)["options"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|option| option["id"] == json!("cyberAccessProgram"))
        .cloned()
        .unwrap_or(Value::Null)
}

fn pick(world: &mut World, slug: &str) -> Outcome {
    world.dispatch(
        "composer.model.select",
        json!({"instanceId": "codex", "model": slug}),
    )?;
    let want = slug.to_owned();
    world.wait_for_with(
        move |w| composer(w)["selectedModel"] == json!(want),
        |w| format!("the composer to switch; it shows {}", show(&composer(w))),
    )
}

fn shows_cyber(world: &mut World, slug: &str, shown: bool) -> Outcome {
    pick(world, slug)?;
    world.wait_for_with(
        move |w| cyber_shown(w).is_null() != shown,
        move |w| {
            format!(
                "{slug} to {} a Cyber Access choice; the composer shows {}",
                if shown { "show" } else { "hide" },
                show(&composer(w))
            )
        },
    )
}

/// The program each `message.dispatch` (and model switch) sent with.
fn programs_sent(world: &mut World) -> Outcome<Vec<String>> {
    world.sync()?;
    Ok(world
        .mc
        .commands
        .iter()
        .filter(|command| command["type"] == json!("message.dispatch"))
        .map(|command| {
            command["modelSelection"]["options"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|option| option["id"] == json!("cyberAccessProgram"))
                .map(|option| text(&option["value"]))
                .unwrap_or_default()
        })
        .collect())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "a catalog Codex model advertises Daybreak cyber access programs",
        |world, _, _| {
            publish_providers(&mut world.mc, vec![codex(true)]);
            open_turn_thread(world)?;
            composer_brick(world).map(drop)
        },
    );
    steps.step("the user selects that model for a thread", |world, _, _| {
        pick(world, LUNA)
    });
    steps.step(
        "the model controls offer a Cyber Access choice that defaults to Standard unless Daybreak is configured or required",
        |world, _, _| {
            shows_cyber(world, LUNA, true)?;
            let luna = cyber_shown(world);
            let ids: Vec<String> = luna["choices"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|choice| text(&choice["id"]))
                .collect();
            expect!(
                text(&luna["label"]) == "Cyber Access"
                    && ids == ["standard", "daybreakBlue", "daybreakRed"]
                    && luna["value"] == json!("standard"),
                "the Cyber Access choice is {}",
                show(&luna)
            );
            // Required: a model that runs only under Daybreak starts on it.
            shows_cyber(world, DAYBREAK_ONLY, true)?;
            let required = cyber_shown(world);
            expect!(
                required["value"] == json!("daybreakBlue"),
                "the Daybreak-only model's choice is {}",
                show(&required)
            );
            shows_cyber(world, "gpt-5.5", false)?;
            // The user picks a Daybreak program on the thread's model.
            shows_cyber(world, LUNA, true)?;
            world.dispatch(
                "composer.option.set",
                json!({"id": "cyberAccessProgram", "value": "daybreakRed"}),
            )?;
            world.wait_for_with(
                |w| cyber_shown(w)["value"] == json!("daybreakRed"),
                |w| format!("Daybreak Red to be picked; it shows {}", show(&cyber_shown(w))),
            )
        },
    );
    steps.step(
        "each started turn sends the selected cyber access program to Codex",
        |world, _, _| {
            for typed in ["hello", "again"] {
                world.dispatch(
                    "composer.submit",
                    json!({"text": typed, "intent": "foreground"}),
                )?;
                world.sync()?;
            }
            let sent = programs_sent(world)?;
            expect!(
                sent == ["daybreakRed", "daybreakRed"],
                "the turns sent {sent:?}; the MC has {}",
                world.describe_commands()
            );
            let thread = world
                .mc
                .commands
                .iter()
                .filter(|command| command["type"] == json!("message.dispatch"))
                .all(|command| command["threadId"] == json!(THREAD));
            expect!(thread, "a message went to another thread");
            Ok(())
        },
    );
    steps.step(
        "custom models or API-key logins with cyber access disabled do not show the selector",
        |world, _, _| {
            shows_cyber(world, CUSTOM, false)?;
            shows_cyber(world, LUNA, true)?;
            // An API-key login whose Codex config turns the programs off.
            publish_providers(&mut world.mc, vec![codex(false)]);
            world.sync()?;
            world.wait_for_with(
                |w| cyber_shown(w).is_null(),
                |w| {
                    format!(
                        "the choice to go; the composer shows {}",
                        show(&composer(w))
                    )
                },
            )
        },
    );
}
