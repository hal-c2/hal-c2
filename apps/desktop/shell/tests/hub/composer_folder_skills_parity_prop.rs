//! The composer's `$` menu offers the skills of the folder its thread works
//! in (ask_folder, model::in_folder). The provider's entry has one skill of
//! its own; each folder's are the MC's to read, which it does only when a
//! composer asks for that folder (`server.refreshProviders` with a `cwd`)
//! and then announces with the providers. The composer asks for each folder
//! its thread works in the first time it works there, and again only when the
//! MC has since lost what it read (a restart); never while a read of that
//! folder is out. The menu offers the entry's skill, and the folder's once
//! the MC holds them, one per name, never another folder's. Scope: one
//! thread on one online environment, the caret at the end of the text,
//! within the five minutes after which a folder is asked again, reads that
//! succeed. Not modelled: the environment dropping while a read is held.
//! desktop-qt's tst_ComposerFolderSkillsProp.cpp.

use std::collections::{BTreeSet, HashMap};
use std::sync::atomic::{AtomicU32, Ordering};

use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::{launch_in, thread_row};
use crate::workspace::{AT, project, shell};

const KEY: &str = "env-1:t1";
const REFRESH: &str = "server.refreshProviders";
const TEXTS: [&str; 3] = ["", "hello", "$"];
/// The folders the thread can work in: the project's root, then worktrees.
const FOLDERS: [&str; 3] = ["/work/shop", "/work/worktrees/1", "/work/worktrees/2"];
/// The entry's own skill, which each folder's snapshot also reports.
const EVERYWHERE: &str = "everywhere";

fn folder_skill(folder: &str) -> String {
    format!("{}-deploy", folder.rsplit('/').next().unwrap_or_default())
}

fn skill(name: &str) -> Json {
    json!({"name": name, "path": format!("/skills/{name}"), "enabled": true})
}

#[derive(Clone, Debug)]
enum Op {
    Type(usize),
    /// The thread moves to another folder, one it may have worked in before.
    WorkIn(usize),
    /// The MC holds the folders it is asked to read from now on.
    Hold,
    /// It reads every folder it held, the older ones after the thread moved
    /// on.
    ReadHeld,
    /// The MC restarts and has none of the folders it read; reads it holds
    /// stay out.
    Restart,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0..TEXTS.len()).prop_map(Op::Type),
        1 => (0..FOLDERS.len()).prop_map(Op::WorkIn),
        1 => Just(Op::Hold),
        1 => Just(Op::ReadHeld),
        1 => Just(Op::Restart),
    ]
}

#[derive(Clone)]
struct Model {
    text: String,
    folder: usize,
    holding: bool,
    /// How often the composer asked for each folder; the folders whose read
    /// the MC holds back, those it answered, and those it still has
    /// snapshots of.
    asks: HashMap<&'static str, usize>,
    held: BTreeSet<&'static str>,
    answered: BTreeSet<&'static str>,
    has: BTreeSet<&'static str>,
}

impl Model {
    fn new() -> Model {
        Model {
            text: String::new(),
            folder: 0,
            holding: false,
            asks: HashMap::from([(FOLDERS[0], 1)]),
            held: BTreeSet::new(),
            answered: BTreeSet::from([FOLDERS[0]]),
            has: BTreeSet::from([FOLDERS[0]]),
        }
    }

