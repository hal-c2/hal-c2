//! The snapshot plugin's pending settings against two MCs that each take
//! saves as they arrive, merge them over what they hold (a take-over only
//! for keys nothing was saved to), move the settings revision on, list
//! every change and answer every save. A listing and an answer leave the MC
//! from different processes, so the client hears an MC's listings in order
//! and its answers in order, but the two in any interleaving.
//!
//! Whatever order saves, take-overs of the device's old rows, MC work,
//! deliveries, another client's changes, the plugin going unlisted and a
//! change of MC come in: only
//! one save is ever out; the save named as the one carrying a value carries
//! it; and once every save is answered and every listing heard, what the
//! capture controller reads is what its MC holds, with nothing left
//! pending. So a save is never left shadowing the MC, and a refused one
//! never sticks.
//!
//! On one MC, whatever another client saves meanwhile, a key reads what
//! this device last saved while a save the MC has not answered carries
//! it; once the MC took that save, what its answer says the MC holds until
//! the listing shows it; and from then on the listing, even while the
//! take-over's fill still carries the key (the user's saves queued before
//! the take-over started go before the fill).
//!
//! With nothing else changing the MC, every read at every step is what the
//! user last saved, or else what the take-over first moved, or else what
//! the MC started with: a listing that comes after the answer never shows
//! an older value, and the take-over never writes over a key the user
//! saved.
//!
//! And the take-over of a device's old rows: whatever the plugin has saved
//! (a saved default included) is kept whatever its listing says, every key
//! it has not saved takes the device's row, and a capture switch saved off
//! is never taken over.

use std::collections::{HashMap, VecDeque};

use hal_c2_shell::snap_shot::plugin_settings::{PendingSettings, Save, taken_over, takes_over};
use proptest::prelude::*;
use serde_json::{Map, Value as Json, json};

const ENVS: [&str; 2] = ["a", "b"];
const KEYS: [&str; 3] = ["enabled", "flash", "sound"];

#[derive(Clone, Debug)]
enum Op {
    Save {
        key: usize,
        value: u8,
    },
    /// The device's old rows go to the plugin, for each key it has not
    /// saved.
    TakeOver {
        rows: [u8; 3],
    },
    /// The MC handles the save that reached it, taking it or not.
    Handle {
        env: usize,
        ok: bool,
    },
    /// The client hears the MC's next answer, or its next listing.
    Deliver {
        env: usize,
        answer: bool,
    },
    /// Another client's save lands on the MC, which lists it. Its values
    /// (3 to 5) are never this device's (0 to 2), so a value of this
    /// device's left showing over it is seen.
    Elsewhere {
        env: usize,
        key: usize,
        value: u8,
    },
    Switch {
        env: usize,
    },
    /// The MC's plugins are no longer known (it went away, or dropped the
    /// plugin); a fresh listing follows.
    Unlist {
        env: usize,
    },
}

/// Steps; without `refusals` every save is taken, without `elsewhere` no
/// other client changes the MC, and without `moves` the client stays on
/// the first MC and the plugin listed.
fn op(refusals: bool, elsewhere: bool, moves: bool) -> impl Strategy<Value = Op> {
    let ok = if refusals {
        any::<bool>().boxed()
    } else {
        Just(true).boxed()
    };
    let envs = if moves { ENVS.len() } else { 1 };
    let save = (0..KEYS.len(), 0..3u8).prop_map(|(key, value)| Op::Save { key, value });
    let take_over = proptest::array::uniform3(0..3u8).prop_map(|rows| Op::TakeOver { rows });
    let handle = (0..envs, ok).prop_map(|(env, ok)| Op::Handle { env, ok });
    let deliver = (0..envs, any::<bool>()).prop_map(|(env, answer)| Op::Deliver { env, answer });
    let other = (0..envs, 0..KEYS.len(), 3..6u8).prop_map(|(env, key, value)| Op::Elsewhere {
        env,
        key,
        value,
    });
    match (elsewhere, moves) {
        (false, _) => prop_oneof![4 => save, 1 => take_over, 4 => handle, 6 => deliver].boxed(),
        (true, false) => {
            prop_oneof![4 => save, 1 => take_over, 4 => handle, 6 => deliver, 2 => other].boxed()
        }
        (true, true) => prop_oneof![
            4 => save,
            1 => take_over,
            4 => handle,
            6 => deliver,
            2 => other,
            1 => (0..ENVS.len()).prop_map(|env| Op::Switch { env }),
            1 => (0..ENVS.len()).prop_map(|env| Op::Unlist { env }),
        ]
        .boxed(),
    }
}

