//! Where Claude compacts, on the composer's context meter
//! (features/providers/claude.feature). The MC works out the point from the
//! instance's Auto-compact after, else its CLAUDE_CODE_AUTO_COMPACT_WINDOW,
//! and sends it on the provider thread's contextUsage as
//! `autoCompactThreshold`; the fake MC here does the same with the saved
//! settings, and the meter's details name it.

use serde_json::{Value, json};

use super::context_window;
use super::provider_settings;
use super::settings::{fake_config, save_elsewhere};
use super::stream::{FakeStreams, PROJECT, look_at_thread};
use crate::harness::{Outcome, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const INSTANCE: &str = "claudeAgent";
const WINDOW_VARIABLE: &str = "CLAUDE_CODE_AUTO_COMPACT_WINDOW";
/// The model's own window, larger than any window the scenarios set.
const MODEL_WINDOW: i64 = 1_000_000;
/// What Claude keeps back below its window (HalC2.Claude.Provider).
const BUFFER: i64 = 33_000;

fn saved(world: &mut World) -> Value {
    fake_config(&mut world.mc)
        .settings
        .get("providerInstances")
        .and_then(|instances| instances.get(INSTANCE))
        .cloned()
        .unwrap_or(Value::Null)
}

/// The instance as another client saved it.
fn save(world: &mut World, instance: Value) {
    let mut instances = fake_config(&mut world.mc)
        .settings
        .get("providerInstances")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    instances.insert(INSTANCE.to_owned(), instance);
    save_elsewhere(
        &mut world.mc,
        "providerInstances",
        Value::Object(instances),
        false,
    );
}

fn claude(config: Option<i64>, variable: Option<i64>) -> Value {
    let mut instance = json!({"driver": INSTANCE, "enabled": true});
    if let Some(tokens) = config {
        instance["config"] = json!({"autoCompactWindow": tokens});
    }
    if let Some(tokens) = variable {
        instance["environment"] = json!([{"name": WINDOW_VARIABLE, "value": tokens.to_string()}]);
    }
    instance
}

/// A window Claude takes: 100,000 to 1,000,000 tokens.
fn window(value: &Value) -> Option<i64> {
    let tokens = match value {
        Value::Number(n) => n.as_i64(),
        Value::String(s) => s.trim().parse().ok(),
        _ => None,
    }?;
    (100_000..=MODEL_WINDOW).contains(&tokens).then_some(tokens)
}

/// Where the MC says Claude compacts for the saved instance: the setting,
/// else the variable, short of Claude's buffer, when below the model's window.
fn compacts_at(world: &mut World) -> Option<i64> {
    let instance = saved(world);
    let variable = instance["environment"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|row| row["name"] == json!(WINDOW_VARIABLE))
        .map(|row| row["value"].clone())
        .unwrap_or(Value::Null);
    let tokens = window(&instance["config"]["autoCompactWindow"]).or_else(|| window(&variable))?;
    (tokens < MODEL_WINDOW).then_some(tokens - BUFFER)
}

/// Claude reports its context window, with the MC's compaction point.
fn look(world: &mut World) -> Outcome {
    if world
        .mc
        .peek::<FakeStreams>()
        .is_none_or(|fake| fake.thread.is_empty())
    {
        look_at_thread(world, PROJECT)?;
    }
    let mut usage = json!({"usedTokens": 120_000, "maxTokens": MODEL_WINDOW});
    if let Some(threshold) = compacts_at(world) {
        usage["autoCompactThreshold"] = json!(threshold);
    }
    context_window::report_with_meter(world, usage)
}

/// "617,000"
fn grouped(tokens: i64) -> String {
    let digits = tokens.to_string();
    let mut out = String::new();
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && (digits.len() - index).is_multiple_of(3) {
            out.push(',');
        }
        out.push(digit);
    }
    out
}

/// The meter's details name where Claude compacts.
fn expect_marker(world: &mut World, tokens: i64) -> Outcome {
    let wanted = format!("Compacts automatically at {} tokens.", grouped(tokens));
    context_window::open_details(world)?;
    let said = context_window::details_text(world, "contextWindowCompactsAt")?;
    expect!(
        said.as_deref() == Some(wanted.as_str()),
        "the meter to say \"{wanted}\"; it says {said:?}"
    );
    Ok(())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "Claude is set to compact the conversation at ([\\d,]+) tokens on a model with a larger window",
        |world, c, _| {
            let tokens: i64 = c[0].replace(',', "").parse().unwrap_or(0);
            save(world, claude(Some(tokens), None));
            Ok(())
        },
    );
    steps.step(
        "Auto-compact after is blank and CLAUDE_CODE_AUTO_COMPACT_WINDOW is (\\d+)",
        |world, c, _| {
            save(world, claude(None, c[0].parse().ok()));
            Ok(())
        },
    );
    steps.step(
        "CLAUDE_CODE_AUTO_COMPACT_WINDOW is (\\d+)",
        |world, c, _| {
            save(world, claude(None, c[0].parse().ok()));
            Ok(())
        },
    );
    steps.step(
        "the user (?:looks at the context meter|checks Claude's context meter)",
        |world, _, _| look(world),
    );
    steps.step(
        "it says the conversation compacts at about ([\\d,]+) tokens",
        |world, c, _| {
            let tokens: i64 = c[0].replace(',', "").parse().unwrap_or(0);
            expect_marker(world, tokens)
        },
    );
    steps.step(
        "the compaction marker uses the (\\d+) token window",
        |world, c, _| {
            let tokens: i64 = c[0].parse().unwrap_or(0);
            expect_marker(world, tokens - BUFFER)
        },
    );
    steps.step(
        "the user sets Auto-compact after to (\\d+) and starts Claude",
        |world, c, _| {
            let instance = saved(world);
            provider_settings::seed_instance(
                world,
                INSTANCE,
                instance,
                provider_settings::provider(INSTANCE, INSTANCE, "Claude", Value::Null),
            )?;
            world.dispatch(
                "providerSettings.field",
                json!({"instanceId": INSTANCE, "key": "autoCompactWindow", "value": c[0]}),
            )?;
            let wanted = c[0].clone();
            world.wait_for_with(
                move |w| {
                    let found =
                        w.mc.peek::<super::settings::FakeConfig>()
                            .and_then(|config| config.settings.get("providerInstances"))
                            .and_then(|instances| instances.get(INSTANCE))
                            .map(|saved| saved["config"]["autoCompactWindow"].clone())
                            .unwrap_or(Value::Null);
                    window(&found).map(|tokens| tokens.to_string()) == Some(wanted.clone())
                },
                |w| {
                    format!(
                        "Auto-compact after to be saved; the panel is {}",
                        show(&w.state("providerSettings"))
                    )
                },
            )?;
            look(world)
        },
    );
    steps.step(
        "Claude and the context meter both use (\\d+) tokens",
        |world, c, _| {
            let tokens: i64 = c[0].parse().unwrap_or(0);
            let instance = saved(world);
            let setting = window(&instance["config"]["autoCompactWindow"]);
            if setting != Some(tokens) {
                fail!(
                    "Claude to be set to compact after {tokens} tokens; its saved setting is {}",
                    text(&instance["config"]["autoCompactWindow"])
                );
            }
            expect_marker(world, tokens - BUFFER)
        },
    );
}
