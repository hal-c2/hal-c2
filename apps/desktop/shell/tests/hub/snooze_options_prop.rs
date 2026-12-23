//! Settings → Snooze options against an MC another client also writes
//! (features/threads/snooze.feature, "The user chooses their own snooze
//! options"). The page adds, changes, removes and resets options while
//! another client adds its own, and the MC answers reads and writes in any
//! order, a write at an old version being stale. Each change the page asks
//! for is made to the list the MC holds when it is saved, so an option
//! another client added survives unless the page removed or changed that
//! option, or reset the list while it was there; the list never passes the
//! cap and is never emptied (features/threads/snooze.feature, "The last
//! snooze option cannot be removed"); and once the MC has answered everything, the page shows what it
//! holds.

use std::collections::BTreeSet;

use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::snooze_options::{GONE, LAST, RESET, already};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use hal_c2_shell::sidebar_model::snooze_options::{self, SnoozeOption};
use proptest::prelude::*;
use serde_json::{Map, json};

use crate::Hub;

const READ: &str = "hal-c2.readSettings";
const WRITE: &str = "hal-c2.writeSettings";
const KEY: &str = "snoozeOptions";

#[derive(Clone, Debug)]
enum Op {
    /// The page adds "In `hours` hours".
    Add(u8),
    /// The page changes row `index` to "In `hours` hours".
    Edit(u8, u8),
    Remove(u8),
    Reset,
    /// The page opens a question and leaves it.
    Cancel,
    /// The MC answers the oldest unanswered read or write.
    AnswerRead,
    AnswerWrite,
    /// Another client adds an option of its own, below the cap.
    Elsewhere,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => (1u8..24).prop_map(Op::Add),
        2 => (0u8..9, 1u8..24).prop_map(|(i, h)| Op::Edit(i, h)),
        2 => (0u8..9).prop_map(Op::Remove),
        1 => Just(Op::Reset),
        1 => Just(Op::Cancel),
        4 => Just(Op::AnswerRead),
        4 => Just(Op::AnswerWrite),
        2 => Just(Op::Elsewhere),
    ]
}

fn stale() -> McError {
    McError {
        message: "stale".into(),
        detail: json!({"_tag": "StaleSettings"}),
    }
}

fn hours(hours: u8) -> String {
    format!("In {hours} hours")
}

/// The other client's options: a span the page never writes (it writes
/// whole hours), each one once.
fn foreign(n: u32) -> SnoozeOption {
    SnoozeOption::After {
        minutes: n * 60 + 1,
    }
}

struct World {
    hub: Hub,
    document: Map<String, Json>,
    version: i64,
    added: u32,
    /// The other client's options that must survive.
    kept: BTreeSet<u32>,
    /// A reset not yet saved removes whatever is there when it is. It holds
    /// while the page saves anything, since two resets may be in flight.
    resetting: bool,
}

impl World {
    fn new() -> World {
        let hub = Hub::new();
        hub.mc.set_ready(&hub.engine, true);
        let world = World {
            hub,
            document: Map::new(),
            version: 1,
            added: 0,
            kept: BTreeSet::new(),
            resetting: false,
        };
        world.hub.mc.frame(
            &world.hub.engine,
            "config",
            "env-1",
            json!({"t": "config", "config": {"settings": world.document}}),
        );
        // The page is open on settings it has read, as it is once Settings
        // shows; what it does before then is not what these tests are about.
        let mut world = world;
        world.answer(READ).expect("the first read");
        world
    }

    fn held(&self) -> Vec<SnoozeOption> {
        snooze_options::read(self.document.get(KEY))
    }

    /// What the shell holds now, as the page's rows are numbered.
    fn shown(&self) -> Vec<SnoozeOption> {
        snooze_options::read(Settings::of(&self.hub.engine).value(KEY).as_ref())
    }