/// The plugin's first listing on one MC: the user saves a few settings,
/// one going out and the rest queued, as the take-over of the device's old
/// rows starts, then saves more, so the user's saves go before the fill;
/// then the MC works through them while another client saves too.
fn startup() -> impl Strategy<Value = Vec<Op>> {
    let saves = |n| {
        proptest::collection::vec(
            (0..KEYS.len(), 0..3u8).prop_map(|(key, value)| Op::Save { key, value }),
            n,
        )
    };
    let take_over = proptest::array::uniform3(0..3u8).prop_map(|rows| Op::TakeOver { rows });
    let then = prop_oneof![
        1 => (0..KEYS.len(), 0..3u8).prop_map(|(key, value)| Op::Save { key, value }),
        1 => proptest::array::uniform3(0..3u8).prop_map(|rows| Op::TakeOver { rows }),
        4 => Just(Op::Handle { env: 0, ok: true }),
        6 => any::<bool>().prop_map(|answer| Op::Deliver { env: 0, answer }),
        3 => (0..KEYS.len(), 3..6u8).prop_map(|(key, value)| Op::Elsewhere { env: 0, key, value }),
    ];
    (
        saves(2..5),
        take_over,
        saves(1..3),
        proptest::collection::vec(then, 16..48),
    )
        .prop_map(|(mut ops, take_over, after, then)| {
            ops.push(take_over);
            ops.extend(after);
            ops.extend(then);
            ops
        })
}

/// An answer to save `attempt`: what the MC holds and its revision when
/// it took the save, and the keys the save carried.
type Answer = (u64, Option<(Json, u64)>, Vec<String>);

/// One MC: what it holds, what was ever saved to it (its settings
/// document), its settings revision, the saves that reached it, and the
/// listings and answers it has sent that the client has yet to hear, each
/// with the revision it was sent at (an answer also with the keys its save
/// carried).
#[derive(Default)]
struct Mc {
    held: Map<String, Json>,
    document: Map<String, Json>,
    revision: u64,
    saves: VecDeque<Save>,
    listings: VecDeque<(Json, u64)>,
    answers: VecDeque<Answer>,
}

impl Mc {
    /// Every save it takes moves the revision on and is listed, as
    /// `plugins.saveSettings` does; one that `fill`s takes only keys
    /// nothing was saved to.
    fn take(&mut self, settings: &Map<String, Json>, fill: bool) {
        for (key, value) in settings {
            if fill && self.document.contains_key(key) {
                continue;
            }
            self.held.insert(key.clone(), value.clone());
            self.document.insert(key.clone(), value.clone());
        }
        self.revision += 1;
        self.listings
            .push_back((Json::Object(self.held.clone()), self.revision));
    }

    /// Followed again: the listings not yet heard give way to one of now.
    fn relist(&mut self) {
        self.listings.clear();
        self.listings
            .push_back((Json::Object(self.held.clone()), self.revision));
    }
}

struct Carried {
    attempt: u64,
    value: Json,
    waiting: bool,
}

/// A save the MC took and whose answer the client heard before any listing
/// showing it: what the answer says the MC holds, at its revision, for the
/// keys the save carried.
struct Answered {
    revision: u64,
    held: Json,
    keys: Vec<String>,
}

struct World {
    pending: PendingSettings,
    mcs: [Mc; 2],
    /// The listing the client last heard from each MC, and its revision.
    heard: [Json; 2],
    heard_revision: [u64; 2],
    /// On each MC, the save taken and answered that no listing heard shows.
    answered: [Option<Answered>; 2],
    current: usize,
    /// Each key's values saved or taken over, oldest first: the save each
    /// goes with, the value, and whether that save is still to be answered
    /// (a refused one is struck off).
    carried: HashMap<(usize, String), Vec<Carried>>,
}

