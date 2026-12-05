//! The options each model keeps in the composer (select_model, set_option,
//! selection), against a fake MC: the effort a model shows is the last one
//! set or sent for it on this device, else the one its thread (or, for a new
//! thread, the project) saved with it, else the provider's default, whatever
//! is picked in between and however the provider's model list changes. A
//! thread shows its own selection whether or not its account can run a turn.
//! A new thread's account that cannot hands what it shows to another account
//! of its driver that lists the model, failing that the first provider that
//! can run. What a target shows never names a model under another provider.
//! desktop-qt's tst_ComposerOptionsProp.cpp.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::atomic::{AtomicU32, Ordering};

use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::{DISPATCH, launch_in};
use crate::workspace::{AT, clustered, project, shell};

const TARGETS: [&str; 3] = ["t1", "t2", "draft"];
const MODELS: [&str; 3] = ["gpt-a", "gpt-b", "claude-a"];
const EFFORTS: [&str; 2] = ["low", "high"];
/// In the order the composer lists them: Codex's default account, a second
/// Codex account, then Claude. The second account stays ready, so some
/// provider always can run.
const INSTANCES: [&str; 3] = ["codex", "codexTeam", "claudeAgent"];
const FLAKY: [&str; 2] = ["codex", "claudeAgent"];

fn driver_of(instance: &str) -> &'static str {
    if instance == "claudeAgent" {
        "claudeAgent"
    } else {
        "codex"
    }
}

/// What an instance lists: the second account never lists `gpt-x`, the model
/// that comes and goes.
fn models_of(instance: &str, extra: bool) -> Vec<&'static str> {
    if instance == "claudeAgent" {
        return vec!["claude-a"];
    }
    let mut slugs = vec!["gpt-a", "gpt-b"];
    if extra && instance == "codex" {
        slugs.insert(0, "gpt-x");
    }
    slugs
}

fn selection_of(instance: &str, model: &str, effort: &str) -> Json {
    json!({"instanceId": instance, "model": model,
        "options": [{"id": "effort", "value": effort}]})
}

fn effort_descriptor() -> Json {
    let choices: Vec<Json> = EFFORTS
        .iter()
        .map(|level| json!({"id": level, "label": level, "isDefault": *level == EFFORTS[0]}))
        .collect();
    json!({"id": "effort", "label": "Effort", "type": "select", "options": choices,
        "currentValue": EFFORTS[0]})
}

/// An instance that is down still lists its models, as one whose sign-in
/// lapsed does.
fn providers(extra: bool, down: &BTreeSet<&str>) -> Json {
    let list: Vec<Json> = INSTANCES
        .iter()
        .map(|instance| {
            let models: Vec<Json> = models_of(instance, extra)
                .into_iter()
                .map(|slug| {
                    json!({"slug": slug, "name": slug,
                        "capabilities": {"optionDescriptors": [effort_descriptor()]}})
                })
                .collect();
            json!({"instanceId": instance, "driver": driver_of(instance), "enabled": true,
                "installed": true,
                "status": if down.contains(instance) { "error" } else { "ready" },
                "models": models})
        })
        .collect();
    Json::Array(list)
}

/// A model selection; no effort means it carries no options, so the
/// provider's default shows.
#[derive(Clone, Debug, PartialEq)]
struct Sel {
    instance: &'static str,
    model: &'static str,
    effort: Option<&'static str>,
}

#[derive(Clone)]
struct Model {
    open: &'static str,
    /// By target, once a pick or a change has set it.
    picked: BTreeMap<&'static str, Sel>,
    /// The thread's saved selection, or the project's default.
    base: BTreeMap<&'static str, Sel>,
    /// The effort last set or sent, by instance and model.
    kept: BTreeMap<(&'static str, &'static str), &'static str>,
    /// Instances that cannot run a turn.
    down: BTreeSet<&'static str>,
    extra: bool,
}

