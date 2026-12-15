//! Maintenance's published view against a model of its machines,
//! in the spirit of mobile-qt's RapidCheck prop
//! (tests/prop/tst_MaintenanceProp, which drives the whole shell
//! against a fake MC): here the pure core is driven through
//! session answers, release checks, updates that start, answer,
//! come back or give up, and provider updates, and after each step
//! the published state must agree — blocked text, targets, the
//! updatable count, groups of a provider behind on several
//! machines, and outcomes only for updates that ended. Which server a
//! session may update follows the session that would call it: this
//! phone's own, then, for a machine reached over a link of its own, the
//! link's, read once per connection, forgotten when the connection drops
//! or the machine goes offline, and a late answer from a forgotten read
//! counts for nothing.

use hal_c2_mobile::maintenance::{Core, Machine, Outcome, Release, Session, can_update_provider};
use proptest::prelude::*;
use serde_json::{Map, Value as Json, json};

fn machine(id: &str, version: &str, capabilities: Map<String, Json>) -> Machine {
    Machine {
        environment_id: id.into(),
        label: format!("Machine {id}"),
        version: version.into(),
        online: true,
        local: id == "env-a",
        capabilities,
    }
}

fn caps(self_update: &str, desktop_app: bool) -> Map<String, Json> {
    let mut caps = Map::new();
    if !self_update.is_empty() {
        caps.insert("serverSelfUpdate".into(), json!(self_update));
    }
    caps.insert("desktopAppUpdate".into(), json!(desktop_app));
    caps
}

/// Whether a cached release is newer than the machine's version `n`
/// (versions are "0.<n>.0").
fn released_past(core: &Core, id: &str, n: u32) -> bool {
    core.releases.get(id).is_some_and(|r| {
        r.available
            .strip_prefix("0.")
            .and_then(|rest| rest.strip_suffix(".0"))
            .and_then(|v| v.parse::<u32>().ok())
            .is_some_and(|v| v > n)
    })
}

fn provider(instance: &str, behind: bool, status: &str) -> Json {
    json!({
        "instanceId": instance,
        "driver": "codex",
        "enabled": true,
        "installed": true,
        "versionAdvisory": {
            "status": if behind { "behind_latest" } else { "current" },
            "canUpdate": true,
            "currentVersion": "0.50.0",
            "latestVersion": "0.51.0",
        },
        "updateState": {"status": status},
    })
}

const SESSION_REASON: &str = "Updating a server needs a session that can manage this machine and use its terminal (access:write).";
const LINK_REASON: &str = "Updating a server needs a session that can manage this machine and use its terminal (terminal:operate).";

/// What a link's session read comes back with.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Read {
    Allowed,
    Blocked,
    /// Could not be read: let through for the MC to refuse.
    Failed,
}

/// The link session reads of the second machine: the answer held, the
/// read in flight for it, and the reads that were forgotten and may still
/// answer.
#[derive(Clone, Debug, Default)]
struct Reading {
    held: Option<Read>,
    open: bool,
    stale: u32,
}

impl Reading {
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
}

#[derive(Clone, Debug)]
enum Action {
    /// This phone's own session may or may not update servers.
    SessionReason(bool),
    /// The oldest unanswered link read of the second machine comes back.
    LinkAnswer(Read),
    /// The second machine goes offline or comes back.
    LinkOnline(bool),
    Session(u8),
    Release(String, bool),
    Answer(String, bool),
    ComeBack(String),
    GiveUp(String),
    ProviderEnd(String, bool),
    Disconnect,
    Reconnect,
    NewApp,
}

fn env() -> impl Strategy<Value = String> {
    prop_oneof![Just("env-a".to_string()), Just("env-b".to_string())]
}

fn read() -> impl Strategy<Value = Read> {
    prop_oneof![
        2 => Just(Read::Allowed),
        2 => Just(Read::Blocked),
        1 => Just(Read::Failed),
    ]
}

