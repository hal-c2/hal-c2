//! The drafts as machines leave the cluster, against a fake MC (ported from
//! desktop-qt's `tst_DraftControllerProp`). The machine joins with a project
//! and leaves, removed from here or from another client; the user writes
//! drafts for it and for this machine, goes home (which lands on the most
//! recent project's draft), attaches files and terminal excerpts to them
//! and removes the machine in Cluster settings, the MC holding each answer
//! to give it before or after it says the machine went. After every step the
//! drafts the user wrote are kept until an answer drops the ones its removal
//! was asked with, unless written in or added to since (even back to the
//! same text), and no empty draft is kept for a machine that went
//! (hal-c2#1589).

use std::collections::BTreeMap;

use hal_c2_shell::controllers::composer;
use hal_c2_shell::controllers::drafts;
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::store;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::count;

const LOCAL: &str = "env-1";
const BOX: &str = "id-b";
const AT: &str = "2026-09-23T09:00:00Z";
/// The machine's project is the most recent, so home lands on its draft.
const LATER: &str = "2026-09-24T09:00:00Z";

#[derive(Clone, Debug)]
enum Op {
    Join,
    Write { on_box: bool, again: bool },
    Attach { excerpt: bool },
    Home,
    Remove,
    Answer,
    Leave,
}

fn ops() -> impl Strategy<Value = Vec<Op>> {
    let op = prop_oneof![
        2 => Just(Op::Join),
        2 => (any::<bool>(), any::<bool>()).prop_map(|(on_box, again)| Op::Write { on_box, again }),
        1 => any::<bool>().prop_map(|excerpt| Op::Attach { excerpt }),
        1 => Just(Op::Home),
        2 => Just(Op::Remove),
        2 => Just(Op::Answer),
        1 => Just(Op::Leave),
    ];
    prop::collection::vec(op, 1..30)
}

fn project(mc: &str, id: &str, at: &str) -> serde_json::Value {
    json!([mc, id, "project", {"id": id, "title": id, "workspaceRoot": format!("/w/{id}"),
        "scripts": [], "createdAt": at, "updatedAt": at}])
}

/// This machine with a project of its own, the cluster open.
fn hub() -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    let mcs = json!([
        {"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": LOCAL, "label": "Laptop"}},
    ]);
    let rows = [project("a", "shop", AT)];
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": mcs, "rows": rows}),
    );
    hub.dispatch("cluster.open", json!({}));
    hub.advance(0);
    hub
}

fn serves(hub: &Hub) -> bool {
    store::with(&hub.engine, |s| s.serves_environment(BOX))
}

#[derive(Default)]
struct Model {
    joined: bool,
    /// The removals the MC has not answered yet.
    asked: usize,
    /// Whether the user wrote a draft on this machine.
    local: bool,
}

/// What the Qt shell kept beside the model: the drafts the user wrote for
/// the machine, and how often each was written in or attached to.
#[derive(Default)]
struct Shell {
    removals: usize,
    /// The machine's drafts as each held removal was asked: how often each
    /// was written in or attached to by then.
    asked: Vec<BTreeMap<String, u32>>,
    /// How often each of the machine's drafts was written in or attached to.
    touched: BTreeMap<String, u32>,
    /// The machine's drafts the user wrote, by id, with what they hold.
    written: BTreeMap<String, String>,
    /// What each of the machine's drafts should hold: its text, and how many
    /// files and excerpts.
    texts: BTreeMap<String, String>,
    carried: BTreeMap<String, usize>,
    writes: u32,
}

impl Shell {
    fn expected(&self, id: &str) -> String {
        format!(
            "{} +{}",
            self.texts.get(id).cloned().unwrap_or_default(),
            self.carried.get(id).copied().unwrap_or(0)
        )
    }
}

/// What the draft holds: its text, and how many files and excerpts it carries.
fn holds(hub: &Hub, id: &str) -> String {
    let text = drafts::draft(&hub.engine, id)
        .map(|d| d.text)
        .unwrap_or_default();
    format!("{text} +{}", composer::carried(&hub.engine, id).len())
}

/// The drafts kept for the environment: their ids, and what they hold.
fn kept(hub: &Hub, environment: &str, written_only: bool) -> BTreeMap<String, String> {
    drafts::all(&hub.engine)
        .into_iter()
        .filter(|d| d.environment_id == environment)
        .map(|d| (d.id.clone(), holds(hub, &d.id)))
        .filter(|(_, held)| !written_only || held != " +0")
        .collect()
}

/// The machine's drafts as they are now, by how often each was touched.
fn doomed(hub: &Hub, shell: &Shell) -> BTreeMap<String, u32> {
    drafts::all(&hub.engine)
        .into_iter()
        .filter(|d| d.environment_id == BOX)
        .map(|d| {
            let touched = shell.touched.get(&d.id).copied().unwrap_or(0);
            (d.id, touched)
        })
        .collect()
}

