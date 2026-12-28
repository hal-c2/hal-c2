//! `EnvironmentSettings` as a state machine: the same settings picked several
//! times on one or two environments, while another client saves in between and
//! the MCs answer, refuse or are lost in any order
//! (features/settings/saving-settings.feature).
//!
//! Each environment saves the picks made on it one at a time, in the order
//! they were made, however the ones before ended, and none waits for another
//! environment. So a setting holds what was picked last, or what another
//! client saved after that.

use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};
use std::rc::Rc;

use hal_c2_shell::environment_settings::{EnvironmentSettings, Outcome, with};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{READ, WRITE, failure};
use crate::provider_settings::stale;

/// Neither is the shell's own environment, whose settings the shell reads too.
const ENVIRONMENTS: [&str; 2] = ["laptop", "build-box"];
const KEYS: [&str; 2] = ["clock", "sidebar.sort"];
/// A stale save is tried this many times.
const TRIES: usize = 4;

#[derive(Clone, Debug)]
enum Op {
    /// Picks a value on the first environment, the second or both.
    Pick(usize, usize, u8),
    /// Another client saves a value.
    Elsewhere(usize, usize, u8),
    /// An environment answers the call it has.
    Answer(usize),
    Refuse(usize),
    /// The connection is lost: every call under way fails.
    Disconnect,
}

fn op() -> impl Strategy<Value = Op> {
    let environment = 0..ENVIRONMENTS.len();
    let key = 0..KEYS.len();
    prop_oneof![
        6 => (0..3usize, key.clone(), 0..3u8).prop_map(|(e, k, v)| Op::Pick(e, k, v)),
        4 => (environment.clone(), key, 0..3u8).prop_map(|(e, k, v)| Op::Elsewhere(e, k, v)),
        10 => environment.clone().prop_map(Op::Answer),
        1 => environment.prop_map(Op::Refuse),
        1 => Just(Op::Disconnect),
    ]
}

/// A pick on one environment, not ended there yet.
struct Save {
    pick: usize,
    key: &'static str,
    value: Json,
    stale: usize,
}

struct Environment {
    settings: Json,
    version: i64,
    /// The first is the one being saved.
    saves: VecDeque<Save>,
    /// What each setting was last picked as, unless another client saved it
    /// after.
    picked: BTreeMap<&'static str, Json>,
}

struct Model {
    hub: Hub,
    settings: EnvironmentSettings,
    environments: Vec<Environment>,
    /// How each pick is to end, and on how many environments it has not yet.
    expected: Vec<(Outcome, usize)>,
    told: Rc<RefCell<Vec<Vec<Outcome>>>>,
}

impl Model {
    fn new() -> Model {
        let hub = Hub::new();
        Model {
            settings: EnvironmentSettings::new(hub.mc.clone()),
            hub,
            environments: ENVIRONMENTS
                .iter()
                .map(|_| Environment {
                    settings: json!({}),
                    version: 1,
                    saves: VecDeque::new(),
                    picked: BTreeMap::new(),
                })
                .collect(),
            expected: Vec::new(),
            told: Rc::default(),
        }
    }

    fn pick(&mut self, targets: usize, key: &'static str, value: Json) {
        let targets = match targets {
            2 => vec![0, 1],
            one => vec![one],
        };
        let ids: Vec<String> = targets.iter().map(|&t| ENVIRONMENTS[t].into()).collect();
        self.settings.set_targets(&ids);
        for &target in &targets {
            self.push(target);
        }
        let pick = self.expected.len();
        self.expected.push((Outcome::default(), targets.len()));
        self.told.borrow_mut().push(Vec::new());
        for target in targets {
            self.environments[target].saves.push_back(Save {
                pick,
                key,
                value: value.clone(),
                stale: 0,
            });
        }
        let told = self.told.clone();
        self.settings
            .change(
                Rc::new(move |settings, _| with(settings, key, Some(value.clone()))),
                move |_, outcome| told.borrow_mut()[pick].push(outcome),
            )
            .expect("an environment that answers");
    }

