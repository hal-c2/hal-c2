//! ServerUpdates as a state machine over what the user does to the cluster's
//! servers (update one, Update all, copy the command, answer the question)
//! and what comes back (each server's answer, a server going offline), in
//! any order (port of mobile-qt's tst_ServerUpdatesProp). The model is the
//! ledger's rule (features/settings/updates.feature, "Updating a server"): a
//! server is called at most once at a time and only when it can update from
//! here, a desktop app is never relaunched without a yes, a newer question
//! replaces an unanswered one, and every answer is reported exactly once,
//! for the server it came from.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::controller;
use hal_c2_shell::controllers::connection_health::ConnectionHealth;
use hal_c2_shell::controllers::server_updates::ServerUpdates;
use proptest::prelude::*;
use serde_json::{Value, json};

use crate::Hub;
use crate::page::failure;

const MACHINES: usize = 4;
const APP: &str = "1.4.0";
const METHOD: &str = "server.updateServer";
/// One machine per way of updating.
const SELF_UPDATE: [&str; MACHINES] = ["boot-service", "desktop-managed", "desktop-managed", ""];
const DESKTOP_APP_UPDATE: [bool; MACHINES] = [false, true, false, false];

fn id_of(machine: usize) -> String {
    format!("env-{}", machine + 1)
}

fn label_of(machine: usize) -> String {
    format!("machine {machine}")
}

#[derive(Clone, Debug)]
struct Model {
    behind: [bool; MACHINES],
    online: [bool; MACHINES],
    updating: [bool; MACHINES],
    /// The question on screen: the machines a yes starts.
    question: Option<Vec<usize>>,
    copy_fails: bool,
    toasts: usize,
}

impl Model {
    fn path(machine: usize) -> &'static str {
        if SELF_UPDATE[machine].is_empty() {
            "command"
        } else if SELF_UPDATE[machine] != "desktop-managed" {
            "update"
        } else if DESKTOP_APP_UPDATE[machine] {
            "desktop"
        } else {
            "desktop-manual"
        }
    }

    fn offered(&self, machine: usize) -> bool {
        self.online[machine] && self.behind[machine] && !self.updating[machine]
    }

    fn updatable(&self, machine: usize) -> bool {
        self.offered(machine) && matches!(Self::path(machine), "update" | "desktop")
    }
}

struct Sut {
    hub: Hub,
    rev: i64,
    copied: Rc<RefCell<Vec<String>>>,
    copy_fails: Rc<RefCell<bool>>,
}

impl Sut {
    fn new(model: &Model) -> Sut {
        let hub = Hub::clustered();
        hub.mc.set_ready(&hub.engine, true);
        let copied = Rc::new(RefCell::new(Vec::new()));
        let copy_fails = Rc::new(RefCell::new(false));
        let (sink, fails) = (copied.clone(), copy_fails.clone());
        Bridge::of(&hub.engine).set_clipboard_writer(&hub.engine, move |text| {
            if *fails.borrow() {
                return false;
            }
            sink.borrow_mut().push(text.to_owned());
            true
        });
        let mut sut = Sut {
            hub,
            rev: 0,
            copied,
            copy_fails,
        };
        sut.describe(model);
        controller::with::<ConnectionHealth, _>(&sut.hub.engine, |health, engine| {
            health.set_client_version(engine, APP);
        });
        controller::with::<ServerUpdates, _>(&sut.hub.engine, |updates, engine| {
            updates.refresh(engine);
        });
        sut
    }

    /// The cluster's machines as the model says they are.
    fn describe(&mut self, model: &Model) {
        self.rev += 1;
        let mcs: Vec<Value> = (0..MACHINES)
            .map(|n| {
                let mut capabilities = json!({"desktopAppUpdate": DESKTOP_APP_UPDATE[n]});
                if !SELF_UPDATE[n].is_empty() {
                    capabilities["serverSelfUpdate"] = json!(SELF_UPDATE[n]);
                }
                json!({
                    "mc": format!("mc-{n}"),
                    "online": model.online[n],
                    "epoch": "e",
                    "rev": self.rev,
                    "environment": {
                        "environmentId": id_of(n),
                        "label": label_of(n),
                        "serverVersion": if model.behind[n] { "1.3.0" } else { APP },
                        "capabilities": capabilities,
                    },
                })
            })
            .collect();
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": mcs, "rows": []}),
        );
    }

    fn state(&self) -> Value {
        self.hub.published("serverUpdates")
    }

    fn toasts(&self) -> Vec<Value> {
        self.hub.published("toasts")["items"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    /// Calls to `server.updateServer` on `environment` not answered yet.
    fn pending(&self, environment: &str) -> Vec<usize> {
        let calls = self.hub.mc.calls.borrow();
        (0..calls.len())
            .filter(|&i| {
                calls[i].0 == environment && calls[i].1 == METHOD && self.hub.mc.is_pending(i)
            })
            .collect()
    }

    fn question(&self) -> Value {
        self.hub.published("confirmation")
    }
}

fn check(model: &Model, sut: &Sut) -> Result<(), TestCaseError> {
    let state = sut.state();
    for n in 0..MACHINES {
        let pending = sut.pending(&id_of(n));
        // Never a second call to a server already updating.
        prop_assert!(pending.len() <= 1);
        prop_assert_eq!(!pending.is_empty(), model.updating[n]);
        prop_assert_eq!(
            state["machines"][n]["updating"].as_bool(),
            Some(model.updating[n])
        );
        if let Some(&i) = pending.first() {
            prop_assert_eq!(&sut.hub.mc.calls.borrow()[i].2["targetVersion"], APP);
        }
    }
    prop_assert_eq!(!sut.question().is_null(), model.question.is_some());
    prop_assert_eq!(sut.toasts().len(), model.toasts);
    let updatable = (0..MACHINES).filter(|&n| model.updatable(n)).count();
    prop_assert_eq!(state["updatable"].as_u64(), Some(updatable as u64));
    Ok(())
}

#[derive(Clone, Debug)]
enum Step {
    Update(usize),
    UpdateAll,
    Answer(bool),
    Reply(usize, bool),
    Copy(usize),
    World(usize, bool, bool),
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        2 => (0..MACHINES).prop_map(Step::Update),
        1 => Just(Step::UpdateAll),
        1 => any::<bool>().prop_map(Step::Answer),
        2 => (0..MACHINES, any::<bool>()).prop_map(|(n, ok)| Step::Reply(n, ok)),
        1 => (0..MACHINES).prop_map(Step::Copy),
        1 => (0..MACHINES, any::<bool>(), any::<bool>()).prop_map(|(n, o, c)| Step::World(n, o, c)),
    ]
}