fn action() -> impl Strategy<Value = Action> {
    prop_oneof![
        any::<bool>().prop_map(Action::SessionReason),
        read().prop_map(Action::LinkAnswer),
        any::<bool>().prop_map(Action::LinkOnline),
        (0u8..5).prop_map(Action::Session),
        (env(), any::<bool>()).prop_map(|(id, newer)| Action::Release(id, newer)),
        (env(), any::<bool>()).prop_map(|(id, ok)| Action::Answer(id, ok)),
        env().prop_map(Action::ComeBack),
        env().prop_map(Action::GiveUp),
        (env(), any::<bool>()).prop_map(|(id, ok)| Action::ProviderEnd(id, ok)),
        Just(Action::Disconnect),
        Just(Action::Reconnect),
        Just(Action::NewApp),
    ]
}

proptest! {
    #[test]
    fn the_published_state_agrees_with_the_machines(
        actions in prop::collection::vec(action(), 0..30),
    ) {
        let mut core = Core::default();
        let mut ready = true;
        let mut online_b = true;
        let mut link = Reading::default();
        let mut session_blocked = false;
        // The link reads asked for and not answered yet, oldest first.
        let mut asked: Vec<u64> = Vec::new();
        let mut app = 1u32;
        let mut versions = [0u32, 0];
        let behind = [true, true];
        // The model's own record, kept beside the core's: who waits
        // to come back, who was given up on, and how updates ended.
        let mut waiting: std::collections::HashMap<String, u32> = Default::default();
        let mut gave_up: std::collections::HashMap<String, u32> = Default::default();
        let mut outcomes: std::collections::HashMap<String, bool> = Default::default();
        for action in actions {
            match action {
                Action::SessionReason(blocked) => {
                    session_blocked = blocked;
                    core.server_update_blocked = if blocked { SESSION_REASON.into() } else { String::new() };
                }
                Action::LinkAnswer(read) => {
                    if !asked.is_empty() {
                        let number = asked.remove(0);
                        let reason = match read {
                            Read::Blocked => LINK_REASON.to_string(),
                            _ => String::new(),
                        };
                        core.finish_link_read("env-b", number, reason);
                        link.answer(read);
                    }
                }
                Action::LinkOnline(online) => {
                    if !online {
                        link.forget();
                    }
                    online_b = online;
                }
                Action::Session(word) => {
                    core.session = match word {
                        0 => Session::Unknown,
                        1 => Session::Reading,
                        2 => Session::May,
                        3 => Session::MayNot,
                        _ => Session::Failed,
                    };
                }
                Action::Release(id, newer) => {
                    core.releases.insert(id, Release {
                        checking: false,
                        text: String::new(),
                        available: if newer { format!("0.{}.0", app + 2) } else { String::new() },
                    });
                }
                Action::Answer(id, ok) => {
                    // An update starts and the MC answers it.
                    let index = usize::from(id != "env-a");
                    let left = format!("0.{}.0", versions[index]);
                    if ok {
                        // As the controller does when the MC answers: a new
                        // wait replaces an earlier give-up.
                        core.gave_up_on.remove(&id);
                        core.reconnecting.insert(id.clone(), left);
                        waiting.insert(id.clone(), versions[index]);
                        gave_up.remove(&id);
                    } else {
                        core.outcomes.insert(id.clone(), Outcome { ok: false, text: "failed".into() });
                        outcomes.insert(id, false);
                    }
                }
                Action::ComeBack(id) => {
                    let index = usize::from(id != "env-a");
                    versions[index] = app;
                }
                Action::GiveUp(id) => {
                    if let Some(left) = core.reconnecting.remove(&id) {
                        core.outcomes.insert(id.clone(), Outcome { ok: false, text: "gave up".into() });
                        core.gave_up_on.insert(id.clone(), left);
                    }
                    if let Some(left) = waiting.remove(&id) {
                        outcomes.insert(id.clone(), false);
                        gave_up.insert(id, left);
                    }
                }
                Action::ProviderEnd(id, ok) => {
                    let key = format!("{id}\ncodex");
                    core.provider_updates.remove(&key);
                    core.provider_outcomes.insert(key, Outcome { ok, text: if ok { "Updated".into() } else { "Failed: x".into() } });
                }
                Action::Disconnect => {
                    // Another connection may be another session.
                    ready = false;
                    core.forget_session();
                    session_blocked = false;
                    link.forget();
                }
                Action::Reconnect => {
                    ready = true;
                    core.forget_session();
                    session_blocked = false;
                    link.forget();
                }
                Action::NewApp => app += 1,
            }
            let app_version = format!("0.{app}.0");
            let mut machines = vec![
                machine("env-a", &format!("0.{}.0", versions[0]), caps("hot-upgrade", false)),
                machine("env-b", &format!("0.{}.0", versions[1]), caps("desktop-managed", true)),
            ];
            machines[1].online = online_b;
            // The model's settle, in its own words: a machine back
            // on another version settles the wait for it.
            for id in ["env-a", "env-b"] {
                // Only a machine that is online settles: it must be back.
                if id == "env-b" && !online_b {
                    continue;
                }
                let version = versions[usize::from(id != "env-a")];
                if waiting.get(id).is_some_and(|left| *left != version) {
                    waiting.remove(id);
                    outcomes.insert(id.into(), true);
                } else if gave_up.get(id).is_some_and(|left| *left != version) {
                    gave_up.remove(id);
                    outcomes.insert(id.into(), true);
                }
            }
            let settled = core.settle(&machines);
            for id in settled {
                core.reconnecting.remove(&id);
            }
            // What the controller does when the machines change: forget
            // what an offline machine said, then read each link not read.
            core.settle_links(&machines);
            if ready {
                for machine in &machines {
                    if let Some(number) = core.begin_link_read(machine, &app_version) {
                        prop_assert_eq!(machine.environment_id.as_str(), "env-b");
                        // Only a machine the desktop would read: online,
                        // on the desktop path, and behind the app or a
                        // newer release.
                        let release = released_past(&core, "env-b", versions[1]);
                        prop_assert!(machine.online);
                        prop_assert!(
                            versions[1] < app || release,
                            "read a machine that is not behind"
                        );
                        asked.push(number);
                    }
                }
                let release_b = released_past(&core, "env-b", versions[1]);
                let behind_b = versions[1] < app || release_b;
                if online_b && behind_b && link.held.is_none() && !link.open {
                    link.open = true;
                }
            }
            // Reads that were forgotten still answer, into the void.
            prop_assert_eq!(asked.len(), link.unanswered());
            let local = vec![provider("codex", behind[0], "")];
            core.providers.insert("env-b".into(), vec![provider("codex", behind[1], "")]);
            let state = core.state(&machines, &app_version, ready, &local);
            // The updatable count is the machines updateAll reaches,
            // counted from the model: may operate, online, a target
            // (a newer cached release, else a newer app), and no
            // update already running or waiting to come back.
            let may = ready && core.session == Session::May;
            let expected_updatable = machines.iter().filter(|machine| {
                let index = usize::from(machine.environment_id != "env-a");
                let released = core.releases.get(&machine.environment_id).is_some_and(|r| {
                    r.available
                        .strip_prefix("0.")
                        .and_then(|rest| rest.strip_suffix(".0"))
                        .and_then(|n| n.parse::<u32>().ok())
                        .is_some_and(|n| n > versions[index])
                });
                // Why a server update cannot start for want of a scope: the
                // session's own reason, else the machine's link's.
                let scope = if session_blocked {
                    SESSION_REASON
                } else if !machine.local && link.held == Some(Read::Blocked) {
                    LINK_REASON
                } else {
                    ""
                };
                let shown = state["machines"][index]["serverUpdateBlocked"].as_str().unwrap_or("?");
                assert_eq!(shown, scope, "scope reason for {}", machine.environment_id);
                may && machine.online && scope.is_empty()
                    && (released || app > versions[index])
                    && !waiting.contains_key(&machine.environment_id)
            }).count();
            prop_assert_eq!(state["updatable"].as_u64(), Some(expected_updatable as u64));
            // Outcomes are the model's, machine by machine.
            for shown in state["machines"].as_array().unwrap() {
                let id = shown["environmentId"].as_str().unwrap();
                prop_assert_eq!(
                    shown["outcome"].get("ok").and_then(|v| v.as_bool()),
                    outcomes.get(id).copied(),
                    "outcome for {}", id
                );
            }
            // Codex is behind on both machines: one group of two
            // exactly when updates may start on both, which an offline
            // machine does not allow.
            let groups = state["groups"].as_array().unwrap();
            if may && online_b {
                prop_assert_eq!(groups.len(), 1);
                prop_assert_eq!(groups[0]["driver"].as_str(), Some("codex"));
                prop_assert_eq!(groups[0]["count"].as_u64(), Some(2));
            } else {
                prop_assert!(groups.is_empty());
            }
            for (index, shown) in state["machines"].as_array().unwrap().iter().enumerate() {
                let machine = &machines[index];
                // Nothing starts where it is blocked, and a target
                // only names a newer version or the release found.
                if !shown["blocked"].as_str().unwrap_or_default().is_empty() {
                    for provider in shown["providers"].as_array().unwrap() {
                        prop_assert_eq!(provider["canUpdate"].as_bool(), Some(false));
                    }
                }
                let target = shown["target"].as_str().unwrap_or_default();
                if !target.is_empty() {
                    let release = core.releases.get(&machine.environment_id);
                    prop_assert!(
                        release.is_some_and(|r| r.available == target)
                            || target == app_version,
                        "target {target} from nowhere"
                    );
                    let command = format!("npx hal-c2@{target}");
                    prop_assert_eq!(shown["command"].as_str(), Some(command.as_str()));
                } else {
                    prop_assert_eq!(shown["command"].as_str(), Some(""));
                }
                for provider in shown["providers"].as_array().unwrap() {
                    if provider["canUpdate"].as_bool() == Some(true) {
                        let held = if machine.local {
                            &local[0]
                        } else {
                            &core.providers["env-b"][0]
                        };
                        prop_assert!(can_update_provider(held.as_object().unwrap()));
                    }
                }
            }
            // A group only counts a provider behind on several machines.
            for group in state["groups"].as_array().unwrap() {
                prop_assert!(group["count"].as_u64().unwrap_or(0) > 1);
            }
        }
    }
}

