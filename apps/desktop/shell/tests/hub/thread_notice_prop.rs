//! `threadNotice`'s snoozed and woke notices as a state machine over the
//! open thread, its snooze and settling (this device's or another's), the
//! time that passes and when the MC answers (features/threads/snooze.feature).
//! A snoozed thread says so until its wake time; one that woke says so once
//! the user has opened it unseen or had it open as it woke, whatever visits
//! it since, until they dismiss it, it is snoozed again, or its snooze ends;
//! a settled thread says only that.

use chrono::{DateTime, SecondsFormat, Utc};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

/// The wall clock: 2026-09-21T14:13:20Z.
const NOW_MS: i64 = 1_790_000_000_000;
const MINUTE_MS: i64 = 60_000;
const COMMAND: &str = "orchestration.dispatchCommand";
const THREADS: [&str; 2] = ["t1", "t2"];

#[derive(Clone, Debug, Default)]
struct Thread {
    until: Option<i64>,
    settled: bool,
    visited: i64,
    /// The wake the user was told of, and whether they dismissed it.
    told: Option<(i64, bool)>,
}

#[derive(Debug)]
struct Model {
    now: i64,
    rev: i64,
    /// None: settings.
    open: Option<usize>,
    /// The open thread was snoozed when the shell last looked.
    asleep: bool,
    threads: [Thread; 2],
}

#[derive(Clone, Debug)]
enum Op {
    Open(Option<usize>),
    /// Any device snoozes the thread for so many minutes, or wakes it.
    Snooze(usize, Option<i64>),
    Settle(usize, bool),
    /// Another device visits the thread.
    Visit(usize),
    Wait(i64),
    /// The open thread's notice is acted on.
    Act,
    /// The MC answers what the shell asked, taking it or not.
    Answer(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => prop_oneof![Just(None), Just(Some(0)), Just(Some(1))].prop_map(Op::Open),
        3 => (0usize..2, prop_oneof![3 => (1i64..30).prop_map(Some), 1 => Just(None)])
            .prop_map(|(thread, minutes)| Op::Snooze(thread, minutes)),
        1 => (0usize..2, any::<bool>()).prop_map(|(thread, on)| Op::Settle(thread, on)),
        1 => (0usize..2).prop_map(Op::Visit),
        4 => (1i64..30).prop_map(Op::Wait),
        2 => Just(Op::Act),
        2 => any::<bool>().prop_map(Op::Answer),
    ]
}

fn iso(ms: i64) -> String {
    DateTime::<Utc>::from_timestamp_millis(ms)
        .expect("a time")
        .to_rfc3339_opts(SecondsFormat::Millis, true)
}

