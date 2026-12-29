//! `Settings` and `settingsScope`: the MC's document read and saved at its
//! version, this device's preferences, and where a change applies
//! (features/settings/scopes-and-inheritance.feature,
//! features/settings/saving-settings.feature).

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::mpsc;
use std::time::Duration;

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::settings::{
    ENVIRONMENT_WIDE, KEPT_CHANGING, Map, NOT_LOADED, NOWHERE, Settings, SettingsObject,
};
use hal_c2_shell::controllers::settings_scope::{
    Environment, ProjectGroup, RECONNECT, SettingsScope,
};
use hal_c2_shell::json::{self, Json};
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::common::{call, js_value};

const READ: &str = "hal-c2.readSettings";
const WRITE: &str = "hal-c2.writeSettings";

fn map(json: Json) -> Map {
    match json {
        Json::Object(map) => map,
        other => panic!("not an object: {other}"),
    }
}

fn stale() -> McError {
    McError {
        message: "stale".into(),
        detail: json!({"_tag": "StaleSettings"}),
    }
}

/// Answers the oldest unanswered call to `method` on `environment`.
fn answer_on(hub: &Hub, environment: &str, method: &str, result: Result<Json, McError>) {
    let index = hub
        .mc
        .pending_on(environment, method)
        .unwrap_or_else(|| panic!("no unanswered {method} on {environment}"));
    hub.mc.reply(&hub.engine, index, result);
}

/// The payload of the last call to `method` on `environment`.
fn last(hub: &Hub, environment: &str, method: &str) -> Json {
    hub.mc
        .calls
        .borrow()
        .iter()
        .rev()
        .find(|(e, m, _)| e == environment && m == method)
        .map(|(_, _, p)| p.clone())
        .unwrap_or_else(|| panic!("no {method} on {environment}"))
}

fn count(hub: &Hub, method: &str) -> usize {
    hub.mc.methods().iter().filter(|m| *m == method).count()
}

/// The MC's config snapshot and the read it sets off.
fn load(hub: &Hub, settings: Json, version: i64) {
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config", "config": {"settings": settings, "keybindingRules": []}}),
    );
    answer_on(
        hub,
        "env-1",
        READ,
        Ok(json!({"settings": settings, "version": version})),
    );
}

fn toasts(hub: &Hub) -> Vec<(String, String)> {
    hub.published("toasts")["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|i| {
            (
                i["title"].as_str().unwrap_or_default().to_owned(),
                i["description"].as_str().unwrap_or_default().to_owned(),
            )
        })
        .collect()
}

fn object(hub: &Hub, name: &str) -> Json {
    let obj = hub.engine.singleton::<SettingsObject>().expect("Settings");
    json::from_value(&hub.engine, &hub.engine.read_by_name(obj, name))
}

/// A fresh config dir for the test, under the target's scratch space.
fn config_dir(test: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("hub-settings")
        .join(test);
    let _ = std::fs::remove_dir_all(&dir);
    dir
}

fn with_config(dir: &Path) -> Hub {
    Hub::with(Launch {
        config_dir: Some(dir.to_path_buf()),
        ..Launch::default()
    })
}

#[test]
fn the_document_arrives_with_the_config_snapshot() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    assert!(!settings.ready());
    let shape = json!({"type": "config", "environment": "env-1", "usageLimitsCommand": true});
    assert!(hub.mc.subscriptions().iter().any(|(_, s)| *s == shape));
    load(
        &hub,
        json!({"autoResumeLimitedThreads": true, "a": {"b": 2}}),
        4,
    );
    assert!(settings.ready());
    assert_eq!(settings.version(), 4);
    assert_eq!(settings.value("a.b"), Some(json!(2)));
    assert_eq!(
        settings.setting(&hub.engine, "autoResumeLimitedThreads"),
        Some(json!(true))
    );
    // Unset: its default; unknown: nothing.
    assert_eq!(
        settings.setting(&hub.engine, "diffLayout"),
        Some(json!("stacked"))
    );
    assert_eq!(settings.setting(&hub.engine, "nope"), None);
    assert_eq!(object(&hub, "ready"), json!(true));
    assert_eq!(object(&hub, "version"), json!(4));
    assert_eq!(object(&hub, "document")["a"], json!({"b": 2}));
    assert_eq!(object(&hub, "config")["keybindingRules"], json!([]));
}

#[test]
fn qml_reads_and_sets_rows_through_the_singleton() {
    let hub = Hub::new();
    load(&hub, json!({}), 1);
    let obj = hub.engine.singleton::<SettingsObject>().expect("Settings");
    let key = js_value(&hub.engine, "'sidebarAutoSettleAfterDays'");
    assert_eq!(
        call(&hub.engine, obj, "setting", std::slice::from_ref(&key)).to_number(),
        3.0
    );
    // QML's 5.0 goes out as the MC's 5.
    call(
        &hub.engine,
        obj,
        "set",
        &[key, js_value(&hub.engine, "5.0")],
    );
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {"sidebarAutoSettleAfterDays": 5}, "version": 1})
    );
}

#[test]
fn a_change_is_saved_at_the_version_read_and_a_default_is_stored_as_absence() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({"autoResumeLimitedThreads": true}), 7);
    settings.set(&hub.engine, "autoResumeLimitedThreads", json!(false));
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {}, "version": 7})
    );
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 8})));
    assert_eq!(settings.version(), 8);
    assert!(settings.is_default(&hub.engine, "autoResumeLimitedThreads"));
    // Nothing to change: nothing written.
    settings.set(&hub.engine, "autoResumeLimitedThreads", json!(false));
    assert_eq!(count(&hub, WRITE), 1);
}

// The MC keeps its stored idle compaction choice for a document that leaves
// it out (a client from before the choice), so its default is written.
#[test]
fn the_idle_compaction_default_is_written_not_left_out() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(
        &hub,
        json!({"idleCompaction": "beforeCacheExpires", "compactIdleThreads": true}),
        3,
    );
    settings.set(&hub.engine, "idleCompaction", json!("onReturn"));
    assert_eq!(
        last(&hub, "env-1", WRITE)["settings"]["idleCompaction"],
        json!("onReturn")
    );
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 4})));
    assert!(settings.is_default(&hub.engine, "idleCompaction"));
    settings.set(&hub.engine, "idleCompaction", json!("off"));
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 5})));
    settings.reset_all(&hub.engine, &["idleCompaction".into()]);
    assert_eq!(
        last(&hub, "env-1", WRITE)["settings"]["idleCompaction"],
        json!("onReturn")
    );
}