fn check(hub: &Hub, model: &Model, shell: &Shell) -> Result<(), TestCaseError> {
    hub.advance(0);
    prop_assert_eq!(serves(hub), model.joined);
    prop_assert_eq!(count(hub, "cluster.remove"), shell.removals);
    prop_assert_eq!(kept(hub, LOCAL, true).len(), usize::from(model.local));
    // What the user wrote for the machine is kept, as written.
    prop_assert_eq!(kept(hub, BOX, true), shell.written.clone());
    // No empty draft is kept for a machine that went.
    if !model.joined {
        prop_assert_eq!(kept(hub, BOX, false), shell.written.clone());
    }
    Ok(())
}

fn answer_oldest(hub: &Hub) {
    let index = hub.mc.pending("cluster.remove").expect("a removal is out");
    hub.mc.reply(&hub.engine, index, Ok(json!({"members": []})));
    hub.advance(0);
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    /// What was written for a machine stays until the answer to its removal,
    /// and nothing empty outlives it.
    #[test]
    fn what_was_written_for_a_machine_stays_until_the_answer_to_its_removal_and_nothing_empty_outlives_it(
        ops in ops()
    ) {
        let hub = hub();
        let (mut model, mut shell) = (Model::default(), Shell::default());
        for op in ops {
            match op {
                Op::Join if !model.joined => {
                    model.joined = true;
                    let environment = json!({"t": "shell.environment", "mc": "b",
                        "environment": {"environmentId": BOX, "label": "Build box"}});
                    hub.mc.frame(&hub.engine, "shell", "", environment);
                    hub.advance(0);
                    let row = json!(project("b", "ops", LATER).as_array().unwrap()[1..]);
                    let rows = json!({"t": "shell.rows", "mc": "b", "rows": [row]});
                    hub.mc.frame(&hub.engine, "shell", "", rows);
                    hub.advance(0);
                    prop_assert!(store::with(&hub.engine, |s| s.project("id-b:ops").is_some()));
                }
                Op::Write { on_box, again } if !on_box || model.joined => {
                    let id = if on_box {
                        drafts::start(&hub.engine, BOX, "ops")
                    } else {
                        model.local = true;
                        drafts::start(&hub.engine, LOCAL, "shop")
                    };
                    let id = id.expect("a draft is started");
                    let text = if again {
                        "roll back the deploy".to_owned()
                    } else {
                        shell.writes += 1;
                        format!("roll back the deploy {}", shell.writes)
                    };
                    drafts::set_text(&hub.engine, &id, &text);
                    if on_box {
                        if shell.texts.get(&id) != Some(&text) {
                            *shell.touched.entry(id.clone()).or_default() += 1;
                        }
                        shell.texts.insert(id.clone(), text);
                        let expected = shell.expected(&id);
                        shell.written.insert(id, expected);
                    }
                }
                Op::Attach { excerpt } if model.joined => {
                    let id = drafts::start(&hub.engine, BOX, "ops").expect("a draft is started");
                    hub.advance(0);
                    let composer = hub.published("composer");
                    prop_assert_eq!(composer["target"].as_str(), Some(id.as_str()));
                    let before = composer::carried(&hub.engine, &id).len();
                    if excerpt {
                        hub.dispatch(
                            "composer.terminalContext.add",
                            json!({"text": "deploy failed: exit 1", "terminalId": "term-1",
                                   "terminalLabel": "Terminal 1", "lineStart": 3, "lineEnd": 3}),
                        );
                    } else {
                        hub.dispatch(
                            "composer.attach",
                            json!({"files": [{"name": "notes.md", "mimeType": "text/markdown",
                                              "base64": "IyBOb3Rlcwo="}]}),
                        );
                    }
                    hub.advance(0);
                    prop_assert_eq!(composer::carried(&hub.engine, &id).len(), before + 1);
                    *shell.touched.entry(id.clone()).or_default() += 1;
                    *shell.carried.entry(id.clone()).or_default() += 1;
                    let expected = shell.expected(&id);
                    shell.written.insert(id, expected);
                }
                Op::Home => {
                    hub.with_controller::<Navigation, _>(|n, e| n.open(e, Route::Home));
                    hub.advance(0);
                }
                Op::Remove if model.joined => {
                    model.asked += 1;
                    let then = doomed(&hub, &shell);
                    shell.asked.push(then);
                    hub.dispatch("cluster.remove", json!({"id": BOX}));
                    shell.removals += 1;
                }
                Op::Answer if model.asked > 0 => {
                    model.asked -= 1;
                    let then = shell.asked.remove(0);
                    answer_oldest(&hub);
                    for (id, touched) in &then {
                        if shell.touched.get(id).copied().unwrap_or(0) == *touched {
                            shell.written.remove(id);
                        }
                    }
                    check(&hub, &model, &shell)?;
                    for (id, touched) in &then {
                        let unchanged = shell.touched.get(id).copied().unwrap_or(0) == *touched;
                        prop_assert!(!(drafts::draft(&hub.engine, id).is_some() && unchanged));
                    }
                }
                Op::Leave if model.joined => {
                    model.joined = false;
                    let gone = json!({"t": "shell.mc", "mc": "b", "online": false, "removed": true});
                    hub.mc.frame(&hub.engine, "shell", "", gone);
                    hub.advance(0);
                }
                _ => continue,
            }
            check(&hub, &model, &shell)?;
        }
    }
}