impl Model {
    fn new() -> Model {
        let sel = |instance, model| Sel {
            instance,
            model,
            effort: Some("high"),
        };
        Model {
            open: "t1",
            picked: BTreeMap::new(),
            base: BTreeMap::from([
                ("t1", sel("codex", "gpt-a")),
                ("t2", sel("claudeAgent", "claude-a")),
                ("draft", sel("codex", "gpt-b")),
            ]),
            kept: BTreeMap::new(),
            down: BTreeSet::new(),
            extra: false,
        }
    }

    fn is_thread(target: &str) -> bool {
        target != "draft"
    }

    fn lists(&self, instance: &str, model: &str) -> bool {
        models_of(instance, self.extra).contains(&model)
    }

    fn kept_for(&self, instance: &str, model: &str) -> Option<&'static str> {
        self.kept
            .iter()
            .find(|((i, m), _)| *i == instance && *m == model)
            .map(|(_, effort)| *effort)
    }

    fn default_of(&self, instance: &'static str) -> Sel {
        let model = models_of(instance, self.extra)[0];
        Sel {
            instance,
            model: slug(model),
            effort: self.kept_for(instance, model),
        }
    }

    /// What the target shows. A thread keeps its own. A new thread's account
    /// that is down hands its model to another ready account of the same
    /// driver that lists it; failing that it starts on the first provider
    /// that can run.
    fn selection(&self, target: &str) -> Sel {
        let chosen = self
            .picked
            .get(target)
            .or_else(|| self.base.get(target))
            .cloned()
            .expect("a base for each target");
        if Self::is_thread(target) {
            return chosen;
        }
        if !self.down.contains(chosen.instance) {
            if !self.lists(chosen.instance, chosen.model) {
                return self.default_of(chosen.instance);
            }
            return chosen;
        }
        for other in INSTANCES {
            if self.down.contains(other)
                || other == chosen.instance
                || driver_of(other) != driver_of(chosen.instance)
                || !self.lists(other, chosen.model)
            {
                continue;
            }
            let own = self.kept_for(other, chosen.model);
            return Sel {
                instance: other,
                model: chosen.model,
                effort: own.or(chosen.effort),
            };
        }
        for other in INSTANCES {
            if !self.down.contains(other) {
                return self.default_of(other);
            }
        }
        unreachable!("the second account stays ready")
    }
}

fn slug(model: &str) -> &'static str {
    ["gpt-x", "gpt-a", "gpt-b", "claude-a"]
        .into_iter()
        .find(|s| *s == model)
        .expect("a known model")
}

#[derive(Clone, Debug)]
enum Op {
    Open(usize),
    /// A pick from the picker, which offers only a ready account's own
    /// models; any other pick is refused and changes nothing.
    PickModel(usize, usize),
    /// An effort set on what the composer shows; refused while that account
    /// is down.
    SetEffort(usize),
    /// A message from a thread whose provider can run it: the effort it shows
    /// is kept for its model, and the MC moves the thread when it shows
    /// another account.
    Send,
    /// The provider lists another Codex model, or stops.
    Relist,
    /// An account stops being able to run a turn (its sign-in lapsed, say),
    /// or can again.
    Readiness(usize),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        1 => (0..TARGETS.len()).prop_map(Op::Open),
        2 => (0..MODELS.len(), 0..2usize).prop_map(|(m, a)| Op::PickModel(m, a)),
        2 => (0..EFFORTS.len()).prop_map(Op::SetEffort),
        1 => Just(Op::Send),
        1 => Just(Op::Relist),
        2 => (0..FLAKY.len()).prop_map(Op::Readiness),
    ]
}

/// The instance a pick of `model` goes to: the model's own provider, or
/// either Codex account.
fn instance_of(model: usize, account: usize) -> &'static str {
    if MODELS[model].starts_with("claude") {
        "claudeAgent"
    } else {
        ["codex", "codexTeam"][account]
    }
}

impl Model {
    /// Whether the op can run in this state: a send needs a thread whose
    /// provider can run it.
    fn allows(&self, op: &Op) -> bool {
        match op {
            Op::Send => {
                Self::is_thread(self.open)
                    && !self.down.contains(self.selection(self.open).instance)
            }
            _ => true,
        }
    }