#[test]
fn a_stale_save_is_edited_again_over_what_the_other_editor_saved() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({}), 1);
    settings.write(&hub.engine, "providers.codex.enabled", json!(false));
    answer_on(&hub, "env-1", WRITE, Err(stale()));
    answer_on(
        &hub,
        "env-1",
        READ,
        Ok(json!({"settings": {"wordWrap": false}, "version": 2})),
    );
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {"wordWrap": false, "providers": {"codex": {"enabled": false}}}, "version": 2})
    );
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 3})));
    assert_eq!(
        settings.value("providers.codex.enabled"),
        Some(json!(false))
    );
    assert_eq!(settings.value("wordWrap"), Some(json!(false)));
    assert!(toasts(&hub).is_empty());
}

/// Two choices of one setting, and another client's save between them: the
/// first, tried again, does not come after the second (#4329).
#[test]
fn a_setting_changed_twice_keeps_the_second_choice() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({}), 1);
    settings.write(&hub.engine, "timestampFormat", json!("12-hour"));
    answer_on(&hub, "env-1", WRITE, Err(stale()));
    settings.write(&hub.engine, "timestampFormat", json!("24-hour"));
    // The second waits: only the first's save is under way.
    assert_eq!(count(&hub, WRITE), 1);
    answer_on(
        &hub,
        "env-1",
        READ,
        Ok(json!({"settings": {"wordWrap": false}, "version": 2})),
    );
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 3})));
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {"wordWrap": false, "timestampFormat": "24-hour"}, "version": 3})
    );
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 4})));
    assert_eq!(settings.value("timestampFormat"), Some(json!("24-hour")));
    assert!(hub.mc.pending(WRITE).is_none());
    assert!(toasts(&hub).is_empty());
}

/// Changed and changed back before the first save is answered: the second is
/// a change too, although the settings read last already hold its value.
#[test]
fn a_setting_changed_back_while_it_saves_is_saved_back() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({"wordWrap": false}), 1);
    settings.write(&hub.engine, "wordWrap", json!(true));
    settings.write(&hub.engine, "wordWrap", json!(false));
    let saved = last(&hub, "env-1", WRITE)["settings"].clone();
    // The MC tells every client of the save, then answers it.
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.settings", "settings": saved}),
    );
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 2})));
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {"wordWrap": false}, "version": 2})
    );
}

#[test]
fn a_change_waiting_behind_a_refused_save_is_saved() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({}), 1);
    settings.write(&hub.engine, "timestampFormat", json!("12-hour"));
    settings.write(&hub.engine, "timestampFormat", json!("24-hour"));
    answer_on(&hub, "env-1", WRITE, Err(McError::new("Disk full.")));
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {"timestampFormat": "24-hour"}, "version": 1})
    );
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 2})));
    assert_eq!(settings.value("timestampFormat"), Some(json!("24-hour")));
}

#[test]
fn a_save_that_stays_stale_gives_up_and_says_so() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({}), 1);
    let outcome = Rc::new(RefCell::new(None));
    let seen = outcome.clone();
    settings.change(
        &hub.engine,
        |s| {
            let mut s = s.clone();
            s.insert("k".into(), json!(1));
            s
        },
        move |_, error| *seen.borrow_mut() = Some(error),
    );
    for version in 2..=4 {
        answer_on(&hub, "env-1", WRITE, Err(stale()));
        answer_on(
            &hub,
            "env-1",
            READ,
            Ok(json!({"settings": {}, "version": version})),
        );
    }
    answer_on(&hub, "env-1", WRITE, Err(stale()));
    assert_eq!(*outcome.borrow(), Some(Some(KEPT_CHANGING.to_owned())));
    assert_eq!(settings.error(), KEPT_CHANGING);
    assert_eq!(count(&hub, WRITE), 4);
}

#[test]
fn a_read_overtaken_by_a_save_is_dropped() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({}), 1);
    // Another client saved: the push sets off a read.
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.settings", "settings": {"wordWrap": false}}),
    );
    settings.set(&hub.engine, "autoResumeLimitedThreads", json!(true));
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 2})));
    // The read answered late, with what it saw before the save.
    answer_on(
        &hub,
        "env-1",
        READ,
        Ok(json!({"settings": {}, "version": 1})),
    );
    assert_eq!(settings.version(), 2);
    assert_eq!(
        settings.setting(&hub.engine, "autoResumeLimitedThreads"),
        Some(json!(true))
    );
}

#[test]
fn a_change_before_the_document_is_read_is_refused() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    settings.set(&hub.engine, "autoResumeLimitedThreads", json!(true));
    assert_eq!(count(&hub, WRITE), 0);
    assert_eq!(settings.error(), NOT_LOADED);
    assert_eq!(
        toasts(&hub),
        [("Setting not saved".to_owned(), NOT_LOADED.to_owned())]
    );
}

#[test]
fn a_dropped_connection_unloads_until_the_next_read() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    hub.mc.set_ready(&hub.engine, true);
    load(&hub, json!({}), 3);
    hub.mc.set_ready(&hub.engine, false);
    assert!(!settings.ready());
    // An answer asked before the drop is not the restarted MC's.
    hub.mc.set_ready(&hub.engine, true);
    assert!(!settings.ready());
    load(&hub, json!({"wordWrap": false}), 1);
    assert!(settings.ready());
    assert_eq!(settings.version(), 1);
}

#[test]
fn pushed_keybindings_and_themes_are_told() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    let pushed = Rc::new(Cell::new(0));
    let themes = Rc::new(Cell::new(0));
    let (p, t) = (pushed.clone(), themes.clone());
    settings.on_keybindings_pushed(move |_| p.set(p.get() + 1));
    settings.on_themes_changed(move |_| t.set(t.get() + 1));
    load(&hub, json!({}), 1);
    // The snapshot's rules are not a push.
    assert_eq!(pushed.get(), 0);
    let rules = json!([{"key": "mod+k", "command": "commandPalette.toggle"}]);
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.keybindings", "rules": rules}),
    );
    assert_eq!(pushed.get(), 1);
    assert_eq!(settings.config()["keybindingRules"], rules);
    let theme = json!([{"id": "dusk"}]);
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.themes", "themes": theme}),
    );
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.themes", "themes": theme}),
    );
    assert_eq!(themes.get(), 1);
    assert_eq!(object(&hub, "themes"), theme);
}

#[test]
fn a_device_preference_is_saved_on_this_device_only() {
    let dir = config_dir("device-saved");
    let hub = with_config(&dir);
    let settings = Settings::of(&hub.engine);
    load(&hub, json!({}), 1);
    settings.set(&hub.engine, "diffLayout", json!("split"));
    assert_eq!(count(&hub, WRITE), 0);
    let file: Json =
        serde_json::from_slice(&std::fs::read(dir.join("preferences.json")).unwrap()).unwrap();
    assert_eq!(file, json!({"diffLayout": "split"}));
    assert_eq!(
        settings.setting(&hub.engine, "diffLayout"),
        Some(json!("split"))
    );
    assert_eq!(object(&hub, "device"), json!({"diffLayout": "split"}));
    // Read again by the next launch.
    let again = with_config(&dir);
    assert_eq!(
        Settings::of(&again.engine).device_value("diffLayout"),
        Some(json!("split"))
    );
    // Back to its default: gone from the file.
    settings.reset(&hub.engine, "diffLayout");
    let file: Json =
        serde_json::from_slice(&std::fs::read(dir.join("preferences.json")).unwrap()).unwrap();
    assert_eq!(file, json!({}));
}

