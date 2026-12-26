//! mobile-qt's McPluginConsentRegression and McPluginFollowProp, on the hub.
//!
//! Enabling asks first, saying what the plugin wants and where its code
//! runs. A member of the cluster the MC refuses as unknown is asked again
//! when the cluster has news of it; its section is there while it is online
//! and known, whoever follows the listing hears of each listing and each
//! section dropped, a file the MC would not give is asked for again only when
//! its machine connects anew or the plugin is restarted there, and one it
//! gave before is not shown once a new connection does not give it.

use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::mc_plugin::{on_listed, plugin_entry};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const FILE: &str = "plugins.file";

fn hub(test: &str) -> Hub {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("hub-mc-plugin-parity")
        .join(test);
    let _ = std::fs::remove_dir_all(&dir);
    let hub = Hub::with(Launch {
        mc_origin: Some("http://127.0.0.1:1".into()),
        cache_dir: Some(dir),
        ..Launch::default()
    });
    cluster(&hub, true);
    hub
}

/// `env-1` ("Laptop") and `env-2` ("Server"); the second online or not.
fn cluster(hub: &Hub, server_online: bool) {
    let mc = |name: &str, environment: &str, label: &str, online: bool| {
        json!({"mc": name, "online": online, "epoch": "e", "rev": 1,
            "environment": {"environmentId": environment, "label": label}})
    };
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [mc("a", "env-1", "Laptop", true), mc("b", "env-2", "Server", server_online)], "rows": []}),
    );
}

fn count(hub: &Hub, method: &str) -> usize {
    hub.mc.methods().iter().filter(|m| *m == method).count()
}

// -- McPluginConsentRegression ----------------------------------------------

#[test]
fn enabling_a_plugin_with_sandboxed_nodes_says_where_they_run_with_or_without_permissions() {
    let sandboxed =
        "Its nodes run in a sandbox on Laptop, with no network, home folder or environment.";
    let rows = [
        (json!([]), json!([]), sandboxed.to_owned()),
        (
            json!([{"id": "threads.read", "label": "Read threads", "reason": "to list them"}]),
            json!(["threads.read"]),
            format!("It asks to:\n• Read threads: to list them\n{sandboxed}"),
        ),
    ];
    for (at, (permissions, accepted, description)) in rows.into_iter().enumerate() {
        let hub = hub(&format!("consent-{at}"));
        hub.mc.frame(
            &hub.engine,
            "plugins",
            "env-1",
            json!({"t": "plugins", "plugins": [{
                "id": "budget", "name": "Budget", "status": "stopped", "revision": "1",
                "runsCode": false, "sandboxed": true, "permissions": permissions,
            }]}),
        );
        hub.dispatch(
            "mcPlugins.enable",
            json!({"environment": "env-1", "id": "budget"}),
        );
        let question = hub.published("confirmation");
        assert_eq!(question["title"], "Enable \"Budget\"?");
        assert_eq!(question["description"], description);
        assert_eq!(count(&hub, "plugins.enable"), 0);

        // Only a yes enables it, with what it was shown to ask for.
        hub.dispatch(
            "confirmation.answer",
            json!({"requestId": question["requestId"], "accepted": true}),
        );
        assert_eq!(count(&hub, "plugins.enable"), 1);
        let (_, _, input) = hub
            .mc
            .calls
            .borrow()
            .iter()
            .find(|c| c.1 == "plugins.enable")
            .cloned()
            .unwrap();
        assert_eq!(
            input,
            json!({"id": "budget", "acceptPermissions": accepted})
        );
    }
}

// -- McPluginFollowProp ------------------------------------------------------

const ENVS: [&str; 2] = ["env-1", "env-2"];

fn planner(flash: i64) -> Json {
    json!({
        "id": "planner", "name": "Planner", "status": "running", "revision": "r1",
        "settings": {"flash": flash},
        "contributes": {"slots": [{"slot": "window.overlays", "qml": "ui/Overlay.qml"}]},
    })
}

struct Sut {
    hub: Hub,
    /// Subscriptions already answered, by id.
    answered: RefCell<Vec<u64>>,
    /// Files already answered, by index in the calls.
    served: RefCell<Vec<usize>>,
    known: Cell<bool>,
    flash: Cell<i64>,
    serving: Cell<bool>,
    /// Every listing heard, in order: the environment, and whether it was a
    /// listing (false: the section dropped).
    heard: Rc<RefCell<Vec<(String, bool)>>>,
}

