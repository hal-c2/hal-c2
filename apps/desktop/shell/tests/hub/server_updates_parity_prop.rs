//! ServerUpdates as a state machine over what the user does to the cluster's
//! servers (update one, Update all, copy the command, answer the question)
//! and what comes back (each server's answer, a server going offline), in
//! any order (port of mobile-qt's tst_ServerUpdatesProp). The model is the
//! ledger's rule (features/settings/updates.feature, "Updating a server"): a
//! server is called at most once at a time and only when it can update from
//! here, a desktop app is never relaunched without a yes, a newer question
//! replaces an unanswered one, and every answer is reported exactly once,
//! for the server it came from. Whether a server can be updated from here also
//! follows the sessions that would call it: the shell's own, then, for a
//! server another client serves, the one its own link holds, each read once
//! per connection, forgotten when the connection changes or the server goes
//! offline, and a late answer from a read that was forgotten counts for nothing.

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

const MACHINES: usize = 8;
const APP: &str = "1.4.0";
const METHOD: &str = "server.updateServer";
const SESSION: &str = "GET /api/auth/session";
/// One machine per way of updating; `env-1` is the shell's own MC, so the
/// fifth is a server reached over a link of its own. The last three, like the
/// fourth, were started by hand, and differ in what they say of themselves.
const SELF_UPDATE: [&str; MACHINES] = [
    "boot-service",
    "desktop-managed",
    "desktop-managed",
    "",
    "boot-service",
    "",
    "",
    "",
];
const DESKTOP_APP_UPDATE: [bool; MACHINES] =
    [false, true, false, false, false, false, false, false];
/// How each says it was installed, and the machine it runs on.
const INSTALLED: [(&str, &str, &str); MACHINES] = [
    ("release", "linux", "x64"),
    ("release", "darwin", "arm64"),
    ("release", "linux", "x64"),
    ("checkout", "windows", "x64"),
    ("release", "linux", "arm64"),
    ("unknown", "darwin", "arm64"),
    ("unknown", "darwin", "x64"),
    // An older server says neither.
    ("", "", ""),
];

/// The command a server started by hand is offered: none for the last two.
fn command_of(machine: usize) -> Option<String> {
    match machine {
        3 => Some("git pull && mise run mc:reload".into()),
        5 => Some(format!(
            "curl -fLO https://github.com/hal-c2/hal-c2/releases/download/v{APP}/hal-c2-mc-{APP}-darwin-arm64 && chmod +x hal-c2-mc-{APP}-darwin-arm64 && ./hal-c2-mc-{APP}-darwin-arm64"
        )),
        _ => None,
    }
}

fn id_of(machine: usize) -> String {
    format!("env-{}", machine + 1)
}

fn label_of(machine: usize) -> String {
    format!("machine {machine}")
}

/// What a session read comes back with.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Read {
    /// Holds both scopes `server.updateServer` needs.
    Allowed,
    /// Misses one.
    Blocked,
    /// Could not be read: let through for the MC to refuse.
    Failed,
}

/// The session reads of one connection: the answer held, the read in flight
/// for it, and the reads that were forgotten and may still answer.
#[derive(Clone, Debug, Default)]
struct Reading {
    held: Option<Read>,
    open: bool,
    stale: u32,
}

impl Reading {
    /// The connection changed or the server went away: what was held is
    /// gone and the read in flight answers into the void.
    fn forget(&mut self) {
        self.held = None;
        if self.open {
            self.stale += 1;
            self.open = false;
        }
    }

    /// The oldest unanswered read comes back with `read`.
    fn answer(&mut self, read: Read) {
        if self.stale > 0 {
            self.stale -= 1;
        } else if self.open {
            self.held = Some(read);
            self.open = false;
        }
    }

    fn unanswered(&self) -> usize {
        self.stale as usize + usize::from(self.open)
    }

    fn blocked(&self) -> bool {
        self.held == Some(Read::Blocked)
    }
}

#[derive(Clone, Debug)]
struct Model {
    behind: [bool; MACHINES],
    online: [bool; MACHINES],
    updating: [bool; MACHINES],
    /// The shell's own session, and the session of each remote link.
    session: Reading,
    links: [Reading; MACHINES],
    /// The question on screen: the machines a yes starts.
    question: Option<Vec<usize>>,
    copy_fails: bool,
    toasts: usize,
}