#[test]
fn a_save_keeps_what_another_desktop_on_this_home_saved() {
    // Two desktops on one home share the file; neither has heard of the
    // other's save when it makes its own.
    let dir = config_dir("device-shared");
    let one = with_config(&dir);
    let two = with_config(&dir);
    let first = Settings::of(&one.engine);
    let second = Settings::of(&two.engine);
    let file = |dir: &Path| -> Json {
        serde_json::from_slice(&std::fs::read(dir.join("preferences.json")).unwrap()).unwrap()
    };
    assert!(first.write_device(&one.engine, "timestampFormat", json!("24-hour")));
    assert!(second.write_device(&two.engine, "appearance", json!("dark")));
    assert_eq!(
        file(&dir),
        json!({"timestampFormat": "24-hour", "appearance": "dark"})
    );
    // The saver keeps what it saved over, not only its own change.
    assert_eq!(
        second.device_value("timestampFormat"),
        Some(json!("24-hour"))
    );
    // A removal is carried over the same way, and keeps the rest.
    assert!(first.write_device(&one.engine, "timestampFormat", Json::Null));
    assert_eq!(file(&dir), json!({"appearance": "dark"}));
    assert_eq!(first.device_value("appearance"), Some(json!("dark")));
}

#[test]
fn a_save_of_one_entry_keeps_the_entries_another_desktop_saved() {
    // providerModelPreferences is saved whole, built from the desktop's own
    // copy: each desktop changes one provider's entry without having heard
    // of the other's.
    let dir = config_dir("device-shared-entries");
    let one = with_config(&dir);
    let two = with_config(&dir);
    let first = Settings::of(&one.engine);
    let second = Settings::of(&two.engine);
    let key = "providerModelPreferences";
    assert!(first.write_device(
        &one.engine,
        key,
        json!({"codex": {"modelOrder": ["a", "b"]}})
    ));
    assert!(second.write_device(&two.engine, key, json!({"claude": {"modelOrder": ["c"]}})));
    // A list is replaced whole: the first desktop's stale copy names no
    // claude entry, which stays as the second saved it.
    assert!(first.write_device(
        &one.engine,
        key,
        json!({"codex": {"modelOrder": ["b", "a"]}})
    ));
    assert_eq!(
        on_disk(&dir),
        map(json!({key: {
            "codex": {"modelOrder": ["b", "a"]},
            "claude": {"modelOrder": ["c"]},
        }}))
    );
}

/// Another desktop's save of the preferences file: written whole, by a
/// rename over it, as [`Settings`] saves.
fn saved_elsewhere(dir: &Path, text: &str) {
    let path = dir.join("preferences.json");
    let staging = dir.join("preferences.json.other.tmp");
    std::fs::write(&staging, text).unwrap();
    std::fs::rename(&staging, &path).unwrap();
}

/// Waits for the watcher to see the preferences file change, then hands
/// it over as the shell's loop does.
fn delivered(hub: &Hub, woken: &mpsc::Receiver<()>, until: impl Fn(&Hub) -> bool) {
    while !until(hub) {
        woken
            .recv_timeout(Duration::from_secs(10))
            .expect("the watcher wakes the shell");
        hal_c2_shell::controllers::settings::deliver(&hub.engine);
    }
}

#[test]
fn a_preference_another_desktop_saves_reaches_this_one() {
    let dir = config_dir("device-watched");
    std::fs::create_dir_all(&dir).unwrap();
    let hub = with_config(&dir);
    let settings = Settings::of(&hub.engine);
    let (wake, woken) = mpsc::channel();
    hal_c2_shell::controllers::settings::set_wake(&hub.engine, move || {
        let _ = wake.send(());
    });
    saved_elsewhere(&dir, "{\"timestampFormat\": \"24-hour\"}");
    delivered(&hub, &woken, |hub| {
        Settings::of(&hub.engine).device_value("timestampFormat") == Some(json!("24-hour"))
    });
    // Damaged by hand: what was last read stays, and saving is refused.
    saved_elsewhere(&dir, "[1, 2");
    delivered(&hub, &woken, |hub| {
        Settings::of(&hub.engine).device_unreadable()
    });
    assert_eq!(
        settings.device_value("timestampFormat"),
        Some(json!("24-hour"))
    );
    let reason = format!("Cannot read {}", dir.join("preferences.json").display());
    assert_eq!(settings.device_error(), reason);
    // Deleted: what was last read stays, and the next save writes it whole.
    std::fs::remove_file(dir.join("preferences.json")).unwrap();
    delivered(&hub, &woken, |hub| {
        !Settings::of(&hub.engine).device_unreadable()
    });
    assert_eq!(settings.device_error(), "");
    assert_eq!(
        settings.device_value("timestampFormat"),
        Some(json!("24-hour"))
    );
    assert!(settings.write_device(&hub.engine, "diffLayout", json!("split")));
    assert_eq!(
        on_disk(&dir),
        map(json!({"timestampFormat": "24-hour", "diffLayout": "split"}))
    );
    // Damaged again, then repaired: read again, the error gone.
    saved_elsewhere(&dir, "[1, 2");
    delivered(&hub, &woken, |hub| {
        Settings::of(&hub.engine).device_unreadable()
    });
    saved_elsewhere(&dir, "{\"wordWrap\": false}");
    delivered(&hub, &woken, |hub| {
        let s = Settings::of(&hub.engine);
        !s.device_unreadable() && s.device_value("wordWrap") == Some(json!(false))
    });
    assert_eq!(settings.device_error(), "");
}

#[test]
fn a_damaged_preferences_file_is_kept_and_nothing_is_saved_over_it() {
    let dir = config_dir("device-damaged");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("preferences.json"), "[1, 2").unwrap();
    let hub = with_config(&dir);
    let settings = Settings::of(&hub.engine);
    let reason = format!("Cannot read {}", dir.join("preferences.json").display());
    assert!(settings.device_unreadable());
    assert_eq!(settings.device_error(), reason);
    assert!(!settings.write_device(&hub.engine, "diffLayout", json!("split")));
    assert_eq!(
        std::fs::read_to_string(dir.join("preferences.json")).unwrap(),
        "[1, 2"
    );
    assert_eq!(toasts(&hub), [("Setting not saved".to_owned(), reason)]);
    // Repaired by hand and read again.
    std::fs::write(dir.join("preferences.json"), "{\"wordWrap\": false}").unwrap();
    settings.reload_device(&hub.engine);
    assert_eq!(settings.device_error(), "");
    assert_eq!(
        settings.setting(&hub.engine, "wordWrap"),
        Some(json!(false))
    );
}

