//! What tests/native/tst_KeysToastRegression.cpp (the Qt client) found in
//! the toast stack, held here against `Toasts`.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::controllers::toasts::{Action, Run, Toasts};
use ljos::prelude::Engine;
use serde_json::json;

use crate::Hub;

type Log = Rc<RefCell<Vec<String>>>;

fn logging(log: &Log, entry: &str) -> impl Fn(&Engine) + 'static {
    let log = log.clone();
    let entry = entry.to_owned();
    move |_| log.borrow_mut().push(entry.clone())
}

fn items(hub: &Hub) -> Vec<serde_json::Value> {
    hub.published("toasts")["items"].as_array().unwrap().clone()
}

/// The undo shortcut ran the toast's third action as its second, the one
/// shown with a button: a toast offers two.
#[test]
fn run_action_skips_a_third_action() {
    let hub = Hub::new();
    let log = Log::default();
    hub.with_controller::<Toasts, _>(|t, e| {
        t.show_actions(
            e,
            "info",
            "Archived",
            "",
            vec![
                Action::new("Open", logging(&log, "Open")),
                Action::new("Retry", logging(&log, "Retry")),
                Action::new("Undo", logging(&log, "Undo")),
            ],
            0,
        )
    });
    assert!(!hub.with_controller::<Toasts, _>(|t, e| t.run_action(e, "Undo")));
    assert!(log.borrow().is_empty());
    assert_eq!(items(&hub).len(), 1);
}

/// Past five toasts the oldest used to drop off, a refused send's "Restore
/// prompt" with it and the prompt lost.
#[test]
fn a_persistent_toast_outlasts_any_number_of_newer_ones() {
    let hub = Hub::new();
    let log = Log::default();
    let id = hub.with_controller::<Toasts, _>(|t, e| {
        t.show(
            e,
            "error",
            "Send refused",
            "",
            Some(Action::new("Restore prompt", logging(&log, "restored"))),
            0,
        )
    });
    for _ in 0..12 {
        hub.with_controller::<Toasts, _>(|t, e| t.show(e, "info", "Saved", "", None, 0));
    }
    let shown = items(&hub);
    assert_eq!(shown.len(), 13);
    assert_eq!(shown.last().unwrap()["id"], json!(id));
    hub.dispatch(
        "notification.action",
        json!({"id": id, "actionId": "primary"}),
    );
    assert_eq!(*log.borrow(), ["restored"]);
}

/// An undo notice replaced by a toast with an Undo of its own kept counting
/// the changes it had stood for, so the next change read one thread too many.
#[test]
fn a_replaced_toast_counts_its_changes_afresh() {
    let hub = Hub::new();
    let nothing = || -> Run { Rc::new(|_: &Engine| {}) };
    let id =
        hub.with_controller::<Toasts, _>(|t, e| t.show_undo(e, "Snoozed", "Snoozed", nothing()));
    hub.with_controller::<Toasts, _>(|t, e| t.show_undo(e, "Snoozed", "Snoozed", nothing()));
    assert!(hub.with_controller::<Toasts, _>(|t, e| {
        t.replace(
            e,
            &id,
            "success",
            "Snoozed",
            "",
            vec![Action::new("Undo", |_: &Engine| {}).in_group("Snoozed")],
            0,
        )
    }));
    hub.with_controller::<Toasts, _>(|t, e| t.show_undo(e, "Snoozed", "Snoozed", nothing()));
    assert_eq!(items(&hub)[0]["title"], json!("Snoozed 2 threads"));
}
