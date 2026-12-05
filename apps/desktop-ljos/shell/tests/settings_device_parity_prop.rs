//! Two desktops on one home share one device preferences file: any order of
//! saves, one desktop starting again, and the file deleted leaves each save's
//! keys in the file and shows each desktop what it last read or wrote. This is
//! mobile-qt's `tst_DevicePreferencesProp` and `tst_DevicePreferencesRegression`
//! as the shell has them: its writes are synchronous (no CoalescingWriter), so
//! the writes-in-flight commands do not exist; what remains is that a save
//! writes only its own keys over what the file holds now.

use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::mc::Disconnected;
use ljos::App;
use ljos::prelude::Engine;
use proptest::prelude::*;
use serde_json::{Map, Value, json};

const KEYS: [&str; 3] = ["timestampFormat", "fontSizeInterface", "appearance"];
const VALUES: [&str; 2] = ["one", "two"];

#[derive(Clone, Debug)]
enum Op {
    Save {
        d: usize,
        key: usize,
        value: Option<usize>,
    },
    Restart(usize),
    Delete,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        5 => (0..2usize, 0..KEYS.len(), prop::option::weighted(0.8, 0..VALUES.len()))
            .prop_map(|(d, key, value)| Op::Save { d, key, value }),
        2 => (0..2usize).prop_map(Op::Restart),
        1 => Just(Op::Delete),
    ]
}

/// A desktop on `path`: its own engine (its own view and watcher), with no
/// QML, since only Settings is under test.
fn desktop(path: &std::path::Path) -> (Engine, Settings) {
    let engine = App::new("test")
        .register(hal_c2_shell::register)
        .build_engine();
    hal_c2_shell::start(
        &engine,
        &Launch::default(),
        Rc::new(Disconnected::default()),
    );
    let settings = Settings::of(&engine);
    settings.set_device_path(&engine, Some(path.to_owned()));
    (engine, settings)
}

fn on_disk(path: &std::path::Path) -> Option<Map<String, Value>> {
    let bytes = std::fs::read(path).ok()?;
    serde_json::from_slice::<Value>(&bytes)
        .ok()?
        .as_object()
        .cloned()
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(24))]

    #[test]
    fn a_save_writes_only_its_own_keys_over_what_the_file_holds(
        ops in prop::collection::vec(op(), 1..20),
    ) {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let path = home.path().join("preferences.json");
        let mut desks = [desktop(&path), desktop(&path)];
        let mut file: Option<Map<String, Value>> = None;
        let mut base: [Map<String, Value>; 2] = [Map::new(), Map::new()];

        for op in ops {
            match op {
                Op::Save { d, key, value } => {
                    let mut next = base[d].clone();
                    match value {
                        Some(v) => { next.insert(KEYS[key].into(), json!(VALUES[v])); }
                        None => { next.remove(KEYS[key]); }
                    }
                    let (engine, settings) = &desks[d];
                    prop_assert!(settings.set_device_settings(engine, next.clone()));
                    if next != base[d] {
                        // Only the keys this save changes go over the file.
                        let mut disk = file.clone().unwrap_or_else(|| base[d].clone());
                        for k in KEYS {
                            if base[d].get(k) != next.get(k) {
                                match next.get(k) {
                                    Some(v) => { disk.insert(k.into(), v.clone()); }
                                    None => { disk.remove(k); }
                                }
                            }
                        }
                        file = Some(disk.clone());
                        base[d] = disk;
                    }
                }
                Op::Restart(d) => {
                    // A file that is gone reads as empty; the next save
                    // writes only its own keys.
                    desks[d] = desktop(&path);
                    base[d] = file.clone().unwrap_or_default();
                }
                Op::Delete => {
                    let _ = std::fs::remove_file(&path);
                    file = None;
                }
            }
            prop_assert_eq!(on_disk(&path), file.clone());
            for d in 0..2 {
                prop_assert_eq!(desks[d].1.device(), base[d].clone());
            }
        }
    }
}