#[test]
fn a_shell_without_a_config_dir_has_nowhere_to_keep_preferences() {
    let hub = Hub::new();
    let settings = Settings::of(&hub.engine);
    assert_eq!(settings.device_error(), "");
    assert!(!settings.write_device(&hub.engine, "diffLayout", json!("split")));
    assert_eq!(settings.device_error(), NOWHERE);
    assert_eq!(settings.device_value("diffLayout"), None);
}

#[test]
fn resetting_rows_together_saves_each_store_once() {
    let dir = config_dir("reset-all");
    let hub = with_config(&dir);
    let settings = Settings::of(&hub.engine);
    load(
        &hub,
        json!({"autoResumeLimitedThreads": true, "kept": 1}),
        1,
    );
    settings.set(&hub.engine, "diffLayout", json!("split"));
    settings.set(&hub.engine, "wordWrap", json!(false));
    settings.reset_all(
        &hub.engine,
        &[
            "diffLayout".into(),
            "wordWrap".into(),
            "autoResumeLimitedThreads".into(),
            "nope".into(),
        ],
    );
    assert!(settings.device().is_empty());
    assert_eq!(count(&hub, WRITE), 1);
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {"kept": 1}, "version": 1})
    );
}

// -- The scope --------------------------------------------------------------

struct Cluster {
    build_box_online: Rc<Cell<bool>>,
}

/// "Laptop" (this MC's env-1) and "Build box" (env-2); "hal-c2" has a
/// checkout on each, "shop" only on the laptop.
fn cluster(hub: &Hub) -> Cluster {
    let build_box_online = Rc::new(Cell::new(true));
    let online = build_box_online.clone();
    hub.mc.set_ready(&hub.engine, true);
    SettingsScope::of(&hub.engine).set_sources(
        &hub.engine,
        Rc::new(move |_| {
            vec![
                Environment {
                    id: "env-2".into(),
                    label: "Build box".into(),
                    online: online.get(),
                },
                Environment {
                    id: "env-1".into(),
                    label: "Laptop".into(),
                    online: true,
                },
            ]
        }),
        Rc::new(|_| {
            vec![
                ProjectGroup {
                    key: "hal-c2".into(),
                    title: "hal-c2".into(),
                    member_keys: vec!["env-1:p1".into(), "env-2:p9".into()],
                    members: vec![("env-1".into(), "p1".into()), ("env-2".into(), "p9".into())],
                },
                ProjectGroup {
                    key: "shop".into(),
                    title: "shop".into(),
                    member_keys: vec!["env-1:p2".into()],
                    members: vec![("env-1".into(), "p2".into())],
                },
            ]
        }),
    );
    Cluster { build_box_online }
}

/// What each environment's `config` shape says first. The laptop's frame
/// also reaches the shell's own subscription, whose read is answered.
fn documents(hub: &Hub, laptop: Json, build_box: Json) {
    let own = json!({"settings": laptop, "version": 1});
    for (environment, settings) in [("env-1", laptop), ("env-2", build_box)] {
        hub.mc.frame(
            &hub.engine,
            "config",
            environment,
            json!({"t": "config", "config": {"settings": settings,
                "environment": {"capabilities": {"projectOverrides": environment == "env-1"}}}}),
        );
    }
    answer_on(hub, "env-1", READ, Ok(own));
}

#[test]
fn the_page_states_the_project_and_environment_being_edited() {
    let hub = Hub::new();
    cluster(&hub);
    let scope = hub.published("settingsScope");
    assert_eq!(scope["kind"], "all");
    assert_eq!(scope["projectLabel"], "All projects");
    assert_eq!(scope["environmentLabel"], "All environments");
    assert_eq!(scope["connective"], "across");
    // This machine first, the others by name.
    assert_eq!(
        scope["environments"],
        json!([{"id": "env-1", "label": "Laptop", "online": true, "capabilities": null,
                "readable": false},
               {"id": "env-2", "label": "Build box", "online": true, "capabilities": null,
                "readable": false}])
    );
    assert_eq!(
        scope["projects"],
        json!([{"key": "hal-c2", "title": "hal-c2"}, {"key": "shop", "title": "shop"}])
    );
    // Not on a settings page: nothing followed.
    assert!(SettingsScope::of(&hub.engine).targets().is_empty());
    hub.dispatch("settings.open", json!({}));
    assert_eq!(SettingsScope::of(&hub.engine).targets(), ["env-1", "env-2"]);
    // A device-only section follows nothing.
    hub.dispatch("settings.navigate", json!({"to": "/settings/appearance"}));
    assert!(SettingsScope::of(&hub.engine).targets().is_empty());
}

#[test]
fn a_refresh_that_moves_nothing_is_not_a_change_of_the_scope() {
    let hub = Hub::new();
    let cluster = cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    let heard = Rc::new(Cell::new(0));
    SettingsScope::of(&hub.engine).on_changed({
        let heard = heard.clone();
        move |_| heard.set(heard.get() + 1)
    });
    // A store change elsewhere (a thread renamed, a run ended).
    SettingsScope::of(&hub.engine).refresh(&hub.engine);
    assert_eq!(heard.get(), 0);
    // One that takes an environment away is news.
    cluster.build_box_online.set(false);
    SettingsScope::of(&hub.engine).refresh(&hub.engine);
    assert_eq!(heard.get(), 1);
    assert_eq!(SettingsScope::of(&hub.engine).targets(), ["env-1"]);
}

#[test]
fn changing_one_axis_of_the_scope_keeps_the_other() {
    let hub = Hub::new();
    cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    hub.dispatch("settingsScope.project", json!({"key": "hal-c2"}));
    hub.dispatch("settingsScope.environment", json!({"id": "env-1"}));
    let scope = hub.published("settingsScope");
    assert_eq!(
        (
            &scope["kind"],
            &scope["projectLabel"],
            &scope["environmentLabel"],
            &scope["connective"]
        ),
        (
            &json!("project"),
            &json!("hal-c2"),
            &json!("Laptop"),
            &json!("on")
        )
    );
    hub.dispatch("settingsScope.environment", json!({"id": "env-2"}));
    assert_eq!(hub.published("settingsScope")["projectKey"], "hal-c2");
    assert_eq!(SettingsScope::of(&hub.engine).project_on("env-2"), "p9");
    hub.dispatch("settingsScope.environment", json!({"id": ""}));
    assert_eq!(SettingsScope::of(&hub.engine).targets(), ["env-1", "env-2"]);
    hub.dispatch("settingsScope.project", json!({"key": ""}));
    hub.dispatch("settingsScope.environment", json!({"id": "env-1"}));
    let scope = hub.published("settingsScope");
    assert_eq!(
        (&scope["kind"], &scope["environmentId"]),
        (&json!("environment"), &json!("env-1"))
    );
}

