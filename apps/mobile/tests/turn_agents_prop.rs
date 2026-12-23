//! The subagents of a thread's latest turn against a model of the
//! turns and subagents the MC streams, as mobile-qt's RapidCheck
//! prop holds its C++ (tests/prop/tst_TurnAgentsProp): turns start
//! and settle, subagents spawn into the running turn, move between
//! states, start and stop waiting on the user (which only the turn
//! item showing them says) and are heard from again, and the list
//! opens and closes. After each step the list holds the turn the roster names (the
//! running turn, else that of the subagent heard from last) in the
//! order its subagents started, and the summary reads as the model's.
//! The C++ drives a TimelineModel with patches; the core here is fed
//! the entities those patches make, which is what it reads.

use std::collections::BTreeMap;

use chrono::{TimeZone, Utc};
use hal_c2_shell::thread_view::agents::format_elapsed;
use hal_c2_shell::thread_view::summary::{Obj, subagents_with_waits};
use hal_c2_shell::thread_view::time::Clock;
use hal_c2_shell::thread_view::turn_agents::TurnAgents;
use proptest::prelude::*;
use serde_json::json;

const KEY: &str = "env-1:thread-1";
const MAX_RUNS: usize = 3;
const MAX_AGENTS: usize = 6;
const STATUSES: &[&str] = &[
    "pending",
    "running",
    "waiting",
    "idle",
    "completed",
    "failed",
    "cancelled",
];

fn live(status: &str) -> bool {
    matches!(status, "pending" | "running" | "waiting")
}

fn at(seconds: i64) -> String {
    (Utc.with_ymd_and_hms(2026, 9, 23, 10, 0, 0).unwrap() + chrono::Duration::seconds(seconds))
        .format("%Y-%m-%dT%H:%M:%S%.3fZ")
        .to_string()
}

#[derive(Clone, Debug)]
struct Agent {
    run: usize,
    status: &'static str,
    started: i64,
    updated: i64,
    native: bool,
    /// What its turn item says it waits on, while it does; None inside
    /// for an MC that does not say.
    wait: Option<Option<&'static str>>,
}

impl Agent {
    /// Its status as the user should read it: the item's wait holds until
    /// the entity has ended.
    fn standing(&self) -> &'static str {
        if self.wait.is_some() && (live(self.status) || self.status == "idle") {
            "waiting"
        } else {
            self.status
        }
    }

    /// (AgentState's key, the row's word).
    fn state(&self) -> (&'static str, &'static str) {
        match self.standing() {
            "pending" => ("queued", "Queued"),
            "running" => ("working", "Working"),
            "waiting" if self.wait == Some(Some("question")) => ("input", "Needs answer"),
            "waiting" => ("approval", "Needs approval"),
            "idle" => ("idle", "Idle · resumable"),
            "completed" => ("done", "Completed"),
            "failed" => ("failed", "Failed"),
            _ => ("stopped", "Stopped"),
        }
    }
}

#[derive(Clone, Default)]
struct Model {
    runs: usize,
    running: bool,
    agents: BTreeMap<usize, Agent>,
    clock: i64,
    active: bool,
}

fn agent_id(n: usize) -> String {
    format!("agent-{n:02}")
}

fn run_id(n: usize) -> String {
    format!("run-{n}")
}