    fn apply(&mut self, op: &Op) {
        match op {
            Op::Open(t) => self.open = TARGETS[*t],
            Op::PickModel(m, a) => {
                let (instance, model) = (instance_of(*m, *a), MODELS[*m]);
                if self.down.contains(instance) || !self.lists(instance, model) {
                    return;
                }
                // Its own effort when it has one, else what the composer
                // shows or the target saved for it.
                let mut effort = self.kept_for(instance, model);
                for held in [self.selection(self.open), self.base[self.open].clone()] {
                    if effort.is_none() && held.instance == instance && held.model == model {
                        effort = held.effort;
                    }
                }
                self.picked.insert(
                    self.open,
                    Sel {
                        instance,
                        model: slug(model),
                        effort,
                    },
                );
            }
            Op::SetEffort(e) => {
                let shown = self.selection(self.open);
                if self.down.contains(shown.instance) {
                    return;
                }
                let value = EFFORTS[*e];
                self.kept.insert((shown.instance, shown.model), value);
                self.picked.insert(
                    self.open,
                    Sel {
                        effort: Some(value),
                        ..shown
                    },
                );
            }
            Op::Send => {
                let shown = self.selection(self.open);
                if let Some(effort) = shown.effort {
                    self.kept.insert((shown.instance, shown.model), effort);
                }
                // The send saves what it shows to the thread: another
                // account by moving it, the same one by setting it.
                if shown != self.base[self.open] {
                    self.base.insert(self.open, shown);
                }
            }
            Op::Relist => self.extra = !self.extra,
            Op::Readiness(i) => {
                let instance = FLAKY[*i];
                if !self.down.remove(instance) {
                    self.down.insert(instance);
                }
            }
        }
    }
}

/// Each run's scratch home: cargo runs the properties side by side.
static RUNS: AtomicU32 = AtomicU32::new(0);

struct Sut {
    hub: Hub,
    draft: String,
    extra: bool,
    down: BTreeSet<&'static str>,
    rev: i64,
    sent: usize,
}

impl Sut {
    fn new() -> Sut {
        let run = RUNS.fetch_add(1, Ordering::Relaxed);
        let hub = clustered(launch_in(&format!("options-prop-{run}")));
        hub.mc.set_ready(&hub.engine, true);
        let thread = |id: &str, instance: &str, model: &str| {
            json!(["a", id, "thread", {"id": id, "projectId": "p1", "title": id,
                "branch": "main", "worktreePath": null, "runtimeMode": "full-access",
                "interactionMode": "default",
                "modelSelection": selection_of(instance, model, "high"),
                "createdAt": AT, "updatedAt": AT}])
        };
        shell(
            &hub,
            vec![
                project(json!({"defaultModelSelection": selection_of("codex", "gpt-b", "high")})),
                thread("t1", "codex", "gpt-a"),
                thread("t2", "claudeAgent", "claude-a"),
            ],
        );
        let mut sut = Sut {
            hub,
            draft: String::new(),
            extra: false,
            down: BTreeSet::new(),
            rev: 1,
            sent: 0,
        };
        sut.hub.mc.frame(
            &sut.hub.engine,
            "config",
            "",
            json!({"t": "config", "config": {"availableEditors": [], "keybindingRules": [],
                "providers": providers(false, &sut.down)}}),
        );
        sut.open("t1");
        sut.hub.dispatch("thread.new", Json::Null);
        sut.draft = sut.shown()["target"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        assert!(
            !sut.draft.is_empty() && !sut.draft.contains(':'),
            "a draft: {}",
            sut.draft
        );
        sut.open("t1");
        sut
    }

    fn open(&self, target: &str) {
        if target == "draft" {
            self.hub
                .dispatch("draft.open", json!({"draftId": self.draft}));
        } else {
            self.hub
                .dispatch("thread.open", json!({"key": format!("env-1:{target}")}));
        }
    }

    fn shown(&self) -> Json {
        self.hub.published("composer")
    }

    fn effort(&self) -> String {
        self.shown()["options"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|option| option["id"] == "effort")
            .and_then(|option| option["value"].as_str())
            .unwrap_or_default()
            .to_owned()
    }

    fn republish(&self) {
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "env-1",
            json!({"t": "config.providers", "providers": providers(self.extra, &self.down)}),
        );
    }

