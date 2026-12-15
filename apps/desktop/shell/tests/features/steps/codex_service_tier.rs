//! Codex's service tiers in the model control (features/providers/codex.feature):
//! the tiers a model lists, each with the MC's description, and the tier
//! Codex's own config sets shown as the one chosen. The fake MC sends the
//! descriptors as the MC builds them (apps/server-ex/lib/hal_c2/codex/provider.ex,
//! `service_tier/1` and `with_configured_tier/2`).
//!
//! Docked, the desktop shows the tiers as the speed segments under the
//! models; the phone, whose options sit in the toolbar, as a chip's menu.
//! The steps follow whichever the composer shows, and the phone's own
//! Givens (phone/codex_service_tier.rs) open its thread on its screens.

use serde_json::{Value, json};

use crate::expect;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::steps::composer_brick::{composer_brick, composer_brick_now};
use crate::steps::composer_model_control::{on_model, open_model_control};
use crate::steps::composer_workspace::{click, part, popup_of};
use crate::world::World;

fn tier(id: &str, label: &str, description: &str, default: bool) -> Value {
    let mut choice = json!({"id": id, "label": label});
    if !description.is_empty() {
        choice["description"] = json!(description);
    }
    if default {
        choice["isDefault"] = json!(true);
    }
    choice
}

fn tier_model(slug: &str, name: &str, tiers: Vec<Value>) -> Value {
    json!({"slug": slug, "name": name, "capabilities": {"optionDescriptors": [
        {"id": "reasoningEffort", "label": "Reasoning", "type": "select", "options": [
            {"id": "low", "label": "Low"}, {"id": "medium", "label": "Medium", "isDefault": true},
            {"id": "high", "label": "High"}]},
        {"id": "serviceTier", "label": "Service Tier", "type": "select", "options": tiers},
    ]}})
}

fn codex(models: Vec<Value>) -> Value {
    json!({"instanceId": "codex", "driver": "codex", "displayName": "Codex", "enabled": true,
           "installed": true, "status": "ready", "models": models})
}

/// Codex with a model listing `listed` beside Standard, as the MC lists
/// it: Ultrafast with its own description.
pub fn listing(listed: &str) -> Vec<Value> {
    let (label, description) = match listed {
        "ultrafast" => ("Ultrafast", "Even faster, more expensive"),
        "fast" => ("Fast", ""),
        other => (other, ""),
    };
    vec![codex(vec![tier_model(
        "gpt-5.5",
        "GPT-5.5",
        vec![
            tier("default", "Standard", "", true),
            tier("fast", "Fast", "", false),
            tier(listed, label, description, false),
        ],
    )])]
}

/// Codex whose own config sets Fast: the MC marks Fast the default of the
/// models that offer it; a model without it keeps its own (Flex here).
pub fn configured_fast() -> Vec<Value> {
    vec![codex(vec![
        tier_model(
            "gpt-5.5",
            "GPT-5.5",
            vec![
                tier("default", "Standard", "", false),
                tier("fast", "Fast", "", true),
            ],
        ),
        tier_model(
            "gpt-5.5-flex",
            "GPT-5.5 Flex",
            vec![
                tier("default", "Standard", "", false),
                tier("flex", "Flex", "", true),
            ],
        ),
    ])]
}

fn tier_value(world: &World) -> String {
    world.state("composer")["options"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|option| option["id"] == json!("serviceTier"))
        .map(|option| text(&option["value"]))
        .unwrap_or_default()
}

/// Whether the composer docks its options in the model control (the
/// desktop) rather than as toolbar chips (the phone).
fn docked(world: &mut World) -> Outcome<bool> {
    let brick = composer_brick(world)?;
    let picker = part(world, "modelPicker")?;
    Ok(brick.flag(world, picker, "controlDocked"))
}

/// Opens the tiers as the composer shows them.
pub fn open_tiers(world: &mut World) -> Outcome {
    if docked(world)? {
        open_model_control(world)?;
        return world.wait_for("the speed segments", |w| {
            composer_brick_now(w)
                .and_then(|b| {
                    let speed = b.find(w, "modelControlSpeed").ok().flatten()?;
                    Some(b.flag(w, speed, "visible"))
                })
                .unwrap_or(false)
        });
    }
    let brick = composer_brick(world)?;
    let chip = part(world, "optionPicker:serviceTier")?;
    let popup = popup_of(&brick, world, chip)?;
    if !brick.flag(world, popup, "visible") {
        click(world, chip)?;
    }
    world.wait_for("the service tier menu to open", move |w| {
        brick.flag(w, popup, "opened")
    })
}