/// Two saves before the file is heard: the second keeps the first's key
/// (writes are in place here, so nothing is lost to a stale base).
#[test]
fn two_saves_before_the_file_is_heard_both_stay() {
    let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let path = home.path().join("preferences.json");
    let (engine, settings) = desktop(&path);
    assert!(settings.write_device(&engine, "timestampFormat", json!("one")));
    assert!(settings.write_device(&engine, "fontSizeInterface", json!("two")));
    let file = on_disk(&path).unwrap();
    assert_eq!(file["timestampFormat"], json!("one"));
    assert_eq!(file["fontSizeInterface"], json!("two"));
}

/// A change back, once its own write has landed and before the file is heard,
/// is not lost to the base the desktop still held.
#[test]
fn a_change_back_after_the_write_landed_is_kept() {
    let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let path = home.path().join("preferences.json");
    let (engine, settings) = desktop(&path);
    assert!(settings.write_device(&engine, "appearance", json!("one")));
    assert!(settings.write_device(&engine, "appearance", Value::Null));
    assert!(on_disk(&path).unwrap().get("appearance").is_none());
    assert!(settings.write_device(&engine, "appearance", json!("one")));
    assert_eq!(on_disk(&path).unwrap()["appearance"], json!("one"));
    assert_eq!(settings.device_value("appearance"), Some(json!("one")));
}

// -- Hearing the file, and a file that does not read ----------------------
//
// mobile-qt's `tst_DevicePreferencesProp` `Hear`, `Break` and `Repair`
// commands. A desktop hears the file when `device_file_changed` runs (the
// watcher's wake, `deliver`, calls it); the saves are synchronous, so nothing
// waits to land. A file that does not read makes the desktop that finds out
// refuse saves and keep what it showed, until it hears the file read again or
// hears it deleted.

const OBJECT: &str = "providerModelPreferences";
const ENTRIES: [&str; 2] = ["codex", "claude"];

#[derive(Clone, Debug)]
enum Cmd {
    Save {
        d: usize,
        key: usize,
        value: Option<usize>,
    },
    SaveEntry {
        d: usize,
        entry: usize,
        value: Option<usize>,
    },
    /// The whole object removed, as against removing its last entry.
    DropObject(usize),
    Restart(usize),
    Hear,
    Break,
    Repair,
    Delete,
}

fn cmd() -> impl Strategy<Value = Cmd> {
    prop_oneof![
        4 => (0..2usize, 0..KEYS.len(), prop::option::weighted(0.8, 0..VALUES.len()))
            .prop_map(|(d, key, value)| Cmd::Save { d, key, value }),
        3 => (0..2usize, 0..ENTRIES.len(), prop::option::weighted(0.8, 0..VALUES.len()))
            .prop_map(|(d, entry, value)| Cmd::SaveEntry { d, entry, value }),
        1 => (0..2usize).prop_map(Cmd::DropObject),
        2 => (0..2usize).prop_map(Cmd::Restart),
        3 => Just(Cmd::Hear),
        2 => Just(Cmd::Break),
        2 => Just(Cmd::Repair),
        1 => Just(Cmd::Delete),
    ]
}

