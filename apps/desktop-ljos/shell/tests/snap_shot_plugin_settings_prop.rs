//! The snapshot plugin's pending settings against two MCs that answer
//! saves in order and list each change they make, in order: whatever
//! order saves, answers, listings, another client's changes and a change
//! of MC come in, once every save is answered and every listing heard,
//! what the capture controller reads is what its MC holds. So a save is
//! never left shadowing the MC, and a refused one never sticks.
//!
//! And the take-over of a device's old rows: whatever the plugin has saved
//! (a saved default included) is kept, every key it has not saved takes
//! the device's row, and a capture switch saved off is never taken over.

use std::collections::VecDeque;

use hal_c2_shell::snap_shot::plugin_settings::{PendingSettings, taken_over, takes_over};
use proptest::prelude::*;
use serde_json::{Map, Value as Json, json};

const ENVS: [&str; 2] = ["a", "b"];
const KEYS: [&str; 3] = ["enabled", "flash", "sound"];

#[derive(Clone, Debug)]
enum Op {
    Save { key: usize, value: u8 },
    Answer { env: usize, ok: bool },
    Listing { env: usize },
    Elsewhere { env: usize, key: usize, value: u8 },
    Switch { env: usize },
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        (0..KEYS.len(), 0..3u8).prop_map(|(key, value)| Op::Save { key, value }),
        (0..ENVS.len(), any::<bool>()).prop_map(|(env, ok)| Op::Answer { env, ok }),
        (0..ENVS.len()).prop_map(|env| Op::Listing { env }),
        (0..ENVS.len(), 0..KEYS.len(), 0..3u8).prop_map(|(env, key, value)| Op::Elsewhere {
            env,
            key,
            value
        }),
        (0..ENVS.len()).prop_map(|env| Op::Switch { env }),
    ]
}

/// One MC: what it holds, the saves it has yet to answer (attempt and
/// settings sent), and the listings it has sent that the client has yet
/// to hear.
#[derive(Default)]
struct Mc {
    held: Map<String, Json>,
    saves: VecDeque<(u64, Json)>,
    listings: VecDeque<Json>,
}

impl Mc {
    fn change(&mut self, held: Map<String, Json>) {
        if held != self.held {
            self.held = held;
            self.listings.push_back(Json::Object(self.held.clone()));
        }
    }
}

struct World {
    pending: PendingSettings,
    mcs: [Mc; 2],
    /// The listing the client last heard from each MC.
    heard: [Json; 2],
    current: usize,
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
            current: 0,
        }
    }

    /// The controller's `follow`: the current MC's listing settles what
    /// is pending there.
    fn follow(&mut self) {
        let env = self.current;
        self.pending.listed(ENVS[env], Some(&self.heard[env]));
    }

    fn read(&self, key: &str) -> Json {
        let env = self.current;
        self.pending
            .value(ENVS[env], key)
            .cloned()
            .unwrap_or_else(|| self.heard[env][key].clone())
    }

    fn apply(&mut self, op: &Op) {
        match *op {
            Op::Save { key, value } => {
                let env = self.current;
                let (attempt, sent) =
                    self.pending
                        .save(ENVS[env], KEYS[key], json!(value), &self.heard[env]);
                self.mcs[env].saves.push_back((attempt, sent));
            }
            Op::Answer { env, ok } => {
                let Some((attempt, sent)) = self.mcs[env].saves.pop_front() else {
                    return;
                };
                if ok {
                    self.mcs[env].change(sent.as_object().cloned().unwrap());
                }
                // Another MC's listing says nothing of this save.
                let listed = (env == self.current).then(|| &self.heard[env]);
                self.pending.answered(ENVS[env], attempt, ok, listed);
                self.follow();
            }
            Op::Listing { env } => {
                if let Some(listing) = self.mcs[env].listings.pop_front() {
                    self.heard[env] = listing;
                    self.follow();
                }
            }
            Op::Elsewhere { env, key, value } => {
                let mut held = self.mcs[env].held.clone();
                held.insert(KEYS[key].to_owned(), json!(value));
                self.mcs[env].change(held);
            }
            Op::Switch { env } => {
                self.current = env;
                self.follow();
            }
        }
    }

    fn drain(&mut self) {
        for env in 0..ENVS.len() {
            while !self.mcs[env].saves.is_empty() {
                self.apply(&Op::Answer { env, ok: true });
            }
        }
        for env in 0..ENVS.len() {
            while !self.mcs[env].listings.is_empty() {
                self.apply(&Op::Listing { env });
            }
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    #[test]
    fn once_the_mc_is_heard_out_it_governs(ops in proptest::collection::vec(op(), 0..40)) {
        let mut world = World::new();
        for op in &ops {
            world.apply(op);
            // A save not yet answered reads back as saved.
            if let Op::Save { key, value } = *op {
                prop_assert_eq!(world.read(KEYS[key]), json!(value));
            }
        }
        world.drain();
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
        rows in proptest::collection::vec(0..3u8, DEFAULTS.len()),
    ) {
        // The MC lists every default with what was saved over it.
        let mut stored = Map::new();
        let mut listed = Map::new();
        for (i, (key, default)) in DEFAULTS.iter().enumerate() {
            listed.insert((*key).to_owned(), val(key, *default));
            if let Some(value) = saved[i] {
                stored.insert((*key).to_owned(), val(key, value));
                listed.insert((*key).to_owned(), val(key, value));
            }
        }
        let stored = Json::Object(stored);
        let entry = json!({"status": "disabled", "settings": listed,
            "permissions": [{"id": "globalShortcuts", "granted": false}]});
        let legacy: Vec<(&str, Json)> =
            DEFAULTS.iter().zip(&rows).map(|((key, _), row)| (*key, val(key, *row))).collect();
        let moved = taken_over(&entry, &stored, &legacy);
        for (i, (key, _)) in DEFAULTS.iter().enumerate() {
            let expected = saved[i].unwrap_or(rows[i]);
            prop_assert_eq!(&moved[*key], &val(key, expected), "{}", key);
        }
        prop_assert_eq!(takes_over(&entry, &stored), stored.get("enabled") != Some(&json!(false)));
    }
}
