//! The open thread's snooze notice as a state machine over the snooze, the
//! clock and which thread is open (features/threads/snooze.feature). The
//! notice says a thread is snoozed while its wake time is ahead, and says
//! it woke once that time passes with nothing else changing — no frame of
//! the MC's reports the crossing, so the controller's own timer must. Its
//! action asks the MC to wake the thread on show, and only while that
//! thread is still snoozed; a refusal leaves it snoozed and says why.

use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::toasts;

/// The wall clock the hub starts at: 2026-09-21T14:13:20Z.
const NOW_MS: i64 = 1_790_000_000_000;
const MINUTE_MS: i64 = 60_000;
const REFUSED: &str = "The thread cannot be woken";
const THREADS: [&str; 2] = ["t1", "t2"];

fn iso(ms: i64) -> String {
    chrono::DateTime::from_timestamp_millis(ms)
        .expect("a time")
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

#[derive(Clone, Debug, Default)]
struct Model {
    /// "" (settings), "t1" or "t2".
    open: &'static str,
    /// Each thread's wake time in minutes from the start; none: not snoozed.
    wake: [Option<i64>; 2],
    /// Minutes the clock has moved on.
    elapsed: i64,
    rev: i64,
}

impl Model {
    fn index(thread: &str) -> Option<usize> {
        THREADS.iter().position(|t| *t == thread)
    }

    /// The kind of notice the open thread has; "" for no notice at all.
    fn kind(&self) -> &'static str {
        let Some(index) = Model::index(self.open) else {
            return "";
        };
        match self.wake[index] {
            Some(wake) if wake > self.elapsed => "snoozed",
            // Past its wake time, unvisited since: it woke here.
            Some(_) => "woke",
            None => "",
        }
    }

    fn notice(&self) -> Json {
        match self.kind() {
            "snoozed" => json!({
                "threadKey": format!("env-1:{}", self.open),
                "kind": "snoozed",
                "title": "This thread is snoozed",
                "description": "Send a message to wake it",
                "actionLabel": "Wake now",
                "busy": false,
            }),
            "woke" => json!({
                "threadKey": format!("env-1:{}", self.open),
                "kind": "woke",
                "title": "Thread woke from snooze",
                "description": "Send a message to continue",
                "actionLabel": "",
                "busy": false,
            }),
            _ => Json::Null,
        }
    }

    /// Both threads as the MC now has them, in one `shell.rows` frame.
    fn send(&mut self, hub: &Hub) {
        self.rev += 1;
        let rows: Vec<Json> = THREADS
            .iter()
            .enumerate()
            .map(|(index, thread)| {
                let mut row = json!({"id": thread, "projectId": "p1", "title": thread,
                    "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z"});
                if let Some(wake) = self.wake[index] {
                    row["snoozedAt"] = json!(iso(NOW_MS - MINUTE_MS));
                    row["snoozedUntil"] = json!(iso(NOW_MS + wake * MINUTE_MS));
                }
                json!([thread, "thread", row])
            })
            .collect();
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": self.rev, "rows": rows}),
        );
    }
}

#[derive(Clone, Debug)]
enum Op {
    /// The user, or another client, snoozes a thread for `minutes`.
    Snooze(usize, i64),
    /// Its snooze ends elsewhere.
    Clear(usize),
    /// Another thread, or the settings page, is shown.
    Open(&'static str),
    /// The clock moves on, with nothing else changing.
    Advance(i64),
    /// The notice's action; the MC answers, or refuses.
    Wake(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => (0usize..2, 1i64..40).prop_map(|(t, m)| Op::Snooze(t, m)),
        1 => (0usize..2).prop_map(Op::Clear),
        2 => prop_oneof![Just(""), Just("t1"), Just("t2")].prop_map(Op::Open),
        3 => (1i64..30).prop_map(Op::Advance),
        2 => any::<bool>().prop_map(Op::Wake),
    ]
}

/// The thread the MC's unanswered `thread.unsnooze` is for, with that
/// call's index.
fn pending_wake(hub: &Hub) -> Option<(usize, String)> {
    let index = hub.mc.pending_where("orchestration.dispatchCommand", |p| {
        p["type"] == json!("thread.unsnooze")
    })?;
    let thread = hub.mc.calls.borrow()[index].2["threadId"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    Some((index, thread))
}

/// Threads t1 and t2 on env-1, which snoozes, neither snoozed yet.
fn hub() -> Hub {
    let hub = Hub::clustered();
    hub.engine.set_wall_clock_origin(Some(NOW_MS as f64));
    hub.mc.set_ready(&hub.engine, true);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Here",
                            "capabilities": {"threadSnooze": true}}}],
        "rows": [
            ["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}],
            ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "t1"}],
            ["a", "t2", "thread", {"id": "t2", "projectId": "p1", "title": "t2"}],
        ]}),
    );
    hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
    hub.advance(0);
    hub
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn a_snoozed_thread_says_so_until_it_wakes_and_wakes_from_there(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let hub = hub();
        let mut model = Model::default();
        let check = |model: &Model| -> Result<(), TestCaseError> {
            hub.advance(0);
            prop_assert_eq!(hub.published("threadNotice"), model.notice());
            Ok(())
        };
        check(&model)?;
        for op in ops {
            match op {
                Op::Snooze(thread, minutes) => {
                    model.wake[thread] = Some(model.elapsed + minutes);
                    model.send(&hub);
                }
                Op::Clear(thread) => {
                    model.wake[thread] = None;
                    model.send(&hub);
                }
                Op::Open(thread) => {
                    model.open = thread;
                    if thread.is_empty() {
                        hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
                    } else {
                        hub.dispatch("thread.open", json!({"key": format!("env-1:{thread}")}));
                    }
                }
                Op::Advance(minutes) => {
                    // Nothing else changes: only the controller's own timer
                    // can turn the snoozed notice into the woke one.
                    model.elapsed += minutes;
                    hub.advance((minutes * MINUTE_MS) as u64);
                }
                Op::Wake(refuse) => {
                    let snoozed = model.kind() == "snoozed";
                    prop_assert!(pending_wake(&hub).is_none(), "a wake was left unanswered");
                    hub.dispatch("threadNotice.wake", Json::Null);
                    hub.advance(0);
                    let Some((index, thread)) = pending_wake(&hub) else {
                        // Nothing to wake: the MC is not asked at all.
                        prop_assert!(!snoozed, "the snoozed thread was not woken");
                        check(&model)?;
                        continue;
                    };
                    prop_assert!(snoozed, "a thread that is not snoozed was woken");
                    prop_assert_eq!(thread.as_str(), model.open);
                    if refuse {
                        hub.mc.reply(&hub.engine, index, Err(McError::new(REFUSED)));
                        hub.advance(0);
                        // Still snoozed, and the user is told why.
                        prop_assert!(
                            toasts(&hub).iter().any(|(title, description)| {
                                title == "Failed to wake thread" && description == REFUSED
                            }),
                            "the toasts are {:?}",
                            toasts(&hub)
                        );
                    } else {
                        hub.mc.reply(&hub.engine, index, Ok(json!({})));
                        // The MC's rows follow the command it accepted.
                        model.wake[Model::index(model.open).expect("a thread")] = None;
                        model.send(&hub);
                    }
                }
            }
            check(&model)?;
        }
        hub.ends();
    }
}
