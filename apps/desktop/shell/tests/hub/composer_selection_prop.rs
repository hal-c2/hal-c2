//! What the composer shows is what runs (send_turn, forget_taken_picks,
//! dispatch_all), as a state machine against an MC that counts selection
//! revisions as the MC does (lib/hal_c2/orchestration): a command based on
//! a revision the thread has moved past is refused when what it sets
//! differs, and any change to the model, access or interaction mode moves
//! the revision on. desktop-qt's tst_ComposerSelectionProp.cpp.
//!
//! The property: a send carries exactly what the composer showed, and never
//! a model the user did not pick against the current revision; mode changes
//! go out at once and name no revision. A pick is saved to the thread when
//! it is made (upstream #31739), against the revision it was made on and
//! past this client's own changes, so once everything is answered the
//! thread runs the user's latest pick unless another client changed it
//! since, and a question answered meanwhile resumes the turn on that pick
//! too, never on an earlier one. A pick's save refused for a change made
//! elsewhere drops that pick, never a newer one, and never one the thread
//! already runs (an MC stricter than today's, which refuses a save past a
//! change from elsewhere that chose the same model). Picks, sends, answers to
//! the agent's questions, this client's own
//! access and interaction mode changes, changes made on another client,
//! held answers, rows that come before or after an answer or lag behind
//! them, refusals and reconnects are interleaved. Two MCs: one whose
//! answers name the revision they moved to, and one from before revisions
//! (a pick is saved to the thread before the send, and nothing carries a
//! base).

use std::sync::atomic::{AtomicU32, Ordering};

use hal_c2_shell::controllers::composer::{self, kept};
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use hal_c2_shell::store;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::{DISPATCH, launch_in, on_threads_with, providers};
use crate::workspace::AT;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Kind {
    Named,
    Old,
}

const KEY: &str = "env-1:t1";
/// (instance, model) the picker offers: `providers`' catalogue.
const MODELS: [(&str, &str); 3] = [
    ("codex", "gpt-a"),
    ("codex", "gpt-b"),
    ("claudeAgent", "claude-a"),
];
/// The access this client picks, and the access another client picks:
/// never the same, so a change from elsewhere always moves the thread.
const OWN_ACCESS: [&str; 2] = ["approval-required", "full-access"];
const OTHER_ACCESS: [&str; 2] = ["auto-accept-edits", "auto"];
const INTERACTIONS: [&str; 2] = ["default", "plan"];

#[derive(Clone, Debug)]
enum Op {
    PickModel(usize),
    /// This client's own interaction mode change: goes at once, and moves
    /// the revision; the composer shows it while it is on its way.
    PickInteraction(usize, bool),
    PickAccess(usize, bool),
    /// Another client changes the model (0), access (1) or interaction
    /// mode (2).
    Elsewhere(usize, usize),
    /// Another client chooses the user's latest pick.
    ElsewherePick,
    Submit(bool),
    /// The user answers the agent's question: the MC resumes the turn on
    /// what the thread holds when it takes the answer.
    Answer,
    Hold,
    /// The held answers go, in the order their commands came.
    AnswerHeld,
    /// Rows wait while answers go: an answer reaches the client before
    /// its row.
    Lag,
    CatchUp,
    /// The connection drops with nothing on its way, and comes back.
    Reconnect,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0..MODELS.len()).prop_map(Op::PickModel),
        1 => (0..2usize, any::<bool>()).prop_map(|(m, a)| Op::PickInteraction(m, a)),
        2 => (0..2usize, any::<bool>()).prop_map(|(m, a)| Op::PickAccess(m, a)),
        2 => (0..3usize, 0..MODELS.len()).prop_map(|(f, i)| Op::Elsewhere(f, i)),
        1 => Just(Op::ElsewherePick),
        3 => any::<bool>().prop_map(Op::Submit),
        1 => Just(Op::Answer),
        1 => Just(Op::Hold),
        1 => Just(Op::AnswerHeld),
        1 => Just(Op::Lag),
        1 => Just(Op::CatchUp),
        1 => Just(Op::Reconnect),
    ]
}

fn selection_of(instance: &str, model: &str) -> Json {
    json!({"instanceId": instance, "model": model})
}

fn name_of(selection: &Json) -> String {
    format!(
        "{}/{}",
        selection["instanceId"].as_str().unwrap_or_default(),
        selection["model"].as_str().unwrap_or_default()
    )
}

/// A send the composer made: what it showed and what it knew then.
struct Submission {
    text: String,
    /// instance/model the composer showed.
    shown: String,
    /// The interaction mode the composer showed.
    mode: Json,
    /// The thread's model as this client had it.
    row: String,
    /// Whether this client had the MC's latest selection.
    current: bool,
    /// Changes made elsewhere by then.
    foreign: usize,
    refused: bool,
}