    fn push(&self) {
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "env-1",
            json!({"t": "config.settings", "settings": self.document}),
        );
    }

    /// Answers the oldest unanswered `method`; whether there was one.
    fn answer(&mut self, method: &str) -> Result<bool, TestCaseError> {
        let Some(index) = self.hub.mc.pending(method) else {
            return Ok(false);
        };
        let payload = self.hub.mc.calls.borrow()[index].2.clone();
        let result = if method == READ {
            Ok(json!({"settings": self.document, "version": self.version}))
        } else if payload["version"] == json!(self.version) {
            let settings = payload["settings"].as_object().cloned().unwrap_or_default();
            // What a page writes is a list every client reads whole.
            if let Some(list) = settings.get(KEY) {
                let entries = list.as_array().cloned().unwrap_or_default();
                prop_assert!(entries.len() <= snooze_options::MAX, "{list}");
                prop_assert!(!entries.is_empty(), "the last option was removed");
                // Each option once (the defaults hold "In 1 hour" and "In 3 hours", which the
                // page also adds).
                let labels: BTreeSet<String> = snooze_options::read(Some(list))
                    .iter()
                    .map(snooze_options::label)
                    .collect();
                prop_assert_eq!(labels.len(), entries.len(), "an option twice: {}", list);
                prop_assert_eq!(snooze_options::read(Some(list)).len(), entries.len());
            }
            self.document = settings;
            self.version += 1;
            Ok(json!({"version": self.version}))
        } else {
            Err(stale())
        };
        let written = result.is_ok() && method == WRITE;
        self.hub.mc.reply(&self.hub.engine, index, result);
        if written {
            self.push();
        }
        self.resetting &= self.busy();
        Ok(true)
    }

    /// Whether the page has a save in flight.
    fn busy(&self) -> bool {
        self.hub.published(KEY)["busy"] == json!(true)
    }

    /// Another client saves `options`, and the page reads them.
    fn load(&mut self, options: &[SnoozeOption]) {
        let list = options.iter().map(snooze_options::to_json).collect();
        self.document.insert(KEY.into(), Json::Array(list));
        self.version += 1;
        self.push();
        self.answer(READ).expect("the read the push asks for");
    }

    fn row(&mut self, index: u8) {
        if let Some(option) = self.shown().get(index as usize) {
            // Changing or removing an option of the other client's may lose it.
            self.kept.retain(|n| foreign(*n) != *option);
        }
    }

    fn step(&mut self, op: &Op) -> Result<(), TestCaseError> {
        match op {
            Op::Add(h) => {
                self.hub.dispatch("snoozeOptions.add", json!({}));
                self.hub
                    .dispatch("snoozeOptions.submit", json!({"text": hours(*h)}));
            }
            Op::Edit(index, h) => {
                self.row(*index);
                self.hub
                    .dispatch("snoozeOptions.edit", json!({"index": index}));
                self.hub
                    .dispatch("snoozeOptions.submit", json!({"text": hours(*h)}));
            }
            Op::Remove(index) => {
                self.row(*index);
                self.hub
                    .dispatch("snoozeOptions.remove", json!({"index": index}));
            }
            Op::Reset => {
                self.kept.clear();
                self.hub.dispatch("snoozeOptions.reset", json!({}));
                self.resetting = self.busy();
            }
            Op::Cancel => {
                self.hub.dispatch("snoozeOptions.add", json!({}));
                self.hub.dispatch("snoozeOptions.cancel", json!({}));
            }
            Op::AnswerRead => {
                self.answer(READ)?;
            }
            Op::AnswerWrite => {
                self.answer(WRITE)?;
            }
            Op::Elsewhere => {
                let mut options = self.held();
                if options.len() < snooze_options::MAX {
                    self.added += 1;
                    options.push(foreign(self.added));
                    let list = options.iter().map(snooze_options::to_json).collect();
                    self.document.insert(KEY.into(), Json::Array(list));
                    self.version += 1;
                    if !self.resetting {
                        self.kept.insert(self.added);
                    }
                    self.push();
                }
            }
        }
        self.check_kept()
    }

    fn check_kept(&self) -> Result<(), TestCaseError> {
        let held = self.held();
        for n in &self.kept {
            prop_assert!(
                held.contains(&foreign(*n)),
                "lost {:?}: {held:?}",
                foreign(*n)
            );
        }
        Ok(())
    }

    /// The MC answers everything asked of it.
    fn settle(&mut self) -> Result<(), TestCaseError> {
        for _ in 0..200 {
            if !(self.answer(READ)? || self.answer(WRITE)?) {
                self.resetting = false;
                return Ok(());
            }
        }
        Err(TestCaseError::fail("the page kept asking"))
    }

    fn check_settled(&self) -> Result<(), TestCaseError> {
        self.check_kept()?;
        let page = self.hub.published(KEY);
        let labels: Vec<Json> = page["options"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|row| row["label"].clone())
            .collect();
        let held: Vec<Json> = self
            .held()
            .iter()
            .map(|option| json!(snooze_options::label(option)))
            .collect();
        prop_assert_eq!(labels, held);
        prop_assert_eq!(&page["busy"], &json!(false));
        prop_assert_eq!(&page["custom"], &json!(self.document.contains_key(KEY)));
        Ok(())
    }
}

/// The order that lost an option: the page removes a row while another
/// client adds one, so the page's save is stale and is made again.
#[test]
fn a_remove_made_again_keeps_the_option_another_client_added() {
    let mut world = World::new();
    world.step(&Op::Remove(0)).unwrap();
    world.step(&Op::Elsewhere).unwrap();
    world.settle().unwrap();
    world.check_settled().unwrap();
    let held = world.held();
    assert!(held.contains(&foreign(1)), "{held:?}");
    assert!(
        !held.contains(&SnoozeOption::After { minutes: 60 }),
        "{held:?}"
    );
    assert_eq!(held.len(), 5);
}

