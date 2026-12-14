//! The rest of tst_ComposerSuggestionsProp.cpp that composer_suggestions_prop
//! does not model: the @ menu while the environment is away or the route
//! moves to another checkout, and the slash menu for a word typed after
//! other text.
//!
//! While the environment is away a word not yet answered says it can't be
//! searched, and once it returns that word is asked again and answers.
//! Moving the checkout asks the word again, and the old checkout's late
//! answer never counts. Mid-sentence, a slash word offers exactly the names
//! it starts and opens no menu when it starts none: Enter takes the
//! highlighted suggestion whenever the menu has one, so a word the user did
//! not mean as a command must leave it empty and closed.

use hal_c2_shell::composer_model::{PATH_SEARCH_UNAVAILABLE, trigger};
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::{on_threads, thread_row};
use crate::workspace::project;

const SEARCH: &str = "projects.searchEntries";
const NOTHING: &str = "No matching files or folders.";
const SEARCHING: &str = "Searching workspace files...";

const TEXTS: [&str; 11] = [
    "", "hello", "@", "@s", "@sr", "@m", "@ss", "@zz", "hello @", "hello @s", "hello@s",
];

const ENTRIES: [(&str, &str); 2] = [("src", "directory"), ("src/main.cpp", "file")];

/// The paths whose name holds `query`, sorted.
fn found(query: &str) -> Vec<String> {
    let query = query.to_lowercase();
    let mut paths: Vec<String> = ENTRIES
        .iter()
        .filter(|(path, _)| path.rsplit('/').next().unwrap_or(path).contains(&query))
        .map(|(path, _)| (*path).to_owned())
        .collect();
    paths.sort();
    paths
}

fn entries(query: &str) -> serde_json::Value {
    let paths = found(query);
    json!(
        ENTRIES
            .iter()
            .filter(|(path, _)| paths.iter().any(|p| p == path))
            .map(|(path, kind)| json!({"path": path, "kind": kind}))
            .collect::<Vec<_>>()
    )
}

#[derive(Clone, Debug)]
enum Op {
    Type(usize),
    Hold,
    AnswerHeld,
    GoOffline,
    GoOnline,
    MoveCheckout,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => (0..TEXTS.len()).prop_map(Op::Type),
        1 => Just(Op::Hold),
        1 => Just(Op::AnswerHeld),
        1 => Just(Op::GoOffline),
        1 => Just(Op::GoOnline),
        1 => Just(Op::MoveCheckout),
    ]
}

struct Model {
    text: String,
    holding: bool,
    searched: String,
    answered: bool,
    /// The checkout each search asked in, in order.
    asked: Vec<String>,
    online: bool,
    moves: usize,
}

impl Model {
    /// The checkout the thread works in: the project's root, then each
    /// worktree it moves to.
    fn cwd(&self) -> String {
        if self.moves > 0 {
            format!("/work/worktrees/{}", self.moves)
        } else {
            "/w/p".to_owned()
        }
    }

    fn query(&self) -> Option<String> {
        trigger(&self.text, self.text.encode_utf16().count() as i64)
            .filter(|t| t.kind == "path")
            .map(|t| t.query)
    }

    /// A new word is searched if the environment is there; the same one is
    /// not asked again.
    fn search(&mut self) {
        let word = self.query().unwrap_or_default();
        if !self.online || word.is_empty() || word == self.searched {
            return;
        }
        self.searched = word;
        self.answered = !self.holding;
        self.asked.push(self.cwd());
    }
}

struct World {
    hub: Hub,
    model: Model,
}

impl World {
    fn new() -> World {
        World {
            hub: on_threads(&["t1"]),
            model: Model {
                text: String::new(),
                holding: false,
                searched: String::new(),
                answered: false,
                asked: Vec::new(),
                online: true,
                moves: 0,
            },
        }
    }

