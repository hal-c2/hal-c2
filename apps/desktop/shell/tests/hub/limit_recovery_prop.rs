//! `limitRecovery`'s resume control as a state machine over what reaches the
//! open limited thread's row between the banner being drawn and the click:
//! another client's choice, a switch of agent, a later run or reset, and the
//! MC carrying out this client's own choice. The banner says it resumes only
//! when the MC would (the stored choice is for this run, reset and agent),
//! and a click sends exactly the choice it was drawn with, or nothing (and
//! says so) once the thread has moved past that limit.

use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::limit_recovery::{NOW_MS, RESET, banner, last_update, list};

const LATER_RESET: &str = "2026-09-21T16:13:20Z";
const MOVED_ON: &str = "Not set: the thread has moved past that usage limit.";

#[derive(Clone, Debug, PartialEq)]
struct Choice {
    run: u8,
    reset: u8,
    auto_resume: bool,
    /// The agent the MC stamped it with.
    instance: &'static str,
}

#[derive(Clone, Debug)]
struct Model {
    run: u8,
    reset: u8,
    instance: &'static str,
    stored: Option<Choice>,
    /// The banner's `resume` as last drawn, which a click sends.
    drawn: Option<Json>,
    rev: i64,
}

impl Model {
    fn scheduled(&self) -> bool {
        self.stored.as_ref().is_some_and(|c| {
            c.run == self.run
                && c.reset == self.reset
                && c.auto_resume
                && c.instance == self.instance
        })
    }

    fn row(&self) -> (Option<&'static str>, Json) {
        let reset = |which: u8| if which == 0 { RESET } else { LATER_RESET };
        let mut extra = json!({
            "latestRunId": format!("run-{}", self.run),
            "modelSelection": {"instanceId": self.instance, "model": "m"},
        });
        if let Some(c) = &self.stored {
            extra["limitRecovery"] = json!({
                "runId": format!("run-{}", c.run), "resetAt": reset(c.reset),
                "autoResume": c.auto_resume, "instanceId": c.instance,
            });
        }
        (Some(reset(self.reset)), extra)
    }

    /// The MC's row as this model holds it, under a new revision.
    fn send(&mut self, hub: &Hub) {
        self.rev += 1;
        let (reset, extra) = self.row();
        list(hub, reset, extra, self.rev);
    }

    /// A choice saved now, as the MC stamps it.
    fn save(&mut self, auto_resume: bool) {
        self.stored = Some(Choice {
            run: self.run,
            reset: self.reset,
            auto_resume,
            instance: self.instance,
        });
    }
}

#[derive(Clone, Debug)]
enum Op {
    /// The banner is drawn: what its control would send is what it shows now.
    Draw,
    /// Another client saves a choice for the limit as it is now.
    OtherClient(bool),
    /// The user switches the thread's agent in the composer.
    Switch(&'static str),
    /// The agent reports a later reset, or the thread runs and stops again.
    LaterReset,
    LaterRun,
    /// The user clicks the control as last drawn; the MC saves what it is sent.
    Click,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => Just(Op::Draw),
        2 => any::<bool>().prop_map(Op::OtherClient),
        1 => prop_oneof![Just("claude"), Just("codex")].prop_map(Op::Switch),
        1 => Just(Op::LaterReset),
        1 => Just(Op::LaterRun),
        3 => Just(Op::Click),
    ]
}

fn calls(hub: &Hub) -> usize {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, m, p)| {
            m == "orchestration.dispatchCommand" && p["type"] == "thread.metadata.update"
        })
        .count()
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn the_resume_control_sends_what_it_showed_for_the_agent_it_was_saved_for(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let hub = Hub::clustered();
        hub.engine.set_wall_clock_origin(Some(NOW_MS));
        hub.mc.set_ready(&hub.engine, true);
        let mut model = Model { run: 1, reset: 0, instance: "claude", stored: None, drawn: None, rev: 0 };
        model.send(&hub);
        hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
        for op in ops {
            match op {
                Op::Draw => model.drawn = Some(banner(&hub)["resume"].clone()),
                Op::OtherClient(auto_resume) => {
                    model.save(auto_resume);
                    model.send(&hub);
                }
                Op::Switch(instance) => {
                    model.instance = instance;
                    model.send(&hub);
                }
                Op::LaterReset => {
                    model.reset = 1 - model.reset;
                    model.send(&hub);
                }
                Op::LaterRun => {
                    model.run += 1;
                    model.send(&hub);
                }
                Op::Click => {
                    let Some(drawn) = model.drawn.clone() else { continue };
                    let before = calls(&hub);
                    hub.dispatch("limitRecovery.resume", drawn.clone());
                    let (reset, _) = model.row();
                    let current = drawn["runId"] == json!(format!("run-{}", model.run))
                        && drawn["resetAt"] == json!(reset);
                    if current {
                        let (index, sent) = last_update(&hub).expect("the MC was asked");
                        prop_assert_eq!(calls(&hub), before + 1);
                        prop_assert_eq!(sent, json!({
                            "runId": drawn["runId"], "resetAt": drawn["resetAt"],
                            "autoResume": drawn["autoResume"],
                        }));
                        hub.mc.reply(&hub.engine, index, Ok(json!({})));
                        model.save(drawn["autoResume"] == json!(true));
                        model.send(&hub);
                    } else {
                        prop_assert_eq!(calls(&hub), before);
                        prop_assert_eq!(banner(&hub)["error"].clone(), json!(MOVED_ON));
                    }
                }
            }
            let shown = banner(&hub);
            prop_assert_eq!(&shown["scheduled"], &json!(model.scheduled()), "{}", shown);
            prop_assert_eq!(&shown["resume"]["autoResume"], &json!(!model.scheduled()), "{}", shown);
        }
    }
}
