//! What the clients show of OpenCode's own behaviour
//! (features/providers/opencode.feature): a resumed call to a child that
//! reports its own result, and the saved models OpenCode keeps offering while
//! its startup probe lists none. The MC's side is apps/server-ex acp.ex and
//! native_subagent.ex.

use serde_json::{Value, json};

use super::settings::publish_providers;
use super::stream::{
    FakeStreams, PROJECT, THREAD, add_item, describe, iso, look_at_thread, now, role, set,
    settle_run, start_run,
};
use super::timeline::rows_of;
use crate::expect;
use crate::harness::{Outcome, Steps, show, text};
use crate::world::World;

/// OpenCode's two calls to the same child: the first, whose completion
/// report was lost, and the call that resumed it.
const CALLS: [(&str, &str); 2] = [("call-1", "First answer."), ("task-2", "Second answer.")];

/// The models OpenCode listed before the MC restarted.
const SAVED: [(&str, &str); 2] = [
    ("openai/gpt-5", "OpenAI/GPT-5"),
    ("anthropic/claude-sonnet-4", "Anthropic/Claude Sonnet 4"),
];

/// A call of the running turn to OpenCode's child, as native_subagent.ex
/// records it: the subagent and the item that shows it.
fn call(world: &mut World, id: &str) -> Outcome {
    let thread = THREAD;
    let run = world.mc.part::<FakeStreams>().run.clone();
    set(
        world,
        "subagent",
        id,
        json!({"id": id, "threadId": thread, "runId": run, "origin": "provider_native",
               "driver": "opencode", "providerInstanceId": "opencode",
               "childThreadId": format!("thread-{id}"), "nativeTaskRef": {"nativeId": id},
               "title": "Tax tests", "prompt": "write the tax tests", "status": "running",
               "result": null, "startedAt": iso(now()), "updatedAt": iso(now())}),
    )?;
    add_item(
        world,
        "subagent",
        json!({"id": format!("turn-item:subagent:{id}"), "subagentId": id, "nodeId": id,
               "origin": "provider_native", "childThreadId": format!("thread-{id}"),
               "title": "Tax tests", "prompt": "write the tax tests", "result": null,
               "status": "running"}),
    )?;
    Ok(())
}

fn finish(world: &mut World, id: &str, result: &str) -> Outcome {
    let fields = json!({"status": "completed", "result": result, "completedAt": iso(now())});
    set(world, "subagent", id, fields.clone())?;
    set(
        world,
        "turn-item",
        &format!("turn-item:subagent:{id}"),
        fields,
    )
}

fn opencode(status: &str, message: &str) -> Value {
    let models: Vec<Value> = SAVED
        .iter()
        .map(|(slug, name)| json!({"slug": slug, "name": name}))
        .collect();
    json!({"instanceId": "opencode", "driver": "opencode", "displayName": "OpenCode",
           "enabled": true, "installed": true, "status": status, "message": message,
           "models": models})
}

fn picker_entry(world: &World) -> Value {
    world.state("modelPicker")["instances"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|entry| entry["instanceId"] == json!("opencode"))
        .cloned()
        .unwrap_or(Value::Null)
}

pub fn register(steps: &mut Steps) {
    // A resumed call's own report (upstream pingdotgg/t3code#36386).
    steps.step(
        "the completion report for an earlier call to the same child was lost",
        |world, _, _| {
            look_at_thread(world, PROJECT)?;
            start_run(world, 30, "running")?;
            call(world, CALLS[0].0)?;
            // The agent calls the child again in a turn of its own.
            start_run(world, 10, "running")?;
            call(world, CALLS[1].0)?;
            world.dispatch("rightPanel.add", json!({"kind": "agents"}))?;
            world.sync()
        },
    );
    steps.step("the resumed child reports its result", |world, _, _| {
        // The MC closes the earlier call with the answer its run gave, and
        // the resumed call with its own.
        for (id, result) in CALLS {
            finish(world, id, result)?;
        }
        settle_run(world, "completed", 10)?;
        world.sync()
    });
    steps.step(
        "both calls leave the running list and the resumed call shows its own result",
        |world, _, _| {
            let wanted: Vec<String> = CALLS.iter().map(|(_, r)| (*r).to_owned()).collect();
            world.wait_for_with(
                |w| {
                    let rows = rows_of(w, "subagent").unwrap_or_default();
                    rows.len() == 2
                        && rows
                            .iter()
                            .map(|row| text(&role(w, *row, "text")))
                            .collect::<Vec<_>>()
                            == wanted
                },
                |w| format!("both calls with their own results; {}", describe(w)),
            )?;
            super::agents::expect_finished(world, &wanted)
        },
    );

    // Saved models through an empty startup probe (upstream pingdotgg/t3code#33640).
    steps.step(
        "the MC restarts with a saved list of OpenCode models",
        |world, _, _| {
            look_at_thread(world, PROJECT)?;
            publish_providers(&mut world.mc, vec![opencode("ready", "")]);
            world.sync()
        },
    );
    steps.step(
        "OpenCode is running but reports no models yet",
        |world, _, _| {
            // What the restarted MC sends (acp.ex): a warning, and the models
            // OpenCode listed before.
            publish_providers(
                &mut world.mc,
                vec![opencode(
                    "warning",
                    "OpenCode has not listed its models yet. The models it listed before are offered meanwhile.",
                )],
            );
            world.sync()?;
            world.wait_for_with(
                |w| picker_entry(w)["status"] == json!("warning"),
                |w| format!("the warning in the picker; it shows {}", show(&picker_entry(w))),
            )
        },
    );
    steps.step(
        "the user can still choose the saved models",
        |world, _, _| {
            let entry = picker_entry(world);
            let offered: Vec<(String, String)> = entry["models"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|model| (text(&model["slug"]), text(&model["name"])))
                .collect();
            let saved: Vec<(String, String)> = SAVED
                .iter()
                .map(|(slug, name)| ((*slug).to_owned(), (*name).to_owned()))
                .collect();
            expect!(
                entry["isAvailable"] == json!(true) && offered == saved,
                "the picker offers {}",
                show(&entry)
            );
            for (slug, _) in SAVED {
                world.dispatch(
                    "composer.model.select",
                    json!({"instanceId": "opencode", "model": slug}),
                )?;
                world.wait_for_with(
                    |w| {
                        let shown = w.state("composer");
                        shown["selectedInstanceId"] == json!("opencode")
                            && shown["selectedModel"] == json!(slug)
                    },
                    |w| {
                        format!(
                            "the composer on {slug}; it shows {}",
                            show(&w.state("composer"))
                        )
                    },
                )?;
            }
            // A turn runs on the model chosen last.
            let before = world.mc.commands.len();
            world.dispatch(
                "composer.submit",
                json!({"text": "next turn", "intent": "foreground"}),
            )?;
            world.wait_for_with(
                |w| {
                    w.mc.commands[before..].iter().any(|c| {
                        c["type"] == json!("message.dispatch")
                            && c["modelSelection"]["instanceId"] == json!("opencode")
                            && c["modelSelection"]["model"] == json!(SAVED[1].0)
                    })
                },
                |w| {
                    format!(
                        "a turn on {}; the MC has {}",
                        SAVED[1].0,
                        w.describe_commands()
                    )
                },
            )
        },
    );
}
