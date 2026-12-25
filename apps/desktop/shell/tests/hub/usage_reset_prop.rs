//! The resets Claude banks by kind, used in any order against the MC's
//! answers and reads: a confirmation sends at most one reset, with the credit
//! and the environment of the row the user was asked about, an account has one
//! under way at a time and none from an answer until its limits are read, and
//! what came of a reset stays readable until the page closes
//! (features/providers/usage-limits.feature, "Each kind of Claude reset is
//! used on its own"). The user is asked first, so a read can change or take
//! away the row between the question and the answer.

use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::usage::{count, leave, open, rig, usage};

const RESET: &str = "provider.consumeResetCredit";
const KINDS: [&str; 3] = ["5-hour reset", "Weekly reset", "Fable reset"];
/// Each environment signs in to an account of its own.
const ENVIRONMENTS: [&str; 2] = ["env-1", "env-2"];
const GONE: &str = "This reset is no longer offered, so nothing was used.";

#[derive(Clone, Copy, Debug)]
enum Answer {
    Reset,
    NoCredit,
    Fails,
}

#[derive(Clone, Debug)]
enum Op {
    /// The user chooses the nth row that can be used: they are asked.
    Ask(usize),
    Confirm,
    /// A second confirmation of the same question, as a double click sends.
    ConfirmAgain,
    /// The MC answers the oldest reset under way.
    Answer(Answer),
    /// The environment's MC reads its limits again.
    Read(usize),
    /// The MC answers the read the page asked the environment for, or fails
    /// to.
    Refreshed(usize, bool),
    /// A credit used or granted elsewhere: the kind's count and next credit
    /// change, for the next read to bring.
    Elsewhere(usize, usize, u8),
    /// The page closes and opens.
    Reopen,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        4 => (0usize..6).prop_map(Op::Ask),
        4 => Just(Op::Confirm),
        1 => Just(Op::ConfirmAgain),
        3 => prop_oneof![
            3 => Just(Answer::Reset),
            1 => Just(Answer::NoCredit),
            1 => Just(Answer::Fails),
        ].prop_map(Op::Answer),
        3 => (0usize..2).prop_map(Op::Read),
        2 => (0usize..2, prop::bool::weighted(0.75))
            .prop_map(|(e, ok)| Op::Refreshed(e, ok)),
        2 => (0usize..2, 0usize..3, 0u8..3).prop_map(|(e, k, n)| Op::Elsewhere(e, k, n)),
        1 => Just(Op::Reopen),
    ]
}

/// A kind's credits: how many, and the number in the next one's id.
#[derive(Clone, Copy, Default, PartialEq)]
struct Banked {
    left: u8,
    next: u32,
}

/// What the user was asked about.
#[derive(Clone)]
struct Question {
    environment: usize,
    kind: usize,
    key: String,
    credit: String,
}

#[derive(Default)]
struct Model {
    /// What each environment's Claude account has, and what the page read.
    banked: [[Banked; 3]; 2],
    read: [[Banked; 3]; 2],
    question: Option<Question>,
    /// The last question answered with a confirmation.
    confirmed: Option<Question>,
    /// The reset each account has under way, and in which order they were
    /// sent; whether the page has closed since.
    using: [Option<(usize, bool)>; 2],
    sent: Vec<(String, Json)>,
    waiting: Vec<usize>,
    /// The accounts whose reset was answered and whose limits were not read
    /// since, and the environments the page waits for a read of.
    settling: [bool; 2],
    refreshing: [bool; 2],
    /// What each row last said.
    said: [[String; 3]; 2],
}

fn credit_id(environment: usize, kind: usize, next: u32) -> String {
    format!("{environment}-{kind}-{next}")
}

struct World {
    hub: Hub,
    model: Model,
}

impl World {
    fn new() -> World {
        let (hub, _) = rig(&ENVIRONMENTS.map(|id| (id, id, true)));
        open(&hub, "limits");
        let mut world = World {
            hub,
            model: Model {
                // The page asks each as it opens.
                refreshing: [true; 2],
                ..Model::default()
            },
        };
        for environment in 0..2 {
            for kind in 0..3 {
                world.model.banked[environment][kind].left = 1 + (kind % 2) as u8;
            }
            world.read(environment);
        }
        world
    }

