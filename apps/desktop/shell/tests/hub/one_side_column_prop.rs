//! The right panel and the thread details as a state machine over what
//! opens and closes them (hal-c2/hal-c2#2783): the panel's toggle, a tab
//! shown or closed, the details' toggle, the window's width, a switch of
//! thread and a restart. In a window under `ONE_SIDE_COLUMN_BELOW` the two
//! are never both open: the panel opened beside the details puts them away,
//! and anything else that would leave both open keeps the details and
//! closes the panel. A wider window leaves both as the user set them.

use std::path::Path;

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::layout::ONE_SIDE_COLUMN_BELOW;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const KINDS: [&str; 3] = ["diff", "files", "agents"];
const THREADS: [&str; 2] = ["env-1:t1", "env-1:t2"];

#[derive(Clone, Debug)]
enum Op {
    TogglePanel,
    ToggleDetails,
    Show(usize),
    Close(usize),
    Window(i32),
    Thread(usize),
    Restart,
}

fn op() -> impl Strategy<Value = Op> {
    // Either side of the edge, and well away from it.
    let window = prop_oneof![1300..1500, 900..2000];
    prop_oneof![
        3 => Just(Op::TogglePanel),
        3 => Just(Op::ToggleDetails),
        2 => (0..KINDS.len()).prop_map(Op::Show),
        1 => (0..KINDS.len()).prop_map(Op::Close),
        3 => window.prop_map(Op::Window),
        1 => (0..THREADS.len()).prop_map(Op::Thread),
        1 => Just(Op::Restart),
    ]
}

/// A thread's side columns as the user left them.
#[derive(Clone, Debug, Default)]
struct Columns {
    open: bool,
    details: bool,
    tabs: Vec<&'static str>,
}

#[derive(Clone, Debug, Default)]
struct Model {
    /// The window's width, 0 until it says.
    window: i32,
    thread: usize,
    threads: [Columns; 2],
}

impl Model {
    fn one_side(&self) -> bool {
        self.window > 0 && self.window < ONE_SIDE_COLUMN_BELOW
    }

    fn shown(&mut self) -> &mut Columns {
        &mut self.threads[self.thread]
    }

    /// Opens the panel: the details go when they were shown.
    fn open_panel(&mut self) {
        let narrow = self.one_side();
        let shown = self.shown();
        if !shown.open && shown.details && narrow {
            shown.details = false;
        }
        shown.open = true;
    }

    /// Anything but the panel opening that leaves both open: the panel goes.
    fn keep_details(&mut self) {
        let narrow = self.one_side();
        let shown = self.shown();
        if narrow && shown.open && shown.details {
            shown.open = false;
        }
    }
}

fn launch(dir: &Path) -> Launch {
    Launch {
        state_dir: Some(dir.to_owned()),
        mc_origin: Some("http://127.0.0.1:1".into()),
        ..Launch::default()
    }
}

fn hub_in(dir: &Path, thread: &str) -> Hub {
    let hub = Hub::with(launch(dir));
    hub.mc.set_ready(&hub.engine, true);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
        "environment": {"environmentId": "env-1", "label": "Here", "capabilities": {}}}],
        "rows": [
            ["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}],
            ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "T1"}],
            ["a", "t2", "thread", {"id": "t2", "projectId": "p1", "title": "T2"}],
        ]}),
    );
    hub.dispatch("thread.open", json!({"key": thread}));
    hub
}

struct World {
    dir: tempfile::TempDir,
    hub: Option<Hub>,
    model: Model,
}

impl World {
    fn new() -> World {
        let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let hub = hub_in(dir.path(), THREADS[0]);
        World {
            dir,
            hub: Some(hub),
            model: Model::default(),
        }
    }

    fn hub(&self) -> &Hub {
        self.hub.as_ref().unwrap()
    }

    fn step(&mut self, op: &Op) -> Result<(), TestCaseError> {
        let m = &mut self.model;
        match *op {
            Op::TogglePanel => {
                if m.shown().open {
                    m.shown().open = false;
                } else {
                    // An empty panel opens on the Diff tab.
                    if m.shown().tabs.is_empty() {
                        m.shown().tabs.push("diff");
                    }
                    m.open_panel();
                }
                self.hub().dispatch("rightPanel.toggle", json!({}));
            }
            Op::ToggleDetails => {
                m.shown().details = !m.shown().details;
                m.keep_details();
                self.hub().dispatch("threadPanel.toggle", json!({}));
            }
            Op::Show(k) => {
                let kind = KINDS[k];
                if !m.shown().tabs.contains(&kind) {
                    m.shown().tabs.push(kind);
                }
                m.open_panel();
                self.hub().dispatch("rightPanel.add", json!({"kind": kind}));
            }
            Op::Close(k) => {
                let kind = KINDS[k];
                let shown = m.shown();
                shown.tabs.retain(|t| *t != kind);
                if shown.tabs.is_empty() {
                    shown.open = false;
                }
                self.hub().dispatch("rightPanel.close", json!({"id": kind}));
            }
            Op::Window(width) => {
                m.window = width;
                m.keep_details();
                self.hub()
                    .dispatch("layout.window", json!({"width": width}));
            }
            Op::Thread(n) => {
                m.thread = n;
                m.keep_details();
                self.hub()
                    .dispatch("thread.open", json!({"key": THREADS[n]}));
            }
            Op::Restart => {
                // The store keeps each thread's columns; the window says its
                // width once the thread shows again.
                m.keep_details();
                let (thread, width) = (m.thread, m.window);
                self.hub = None;
                self.hub = Some(hub_in(self.dir.path(), THREADS[thread]));
                if width > 0 {
                    self.hub()
                        .dispatch("layout.window", json!({"width": width}));
                }
            }
        }
        self.check(op)
    }

    fn check(&self, op: &Op) -> Result<(), TestCaseError> {
        let m = &self.model;
        let panel = self.hub().published("panel");
        let layout = self.hub().published("layout");
        let expected = &m.threads[m.thread];
        prop_assert_eq!(
            layout["oneSideColumn"] == true,
            m.one_side(),
            "after {:?} the layout says whether the window keeps one side column: {}",
            op,
            layout
        );
        if m.one_side() {
            prop_assert!(
                !(panel["isOpen"] == true && panel["detailsOpen"] == true),
                "after {:?} a {} px window shows both side columns: {}",
                op,
                m.window,
                panel
            );
        }
        prop_assert_eq!(
            panel["isOpen"] == true,
            expected.open,
            "after {:?} the panel's open in {:?}: {}",
            op,
            m,
            panel
        );
        prop_assert_eq!(
            panel["detailsOpen"] == true,
            expected.details,
            "after {:?} the details' shown in {:?}: {}",
            op,
            m,
            panel
        );
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn a_narrow_window_shows_one_side_column_and_keeps_what_the_user_just_opened(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let mut world = World::new();
        for op in &ops {
            world.step(op)?;
        }
    }
}