    fn push(&self, target: usize) {
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            ENVIRONMENTS[target],
            json!({"t": "config.settings", "settings": self.environments[target].settings}),
        );
    }

    fn elsewhere(&mut self, target: usize, key: &'static str, value: Json) {
        let environment = &mut self.environments[target];
        environment.settings = with(environment.settings.take(), key, Some(value));
        environment.version += 1;
        environment.picked.remove(key);
        self.push(target);
    }

    /// The save under way on `target` ends.
    fn end(&mut self, target: usize, error: Option<&McError>) {
        let environment = &mut self.environments[target];
        let save = environment.saves.pop_front().expect("a save under way");
        let (outcome, waiting) = &mut self.expected[save.pick];
        *waiting -= 1;
        match error {
            Some(error) => {
                let id = ENVIRONMENTS[target].to_owned();
                outcome.failed.insert(id, error.message.clone());
            }
            None => {
                outcome.saved += 1;
                environment.picked.insert(save.key, save.value);
            }
        }
    }

    fn unanswered(&self, target: usize) -> Vec<usize> {
        let calls = self.hub.mc.calls.borrow();
        (0..calls.len())
            .filter(|&i| calls[i].0 == ENVIRONMENTS[target] && self.hub.mc.is_pending(i))
            .collect()
    }

    fn answer(&mut self, target: usize, refusal: Option<McError>) -> Result<(), TestCaseError> {
        let Some(&index) = self.unanswered(target).first() else {
            return Ok(());
        };
        let (_, method, payload) = self.hub.mc.calls.borrow()[index].clone();
        let environment = &mut self.environments[target];
        let save = environment.saves.front_mut().expect("a save under way");
        let edited = with(
            environment.settings.clone(),
            save.key,
            Some(save.value.clone()),
        );
        let result = if let Some(refusal) = refusal {
            self.end(target, Some(&refusal));
            Err(refusal)
        } else if method == READ {
            let answer = json!({
                "settings": environment.settings,
                "version": environment.version,
            });
            if edited == environment.settings {
                self.end(target, None);
            }
            Ok(answer)
        } else if payload["version"] != json!(environment.version) {
            prop_assert_eq!(&method, WRITE);
            save.stale += 1;
            if save.stale == TRIES {
                self.end(target, Some(&stale()));
            }
            Err(stale())
        } else {
            prop_assert_eq!(&method, WRITE);
            prop_assert_eq!(
                &payload["settings"],
                &edited,
                "not the pick whose turn it is"
            );
            environment.settings = edited;
            environment.version += 1;
            let version = environment.version;
            self.end(target, None);
            self.push(target);
            Ok(json!({"version": version}))
        };
        self.hub.mc.reply(&self.hub.engine, index, result);
        Ok(())
    }

    fn step(&mut self, op: Op) -> Result<(), TestCaseError> {
        match op {
            Op::Pick(targets, key, value) => self.pick(targets, KEYS[key], json!(value)),
            Op::Elsewhere(target, key, value) => self.elsewhere(target, KEYS[key], json!(value)),
            Op::Answer(target) => self.answer(target, None)?,
            Op::Refuse(target) => self.answer(target, Some(failure("Disk full.")))?,
            Op::Disconnect => {
                for target in 0..ENVIRONMENTS.len() {
                    self.answer(target, Some(McError::new("disconnected")))?;
                }
            }
        }
        self.check()
    }

    fn check(&self) -> Result<(), TestCaseError> {
        for (target, environment) in self.environments.iter().enumerate() {
            // One save at a time, whatever the other environment does.
            prop_assert_eq!(
                self.unanswered(target).len(),
                usize::from(!environment.saves.is_empty()),
                "{} has {} picks to save",
                ENVIRONMENTS[target],
                environment.saves.len()
            );
            if environment.saves.is_empty() {
                for (key, value) in &environment.picked {
                    let held = with(environment.settings.clone(), key, Some(value.clone()));
                    prop_assert_eq!(&held, &environment.settings, "{} went back", key);
                }
            }
        }
        // Each pick is told once how it went, when it has ended everywhere.
        for ((expected, waiting), told) in self.expected.iter().zip(&*self.told.borrow()) {
            let expected: Vec<_> = (*waiting == 0).then_some(expected).into_iter().collect();
            prop_assert_eq!(told.iter().collect::<Vec<_>>(), expected);
        }
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    #[test]
    fn each_environment_saves_the_picks_in_order(ops in prop::collection::vec(op(), 1..50)) {
        let mut model = Model::new();
        for op in ops {
            model.step(op)?;
        }
        while model.environments.iter().any(|e| !e.saves.is_empty()) {
            for target in 0..ENVIRONMENTS.len() {
                model.answer(target, None)?;
                model.check()?;
            }
        }
    }
}