    /// The environment's MC publishes its limits.
    fn read(&mut self, environment: usize) {
        let providers = self.providers(environment);
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            ENVIRONMENTS[environment],
            json!({"t": "config.providers", "providers": providers}),
        );
        self.model.read[environment] = self.model.banked[environment];
        self.model.settling[environment] = false;
    }

    /// The read the page asked the environment for is answered.
    fn refreshed(&mut self, environment: usize, ok: bool) {
        let pending = self
            .hub
            .mc
            .pending_on(ENVIRONMENTS[environment], "server.refreshProviders");
        assert_eq!(pending.is_some(), self.model.refreshing[environment]);
        let Some(index) = pending else {
            return;
        };
        let answer = if ok {
            Ok(json!({"providers": self.providers(environment)}))
        } else {
            Err(McError::new("Offline"))
        };
        self.hub.mc.reply(&self.hub.engine, index, answer);
        if ok {
            self.model.read[environment] = self.model.banked[environment];
        }
        self.model.refreshing[environment] = false;
        self.model.settling[environment] = false;
    }

    /// What the environment's account has; it always has its 5-hour window.
    fn providers(&self, environment: usize) -> Json {
        let banked = self.model.banked[environment];
        let options: Vec<Json> = (0..3)
            .filter(|kind| banked[*kind].left > 0)
            .map(|kind| {
                json!({
                    "creditId": credit_id(environment, kind, banked[kind].next),
                    "label": KINDS[kind],
                    "description": format!("Refills {}.", KINDS[kind]),
                    "availableCount": banked[kind].left,
                })
            })
            .collect();
        let total: u8 = banked.iter().map(|b| b.left).sum();
        json!([{
            "driver": "claudeAgent", "instanceId": format!("claude-{environment}"),
            "auth": {"email": format!("{environment}@x.io")},
            "usageLimits": {
                "checkedAt": "2026-03-10T11:00:00Z",
                "resetCredits": {"availableCount": total, "options": options},
                "windows": [{"kind": "session", "id": "5h", "label": "Session",
                    "usedPercent": 50.0, "resetsAt": "2026-03-10T15:00:00Z"}],
            },
        }])
    }

    fn rows(&self) -> Vec<Json> {
        usage(&self.hub)["limits"]["pools"][0]["credits"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    /// The row of a kind of an environment's account, if the page shows one.
    fn row(&self, environment: usize, kind: usize) -> Option<Json> {
        let account = format!("{environment}@x.io");
        self.rows().into_iter().find(|row| {
            row["account"]
                .as_str()
                .is_some_and(|a| a.contains(&account))
                && row["label"] == KINDS[kind]
        })
    }

    fn confirm(&mut self, question: &Question) {
        self.hub.dispatch(
            "usage.resetCredit",
            json!({"key": question.key, "creditId": question.credit}),
        );
        let m = &mut self.model;
        let (e, k) = (question.environment, question.kind);
        if m.using[e].is_some() || m.settling[e] {
            return;
        }
        let now = m.read[e][k];
        if now.left > 0 && credit_id(e, k, now.next) == question.credit {
            m.using[e] = Some((k, false));
            m.waiting.push(e);
            m.said[e][k].clear();
            m.sent.push((
                ENVIRONMENTS[e].to_owned(),
                json!({"instanceId": format!("claude-{e}"), "creditId": question.credit}),
            ));
        } else {
            m.said[e][k] = GONE.into();
        }
    }

    fn answer(&mut self, answer: Answer) {
        if self.model.waiting.is_empty() {
            return;
        }
        let environment = self.model.waiting.remove(0);
        let (kind, closed) = self.model.using[environment].take().unwrap();
        let sent = &self.model.sent;
        let index = {
            let calls = self.hub.mc.calls.borrow();
            let nth = sent
                .iter()
                .rposition(|(e, _)| e == ENVIRONMENTS[environment])
                .unwrap();
            calls
                .iter()
                .enumerate()
                .filter(|(_, call)| call.1 == RESET)
                .nth(nth)
                .unwrap()
                .0
        };
        let (reply, said) = match answer {
            Answer::Reset => {
                let banked = &mut self.model.banked[environment][kind];
                banked.left = banked.left.saturating_sub(1);
                banked.next += 1;
                (Ok(json!({"outcome": "reset"})), "Reset applied.")
            }
            Answer::NoCredit => (Ok(json!({"outcome": "noCredit"})), "No reset credit left."),
            Answer::Fails => (Err(McError::new("Offline")), "Offline"),
        };
        let answered = reply.is_ok();
        self.hub.mc.reply(&self.hub.engine, index, reply);
        if !closed && answered {
            // Every environment is asked, those already being read aside.
            self.model.refreshing = [true; 2];
            self.model.settling[environment] = true;
        }
        if !closed {
            self.model.said[environment][kind] = said.into();
        }
    }

    fn step(&mut self, op: &Op) -> Result<(), TestCaseError> {
        match op {
            Op::Ask(nth) => {
                let offered: Vec<(usize, usize, Json)> = (0..2)
                    .flat_map(|e| (0..3).map(move |k| (e, k)))
                    .filter_map(|(e, k)| Some((e, k, self.row(e, k)?)))
                    .filter(|(_, _, row)| {
                        row["available"] != 0 && row["busy"] == false && row["waiting"] == false
                    })
                    .collect();
                if !offered.is_empty() {
                    let (environment, kind, row) = &offered[nth % offered.len()];
                    self.model.question = Some(Question {
                        environment: *environment,
                        kind: *kind,
                        key: row["key"].as_str().unwrap().to_owned(),
                        credit: row["creditId"].as_str().unwrap().to_owned(),
                    });
                }
            }
            Op::Confirm => {
                if let Some(question) = self.model.question.take() {
                    self.confirm(&question);
                    self.model.confirmed = Some(question);
                }
            }
            Op::ConfirmAgain => {
                if let Some(question) = self.model.confirmed.clone()
                    && (self.model.using[question.environment].is_some()
                        || self.model.settling[question.environment])
                {
                    self.confirm(&question);
                }
            }
            Op::Answer(answer) => self.answer(*answer),
            Op::Read(environment) => self.read(*environment),
            Op::Refreshed(environment, ok) => self.refreshed(*environment, *ok),
            Op::Elsewhere(environment, kind, left) => {
                let banked = &mut self.model.banked[*environment][*kind];
                banked.left = *left;
                banked.next += 1;
            }
            Op::Reopen => {
                leave(&self.hub);
                self.hub.dispatch("usage.open", json!({}));
                self.model.question = None;
                self.model.confirmed = None;
                self.model.said = Default::default();
                for using in self.model.using.iter_mut().flatten() {
                    using.1 = true;
                }
                self.read(0);
                self.read(1);
            }
        }
        self.check()
    }

    fn check(&self) -> Result<(), TestCaseError> {
        let m = &self.model;
        let sent: Vec<(String, Json)> = self
            .hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|call| call.1 == RESET)
            .map(|call| (call.0.clone(), call.2.clone()))
            .collect();
        prop_assert_eq!(&sent, &m.sent);
        prop_assert_eq!(count(&self.hub, RESET), m.sent.len());
        for environment in 0..2 {
            let using = m.using[environment].map(|(kind, _)| kind);
            for (kind, label) in KINDS.iter().enumerate() {
                let row = self.row(environment, kind);
                let read = m.read[environment][kind];
                let said = &m.said[environment][kind];
                if read.left == 0 {
                    // Used up: gone, but for what came of it.
                    prop_assert!(said.is_empty() || row.is_some(), "{label} says nothing");
                    if let Some(row) = row {
                        prop_assert_eq!(&row["available"], 0);
                        prop_assert_eq!(&row["status"], said);
                    }
                    continue;
                }
                prop_assert!(row.is_some(), "{label} is banked and not shown");
                let row = row.unwrap();
                prop_assert_eq!(&row["available"], read.left);
                prop_assert_eq!(
                    &row["creditId"],
                    &json!(credit_id(environment, kind, read.next))
                );
                prop_assert_eq!(&row["status"], said);
                prop_assert_eq!(&row["busy"], using == Some(kind));
                prop_assert_eq!(
                    &row["waiting"],
                    m.settling[environment] || using.is_some_and(|used| used != kind)
                );
            }
        }
        Ok(())
    }
}

/// The order that matters most: asked about, used elsewhere and read, and
/// only then confirmed; then the one offered now, used up and read.
#[test]
fn a_reset_used_elsewhere_while_asked_about_is_not_sent() {
    let mut world = World::new();
    for op in [
        Op::Ask(0),
        Op::Elsewhere(0, 0, 1),
        Op::Read(0),
        Op::Confirm,
        Op::Ask(0),
        Op::Confirm,
        Op::ConfirmAgain,
        Op::Answer(Answer::Reset),
        Op::Read(0),
        Op::Reopen,
    ] {
        world.step(&op).unwrap();
    }
    assert_eq!(world.model.sent.len(), 1);
}

proptest! {
    // PROPTEST_CASES runs it longer.
    #![proptest_config(ProptestConfig {
        cases: std::env::var("PROPTEST_CASES").ok().and_then(|n| n.parse().ok()).unwrap_or(48),
        ..ProptestConfig::default()
    })]

    #[test]
    fn a_reset_is_sent_once_for_the_row_that_was_confirmed(
        ops in proptest::collection::vec(op(), 1..40),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.step(op)?;
        }
    }
}
