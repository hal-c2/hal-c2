//! The snapshot plugin's pending settings against two MCs that each take
//! saves as they arrive, merge them over what they hold, and send the
//! listing of each change before the answer to the save that made it (one
//! queue per MC, as the socket writes them): whatever order saves, MC work,
//! deliveries, another client's changes and a change of MC come in, once
//! every save is answered and every listing heard, what the capture
//! controller reads is what its MC holds. So a save is never left shadowing
//! the MC, and a refused one never sticks. Only one save is ever out per
//! MC, and with nothing else changing the MC, the last value saved is the
//! one it keeps.
//!
//! And the take-over of a device's old rows: whatever the plugin has saved
//! (a saved default included) is kept whatever its listing says, every key
//! it has not saved takes the device's row, and a capture switch saved off
//! is never taken over.

use std::collections::VecDeque;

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
    /// The MC handles the save that reached it, taking it or not.
    Handle {
        env: usize,
        ok: bool,
    },
    /// The client hears the MC's next listing or answer.
    Deliver {
        env: usize,
    },
    Elsewhere {
        env: usize,
        key: usize,
        value: u8,
    },
    Switch {
        env: usize,
    },
}

fn op(refusals: bool, others: bool) -> impl Strategy<Value = Op> {
    let ok = if refusals {
        any::<bool>().boxed()
    } else {
        Just(true).boxed()
    };
    let save = (0..KEYS.len(), 0..3u8).prop_map(|(key, value)| Op::Save { key, value });
    let handle = (0..ENVS.len(), ok).prop_map(|(env, ok)| Op::Handle { env, ok });
    let deliver = (0..ENVS.len()).prop_map(|env| Op::Deliver { env });
    if !others {
        return prop_oneof![save, handle, deliver].boxed();
    }
    prop_oneof![
        save,
        handle,
        deliver,
        (0..ENVS.len(), 0..KEYS.len(), 0..3u8).prop_map(|(env, key, value)| Op::Elsewhere {
            env,
            key,
            value
        }),
        (0..ENVS.len()).prop_map(|env| Op::Switch { env }),
    ]
    .boxed()
}

enum Out {
    Listing(Json),
    Answer(u64),
}

/// One MC: what it holds, the saves that reached it, and what it has sent
/// the client that the client has yet to hear.
#[derive(Default)]
struct Mc {
    held: Map<String, Json>,
    saves: VecDeque<Save>,
    out: VecDeque<Out>,
}

impl Mc {
    fn change(&mut self, held: Map<String, Json>) {
        if held != self.held {
            self.held = held;
            self.out
                .push_back(Out::Listing(Json::Object(self.held.clone())));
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

    fn send(&mut self, save: Save) {
        let env = ENVS.iter().position(|e| *e == save.environment).unwrap();
        self.mcs[env].saves.push_back(save);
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
                if let Some(save) = self.pending.save(ENVS[env], KEYS[key], json!(value)) {
                    self.send(save);
                }
            }
            Op::Handle { env, ok } => {
                let Some(save) = self.mcs[env].saves.pop_front() else {
                    return;
                };
                if ok {
                    let mut held = self.mcs[env].held.clone();
                    for (key, value) in save.settings.as_object().unwrap() {
                        held.insert(key.clone(), value.clone());
                    }
                    self.mcs[env].change(held);
                }
                self.mcs[env].out.push_back(Out::Answer(save.attempt));
            }
            Op::Deliver { env } => match self.mcs[env].out.pop_front() {
                Some(Out::Listing(listing)) => self.heard[env] = listing,
                Some(Out::Answer(attempt)) => {
                    if let Some(next) = self.pending.answered(ENVS[env], attempt) {
                        self.send(next);
                    }
                }
                None => {}
            },
            Op::Elsewhere { env, key, value } => {
                let mut held = self.mcs[env].held.clone();
                held.insert(KEYS[key].to_owned(), json!(value));
                self.mcs[env].change(held);
            }
            Op::Switch { env } => self.current = env,
        }
    }

    fn drain(&mut self) {
        while self
            .mcs
            .iter()
            .any(|mc| !mc.saves.is_empty() || !mc.out.is_empty())
        {
            for env in 0..ENVS.len() {
                self.apply(&Op::Handle { env, ok: true });
                self.apply(&Op::Deliver { env });
            }
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    #[test]
    fn once_the_mc_is_heard_out_it_governs(
        ops in proptest::collection::vec(op(true, true), 0..40),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.apply(op);
            // A save not yet answered reads back as saved.
            if let Op::Save { key, value } = *op {
                prop_assert_eq!(world.read(KEYS[key]), json!(value));
            }
            let out: usize = world
                .mcs
                .iter()
                .map(|mc| {
                    let answers = mc.out.iter().filter(|o| matches!(o, Out::Answer(_))).count();
                    mc.saves.len() + answers
                })
                .sum();
            prop_assert!(out <= 1, "two saves out at once after {:?}", ops);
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

    #[test]
    fn the_last_value_saved_is_the_one_the_mc_keeps(
        ops in proptest::collection::vec(op(false, false), 0..40),
    ) {
        let mut world = World::new();
        let mut last = Map::new();
        for op in &ops {
            world.apply(op);
            if let Op::Save { key, value } = *op {
                last.insert(KEYS[key].to_owned(), json!(value));
            }
        }
        world.drain();
        for (key, value) in &last {
            prop_assert_eq!(&world.mcs[0].held[key], value, "{} after {:?}", key, ops);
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
