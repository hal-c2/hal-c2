//! A first message sent to several models at once is placed as one thread
//! is (upstream #35658): the MC is asked once, at the send, of every agent
//! the message runs on, and every model's thread starts where it answered,
//! or where the user picked when it refuses, names a machine this shell
//! cannot reach, or takes too long. Nothing launches before then, and a
//! second send meanwhile asks nothing.

use hal_c2_shell::controllers::drafts;
use hal_c2_shell::controllers::workspace::{self, Checkout};
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::{Value as Json, json};

use crate::Hub;

const PLACE: &str = "hal-c2.placeThread";
const LAUNCH: &str = "orchestration.launchThread";
/// Longer than the shell waits for the MC's choice (`PLACEMENT_WAIT_MS`).
const PAST_THE_WAIT: u64 = 3_001;
const AT: &str = "2026-01-01T00:00:00Z";

fn project(mc: &str, id: &str) -> Json {
    json!([mc, id, "project", {"id": id, "title": id, "workspaceRoot": format!("/w/{id}"),
        "scripts": [], "createdAt": AT, "updatedAt": AT}])
}

/// This machine (`env-1`) and `box` (`id-b`), each with a checkout `p1`; a
/// draft on this machine's, on branch `main`, for Codex and Claude, in a
/// new worktree, or (`root`) in the checkout itself.
fn written(root: bool) -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    let mcs = json!([
        {"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Laptop"}},
        {"mc": "b", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "id-b", "label": "box"}},
    ]);
    let rows = [("a", "p1"), ("b", "p1")].map(|(mc, id)| project(mc, id));
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": mcs, "rows": rows}),
    );
    let providers: Vec<Json> = [("codex", "gpt-a"), ("claudeAgent", "opus")]
        .iter()
        .map(|(instance, model)| {
            json!({"instanceId": instance, "driver": instance, "enabled": true,
                   "installed": true, "status": "ready",
                   "models": [{"slug": model, "name": model}]})
        })
        .collect();
    hub.mc.frame(
        &hub.engine,
        "config",
        "",
        json!({"t": "config", "config": {
            "availableEditors": [], "keybindingRules": [], "providers": providers}}),
    );
    let id = drafts::start(&hub.engine, "env-1", "p1").unwrap();
    assert_eq!(hub.published("composer")["target"], id.as_str());
    crate::workspace::snapshot(&hub, "main", json!(null));
    // Left to balancing: a new worktree, off the checkout's branch.
    let checkout = Checkout {
        env_mode: if root { "local" } else { "worktree" }.into(),
        ..Checkout::default()
    };
    // Choosing a second model puts the draft in a new worktree, so a draft
    // left in its checkout is set after the choice.
    if !root {
        workspace::set_checkout(&hub.engine, &id, checkout.clone());
    }
    hub.dispatch(
        "composer.model.select",
        json!({"instanceId": "codex", "model": "gpt-a"}),
    );
    hub.dispatch(
        "composer.model.multiple.toggle",
        json!({"instanceId": "claudeAgent", "model": "opus"}),
    );
    if root {
        workspace::set_checkout(&hub.engine, &id, checkout);
    }
    hub.dispatch(
        "composer.text.set",
        json!({"target": id, "text": "two models", "cursor": 10}),
    );
    hub.advance(0);
    hub
}

#[derive(Debug, Clone)]
enum Step {
    /// The user sends (again).
    Submit,
    /// The MC answers the oldest unanswered placement with a machine:
    /// `id-b`, this one, or one this shell does not know.
    Answer(&'static str),
    /// The MC refuses the oldest unanswered placement.
    Refuse,
    /// Time passes beyond the wait.
    Wait,
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        Just(Step::Submit),
        prop_oneof![Just("id-b"), Just("env-1"), Just("gone")].prop_map(Step::Answer),
        Just(Step::Refuse),
        Just(Step::Wait),
    ]
}

/// What the user should see happen.
#[derive(Debug, Default)]
struct Model {
    asked: usize,
    /// A placement call the MC has not answered.
    unanswered: bool,
    /// The send waits for the choice.
    placing: bool,
    /// Where the threads were launched, once they were.
    on: Option<&'static str>,
}

fn calls(hub: &Hub, method: &str) -> Vec<(String, Json)> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, m, _)| m == method)
        .map(|(on, _, payload)| (on.clone(), payload.clone()))
        .collect()
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn every_models_thread_starts_where_the_mc_chose_at_the_send(
        root in any::<bool>(),
        steps in proptest::collection::vec(step(), 1..12),
    ) {
        let hub = written(root);
        let mut model = Model::default();
        for step in steps {
            match step {
                Step::Submit => {
                    hub.dispatch("composer.submit", json!({}));
                    if !model.placing && model.on.is_none() {
                        model.asked += 1;
                        model.unanswered = true;
                        model.placing = true;
                    }
                }
                Step::Answer(_) | Step::Refuse if !model.unanswered => {}
                Step::Answer(machine) => {
                    let pick = json!({"environmentId": machine, "projectId": "p1"});
                    hub.mc.answer(&hub.engine, PLACE, Ok(pick));
                    model.unanswered = false;
                    if model.placing {
                        model.placing = false;
                        model.on = Some(if machine == "gone" { "env-1" } else { machine });
                    }
                }
                Step::Refuse => {
                    hub.mc.answer(&hub.engine, PLACE, Err(McError::new("no")));
                    model.unanswered = false;
                    if model.placing {
                        model.placing = false;
                        model.on = Some("env-1");
                    }
                }
                Step::Wait => {
                    if model.placing {
                        model.placing = false;
                        model.on = Some("env-1");
                    }
                }
            }
            hub.advance(if matches!(step, Step::Wait) { PAST_THE_WAIT } else { 0 });

            let asked = calls(&hub, PLACE);
            prop_assert_eq!(asked.len(), model.asked, "placements asked");
            for (_, payload) in &asked {
                let mut agents: Vec<&str> = payload["instanceIds"]
                    .as_array()
                    .map(|ids| ids.iter().filter_map(Json::as_str).collect())
                    .unwrap_or_default();
                agents.sort_unstable();
                prop_assert_eq!(agents, vec!["claudeAgent", "codex"]);
            }
            prop_assert_eq!(hub.mc.pending(PLACE).is_some(), model.unanswered);
            let launches = calls(&hub, LAUNCH);
            match model.on {
                None => prop_assert!(launches.is_empty(), "launched before the choice"),
                Some(on) => {
                    prop_assert_eq!(launches.len(), 2, "one launch per model");
                    for (machine, launch) in &launches {
                        prop_assert_eq!(machine.as_str(), on);
                        prop_assert_eq!(&launch["projectId"], &json!("p1"));
                        // A checkout's branch may be local to its machine: on
                        // another, the base gives way to the default branch.
                        let base = if root && on != "env-1" {
                            json!({"type": "worktree", "baseRef": "main", "fallbackBase": true})
                        } else {
                            json!({"type": "worktree", "baseRef": "main"})
                        };
                        prop_assert_eq!(&launch["workspaceStrategy"], &base);
                    }
                }
            }
        }
    }
}
