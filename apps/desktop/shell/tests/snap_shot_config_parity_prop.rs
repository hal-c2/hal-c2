//! `snap_shot::config::Config` on real files in a temporary home, as the
//! retired Qt client's CaptureShortcutConfig property ran it. The user
//! reviews installing or removing the shortcut and saves that review, a
//! stale one or a review of nothing; the file changes behind its back.
//!
//! After every step the config is what only a current, unchanged review could
//! have made it: HAL-C2's binding appears and goes as reviewed, the rest of
//! the file is untouched, and each save's backup is the file it replaced.

#![cfg(unix)]

use std::fs;
use std::sync::Arc;

use hal_c2_shell::snap_shot::config::{Config, Target, Tools};
use proptest::prelude::*;

const APP_ID: &str = "hal-c2";
const KEYS: [&str; 3] = ["Ctrl+Shift+2", "Ctrl+Alt+K", "Super+F3"];
const ORIGINAL: &str = "binds {\n    Mod+T { spawn \"foot\"; }\n}\n";

#[derive(Clone, Debug)]
enum Op {
    Review { install: bool, keys: usize },
    Save,
    SaveStale,
    EditBehind,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (any::<bool>(), 0usize..3).prop_map(|(install, keys)| Op::Review { install, keys }),
        2 => Just(Op::Save),
        1 => Just(Op::SaveStale),
        1 => Just(Op::EditBehind),
    ]
}

#[derive(Default)]
struct Model {
    /// The user's lines added behind HAL-C2's back; they survive every edit.
    edits: usize,
    /// The keys of the binding in the file.
    bound: Option<&'static str>,
    /// The review that can still be saved, and what it would do.
    reviewed: Option<(bool, &'static str)>,
}

fn tools() -> Tools {
    Tools {
        validate_niri: Arc::new(|_| true),
        hyprland_bindings: Arc::new(|| Some(Vec::new())),
        reload_hyprland: Arc::new(String::new),
    }
}

fn check(path: &str, model: &Model) {
    let now = fs::read_to_string(path).unwrap();
    assert!(now.contains("Mod+T { spawn \"foot\"; }"));
    assert_eq!(now.matches("# mine").count(), model.edits);
    assert_eq!(
        now.matches("hal-c2.SnapShot").count(),
        usize::from(model.bound.is_some())
    );
    if let Some(bound) = model.bound {
        assert!(now.contains(&format!("{bound} repeat=false")));
    }
}

fn run(ops: Vec<Op>) {
    let home = tempfile::tempdir().unwrap();
    let path = home.path().join(".config/niri/config.kdl");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, ORIGINAL).unwrap();
    let path = path.to_str().unwrap().to_owned();
    let mut config = Config::new(home.path().to_str().unwrap().to_owned(), tools());
    let target = Target {
        desktop: "niri".into(),
        path: path.clone(),
        app_id: APP_ID.into(),
    };
    let mut model = Model::default();
    let mut id = String::new();
    let mut used: Vec<String> = Vec::new();
    for op in ops {
        match op {
            Op::Review { install, keys } => {
                if !id.is_empty() {
                    used.push(id.clone());
                }
                let preview = config.preview(&target, install, KEYS[keys]).unwrap();
                id = preview.id;
                model.reviewed = Some((install, KEYS[keys]));
                // A review writes nothing.
                check(&path, &model);
            }
            Op::Save => {
                let Some((install, keys)) = model.reviewed else {
                    continue;
                };
                let before = fs::read(&path).unwrap();
                let applied = config.apply(&id, "niri").unwrap();
                model.reviewed = None;
                model.bound = install.then_some(keys);
                check(&path, &model);
                used.push(std::mem::take(&mut id));
                // Saving a review of nothing leaves no backup to read.
                if fs::read(&path).unwrap() != before {
                    assert_eq!(fs::read(&applied.backup_path).unwrap(), before);
                }
            }
            Op::SaveStale => {
                let Some(stale) = used.last() else { continue };
                assert!(config.apply(stale, "niri").is_err());
                check(&path, &model);
            }
            Op::EditBehind => {
                let mut bytes = fs::read(&path).unwrap();
                bytes.extend_from_slice(b"# mine\n");
                fs::write(&path, bytes).unwrap();
                model.edits += 1;
                let had_review = model.reviewed.take().is_some();
                check(&path, &model);
                if had_review {
                    assert!(config.apply(&id, "niri").is_err());
                    check(&path, &model);
                }
            }
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    #[test]
    fn the_config_changes_only_by_saving_a_current_review(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        run(ops);
    }
}