fn run_step(step: &Step, model: &mut Model, sut: &mut Sut) -> Result<(), TestCaseError> {
    match *step {
        Step::Update(machine) => {
            let offered = model.offered(machine);
            let path = Model::path(machine);
            let question = model.question.clone();
            if offered {
                match path {
                    "command" => model.toasts += 1,
                    "update" => model.updating[machine] = true,
                    "desktop" => model.question = Some(vec![machine]),
                    _ => {}
                }
            }
            sut.hub.dispatch(
                "serverUpdates.update",
                json!({"environmentId": id_of(machine)}),
            );
            if offered && path == "command" {
                // The command for this app's version, said to be run on that machine.
                let toast = sut.toasts()[0].clone();
                let want = if sut.copy_fails.borrow().to_owned() {
                    "error"
                } else {
                    "success"
                };
                prop_assert_eq!(toast["type"].as_str(), Some(want));
                let description = toast["description"].as_str().unwrap_or_default().to_owned();
                let wanted = format!("npx hal-c2@{APP}");
                prop_assert!(description.contains(wanted.as_str()));
                prop_assert!(description.contains(&label_of(machine)));
                if want == "success" {
                    prop_assert_eq!(
                        sut.copied.borrow().last().cloned(),
                        Some(format!("npx hal-c2@{APP}"))
                    );
                }
            }
            if model.question != question {
                prop_assert!(
                    sut.question()["title"]
                        .as_str()
                        .unwrap_or_default()
                        .contains(&label_of(machine))
                );
            }
        }
        Step::UpdateAll => {
            let eligible: Vec<usize> = (0..MACHINES).filter(|&n| model.updatable(n)).collect();
            let desktop = eligible.iter().any(|&n| Model::path(n) == "desktop");
            if !eligible.is_empty() {
                if desktop {
                    model.question = Some(eligible);
                } else {
                    for n in eligible {
                        model.updating[n] = true;
                    }
                }
            }
            sut.hub.dispatch("serverUpdates.updateAll", json!({}));
        }
        Step::Answer(yes) => {
            let Some(machines) = model.question.take() else {
                check(model, sut)?;
                return Ok(());
            };
            if yes {
                for n in machines {
                    model.updating[n] = true;
                }
            }
            let id = sut.question()["requestId"].clone();
            sut.hub.dispatch(
                "confirmation.answer",
                json!({"requestId": id, "accepted": yes}),
            );
        }
        Step::Reply(machine, ok) => {
            let pending = sut.pending(&id_of(machine));
            if model.updating[machine] {
                model.updating[machine] = false;
                model.toasts += 1;
            }
            if let Some(&index) = pending.first() {
                let result = if ok {
                    Ok(json!({"targetVersion": APP}))
                } else {
                    Err(failure("Disk is full"))
                };
                sut.hub.mc.reply(&sut.hub.engine, index, result);
                // Reported for the machine that answered, with what it said.
                let toast = sut.toasts().first().cloned().expect("a toast");
                prop_assert_eq!(
                    toast["type"].as_str(),
                    Some(if ok { "success" } else { "error" })
                );
                if ok {
                    prop_assert_eq!(
                        toast["title"].as_str().map(str::to_owned),
                        Some(format!("{} updated", label_of(machine)))
                    );
                    let want = if SELF_UPDATE[machine] == "desktop-managed" {
                        format!("Desktop app relaunched on {APP}.")
                    } else {
                        format!("Reconnected on hal-c2@{APP}.")
                    };
                    prop_assert_eq!(toast["description"].as_str().map(str::to_owned), Some(want));
                } else {
                    prop_assert_eq!(toast["description"].as_str(), Some("Disk is full"));
                }
            }
        }
        Step::Copy(machine) => {
            model.toasts += 1;
            sut.hub.dispatch(
                "serverUpdates.copyCommand",
                json!({"environmentId": id_of(machine)}),
            );
        }
        Step::World(machine, online, copy_fails) => {
            model.online[machine] = online;
            model.copy_fails = copy_fails;
            *sut.copy_fails.borrow_mut() = copy_fails;
            let snapshot = model.clone();
            sut.describe(&snapshot);
        }
    }
    check(model, sut)
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(48))]

    /// Each server is updated once at a time, desktop apps only on a yes,
    /// every answer reported once.
    #[test]
    fn each_server_is_updated_once_at_a_time(
        behind in proptest::array::uniform4(any::<bool>()),
        steps in proptest::collection::vec(step(), 1..40),
    ) {
        let mut model = Model {
            behind,
            online: [true; MACHINES],
            updating: [false; MACHINES],
            question: None,
            copy_fails: false,
            toasts: 0,
        };
        let mut sut = Sut::new(&model);
        check(&model, &sut)?;
        for step in &steps {
            run_step(step, &mut model, &mut sut)?;
        }
    }
}