    fn rows(&self, online: bool) {
        let mut row = thread_row("t1");
        if self.model.moves > 0 {
            row[3]["worktreePath"] = json!(self.model.cwd());
        }
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell",
                "mcs": [{"mc": "a", "online": online, "epoch": "e", "rev": 1,
                         "environment": {"environmentId": "env-1", "label": "env-1"}}],
                "rows": [project(json!({})), row]}),
        );
    }

    fn answer(&self, index: usize) {
        let query = self.hub.mc.calls.borrow()[index].2["query"]
            .as_str()
            .unwrap_or_default()
            .to_owned();
        self.hub.mc.reply(
            &self.hub.engine,
            index,
            Ok(json!({"entries": entries(&query)})),
        );
    }

    fn answer_all(&self) {
        while let Some(index) = self.hub.mc.pending(SEARCH) {
            self.answer(index);
        }
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Type(i) => {
                let text = TEXTS[i];
                self.hub.dispatch(
                    "composer.text.set",
                    json!({"target": "env-1:t1", "text": text,
                        "cursor": text.encode_utf16().count()}),
                );
                self.model.text = text.to_owned();
                self.model.search();
                if !self.model.holding {
                    self.answer_all();
                }
            }
            Op::Hold => self.model.holding = true,
            Op::AnswerHeld => {
                self.model.holding = false;
                if !self.model.searched.is_empty() {
                    self.model.answered = true;
                }
                self.answer_all();
            }
            Op::GoOffline if self.model.online => {
                self.model.online = false;
                if !self.model.answered {
                    self.model.searched.clear();
                }
                self.rows(false);
            }
            Op::GoOnline if !self.model.online => {
                self.model.online = true;
                self.model.search();
                self.rows(true);
                if !self.model.holding {
                    self.answer_all();
                }
            }
            Op::MoveCheckout if self.model.online => {
                let m = &mut self.model;
                m.moves += 1;
                m.searched.clear();
                m.answered = false;
                m.search();
                self.rows(true);
                // The newest held answer may be the current search's; older
                // ones never are.
                let pending = self
                    .hub
                    .mc
                    .calls
                    .borrow()
                    .iter()
                    .enumerate()
                    .filter(|(i, (_, method, _))| method == SEARCH && self.hub.mc.is_pending(*i))
                    .count();
                if pending >= 2 {
                    let oldest = self.hub.mc.pending(SEARCH).expect("a held search");
                    self.answer(oldest);
                } else if !self.model.holding {
                    self.answer_all();
                }
            }
            _ => {}
        }
    }

    fn check(&self) {
        let m = &self.model;
        let shown = self.hub.published("composer");
        assert_eq!(shown["text"], m.text.as_str());
        let mut paths: Vec<String> = shown["suggestions"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|s| {
                let id = s["id"].as_str().unwrap_or_default();
                id.splitn(3, ':').nth(2).unwrap_or(id).to_owned()
            })
            .collect();
        paths.sort();
        let count = paths.len();
        let empty = &shown["suggestionsEmptyText"];
        match m.query() {
            None => {
                assert_ne!(shown["triggerKind"], "path");
                assert_eq!((count, empty), (0, &json!(null)), "{shown}");
            }
            Some(query) => {
                assert_eq!(shown["triggerKind"], "path");
                if query.is_empty() {
                    assert_eq!((count, empty), (0, &json!(NOTHING)), "{shown}");
                } else if m.searched != query || !m.answered {
                    let text = if m.online {
                        SEARCHING
                    } else {
                        PATH_SEARCH_UNAVAILABLE
                    };
                    assert_eq!((count, empty), (0, &json!(text)), "{shown}");
                } else {
                    let found = found(&query);
                    let expected = if found.is_empty() {
                        json!(NOTHING)
                    } else {
                        json!(null)
                    };
                    assert_eq!((&paths, empty), (&found, &expected), "{shown}");
                }
            }
        }
        let asked: Vec<String> = self
            .hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|(_, method, _)| method == SEARCH)
            .map(|(_, _, payload)| payload["cwd"].as_str().unwrap_or_default().to_owned())
            .collect();
        assert_eq!(asked, m.asked, "the searches the MC received, by checkout");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn the_at_menu_survives_the_environment_away_and_a_moved_checkout(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}

