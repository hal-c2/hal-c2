//! `workspace`'s trust: a project action runs only in a project the user
//! trusts. Three threads: one in a project marked untrusted, one in a project
//! recorded before trust existed (no flag, so trusted), one naming a project
//! the shell does not list. Another client marks either project trusted or
//! untrusted; the user goes between the threads, runs an action, and accepts
//! or declines the question it asks; the MC accepts or refuses the update that
//! trusts the project. The port of mobile-qt's
//! tests/prop/tst_WorkspaceTrustProp.cpp.
//!
//! The model is each project's trust and the question showing. What the
//! workspace publishes as `projectTrusted` is the open thread's project's
//! trust, and an unknown project is never trusted. An action in an untrusted
//! project opens no terminal and asks to trust it (the newest question
//! replaces the one showing); in an unknown project it asks nothing and says
//! the project is not loaded. Accepting asks the MC to trust the project the
//! question was about, whichever thread is open by then; declining asks
//! nothing; a refused update leaves the project as it was and says so.

use hal_c2_shell::Launch;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{failure, toasts};

const AT: &str = "2026-12-01T09:00:00Z";
const NOT_LOADED: &str = "This project is not loaded yet.";
const FAILED: &str = "Failed to trust project";

/// Thread i is in project i: p1, p2, and p9 the shell does not list.
const PROJECTS: [&str; 3] = ["p1", "p2", "p9"];
const THREADS: [&str; 3] = ["t1", "t2", "t9"];

#[derive(Clone, Debug)]
enum Op {
    Go(usize),
    /// Another client marks a project trusted or untrusted.
    Mark(usize, bool),
    Run,
    Answer(bool),
    /// Whether the MC refuses the next updates.
    Refuse(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0usize..3).prop_map(Op::Go),
        1 => ((0usize..2), any::<bool>()).prop_map(|(which, trusted)| Op::Mark(which, trusted)),
        2 => Just(Op::Run),
        1 => any::<bool>().prop_map(Op::Answer),
        1 => any::<bool>().prop_map(Op::Refuse),
    ]
}

struct Model {
    /// p1's and p2's trust.
    trusted: [bool; 2],
    /// The open thread: none yet.
    route: Option<usize>,
    /// The project the question showing is about.
    asking: Option<usize>,
    refusing: bool,
    updates: usize,
}

impl Model {
    fn trusted_at(&self, which: usize) -> bool {
        which < 2 && self.trusted[which]
    }
}

struct World {
    hub: Hub,
    model: Model,
    /// The trust each listed project has in the MC, `None` before the flag.
    flags: [Option<bool>; 2],
    rev: u64,
}

fn script() -> Json {
    json!({"id": "test", "name": "Test", "command": "npm test",
        "icon": "test", "runOnWorktreeCreate": false})
}

impl World {
    fn new() -> World {
        let hub = Hub::with(Launch {
            mc_origin: Some("http://127.0.0.1:1".into()),
            ..Launch::default()
        });
        hub.mc.set_ready(&hub.engine, true);
        let mut world = World {
            hub,
            model: Model {
                trusted: [false, true],
                route: None,
                asking: None,
                refusing: false,
                updates: 0,
            },
            flags: [Some(false), None],
            rev: 1,
        };
        world.snapshot();
        // The environment's own actions reach every project, listed or not.
        let settings = json!({"defaultProjectScripts": [script()]});
        world.hub.mc.frame(
            &world.hub.engine,
            "config",
            "env-1",
            json!({"t": "config", "config": {"settings": settings}}),
        );
        world.read_settings(&settings);
        world
    }

    fn read_settings(&self, settings: &Json) {
        while let Some(index) = self.hub.mc.pending_on("env-1", "hal-c2.readSettings") {
            self.hub.mc.reply(
                &self.hub.engine,
                index,
                Ok(json!({"settings": settings, "version": 1})),
            );
        }
    }