/// The rows the list should show, as (id, status, thread), in start
/// order then id order, and its summary.
fn expected(model: &Model) -> (Vec<(String, String, String)>, String) {
    let mut run: Option<usize> = None;
    if model.running {
        run = Some(model.runs - 1);
    } else {
        let mut latest: Option<i64> = None;
        let mut latest_id = String::new();
        for (n, agent) in &model.agents {
            if latest_id.is_empty()
                || Some(agent.updated) > latest
                || (Some(agent.updated) == latest && agent_id(*n) > latest_id)
            {
                latest = Some(agent.updated);
                latest_id = agent_id(*n);
                run = Some(agent.run);
            }
        }
    }
    let mut rows = Vec::new();
    let (mut live_count, mut blocked) = (0, 0);
    let mut shown: Vec<(&usize, &Agent)> = model
        .agents
        .iter()
        .filter(|(_, agent)| Some(agent.run) == run)
        .collect();
    shown.sort_by(|(a_id, a), (b_id, b)| {
        a.started
            .cmp(&b.started)
            .then_with(|| agent_id(**a_id).cmp(&agent_id(**b_id)))
    });
    for (n, agent) in shown {
        rows.push((
            agent_id(*n),
            agent.standing().to_owned(),
            if agent.native {
                String::new()
            } else {
                format!("env-1:child-{n}")
            },
        ));
        if live(agent.standing()) {
            live_count += 1;
        }
        if agent.standing() == "waiting" {
            blocked += 1;
        }
    }
    let total = rows.len();
    let summary = if total > 0 && (model.running || live_count > 0) {
        if blocked == 1 {
            format!("1 of {total} agents needs you")
        } else if blocked > 1 {
            format!("{blocked} of {total} agents need you")
        } else if live_count > 0 {
            format!("{live_count} of {total} agents working")
        } else if total == 1 {
            "1 agent done".into()
        } else {
            format!("{total} agents done")
        }
    } else {
        String::new()
    };
    (rows, summary)
}

/// The turn items showing the subagents. The MC marks a wait on the item
/// alone; the entity goes on as it was.
fn items(model: &Model) -> BTreeMap<String, Obj> {
    let item = |(n, agent): (&usize, &Agent)| {
        let mut item = Obj::new();
        item.insert("type".into(), json!("subagent"));
        item.insert("subagentId".into(), json!(agent_id(*n)));
        let status = agent.wait.map_or(agent.status, |_| "waiting");
        item.insert("status".into(), json!(status));
        if let Some(Some(on)) = agent.wait {
            item.insert("waitingOn".into(), json!(on));
        }
        (format!("turn-item:subagent:{}", agent_id(*n)), item)
    };
    model.agents.iter().map(item).collect()
}

/// The entities the model's patches leave in the timeline.
fn entities(model: &Model) -> (BTreeMap<String, Obj>, BTreeMap<String, Obj>) {
    let mut runs = BTreeMap::new();
    for n in 0..model.runs {
        let status = if model.running && n == model.runs - 1 {
            "running"
        } else {
            "completed"
        };
        let mut run = Obj::new();
        run.insert("status".into(), json!(status));
        run.insert("ordinal".into(), json!(n));
        runs.insert(run_id(n), run);
    }
    let mut agents = BTreeMap::new();
    for (n, agent) in &model.agents {
        let mut entity = Obj::new();
        entity.insert("runId".into(), json!(run_id(agent.run)));
        entity.insert("title".into(), json!(format!("Agent {n}")));
        entity.insert("status".into(), json!(agent.status));
        entity.insert("startedAt".into(), json!(at(agent.started)));
        entity.insert("updatedAt".into(), json!(at(agent.updated)));
        if !agent.native {
            entity.insert("childThreadId".into(), json!(format!("child-{n}")));
        }
        agents.insert(agent_id(*n), entity);
    }
    (subagents_with_waits(&agents, &items(model)), runs)
}

#[derive(Clone, Debug)]
enum Action {
    StartRun,
    SettleRun,
    Spawn {
        status: &'static str,
        native: bool,
        backdate: i64,
    },
    Move {
        pick: usize,
        status: &'static str,
    },
    /// Its thread starts to wait on the user, on what the item says.
    Wait {
        pick: usize,
        on: Option<&'static str>,
    },
    /// The user answers, and the item follows the entity again.
    Answer(usize),
    Show(bool),
}

