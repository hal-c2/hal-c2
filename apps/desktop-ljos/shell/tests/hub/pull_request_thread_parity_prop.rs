//! `pullRequestThread`'s dialog as a state machine over what the user does
//! with it: opening it, typing (resolved once the typing pauses) or
//! submitting a reference, letting the MC answer, choosing local or worktree,
//! and cancelling (ported from desktop-qt's tst_PullRequestThreadProp.cpp).
//! Only Settle and Prepared let the MC's replies in, so a reply to a
//! reference the field no longer names arrives late and must be dropped: the
//! pull request shown is always the one the field names, and what is being
//! prepared cannot be left or replaced.

use hal_c2_shell::controllers::pull_request_thread::parse_reference;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::workspace::on_thread;

const RESOLVE: &str = "git.resolvePullRequest";
const PREPARE: &str = "git.preparePullRequestThread";
const LAUNCH: &str = "orchestration.launchThread";
/// "9999" is a pull request the host does not have, and 7 one the MC cannot prepare.
const TEXTS: [&str; 6] = ["", "42", "#42", "gh pr checkout 7", "tax", "9999"];
const MISSING: &str = "GitHub has no pull request #9999.";

fn number_of(reference: &str) -> i64 {
    let digits: String = reference
        .chars()
        .rev()
        .take_while(char::is_ascii_digit)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    digits.parse().unwrap_or(0)
}

