//! `workspace.rename`: a rename reaches the thread its editor was opened on,
//! and only that one. Three threads, two of the shell's own MC and one of a
//! cluster member; the user opens them, picks Rename in one's menu, snoozes
//! the open one, and enters or gives up the title; the MC answers the snoozes
//! late, when the window moves on to the next thread or to a new one, and
//! another client renames threads meanwhile.
//!
//! The model is each thread's title, the snoozes waiting, and the thread the
//! editor (the phone's dialog, the desktop header's field) was opened on. The
//! editor is played as the bricks do it: it opens when the workspace counts a
//! new rename request, keeps the `threadKey` published with it, and sends
//! that key with the title. A title entered goes to that thread, in its own
//! environment, whichever thread the window shows by then; an empty one or
//! the title the thread already has sends nothing, and a refused one says so.

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::sidebar::Sidebar;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{failure, toasts};

const AT: &str = "2026-12-01T09:00:00Z";
const LATER: &str = "2099-01-01T09:00:00.000Z";
const THREADS: [(&str, &str); 3] = [("env-1", "t1"), ("env-1", "t2"), ("env-c", "t7")];
const TITLES: [&str; 3] = ["Fix login", "Tidy up", "  "];

#[derive(Clone, Debug)]
enum Op {
    Go(usize),
    /// Rename in a thread's menu.
    Begin(usize),
    /// The open thread is snoozed; its answer comes later.
    Snooze,
    /// The MC takes or refuses the oldest snooze waiting.
    Answer(bool),
    /// Another client gives a thread a title.
    Retitle(usize, usize),
    /// The title entered in the open editor, and whether the MC takes it.
    Submit(usize, bool),
    Cancel,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0usize..3).prop_map(Op::Go),
        3 => (0usize..3).prop_map(Op::Begin),
        3 => Just(Op::Snooze),
        3 => any::<bool>().prop_map(Op::Answer),
        1 => (0usize..3, 0usize..2).prop_map(|(which, title)| Op::Retitle(which, title)),
        3 => (0usize..3, any::<bool>()).prop_map(|(title, taken)| Op::Submit(title, taken)),
        1 => Just(Op::Cancel),
    ]
}

fn key_of(which: usize) -> String {
    let (environment, id) = THREADS[which];
    format!("{environment}:{id}")
}

#[derive(Default)]
struct Model {
    titles: [String; 3],
    snoozed: [bool; 3],
    /// The thread shown: none on a new one.
    route: Option<usize>,
    /// Snoozes the MC has not answered, oldest first.
    parking: Vec<usize>,
    /// The thread the open editor renames.
    editing: Option<usize>,
    /// Every rename the MC should have been asked for.
    renames: Vec<(String, String, String)>,
}