#[test]
fn a_scope_that_no_longer_exists_says_why_and_saves_nothing() {
    let hub = Hub::new();
    cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    hub.dispatch("settingsScope.project", json!({"key": "gone"}));
    let scope = hub.published("settingsScope");
    assert_eq!(scope["kind"], "unavailable");
    assert_eq!(scope["projectLabel"], "Unavailable project");
    assert_eq!(
        scope["disabledReason"],
        "This project is no longer available."
    );
    hub.dispatch("settingsScope.project", json!({"key": "shop"}));
    hub.dispatch("settingsScope.environment", json!({"id": "env-2"}));
    assert_eq!(
        hub.published("settingsScope")["message"],
        "This project has no checkout on this environment."
    );
    hub.dispatch("settingsScope.project", json!({"key": ""}));
    hub.dispatch("settingsScope.environment", json!({"id": "env-9"}));
    let scope = hub.published("settingsScope");
    assert_eq!(scope["environmentLabel"], "Unavailable environment");
    assert_eq!(scope["editable"], false);
    let writes = count(&hub, WRITE) + count(&hub, READ);
    SettingsScope::of(&hub.engine).write(&hub.engine, |s, _| s, "");
    assert_eq!(count(&hub, WRITE) + count(&hub, READ), writes);
    assert_eq!(
        toasts(&hub),
        [(
            "Setting not saved".to_owned(),
            "This environment is no longer available.".to_owned()
        )]
    );
}

#[test]
fn an_environment_wide_change_is_saved_on_every_connected_environment() {
    let hub = Hub::new();
    cluster(&hub);
    load(&hub, json!({}), 1);
    hub.dispatch("settings.open", json!({}));
    documents(&hub, json!({"wordWrap": true}), json!({"wordWrap": false}));
    let settings = Settings::of(&hub.engine);
    // The first target's value shows, and the others differ.
    assert_eq!(
        settings.setting(&hub.engine, "autoResumeLimitedThreads"),
        Some(json!(false))
    );
    settings.set(&hub.engine, "autoResumeLimitedThreads", json!(true));
    answer_on(
        &hub,
        "env-1",
        READ,
        Ok(json!({"settings": {"a": 1}, "version": 3})),
    );
    answer_on(
        &hub,
        "env-2",
        READ,
        Ok(json!({"settings": {}, "version": 8})),
    );
    assert_eq!(
        last(&hub, "env-1", WRITE),
        json!({"settings": {"a": 1, "autoResumeLimitedThreads": true}, "version": 3})
    );
    assert_eq!(
        last(&hub, "env-2", WRITE),
        json!({"settings": {"autoResumeLimitedThreads": true}, "version": 8})
    );
}

#[test]
fn a_value_that_differs_between_environments_shows_as_mixed() {
    let hub = Hub::new();
    cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    documents(&hub, json!({"autoResumeLimitedThreads": true}), json!({}));
    let settings = Settings::of(&hub.engine);
    assert!(settings.mixed(&hub.engine, "autoResumeLimitedThreads"));
    assert!(!settings.is_default(&hub.engine, "autoResumeLimitedThreads"));
    assert_eq!(
        settings.setting(&hub.engine, "autoResumeLimitedThreads"),
        Some(json!(true))
    );
    // Device rows never are.
    assert!(!settings.mixed(&hub.engine, "wordWrap"));
}

#[test]
fn saving_on_some_environments_but_not_others_is_reported() {
    let hub = Hub::new();
    cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    documents(&hub, json!({}), json!({}));
    Settings::of(&hub.engine).set(&hub.engine, "autoResumeLimitedThreads", json!(true));
    answer_on(
        &hub,
        "env-1",
        READ,
        Ok(json!({"settings": {}, "version": 1})),
    );
    answer_on(&hub, "env-2", READ, Err(McError::new("disk full")));
    answer_on(&hub, "env-1", WRITE, Ok(json!({"version": 2})));
    assert_eq!(
        toasts(&hub),
        [(
            "Setting saved on some environments".to_owned(),
            "Could not update Build box. The other selected environments saved the change."
                .to_owned()
        )]
    );
}

#[test]
fn a_setting_cannot_be_changed_while_its_environment_is_disconnected() {
    let hub = Hub::new();
    let cluster = cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    hub.dispatch("settingsScope.environment", json!({"id": "env-2"}));
    cluster.build_box_online.set(false);
    SettingsScope::of(&hub.engine).refresh(&hub.engine);
    let settings = Settings::of(&hub.engine);
    let scope = hub.published("settingsScope");
    assert_eq!(scope["environments"][1]["online"], false);
    assert_eq!(scope["disabledReason"], RECONNECT);
    assert_eq!(settings.unreachable(&hub.engine), ["Build box"]);
    // No target, so the row reads this MC's document and saves nothing.
    assert_eq!(
        settings.disabled_reason(&hub.engine, "autoResumeLimitedThreads"),
        ""
    );
    assert!(!settings.supports(&hub.engine, "projectOverrides"));
}

#[test]
fn a_project_change_is_saved_as_an_override_and_a_reset_inherits_again() {
    let hub = Hub::new();
    cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    hub.dispatch("settingsScope.project", json!({"key": "hal-c2"}));
    documents(
        &hub,
        json!({"responseStreamingMode": "full"}),
        json!({"projectSettingsOverrides": {"p9": {"responseStreamingMode": "off"}}}),
    );
    let settings = Settings::of(&hub.engine);
    assert_eq!(
        settings.disabled_reason(&hub.engine, "autoResumeLimitedThreads"),
        ENVIRONMENT_WIDE
    );
    assert_eq!(
        settings.setting(&hub.engine, "responseStreamingMode"),
        Some(json!("full"))
    );
    assert!(settings.mixed(&hub.engine, "responseStreamingMode"));
    // Only the laptop has the capability.
    assert!(!settings.supports(&hub.engine, "projectOverrides"));
    settings.set(&hub.engine, "responseStreamingMode", json!("paragraph"));
    answer_on(
        &hub,
        "env-1",
        READ,
        Ok(json!({"settings": {"responseStreamingMode": "full"}, "version": 1})),
    );
    answer_on(
        &hub,
        "env-2",
        READ,
        Ok(json!({"settings": {}, "version": 1})),
    );
    assert_eq!(
        last(&hub, "env-1", WRITE)["settings"],
        json!({"responseStreamingMode": "full",
               "projectSettingsOverrides": {"p1": {"responseStreamingMode": "paragraph"}}})
    );
    assert_eq!(
        last(&hub, "env-2", WRITE)["settings"],
        json!({"projectSettingsOverrides": {"p9": {"responseStreamingMode": "paragraph"}}})
    );
    // The reset saves once the change before it has.
    for environment in ["env-1", "env-2"] {
        answer_on(&hub, environment, WRITE, Ok(json!({"version": 2})));
    }
    settings.reset(&hub.engine, "responseStreamingMode");
    answer_on(
        &hub,
        "env-2",
        READ,
        Ok(
            json!({"settings": {"projectSettingsOverrides": {"p9": {"responseStreamingMode": "off"}}}, "version": 2}),
        ),
    );
    assert_eq!(
        last(&hub, "env-2", WRITE)["settings"],
        json!({"projectSettingsOverrides": {}})
    );
}