    fn cwd(&self) -> &'static str {
        FOLDERS[self.folder]
    }

    fn menu(&self) -> bool {
        self.text == "$"
    }

    /// The composer looks at its folder: it asks when it never has, or when
    /// what the MC answered is gone, unless a read is still out.
    fn look(&mut self) {
        let f = self.cwd();
        if self.held.contains(f) {
            return;
        }
        let asked = self.asks.get(f).copied().unwrap_or(0);
        if asked > 0 && !(self.answered.contains(f) && !self.has.contains(f)) {
            return;
        }
        *self.asks.entry(f).or_default() += 1;
        if self.holding {
            self.held.insert(f);
        } else {
            self.answered.insert(f);
            self.has.insert(f);
        }
    }

    fn skills(&self) -> Vec<String> {
        let mut names = vec![EVERYWHERE.to_owned()];
        if self.has.contains(self.cwd()) {
            names.push(folder_skill(self.cwd()));
        }
        names.sort();
        names
    }

    fn apply(&mut self, op: &Op) {
        match op {
            Op::Type(i) => {
                self.text = TEXTS[*i].to_owned();
                self.look();
            }
            Op::WorkIn(i) => {
                self.folder = *i;
                self.look();
            }
            Op::Hold => self.holding = true,
            Op::ReadHeld => {
                self.holding = false;
                let held = std::mem::take(&mut self.held);
                self.answered.extend(held.iter().copied());
                self.has.extend(held);
                self.look();
            }
            Op::Restart => {
                self.has.clear();
                self.look();
            }
        }
    }
}

/// Each run's scratch home: cargo runs the properties side by side.
static RUNS: AtomicU32 = AtomicU32::new(0);

struct Sut {
    hub: Hub,
    holding: bool,
    /// The refresh calls the MC holds back, by index in `calls`, oldest
    /// first.
    held: Vec<usize>,
    snapshots: Vec<Json>,
    edit: i64,
    rev: i64,
}

impl Sut {
    fn new() -> Sut {
        let run = RUNS.fetch_add(1, Ordering::Relaxed);
        let hub = crate::workspace::clustered(launch_in(&format!("folder-skills-prop-{run}")));
        hub.mc.set_ready(&hub.engine, true);
        shell(
            &hub,
            vec![
                project(json!({"workspaceRoot": FOLDERS[0]})),
                thread_row("t1"),
            ],
        );
        let mut sut = Sut {
            hub,
            holding: false,
            held: Vec::new(),
            snapshots: Vec::new(),
            edit: 0,
            rev: 1,
        };
        sut.hub.mc.frame(
            &sut.hub.engine,
            "config",
            "",
            json!({"t": "config", "config": {"availableEditors": [], "keybindingRules": [],
                "providers": sut.providers()}}),
        );
        sut.hub.dispatch("thread.open", json!({"key": KEY}));
        // The project's folder is read as the thread opens, before any hold.
        assert!(sut.asks(FOLDERS[0]) >= 1);
        sut.answer_all();
        sut
    }

    fn providers(&self) -> Json {
        json!([{
            "instanceId": "codex", "driver": "codex", "enabled": true, "status": "ready",
            "models": [{"slug": "gpt-a", "name": "gpt-a", "isDefault": true}],
            "slashCommands": [],
            "skills": [skill(EVERYWHERE)],
            "workspaceSnapshots": self.snapshots,
        }])
    }