struct World {
    hub: Hub,
    model: Model,
    rev: u64,
    /// The editor: the request it answered last, and the thread it is open on.
    answered: i64,
    editor: Option<String>,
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
                titles: THREADS.map(|(_, id)| id.to_owned()),
                ..Model::default()
            },
            rev: 0,
            answered: 0,
            editor: None,
        };
        world.snapshot();
        world.go(0);
        world
    }

    /// The cluster's projects and threads as the model has them.
    fn snapshot(&mut self) {
        self.rev += 1;
        let mut rows = Vec::new();
        for (mc, project) in [("a", "p1"), ("mc-c", "ops")] {
            rows.push(
                json!([mc, project, "project", {"id": project, "title": project,
                "workspaceRoot": format!("/work/{project}"), "createdAt": AT, "updatedAt": AT}]),
            );
        }
        for (which, (environment, id)) in THREADS.into_iter().enumerate() {
            let (mc, project) = if environment == "env-1" {
                ("a", "p1")
            } else {
                ("mc-c", "ops")
            };
            let mut row = json!({"id": id, "title": self.model.titles[which],
                "projectId": project, "createdAt": AT, "updatedAt": AT});
            if self.model.snoozed[which] {
                row["snoozedUntil"] = json!(LATER);
                row["snoozedAt"] = json!(AT);
            }
            rows.push(json!([mc, id, "thread", row]));
        }
        let mcs = [("a", "env-1"), ("mc-c", "env-c")].map(|(mc, environment)| {
            json!({"mc": mc, "online": true, "epoch": "e", "rev": self.rev,
                "environment": {"environmentId": environment, "label": environment}})
        });
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": mcs, "rows": rows}),
        );
    }

    fn go(&mut self, which: usize) {
        self.model.route = Some(which);
        self.hub
            .dispatch("thread.open", json!({"key": key_of(which)}));
    }

    fn workspace(&self) -> Json {
        self.hub.advance(0);
        self.hub.published("workspace")
    }

    /// Answers the oldest `kind` command waiting for the thread `which`.
    fn answer(&self, kind: &str, which: usize, taken: bool) -> Result<(), TestCaseError> {
        let id = THREADS[which].1;
        let index = self
            .hub
            .mc
            .pending_where("orchestration.dispatchCommand", |command| {
                command["type"] == kind && command["threadId"] == id
            });
        let Some(index) = index else {
            return Err(TestCaseError::fail(format!("no {kind} waits for {id}")));
        };
        let answer = if taken {
            Ok(json!({}))
        } else {
            Err(failure("busy"))
        };
        self.hub.mc.reply(&self.hub.engine, index, answer);
        Ok(())
    }

    /// The renames the MC was asked for: environment, thread and title.
    fn renames(&self) -> Vec<(String, String, String)> {
        let text = |value: &Json| value.as_str().unwrap_or_default().to_owned();
        self.hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|(_, method, command)| {
                method == "orchestration.dispatchCommand"
                    && command["type"] == "thread.metadata.update"
            })
            .map(|(environment, _, command)| {
                (
                    environment.clone(),
                    text(&command["threadId"]),
                    text(&command["title"]),
                )
            })
            .collect()
    }

    /// The window shows the model's thread, the editor is open on the one it
    /// was asked for, and the MC was asked for the model's renames alone.
    fn shows(&mut self) -> Result<(), TestCaseError> {
        let shown = self.workspace();
        match self.model.route {
            Some(route) => prop_assert_eq!(&shown["threadKey"], &json!(key_of(route))),
            None => prop_assert_eq!(&shown["isDraft"], &json!(true)),
        }
        let request = shown["renameRequestId"].as_i64().unwrap_or_default();
        if request != self.answered {
            self.answered = request;
            self.editor = shown["threadKey"].as_str().map(str::to_owned);
        }
        prop_assert_eq!(&self.editor, &self.model.editing.map(key_of));
        prop_assert_eq!(self.renames(), self.model.renames.clone());
        Ok(())
    }

    fn newest_toast(&self) -> String {
        toasts(&self.hub).swap_remove(0).0
    }

    fn step(&mut self, op: &Op) -> Result<(), TestCaseError> {
        match op {
            Op::Go(which) => self.go(*which),
            Op::Begin(which) => {
                self.model.route = Some(*which);
                self.model.editing = Some(*which);
                self.hub.dispatch(
                    "thread.menu",
                    json!({"key": key_of(*which), "x": 1, "y": 1}),
                );
                let request = self.hub.published("menu")["requestId"].clone();
                self.hub
                    .dispatch("menu.select", json!({"requestId": request, "id": "rename"}));
            }
            Op::Snooze => {
                let Some(route) = self.model.route else {
                    return Ok(());
                };
                if !self.model.parking.contains(&route) {
                    self.model.parking.push(route);
                }
                self.hub.with_controller::<Sidebar, _>(|sidebar, engine| {
                    sidebar.snooze(engine, &key_of(route), LATER)
                });
            }
            Op::Answer(taken) => {
                if self.model.parking.is_empty() {
                    return Ok(());
                }
                let parked = self.model.parking.remove(0);
                self.answer("thread.snooze", parked, *taken)?;
                if *taken {
                    self.model.snoozed[parked] = true;
                    self.snapshot();
                }
                // Where the window goes from a snoozed thread is the
                // sidebar's to say: another thread, or a new one.
                if *taken && self.model.route == Some(parked) {
                    let shown = self.workspace();
                    self.model.route =
                        (0..3).find(|which| shown["threadKey"] == json!(key_of(*which)));
                    prop_assert_ne!(self.model.route, Some(parked));
                }
            }
            Op::Retitle(which, title) => {
                self.model.titles[*which] = TITLES[*title].to_owned();
                self.snapshot();
            }
            Op::Submit(title, taken) => {
                let Some(editing) = self.model.editing.take() else {
                    return Ok(());
                };
                let title = TITLES[*title];
                let editor = self.editor.take();
                let before = toasts(&self.hub).len();
                self.hub.dispatch(
                    "workspace.rename",
                    json!({"threadKey": editor, "title": title}),
                );
                if title.trim().is_empty() {
                    prop_assert_eq!(self.newest_toast(), "Thread title cannot be empty");
                } else if title != self.model.titles[editing] {
                    let (environment, id) = THREADS[editing];
                    self.model
                        .renames
                        .push((environment.into(), id.into(), title.into()));
                    prop_assert_eq!(self.renames(), self.model.renames.clone());
                    self.answer("thread.metadata.update", editing, *taken)?;
                    if *taken {
                        self.model.titles[editing] = title.to_owned();
                        self.snapshot();
                    } else {
                        prop_assert_eq!(self.newest_toast(), "Failed to rename thread");
                    }
                } else {
                    prop_assert_eq!(toasts(&self.hub).len(), before);
                }
            }
            Op::Cancel => {
                self.model.editing = None;
                self.editor = None;
            }
        }
        self.shows()
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn a_rename_reaches_the_thread_it_was_opened_on_however_the_window_moves(
        ops in proptest::collection::vec(op(), 1..30),
    ) {
        let mut world = World::new();
        world.shows()?;
        for op in &ops {
            world.step(op)?;
        }
    }
}