    /// The MC takes every command not answered yet; a provider change moves
    /// the thread, and a selection set saves it, as the MC's projection does.
    fn answer_all(&mut self) {
        loop {
            let next = {
                let calls = self.hub.mc.calls.borrow();
                (0..calls.len()).find(|&i| calls[i].1 == DISPATCH && self.hub.mc.is_pending(i))
            };
            let Some(index) = next else { break };
            let command = self.hub.mc.calls.borrow()[index].2.clone();
            if command["type"] == "provider.switch"
                || command["type"] == "thread.model-selection.set"
            {
                let thread = command["threadId"].as_str().unwrap_or_default().to_owned();
                self.move_thread(&thread, command["modelSelection"].clone());
            }
            self.hub
                .mc
                .reply(&self.hub.engine, index, Ok(json!({"sequence": index})));
        }
    }

    fn move_thread(&mut self, thread: &str, selection: Json) {
        self.rev += 1;
        let row = json!({"id": thread, "projectId": "p1", "title": thread,
            "branch": "main", "worktreePath": null, "runtimeMode": "full-access",
            "interactionMode": "default", "modelSelection": selection,
            "createdAt": AT, "updatedAt": AT});
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": self.rev,
                "rows": [[thread, "thread", row]]}),
        );
    }

    fn step(&mut self, op: &Op) {
        match op {
            Op::Open(t) => self.open(TARGETS[*t]),
            Op::PickModel(m, a) => self.hub.dispatch(
                "composer.model.select",
                json!({"instanceId": instance_of(*m, *a), "model": MODELS[*m]}),
            ),
            Op::SetEffort(e) => self.hub.dispatch(
                "composer.option.set",
                json!({"id": "effort", "value": EFFORTS[*e]}),
            ),
            Op::Send => {
                let before = self.hub.mc.calls.borrow().len();
                self.sent += 1;
                let target = self.shown()["target"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                self.hub.dispatch(
                    "composer.text.set",
                    json!({"target": target, "text": "go", "cursor": 2}),
                );
                self.hub.dispatch(
                    "composer.submit",
                    json!({"text": "go", "intent": "foreground"}),
                );
                self.answer_all();
                let dispatched =
                    self.hub.mc.calls.borrow()[before..]
                        .iter()
                        .any(|(_, method, command)| {
                            method == DISPATCH && command["type"] == "message.dispatch"
                        });
                assert!(dispatched, "the send reached the MC");
            }
            Op::Relist => {
                self.extra = !self.extra;
                self.republish();
            }
            Op::Readiness(i) => {
                let instance = FLAKY[*i];
                if !self.down.remove(instance) {
                    self.down.insert(instance);
                }
                self.republish();
            }
        }
        self.answer_all();
    }

    fn verify(&self, m: &Model) {
        let key = if m.open == "draft" {
            self.draft.clone()
        } else {
            format!("env-1:{}", m.open)
        };
        let shown = self.shown();
        assert_eq!(shown["target"], key.as_str());
        let want = m.selection(m.open);
        let effort = want.effort.unwrap_or(EFFORTS[0]);
        assert_eq!(
            (
                shown["selectedInstanceId"].as_str().unwrap_or_default(),
                shown["selectedModel"].as_str().unwrap_or_default(),
                self.effort().as_str(),
            ),
            (want.instance, want.model, effort),
            "the composer shows another selection than the model"
        );
    }
}

fn run(ops: Vec<Op>) {
    let mut sut = Sut::new();
    let mut model = Model::new();
    sut.verify(&model);
    for op in ops {
        if !model.allows(&op) {
            continue;
        }
        model.apply(&op);
        sut.step(&op);
        sut.verify(&model);
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn a_model_shows_the_effort_last_set_or_sent_for_it_on_whichever_account_can_run_it(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        run(ops);
    }
}
