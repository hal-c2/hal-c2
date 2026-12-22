//! `limitRecovery`'s resume and snooze controls as a state machine over what
//! reaches the open limited thread's row between the banner being drawn and
//! the click: another client's choice, a switch of agent, a later run or
//! reset, and the MC carrying out this client's own choice by its rule (a
//! choice the update leaves out keeps the stored one, stamped for the agent
//! now). The banner says it resumes only when the MC would (the stored
//! choice is for this run, reset and agent), a click sends exactly the
//! choice it was drawn with, or nothing (and says so) once the thread has
//! moved past that limit, and a snooze never turns on a resume it did not
//! show.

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
    snooze: bool,
    /// The agent the MC stamped it with.
    instance: &'static str,
}

#[derive(Clone, Debug)]
struct Model {
    run: u8,
    reset: u8,
    instance: &'static str,
    stored: Option<Choice>,
    /// The reset the thread is snoozed until, as the MC sets it.
    snoozed_until: Option<u8>,
    /// The banner's `resume` and `snooze` as last drawn, which a click sends.
    drawn: Option<Json>,
    drawn_snooze: Option<Json>,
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

    fn snoozed(&self) -> bool {
        self.stored
            .as_ref()
            .is_some_and(|c| c.run == self.run && c.reset == self.reset && c.snooze)
            && self.snoozed_until == Some(self.reset)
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
                "autoResume": c.auto_resume, "snooze": c.snooze, "instanceId": c.instance,
            });
        }
        if let Some(until) = self.snoozed_until {
            extra["snoozedUntil"] = json!(reset(until));
        }
        (Some(reset(self.reset)), extra)
    }

    /// The MC's row as this model holds it, under a new revision.
    fn send(&mut self, hub: &Hub) {
        self.rev += 1;
        let (reset, extra) = self.row();
        list(hub, reset, extra, self.rev);
    }

    /// An update saved now, as the MC merges and stamps it: a choice it
    /// leaves out keeps the one stored for this run and reset; a snooze sets
    /// the wake time, and turning it off clears the one it set.
    fn save(&mut self, auto_resume: Option<bool>, snooze: Option<bool>) {
        let same = self
            .stored
            .as_ref()
            .filter(|c| c.run == self.run && c.reset == self.reset);
        let auto_resume = auto_resume.unwrap_or(same.is_some_and(|c| c.auto_resume));
        let snooze = snooze.unwrap_or(same.is_some_and(|c| c.snooze));
        if snooze {
            self.snoozed_until = Some(self.reset);
        } else if let Some(previous) = self.stored.as_ref().filter(|c| c.snooze)
            && self.snoozed_until == Some(previous.reset)
        {
            self.snoozed_until = None;
        }
        self.stored = Some(Choice {
            run: self.run,
            reset: self.reset,
            auto_resume,
            snooze,
            instance: self.instance,
        });
    }
}

#[derive(Clone, Debug)]
enum Op {
    /// The banner is drawn: what its controls would send is what they show now.
    Draw,
    /// Another client saves a resume or snooze choice for the limit as it is now.
    OtherClient(bool),
    OtherClientSnooze(bool),
    /// The user switches the thread's agent in the composer.
    Switch(&'static str),
    /// The agent reports a later reset, or the thread runs and stops again.
    LaterReset,
    LaterRun,
    /// The user clicks the resume or snooze control as last drawn; the MC
    /// saves what it is sent.
    Click,
    ClickSnooze,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => Just(Op::Draw),
        2 => any::<bool>().prop_map(Op::OtherClient),
        1 => any::<bool>().prop_map(Op::OtherClientSnooze),
        1 => prop_oneof![Just("claude"), Just("codex")].prop_map(Op::Switch),
        1 => Just(Op::LaterReset),
        1 => Just(Op::LaterRun),
        3 => Just(Op::Click),
        2 => Just(Op::ClickSnooze),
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
    fn the_controls_send_what_they_showed_for_the_agent_it_was_saved_for(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let hub = Hub::clustered();
        hub.engine.set_wall_clock_origin(Some(NOW_MS));
        hub.mc.set_ready(&hub.engine, true);
        let mut model = Model {
            run: 1, reset: 0, instance: "claude", stored: None, snoozed_until: None,
            drawn: None, drawn_snooze: None, rev: 0,
        };
        model.send(&hub);
        hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
        for op in ops {
            match op {
                Op::Draw => {
                    model.drawn = Some(banner(&hub)["resume"].clone());
                    model.drawn_snooze = Some(banner(&hub)["snooze"].clone());
                }
                Op::OtherClient(auto_resume) => {
                    model.save(Some(auto_resume), None);
                    model.send(&hub);
                }
                Op::OtherClientSnooze(snooze) => {
                    model.save(None, Some(snooze));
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
                        prop_assert_eq!(&sent, &json!({
                            "runId": drawn["runId"], "resetAt": drawn["resetAt"],
                            "autoResume": drawn["autoResume"],
                        }));
                        hub.mc.reply(&hub.engine, index, Ok(json!({})));
                        model.save(sent["autoResume"].as_bool(), sent["snooze"].as_bool());
                        model.send(&hub);
                    } else {
                        prop_assert_eq!(calls(&hub), before);
                        prop_assert_eq!(banner(&hub)["error"].clone(), json!(MOVED_ON));
                    }
                }
                Op::ClickSnooze => {
                    let Some(drawn) = model.drawn_snooze.clone() else { continue };
                    let before = calls(&hub);
                    hub.dispatch("limitRecovery.snooze", drawn.clone());
                    let (reset, _) = model.row();
                    let current = drawn["runId"] == json!(format!("run-{}", model.run))
                        && drawn["resetAt"] == json!(reset);
                    if current {
                        let (index, sent) = last_update(&hub).expect("the MC was asked");
                        prop_assert_eq!(calls(&hub), before + 1);
                        prop_assert_eq!(&sent, &json!({
                            "runId": drawn["runId"], "resetAt": drawn["resetAt"],
                            "snooze": drawn["snooze"], "autoResume": drawn["autoResume"],
                        }));
                        hub.mc.reply(&hub.engine, index, Ok(json!({})));
                        model.save(sent["autoResume"].as_bool(), sent["snooze"].as_bool());
                        model.send(&hub);
                        // A snooze turns on no resume the banner did not show.
                        prop_assert_eq!(model.scheduled(), drawn["autoResume"] == json!(true));
                    } else {
                        prop_assert_eq!(calls(&hub), before);
                        prop_assert_eq!(banner(&hub)["error"].clone(), json!(MOVED_ON));
                    }
                }
            }
            let shown = banner(&hub);
            prop_assert_eq!(&shown["scheduled"], &json!(model.scheduled()), "{}", shown);
            prop_assert_eq!(&shown["resume"]["autoResume"], &json!(!model.scheduled()), "{}", shown);
            prop_assert_eq!(&shown["snoozed"], &json!(model.snoozed()), "{}", shown);
            prop_assert_eq!(&shown["snooze"]["snooze"], &json!(!model.snoozed()), "{}", shown);
            prop_assert_eq!(&shown["snooze"]["autoResume"], &json!(model.scheduled()), "{}", shown);
        }
    }
}
