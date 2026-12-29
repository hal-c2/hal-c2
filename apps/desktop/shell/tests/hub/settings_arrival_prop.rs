//! `EnvironmentSettings` as a state machine: pages open and close over a few
//! environments, whose settings arrive before a choice is made, after it, or
//! never (features/settings/saving-settings.feature).
//!
//! Every choice is written on each environment it was made for, wherever its
//! settings had got to by then, unless the MC itself refused it there; and it
//! is told once how it went.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::environment_settings::{EnvironmentSettings, Outcome, with};
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{READ, WRITE, failure};

/// The shell's own environment is not one: the shell reads its settings too.
const ENVIRONMENTS: [&str; 3] = ["laptop", "build-box", "studio"];

#[derive(Clone, Debug)]
enum Op {
    /// The page is for these environments now (a bit for each); none is a
    /// page closed.
    Follow(usize),
    /// An environment's settings arrive.
    Arrive(usize),
    Pick,
    /// The MC answers the oldest call to an environment.
    Answer(usize),
    Refuse(usize),
}

fn op() -> impl Strategy<Value = Op> {
    let environment = 0..ENVIRONMENTS.len();
    prop_oneof![
        3 => (0..1usize << ENVIRONMENTS.len()).prop_map(Op::Follow),
        2 => environment.clone().prop_map(Op::Arrive),
        4 => Just(Op::Pick),
        6 => environment.clone().prop_map(Op::Answer),
        1 => environment.prop_map(Op::Refuse),
    ]
}

struct Model {
    hub: Hub,
    settings: EnvironmentSettings,
    followed: Vec<&'static str>,
    /// The environments each choice was made for.
    picks: Vec<Vec<&'static str>>,
    told: Rc<RefCell<Vec<Vec<Outcome>>>>,
    /// How many reads and writes the MC refused.
    refused_reads: usize,
    refused_writes: usize,
}

impl Model {
    fn new() -> Model {
        let hub = Hub::new();
        Model {
            settings: EnvironmentSettings::new(hub.mc.clone()),
            hub,
            followed: Vec::new(),
            picks: Vec::new(),
            told: Rc::default(),
            refused_reads: 0,
            refused_writes: 0,
        }
    }

    fn pick(&mut self) -> Result<(), TestCaseError> {
        let pick = self.picks.len();
        let told = self.told.clone();
        let started = self.settings.change(
            Rc::new(move |settings, _| with(settings, &format!("pick{pick}"), Some(json!(true)))),
            move |_, outcome| told.borrow_mut()[pick].push(outcome),
        );
        prop_assert_eq!(started.is_ok(), !self.followed.is_empty());
        self.told.borrow_mut().push(match started {
            Ok(()) => Vec::new(),
            Err(outcome) => vec![outcome],
        });
        self.picks.push(self.followed.clone());
        Ok(())
    }

    /// Whether `environment` had a call to answer.
    fn answer(&mut self, environment: &str, refuse: bool) -> bool {
        let index = {
            let calls = self.hub.mc.calls.borrow();
            (0..calls.len()).find(|&i| calls[i].0 == environment && self.hub.mc.is_pending(i))
        };
        let Some(index) = index else {
            return false;
        };
        let read = self.hub.mc.calls.borrow()[index].1 == READ;
        let result = match (refuse, read) {
            (true, true) => {
                self.refused_reads += 1;
                Err(failure("Offline."))
            }
            (true, false) => {
                self.refused_writes += 1;
                Err(failure("Disk full."))
            }
            (false, true) => Ok(json!({"settings": {}, "version": 1})),
            (false, false) => Ok(json!({"version": 2})),
        };
        self.hub.mc.reply(&self.hub.engine, index, result);
        true
    }

    fn step(&mut self, op: Op) -> Result<(), TestCaseError> {
        match op {
            Op::Follow(mask) => {
                self.followed = (0..ENVIRONMENTS.len())
                    .filter(|bit| mask & (1 << bit) != 0)
                    .map(|bit| ENVIRONMENTS[bit])
                    .collect();
                let ids: Vec<String> = self.followed.iter().map(|&id| id.into()).collect();
                self.settings.set_targets(&ids);
            }
            Op::Arrive(environment) => self.hub.mc.frame(
                &self.hub.engine,
                "config",
                ENVIRONMENTS[environment],
                json!({"t": "config.settings", "settings": {}}),
            ),
            Op::Pick => self.pick()?,
            Op::Answer(environment) => {
                self.answer(ENVIRONMENTS[environment], false);
            }
            Op::Refuse(environment) => {
                self.answer(ENVIRONMENTS[environment], true);
            }
        }
        Ok(())
    }

    /// Once the MCs have answered everything.
    fn check(&self) -> Result<(), TestCaseError> {
        let mut failed = 0;
        for (made_for, told) in self.picks.iter().zip(&*self.told.borrow()) {
            prop_assert_eq!(told.len(), 1, "told {:?}", told);
            let outcome = &told[0];
            prop_assert_eq!(outcome.saved + outcome.failed.len(), made_for.len());
            for (environment, why) in &outcome.failed {
                prop_assert!(made_for.contains(&environment.as_str()));
                prop_assert!(why == "Offline." || why == "Disk full.", "{}", why);
            }
            failed += outcome.failed.len();
        }
        prop_assert_eq!(failed, self.refused_reads + self.refused_writes);

        let calls = self.hub.mc.calls.borrow();
        let written = |environment: &str, pick: usize| {
            calls
                .iter()
                .any(|(env, method, payload): &(String, String, Json)| {
                    env == environment
                        && method == WRITE
                        && payload["settings"][format!("pick{pick}")] == true
                })
        };
        let unwritten = self
            .picks
            .iter()
            .enumerate()
            .flat_map(|(pick, made_for)| made_for.iter().map(move |&env| (env, pick)))
            .filter(|&(env, pick)| !written(env, pick))
            .count();
        prop_assert_eq!(unwritten, self.refused_reads);
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    #[test]
    fn a_choice_is_saved_wherever_the_settings_had_got_to(
        ops in prop::collection::vec(op(), 1..40),
    ) {
        let mut model = Model::new();
        for op in ops {
            model.step(op)?;
        }
        while ENVIRONMENTS.iter().any(|env| model.answer(env, false)) {}
        model.check()?;
    }
}