#[test]
fn server_update_scope_block_gates_server_updates_without_blocking_providers() {
    let mut core = Core::default();
    core.session = Session::May;
    core.server_update_blocked =
        "Updating a server needs a session that can manage this machine and use its terminal (access:write)."
            .into();
    let machines = vec![
        machine("env-a", "0.1.0", caps("boot-service", false)),
        machine("env-b", "0.1.0", caps("desktop-managed", true)),
    ];
    let local = vec![provider("codex", true, "")];
    core.providers
        .insert("env-b".into(), vec![provider("codex", true, "")]);
    let state = core.state(&machines, "0.2.0", true, &local);
    // Server updates are gated off, so updatable is 0 and begin_confirm does nothing.
    assert_eq!(state["updatable"].as_u64(), Some(0));
    assert!(core.updatable(&machines, "0.2.0", true).is_empty());
    assert!(
        core.start_updates(&machines, &["env-a".into(), "env-b".into()], "0.2.0", true)
            .is_empty()
    );
    assert!(core.confirming.is_empty());
    // Each machine reports serverUpdateBlocked while leaving `blocked` empty and providers updatable.
    for shown in state["machines"].as_array().unwrap() {
        assert_eq!(shown["blocked"].as_str(), Some(""));
        assert!(
            shown["serverUpdateBlocked"]
                .as_str()
                .is_some_and(|reason| reason.contains("access:write"))
        );
        for prov in shown["providers"].as_array().unwrap() {
            assert_eq!(prov["canUpdate"].as_bool(), Some(true));
        }
    }
    assert_eq!(state["groups"].as_array().unwrap().len(), 1);
    // Reconnecting / starting a new session read clears the old reason.
    core.forget_session();
    assert!(core.server_update_blocked.is_empty());
}

