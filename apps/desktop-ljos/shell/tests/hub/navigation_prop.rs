//! Navigation as a state machine: threads opened, settings and usage
//! visited, back and forward, threads renamed, deleted and restored by the
//! MC, and the app restarted over the folders it keeps. The route shown is
//! what the model says, what is saved is what is shown, a restart comes
//! back to it (a vanished thread to a draft), and back never lands on a
//! thread that is gone.

use std::collections::BTreeMap;
use std::path::PathBuf;

use hal_c2_shell::Launch;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controller;
use hal_c2_shell::controllers::navigation::Navigation;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::navigation::{ORIGIN, kind, project, route, rows, shell, thread};

const THREADS: [&str; 3] = ["t1", "t2", "t3"];
const SECTIONS: [&str; 2] = ["/settings/archived", "/settings/general"];

#[derive(Clone, Debug)]
enum Op {
    Open(usize),
    Settings(usize),
    Usage,
    Back,
    Forward,
    Rename(usize, u8),
    Delete(usize),
    Restore(usize),
    Restart,
}

fn op() -> impl Strategy<Value = Op> {
    let t = 0..THREADS.len();
    prop_oneof![
        4 => t.clone().prop_map(Op::Open),
        2 => (0..SECTIONS.len()).prop_map(Op::Settings),
        2 => Just(Op::Usage),
        3 => Just(Op::Back),
        2 => Just(Op::Forward),
        2 => (t.clone(), 0u8..4).prop_map(|(t, n)| Op::Rename(t, n)),
        2 => t.clone().prop_map(Op::Delete),
        2 => t.prop_map(Op::Restore),
        1 => Just(Op::Restart),
    ]
}

/// Where the model says the window is.
#[derive(Clone, Debug, PartialEq)]
enum At {
    Thread(usize),
    Section(usize),
    Usage,
    /// The draft the window landed on, or none known yet.
    Draft,
}

struct World {
    hub: Option<Hub>,
    state: tempfile::TempDir,
    data: tempfile::TempDir,
    /// The MC's threads: title by thread index, while listed.
    listed: BTreeMap<usize, String>,
    rev: u32,
    at: At,
    draft: String,
}

impl World {
    fn new() -> World {
        let state = tempfile::tempdir_in(PathBuf::from(env!("CARGO_TARGET_TMPDIR"))).unwrap();
        let data = tempfile::tempdir_in(PathBuf::from(env!("CARGO_TARGET_TMPDIR"))).unwrap();
        let mut world = World {
            hub: None,
            state,
            data,
            listed: (0..THREADS.len())
                .map(|t| (t, format!("Thread {t}")))
                .collect(),
            rev: 1,
            at: At::Draft,
            draft: String::new(),
        };
        world.start();
        world
    }

    fn hub(&self) -> &Hub {
        self.hub.as_ref().unwrap()
    }

    /// The app starts over what it kept; the MC lists what it lists.
    fn start(&mut self) {
        let hub = Hub::with(Launch {
            mc_origin: Some(ORIGIN.into()),
            state_dir: Some(self.state.path().to_owned()),
            data_dir: Some(self.data.path().to_owned()),
            ..Launch::default()
        });
        hub.mc.set_ready(&hub.engine, true);
        let mut list = vec![project("a", "p1")];
        list.extend(
            self.listed
                .iter()
                .map(|(t, title)| thread("a", THREADS[*t], title)),
        );
        shell(&hub, &[("a", "env-1")], list);
        self.hub = Some(hub);
    }

    fn key(t: usize) -> String {
        format!("env-1:{}", THREADS[t])
    }

    fn row(&mut self, t: usize, gone: bool) {
        self.rev += 1;
        let title = self.listed.get(&t).cloned().unwrap_or_default();
        let row = if gone {
            json!(["a", THREADS[t], "thread", {"id": THREADS[t], "deletedAt": "2026-10-08T10:00:00Z"}])
        } else {
            thread("a", THREADS[t], &title)
        };
        rows(self.hub(), "a", self.rev, vec![row]);
    }

    fn command(&self, command: &str) {
        let hub = self.hub();
        assert!(Commands::of(&hub.engine).run(&hub.engine, command));
        hub.advance(0);
    }

