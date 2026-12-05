//! What tests/native/tst_KeysKeybindingsRegression.cpp (the Qt client) found
//! in the keymap, held here against `Keymap`.

use std::cell::Cell;
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::controllers::keybindings::{KeybindingsObject, Keymap};
use serde_json::{Value as Json, json};

use crate::Hub;

const REMOVE: &str = "hal-c2.removeKeybinding";

fn linux() -> (Hub, Keymap) {
    let hub = Hub::new();
    let keymap = Keymap::of(&hub.engine);
    keymap.set_mac(&hub.engine, false);
    (hub, keymap)
}

fn push(hub: &Hub, rules: Json) {
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.keybindings", "rules": rules}),
    );
}

fn row(keymap: &Keymap, command: &str, key: &str) -> Json {
    keymap
        .rows()
        .into_iter()
        .find(|r| r["command"] == command && r["key"] == key)
        .unwrap_or_else(|| panic!("no row {command} {key}"))
}

/// Counts what `name` notified.
fn count(hub: &Hub, name: &str) -> Rc<Cell<usize>> {
    let object = Bridge::main(&hub.engine)
        .singleton::<KeybindingsObject>(&hub.engine)
        .unwrap();
    let seen = Rc::new(Cell::new(0));
    let n = seen.clone();
    hub.engine
        .connect_by_name(object, &format!("{name}Changed"), move |_, _| {
            n.set(n.get() + 1)
        })
        .expect("a notify signal");
    seen
}

fn removes(hub: &Hub) -> Vec<Json> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, m, _)| m == REMOVE)
        .map(|(_, _, p)| p.clone())
        .collect()
}

/// A row sent its key as shown, "mod+shift+y" for a rule written
/// "shift+mod+y"; the MC matches the rule exactly, so the remove did nothing.
#[test]
fn a_row_removes_the_rule_as_written() {
    let (hub, keymap) = linux();
    let rules = json!([{"command": "thread.next", "key": "shift+mod+y"}]);
    push(&hub, rules.clone());
    assert_eq!(keymap.custom_count(), 1);
    let shown = row(&keymap, "thread.next", "mod+shift+y");
    keymap.remove(&hub.engine, &shown);
    let asked = removes(&hub);
    assert_eq!(
        asked,
        [json!({"command": "thread.next", "key": "shift+mod+y"})]
    );
    // The MC drops the rules equal to the one asked for, answers and
    // publishes what is left: the rule is gone from the keymap too.
    let kept: Vec<Json> = rules
        .as_array()
        .unwrap()
        .iter()
        .filter(|rule| **rule != asked[0])
        .cloned()
        .collect();
    hub.mc
        .answer(&hub.engine, REMOVE, Ok(json!({"rules": kept.clone()})));
    push(&hub, Json::Array(kept));
    assert_eq!(keymap.custom_count(), 0);
    assert!(
        !keymap
            .rows()
            .iter()
            .any(|r| r["command"] == "thread.next" && r["key"] == "mod+shift+y"),
        "the removed rule still binds"
    );
}

/// With a call already on its way, another one said "saving" changed when it
/// stayed true.
#[test]
fn saving_changes_only_when_it_does() {
    let (hub, keymap) = linux();
    push(
        &hub,
        json!([
            {"command": "thread.next", "key": "mod+y"},
            {"command": "thread.previous", "key": "mod+u"}
        ]),
    );
    let saving = count(&hub, "saving");
    keymap.remove(&hub.engine, &row(&keymap, "thread.next", "mod+y"));
    keymap.remove(&hub.engine, &row(&keymap, "thread.previous", "mod+u"));
    assert_eq!(saving.get(), 1);
    assert!(keymap.saving());
    assert_eq!(removes(&hub).len(), 2);

    hub.mc.answer(&hub.engine, REMOVE, Ok(json!({})));
    assert!(keymap.saving());
    assert_eq!(saving.get(), 1);
    hub.mc.answer(&hub.engine, REMOVE, Ok(json!({})));
    assert!(!keymap.saving());
    assert_eq!(saving.get(), 2);
}

/// A rule that does not parse, swapped for another that does not, changes
/// neither the rows nor how many rules there are, yet repainted the list.
#[test]
fn an_unparsed_rule_repaints_nothing() {
    let (hub, keymap) = linux();
    push(&hub, json!([{"command": "thread.next", "key": "mod+k+j"}]));
    assert_eq!(keymap.custom_count(), 1);
    let rows = keymap.rows();
    let bindings = count(&hub, "bindings");

    push(&hub, json!([{"command": "thread.next", "key": "mod+j+k"}]));
    assert_eq!(keymap.rows(), rows);
    assert_eq!(bindings.get(), 0);

    // Its count still tells: one more is a change.
    push(
        &hub,
        json!([
            {"command": "thread.next", "key": "mod+j+k"},
            {"command": "thread.previous", "key": "mod+j+k"}
        ]),
    );
    assert_eq!(keymap.custom_count(), 2);
    assert_eq!(bindings.get(), 1);
}