impl Sut {
    fn new(case: u64, serving: bool) -> Sut {
        let hub = hub(&format!("follow-{case}"));
        let heard = Rc::new(RefCell::new(Vec::new()));
        let sink = heard.clone();
        on_listed(&hub.engine, move |_, environment, plugins| {
            sink.borrow_mut()
                .push((environment.to_owned(), plugins.is_some()));
        });
        let sut = Sut {
            hub,
            answered: RefCell::default(),
            served: RefCell::default(),
            known: Cell::new(true),
            flash: Cell::new(0),
            serving: Cell::new(serving),
            heard,
        };
        sut.settle();
        sut
    }

    /// Answers what the shell asked since: each `plugins` shape with the
    /// listing (or the MC's refusal of an environment it does not know),
    /// each file with the plugin's part or why not, until nothing is left.
    fn settle(&self) {
        loop {
            let mut moved = false;
            for (id, shape) in self.hub.mc.subscriptions() {
                if shape["type"] != "plugins" || self.answered.borrow().contains(&id.0) {
                    continue;
                }
                self.answered.borrow_mut().push(id.0);
                moved = true;
                let frame = if shape["environment"] == "env-2" && !self.known.get() {
                    json!({"t": "error", "reason": "unknown environment"})
                } else {
                    json!({"t": "plugins", "plugins": [planner(self.flash.get())]})
                };
                self.hub.mc.frame_to(&self.hub.engine, id, frame);
            }
            let calls = self.hub.mc.calls.borrow().len();
            for index in 0..calls {
                let wanted = self.hub.mc.calls.borrow()[index].1 == FILE;
                if !wanted || self.served.borrow().contains(&index) {
                    continue;
                }
                self.served.borrow_mut().push(index);
                moved = true;
                let answer = if self.serving.get() {
                    Ok(json!({"revision": "r1", "encoding": "utf8", "content": "Item {}\n"}))
                } else {
                    Err(McError::new("no files"))
                };
                self.hub.mc.reply(&self.hub.engine, index, answer);
            }
            if !moved {
                return;
            }
        }
    }

    fn state(&self) -> Json {
        self.hub.published("mcPlugins")
    }

    /// How many times the shell asked `environment` for a plugin file.
    fn files_asked(&self, environment: &str) -> usize {
        self.hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|(env, method, _)| env == environment && method == FILE)
            .count()
    }

    fn listed(&self, environment: &str) -> bool {
        self.state()["environments"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|entry| {
                entry["id"] == environment
                    && entry["plugins"].as_array().is_some_and(|p| !p.is_empty())
            })
    }

    fn flash_on(&self, environment: &str) -> i64 {
        plugin_entry(&self.hub.engine, environment, "planner")
            .and_then(|entry| entry["settings"]["flash"].as_i64())
            .unwrap_or(-1)
    }

    fn part_ready(&self, environment: &str) -> bool {
        self.state()["slots"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|part| part["environment"] == environment && part["pluginId"] == "planner")
    }

    fn files_error_empty(&self, environment: &str) -> bool {
        self.state()["environments"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|entry| entry["id"] == environment)
            .filter_map(|entry| entry["plugins"].as_array()?.first().cloned())
            .all(|plugin| plugin["filesError"].as_str().unwrap_or_default().is_empty())
    }
}

#[derive(Clone, Copy, Debug)]
enum Move {
    /// The MC no longer knows the member, as after it restarts.
    Forget,
    /// The cluster learns the member and announces it.
    Learn,
    /// The member is announced again, known or not.
    Announce,
    Leave,
    Return,
    /// A plugin's setting changes on the MC; it lists it again.
    Change,
    /// The MC stops or starts giving the plugin's file.
    Serve(bool),
    /// The user restarts the plugin in an environment.
    Restart(bool),
}

fn moves() -> impl Strategy<Value = Move> {
    prop_oneof![
        Just(Move::Forget),
        Just(Move::Learn),
        Just(Move::Announce),
        Just(Move::Leave),
        Just(Move::Return),
        Just(Move::Change),
        any::<bool>().prop_map(Move::Serve),
        any::<bool>().prop_map(Move::Restart),
    ]
}

struct Model {
    online: bool,
    known: bool,
    listed: bool,
    flash: i64,
    serving: bool,
    kept_local: bool,
    kept_peer: bool,
}

impl Model {
    /// Listed anew, a section asks for its file, whatever it had before.
    fn relist(&mut self, listed: bool) {
        if listed && !self.listed {
            self.kept_peer = self.serving;
        }
        self.listed = listed;
    }