/// A change that leaves the list as it is, a reset of the defaults, is
/// answered at once while the page is still handling it, and says so.
#[test]
fn a_reset_of_the_defaults_saves_nothing_and_says_so() {
    let mut world = World::new();
    world.step(&Op::Reset).unwrap();
    assert_eq!(world.hub.mc.pending(WRITE), None, "a save was sent");
    let page = world.hub.published(KEY);
    assert_eq!(page["status"], json!(RESET), "{page}");
    assert_eq!(page["busy"], json!(false), "{page}");
    world.settle().unwrap();
    world.check_settled().unwrap();
}

/// An option already kept is not added again: nothing is saved and the page
/// says why.
#[test]
fn an_option_already_kept_is_not_added_again() {
    let mut world = World::new();
    world.step(&Op::Add(1)).unwrap();
    assert_eq!(world.hub.mc.pending(WRITE), None, "a save was sent");
    world.settle().unwrap();
    world.check_settled().unwrap();
    assert_eq!(world.held(), snooze_options::defaults());
    let page = world.hub.published(KEY);
    let hour = SnoozeOption::After { minutes: 60 };
    assert_eq!(page["status"], json!(already(&hour)), "{page}");
    assert_eq!(page["adding"], json!(false), "{page}");
}

/// A row is not changed to an option another row holds.
#[test]
fn a_row_is_not_changed_to_another_rows_option() {
    let mut world = World::new();
    world.step(&Op::Edit(0, 3)).unwrap();
    assert_eq!(world.hub.mc.pending(WRITE), None, "a save was sent");
    world.settle().unwrap();
    world.check_settled().unwrap();
    assert_eq!(world.held(), snooze_options::defaults());
    let page = world.hub.published(KEY);
    let three = SnoozeOption::After { minutes: 180 };
    assert_eq!(page["status"], json!(already(&three)), "{page}");
    assert_eq!(page["editing"], json!(-1), "{page}");
}

/// An add made again after another client added the same option first keeps
/// it once.
#[test]
fn an_add_made_again_keeps_the_option_once() {
    let mut world = World::new();
    world.step(&Op::Add(5)).unwrap();
    let mut options = world.held();
    options.push(SnoozeOption::After { minutes: 300 });
    let list = options.iter().map(snooze_options::to_json).collect();
    world.document.insert(KEY.into(), Json::Array(list));
    world.version += 1;
    world.push();
    world.settle().unwrap();
    world.check_settled().unwrap();
    assert_eq!(world.held(), options);
}

/// A row another client changed first is not removed in its place.
#[test]
fn a_remove_of_a_row_that_moved_removes_nothing() {
    let mut world = World::new();
    world.step(&Op::Remove(1)).unwrap();
    // The other client keeps two options of its own before the page's save
    // lands.
    let list = [foreign(1), foreign(2)]
        .iter()
        .map(snooze_options::to_json)
        .collect();
    world.document.insert(KEY.into(), Json::Array(list));
    world.version += 1;
    world.push();
    world.settle().unwrap();
    world.check_settled().unwrap();
    assert_eq!(world.held(), [foreign(1), foreign(2)]);
    let page = world.hub.published(KEY);
    assert_eq!(page["error"], json!(true), "{page}");
    assert_eq!(page["status"], json!(GONE), "{page}");
}

/// The last option is not removed: nothing is saved and the page says why.
#[test]
fn the_last_option_is_not_removed() {
    let mut world = World::new();
    world.load(&[foreign(1)]);
    world.step(&Op::Remove(0)).unwrap();
    assert_eq!(world.hub.mc.pending(WRITE), None, "a save was sent");
    world.settle().unwrap();
    world.check_settled().unwrap();
    assert_eq!(world.held(), [foreign(1)]);
    let page = world.hub.published(KEY);
    assert_eq!(page["error"], json!(true), "{page}");
    assert_eq!(page["status"], json!(LAST), "{page}");
}

/// A remove asked for while two options were kept is not saved once another
/// client has removed the other one: the last option stays.
#[test]
fn a_remove_made_again_keeps_the_last_option() {
    let mut world = World::new();
    world.load(&[foreign(1), foreign(2)]);
    world.step(&Op::Remove(0)).unwrap();
    world
        .document
        .insert(KEY.into(), json!([snooze_options::to_json(&foreign(1))]));
    world.version += 1;
    world.push();
    world.settle().unwrap();
    world.check_settled().unwrap();
    assert_eq!(world.held(), [foreign(1)]);
    let page = world.hub.published(KEY);
    assert_eq!(page["status"], json!(LAST), "{page}");
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn the_page_keeps_what_another_client_saved(
        ops in proptest::collection::vec(op(), 1..40),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.step(op)?;
        }
        world.settle()?;
        world.check_settled()?;
    }
}