#[test]
fn a_remote_machine_over_an_under_scoped_link_cannot_be_updated() {
    let mut core = Core::default();
    core.session = Session::May;
    let machines = vec![
        machine("env-a", "0.1.0", caps("boot-service", false)),
        machine("env-b", "0.1.0", caps("desktop-managed", true)),
    ];
    let local = vec![provider("codex", true, "")];
    core.providers
        .insert("env-b".into(), vec![provider("codex", true, "")]);
    // The phone's own MC serves the first machine, so only the second is read.
    assert!(core.begin_link_read(&machines[0], "0.2.0").is_none());
    let read = core.begin_link_read(&machines[1], "0.2.0").expect("a read");
    assert!(
        core.begin_link_read(&machines[1], "0.2.0").is_none(),
        "once at a time"
    );
    assert!(core.finish_link_read("env-b", read, LINK_REASON.into()));
    let state = core.state(&machines, "0.2.0", true, &local);
    let shown = state["machines"].as_array().unwrap();
    assert_eq!(shown[0]["serverUpdateBlocked"].as_str(), Some(""));
    assert_eq!(shown[1]["serverUpdateBlocked"].as_str(), Some(LINK_REASON));
    // Only the machine its own session may update is reached.
    let reached = core.updatable(&machines, "0.2.0", true);
    assert_eq!(reached.len(), 1);
    assert_eq!(reached[0].environment_id, "env-a");
    assert!(
        core.start_updates(&machines, &["env-b".into()], "0.2.0", true)
            .is_empty()
    );
    // The phone's own session comes first.
    core.server_update_blocked = SESSION_REASON.into();
    let state = core.state(&machines, "0.2.0", true, &local);
    assert_eq!(
        state["machines"][1]["serverUpdateBlocked"].as_str(),
        Some(SESSION_REASON)
    );
    core.server_update_blocked.clear();
    // A new connection forgets what was read, and a read of the old one
    // answers into the void.
    let late = core.begin_link_read(
        &{
            let mut offline = machines[1].clone();
            offline.online = false;
            offline
        },
        "0.2.0",
    );
    assert!(late.is_none(), "an offline machine is read when it is back");
    core.forget_session();
    assert!(core.link_server_update_blocked.is_empty());
    let read = core.begin_link_read(&machines[1], "0.2.0").expect("a read");
    core.forget_session();
    assert!(!core.finish_link_read("env-b", read, LINK_REASON.into()));
    // A machine that goes offline is read again when it is back.
    let read = core.begin_link_read(&machines[1], "0.2.0").expect("a read");
    assert!(core.finish_link_read("env-b", read, LINK_REASON.into()));
    let mut gone = machines.clone();
    gone[1].online = false;
    core.settle_links(&gone);
    assert!(core.link_server_update_blocked.is_empty());
    assert!(core.begin_link_read(&machines[1], "0.2.0").is_some());
}

#[test]
fn only_a_machine_that_is_behind_has_its_link_read() {
    let mut core = Core::default();
    let up_to_date = machine("env-b", "0.2.0", caps("desktop-managed", true));
    assert!(
        core.begin_link_read(&up_to_date, "0.2.0").is_none(),
        "an up-to-date machine is never read"
    );
    // Once the app moves past it, it is read.
    assert!(core.begin_link_read(&up_to_date, "0.3.0").is_some());

    // A newer release makes a machine behind too.
    let mut core = Core::default();
    assert!(core.begin_link_read(&up_to_date, "0.2.0").is_none());
    core.releases.insert(
        "env-b".into(),
        Release {
            checking: false,
            text: String::new(),
            available: "0.3.0".into(),
        },
    );
    assert!(core.begin_link_read(&up_to_date, "0.2.0").is_some());

    // A machine behind on the command path is not read.
    let mut core = Core::default();
    let command = machine("env-b", "0.1.0", caps("", false));
    assert!(core.begin_link_read(&command, "0.2.0").is_none());
}
