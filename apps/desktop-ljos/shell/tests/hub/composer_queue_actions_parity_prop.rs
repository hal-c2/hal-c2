//! One queue action at a time (tst_ComposerQueueProp.cpp `oneActionAtATime`):
//! Remove, and Send now (a steer into the running turn, or on a stopped
//! thread its own turn), each asks the MC once, and while one is unanswered
//! the thread's queue asks nothing more. The MC answers at once, late or by
//! refusing, the turn starts and stops, and the connection drops with an
//! action outstanding, which frees the queue again.

use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::composer::{DISPATCH, commands, on_threads, thread_row};
use crate::composer_queue::Streams;
use crate::page::failure;
use crate::workspace::{project, shell};

const CANCEL: &str = "queued-run.cancel";
const START: &str = "queued-run.start";
const STEER: &str = "queued-message.promote-to-steer";

#[derive(Clone, Debug)]
enum Op {
    Enqueue,
    /// Remove (true) or Send now on queued message `index`.
    Act(bool, usize),
    SetRunning,
    Hold,
    Refuse,
    AnswerHeld,
    Drop,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => Just(Op::Enqueue),
        3 => (any::<bool>(), 0usize..3).prop_map(|(r, i)| Op::Act(r, i)),
        1 => Just(Op::SetRunning),
        1 => Just(Op::Hold),
        1 => Just(Op::Refuse),
        1 => Just(Op::AnswerHeld),
        1 => Just(Op::Drop),
    ]
}

#[derive(Clone)]
struct Action {
    kind: &'static str,
    run: usize,
    refused: bool,
    /// The turn a steer goes into: the one running when it was sent.
    target: Option<String>,
}

#[derive(Default)]
struct Model {
    /// The open thread's queued runs, in order.
    queued: Vec<usize>,
    running: bool,
    /// The running turn's run ID, while one runs.
    active: Option<String>,
    holding: bool,
    refusing: bool,
    pending: Option<Action>,
    sent: Vec<(String, usize)>,
    /// The runs queued so far, numbered from 1 as the MC's are.
    runs: usize,
}

impl Model {
    /// What an accepted action did: the run left the queue, and one sent
    /// now runs.
    fn take(&mut self, action: &Action) {
        self.queued.retain(|r| *r != action.run);
        if action.kind == START {
            self.running = true;
            self.active = Some(format!("run-{}", action.run));
        }
    }
}

struct World {
    hub: crate::Hub,
    streams: Streams,
    model: Model,
}

impl World {
    fn new() -> World {
        let hub = on_threads(&["t1"]);
        let mut streams = Streams::default();
        streams.answer(&hub);
        World {
            hub,
            streams,
            model: Model::default(),
        }
    }

    fn set_running(&self, run: Option<&str>) {
        let mut row = thread_row("t1");
        if let Some(run) = run {
            row[3]["activeRunId"] = json!(run);
            row[3]["latestRunId"] = json!(run);
        }
        shell(&self.hub, vec![project(json!({})), row]);
    }

    /// The MC's side of an action it accepts. A steer goes into the turn
    /// it names, which must be the one running when it was sent.
    fn accept(&mut self, command: &Json, target: Option<&str>) {
        let kind = command["type"].as_str().unwrap_or_default();
        if kind == STEER {
            assert_eq!(
                command["targetRunId"].as_str(),
                target,
                "the turn the steer goes into: {command}"
            );
        }
        let run = if kind == STEER {
            &command["queuedRunId"]
        } else {
            &command["runId"]
        };
        let run = run.as_str().unwrap_or_default().to_owned();
        let status = if kind == START {
            "running"
        } else {
            "cancelled"
        };
        self.streams
            .set(&self.hub, "t1", "run", &run, json!({"status": status}));
        if kind == START {
            self.set_running(Some(&run));
        }
    }