/// What a save changes, put over what the file holds, down to one entry of
/// the object.
fn over(
    mut disk: Map<String, Value>,
    read: &Map<String, Value>,
    next: &Map<String, Value>,
) -> Map<String, Value> {
    for k in KEYS {
        if read.get(k) != next.get(k) {
            match next.get(k) {
                Some(v) => {
                    disk.insert(k.into(), v.clone());
                }
                None => {
                    disk.remove(k);
                }
            }
        }
    }
    if read.get(OBJECT) != next.get(OBJECT) {
        let mine = next.get(OBJECT).and_then(Value::as_object);
        match (mine, disk.get(OBJECT).and_then(Value::as_object)) {
            (Some(mine), Some(held)) => {
                let was = read
                    .get(OBJECT)
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default();
                let mut entries = held.clone();
                for e in ENTRIES {
                    if was.get(e) != mine.get(e) {
                        match mine.get(e) {
                            Some(v) => {
                                entries.insert(e.into(), v.clone());
                            }
                            None => {
                                entries.remove(e);
                            }
                        }
                    }
                }
                disk.insert(OBJECT.into(), Value::Object(entries));
            }
            _ => match next.get(OBJECT) {
                Some(v) => {
                    disk.insert(OBJECT.into(), v.clone());
                }
                None => {
                    disk.remove(OBJECT);
                }
            },
        }
    }
    disk
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(32))]

    #[test]
    fn two_desktops_hear_a_file_that_breaks_is_repaired_or_deleted(
        cmds in prop::collection::vec(cmd(), 1..30),
    ) {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let path = home.path().join("preferences.json");
        let mut desks = [desktop(&path), desktop(&path)];
        // The file as last saved; whether it is there; whether it was broken
        // by hand; what each desktop shows, and which has found it broken.
        let mut file: Map<String, Value> = Map::new();
        let mut exists = false;
        let mut broken = false;
        let mut view: [Map<String, Value>; 2] = [Map::new(), Map::new()];
        let mut unreadable = [false, false];

        for cmd in cmds {
            match cmd {
                Cmd::Save { .. } | Cmd::SaveEntry { .. } | Cmd::DropObject(_) => {
                    let (d, mut next) = match cmd {
                        Cmd::Save { d, key, value } => {
                            let mut next = view[d].clone();
                            match value {
                                Some(v) => { next.insert(KEYS[key].into(), json!(VALUES[v])); }
                                None => { next.remove(KEYS[key]); }
                            }
                            (d, next)
                        }
                        Cmd::SaveEntry { d, entry, value } => {
                            let mut next = view[d].clone();
                            let mut entries = next.get(OBJECT).and_then(Value::as_object).cloned().unwrap_or_default();
                            match value {
                                Some(v) => { entries.insert(ENTRIES[entry].into(), json!(VALUES[v])); }
                                None => { entries.remove(ENTRIES[entry]); }
                            }
                            // Removing the last known entry still sends the
                            // object (empty, as Qt's SaveEntry does), so it
                            // merges entry by entry and keeps what another
                            // desktop added.
                            next.insert(OBJECT.into(), Value::Object(entries));
                            (d, next)
                        }
                        Cmd::DropObject(d) => {
                            let mut next = view[d].clone();
                            next.remove(OBJECT);
                            (d, next)
                        }
                        _ => unreachable!(),
                    };
                    next.retain(|_, v| !v.is_null());
                    let (engine, settings) = &desks[d];
                    let saved = settings.set_device_settings(engine, next.clone());
                    if next == view[d] {
                        prop_assert!(saved);
                    } else {
                        if broken { unreadable[d] = true; }
                        prop_assert_eq!(saved, !unreadable[d]);
                        if saved {
                            let disk = if exists { file.clone() } else { view[d].clone() };
                            file = over(disk, &view[d], &next);
                            exists = true;
                            view[d] = file.clone();
                        }
                    }
                }
                Cmd::Restart(d) => {
                    desks[d] = desktop(&path);
                    view[d] = if broken { Map::new() } else { file.clone() };
                    unreadable[d] = broken;
                }
                Cmd::Hear => {
                    for d in 0..2 {
                        let (engine, settings) = &desks[d];
                        settings.device_file_changed(engine);
                        if broken {
                            unreadable[d] = true;
                        } else {
                            unreadable[d] = false;
                            if exists { view[d] = file.clone(); }
                        }
                    }
                }
                Cmd::Break => {
                    std::fs::create_dir_all(home.path()).unwrap();
                    std::fs::write(&path, b"{ not json").unwrap();
                    broken = true;
                    exists = true;
                }
                Cmd::Repair => {
                    if !broken { continue; }
                    std::fs::write(&path, serde_json::to_vec(&file).unwrap()).unwrap();
                    broken = false;
                }
                Cmd::Delete => {
                    let _ = std::fs::remove_file(&path);
                    file = Map::new();
                    exists = false;
                    broken = false;
                }
            }
            if broken {
                prop_assert!(on_disk(&path).is_none() && path.exists());
            } else {
                prop_assert_eq!(on_disk(&path), if exists { Some(file.clone()) } else { None });
            }
            for d in 0..2 {
                prop_assert_eq!(desks[d].1.device(), view[d].clone());
                prop_assert_eq!(desks[d].1.device_unreadable(), unreadable[d]);
            }
        }
    }
}