impl Model {
    fn send(&mut self, hub: &Hub) {
        self.rev += 1;
        let mut rows = vec![json!(["a", "p1", "project",
            {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}])];
        for (id, thread) in THREADS.iter().zip(&self.threads) {
            let mut row = json!({"id": id, "projectId": "p1", "title": id,
                "createdAt": iso(NOW_MS - MINUTE_MS), "updatedAt": iso(NOW_MS - MINUTE_MS),
                "lastVisitedAt": iso(thread.visited)});
            if let Some(until) = thread.until {
                row["snoozedUntil"] = json!(iso(until));
                row["snoozedAt"] = json!(iso(NOW_MS - MINUTE_MS));
            }
            if thread.settled {
                row["settledOverride"] = json!("settled");
            }
            rows.push(json!(["a", id, "thread", row]));
        }
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e",
                "rev": self.rev, "environment": {"environmentId": "env-1", "label": "Here",
                    "capabilities": {"threadSnooze": true, "threadSettlement": true,
                                     "threadVisitedTracking": true}}}],
                "rows": rows}),
        );
    }

    /// What the open thread says now.
    fn kind(&mut self) -> &'static str {
        let watched = std::mem::take(&mut self.asleep);
        let Some(open) = self.open else { return "" };
        let now = self.now;
        let thread = &mut self.threads[open];
        if thread.settled {
            thread.told = None;
            return "settled";
        }
        let Some(until) = thread.until else {
            thread.told = None;
            return "";
        };
        if until > now {
            thread.told = None;
            self.asleep = true;
            return "snoozed";
        }
        if thread.told.is_none_or(|(wake, _)| wake != until) {
            let unseen = watched || thread.visited < until;
            thread.told = unseen.then_some((until, false));
        }
        match thread.told {
            Some((_, false)) => "woke",
            _ => "",
        }
    }

    /// The MC answers every command waiting, its rows following the ones it
    /// takes; it never refuses a visit.
    fn answer(&mut self, hub: &Hub, takes: bool) {
        while let Some(index) = hub.mc.pending(COMMAND) {
            let command = hub.mc.calls.borrow()[index].2.clone();
            let kind = command["type"].as_str().unwrap_or_default().to_owned();
            let which = THREADS
                .iter()
                .position(|id| command["threadId"] == json!(id))
                .expect("a command for one of the threads");
            let taken = takes || kind == "thread.visit";
            if taken {
                let thread = &mut self.threads[which];
                match kind.as_str() {
                    "thread.visit" => {
                        let at = command["visitedAt"].as_str().expect("a visit's time");
                        let at = DateTime::parse_from_rfc3339(at).expect("a time");
                        thread.visited = thread.visited.max(at.timestamp_millis());
                    }
                    "thread.unsnooze" => thread.until = None,
                    "thread.unsettle" => thread.settled = false,
                    other => panic!("the shell sent {other}"),
                }
                self.send(hub);
            }
            hub.mc.reply(
                &hub.engine,
                index,
                if taken {
                    Ok(json!({}))
                } else {
                    Err(McError::new("Not now"))
                },
            );
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn a_wake_is_told_in_the_thread_until_dismissed(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let hub = Hub::clustered();
        hub.engine.set_wall_clock_origin(Some(NOW_MS as f64));
        hub.mc.set_ready(&hub.engine, true);
        let mut model = Model {
            now: NOW_MS,
            rev: 0,
            open: None,
            asleep: false,
            threads: Default::default(),
        };
        for thread in &mut model.threads {
            thread.visited = NOW_MS;
        }
        model.send(&hub);
        hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
        hub.advance(0);
        for op in ops {
            match op {
                Op::Open(which) => {
                    model.open = which;
                    match which {
                        None => hub.dispatch(
                            "settings.navigate", json!({"to": "/settings/general"})),
                        Some(which) => hub.dispatch(
                            "thread.open", json!({"key": format!("env-1:{}", THREADS[which])})),
                    }
                }
                Op::Snooze(which, minutes) => {
                    // Off the minute, so that no wait ends on a wake.
                    model.threads[which].until =
                        minutes.map(|m| model.now + m * MINUTE_MS - 500);
                    // Snoozing a settled thread brings it back.
                    if minutes.is_some() {
                        model.threads[which].settled = false;
                    }
                    model.send(&hub);
                }
                Op::Settle(which, on) => {
                    model.threads[which].settled = on;
                    if on {
                        model.threads[which].until = None;
                    }
                    model.send(&hub);
                }
                Op::Visit(which) => {
                    model.threads[which].visited = model.now;
                    model.send(&hub);
                }
                Op::Wait(minutes) => {
                    let ms = minutes * MINUTE_MS;
                    model.now += ms;
                    hub.advance(ms.unsigned_abs());
                }
                Op::Act => {
                    let now = hub.published("threadNotice");
                    match now["kind"].as_str() {
                        Some("snoozed") => hub.dispatch("threadNotice.wake", json!({})),
                        Some("woke") => {
                            let open = model.open.expect("the notice's thread");
                            if let Some((_, dismissed)) = &mut model.threads[open].told {
                                *dismissed = true;
                            }
                            hub.dispatch("threadNotice.dismissWoke", json!({}));
                        }
                        Some("settled") => hub.dispatch("threadNotice.unsettle", json!({})),
                        _ => {}
                    }
                }
                Op::Answer(takes) => model.answer(&hub, takes),
            }
            hub.advance(0);
            let kind = model.kind();
            let said = hub.published("threadNotice");
            prop_assert_eq!(said["kind"].as_str().unwrap_or(""), kind, "{} {:?}", &said, &model);
            if !kind.is_empty() {
                let open = THREADS[model.open.expect("a thread is open")];
                prop_assert_eq!(&said["threadKey"], &json!(format!("env-1:{open}")));
            }
            if kind.is_empty() {
                prop_assert_eq!(said, Json::Null);
            }
        }
    }
}