    fn answer_pending(&mut self, refuse: bool, target: Option<&str>) {
        let index = self
            .hub
            .mc
            .pending_where(DISPATCH, |c| {
                [CANCEL, START, STEER].contains(&c["type"].as_str().unwrap_or_default())
            })
            .expect("an action is outstanding");
        let command = self.hub.mc.calls.borrow()[index].2.clone();
        if refuse {
            self.hub.mc.reply(
                &self.hub.engine,
                index,
                Err(failure("The run already started.")),
            );
        } else {
            self.accept(&command, target);
            self.hub.mc.reply(&self.hub.engine, index, Ok(json!({})));
        }
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Enqueue if self.model.queued.len() < 3 => {
                self.streams.enqueue(&self.hub, "t1", false, false);
                self.model.runs += 1;
                self.model.queued.push(self.model.runs);
            }
            Op::Act(remove, index) if index < self.model.queued.len() => {
                let run = self.model.queued[index];
                self.hub.dispatch(
                    if remove {
                        "composer.queue.remove"
                    } else {
                        "composer.queue.steer"
                    },
                    json!({"runId": format!("run-{run}")}),
                );
                let m = &mut self.model;
                if m.pending.is_some() {
                    return;
                }
                let action = Action {
                    kind: if remove {
                        CANCEL
                    } else if m.running {
                        STEER
                    } else {
                        START
                    },
                    run,
                    refused: m.refusing,
                    target: m.active.clone(),
                };
                m.sent.push((action.kind.to_owned(), run));
                if m.holding {
                    m.pending = Some(action);
                } else {
                    if !action.refused {
                        m.take(&action);
                    }
                    self.answer_pending(action.refused, action.target.as_deref());
                }
            }
            Op::SetRunning => {
                self.model.running = !self.model.running;
                self.model.active = self.model.running.then(|| "run-active".to_owned());
                self.set_running(self.model.active.as_deref());
            }
            Op::Hold if !self.model.holding => self.model.holding = true,
            Op::Refuse => self.model.refusing = !self.model.refusing,
            Op::AnswerHeld if self.model.holding => {
                self.model.holding = false;
                if let Some(action) = self.model.pending.take() {
                    if !action.refused {
                        self.model.take(&action);
                    }
                    self.answer_pending(action.refused, action.target.as_deref());
                }
            }
            Op::Drop => {
                // The action never reached the MC: the connection drops and
                // fails it, which frees the queue while still offline.
                self.model.holding = false;
                self.hub.mc.set_ready(&self.hub.engine, false);
                if self.model.pending.take().is_some() {
                    let index = self
                        .hub
                        .mc
                        .pending_where(DISPATCH, |c| {
                            [CANCEL, START, STEER].contains(&c["type"].as_str().unwrap_or_default())
                        })
                        .expect("an action is outstanding");
                    self.hub
                        .mc
                        .reply(&self.hub.engine, index, Err(failure("disconnected")));
                }
                let turn = self.hub.published("turn");
                assert_eq!(turn["queueBusy"], false, "queueBusy while offline: {turn}");
                self.streams.dropped();
                self.hub.mc.set_ready(&self.hub.engine, true);
                self.model.active = self.model.running.then(|| "run-active".to_owned());
                self.set_running(self.model.active.as_deref());
                self.streams.answer(&self.hub);
            }
            _ => {}
        }
    }

    fn check(&self) {
        // Other commands are not the queue's; a queue action must name its
        // run.
        let sent: Vec<(String, usize)> = commands(&self.hub)
            .iter()
            .filter_map(|c| {
                let kind = c["type"].as_str()?;
                let run = match kind {
                    CANCEL | START => &c["runId"],
                    STEER => &c["queuedRunId"],
                    _ => return None,
                };
                let run = run
                    .as_str()
                    .and_then(|r| r.strip_prefix("run-")?.parse().ok())
                    .unwrap_or_else(|| panic!("a queue action without its run: {c}"));
                Some((kind.to_owned(), run))
            })
            .collect();
        assert_eq!(sent, self.model.sent, "what was asked of the MC");
        let turn = self.hub.published("turn");
        assert_eq!(
            turn["queueBusy"],
            self.model.pending.is_some(),
            "queueBusy: {turn}"
        );
        let queued: Vec<usize> = turn["queue"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|e| e["runId"].as_str()?.strip_prefix("run-")?.parse().ok())
            .collect();
        assert_eq!(queued, self.model.queued, "the queue: {turn}");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn a_threads_queue_takes_one_action_at_a_time(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
