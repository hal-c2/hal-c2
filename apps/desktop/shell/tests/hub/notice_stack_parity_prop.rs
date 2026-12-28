//! `noticeStack` as a state machine over which of the open thread's notices
//! its own controllers are showing (their published states), the stack's
//! expand and collapse, and changing threads (port of mobile-qt's
//! tst_NoticeStackProp). One notice is in front at a time, most pressing
//! first: the thread's error, a usage limit, what its provider says, the
//! answer to "/usage-limits", background work, then what the thread
//! itself is: settled, snoozed, or woken from a snooze.
//! Asking for the others only holds while there are others; going to
//! another thread, whose controllers show nothing, collapses the stack and
//! empties it.

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

fn key_of(thread: &str) -> String {
    format!("env-1:{thread}")
}

#[derive(Clone, Debug, Default)]
struct Model {
    /// "" (settings), "t1" or "t2".
    open: &'static str,
    error: bool,
    limit: bool,
    provider: bool,
    usage_limits: bool,
    /// ThreadNotice's: 0 none, 1 background, 2 settled, 3 snoozed, 4 woke.
    notice: u8,
    expanded: bool,
}

impl Model {
    fn order(&self) -> Vec<&'static str> {
        let mut order = Vec::new();
        if self.error {
            order.push("error");
        }
        if self.limit {
            order.push("limit");
        }
        if self.provider {
            order.push("provider");
        }
        if self.usage_limits {
            order.push("usageLimits");
        }
        match self.notice {
            1 => order.push("activity"),
            // The thread's own state, whichever it is, takes one slot.
            2 | 3 | 4 => order.push("settled"),
            _ => {}
        }
        order
    }

    fn settle(&mut self) {
        if self.order().len() < 2 {
            self.expanded = false;
        }
    }
}

#[derive(Clone, Debug)]
enum Op {
    /// One notice's controller starts or stops showing it.
    Show { which: u8, on: bool, notice: u8 },
    /// The user asks for the other notices.
    Expand,
    /// Escape: only the front one again.
    Collapse,
    /// Another thread (or settings): its controllers show nothing.
    Open(&'static str),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => (0u8..5, any::<bool>(), 0u8..5)
            .prop_map(|(which, on, notice)| Op::Show { which, on, notice }),
        1 => Just(Op::Expand),
        1 => Just(Op::Collapse),
        1 => prop_oneof![Just(""), Just("t1"), Just("t2")].prop_map(Op::Open),
    ]
}

fn hub() -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    let mut rows = vec![json!(["a", "p1", "project",
        {"id": "p1", "title": "Shop", "workspaceRoot": "/work/shop"}])];
    for thread in ["t1", "t2"] {
        rows.push(json!(["a", thread, "thread", {
            "id": thread, "projectId": "p1", "title": format!("Thread {thread}"),
            "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z",
        }]));
    }
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
        "environment": {"environmentId": "env-1", "label": "Here"}}], "rows": rows}),
    );
    hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
    hub.advance(0);
    hub
}

/// The `threadNotice` kind the model's `notice` stands for.
fn kind(notice: u8) -> &'static str {
    match notice {
        1 => "background",
        2 => "settled",
        3 => "snoozed",
        _ => "woke",
    }
}

fn show(hub: &Hub, key: &str, on: bool, value: Json) {
    Bridge::of(&hub.engine).publish(&hub.engine, key, if on { value } else { Json::Null });
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn notices_above_the_composer_show_one_at_a_time_most_pressing_first(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let hub = hub();
        let mut model = Model::default();
        let check = |model: &Model| -> Result<(), TestCaseError> {
            hub.advance(0);
            let order = model.order();
            let wanted = json!({
                "front": order.first().copied().unwrap_or(""),
                "behind": order.len().saturating_sub(1),
                "expanded": model.expanded,
                "order": order,
            });
            prop_assert_eq!(hub.published("noticeStack"), wanted);
            Ok(())
        };
        check(&model)?;
        for op in ops {
            match op {
                Op::Show { which, on, notice } => {
                    match which {
                        0 => model.error = on,
                        1 => model.limit = on,
                        2 => model.provider = on,
                        3 => model.usage_limits = on,
                        _ => model.notice = if on { notice } else { 0 },
                    }
                    model.settle();
                    match which {
                        0 => show(&hub, "threadError", on, json!({"message": "Rate limited"})),
                        1 => show(&hub, "limitRecovery", on, json!({"title": "Shown"})),
                        2 => show(&hub, "providerNotice", on, json!({"title": "Shown"})),
                        3 => show(
                            &hub,
                            "composer",
                            on,
                            json!({"usageLimits": {"accounts": []}}),
                        ),
                        _ => show(
                            &hub,
                            "threadNotice",
                            on && notice > 0,
                            json!({"kind": kind(notice)}),
                        ),
                    }
                }
                Op::Expand => {
                    model.expanded = model.order().len() > 1;
                    hub.dispatch("noticeStack.expand", Json::Null);
                }
                Op::Collapse => {
                    model.expanded = false;
                    hub.dispatch("noticeStack.collapse", Json::Null);
                }
                Op::Open(thread) => {
                    if thread != model.open {
                        model.open = thread;
                        model.error = false;
                        model.limit = false;
                        model.provider = false;
                        model.usage_limits = false;
                        model.notice = 0;
                        model.expanded = false;
                        if thread.is_empty() {
                            hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
                        } else {
                            hub.dispatch("thread.open", json!({"key": key_of(thread)}));
                        }
                    }
                }
            }
            check(&model)?;
        }
    }
}