    /// The cluster is told whole, so every machine in it is on a new
    /// connection and asked for its file again.
    fn connect(&mut self) {
        self.kept_local = self.serving;
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(24))]

    #[test]
    fn a_members_section_is_there_while_it_is_online_and_known_since_its_last_announcement(
        serving in any::<bool>(),
        steps in proptest::collection::vec(moves(), 1..24),
    ) {
        thread_local!(static CASES: Cell<u64> = const { Cell::new(0) });
        let case = CASES.with(|c| { c.set(c.get() + 1); c.get() });
        let sut = Sut::new(case, serving);
        let mut model = Model {
            online: true,
            known: true,
            listed: true,
            flash: 0,
            serving,
            kept_local: serving,
            kept_peer: serving,
        };
        prop_assert!(sut.listed("env-1") && sut.listed("env-2"));
        for step in steps {
            let before = sut.heard.borrow().len();
            // The environment a listing (true) or a drop (false) must be
            // heard from.
            let mut from: Option<(&str, bool)> = None;
            let files_before = sut.files_asked("env-1");
            match step {
                Move::Forget => {
                    if !model.known { continue; }
                    model.known = false;
                    sut.known.set(false);
                }
                Move::Learn => {
                    if model.known { continue; }
                    model.known = true;
                    let was = model.listed;
                    model.relist(model.online);
                    if model.listed && !was { from = Some(("env-2", true)); }
                    sut.known.set(true);
                    announce(&sut);
                }
                Move::Announce => {
                    let was = model.listed;
                    model.relist(model.listed || (model.known && model.online));
                    if model.listed && !was { from = Some(("env-2", true)); }
                    announce(&sut);
                }
                Move::Leave => {
                    if !model.online { continue; }
                    if model.listed { from = Some(("env-2", false)); }
                    model.online = false;
                    model.connect();
                    model.listed = false;
                    cluster(&sut.hub, false);
                }
                Move::Return => {
                    if model.online { continue; }
                    model.online = true;
                    model.connect();
                    model.relist(model.known);
                    if model.listed { from = Some(("env-2", true)); }
                    cluster(&sut.hub, true);
                }
                Move::Change => {
                    model.flash += 1;
                    sut.flash.set(model.flash);
                    from = Some(("env-1", true));
                    sut.hub.mc.frame(
                        &sut.hub.engine,
                        "plugins",
                        "env-1",
                        json!({"t": "plugins", "plugins": [planner(model.flash)]}),
                    );
                }
                Move::Serve(serving) => {
                    model.serving = serving;
                    sut.serving.set(serving);
                }
                Move::Restart(peer) => {
                    if peer && !model.listed { continue; }
                    let kept = if peer { &mut model.kept_peer } else { &mut model.kept_local };
                    *kept = *kept || model.serving;
                    sut.hub.dispatch(
                        "mcPlugins.restart",
                        json!({"environment": ENVS[usize::from(peer)], "id": "planner"}),
                    );
                }
            }
            sut.settle();
            prop_assert!(sut.listed("env-1"), "after {:?}", step);
            prop_assert_eq!(sut.listed("env-2"), model.listed, "after {:?}", step);
            prop_assert_eq!(sut.flash_on("env-1"), model.flash, "after {:?}", step);
            prop_assert_eq!(sut.part_ready("env-1"), model.kept_local, "after {:?}", step);
            prop_assert_eq!(sut.files_error_empty("env-1"), model.kept_local, "after {:?}", step);
            prop_assert_eq!(sut.part_ready("env-2"), model.listed && model.kept_peer, "after {:?}", step);
            prop_assert_eq!(
                sut.files_error_empty("env-2"),
                !model.listed || model.kept_peer,
                "after {:?}", step
            );
            // A setting changing lists the plugin again without asking
            // again for a file it was refused: only a restart, or a section
            // dropped and listed again, does.
            if matches!(step, Move::Change) {
                prop_assert_eq!(sut.files_asked("env-1"), files_before, "after {:?}", step);
            }
            if let Some((from, listing)) = from {
                let heard = sut.heard.borrow();
                prop_assert!(
                    heard[before..]
                        .iter()
                        .any(|(environment, listed)| environment == from && *listed == listing),
                    "{from} was not heard {} after {:?}: {:?}",
                    if listing { "listed" } else { "dropped" }, step, &heard[before..]
                );
            }
        }
    }
}

/// The cluster announces the member again (news of it).
fn announce(sut: &Sut) {
    sut.hub.mc.frame(
        &sut.hub.engine,
        "shell",
        "",
        json!({"t": "shell.environment", "mc": "b",
            "environment": {"environmentId": "env-2", "label": "Server"}}),
    );
}