struct Sut {
    hub: Hub,
    kind: Kind,
    /// The MC refuses a pick's save made before a change from elsewhere
    /// even when the thread already runs that pick.
    strict: bool,
    // The MC's thread.
    selection: Json,
    runtime: String,
    interaction: String,
    revision: i64,
    /// The revisions made elsewhere, in order.
    foreign: Vec<i64>,
    /// The shell's row revision.
    rev: i64,
    holding: bool,
    lagging: bool,
    lagged: Vec<Json>,
    /// The answer to a change reaches the client before its row.
    ack_first: bool,
    /// The revision this client had when the user picked a model.
    picked_at: Option<i64>,
    /// The user's latest pick, instance/model.
    last_pick: Option<String>,
    /// Every pick, instance/model and the revision it was made at.
    picks: Vec<(String, i64)>,
    /// Each answer sent, by request id: how many picks the user had made.
    answers: Vec<(String, usize)>,
    submission: Option<Submission>,
    decided: Vec<usize>,
    sent: u32,
    answered: u32,
    /// The "Model not changed" toasts already judged.
    refusals_seen: Vec<String>,
    violations: Vec<String>,
}

/// Each run's scratch home: cargo runs the properties side by side.
static RUNS: AtomicU32 = AtomicU32::new(0);

impl Sut {
    fn new(kind: Kind) -> Sut {
        let run = RUNS.fetch_add(1, Ordering::Relaxed);
        let hub = on_threads_with(
            launch_in(&format!("selection-prop-{kind:?}-{run}")),
            &["t1"],
        );
        providers(&hub);
        Settings::of(&hub.engine).write_device(&hub.engine, "planModeEnabled", json!(true));
        let mut sut = Sut {
            hub,
            kind,
            strict: false,
            selection: selection_of("codex", "gpt-a"),
            runtime: "full-access".into(),
            interaction: "default".into(),
            revision: 1,
            foreign: Vec::new(),
            rev: 1,
            holding: false,
            lagging: false,
            lagged: Vec::new(),
            ack_first: true,
            picked_at: None,
            last_pick: None,
            picks: Vec::new(),
            answers: Vec::new(),
            submission: None,
            decided: Vec::new(),
            sent: 0,
            answered: 0,
            refusals_seen: Vec::new(),
            violations: Vec::new(),
        };
        sut.publish();
        assert_eq!(sut.shown_model(), name_of(&sut.selection));
        sut
    }

    fn row(&self) -> Json {
        let mut thread = json!({"id": "t1", "projectId": "p1", "title": "Tax line",
            "branch": "main", "worktreePath": null, "createdAt": AT, "updatedAt": AT,
            "modelSelection": self.selection, "runtimeMode": self.runtime,
            "interactionMode": self.interaction});
        if self.kind != Kind::Old {
            thread["selectionRevision"] = json!(self.revision);
        }
        thread
    }

