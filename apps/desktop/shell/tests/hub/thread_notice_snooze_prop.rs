//! What the open thread's snooze notice *says*, and what its action does,
//! as a state machine over the snooze, the clock and which thread is open
//! (features/threads/snooze.feature). `thread_notice_prop` holds which
//! notice is shown; this one holds the words the user reads, that the wake
//! reaches the MC only for a thread that is really snoozed, and that a
//! refusal leaves the thread snoozed and says why.
//!
//! It also holds the controller's own wake timer: between its wake time
//! and the next frame nothing else tells the shell the thread is awake, so
//! with the timer gone a snoozed thread sits there saying it is snoozed.

use chrono::{DateTime, SecondsFormat, Utc};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::toasts;

/// The wall clock the hub starts at: 2026-09-21T14:13:20Z.
const NOW_MS: i64 = 1_790_000_000_000;
const MINUTE_MS: i64 = 60_000;
const COMMAND: &str = "orchestration.dispatchCommand";
const REFUSED: &str = "The thread cannot be woken";
const THREADS: [&str; 2] = ["t1", "t2"];

fn iso(ms: i64) -> String {
    DateTime::<Utc>::from_timestamp_millis(ms)
        .expect("a time")
        .to_rfc3339_opts(SecondsFormat::Millis, true)
}

#[derive(Clone, Debug, Default)]
struct Thread {
    /// When the snooze ends, in ms; none: awake.
    until: Option<i64>,
    /// The MC's visited watermark.
    visited: i64,
    /// The wake the user was told of, and whether they dismissed it.
    told: Option<(i64, bool)>,
}

#[derive(Debug)]
struct Model {
    now: i64,
    rev: i64,
    /// None: the settings page.
    open: Option<usize>,
    /// The thread that was open and snoozed when the shell last looked.
    asleep: Option<usize>,
    threads: [Thread; 2],
}

#[derive(Clone, Debug)]
enum Op {
    Open(Option<usize>),
    /// Any device snoozes the thread for so many minutes, or wakes it.
    Snooze(usize, Option<i64>),
    /// The clock moves on, with nothing else changing.
    Wait(i64),
    /// The notice's Wake now, whatever the notice says.
    Wake,
    /// The notice's Dismiss, whatever the notice says.
    Dismiss,
    /// The MC answers what the shell asked, taking it or not.
    Answer(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => prop_oneof![Just(None), Just(Some(0)), Just(Some(1))].prop_map(Op::Open),
        3 => (0usize..2, prop_oneof![3 => (1i64..30).prop_map(Some), 1 => Just(None)])
            .prop_map(|(thread, minutes)| Op::Snooze(thread, minutes)),
        4 => (1i64..30).prop_map(Op::Wait),
        2 => Just(Op::Wake),
        2 => Just(Op::Dismiss),
        3 => any::<bool>().prop_map(Op::Answer),
    ]
}

/// Every thread the shell has asked the MC to wake, oldest first.
fn woken(hub: &Hub) -> Vec<String> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, method, payload)| {
            method == COMMAND && payload["type"] == json!("thread.unsnooze")
        })
        .map(|(_, _, payload)| payload["threadId"].as_str().unwrap_or_default().to_owned())
        .collect()
}

impl Model {
    /// Both threads as the MC now has them.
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