    /// The MC's projects and threads, with each project's trust as marked.
    fn snapshot(&mut self) {
        self.rev += 1;
        let mut rows = Vec::new();
        for which in 0..2 {
            let mut row = json!({"id": PROJECTS[which], "title": PROJECTS[which],
                "workspaceRoot": format!("/work/{}", PROJECTS[which]),
                "createdAt": AT, "updatedAt": AT, "scripts": [script()]});
            if let Some(flag) = self.flags[which] {
                row["trusted"] = json!(flag);
            }
            rows.push(json!(["a", PROJECTS[which], "project", row]));
        }
        for which in 0..3 {
            rows.push(json!(["a", THREADS[which], "thread", {
                "id": THREADS[which], "title": THREADS[which], "projectId": PROJECTS[which],
                "createdAt": AT, "updatedAt": AT}]));
        }
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": self.rev,
                "environment": {"environmentId": "env-1", "label": "env-1"}}],
                "rows": rows}),
        );
    }

    fn key_of(which: usize) -> String {
        format!("env-1:{}", THREADS[which])
    }

    fn calls(&self, method: &str) -> usize {
        self.hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|(_, m, _)| m == method)
            .count()
    }

    fn question(&self) -> Json {
        self.hub.published("confirmation")
    }

    fn asking(&self) -> bool {
        !self.question()["requestId"].is_null()
    }

    /// The newest toast: its id and title.
    fn newest_toast(&self) -> (String, String) {
        let items = self.hub.published("toasts")["items"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        items
            .first()
            .map(|first| {
                (
                    first["id"].to_string(),
                    first["title"].as_str().unwrap_or_default().to_owned(),
                )
            })
            .unwrap_or_default()
    }

    /// The workspace shows the open thread's trust, and the MC was asked as
    /// often as the model says.
    fn shows(&self) -> Result<(), TestCaseError> {
        self.hub.advance(0);
        if let Some(route) = self.model.route {
            let shown = self.hub.published("workspace");
            let key = World::key_of(route);
            prop_assert_eq!(shown["threadKey"].as_str(), Some(key.as_str()));
            prop_assert_eq!(
                shown["projectTrusted"].as_bool(),
                Some(self.model.trusted_at(route))
            );
        }
        prop_assert_eq!(self.calls("projects.mutate"), self.model.updates);
        prop_assert_eq!(self.asking(), self.model.asking.is_some());
        Ok(())
    }

    fn step(&mut self, op: &Op) -> Result<(), TestCaseError> {
        match op {
            Op::Go(which) => {
                self.model.route = Some(*which);
                self.hub
                    .dispatch("thread.open", json!({"key": World::key_of(*which)}));
                self.read_settings(&json!({"defaultProjectScripts": [script()]}));
            }
            Op::Mark(which, trusted) => {
                self.model.trusted[*which] = *trusted;
                self.flags[*which] = Some(*trusted);
                self.snapshot();
            }
            Op::Run => {
                let Some(route) = self.model.route else {
                    return Ok(());
                };
                let trusted = self.model.trusted_at(route);
                if route < 2 && !trusted {
                    self.model.asking = Some(route);
                }
                let terminals = self.calls("terminal.open");
                let before = self.question()["requestId"].clone();
                let toast_before = self.newest_toast().0;
                self.hub
                    .dispatch("workspace.runScript", json!({"scriptId": "test"}));
                self.shows()?;
                let after = self.question()["requestId"].clone();
                if trusted {
                    prop_assert_eq!(&after, &before);
                    return Ok(());
                }
                prop_assert_eq!(self.calls("terminal.open"), terminals);
                if route == 2 {
                    prop_assert_eq!(&after, &before);
                    let (id, title) = self.newest_toast();
                    prop_assert_ne!(id, toast_before);
                    prop_assert_eq!(title, NOT_LOADED);
                } else {
                    prop_assert_ne!(&after, &before);
                    let question = self.question();
                    let want = format!("Trust {}?", PROJECTS[route]);
                    prop_assert_eq!(question["title"].as_str(), Some(want.as_str()));
                }
                return Ok(());
            }
            Op::Answer(accepted) => {
                let Some(asking) = self.model.asking else {
                    return Ok(());
                };
                let refused = self.model.refusing;
                if *accepted {
                    self.model.updates += 1;
                    if !refused {
                        self.model.trusted[asking] = true;
                    }
                }
                self.model.asking = None;
                let toast_before = self.newest_toast().0;
                let request = self.question()["requestId"].clone();
                self.hub.dispatch(
                    "confirmation.answer",
                    json!({"requestId": request, "accepted": accepted}),
                );
                if *accepted {
                    prop_assert_eq!(self.calls("projects.mutate"), self.model.updates);
                    let update = self
                        .hub
                        .mc
                        .calls
                        .borrow()
                        .iter()
                        .rev()
                        .find(|(_, m, _)| m == "projects.mutate")
                        .map(|(_, _, payload)| payload.clone())
                        .unwrap();
                    prop_assert_eq!(update["projectId"].as_str(), Some(PROJECTS[asking]));
                    prop_assert_eq!(update["trusted"].as_bool(), Some(true));
                    // The MC answers the update: it marks the project and
                    // says so, or refuses it.
                    if refused {
                        self.hub.mc.answer(
                            &self.hub.engine,
                            "projects.mutate",
                            Err(failure("disk full")),
                        );
                    } else {
                        self.flags[asking] = Some(true);
                        self.snapshot();
                        self.hub
                            .mc
                            .answer(&self.hub.engine, "projects.mutate", Ok(json!({})));
                    }
                }
                self.shows()?;
                if *accepted && refused {
                    let (id, title) = self.newest_toast();
                    prop_assert_ne!(id, toast_before);
                    prop_assert_eq!(title, FAILED);
                }
                return Ok(());
            }
            Op::Refuse(refusing) => {
                self.model.refusing = *refusing;
                return Ok(());
            }
        }
        self.shows()
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn a_project_action_runs_only_where_the_user_trusts_the_project_however_trust_changes(
        ops in proptest::collection::vec(op(), 1..30),
    ) {
        let mut world = World::new();
        for op in &ops {
            world.step(op)?;
        }
        let _ = toasts(&world.hub);
    }
}