impl World {
    fn new() -> Self {
        let start = json!({"enabled": 0, "flash": 0, "sound": 0});
        let mc = || Mc {
            held: start.as_object().cloned().unwrap(),
            ..Mc::default()
        };
        Self {
            pending: PendingSettings::default(),
            mcs: [mc(), mc()],
            heard: [start.clone(), start],
            heard_revision: [0; 2],
            answered: [None, None],
            current: 0,
            carried: HashMap::new(),
        }
    }

    fn read(&self, key: &str) -> Json {
        let env = self.current;
        self.pending
            .value(ENVS[env], key)
            .cloned()
            .unwrap_or_else(|| self.heard[env][key].clone())
    }

    /// What the controller sends after each change: the next save, if the
    /// one out is settled.
    fn flush(&mut self) {
        while let Some(save) = self.pending.next_save() {
            let env = ENVS.iter().position(|e| *e == save.environment).unwrap();
            self.mcs[env].saves.push_back(save);
        }
    }

    fn apply(&mut self, op: &Op) {
        match *op {
            Op::Save { key, value } => {
                let env = self.current;
                self.pending.save(ENVS[env], KEYS[key], json!(value));
                let attempt = self.pending.carrier(ENVS[env], KEYS[key]).unwrap();
                let carried = self.carried.entry((env, KEYS[key].to_owned())).or_default();
                carried.retain(|c| !c.waiting || c.attempt != attempt);
                carried.push(Carried {
                    attempt,
                    value: json!(value),
                    waiting: true,
                });
            }
            Op::TakeOver { rows } => {
                let env = self.current;
                let legacy: Vec<(&str, Json)> = KEYS
                    .iter()
                    .zip(rows)
                    .map(|(key, row)| (*key, json!(row)))
                    .collect();
                let document = Json::Object(self.mcs[env].document.clone());
                let settings = taken_over(&document, &legacy);
                let attempt = self.pending.take_over(ENVS[env], &settings);
                for (key, value) in settings.as_object().unwrap() {
                    let Some(attempt) = attempt else { break };
                    if self.pending.carrier(ENVS[env], key) != Some(attempt) {
                        continue;
                    }
                    let carried = self.carried.entry((env, key.clone())).or_default();
                    if !carried.iter().any(|c| c.waiting && c.attempt == attempt) {
                        carried.push(Carried {
                            attempt,
                            value: value.clone(),
                            waiting: true,
                        });
                    }
                }
            }
            Op::Handle { env, ok } => {
                let Some(save) = self.mcs[env].saves.pop_front() else {
                    return;
                };
                for ((on, key), carried) in &self.carried {
                    for c in carried {
                        if *on == env && c.waiting && c.attempt == save.attempt {
                            assert_eq!(save.settings.get(key), Some(&c.value), "{key} not carried");
                        }
                    }
                }
                let taken = ok.then(|| {
                    let mc = &mut self.mcs[env];
                    mc.take(save.settings.as_object().unwrap(), save.fill);
                    (Json::Object(mc.held.clone()), mc.revision)
                });
                let keys = save.settings.as_object().unwrap().keys().cloned().collect();
                self.mcs[env].answers.push_back((save.attempt, taken, keys));
            }
            Op::Deliver { env, answer: true } => {
                if let Some((attempt, taken, keys)) = self.mcs[env].answers.pop_front() {
                    assert!(self.pending.waiting(ENVS[env], attempt));
                    if taken.is_none() {
                        for ((on, _), carried) in self.carried.iter_mut() {
                            if *on == env {
                                carried.retain(|c| !c.waiting || c.attempt != attempt);
                            }
                        }
                    }
                    if let Some((held, revision)) = &taken
                        && *revision > self.heard_revision[env]
                    {
                        self.answered[env] = Some(Answered {
                            revision: *revision,
                            held: held.clone(),
                            keys,
                        });
                    }
                    let taken = taken
                        .as_ref()
                        .map(|(settings, revision)| (settings, *revision));
                    self.pending.answered(ENVS[env], attempt, taken);
                }
            }
            Op::Deliver { env, answer: false } => {
                if let Some((listing, revision)) = self.mcs[env].listings.pop_front() {
                    self.pending.listed(ENVS[env], revision);
                    self.heard[env] = listing;
                    self.heard_revision[env] = revision;
                    self.answered[env].take_if(|a| a.revision <= revision);
                }
            }
            Op::Elsewhere { env, key, value } => {
                let mut settings = Map::new();
                settings.insert(KEYS[key].to_owned(), json!(value));
                self.mcs[env].take(&settings, false);
            }
            Op::Switch { env } => self.current = env,
            Op::Unlist { env } => {
                self.pending.unlisted(ENVS[env]);
                self.mcs[env].relist();
                self.answered[env] = None;
            }
        }
        self.flush();
        // A value saved over on another MC is carried by nothing.
        let pending = &self.pending;
        for ((on, _), carried) in self.carried.iter_mut() {
            for c in carried.iter_mut() {
                c.waiting &= pending.waiting(ENVS[*on], c.attempt);
            }
        }
    }