    fn step(&mut self, op: Op) {
        let before = route(self.hub());
        match op {
            Op::Open(t) => {
                if self.listed.contains_key(&t) {
                    self.hub()
                        .dispatch("thread.open", json!({"key": Self::key(t)}));
                    self.at = At::Thread(t);
                }
            }
            Op::Settings(s) => {
                self.hub()
                    .dispatch("settings.navigate", json!({"to": SECTIONS[s]}));
                self.at = At::Section(s);
            }
            Op::Usage => {
                self.hub().dispatch("usage.open", json!({}));
                self.at = At::Usage;
            }
            Op::Back => {
                self.command("navigation.back");
                self.adopt(&before, true);
            }
            Op::Forward => {
                self.command("navigation.forward");
                self.adopt(&before, false);
            }
            Op::Rename(t, n) => {
                if let Some(title) = self.listed.get_mut(&t) {
                    *title = format!("Name {n}");
                    self.row(t, false);
                }
            }
            Op::Delete(t) => {
                if self.listed.remove(&t).is_some() {
                    self.row(t, true);
                    if self.at == At::Thread(t) {
                        self.at = At::Draft;
                    }
                }
            }
            Op::Restore(t) => {
                if let std::collections::btree_map::Entry::Vacant(e) = self.listed.entry(t) {
                    e.insert(format!("Back {t}"));
                    self.row(t, false);
                }
            }
            Op::Restart => {
                let leaving = self.at.clone();
                drop(self.hub.take());
                self.start();
                // A thread gone while away lands on a draft; the rest is kept.
                if let At::Thread(t) = leaving
                    && !self.listed.contains_key(&t)
                {
                    self.at = At::Draft;
                }
                if self.at == At::Draft && !self.draft.is_empty() {
                    assert_eq!(route(self.hub())["draftId"], self.draft.as_str());
                }
            }
        }
    }

    /// Back and forward go where the stacks say, which the model does not
    /// keep: what shows afterwards is taken as the place, but only one the
    /// rules allow.
    fn adopt(&mut self, before: &Json, back: bool) {
        let after = route(self.hub());
        let moved = after["kind"] != before["kind"]
            || after["threadKey"] != before["threadKey"]
            || after["section"] != before["section"]
            || after["draftId"] != before["draftId"];
        if back && !before["canGoBack"].as_bool().unwrap_or(false) {
            // Nothing to go back to: home, which lands on a draft.
            assert!(matches!(
                kind(self.hub()).as_str(),
                "draft" | "thread" | "settings" | "usage"
            ));
        }
        if !moved {
            return;
        }
        self.at = match after["kind"].as_str().unwrap() {
            "thread" => {
                let key = after["threadKey"].as_str().unwrap();
                let t = (0..THREADS.len()).find(|t| Self::key(*t) == key).unwrap();
                assert!(self.listed.contains_key(&t), "{key} is gone");
                At::Thread(t)
            }
            "settings" => At::Section(
                SECTIONS
                    .iter()
                    .position(|s| after["section"] == *s)
                    .unwrap_or(0),
            ),
            "usage" => At::Usage,
            "draft" => At::Draft,
            other => panic!("back or forward went to {other}"),
        };
    }