impl Model {
    fn path(machine: usize) -> &'static str {
        if command_of(machine).is_some() {
            "command"
        } else if SELF_UPDATE[machine].is_empty() {
            "manual"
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

    /// The scope a server update is refused for from here: the shell's own
    /// session first, then the link that serves the machine (`env-1` is
    /// served by the shell's own MC).
    fn blocked(&self, machine: usize) -> Option<&'static str> {
        if !matches!(Self::path(machine), "update" | "desktop") {
            None
        } else if self.session.blocked() {
            Some("access:write")
        } else if machine != 0 && self.links[machine].blocked() {
            Some("terminal:operate")
        } else {
            None
        }
    }

    fn updatable(&self, machine: usize) -> bool {
        self.offered(machine)
            && matches!(Self::path(machine), "update" | "desktop")
            && self.blocked(machine).is_none()
    }

    /// The connection came back: every held answer is forgotten.
    fn reconnect(&mut self) {
        self.session.forget();
        for n in 1..MACHINES {
            self.links[n].forget();
        }
    }

    /// Machine `n` went offline or came back.
    fn presence(&mut self, n: usize, online: bool) {
        if n != 0 && online != self.online[n] {
            self.links[n].forget();
        }
        self.online[n] = online;
    }

    /// A session is only worth reading for a machine that could be updated.
    fn needs_scopes(&self, machine: usize) -> bool {
        self.online[machine]
            && self.behind[machine]
            && matches!(Self::path(machine), "update" | "desktop")
    }

