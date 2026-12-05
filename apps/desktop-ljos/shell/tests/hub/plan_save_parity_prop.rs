//! Saving the open thread's plan to its workspace as a state machine
//! (tst_PlanSaveProp.cpp), against a fake MC that holds every write and
//! answers it, or refuses it, when told. The user saves again and again,
//! sometimes with no path, while writes are under way.
//!
//! What the user is promised: an empty path writes nothing and says so; only
//! one write is under way at a time, and saving meanwhile sends nothing; each
//! write carries the plan whole, ending in one newline, at the path given,
//! trimmed; `planSave` says a save is under way exactly while one is, and
//! counts the writes that went through, so the dialog closes on one and stays
//! open on a refusal; and each answer is told as a toast.

use hal_c2_shell::bridge::Bridge;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{failure, toasts};

const KEY: &str = "env-1:t1";
const ROOT: &str = "/work/p1";
const MARKDOWN: &str = "# Tax line\n\n- add it\n\n\n";
const PATHS: [&str; 4] = ["", "  ", "tax-line.md", " plans/tax.md "];

#[derive(Clone, Debug)]
enum Op {
    Save(usize),
    Answer { refused: bool },
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0..PATHS.len()).prop_map(Op::Save),
        1 => any::<bool>().prop_map(|refused| Op::Answer { refused }),
    ]
}

#[derive(Clone, Debug, Default)]
struct Model {
    saving: bool,
    saved: u64,
    sent: usize,
}

fn hub() -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
        "environment": {"environmentId": "env-1", "label": "Here"}}],
        "rows": [
            ["a", "p1", "project", {"id": "p1", "title": "p1", "workspaceRoot": ROOT}],
            ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "t1"}],
        ]}),
    );
    hub.dispatch("thread.open", json!({"key": KEY}));
    // The plan the thread offers, as the composer publishes it once the
    // agent proposed one.
    Bridge::of(&hub.engine).publish(
        &hub.engine,
        "turn",
        json!({"threadKey": KEY, "plan": {"id": "plan-1", "markdown": MARKDOWN}}),
    );
    hub
}

/// The writes to the workspace so far, as indexes into the MC's calls.
fn writes(hub: &Hub) -> Vec<usize> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .enumerate()
        .filter(|(_, (_, method, _))| method == "projects.writeFile")
        .map(|(i, _)| i)
        .collect()
}

fn held(hub: &Hub) -> Vec<usize> {
    writes(hub)
        .into_iter()
        .filter(|&i| hub.mc.is_pending(i))
        .collect()
}

fn newest_toast(hub: &Hub) -> String {
    toasts(hub)
        .first()
        .map(|(title, _)| title.clone())
        .unwrap_or_default()
}

fn check(model: &Model, hub: &Hub) {
    assert_eq!(writes(hub).len(), model.sent, "{model:?}");
    assert_eq!(held(hub).len(), usize::from(model.saving), "{model:?}");
    let save = hub.published("planSave");
    assert_eq!(save["saving"].as_bool().unwrap_or(false), model.saving);
    assert_eq!(save["saved"].as_u64().unwrap_or(0), model.saved);
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn one_plan_save_at_a_time_each_told_and_counted_only_when_it_went_through(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let hub = hub();
        let mut model = Model::default();
        for op in ops {
            match op {
                Op::Save(at) => {
                    let path = PATHS[at];
                    let before = model.sent;
                    if !path.trim().is_empty() && !model.saving {
                        model.saving = true;
                        model.sent += 1;
                    }
                    hub.dispatch("plan.save", json!({"path": path}));
                    check(&model, &hub);
                    if path.trim().is_empty() {
                        assert_eq!(newest_toast(&hub), "Enter a workspace path");
                    }
                    if model.sent > before {
                        let last = *writes(&hub).last().unwrap();
                        let payload = hub.mc.calls.borrow()[last].2.clone();
                        assert_eq!(payload["cwd"], ROOT);
                        assert_eq!(payload["relativePath"], path.trim());
                        assert_eq!(payload["contents"], "# Tax line\n\n- add it\n");
                    }
                }
                Op::Answer { refused } => {
                    // Only a write under way is answered.
                    if !model.saving {
                        continue;
                    }
                    model.saving = false;
                    let at = held(&hub)[0];
                    let relative = hub.mc.calls.borrow()[at].2["relativePath"].clone();
                    if refused {
                        hub.mc.reply(&hub.engine, at, Err(failure("EACCES: permission denied")));
                    } else {
                        model.saved += 1;
                        hub.mc.reply(&hub.engine, at, Ok(json!({"relativePath": relative})));
                    }
                    check(&model, &hub);
                    assert_eq!(
                        newest_toast(&hub),
                        if refused { "Could not save plan" } else { "Plan saved to workspace" }
                    );
                }
            }
        }
    }
}
