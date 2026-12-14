//! Settings → MCP connectors' "From projects" list (`projectMcpConfigs`) as a
//! state machine: the user opens and leaves the page and asks it to read the
//! project files again; the user's own connectors change (here or on another
//! device), which the list must be read again for while the page is open;
//! what the MC says changes on its own (a project's file loaded, its project
//! untrusted, or the MC failing to answer), and the MC answers its reads in
//! any order, so an older read can land after a newer one was asked. After every step the published list is what the latest
//! read that landed said, kept while a newer one is out, with `loading` while
//! the latest is out.

mod common;

use std::rc::Rc;

use common::{FakeMc, shell};
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use ljos::prelude::Engine;
use proptest::prelude::*;
use serde_json::json;

const EMPTY: &str = "import QtQuick\nItem {}\n";
const METHOD: &str = "mcpConnectors.projectConfigs";
const PAGE: &str = "/settings/mcp-connectors";
const GENERAL: &str = "/settings/general";
const FAILURE: &str = "The MC did not answer.";

#[derive(Clone, Copy, Debug, PartialEq)]
enum Answer {
    Loaded,
    Untrusted,
    Fails,
}

fn answer_json(answer: Answer) -> Result<Json, McError> {
    let row = |state: &str, servers: Json| {
        json!({"projectId": "p1", "projectTitle": "Shop", "source": ".mcp.json",
               "state": state, "errors": [], "servers": servers})
    };
    match answer {
        Answer::Loaded => Ok(json!({"projects": [row("loaded", json!([{"name": "lint",
            "transport": "stdio", "command": "lint-mcp", "args": [], "url": null,
            "envNames": [], "headerNames": [], "overriddenBy": null}]))]})),
        Answer::Untrusted => Ok(json!({"projects": [row("untrusted", json!([]))]})),
        Answer::Fails => Err(McError::new(FAILURE)),
    }
}

#[derive(Clone, Debug)]
enum Step {
    Open,
    Leave,
    Refresh,
    Says(Answer),
    /// The user's connectors become this one.
    Connectors(u8),
    /// The MC answers the read this many places from its oldest still out.
    Reply(usize),
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        Just(Step::Open),
        Just(Step::Leave),
        Just(Step::Refresh),
        prop_oneof![
            Just(Answer::Loaded),
            Just(Answer::Untrusted),
            Just(Answer::Fails)
        ]
        .prop_map(Step::Says),
        (0u8..2).prop_map(Step::Connectors),
        (0usize..3).prop_map(Step::Reply),
    ]
}

#[derive(Debug)]
struct Model {
    open: bool,
    mc: Answer,
    /// The reads out, oldest first, by number.
    out: Vec<u32>,
    asked: u32,
    /// What the latest read that landed said.
    shown: Option<Answer>,
    /// The user's connectors, and those the latest read was asked under.
    connectors: Option<u8>,
    read_with: Option<u8>,
}

impl Model {
    fn read(&mut self) {
        self.read_with = self.connectors;
        self.asked += 1;
        self.out.push(self.asked);
    }

    fn expected(&self) -> Json {
        let (projects, errors) = match self.shown {
            None => (json!([]), json!([])),
            Some(Answer::Fails) => (json!([]), json!(1)),
            Some(Answer::Loaded) => (json!([["p1", "loaded", 1]]), json!([])),
            Some(Answer::Untrusted) => (json!([["p1", "untrusted", 0]]), json!([])),
        };
        json!({"loading": self.out.contains(&self.asked), "projects": projects, "errors": errors})
    }
}

struct World {
    engine: Engine,
    mc: Rc<FakeMc>,
    settings: i64,
}

impl World {
    fn dispatch(&self, action: &str, payload: Json) {
        Bridge::of(&self.engine).dispatch(&self.engine, action, payload);
    }

    /// The published list, cut to what the model says: each project's id,
    /// state and server count, and the errors (their count, or none).
    fn shown(&self) -> Json {
        let section = Bridge::of(&self.engine)
            .published(&self.engine, "projectMcpConfigs")
            .unwrap_or(Json::Null);
        let projects: Vec<Json> = section["projects"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|p| {
                json!([
                    p["projectId"],
                    p["state"],
                    p["servers"].as_array().map_or(0, Vec::len)
                ])
            })
            .collect();
        let errors = section["errors"].as_array().map_or(0, Vec::len);
        let errors = if errors == 0 {
            json!([])
        } else {
            json!(errors)
        };
        json!({"loading": section["loading"], "projects": projects, "errors": errors})
    }