    /// On one MC, whatever other clients save to it: a key whose newest
    /// value is still to be answered reads it, so a refused save never
    /// shows over a fill that carries its key, nor over a newer save. Any
    /// other key reads what the MC held when it took a save carrying the
    /// key, until a listing shows that save, and then the listing: a save
    /// the MC took never shows over a newer listing, even while the
    /// take-over's fill still carries its key.
    fn reads_what_is_pending(&self) -> Result<(), String> {
        let env = self.current;
        for key in KEYS {
            let newest = self
                .carried
                .get(&(env, key.to_owned()))
                .and_then(|carried| carried.last());
            let expected = match (newest, &self.answered[env]) {
                (Some(c), _) if c.waiting => &c.value,
                (_, Some(a)) if a.keys.iter().any(|k| k == key) => &a.held[key],
                _ => &self.heard[env][key],
            };
            if self.read(key) != *expected {
                return Err(format!("{key} reads {} for {expected}", self.read(key)));
            }
        }
        Ok(())
    }

    fn out(&self) -> usize {
        self.mcs
            .iter()
            .map(|mc| mc.saves.len() + mc.answers.len())
            .sum()
    }

    fn drain(&mut self, answers_first: bool) {
        while self
            .mcs
            .iter()
            .any(|mc| !mc.saves.is_empty() || !mc.answers.is_empty() || !mc.listings.is_empty())
        {
            for env in 0..ENVS.len() {
                self.apply(&Op::Handle { env, ok: true });
                self.apply(&Op::Deliver {
                    env,
                    answer: answers_first,
                });
                self.apply(&Op::Deliver {
                    env,
                    answer: !answers_first,
                });
            }
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    #[test]
    fn once_the_mc_is_heard_out_it_governs(
        ops in proptest::collection::vec(op(true, true, true), 0..48),
        answers_first in any::<bool>(),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.apply(op);
            // A save not yet answered reads back as saved.
            if let Op::Save { key, value } = *op {
                prop_assert_eq!(world.read(KEYS[key]), json!(value));
            }
            prop_assert!(world.out() <= 1, "two saves out at once after {:?}", ops);
            // Nothing saved shows over an MC that does not list the plugin.
            if let Op::Unlist { env } = *op {
                for key in KEYS {
                    prop_assert_eq!(world.pending.value(ENVS[env], key), None, "{} after {:?}", key, ops);
                }
            }
        }
        world.drain(answers_first);
        let env = world.current;
        for key in KEYS {
            prop_assert_eq!(
                world.read(key),
                world.mcs[env].held[key].clone(),
                "{} on {} after {:?}",
                key,
                ENVS[env],
                ops
            );
        }
        prop_assert!(world.pending.is_empty(), "left pending after {:?}", ops);
    }

    #[test]
    fn a_key_reads_what_is_pending_then_what_the_mc_holds(
        ops in proptest::collection::vec(op(true, true, false), 0..48),
        answers_first in any::<bool>(),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.apply(op);
            world.reads_what_is_pending().map_err(|e| TestCaseError::fail(format!("{e} after {ops:?}")))?;
        }
        world.drain(answers_first);
        prop_assert!(world.pending.is_empty());
    }