    fn publish(&mut self) {
        self.rev += 1;
        let frame = json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": self.rev,
            "rows": [["t1", "thread", self.row()]]});
        if self.lagging {
            self.lagged.push(frame);
        } else {
            self.hub.mc.frame(&self.hub.engine, "shell", "", frame);
        }
    }

    fn catch_up(&mut self) {
        self.lagging = false;
        for frame in std::mem::take(&mut self.lagged) {
            self.hub.mc.frame(&self.hub.engine, "shell", "", frame);
        }
        self.answer_all();
    }

    fn shown(&self) -> Json {
        self.hub.published("composer")
    }

    fn shown_model(&self) -> String {
        let composer = self.shown();
        format!(
            "{}/{}",
            composer["selectedInstanceId"].as_str().unwrap_or_default(),
            composer["selectedModel"].as_str().unwrap_or_default()
        )
    }

    /// The revision of the thread this client holds; -1 for an MC without
    /// them.
    fn seen(&self) -> i64 {
        store::with(&self.hub.engine, |s| s.thread(KEY))
            .and_then(|thread| thread.selection_revision)
            .unwrap_or(-1)
    }

    fn seen_model(&self) -> String {
        store::with(&self.hub.engine, |s| s.thread(KEY))
            .map(|thread| name_of(&Json::Object(thread.model_selection)))
            .unwrap_or_default()
    }

    fn foreign_within(&self, after: i64, up_to: i64) -> bool {
        self.foreign.iter().any(|&f| f > after && f <= up_to)
    }

    fn violate(&mut self, what: String) {
        self.violations.push(what);
    }

    /// Decides every dispatch not yet answered, and those their answers
    /// make, unless the answers are held.
    fn answer_all(&mut self) {
        if self.holding {
            return;
        }
        loop {
            let next = {
                let calls = self.hub.mc.calls.borrow();
                (0..calls.len()).find(|&i| {
                    calls[i].1 == DISPATCH
                        && !self.decided.contains(&i)
                        && self.hub.mc.is_pending(i)
                })
            };
            let Some(index) = next else {
                break;
            };
            self.decided.push(index);
            self.decide(index);
        }
        self.check_refused();
        self.check_refused_picks();
    }

    /// Whether the user's latest pick has stood since it was made: no change
    /// from elsewhere came after it.
    fn latest_pick_stands(&self) -> Option<String> {
        let (pick, at) = (self.last_pick.clone()?, self.picked_at?);
        (self.kind == Kind::Named && !self.foreign_within(at, self.revision)).then_some(pick)
    }

    /// A pick's save refused for a change made elsewhere says so: only ever
    /// for a pick made before that change, never while the latest pick
    /// stands.
    fn check_refused_picks(&mut self) {
        let fresh: Vec<String> = self.hub.published("toasts")["items"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|toast| toast["title"] == "Model not changed")
            .filter_map(|toast| toast["id"].as_str().map(str::to_owned))
            .filter(|id| !self.refusals_seen.contains(id))
            .collect();
        if fresh.is_empty() {
            return;
        }
        self.refusals_seen.extend(fresh);
        if let Some(pick) = self.latest_pick_stands() {
            self.violate(format!(
                "an older pick's refusal said the model was not changed while {pick} stands"
            ));
        }
    }

    /// The MC decides a command: refuses one based on a revision the thread
    /// has moved past when what it sets differs, else takes it.
    fn decide(&mut self, index: usize) {
        let command = self.hub.mc.calls.borrow()[index].2.clone();
        let kind = command["type"].as_str().unwrap_or_default().to_owned();
        let access = (kind == "thread.runtime-mode.set").then(|| {
            command["runtimeMode"]
                .as_str()
                .unwrap_or_default()
                .to_owned()
        });
        let mode = (kind == "thread.interaction-mode.set").then(|| {
            command["interactionMode"]
                .as_str()
                .unwrap_or_default()
                .to_owned()
        });
        let carries_model = command.get("modelSelection").is_some();
        // Today's MC runs a plain send on the message's model and takes it.
        let model = (kind == "provider.switch"
            || kind == "thread.model-selection.set"
            || (kind == "message.dispatch" && self.kind != Kind::Old && carries_model))
            .then(|| command["modelSelection"].clone());
        let moves_model = model
            .as_ref()
            .is_some_and(|m| name_of(m) != name_of(&self.selection));
        let moves_access = access.as_ref().is_some_and(|a| *a != self.runtime);
        let moves_mode = mode.as_ref().is_some_and(|m| *m != self.interaction);
        let moves = moves_model || moves_access || moves_mode;
        let base = command.get("selectionBase").and_then(Json::as_i64);
        if base.is_some() && self.kind == Kind::Old {
            self.violate(format!("{kind} carries a base to an MC without revisions"));
        }
        if base.is_some() && (access.is_some() || mode.is_some()) {
            self.violate(format!("{kind} carries a base: a mode change goes as made"));
        }
        if kind == "thread.model-selection.set" && self.kind != Kind::Old && base.is_none() {
            self.violate("a pick saved with no base to an MC that counts revisions".into());
        }
        if let Some(base) = base
            && base != self.revision
            && moves
        {
            // Only a change made elsewhere makes a pick stale.
            if !self.foreign_within(base, self.revision) {
                self.violate(format!(
                    "{kind} on {base} refused at {} for changes of this client's own",
                    self.revision
                ));
            }
            // A pick's own save is refused apart from any send.
            if kind != "thread.model-selection.set"
                && let Some(submission) = &mut self.submission
            {
                submission.refused = true;
            }
            return self.refuse(index);
        }
        if self.strict
            && kind == "thread.model-selection.set"
            && let Some(base) = base
            && base != self.revision
            && self.foreign_within(base, self.revision)
        {
            return self.refuse_held_pick(index, &command);
        }
        // A model that moves the thread is the user's pick, made against
        // what they saw.
        if moves_model && self.kind != Kind::Old {
            match self.picked_at {
                None => self.violate(format!("{kind} sets a model the user never picked")),
                Some(at) if self.foreign_within(at, self.revision) => self.violate(format!(
                    "{kind} sets the model picked at {at} over a change made elsewhere by {}",
                    self.revision
                )),
                Some(_) => {}
            }
        }
        if moves_model && let Some(model) = &model {
            self.selection = selection_of(
                model["instanceId"].as_str().unwrap_or_default(),
                model["model"].as_str().unwrap_or_default(),
            );
        }
        if moves_access && let Some(access) = access {
            self.runtime = access;
        }
        if moves_mode && let Some(mode) = mode {
            self.interaction = mode;
        }
        if moves {
            self.revision += 1;
        }
        if kind == "message.dispatch" {
            self.took(&command);
        }
        // The answer resumes the turn on what the thread holds now: the
        // pick the user had made when they answered, or one made since,
        // unless a change from elsewhere came after it.
        if kind == "runtime-request.respond" && self.kind == Kind::Named {
            let picked = self
                .answers
                .iter()
                .find(|(id, _)| command["requestId"] == json!(id))
                .map_or(0, |(_, picked)| *picked);
            let runs = name_of(&self.selection);
            if let Some((pick, at)) = picked.checked_sub(1).map(|i| self.picks[i].clone())
                && !self.foreign_within(at, self.revision)
                && !self.picks[picked - 1..].iter().any(|(p, _)| *p == runs)
            {
                self.violate(format!(
                    "an answer resumed the turn on {runs} after the user picked {pick}"
                ));
            }
        }
        let mut answer = json!({"sequence": index});
        if self.kind == Kind::Named && moves {
            answer["selectionRevision"] = json!(self.revision);
        }
        if !moves {
            self.hub.mc.reply(&self.hub.engine, index, Ok(answer));
        } else if self.ack_first {
            self.hub.mc.reply(&self.hub.engine, index, Ok(answer));
            self.publish();
        } else {
            self.publish();
            self.hub.mc.reply(&self.hub.engine, index, Ok(answer));
        }
    }

    /// The MC's refusal of a choice made against a revision the thread has
    /// moved past: it names what the thread runs now.
    fn stale(&self) -> McError {
        McError {
            message: "The thread's selection changed".into(),
            detail: json!({"code": "selection-stale", "selectionRevision": self.revision,
                "modelSelection": self.selection,
                "providerInstanceId": self.selection["instanceId"],
                "runtimeMode": self.runtime, "interactionMode": self.interaction}),
        }
    }

    fn model_toasts(&self) -> Vec<String> {
        self.hub.published("toasts")["items"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|toast| toast["title"] == "Model not changed")
            .filter_map(|toast| toast["id"].as_str().map(str::to_owned))
            .collect()
    }

    /// Refuses a command as stale, naming what the thread runs: a pick of
    /// that very model stays in the draft, whichever command was refused.
    fn refuse(&mut self, index: usize) {
        let runs = name_of(&self.selection);
        let before = kept::draft_of(&self.hub.engine, KEY).model_selection;
        let error = self.stale();
        self.hub.mc.reply(&self.hub.engine, index, Err(error));
        let after = kept::draft_of(&self.hub.engine, KEY).model_selection;
        if before
            .as_ref()
            .is_some_and(|pick| name_of(&Json::Object(pick.clone())) == runs)
            && after != before
        {
            self.violate(format!(
                "a refusal saying the thread runs {runs} dropped the pick of it"
            ));
        }
    }

    /// A strict MC refuses a pick's save the thread already runs: the model
    /// was set, so nothing says it was not.
    fn refuse_held_pick(&mut self, index: usize, command: &Json) {
        let toasts = self.model_toasts();
        self.refuse(index);
        let saved = name_of(&command["modelSelection"]);
        if self.model_toasts().iter().any(|id| !toasts.contains(id)) {
            self.violate(format!(
                "a save of {saved} refused while the thread runs it said the model was not changed"
            ));
        }
    }

    /// The thread took a message: it runs what the composer showed.
    fn took(&mut self, command: &Json) {
        let Some(sent) = self.submission.take() else {
            return self.violate("a message nobody sent, or one sent again after a refusal".into());
        };
        // The message names the mode it was sent in: it runs in that one however
        // long it waits, and whatever the thread's becomes.
        if command["interactionMode"] != sent.mode {
            self.violate(format!(
                "the composer showed {} mode and the message names {}",
                sent.mode, command["interactionMode"]
            ));
        }
        let carried = command.get("modelSelection").map(name_of);
        if let Some(carried) = &carried
            && *carried != sent.shown
        {
            self.violate(format!(
                "the composer showed {} and sent {carried}",
                sent.shown
            ));
        }
        if carried.is_none() && sent.shown != sent.row {
            self.violate(format!(
                "the composer showed {} and sent no model on {}",
                sent.shown, sent.row
            ));
        }
        // A send with no pick runs on what the thread holds, a change from
        // elsewhere included; an MC without revisions cannot keep a send's
        // pick from one made elsewhere while it was on its way.
        let elsewhere = self.foreign.len() > sent.foreign || !sent.current;
        if name_of(&self.selection) != sent.shown
            && !((carried.is_none() || self.kind == Kind::Old) && elsewhere)
        {
            self.violate(format!(
                "the composer showed {} and the thread runs {}",
                sent.shown,
                name_of(&self.selection)
            ));
        }
    }

    /// A refused send comes back to the composer with a toast, and nothing
    /// goes on its own.
    fn check_refused(&mut self) {
        let Some(submission) = self.submission.take_if(|s| s.refused) else {
            return;
        };
        let toasted = self.hub.published("toasts")["items"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|toast| {
                toast["title"] == "Message not sent"
                    && toast["description"]
                        .as_str()
                        .is_some_and(|d| d.ends_with("elsewhere. Check it and send again."))
            });
        let text = composer::draft(&self.hub.engine, KEY);
        if text != submission.text || !toasted {
            self.violate(format!(
                "a refused send left the composer with {text:?} (sent {:?}), toasted {toasted}",
                submission.text
            ));
        }
    }

    fn elsewhere(&mut self, field: usize, index: usize) {
        match field {
            0 => {
                let mut next = index;
                let (instance, model) = MODELS[next];
                if name_of(&selection_of(instance, model)) == name_of(&self.selection) {
                    next = (next + 1) % MODELS.len();
                }
                let (instance, model) = MODELS[next];
                self.selection = selection_of(instance, model);
            }
            1 => {
                let access = OTHER_ACCESS[index % 2];
                self.runtime = if access == self.runtime {
                    OTHER_ACCESS[1 - index % 2]
                } else {
                    access
                }
                .into();
            }
            _ => {
                self.interaction = if self.interaction == "plan" {
                    "default"
                } else {
                    "plan"
                }
                .into();
            }
        }
        self.revision += 1;
        self.foreign.push(self.revision);
        self.publish();
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::PickModel(index) => {
                let (instance, model) = MODELS[index];
                self.picked_at = Some(self.seen());
                self.last_pick = Some(format!("{instance}/{model}"));
                self.picks
                    .push((format!("{instance}/{model}"), self.seen()));
                self.hub.dispatch(
                    "composer.model.select",
                    json!({"instanceId": instance, "model": model}),
                );
                assert_eq!(self.shown_model(), format!("{instance}/{model}"));
            }
            Op::PickInteraction(mode, ack_first) => {
                self.ack_first = ack_first;
                let mode = INTERACTIONS[mode];
                self.hub
                    .dispatch("composer.interactionMode.set", json!({"mode": mode}));
                assert_eq!(self.shown()["interactionMode"], mode);
            }
            Op::PickAccess(mode, ack_first) => {
                self.ack_first = ack_first;
                self.hub.dispatch(
                    "composer.runtimeMode.set",
                    json!({"mode": OWN_ACCESS[mode]}),
                );
            }
            Op::Elsewhere(field, index) => self.elsewhere(field, index),
            Op::ElsewherePick => {
                let Some(pick) = self.last_pick.clone() else {
                    return;
                };
                if pick == name_of(&self.selection) {
                    return;
                }
                let (instance, model) = pick.split_once('/').unwrap_or_default();
                self.selection = selection_of(instance, model);
                self.revision += 1;
                self.foreign.push(self.revision);
                self.publish();
            }
            Op::Submit(ack_first) => {
                // One send on its way at a time.
                if self.submission.is_some() {
                    return;
                }
                self.ack_first = ack_first;
                self.sent += 1;
                let text = format!("go {}", self.sent);
                self.submission = Some(Submission {
                    text: text.clone(),
                    shown: self.shown_model(),
                    mode: self.shown()["interactionMode"].clone(),
                    row: self.seen_model(),
                    current: name_of(&self.selection) == self.seen_model(),
                    foreign: self.foreign.len(),
                    refused: false,
                });
                self.hub.dispatch(
                    "composer.text.set",
                    json!({"target": KEY, "text": text, "cursor": text.encode_utf16().count()}),
                );
                self.hub
                    .dispatch("composer.submit", json!({"intent": "foreground"}));
            }
            Op::Answer => {
                self.answered += 1;
                let id = format!("q{}", self.answered);
                self.answers.push((id.clone(), self.picks.len()));
                self.hub.dispatch(
                    "composer.question.answer",
                    json!({"requestId": id, "answers": {"db": "SQLite"}}),
                );
            }
            Op::Hold => self.holding = true,
            Op::AnswerHeld => self.holding = false,
            Op::Lag => self.lagging = true,
            Op::CatchUp => return self.catch_up(),
            Op::Reconnect => {
                if self.holding || self.lagging || self.submission.is_some() {
                    return;
                }
                self.hub.mc.set_ready(&self.hub.engine, false);
                self.hub.mc.set_ready(&self.hub.engine, true);
            }
        }
        self.answer_all();
    }

    /// Whatever was held goes, and still holds.
    fn finish(&mut self) {
        self.holding = false;
        self.catch_up();
        // A send the composer kept (a mode change still on its way, say)
        // has gone by now.
        if self.submission.as_ref().is_some_and(|s| !s.refused) {
            self.answer_all();
        }
        // The thread runs the latest pick, however its next turn starts.
        if self.kind == Kind::Named
            && let (Some(pick), Some(at)) = (self.last_pick.clone(), self.picked_at)
            && pick != name_of(&self.selection)
            && !self.foreign_within(at, self.revision)
        {
            self.violate(format!(
                "the user picked {pick} at {at} and the thread runs {} at {}",
                name_of(&self.selection),
                self.revision
            ));
        }
    }
}