#[derive(Clone, Debug)]
enum Op {
    Open,
    Edit(&'static str),
    Resolve(&'static str),
    Settle,
    Start(&'static str),
    Prepared,
    Cancel,
}

fn op() -> impl Strategy<Value = Op> {
    let text = prop::sample::select(TEXTS.to_vec());
    prop_oneof![
        2 => Just(Op::Open),
        2 => text.clone().prop_map(Op::Edit),
        1 => text.prop_map(Op::Resolve),
        2 => Just(Op::Settle),
        1 => prop::sample::select(vec!["local", "worktree"]).prop_map(Op::Start),
        1 => Just(Op::Prepared),
        1 => Just(Op::Cancel),
    ]
}

#[derive(Clone, Debug, Default)]
struct Model {
    /// Empty while closed.
    step: &'static str,
    text: String,
    reference: String,
    error: String,
    mode: String,
    number: i64,
}

const ASK_EMPTY: &str = "Paste a pull request URL, checkout command, or enter 123 / #123.";
const ASK_WORDS: &str = "Use a pull request URL, checkout command, 123, or #123.";

impl Model {
    /// What the field's text names, as the controller takes it.
    fn name(&mut self, typed: &str) {
        self.text = typed.to_owned();
        self.number = 0;
        match parse_reference(typed) {
            None => {
                self.step = "ask";
                self.reference.clear();
                self.error = if typed.trim().is_empty() {
                    ASK_EMPTY
                } else {
                    ASK_WORDS
                }
                .into();
            }
            Some(named) => {
                self.step = "resolving";
                self.reference = named;
                self.error.clear();
            }
        }
    }

    fn editable(&self) -> bool {
        !self.step.is_empty() && self.step != "starting"
    }

    fn apply(&mut self, op: &Op) {
        match *op {
            Op::Open => {
                if self.step != "starting" {
                    *self = Model {
                        step: "ask",
                        ..Model::default()
                    };
                }
            }
            Op::Edit(text) => {
                if !self.editable() || text == self.text {
                    return;
                }
                if parse_reference(text).as_deref() == Some(self.reference.as_str())
                    && self.step == "choose"
                {
                    self.text = text.to_owned();
                    return;
                }
                self.name(text);
            }
            Op::Resolve(text) => {
                if self.editable() {
                    self.name(text);
                }
            }
            Op::Settle => {
                if self.reference == "9999" {
                    self.step = "ask";
                    self.error = MISSING.into();
                } else {
                    self.step = "choose";
                    self.number = number_of(&self.reference);
                }
            }
            Op::Start(mode) => {
                if self.step == "choose" {
                    self.step = "starting";
                    self.mode = mode.to_owned();
                    self.error.clear();
                }
            }
            Op::Prepared => {
                if self.number == 7 {
                    self.step = "choose";
                    self.error = "Failed to prepare pull request thread.".into();
                } else {
                    *self = Model::default();
                }
            }
            Op::Cancel => {
                if self.step != "starting" {
                    *self = Model::default();
                }
            }
        }
    }
}

fn dialog(hub: &Hub) -> Json {
    hub.published("pullRequestThread")
}

fn resolved(number: i64) -> Json {
    json!({"pullRequest": {"number": number, "title": "Add tax to the cart",
        "url": format!("https://github.com/acme/shop/pull/{number}"),
        "baseBranch": "main", "headBranch": "feature/tax", "state": "open"}})
}

/// The MC answers every resolve it holds, oldest first: the stale ones
/// first, which the dialog drops.
fn settle(hub: &Hub) {
    // The pause after typing has passed.
    hub.advance(450);
    while let Some(index) = hub.mc.pending(RESOLVE) {
        let reference = hub.mc.calls.borrow()[index].2["reference"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        let result = if reference == "9999" {
            Err(McError::new(MISSING))
        } else {
            Ok(resolved(number_of(&reference)))
        };
        hub.mc.reply(&hub.engine, index, result);
    }
}

fn prepared(hub: &Hub, number: i64) {
    let index = hub
        .mc
        .pending(PREPARE)
        .expect("a checkout is being prepared");
    if number == 7 {
        hub.mc.reply(&hub.engine, index, Err(McError::new("")));
        return;
    }
    hub.mc.reply(
        &hub.engine,
        index,
        Ok(json!({"branch": "feature/tax", "worktreePath": null, "isOnPullRequestHead": true})),
    );
    let launch = hub.mc.pending(LAUNCH).expect("the thread is launched");
    hub.mc.reply(&hub.engine, launch, Ok(Json::Null));
}

fn check(model: &Model, hub: &Hub) {
    let shown = dialog(hub);
    assert_eq!(shown.is_null(), model.step.is_empty(), "{shown}");
    if model.step.is_empty() {
        return;
    }
    assert_eq!(shown["step"], model.step, "{shown}");
    assert_eq!(shown["text"], model.text, "{shown}");
    assert_eq!(shown["reference"], model.reference, "{shown}");
    assert_eq!(shown["error"], model.error, "{shown}");
    assert_eq!(
        shown["mode"],
        if model.step == "starting" {
            model.mode.as_str()
        } else {
            ""
        },
        "{shown}"
    );
    assert_eq!(shown["pullRequest"].is_null(), model.number == 0, "{shown}");
    if model.number != 0 {
        assert_eq!(shown["pullRequest"]["number"], model.number, "{shown}");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn the_pull_request_shown_is_the_one_the_field_names_and_a_checkout_is_not_left(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let hub = on_thread("main", None);
        let mut model = Model::default();
        for op in ops {
            // The MC answers what is held: nothing to settle or prepare otherwise.
            match op {
                Op::Settle if model.step != "resolving" => continue,
                Op::Prepared if model.step != "starting" => continue,
                _ => {}
            }
            let before = model.clone();
            model.apply(&op);
            match &op {
                Op::Open => hub.dispatch("pullRequestThread.open", json!({})),
                Op::Edit(text) => hub.dispatch("pullRequestThread.edit", json!({"reference": text})),
                Op::Resolve(text) => hub.dispatch("pullRequestThread.resolve", json!({"reference": text})),
                Op::Settle => settle(&hub),
                Op::Start(mode) => hub.dispatch("pullRequestThread.start", json!({"mode": mode})),
                Op::Prepared => prepared(&hub, before.number),
                Op::Cancel => hub.dispatch("pullRequestThread.cancel", json!({})),
            }
            check(&model, &hub);
            if matches!(op, Op::Prepared) {
                // Back to the thread in the project, as a started thread moves the window away.
                hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
            }
        }
    }
}
