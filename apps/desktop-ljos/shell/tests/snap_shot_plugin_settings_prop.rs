//! The snapshot plugin's pending settings against two MCs that answer
//! saves in order and list each change they make, in order: whatever
//! order saves, answers, listings, another client's changes and a change
//! of MC come in, once every save is answered and every listing heard,
//! what the capture controller reads is what its MC holds. So a save is
//! never left shadowing the MC, and a refused one never sticks.

use std::collections::VecDeque;

use hal_c2_shell::snap_shot::plugin_settings::PendingSettings;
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
