//! The open Archive section as a state machine: other devices archive,
//! unarchive and delete threads (the shell's `shell.rows`), the user opens
//! and closes the section, and the MC answers each list request late, with
//! what was archived when it was asked. Whenever no request is outstanding
//! the open list is what the MC has archived, and a closed section asks for
//! nothing.

use std::collections::{BTreeMap, BTreeSet};

use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const METHOD: &str = "orchestration.getArchivedShellSnapshot";
const THREADS: [&str; 3] = ["t1", "t2", "t3"];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Row {
    Live,
    Archived,
    Deleted,
}

#[derive(Clone, Debug)]
enum Op {
    /// Another device changes a thread.
    Change(usize, Row),
    /// A thread row that changes nothing archived (a rename).
    Touch(usize),
    Open,
    Close,
    /// The MC answers the oldest request still outstanding.
    Answer,
}

fn op() -> impl Strategy<Value = Op> {
    let row = prop_oneof![Just(Row::Live), Just(Row::Archived), Just(Row::Deleted)];
    prop_oneof![
        3 => (0..THREADS.len(), row).prop_map(|(i, r)| Op::Change(i, r)),
        1 => (0..THREADS.len()).prop_map(Op::Touch),
        1 => Just(Op::Open),
        1 => Just(Op::Close),
        4 => Just(Op::Answer),
    ]
}

struct World {
    hub: Hub,
    /// The MC's threads (a deleted one is gone for good).
    rows: BTreeMap<&'static str, Row>,
    renames: usize,
    open: bool,
    /// Each list request's answer, by call index: what the MC had archived
    /// when it was asked.
    answers: BTreeMap<usize, Json>,
    seen: usize,
}

impl World {
    fn new() -> Self {
        let hub = Hub::clustered();
        let mc = |name: &str, environment: &str| {
            json!({"mc": name, "online": true, "epoch": "e", "rev": 1,
                "environment": {"environmentId": environment, "label": environment}})
        };
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": [mc("a", "env-1"), mc("b", "env-2")], "rows": []}),
        );
        let seen = hub.mc.calls.borrow().len();
        World {
            hub,
            rows: THREADS.iter().map(|id| (*id, Row::Live)).collect(),
            renames: 0,
            open: false,
            answers: BTreeMap::new(),
            seen,
        }
    }

    fn archived(&self) -> BTreeSet<String> {
        self.rows
            .iter()
            .filter(|(_, row)| **row == Row::Archived)
            .map(|(id, _)| format!("env-1:{id}"))
            .collect()
    }

    fn send(&mut self, id: &str, row: Row) {
        let mut fields = json!({"id": id, "projectId": "p1",
            "title": format!("{id} {}", self.renames),
            "createdAt": "2026-03-01T12:00:00Z", "updatedAt": "2026-03-01T12:00:00Z"});
        match row {
            Row::Live => {}
            Row::Archived => fields["archivedAt"] = json!("2026-03-10T11:00:00Z"),
            Row::Deleted => fields["deletedAt"] = json!("2026-03-10T11:30:00Z"),
        }
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell.rows", "mc": "a", "rows": [[id, "thread", fields]]}),
        );
    }

    /// Notes what each new list request will be answered with.
    fn record(&mut self) {
        let calls = self.hub.mc.calls.borrow();
        let threads: Vec<Json> = self
            .rows
            .iter()
            .filter(|(_, row)| **row == Row::Archived)
            .map(|(id, _)| {
                json!({"id": id, "projectId": "p1", "title": id,
                    "createdAt": "2026-03-01T12:00:00Z", "archivedAt": "2026-03-10T11:00:00Z"})
            })
            .collect();
        for (index, (environment, method, _)) in calls.iter().enumerate().skip(self.seen) {
            if method != METHOD {
                continue;
            }
            assert!(self.open, "a closed archive asked for its list");
            let answer = if environment == "env-1" {
                json!({"projects": [{"id": "p1", "title": "Alpha"}], "threads": threads})
            } else {
                json!({})
            };
            self.answers.insert(index, answer);
        }
        self.seen = calls.len();
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Change(i, row) => {
                let id = THREADS[i];
                if !self.rows.contains_key(id) {
                    return;
                }
                if row == Row::Deleted {
                    self.rows.remove(id);
                } else {
                    self.rows.insert(id, row);
                }
                self.send(id, row);
            }
            Op::Touch(i) => {
                let id = THREADS[i];
                let Some(&row) = self.rows.get(id) else {
                    return;
                };
                self.renames += 1;
                let before = self.hub.mc.calls.borrow().len();
                self.send(id, row);
                let asked = self.hub.mc.calls.borrow()[before..]
                    .iter()
                    .any(|(_, m, _)| m == METHOD);
                assert!(!asked, "a rename asked for the list again");
            }
            Op::Open => {
                self.open = true;
                self.hub
                    .dispatch("settings.navigate", json!({"to": "/settings/archived"}));
            }
            Op::Close => {
                self.open = false;
                self.hub
                    .dispatch("settings.navigate", json!({"to": "/settings/general"}));
            }
            Op::Answer => {
                let pending = self
                    .answers
                    .keys()
                    .copied()
                    .find(|&index| self.hub.mc.is_pending(index));
                if let Some(index) = pending {
                    let answer = self.answers[&index].clone();
                    self.hub.mc.reply(&self.hub.engine, index, Ok(answer));
                }
            }
        }
        self.record();
    }

    fn listed(&self) -> BTreeSet<String> {
        let page = self.hub.published("archivedThreads");
        page["groups"]
            .as_array()
            .into_iter()
            .flatten()
            .flat_map(|group| group["threads"].as_array().cloned().unwrap_or_default())
            .map(|thread| thread["key"].as_str().unwrap_or_default().to_owned())
            .collect()
    }

    fn check(&self) {
        let page = self.hub.published("archivedThreads");
        assert_eq!(page["open"], json!(self.open));
        let outstanding = self
            .answers
            .keys()
            .any(|&index| self.hub.mc.is_pending(index));
        if self.open && !outstanding {
            assert_eq!(
                self.listed(),
                self.archived(),
                "the open list is stale: {page}"
            );
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn an_open_archive_lists_what_the_mc_has_archived(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