/// The tiers on offer: label, description and whether it is the chosen one.
fn offered(world: &World) -> Vec<(String, String, bool)> {
    let Some(brick) = composer_brick_now(world) else {
        return Vec::new();
    };
    let find = |name: &str| brick.find(world, name).ok().flatten();
    let choices = world.state("composer")["options"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|option| option["id"] == json!("serviceTier"))
        .and_then(|option| option["choices"].as_array().cloned())
        .unwrap_or_default();
    let docked = find("modelPicker").is_some_and(|p| brick.flag(world, p, "controlDocked"));
    let mut shown = Vec::new();
    if docked {
        for choice in &choices {
            let name = format!("modelControlSpeed:{}", text(&choice["id"]));
            let Some(item) = find(&name).filter(|i| brick.flag(world, *i, "visible")) else {
                continue;
            };
            shown.push((
                brick.text_of(world, item, "text"),
                brick.text_of(world, item, "description"),
                brick.flag(world, item, "checked"),
            ));
        }
    } else if let Some(chip) = find("optionPicker:serviceTier") {
        let current = brick.text_of(world, chip, "currentIndex");
        for index in 0..choices.len() {
            let Some(item) = find(&format!("optionPicker:serviceTier/row:{index}")) else {
                continue;
            };
            shown.push((
                brick.text_of(world, item, "text"),
                brick.text_of(world, item, "description"),
                current == index.to_string(),
            ));
        }
    }
    shown
}

fn wait_offered(
    world: &mut World,
    what: &str,
    ok: impl Fn(&[(String, String, bool)]) -> bool,
) -> Outcome {
    world.wait_for_with(
        |w| ok(&offered(w)),
        |w| format!("{what}; the tiers offered are {:?}", offered(w)),
    )
}

/// Points the open thread at `slug`, as another pick of the thread's model
/// would, and waits for the composer to follow.
fn switch_model(world: &mut World, slug: &str) -> Outcome {
    let Some((id, mut row)) = world
        .mc
        .threads
        .iter()
        .find(|(_, row)| row["modelSelection"]["instanceId"] == json!("codex"))
        .map(|(id, row)| (id.clone(), row.clone()))
    else {
        crate::fail!("no thread is on Codex");
    };
    row["modelSelection"] = json!({"instanceId": "codex", "model": slug});
    world.mc.threads.insert(id.clone(), row.clone());
    world.mc.send_row(&id, &row);
    world.sync()?;
    let slug = slug.to_owned();
    world.wait_for_with(
        |w| w.state("composer")["selectedModel"] == json!(slug),
        |w| {
            format!(
                "the composer on {slug}; it shows {}",
                show(&w.state("composer"))
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the selected Codex model lists the {Q} service tier"),
        |world, c, _| on_model(world, listing(&c[0]), "codex", "gpt-5.5"),
    );
    steps.step("the user opens the service tier choices", |world, _, _| {
        open_tiers(world)
    });
    steps.step(
        &format!("{Q} is offered with the description {Q}"),
        |world, c, _| {
            let (label, description) = (c[0].clone(), c[1].clone());
            wait_offered(
                world,
                &format!("{label} to be offered with \"{description}\""),
                |shown| {
                    shown
                        .iter()
                        .any(|(l, d, _)| l.starts_with(&label) && *d == description)
                },
            )
        },
    );
    steps.step(
        "Codex's global config sets the service tier to fast",
        |world, _, _| on_model(world, configured_fast(), "codex", "gpt-5.5"),
    );
    steps.step(
        "the user opens the service tier choices for a model that offers Fast",
        |world, _, _| {
            expect!(
                world.state("composer")["selectedModel"] == json!("gpt-5.5"),
                "the thread is not on the model that offers Fast"
            );
            open_tiers(world)
        },
    );
    steps.step("Fast is shown as selected", |world, _, _| {
        expect!(
            tier_value(world) == "fast",
            "the composer's tier is {}",
            tier_value(world)
        );
        wait_offered(world, "Fast to be the chosen tier", |shown| {
            shown.iter().any(|(l, _, on)| l.starts_with("Fast") && *on)
                && shown.iter().filter(|(_, _, on)| *on).count() == 1
        })
    });
    steps.step(
        "a model that does not offer Fast keeps its own default",
        |world, _, _| {
            switch_model(world, "gpt-5.5-flex")?;
            open_tiers(world)?;
            expect!(
                tier_value(world) == "flex",
                "the composer's tier is {}",
                tier_value(world)
            );
            wait_offered(world, "Flex to be the chosen tier", |shown| {
                shown.iter().any(|(l, _, on)| l.starts_with("Flex") && *on)
                    && !shown.iter().any(|(l, _, _)| l.starts_with("Fast"))
            })
        },
    );
}