    #[test]
    fn a_taken_save_gives_its_key_to_the_listing_while_the_fill_carries_it(
        ops in startup(),
        answers_first in any::<bool>(),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.apply(op);
            world.reads_what_is_pending().map_err(|e| TestCaseError::fail(format!("{e} after {ops:?}")))?;
        }
        world.drain(answers_first);
        prop_assert!(world.pending.is_empty());
    }

    #[test]
    fn the_last_value_saved_is_the_one_read_at_every_step(
        ops in proptest::collection::vec(op(false, false, false), 0..48),
        answers_first in any::<bool>(),
    ) {
        let mut world = World::new();
        let start = world.mcs[0].held.clone();
        let mut saved = Map::new();
        let mut taken = Map::new();
        let check = |world: &World, saved: &Map<String, Json>, taken: &Map<String, Json>| {
            for key in KEYS {
                let expected = saved.get(key).or(taken.get(key)).unwrap_or(&start[key]);
                if world.read(key) != *expected {
                    return Err(format!("{key} reads {} for {expected}", world.read(key)));
                }
            }
            Ok(())
        };
        for op in &ops {
            world.apply(op);
            match *op {
                Op::Save { key, value } => {
                    saved.insert(KEYS[key].to_owned(), json!(value));
                }
                // Each key neither saved nor taken over before takes its
                // row; the rest keep what they had.
                Op::TakeOver { rows } => {
                    for (key, row) in KEYS.iter().zip(rows) {
                        if !saved.contains_key(*key) && !taken.contains_key(*key) {
                            taken.insert((*key).to_owned(), json!(row));
                        }
                    }
                }
                _ => {}
            }
            check(&world, &saved, &taken).map_err(|e| TestCaseError::fail(format!("{e} after {ops:?}")))?;
        }
        world.drain(answers_first);
        check(&world, &saved, &taken).map_err(|e| TestCaseError::fail(format!("{e} after {ops:?}")))?;
        for key in KEYS {
            prop_assert_eq!(&world.mcs[0].held[key], &world.read(key));
        }
        prop_assert!(world.pending.is_empty());
    }
}

/// The take-over's keys and their declared defaults, as the manifest has
/// them; values are drawn from the default and two others.
const DEFAULTS: [(&str, u8); 4] = [
    ("enabled", 0),
    ("flash", 1),
    ("sound", 0),
    ("animations", 1),
];

/// Value `v` of `key`: the capture switch is a boolean.
fn val(key: &str, v: u8) -> Json {
    if key == "enabled" {
        json!(v % 2 == 1)
    } else {
        json!(v)
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    #[test]
    fn the_take_over_keeps_what_was_saved_and_fills_the_rest(
        saved in proptest::collection::vec(proptest::option::of(0..3u8), DEFAULTS.len()),
        // The listing may lag the document: what it lists is drawn apart.
        listed in proptest::collection::vec(0..3u8, DEFAULTS.len()),
        rows in proptest::collection::vec(0..3u8, DEFAULTS.len()),
    ) {
        let mut stored = Map::new();
        let mut listing = Map::new();
        for (i, (key, _)) in DEFAULTS.iter().enumerate() {
            listing.insert((*key).to_owned(), val(key, listed[i]));
            if let Some(value) = saved[i] {
                stored.insert((*key).to_owned(), val(key, value));
            }
        }
        let entry = json!({"status": "disabled", "settings": listing,
            "permissions": [{"id": "globalShortcuts", "granted": false}]});
        let legacy: Vec<(&str, Json)> =
            DEFAULTS.iter().zip(&rows).map(|((key, _), row)| (*key, val(key, *row))).collect();
        let moved = taken_over(&Json::Object(stored.clone()), &legacy);
        // The MC merges the save over what it holds.
        let mut after = stored.clone();
        for (key, value) in moved.as_object().unwrap() {
            after.insert(key.clone(), value.clone());
        }
        for (i, (key, _)) in DEFAULTS.iter().enumerate() {
            let expected = saved[i].unwrap_or(rows[i]);
            prop_assert_eq!(&after[*key], &val(key, expected), "{}", key);
            prop_assert_eq!(moved.get(*key).is_some(), saved[i].is_none(), "{}", key);
        }
        let stored = Json::Object(stored);
        prop_assert_eq!(takes_over(&entry, &stored), stored.get("enabled") != Some(&json!(false)));
    }
}