    fn check(&mut self) {
        let shown = route(self.hub());
        match &self.at {
            At::Thread(t) => {
                assert_eq!(shown["kind"], "thread", "{shown}");
                assert_eq!(shown["threadKey"], Self::key(*t).as_str());
                assert_eq!(shown["title"], self.listed[t].as_str());
            }
            At::Section(s) => {
                assert_eq!(shown["kind"], "settings", "{shown}");
                // Back from one section may reach another, and a
                // sectionless settings route stays.
                let _ = s;
            }
            At::Usage => assert_eq!(shown["kind"], "usage", "{shown}"),
            At::Draft => {
                assert_eq!(shown["kind"], "draft", "{shown}");
                self.draft = shown["draftId"].as_str().unwrap().to_owned();
            }
        }
        // What is kept is what shows.
        let saved: Json = serde_json::from_slice(
            &std::fs::read(self.state.path().join("shell-route.json")).expect("a saved route"),
        )
        .unwrap();
        for field in ["kind", "threadKey", "draftId", "section"] {
            assert_eq!(saved[field], shown[field], "{field}: {saved} / {shown}");
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    #[test]
    fn the_route_shown_is_the_one_kept_and_never_a_thread_that_is_gone(
        ops in proptest::collection::vec(op(), 1..25)
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}

/// Reference model of Navigation's back/forward stack when `replace_threads`
/// is switched on and off (tablet split layout vs stacked layout), and
/// threads not shown are deleted and restored under the stacks.
#[derive(Clone, Debug)]
enum SplitOp {
    Open(usize),
    Settings(usize),
    Usage,
    Back,
    Forward,
    ReplaceThreads(bool),
    Delete(usize),
    Restore(usize),
}

fn split_op() -> impl Strategy<Value = SplitOp> {
    prop_oneof![
        5 => (0..THREADS.len()).prop_map(SplitOp::Open),
        2 => (0..SECTIONS.len()).prop_map(SplitOp::Settings),
        2 => Just(SplitOp::Usage),
        4 => Just(SplitOp::Back),
        2 => Just(SplitOp::Forward),
        2 => any::<bool>().prop_map(SplitOp::ReplaceThreads),
        2 => (0..THREADS.len()).prop_map(SplitOp::Delete),
        2 => (0..THREADS.len()).prop_map(SplitOp::Restore),
    ]
}

struct SplitModel {
    at: At,
    back: Vec<At>,
    forward: Vec<At>,
    replace_threads: bool,
}

impl SplitModel {
    fn new() -> Self {
        Self {
            at: At::Draft,
            back: Vec::new(),
            forward: Vec::new(),
            replace_threads: true,
        }
    }

    fn go(&mut self, next: At) {
        if next == self.at {
            return;
        }
        let settings_to_settings = matches!((&next, &self.at), (At::Section(_), At::Section(_)));
        let thread_to_thread =
            self.replace_threads && matches!((&next, &self.at), (At::Thread(_), At::Thread(_)));
        self.forward.clear();
        if !settings_to_settings && !thread_to_thread {
            self.back.retain(|r| r != &self.at);
            self.back.push(self.at.clone());
        }
        self.at = next;
    }

    /// The newest place on `stack` that is not `current` nor a thread no
    /// longer `listed`; what it passes over is dropped.
    fn take_other(
        stack: &mut Vec<At>,
        current: &At,
        listed: &BTreeMap<usize, String>,
    ) -> Option<At> {
        while let Some(next) = stack.pop() {
            let gone = matches!(next, At::Thread(t) if !listed.contains_key(&t));
            if &next != current && !gone {
                return Some(next);
            }
        }
        None
    }

    fn back(&mut self, listed: &BTreeMap<usize, String>) {
        let from = self.at.clone();
        let to = Self::take_other(&mut self.back, &self.at, listed).unwrap_or(At::Draft);
        self.at = to;
        if self.at != from {
            self.forward.push(from);
        }
    }

    fn forward(&mut self, listed: &BTreeMap<usize, String>) {
        let mut rest = std::mem::take(&mut self.forward);
        if let Some(to) = Self::take_other(&mut rest, &self.at, listed) {
            self.go(to);
            self.forward = rest;
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn split_layout_thread_switches_replace_without_stacking_screens(
        ops in proptest::collection::vec(split_op(), 1..40)
    ) {
        let mut world = World::new();
        let mut model = SplitModel::new();
        controller::with::<Navigation, _>(&world.hub().engine, |nav, _| {
            nav.set_replace_threads(model.replace_threads);
        });

        for op in ops {
            match op {
                // A deleted thread is not offered to open.
                SplitOp::Open(t) if !world.listed.contains_key(&t) => {}
                SplitOp::Open(t) => {
                    let replacing =
                        matches!(model.at, At::Thread(prev) if model.replace_threads && prev != t);
                    // The stack may already hold the thread being left, from before replacing was on.
                    let back_before = model.back.clone();
                    world
                        .hub()
                        .dispatch("thread.open", json!({"key": World::key(t)}));
                    model.go(At::Thread(t));
                    if replacing {
                        assert_eq!(
                            model.back, back_before,
                            "switching threads in split layout must leave the back stack as it was"
                        );
                    }
                }
                SplitOp::Settings(s) => {
                    world
                        .hub()
                        .dispatch("settings.navigate", json!({"to": SECTIONS[s]}));
                    model.go(At::Section(s));
                }
                SplitOp::Usage => {
                    world.hub().dispatch("usage.open", json!({}));
                    model.go(At::Usage);
                }
                SplitOp::Back => {
                    world.command("navigation.back");
                    model.back(&world.listed);
                }
                SplitOp::Forward => {
                    world.command("navigation.forward");
                    model.forward(&world.listed);
                }
                // Only threads not shown: the one shown leaves by its own rules
                // (the plain model above).
                SplitOp::Delete(t) => {
                    if model.at != At::Thread(t) && world.listed.remove(&t).is_some() {
                        world.row(t, true);
                    }
                }
                SplitOp::Restore(t) => {
                    if let std::collections::btree_map::Entry::Vacant(e) = world.listed.entry(t) {
                        e.insert(format!("Back {t}"));
                        world.row(t, false);
                    }
                }
                SplitOp::ReplaceThreads(replace) => {
                    model.replace_threads = replace;
                    controller::with::<Navigation, _>(&world.hub().engine, |nav, _| {
                        nav.set_replace_threads(replace);
                    });
                }
            }

            let shown = route(world.hub());
            match &model.at {
                At::Thread(t) => {
                    assert_eq!(shown["kind"], "thread", "{shown}");
                    assert_eq!(shown["threadKey"], World::key(*t).as_str(), "{shown}");
                }
                At::Section(s) => {
                    assert_eq!(shown["kind"], "settings", "{shown}");
                    assert_eq!(shown["section"], SECTIONS[*s], "{shown}");
                }
                At::Usage => assert_eq!(shown["kind"], "usage", "{shown}"),
                At::Draft => assert_eq!(shown["kind"], "draft", "{shown}"),
            }
            assert_eq!(
                shown["canGoBack"],
                Json::Bool(!model.back.is_empty()),
                "canGoBack mismatch: {shown}"
            );
            assert_eq!(
                shown["canGoForward"],
                Json::Bool(!model.forward.is_empty()),
                "canGoForward mismatch: {shown}"
            );
        }
    }
}