    /// What the controller asks for after each step: this session once per
    /// connection and each remote machine's link once, while a machine
    /// needs them, and never otherwise.
    fn settle(&mut self) {
        if !(0..MACHINES).any(|n| self.needs_scopes(n)) {
            return;
        }
        if self.session.held.is_none() && !self.session.open {
            self.session.open = true;
        }
        for n in 1..MACHINES {
            if self.needs_scopes(n) && self.links[n].held.is_none() && !self.links[n].open {
                self.links[n].open = true;
            }
        }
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
        // The connection comes up: the sessions a machine needs are read.
        sut.hub.mc.set_ready(&sut.hub.engine, true);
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
                let mut environment = json!({
                    "environmentId": id_of(n),
                    "label": label_of(n),
                    "serverVersion": if model.behind[n] { "1.3.0" } else { APP },
                    "capabilities": capabilities,
                });
                let (installation, os, arch) = INSTALLED[n];
                if !installation.is_empty() {
                    environment["installation"] = json!(installation);
                    environment["platform"] = json!({"os": os, "arch": arch});
                }
                json!({
                    "mc": format!("mc-{n}"),
                    "online": model.online[n],
                    "epoch": "e",
                    "rev": self.rev,
                    "environment": environment,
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

    /// Session reads on `environment` not answered yet.
    fn reads(&self, environment: &str) -> usize {
        let calls = self.hub.mc.calls.borrow();
        (0..calls.len())
            .filter(|&i| {
                calls[i].0 == environment && calls[i].1 == SESSION && self.hub.mc.is_pending(i)
            })
            .count()
    }

    /// Answers the oldest unanswered read on `environment` (none for the
    /// shell's own) as `read` says; nothing when there is none.
    fn answer_read(&self, environment: &str, read: Read) {
        let Some(index) = self.hub.mc.pending_on(environment, SESSION) else {
            return;
        };
        let result = match read {
            Read::Allowed => {
                Ok(json!({"authenticated": true, "scopes": ["access:write", "terminal:operate"]}))
            }
            // The shell's own session misses access:write, a link's
            // terminal:operate, so a reason says which one it came from.
            Read::Blocked if environment.is_empty() => {
                Ok(json!({"authenticated": true, "scopes": ["terminal:operate"]}))
            }
            Read::Blocked => Ok(json!({"authenticated": true, "scopes": ["access:write"]})),
            Read::Failed => Err(failure("Unreachable")),
        };
        self.hub.mc.reply(&self.hub.engine, index, result);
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
    // Why a server cannot be updated from here, and from which session.
    for n in 0..MACHINES {
        // A command only for a server started by hand, and one that fits it.
        prop_assert_eq!(state["machines"][n]["path"].as_str(), Some(Model::path(n)));
        let command = command_of(n).unwrap_or_default();
        prop_assert_eq!(
            state["machines"][n]["command"].as_str(),
            Some(command.as_str())
        );
        let reason = state["machines"][n]["blockedReason"]
            .as_str()
            .unwrap_or_default();
        match model.blocked(n) {
            None => prop_assert_eq!(reason, ""),
            Some("access:write") => {
                prop_assert!(
                    reason.contains("access:write") && !reason.contains("terminal:operate")
                );
            }
            Some(_) => {
                prop_assert!(
                    reason.contains("terminal:operate") && !reason.contains("access:write")
                );
            }
        }
    }
    let own = state["blockedReason"].as_str().unwrap_or_default();
    prop_assert_eq!(own.is_empty(), !model.session.blocked());
    // Each session is read once per connection.
    prop_assert_eq!(sut.reads(""), model.session.unanswered());
    for n in 1..MACHINES {
        prop_assert_eq!(sut.reads(&id_of(n)), model.links[n].unanswered());
    }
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
    /// The oldest unanswered read of the shell's own session (`None`) or of
    /// a server's link comes back.
    Read(Option<usize>, Read),
    /// The connection to the MC drops and comes back.
    Reconnect,
}

fn read() -> impl Strategy<Value = Read> {
    prop_oneof![
        2 => Just(Read::Allowed),
        2 => Just(Read::Blocked),
        1 => Just(Read::Failed),
    ]
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        2 => (0..MACHINES).prop_map(Step::Update),
        1 => Just(Step::UpdateAll),
        1 => any::<bool>().prop_map(Step::Answer),
        2 => (0..MACHINES, any::<bool>()).prop_map(|(n, ok)| Step::Reply(n, ok)),
        1 => (0..MACHINES).prop_map(Step::Copy),
        1 => (0..MACHINES, any::<bool>(), any::<bool>()).prop_map(|(n, o, c)| Step::World(n, o, c)),
        3 => (proptest::option::of(1..MACHINES), read()).prop_map(|(n, r)| Step::Read(n, r)),
        1 => Just(Step::Reconnect),
    ]
}

fn run_step(step: &Step, model: &mut Model, sut: &mut Sut) -> Result<(), TestCaseError> {
    apply(step, model, sut)?;
    model.settle();
    check(model, sut)
}

fn apply(step: &Step, model: &mut Model, sut: &mut Sut) -> Result<(), TestCaseError> {
    match *step {
        Step::Update(machine) => {
            let offered = model.offered(machine) && model.blocked(machine).is_none();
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
                let wanted = command_of(machine).unwrap_or_default();
                prop_assert!(description.contains(wanted.as_str()));
                prop_assert!(description.contains(&label_of(machine)));
                if want == "success" {
                    prop_assert_eq!(sut.copied.borrow().last().cloned(), Some(wanted));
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
                return Ok(());
            };
            if yes {
                // Machines that cannot be updated from here by now are left out.
                for n in machines {
                    if model.blocked(n).is_none() {
                        model.updating[n] = true;
                    }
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
            // Nothing to copy, and nothing said, where no command is offered.
            if Model::path(machine) == "command" {
                model.toasts += 1;
            }
            sut.hub.dispatch(
                "serverUpdates.copyCommand",
                json!({"environmentId": id_of(machine)}),
            );
        }
        Step::World(machine, online, copy_fails) => {
            model.presence(machine, online);
            model.copy_fails = copy_fails;
            *sut.copy_fails.borrow_mut() = copy_fails;
            let snapshot = model.clone();
            sut.describe(&snapshot);
        }
        Step::Read(machine, read) => {
            let environment = machine.map(id_of).unwrap_or_default();
            match machine {
                None => model.session.answer(read),
                Some(n) => model.links[n].answer(read),
            }
            sut.answer_read(&environment, read);
        }
        Step::Reconnect => {
            model.reconnect();
            sut.hub.mc.set_ready(&sut.hub.engine, false);
            sut.hub.mc.set_ready(&sut.hub.engine, true);
        }
    }
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(48))]

    /// Each server is updated once at a time, desktop apps only on a yes,
    /// every answer reported once.
    #[test]
    fn each_server_is_updated_once_at_a_time(
        behind in proptest::array::uniform8(any::<bool>()),
        steps in proptest::collection::vec(step(), 1..40),
    ) {
        let mut model = Model {
            behind,
            online: [true; MACHINES],
            updating: [false; MACHINES],
            session: Reading::default(),
            links: std::array::from_fn(|_| Reading::default()),
            question: None,
            copy_fails: false,
            toasts: 0,
        };
        let mut sut = Sut::new(&model);
        model.settle();
        check(&model, &sut)?;
        for step in &steps {
            run_step(step, &mut model, &mut sut)?;
        }
    }
}