#[test]
fn the_picked_project_follows_its_checkouts_to_a_new_key() {
    let hub = Hub::new();
    cluster(&hub);
    hub.dispatch("settings.open", json!({}));
    hub.dispatch("settingsScope.project", json!({"key": "shop"}));
    // Regrouped: shop's checkout is now under another key.
    SettingsScope::of(&hub.engine).set_sources(
        &hub.engine,
        Rc::new(|_| {
            vec![Environment {
                id: "env-1".into(),
                label: "Laptop".into(),
                online: true,
            }]
        }),
        Rc::new(|_| {
            vec![ProjectGroup {
                key: "repo:shop".into(),
                title: "shop".into(),
                member_keys: vec!["env-1:p2".into()],
                members: vec![("env-1".into(), "p2".into())],
            }]
        }),
    );
    let scope = hub.published("settingsScope");
    assert_eq!(
        (&scope["projectKey"], &scope["kind"]),
        (&json!("repo:shop"), &json!("project"))
    );
}

// -- The model ----------------------------------------------------------------

/// What another editor or this shell does to the MC's document, in any
/// order; the MC answers calls when the test says.
#[derive(Clone, Debug)]
enum Op {
    /// Another client saves; the MC pushes `config.settings`.
    Elsewhere(u8, u8),
    /// This shell changes a key.
    Change(u8, u8),
    /// The MC answers the oldest or the newest unanswered read or write: it
    /// works on several calls at once.
    AnswerRead(bool),
    AnswerWrite(bool),
    /// The MC fails the oldest unanswered write.
    Refuse,
    /// A device preference.
    Device(u8),
    /// This shell picks when idle Claude threads compact, its default too.
    SetIdle(u8),
    /// The connection drops and comes back.
    Reconnect,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0u8..3, 0u8..4).prop_map(|(k, v)| Op::Elsewhere(k, v)),
        3 => (0u8..3, 0u8..4).prop_map(|(k, v)| Op::Change(k, v)),
        4 => any::<bool>().prop_map(Op::AnswerRead),
        4 => any::<bool>().prop_map(Op::AnswerWrite),
        1 => Just(Op::Refuse),
        1 => (0u8..3).prop_map(Op::Device),
        2 => (0u8..3).prop_map(Op::SetIdle),
        1 => Just(Op::Reconnect),
    ]
}

/// `idleCompaction`'s choices; the first is its default.
const IDLE_MODES: [&str; 3] = ["onReturn", "beforeCacheExpires", "off"];

/// The MC as the model has it: one document and its version; a write at
/// another version is stale.
struct Server {
    document: Map,
    version: i64,
}

/// What the changes were told, against what the MC held then.
#[derive(Default)]
struct Told {
    /// The changes that have ended, in the order they did.
    ended: Vec<usize>,
    /// What this shell last saved under each key another client has not
    /// written since.
    choice: BTreeMap<String, Json>,
    /// The keys another client wrote last.
    theirs: BTreeSet<String>,
    /// Changes told they were saved, of which the MC held nothing.
    lost: Vec<String>,
}

struct World {
    hub: Hub,
    dir: PathBuf,
    server: Rc<RefCell<Server>>,
    changes: usize,
    told: Rc<RefCell<Told>>,
    device: Map,
    /// A write left out the idle compaction choice the MC held.
    idle_dropped: bool,
}

impl World {
    fn new(case: usize) -> World {
        let dir = config_dir(&format!("model-{case}"));
        let hub = with_config(&dir);
        hub.mc.set_ready(&hub.engine, true);
        let mut world = World {
            hub,
            dir,
            server: Rc::new(RefCell::new(Server {
                document: Map::new(),
                version: 1,
            })),
            changes: 0,
            told: Rc::default(),
            device: Map::new(),
            idle_dropped: false,
        };
        world.snapshot();
        world
    }