    fn announce(&self) {
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "env-1",
            json!({"t": "config.providers", "providers": self.providers()}),
        );
    }

    /// The MC reads the folder (`HalC2.Environment.refresh_providers`) and
    /// announces the providers with its snapshot, then answers.
    fn read_folder(&mut self, index: usize) {
        let cwd = self.hub.mc.calls.borrow()[index].2["cwd"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        if !cwd.is_empty() {
            self.snapshots
                .push(json!({"cwd": cwd, "checkedAt": "2026-11-11T12:00:00Z",
                "slashCommands": [],
                "skills": [skill(&folder_skill(&cwd)), skill(EVERYWHERE)]}));
            self.announce();
        }
        self.hub.mc.reply(
            &self.hub.engine,
            index,
            Ok(json!({"providers": self.providers()})),
        );
    }

    /// The refreshes not yet dealt with, by index in `calls`.
    fn unanswered(&self) -> Vec<usize> {
        let calls = self.hub.mc.calls.borrow();
        (0..calls.len())
            .filter(|&i| {
                calls[i].1 == REFRESH && !self.held.contains(&i) && self.hub.mc.is_pending(i)
            })
            .collect()
    }

    /// Reads, or holds, every refresh not yet dealt with; an answer may make
    /// the composer ask again. A step asks for each folder at most once, so
    /// more reads than folders means the composer keeps asking: fail with
    /// what it still asks for rather than drain forever.
    fn answer_all(&mut self) {
        let mut budget = FOLDERS.len();
        while let Some(index) = self.unanswered().first().copied() {
            if budget == 0 {
                let calls = self.hub.mc.calls.borrow();
                let left: Vec<&Json> = self.unanswered().iter().map(|&i| &calls[i].2).collect();
                panic!("the composer keeps asking for folders: {left:?}");
            }
            budget -= 1;
            if self.holding {
                self.held.push(index);
            } else {
                self.read_folder(index);
            }
        }
    }

    /// How many times the composer asked for the folder.
    fn asks(&self, cwd: &str) -> usize {
        self.hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|(_, method, payload)| method == REFRESH && payload["cwd"] == cwd)
            .count()
    }

    fn shown(&self) -> Json {
        self.hub.published("composer")
    }

    /// The skills the menu offers, by name, sorted.
    fn skills_shown(&self) -> Vec<String> {
        let mut names: Vec<String> = self.shown()["suggestions"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|item| item["kind"] == "skill")
            .map(|item| {
                item["id"]
                    .as_str()
                    .unwrap_or_default()
                    .splitn(3, ':')
                    .nth(2)
                    .unwrap_or_default()
                    .to_owned()
            })
            .collect();
        names.sort();
        names
    }

    fn type_text(&mut self, text: &str) {
        self.edit += 1;
        self.hub.dispatch(
            "composer.text.set",
            json!({"target": KEY, "edit": {"clientId": "qml", "revision": self.edit},
                "text": text, "cursor": text.encode_utf16().count()}),
        );
    }

    /// The MC restarts without its snapshots and announces its providers
    /// again.
    fn restart(&mut self) {
        self.snapshots.clear();
        self.announce();
    }

    fn work_in(&mut self, cwd: &str) {
        self.rev += 1;
        let mut row = thread_row("t1")[3].clone();
        row["worktreePath"] = json!(cwd);
        row["updatedAt"] = json!(AT);
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": self.rev,
                "rows": [["t1", "thread", row]]}),
        );
    }

    fn step(&mut self, op: &Op) {
        match op {
            Op::Type(i) => self.type_text(TEXTS[*i]),
            Op::WorkIn(i) => {
                self.work_in(FOLDERS[*i]);
                let place =
                    hal_c2_shell::controllers::workspace::place(&self.hub.engine).expect("a place");
                assert_eq!(place.cwd(), FOLDERS[*i]);
            }
            Op::Hold => self.holding = true,
            Op::ReadHeld => {
                self.holding = false;
                for index in std::mem::take(&mut self.held) {
                    self.read_folder(index);
                }
            }
            Op::Restart => self.restart(),
        }
        self.answer_all();
    }

    fn verify(&self, m: &Model) {
        for folder in FOLDERS {
            let want = m.asks.get(folder).copied().unwrap_or(0);
            assert_eq!(self.asks(folder), want, "{folder} asked, expected {want}");
        }
        let shown = self.shown();
        assert_eq!(shown["text"], m.text.as_str());
        let skills = self.skills_shown();
        if !m.menu() {
            assert!(skills.is_empty(), "{skills:?} offered without a menu");
            return;
        }
        assert_eq!(skills, m.skills(), "{shown}");
        assert_eq!(
            shown["suggestions"].as_array().map_or(0, Vec::len),
            skills.len()
        );
    }
}

fn run(ops: Vec<Op>) {
    let mut sut = Sut::new();
    let mut model = Model::new();
    sut.verify(&model);
    for op in ops {
        model.apply(&op);
        sut.step(&op);
        sut.verify(&model);
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    #[test]
    fn the_skill_menu_offers_the_folder_its_thread_works_in(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        run(ops);
    }
}