    /// The kind of notice the open thread has; "" for no notice at all.
    fn kind(&mut self) -> &'static str {
        let watched = self.asleep.take() == self.open;
        let now = self.now;
        let Some(open) = self.open else {
            return "";
        };
        let Some(until) = self.threads[open].until else {
            self.threads[open].told = None;
            return "";
        };
        if until > now {
            self.threads[open].told = None;
            self.asleep = Some(open);
            return "snoozed";
        }
        let thread = &mut self.threads[open];
        if thread.told.is_none_or(|(wake, _)| wake != until) {
            // Opening the thread acknowledges the wake, so one that happened
            // while it was open is told all the same.
            let unseen = watched || thread.visited < until;
            thread.told = unseen.then_some((until, false));
        }
        match thread.told {
            Some((_, false)) => "woke",
            _ => "",
        }
    }

    /// Word for word what the open thread says above its composer.
    fn notice(&mut self) -> Json {
        let open = self.open;
        match self.kind() {
            "snoozed" => json!({
                "threadKey": format!("env-1:{}", THREADS[open.expect("a thread")]),
                "kind": "snoozed",
                "title": "This thread is snoozed",
                "label": "Snoozed",
                "description": "Send a message to wake it",
                "actionLabel": "Wake now",
                "busy": false,
            }),
            "woke" => json!({
                "threadKey": format!("env-1:{}", THREADS[open.expect("a thread")]),
                "kind": "woke",
                "title": "Thread woke from snooze",
                "label": "Woke from snooze",
                "description": "Send a message to continue",
                "actionLabel": "Dismiss",
                "busy": false,
            }),
            _ => Json::Null,
        }
    }

    /// The MC answers every command waiting, its rows following the ones it
    /// takes; it never refuses a visit.
    fn answer(&mut self, hub: &Hub, takes: bool) -> Result<(), TestCaseError> {
        while let Some(index) = hub.mc.pending(COMMAND) {
            let command = hub.mc.calls.borrow()[index].2.clone();
            let kind = command["type"].as_str().unwrap_or_default().to_owned();
            let which = THREADS
                .iter()
                .position(|id| command["threadId"] == json!(id))
                .expect("a command for one of the threads");
            let taken = takes || kind == "thread.visit";
            if taken {
                match kind.as_str() {
                    "thread.visit" => {
                        let at = command["visitedAt"].as_str().expect("a visit's time");
                        let at = DateTime::parse_from_rfc3339(at).expect("a time");
                        let thread = &mut self.threads[which];
                        thread.visited = thread.visited.max(at.timestamp_millis());
                    }
                    "thread.unsnooze" => self.threads[which].until = None,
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
                    Err(McError::new(REFUSED))
                },
            );
            hub.advance(0);
            if !taken {
                let said = toasts(hub);
                prop_assert!(
                    said.iter().any(|(title, description)| {
                        title == "Failed to wake thread" && description == REFUSED
                    }),
                    "the toasts are {said:?}"
                );
            }
        }
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn a_snoozed_thread_says_so_until_it_wakes_and_wakes_from_there(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let hub = Hub::clustered();
        hub.engine.set_wall_clock_origin(Some(NOW_MS as f64));
        hub.mc.set_ready(&hub.engine, true);
        let mut model = Model {
            now: NOW_MS,
            rev: 0,
            open: None,
            asleep: None,
            threads: Default::default(),
        };
        for thread in &mut model.threads {
            thread.visited = NOW_MS;
        }
        model.send(&hub);
        hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
        hub.advance(0);
        for op in ops {
            // What the thread said before the op, for the actions that only
            // the right notice offers.
            let shown = hub.published("threadNotice")["kind"].as_str().unwrap_or("").to_owned();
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
                    model.send(&hub);
                }
                Op::Wait(minutes) => {
                    // Nothing else changes: only the controller's own timer
                    // can turn the snoozed notice into the woke one.
                    let ms = minutes * MINUTE_MS;
                    model.now += ms;
                    hub.advance(ms.unsigned_abs());
                }
                Op::Wake => {
                    let before = woken(&hub);
                    hub.dispatch("threadNotice.wake", Json::Null);
                    hub.advance(0);
                    // Only a thread that is really snoozed is woken, and it
                    // is the open one.
                    let woken = woken(&hub);
                    prop_assert_eq!(
                        woken.len() - before.len(),
                        usize::from(shown == "snoozed"),
                        "{:?}",
                        &model
                    );
                    if woken.len() > before.len() {
                        let open = THREADS[model.open.expect("the notice's thread")];
                        prop_assert_eq!(woken.last().map(String::as_str), Some(open));
                    }
                }
                Op::Dismiss => {
                    if shown == "woke" {
                        let open = model.open.expect("the notice's thread");
                        if let Some((_, dismissed)) = &mut model.threads[open].told {
                            *dismissed = true;
                        }
                    }
                    hub.dispatch("threadNotice.dismissWoke", Json::Null);
                }
                Op::Answer(takes) => model.answer(&hub, takes)?,
            }
            hub.advance(0);
            prop_assert_eq!(hub.published("threadNotice"), model.notice(), "{:?}", &model);
        }
        hub.ends();
    }
}