    fn snapshot(&mut self) {
        let document = self.server.borrow().document.clone();
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "env-1",
            json!({"t": "config", "config": {"settings": document}}),
        );
    }

    /// The MC tells its clients of a save.
    fn push(&self) {
        let document = self.server.borrow().document.clone();
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "env-1",
            json!({"t": "config.settings", "settings": document}),
        );
    }

    fn answer(&mut self, method: &str, newest: bool) {
        let calls = self.hub.mc.calls.borrow().len();
        let mut unanswered = (0..calls)
            .filter(|&i| self.hub.mc.is_pending(i) && self.hub.mc.calls.borrow()[i].1 == method);
        let index = if newest {
            unanswered.next_back()
        } else {
            unanswered.next()
        };
        let Some(index) = index else {
            return;
        };
        let payload = self.hub.mc.calls.borrow()[index].2.clone();
        let (document, version) = {
            let server = self.server.borrow();
            (server.document.clone(), server.version)
        };
        let result = if method == READ {
            Ok(json!({"settings": document, "version": version}))
        } else if payload["version"] == json!(version) {
            let next = map(payload["settings"].clone());
            self.idle_dropped |=
                document.contains_key("idleCompaction") && !next.contains_key("idleCompaction");
            *self.server.borrow_mut() = Server {
                document: next,
                version: version + 1,
            };
            // The save is told to every client before it is answered.
            self.push();
            Ok(json!({"version": version + 1}))
        } else {
            Err(stale())
        };
        self.hub.mc.reply(&self.hub.engine, index, result);
    }

    fn step(&mut self, op: Op) {
        let engine = &self.hub.engine;
        match op {
            Op::Elsewhere(k, v) => {
                let key = format!("k{k}");
                {
                    let mut server = self.server.borrow_mut();
                    server.document.insert(key.clone(), json!(v));
                    server.version += 1;
                    let mut told = self.told.borrow_mut();
                    told.choice.remove(&key);
                    told.theirs.insert(key);
                }
                self.push();
            }
            Op::Change(k, v) => {
                let index = self.changes;
                self.changes += 1;
                let (key, value) = (format!("k{k}"), json!(v));
                let (server, told) = (self.server.clone(), self.told.clone());
                let (edited, chosen) = (key.clone(), value.clone());
                Settings::of(engine).change(
                    engine,
                    move |s| {
                        let mut s = s.clone();
                        s.insert(edited.clone(), chosen.clone());
                        s
                    },
                    move |_, error| {
                        let mut told = told.borrow_mut();
                        told.ended.push(index);
                        if error.is_some() {
                            return;
                        }
                        if server.borrow().document.get(&key) == Some(&value) {
                            told.theirs.remove(&key);
                            told.choice.insert(key, value);
                        } else if !told.theirs.contains(&key) {
                            // Only another client's save this shell has not
                            // read yet makes a change look made already.
                            told.lost.push(format!("change {index}: {key} = {value}"));
                        }
                    },
                );
            }
            Op::AnswerRead(newest) => self.answer(READ, newest),
            Op::AnswerWrite(newest) => self.answer(WRITE, newest),
            Op::Refuse => {
                if let Some(index) = self.hub.mc.pending(WRITE) {
                    let refused = McError::new("Disk full.");
                    self.hub.mc.reply(engine, index, Err(refused));
                }
            }
            Op::Device(v) => {
                let value = if v == 0 { Json::Null } else { json!(v) };
                assert!(Settings::of(engine).write_device(engine, "deviceKey", value.clone()));
                if value.is_null() {
                    self.device.remove("deviceKey");
                } else {
                    self.device.insert("deviceKey".into(), value);
                }
            }
            Op::SetIdle(v) => {
                let mode = IDLE_MODES[v as usize];
                Settings::of(engine).set(engine, "idleCompaction", json!(mode));
            }
            Op::Reconnect => {
                self.hub.mc.set_ready(engine, false);
                assert!(!Settings::of(engine).ready());
                self.hub.mc.set_ready(engine, true);
                assert!(!Settings::of(engine).ready());
                self.snapshot();
            }
        }
    }

    /// Answers everything, then the snapshot a resubscription brings.
    fn settle(&mut self) {
        while self.hub.mc.pending(READ).is_some() || self.hub.mc.pending(WRITE).is_some() {
            self.answer(READ, false);
            self.answer(WRITE, false);
        }
        self.snapshot();
        self.answer(READ, false);
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn settings_converge_on_the_mcs_document(ops in proptest::collection::vec(op(), 1..40)) {
        static CASE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let mut world = World::new(CASE.fetch_add(1, std::sync::atomic::Ordering::Relaxed));
        for op in ops {
            world.step(op);
        }
        world.settle();
        let settings = Settings::of(&world.hub.engine);
        prop_assert!(settings.ready());
        let server = world.server.borrow();
        prop_assert_eq!(settings.settings(), server.document.clone());
        prop_assert_eq!(settings.version(), server.version);
        let told = world.told.borrow();
        // Every change was told how it went, once, in the order they were made.
        prop_assert_eq!(&told.ended, &(0..world.changes).collect::<Vec<_>>());
        // The last value saved here stands until another client writes one.
        prop_assert!(told.lost.is_empty(), "{:?}", told.lost);
        for (key, value) in &told.choice {
            prop_assert_eq!(server.document.get(key), Some(value), "{} went back", key);
        }
        prop_assert_eq!(settings.device(), world.device.clone());
        // The idle compaction choice is written, its default too: the MC would keep
        // the one it has for a document that leaves it out.
        prop_assert!(!world.idle_dropped);
        if !world.device.is_empty() {
            let file: Json = serde_json::from_slice(
                &std::fs::read(world.dir.join("preferences.json")).unwrap(),
            )
            .unwrap();
            prop_assert_eq!(file, Json::Object(world.device.clone()));
        }
    }
}

// -- Two desktops on one home -------------------------------------------------
//
// The state machine of desktop-qt's tst_DevicePreferencesProp: two desktops
// share preferences.json, each saves, hears the other's saves only once its
// watcher is delivered, and quits and starts again; and the file is broken
// by hand and repaired. The file holds every preference as it was last
// saved, by either, down to one entry of an object (one provider's models
// beside another's), and a desktop that has heard of a save, or started
// after it, shows it. A save of the value a desktop already shows changes
// nothing, even if the other saved another since. While the file does not
// read, a desktop that has found that out refuses saves and keeps what it
// showed, until it hears the file read again, or hears it deleted: then the
// next save writes what that desktop shows, with its change.

#[derive(Clone, Debug)]
enum SharedOp {
    Save(usize, usize, usize),
    SaveEntry(usize, usize, usize),
    Hear,
    Restart(usize),
    Break,
    Repair,
    Delete,
}

fn shared_op() -> impl Strategy<Value = SharedOp> {
    prop_oneof![
        2 => (0..2usize, 0..3usize, 0..3usize)
            .prop_map(|(d, k, v)| SharedOp::Save(d, k, v)),
        2 => (0..2usize, 0..2usize, 0..3usize)
            .prop_map(|(d, k, v)| SharedOp::SaveEntry(d, k, v)),
        1 => Just(SharedOp::Hear),
        1 => (0..2usize).prop_map(SharedOp::Restart),
        1 => Just(SharedOp::Break),
        1 => Just(SharedOp::Repair),
        1 => Just(SharedOp::Delete),
    ]
}

const SHARED_KEYS: [&str; 3] = ["appearance", "timestampFormat", "fontSizeInterface"];
/// Index 0 removes the preference.
const SHARED_VALUES: [&str; 3] = ["", "one", "two"];
/// A preference whose value is an object each save changes one entry of, as
/// providerModelPreferences is. No desktop holds it until one saves an entry.
const SHARED_OBJECT: &str = "providerModelPreferences";
const SHARED_ENTRIES: [&str; 2] = ["codex", "claude"];
const SHARED_BROKEN: &str = "{ not json";

/// The model: preferences.json as last saved, what each desktop holds,
/// whether the file is broken by hand or was deleted since it was last
/// written, and which desktop has found out the file does not read.
#[derive(Default)]
struct SharedModel {
    file: Map,
    view: [Map; 2],
    broken: bool,
    gone: bool,
    unreadable: [bool; 2],
}

impl SharedModel {
    /// One save: `next` is the desktop's view with its change, `change`
    /// that change alone. Whether the model expects it saved.
    fn save(&mut self, desktop: usize, next: &Map, change: impl FnOnce(&mut Map)) -> bool {
        if hal_c2_shell::controllers::settings::same_map(&self.view[desktop], next) {
            return true;
        }
        if self.broken {
            self.unreadable[desktop] = true;
        }
        if self.unreadable[desktop] {
            return false;
        }
        if self.gone {
            self.file = next.clone();
        } else {
            change(&mut self.file);
        }
        self.gone = false;
        self.view[desktop] = self.file.clone();
        true
    }
}

/// `object` with one entry set, or removed for an empty value.
fn with_entry(mut object: Map, entry: &str, value: &str) -> Map {
    if value.is_empty() {
        object.remove(entry);
    } else {
        object.insert(entry.into(), json!(value));
    }
    object
}