fn run(kind: Kind, ops: Vec<Op>) -> Result<(), TestCaseError> {
    run_on(Sut::new(kind), ops)
}

/// Against an MC that refuses a pick's save past a change from elsewhere
/// even when the thread already runs that pick.
fn run_strict(ops: Vec<Op>) -> Result<(), TestCaseError> {
    let mut sut = Sut::new(Kind::Named);
    sut.strict = true;
    run_on(sut, ops)
}

fn run_on(mut sut: Sut, ops: Vec<Op>) -> Result<(), TestCaseError> {
    for op in ops {
        sut.step(op);
        prop_assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
    }
    sut.finish();
    prop_assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    #[test]
    fn a_send_carries_what_the_composer_showed(ops in proptest::collection::vec(op(), 1..30)) {
        run(Kind::Named, ops)?;
    }

    #[test]
    fn a_send_carries_what_the_composer_showed_to_an_mc_without_revisions(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        run(Kind::Old, ops)?;
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    /// A refusal naming the pick itself never says the model was not
    /// changed, nor drops the pick.
    #[test]
    fn a_refusal_naming_the_pick_never_says_the_model_was_not_changed(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        run_strict(ops)?;
    }
}

/// #1581's case, shrunk by the property: a model picked while this
/// client's own access change, sent before a change from elsewhere, is
/// still unanswered, then sent.
fn unanswered_own_change() -> Vec<Op> {
    vec![
        Op::Hold,
        Op::Elsewhere(0, 0),
        Op::PickAccess(0, false),
        Op::Elsewhere(1, 0),
        Op::PickModel(0),
        Op::PickAccess(1, false),
        Op::Submit(false),
    ]
}

/// A model picked while this client's own access change, sent before a
/// change from elsewhere, is still unanswered: the send waits for it and
/// goes past both of this client's changes, not refused for them.
#[test]
fn a_pick_made_while_an_earlier_own_change_is_unanswered_goes_past_it() {
    run(Kind::Named, unanswered_own_change()).unwrap();
}

/// A model picked after that send, while it waits for those answers, left
/// the send on its own base, and the own changes the row already showed
/// were forgotten before the send could go past them (#1588, desktop-qt's
/// tst_ComposerSelectionProp).
#[test]
fn a_pick_made_while_a_send_waits_for_own_answers_leaves_the_send_current() {
    let mut ops = unanswered_own_change();
    ops.push(Op::PickModel(1));
    run(Kind::Named, ops).unwrap();
}

/// A send held behind this client's own access change, then a new pick and
/// an interaction change made while it waits: the access change answers
/// after its row shows, and the send still goes past both changes.
#[test]
fn a_held_send_goes_past_an_own_change_its_row_already_showed() {
    let ops = vec![
        Op::Hold,
        Op::PickAccess(0, false),
        Op::PickModel(2),
        Op::Submit(false),
        Op::PickModel(0),
        Op::PickInteraction(1, false),
    ];
    run(Kind::Named, ops).unwrap();
}

/// Found by the property: a pick saved while answers are held, picked again
/// past a change made elsewhere; the first save's refusal dropped the
/// second pick, made after the change was seen.
#[test]
fn a_refused_save_keeps_a_newer_pick_of_the_same_model() {
    let ops = vec![
        Op::Hold,
        Op::PickModel(1),
        Op::PickModel(0),
        Op::Elsewhere(1, 0),
        Op::PickModel(1),
    ];
    run(Kind::Named, ops).unwrap();
}

/// A second pick made while the first one's save is on its way, then a
/// question answered: the answer waited only for the first save, and went
/// before the second pick's, so the turn resumed on the first pick.
#[test]
fn an_answer_waits_for_the_latest_pick_to_be_saved() {
    let ops = vec![
        Op::Hold,
        Op::PickModel(1),
        Op::PickModel(2),
        Op::Answer,
        Op::AnswerHeld,
    ];
    run(Kind::Named, ops).unwrap();
}

/// A pick saved while answers are held, picked again past a change made
/// elsewhere and sent: the send carried the newer pick, so nothing marked it
/// as newer, and the first save's refusal dropped it and said the model was
/// not changed.
#[test]
fn a_refused_save_keeps_a_newer_pick_a_send_carries() {
    let ops = vec![
        Op::Hold,
        Op::PickModel(1),
        Op::PickModel(0),
        Op::Elsewhere(1, 0),
        Op::PickModel(1),
        Op::Submit(false),
        Op::AnswerHeld,
    ];
    run(Kind::Named, ops).unwrap();
}

/// A pick's save held while another client chooses the same model, which
/// the client has yet to see, then refused as stale by an MC that refuses
/// it although the thread now runs that pick: the draft dropped the pick,
/// showing the old model, and said the model was not changed.
#[test]
fn a_refused_save_keeps_a_pick_the_thread_already_runs() {
    let mut sut = Sut::new(Kind::Named);
    sut.strict = true;
    for op in [
        Op::Hold,
        Op::PickModel(1),
        Op::Lag,
        Op::ElsewherePick,
        Op::AnswerHeld,
    ] {
        sut.step(op);
    }
    assert!(sut.model_toasts().is_empty(), "{:?}", sut.model_toasts());
    assert_eq!(sut.shown_model(), "codex/gpt-b");
    assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
    sut.finish();
    assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
    assert_eq!(sut.shown_model(), "codex/gpt-b");
}

/// Found by the property: the same refusal once the client had seen another
/// client's earlier change, with an access change of its own unanswered. The
/// draft kept the revision the pick was made on, so the changes made since
/// were counted against a pick the refusal said the thread runs.
#[test]
fn a_refused_save_keeps_a_pick_chosen_elsewhere_past_another_change() {
    let ops = vec![
        Op::Elsewhere(0, 0),
        Op::Hold,
        Op::PickModel(0),
        Op::Elsewhere(0, 1),
        Op::PickAccess(0, false),
        Op::ElsewherePick,
        Op::ElsewherePick,
    ];
    run_strict(ops).unwrap();
}

/// The same with the row of the model chosen elsewhere still to come: the
/// composer showed the model before it, which the thread no longer runs. The
/// pick gives way to the next change made elsewhere, as a saved one does.
#[test]
fn a_refused_save_shows_the_pick_until_the_row_catches_up() {
    let mut sut = Sut::new(Kind::Named);
    sut.strict = true;
    for op in [
        Op::Elsewhere(0, 0),
        Op::Hold,
        Op::PickModel(0),
        Op::Elsewhere(0, 1),
        Op::Lag,
        Op::ElsewherePick,
        Op::AnswerHeld,
    ] {
        sut.step(op);
    }
    assert_eq!(sut.seen_model(), "claudeAgent/claude-a");
    assert_eq!(sut.shown_model(), "codex/gpt-a");
    sut.step(Op::CatchUp);
    assert_eq!(sut.shown_model(), "codex/gpt-a");
    sut.step(Op::Elsewhere(0, 1));
    assert_eq!(sut.shown_model(), "codex/gpt-b");
    assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
}

/// Found by the property: an older pick's save refused while the thread runs
/// that model, which the user has picked again since. The newer pick was
/// left on the revision it was made on, so the changes made elsewhere since
/// were counted against a pick the refusal said the thread runs (#3846).
#[test]
fn an_older_saves_refusal_keeps_a_newer_pick_of_the_same_model() {
    let ops = vec![
        Op::PickModel(0),
        Op::Hold,
        Op::PickModel(1),
        Op::PickAccess(0, false),
        Op::Elsewhere(0, 0),
        Op::PickModel(1),
        Op::Elsewhere(0, 0),
        Op::Elsewhere(0, 0),
    ];
    run_strict(ops).unwrap();
}

/// Runs `ops`, which end in a refusal saying the thread runs gpt-b while
/// this client's row still shows `row`: the composer shows the user's own
/// newer pick of gpt-b throughout, and a later change made elsewhere still
/// replaces it.
fn shows_the_newer_pick_past_the_refusal(strict: bool, ops: Vec<Op>, row: &str) {
    let mut sut = Sut::new(Kind::Named);
    sut.strict = strict;
    for op in ops {
        sut.step(op);
    }
    assert_eq!(sut.seen_model(), row);
    assert_eq!(sut.shown_model(), "codex/gpt-b");
    assert!(sut.model_toasts().is_empty(), "{:?}", sut.model_toasts());
    sut.step(Op::CatchUp);
    assert_eq!(sut.shown_model(), "codex/gpt-b");
    sut.step(Op::Elsewhere(0, 2));
    assert_eq!(sut.shown_model(), "claudeAgent/claude-a");
    assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
}

/// The same with the row of the model chosen elsewhere still to come: the
/// composer went back to the model before it, which the thread no longer
/// ran.
#[test]
fn an_older_saves_refusal_shows_the_newer_pick_until_the_row_catches_up() {
    let ops = vec![
        Op::Hold,
        Op::PickModel(1),
        Op::Elsewhere(0, 0),
        Op::PickModel(1),
        Op::Elsewhere(0, 0),
        Op::Lag,
        Op::ElsewherePick,
        Op::AnswerHeld,
    ];
    shows_the_newer_pick_past_the_refusal(true, ops, "codex/gpt-a");
}

/// Today's MC refuses an older save of another model while the thread runs
/// the newer pick, so it showed the same.
#[test]
fn an_older_saves_refusal_naming_the_newer_pick_shows_it_until_the_row_catches_up() {
    let ops = vec![
        Op::Hold,
        Op::PickModel(2),
        Op::Elsewhere(1, 0),
        Op::PickModel(1),
        Op::Elsewhere(1, 1),
        Op::Lag,
        Op::ElsewherePick,
        Op::AnswerHeld,
    ];
    shows_the_newer_pick_past_the_refusal(false, ops, "codex/gpt-a");
}

/// So does the refusal of a send of the older pick, which says the thread
/// moved to the newer one.
#[test]
fn a_refused_send_naming_a_newer_pick_shows_it_until_the_row_catches_up() {
    let ops = vec![
        Op::PickModel(2),
        Op::Hold,
        Op::Submit(false),
        Op::Elsewhere(1, 0),
        Op::PickModel(1),
        Op::Elsewhere(0, 0),
        Op::Lag,
        Op::ElsewherePick,
        Op::AnswerHeld,
    ];
    shows_the_newer_pick_past_the_refusal(false, ops, "codex/gpt-a");
}

/// And when a second send, queued behind the refused one, carries the newer
/// pick.
#[test]
fn a_refused_send_naming_a_queued_sends_pick_shows_it_until_the_row_catches_up() {
    let mut sut = Sut::new(Kind::Named);
    for op in [
        Op::PickModel(2),
        Op::Hold,
        Op::Submit(false),
        Op::Elsewhere(1, 0),
        Op::PickModel(1),
    ] {
        sut.step(op);
    }
    sut.hub.dispatch(
        "composer.text.set",
        json!({"target": KEY, "text": "go 2", "cursor": 4}),
    );
    sut.hub
        .dispatch("composer.submit", json!({"intent": "foreground"}));
    // Both prompts come back.
    sut.submission.as_mut().expect("the first send").text = "go 1\n\ngo 2".into();
    for op in [
        Op::Elsewhere(0, 0),
        Op::Lag,
        Op::ElsewherePick,
        Op::AnswerHeld,
    ] {
        sut.step(op);
    }
    assert_eq!(sut.seen_model(), "codex/gpt-a");
    assert_eq!(sut.shown_model(), "codex/gpt-b");
    sut.finish();
    assert_eq!(sut.shown_model(), "codex/gpt-b");
    assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
}

/// The same model with other options is another selection: a newer pick does
/// not stand on a refusal naming those, nor is it saved over them.
#[test]
fn an_older_saves_refusal_naming_other_options_does_not_keep_the_newer_pick() {
    let mut sut = Sut::new(Kind::Named);
    for op in [
        Op::Hold,
        Op::PickModel(1),
        Op::Elsewhere(1, 0),
        Op::PickModel(1),
    ] {
        sut.step(op);
    }
    sut.selection = json!({"instanceId": "codex", "model": "gpt-b",
        "options": [{"id": "effort", "value": "high"}]});
    sut.revision += 1;
    sut.foreign.push(sut.revision);
    sut.publish();
    let save = sut.hub.mc.pending(DISPATCH).expect("the first pick's save");
    let refusal = sut.stale();
    sut.hub.mc.reply(&sut.hub.engine, save, Err(refusal));
    let draft = kept::draft_of(&sut.hub.engine, KEY);
    assert_eq!(draft.model_selection, None);
    assert_eq!(sut.hub.mc.pending(DISPATCH), None);
}

/// A refusal says what the thread ran when the MC made it. A pick made on a
/// later row is not taken back there, where the change that row brought
/// would count against it.
#[test]
fn an_older_saves_refusal_leaves_a_pick_made_past_it() {
    let mut sut = Sut::new(Kind::Named);
    sut.strict = true;
    for op in [Op::Hold, Op::PickModel(1), Op::ElsewherePick] {
        sut.step(op);
    }
    let refusal = sut.stale();
    let save = sut
        .hub
        .mc
        .calls
        .borrow()
        .iter()
        .rposition(|call| call.1 == DISPATCH)
        .expect("the first pick's save");
    sut.decided.push(save);
    sut.step(Op::Elsewhere(0, 2));
    sut.step(Op::PickModel(1));
    sut.hub.mc.reply(&sut.hub.engine, save, Err(refusal));
    assert_eq!(sut.shown_model(), "codex/gpt-b");
    sut.finish();
    assert!(sut.violations.is_empty(), "{}", sut.violations.join("\n"));
    assert_eq!(name_of(&sut.selection), "codex/gpt-b");
}

/// Found by the property: a send refused for a change made elsewhere
/// dropped a pick the user made after it went, past that change.
#[test]
fn a_refused_send_keeps_a_pick_made_after_it_went() {
    let mut ops = unanswered_own_change();
    ops.extend([Op::Elsewhere(1, 0), Op::PickModel(2)]);
    run(Kind::Named, ops).unwrap();
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    /// Runs on from #1581's case, rarely generated whole.
    #[test]
    fn a_send_carries_what_the_composer_showed_past_an_unanswered_own_change(
        rest in proptest::collection::vec(op(), 0..20)
    ) {
        let mut ops = unanswered_own_change();
        ops.extend(rest);
        run(Kind::Named, ops)?;
    }
}