// The slash menu.

fn providers_with_names(hub: &Hub) {
    hub.mc.frame(
        &hub.engine,
        "config",
        "",
        json!({"t": "config", "config": {"availableEditors": [], "keybindingRules": [],
            "providers": [{"instanceId": "codex", "driver": "codex", "enabled": true,
                "status": "ready", "models": [{"slug": "gpt-a", "name": "gpt-a", "isDefault": true}],
                "slashCommands": [{"name": "compact", "description": "Compact this thread"}],
                "skills": [
                    {"name": "template", "enabled": true, "description": "Fill this thread's template"},
                    {"name": "review", "enabled": true, "description": "Review the thread"}]}]}}),
    );
}

/// What a slash menu item names: a built-in's word, or a skill's or
/// command's name.
fn name_of(id: &str) -> String {
    match id.strip_prefix("slash:") {
        Some(word) => word.to_owned(),
        None => id.splitn(3, ':').nth(2).unwrap_or_default().to_owned(),
    }
}

fn names_shown(hub: &Hub) -> (Vec<String>, String) {
    let shown = hub.published("composer");
    let mut names: Vec<String> = shown["suggestions"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|s| name_of(s["id"].as_str().unwrap_or_default()))
        .collect();
    names.sort();
    (
        names,
        shown["triggerKind"].as_str().unwrap_or_default().to_owned(),
    )
}

fn type_text(hub: &Hub, text: &str) {
    hub.dispatch(
        "composer.text.set",
        json!({"target": "env-1:t1", "text": text,
            "cursor": text.encode_utf16().count()}),
    );
}

fn slash_word() -> impl Strategy<Value = String> {
    prop_oneof![
        proptest::sample::select(vec![
            "", "thread", "this", "tmp", "src", "mo", "Mo", "pl", "de", "rev", "tem", "t",
            "compact", "skill", "skill:", "skill:re", "skill:x",
        ])
        .prop_map(str::to_owned),
        proptest::string::string_regex("[moldetrvha]{0,6}").unwrap(),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn a_slash_word_in_a_sentence_offers_only_the_names_it_starts(
        lead in proptest::sample::select(vec!["fix", "summarise this", "first line\nthen"]),
        words in proptest::collection::vec(slash_word(), 0..6),
    ) {
        let hub = on_threads(&["t1"]);
        providers_with_names(&hub);
        type_text(&hub, "fix /");
        let (all, _) = names_shown(&hub);
        // The baseline offers the built-in model command and both
        // configured skills, so a word that starts one must offer it.
        for name in ["model", "review", "template"] {
            prop_assert!(all.contains(&name.to_owned()), "{all:?} lacks {name}");
        }
        prop_assert!(!all.contains(&"compact".to_owned()), "{all:?}");
        for word in words {
            let text = format!("{lead} /{word}");
            type_text(&hub, &text);
            let composer = hub.published("composer");
            prop_assert_eq!(composer["text"].as_str(), Some(text.as_str()));
            let query = word.to_lowercase();
            let expected: Vec<String> = all
                .iter()
                .filter(|name| {
                    let skill = *name == "template" || *name == "review";
                    let wanted = match query.strip_prefix("skill:") {
                        Some(rest) if skill => rest,
                        _ => query.as_str(),
                    };
                    name.starts_with(wanted)
                        || (skill && query.chars().count() >= 3 && "skill:".starts_with(query.as_str()))
                })
                .cloned()
                .collect();
            let (shown, kind) = names_shown(&hub);
            prop_assert_eq!(&shown, &expected, "{} offers {:?}", text, shown);
            let kind_expected = if expected.is_empty() { "" } else { "slash-command" };
            prop_assert_eq!(kind, kind_expected);
        }
    }
}