fn entries_of(map: &Map) -> Map {
    match map.get(SHARED_OBJECT) {
        Some(Json::Object(entries)) => entries.clone(),
        _ => Map::new(),
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 24, ..ProptestConfig::default() })]

    #[test]
    fn two_desktops_on_one_home_keep_every_preference_either_saved(
        ops in proptest::collection::vec(shared_op(), 1..20),
    ) {
        static CASE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let case = CASE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = config_dir(&format!("device-shared-prop-{case}"));
        std::fs::create_dir_all(&dir).unwrap();
        let (senders, receivers): (Vec<_>, Vec<_>) =
            (0..2).map(|_| mpsc::channel::<()>()).unzip();
        let arm = |hub: &Hub, sender: &mpsc::Sender<()>| {
            let sender = sender.clone();
            hal_c2_shell::controllers::settings::set_wake(&hub.engine, move || {
                let _ = sender.send(());
            });
        };
        let mut hubs = [with_config(&dir), with_config(&dir)];
        for (hub, sender) in hubs.iter().zip(&senders) {
            arm(hub, sender);
        }
        let mut model = SharedModel::default();
        // After a save: as the model says, the file, the saver's view of
        // it, and whether it refuses.
        macro_rules! check {
            ($desktop:expr, $saved:expr, $expected:expr) => {{
                let (desktop, saved, expected) = ($desktop, $saved, $expected);
                prop_assert_eq!(saved, expected);
                if model.broken {
                    prop_assert_eq!(
                        std::fs::read_to_string(dir.join("preferences.json")).unwrap(),
                        SHARED_BROKEN
                    );
                } else {
                    prop_assert_eq!(on_disk(&dir), model.file.clone());
                }
                let settings = Settings::of(&hubs[desktop].engine);
                prop_assert_eq!(settings.device(), model.view[desktop].clone());
                prop_assert_eq!(settings.device_unreadable(), model.unreadable[desktop]);
            }};
        }
        for op in ops {
            match op {
                SharedOp::Save(desktop, key, value) => {
                    let key = SHARED_KEYS[key];
                    let value = SHARED_VALUES[value];
                    let hub = &hubs[desktop];
                    let settings = Settings::of(&hub.engine);
                    let written = if value.is_empty() {
                        Json::Null
                    } else {
                        json!(value)
                    };
                    let saved = settings.write_device(&hub.engine, key, written);
                    let next = with_entry(model.view[desktop].clone(), key, value);
                    let expected = model.save(desktop, &next, |file| {
                        *file = with_entry(file.clone(), key, value);
                    });
                    check!(desktop, saved, expected);
                }
                SharedOp::SaveEntry(desktop, entry, value) => {
                    let entry = SHARED_ENTRIES[entry];
                    let value = SHARED_VALUES[value];
                    let hub = &hubs[desktop];
                    let settings = Settings::of(&hub.engine);
                    // One entry of the object, built from what the desktop
                    // holds, as the callers of write_device do.
                    let entries =
                        with_entry(entries_of(&model.view[desktop]), entry, value);
                    let saved = settings.write_device(
                        &hub.engine,
                        SHARED_OBJECT,
                        Json::Object(entries.clone()),
                    );
                    let mut next = model.view[desktop].clone();
                    next.insert(SHARED_OBJECT.into(), Json::Object(entries.clone()));
                    // Only the entry this desktop changed: one it never
                    // held, removed, is left as the other saved it. A file
                    // without the object takes this desktop's whole, as
                    // the MC's carry_over does.
                    let wanted = (!value.is_empty()).then(|| json!(value));
                    let changed = entries_of(&model.view[desktop]).get(entry) != wanted.as_ref();
                    let expected = model.save(desktop, &next, |file| {
                        let entries = match file.get(SHARED_OBJECT) {
                            Some(Json::Object(held)) => {
                                if changed {
                                    with_entry(held.clone(), entry, value)
                                } else {
                                    held.clone()
                                }
                            }
                            _ => entries,
                        };
                        file.insert(SHARED_OBJECT.into(), Json::Object(entries));
                    });
                    check!(desktop, saved, expected);
                }
                SharedOp::Hear => {
                    if model.broken {
                        model.unreadable = [true, true];
                    } else if model.gone {
                        model.unreadable = [false, false];
                    } else {
                        model.view = [model.file.clone(), model.file.clone()];
                        model.unreadable = [false, false];
                    }
                    for (desktop, hub) in hubs.iter().enumerate() {
                        let view = model.view[desktop].clone();
                        let unreadable = model.unreadable[desktop];
                        delivered(hub, &receivers[desktop], |hub| {
                            let settings = Settings::of(&hub.engine);
                            hal_c2_shell::controllers::settings::same_map(
                                &settings.device(),
                                &view,
                            ) && settings.device_unreadable() == unreadable
                        });
                        let settings = Settings::of(&hub.engine);
                        prop_assert_eq!(settings.device(), model.view[desktop].clone());
                        prop_assert_eq!(
                            settings.device_unreadable(),
                            model.unreadable[desktop]
                        );
                    }
                    if !model.broken {
                        prop_assert_eq!(on_disk(&dir), model.file.clone());
                    }
                }
                SharedOp::Restart(desktop) => {
                    model.view[desktop] =
                        if model.broken { Map::new() } else { model.file.clone() };
                    model.unreadable[desktop] = model.broken;
                    hubs[desktop] = with_config(&dir);
                    arm(&hubs[desktop], &senders[desktop]);
                    let settings = Settings::of(&hubs[desktop].engine);
                    prop_assert_eq!(settings.device(), model.view[desktop].clone());
                    prop_assert_eq!(
                        settings.device_unreadable(),
                        model.unreadable[desktop]
                    );
                }
                SharedOp::Break => {
                    if !model.broken {
                        saved_elsewhere(&dir, SHARED_BROKEN);
                        model.broken = true;
                        model.gone = false;
                    }
                }
                SharedOp::Repair => {
                    if model.broken {
                        let text =
                            serde_json::to_string(&Json::Object(model.file.clone()))
                                .unwrap();
                        saved_elsewhere(&dir, &text);
                        model.broken = false;
                    }
                }
                // The person deletes it, damaged or not.
                SharedOp::Delete => {
                    if !model.gone {
                        let _ = std::fs::remove_file(dir.join("preferences.json"));
                        model.file = Map::new();
                        model.broken = false;
                        model.gone = true;
                    }
                }
            }
        }
    }
}

/// The preferences file as a map; empty while there is none.
fn on_disk(dir: &Path) -> Map {
    match std::fs::read(dir.join("preferences.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Json>(&bytes).ok())
    {
        Some(Json::Object(map)) => map,
        _ => Map::new(),
    }
}