    /// The reads still out, oldest first, by their index in the MC's calls.
    fn out(&self) -> Vec<usize> {
        let calls = self.mc.calls.borrow().len();
        (0..calls)
            .filter(|&i| self.mc.calls.borrow()[i].1 == METHOD && self.mc.is_pending(i))
            .collect()
    }
}

fn run_step(model: &mut Model, world: &mut World, step: &Step) -> Result<(), TestCaseError> {
    match step {
        Step::Open => {
            if !model.open {
                model.open = true;
                model.read();
            }
            world.dispatch("settings.navigate", json!({"to": PAGE}));
        }
        Step::Leave => {
            model.open = false;
            world.dispatch("settings.navigate", json!({"to": GENERAL}));
        }
        Step::Refresh => {
            model.read();
            world.dispatch("projectMcpConfigs.refresh", json!({}));
        }
        Step::Says(answer) => model.mc = *answer,
        Step::Connectors(n) => {
            model.connectors = Some(*n);
            if model.open && model.read_with != model.connectors {
                model.read();
            }
            world.settings += 1;
            world.mc.frame(
                &world.engine,
                "config",
                "",
                json!({"t": "config.settings", "settings": {}}),
            );
            // Every read out answers with the new document: the shell keeps
            // only its latest.
            while let Some(i) = world.mc.pending("hal-c2.readSettings") {
                world.mc.reply(
                    &world.engine,
                    i,
                    Ok(json!({
                        "settings": {"mcpConnectors": [{"name": format!("c{n}"), "url": "https://x"}]},
                        "version": world.settings,
                    })),
                );
            }
        }
        Step::Reply(nth) => {
            let out = world.out();
            prop_assert_eq!(out.len(), model.out.len(), "the reads out");
            if !out.is_empty() {
                let at = nth % out.len();
                let read = model.out.remove(at);
                if read == model.asked {
                    model.shown = Some(model.mc);
                }
                world
                    .mc
                    .reply(&world.engine, out[at], answer_json(model.mc));
            }
        }
    }
    prop_assert_eq!(world.shown(), model.expected(), "after {:?}", step);
    prop_assert_eq!(
        world.out().len(),
        model.out.len(),
        "reads out after {:?}",
        step
    );
    Ok(())
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    #[test]
    fn the_project_list_is_the_latest_landed_read(
        steps in proptest::collection::vec(step(), 1..30)
    ) {
        let mc = Rc::new(FakeMc::default());
        let (engine, _) = shell(EMPTY, mc.clone());
        let mut world = World { engine, mc, settings: 0 };
        let mut model = Model {
            open: false, mc: Answer::Loaded, out: Vec::new(), asked: 0, shown: None,
            connectors: None, read_with: None,
        };
        prop_assert_eq!(world.shown(), model.expected());
        for step in &steps {
            run_step(&mut model, &mut world, step)?;
        }
    }
}

/// A read the MC answers after a newer one was asked never lands, and the
/// list keeps the last landed answer while the newer one is out.
#[test]
fn an_older_answer_does_not_replace_a_newer_read() {
    let mc = Rc::new(FakeMc::default());
    let (engine, _) = shell(EMPTY, mc.clone());
    let world = World {
        engine,
        mc,
        settings: 0,
    };
    world.dispatch("settings.navigate", json!({"to": PAGE}));
    let first = world.out()[0];
    world
        .mc
        .reply(&world.engine, first, answer_json(Answer::Untrusted));
    world.dispatch("projectMcpConfigs.refresh", json!({}));
    world.dispatch("projectMcpConfigs.refresh", json!({}));
    let out = world.out();
    assert_eq!(out.len(), 2);
    world
        .mc
        .reply(&world.engine, out[0], answer_json(Answer::Loaded));
    assert_eq!(
        world.shown(),
        json!({"loading": true, "projects": [["p1", "untrusted", 0]], "errors": []})
    );
    world
        .mc
        .reply(&world.engine, out[1], answer_json(Answer::Fails));
    assert_eq!(
        world.shown(),
        json!({"loading": false, "projects": [], "errors": 1})
    );
}

/// Opening the page from another settings page asks the MC once (the
/// settings scope closing must not read it again).
#[test]
fn opening_the_page_reads_once() {
    let mc = Rc::new(FakeMc::default());
    let (engine, _) = shell(EMPTY, mc.clone());
    let world = World {
        engine,
        mc,
        settings: 0,
    };
    world.dispatch("settings.navigate", json!({"to": GENERAL}));
    world.dispatch("settings.navigate", json!({"to": PAGE}));
    assert_eq!(world.out().len(), 1);
}