fn action() -> impl Strategy<Value = Action> {
    prop_oneof![
        Just(Action::StartRun),
        Just(Action::SettleRun),
        (
            prop_oneof![Just("pending"), Just("running")],
            any::<bool>(),
            0i64..6
        )
            .prop_map(|(status, native, backdate)| Action::Spawn {
                status,
                native,
                backdate
            }),
        (0usize..MAX_AGENTS, prop::sample::select(STATUSES))
            .prop_map(|(pick, status)| Action::Move { pick, status }),
        (
            0usize..MAX_AGENTS,
            prop::sample::select(vec![None, Some("approval"), Some("question")])
        )
            .prop_map(|(pick, on)| Action::Wait { pick, on }),
        (0usize..MAX_AGENTS).prop_map(Action::Answer),
        any::<bool>().prop_map(Action::Show),
    ]
}

fn check(core: &TurnAgents, model: &Model) -> Result<(), TestCaseError> {
    let (rows, summary) = expected(model);
    prop_assert_eq!(core.count(), rows.len());
    for (index, (id, status, thread)) in rows.iter().enumerate() {
        prop_assert_eq!(core.value(index, "agentId"), Some(json!(id)));
        prop_assert_eq!(core.value(index, "status"), Some(json!(status)));
        prop_assert_eq!(core.value(index, "thread"), Some(json!(thread)));
        prop_assert_eq!(core.value(index, "running"), Some(json!(live(status))));
        // The core's clock is fixed an hour after the base: a working
        // row counts to it, a settled one to its last update (the
        // entities name no completedAt).
        let n: usize = id.trim_start_matches("agent-").parse().unwrap();
        let agent = &model.agents[&n];
        let (state, label) = agent.state();
        prop_assert_eq!(core.value(index, "agentState"), Some(json!(state)));
        prop_assert_eq!(core.value(index, "statusLabel"), Some(json!(label)));
        let ended = if live(status) { 3600 } else { agent.updated };
        prop_assert_eq!(
            core.value(index, "elapsed"),
            Some(json!(format_elapsed(ended - agent.started)))
        );
    }
    prop_assert_eq!(core.summary(), summary.as_str());
    prop_assert_eq!(core.active(), model.active);
    Ok(())
}

proptest! {
    #[test]
    fn the_list_holds_the_latest_turns_subagents(
        actions in prop::collection::vec(action(), 0..40),
    ) {
        let clock = Clock::fixed(
            Utc.with_ymd_and_hms(2026, 9, 23, 11, 0, 0).unwrap(),
        );
        let mut core = TurnAgents::new(clock);
        let mut model = Model::default();
        check(&core, &model)?;
        for action in actions {
            // The C++ commands' preconditions: one whose does not
            // hold is not applied, as RapidCheck's state machine
            // never runs it.
            let applied = match action {
                Action::StartRun if model.runs < MAX_RUNS => {
                    model.running = true;
                    model.runs += 1;
                    model.clock += 1;
                    true
                }
                Action::SettleRun if model.running => {
                    model.running = false;
                    model.clock += 1;
                    true
                }
                Action::Spawn { status, native, backdate }
                    if model.running && model.agents.len() < MAX_AGENTS =>
                {
                    model.clock += 1;
                    let n = model.agents.len();
                    model.agents.insert(n, Agent {
                        run: model.runs - 1,
                        status,
                        started: model.clock - backdate,
                        updated: model.clock,
                        native,
                        wait: None,
                    });
                    true
                }
                Action::Move { pick, status } if model.agents.contains_key(&pick) => {
                    model.clock += 1;
                    let agent = model.agents.get_mut(&pick).unwrap();
                    agent.status = status;
                    agent.updated = model.clock;
                    true
                }
                // The item alone changes: the entity was not heard from.
                Action::Wait { pick, on } if model.agents.contains_key(&pick) => {
                    model.agents.get_mut(&pick).unwrap().wait = Some(on);
                    true
                }
                Action::Answer(pick) if model.agents.contains_key(&pick) => {
                    model.agents.get_mut(&pick).unwrap().wait = None;
                    true
                }
                Action::Show(active) => {
                    model.active = active;
                    core.set_active(active);
                    false
                }
                _ => false,
            };
            if applied {
                let (agents, runs) = entities(&model);
                core.read(&agents, &runs, KEY);
            }
            check(&core, &model)?;
        }
    }
}
