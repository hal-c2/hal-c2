//! `flows`: the Flows page and its node editor. Follows every online
//! machine's `flows` index while the route is `flows` or a flow is open, and
//! the open flow's `flow:<id>` stream on its machine (its nodes and edges,
//! and its runs for the run overlay), and sends the editor's intents as
//! `flow.*` calls to the machine that owns the flow. Nothing is applied
//! ahead of the MC: the stream's patches move the view. A machine that goes
//! offline keeps its flows listed, unavailable, and is followed again when
//! it is back: the MC drops a stream of a member it lost and never sends it
//! again.
//!
//! Publishes `flows` ([`state::FlowsState::json`]): {flows, openFlowId,
//! openEnvironmentId, machines, flow, loading, nodes, edges, grants, run,
//! runs, nodeTypes, value, error, followsRuns, replies}. Each flow and
//! `flow` carry `environmentId`, `environmentLabel` and `available`. Each
//! machine's node type catalog is asked for once per connection.
//!
//! Actions are the RPC names, the open flow's id filled in when the payload
//! names none, sent to the payload's `environmentId`, else the machine
//! listing the flow: `flow.open {flowId, runs = true}`, `flow.close`,
//! `flow.create {name, environmentId = this machine}` (opens it),
//! `flow.rename`, `flow.delete` (closes it),
//! `flow.setEnabled`, `flow.setKeepTriggerValues`,
//! `flow.node.add|update|move|remove`,
//! `flow.edge.connect|disconnect`, `flow.runNow`, `flow.run.cancel`,
//! `flow.run.decide {runId, nodeId, decision}`,
//! `flow.node.reset`, `flow.reset`, `flow.duplicate {name}` (opens the
//! copy), `flow.grant`, `flow.revoke`,
//! `flow.run.value {runId, nodeId, port}` (fills `value`) and
//! `flow.run.value.clear`. A payload's `token` keeps the answer in
//! `replies`; a refusal is `error` and an error toast. `flows.open
//! {flowId?}` (palette "Open flows", `mod+alt+n`) shows the page.

pub mod state;

use std::collections::{BTreeMap, BTreeSet};
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::{Value, json};

use crate::bridge::Bridge;
use crate::commands::Commands;
use crate::controller::{self, Controller, Init, Me};
use crate::controllers::navigation::{Navigation, Route, at_kind};
use crate::controllers::toasts::{self, Toasts};
use crate::json::Json;
use crate::mc::{Frame, Mc, McError, SubId};
use crate::store;

use state::{
    FlowsState, INDEX_STREAM, Machine, flow_kinds, flow_stream, refusal, shape, unreachable,
};

pub const OPEN: &str = "flows.open";
const NO_FLOW: &str = "Open a flow first.";
const KEY: &str = "flows";

/// The calls the editor and the page send as they are.
const CALLS: [&str; 19] = [
    "flow.rename",
    "flow.delete",
    "flow.setEnabled",
    "flow.setKeepTriggerValues",
    "flow.node.add",
    "flow.node.update",
    "flow.node.move",
    "flow.node.remove",
    "flow.edge.connect",
    "flow.edge.disconnect",
    "flow.runNow",
    "flow.run.cancel",
    "flow.run.decide",
    "flow.create",
    "flow.node.reset",
    "flow.reset",
    "flow.duplicate",
    "flow.grant",
    "flow.revoke",
];

fn str_of<'a>(payload: &'a Json, key: &str) -> &'a str {
    payload.get(key).and_then(Json::as_str).unwrap_or("")
}

fn toast_error(engine: &Engine, message: &str) {
    let message = message.to_owned();
    Bridge::of(engine).defer(engine, move |engine| {
        controller::with::<Toasts, _>(engine, |t, e| {
            t.show(e, "error", &message, "", None, toasts::DEFAULT_TIMEOUT_MS);
        });
    });
}

pub struct Flows {
    bridge: Bridge,
    me: Me<Flows>,
    mc: Rc<dyn Mc>,
    active: bool,
    /// The route is `flows`.
    shown: bool,
    state: FlowsState,
    /// Each online machine's index subscription, by environment.
    index_subscriptions: BTreeMap<String, SubId>,
    flow_subscription: Option<SubId>,
    /// The generation `flow_subscription` was made for.
    followed: u64,
    /// The machines whose node types were asked for on this connection.
    types_asked: BTreeSet<String>,
}

impl Controller for Flows {
    fn new(init: Init<'_, Self>) -> Self {
        Flows {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            active: false,
            shown: false,
            state: FlowsState::default(),
            index_subscriptions: BTreeMap::new(),
            flow_subscription: None,
            followed: 0,
            types_asked: BTreeSet::new(),
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let commands = Commands::of(engine);
        commands.add(engine, OPEN, "Open flows", |engine| {
            controller::with::<Navigation, _>(engine, |n, engine| n.open(engine, Route::Flows));
        });
        commands.set_terms(
            OPEN,
            &["flows", "nodes", "automation", "workflow", "trigger"],
        );
        let me = self.me.clone();
        self.bridge.watch(engine, "route", move |engine, route| {
            let shown = at_kind(route, "flows");
            me.run_after(engine, move |c, engine| {
                if c.shown != shown {
                    c.shown = shown;
                    c.follow(engine);
                }
            });
        });
        let me = self.me.clone();
        self.mc.on_ready_changed(Box::new(move |engine, ready| {
            me.run(engine, move |c, engine| {
                c.types_asked.clear();
                if ready {
                    c.machines_changed(engine);
                    c.follow(engine);
                }
            });
        }));
        let me = self.me.clone();
        store::on_changed(engine, move |engine| {
            me.run_after(engine, |c, engine| {
                if c.machines_changed(engine) {
                    c.follow(engine);
                }
            });
        });
        let route = self.bridge.published(engine, "route");
        self.shown = route.is_some_and(|r| at_kind(&r, "flows"));
        self.machines_changed(engine);
        self.follow(engine);
        self.publish(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if !self.active || !(action == OPEN || action.starts_with("flow.")) {
            return false;
        }
        match action {
            OPEN => {
                self.bridge.defer(engine, |engine| {
                    controller::with::<Navigation, _>(engine, |n, engine| {
                        n.open(engine, Route::Flows);
                    });
                });
                let flow_id = str_of(payload, "flowId").to_owned();
                if !flow_id.is_empty() {
                    let environment = self.environment_for(payload, &flow_id);
                    self.open(engine, &environment, &flow_id, true);
                }
            }
            "flow.open" => {
                let runs = payload.get("runs").and_then(Json::as_bool).unwrap_or(true);
                let flow_id = str_of(payload, "flowId");
                let environment = self.environment_for(payload, flow_id);
                self.open(engine, &environment, flow_id, runs);
            }
            "flow.close" => {
                if self.state.close() {
                    self.follow(engine);
                }
            }
            "flow.run.value" => self.ask_value(engine, payload),
            "flow.run.value.clear" => {
                if self.state.clear_value() {
                    self.publish(engine);
                }
            }
            method if CALLS.contains(&method) => self.send(engine, method, payload),
            _ => return false,
        }
        true
    }
}

impl Flows {
    fn open(&mut self, engine: &Engine, environment: &str, flow_id: &str, runs: bool) {
        if self.state.open(environment, flow_id, runs) {
            self.follow(engine);
        }
    }

    /// The machine a payload is for: its `environmentId`, else the one
    /// listing `flow_id`, else this one.
    fn environment_for(&self, payload: &Json, flow_id: &str) -> String {
        match str_of(payload, "environmentId") {
            "" => self
                .state
                .environment_of(flow_id)
                .unwrap_or_else(|| self.mc.environment()),
            named => named.to_owned(),
        }
    }

    /// This machine first (as "This machine", from the connection, online
    /// while it is), then the other members the store lists; true when they
    /// changed. Without a store (a shell with no MC origin) there is only
    /// this machine.
    fn machines_changed(&mut self, engine: &Engine) -> bool {
        let own = self.mc.environment();
        let ready = self.mc.is_ready();
        let mut machines = Vec::new();
        if !own.is_empty() {
            machines.push(Machine {
                id: own.clone(),
                label: "This machine".into(),
                online: ready,
            });
        }
        let members: Vec<Machine> = store::with(engine, |s| {
            let label = |id: &str| {
                s.environment(id)
                    .get("label")
                    .and_then(Json::as_str)
                    .filter(|l| !l.is_empty())
                    .map(str::to_owned)
            };
            s.environments()
                .into_iter()
                .filter(|id| *id != own)
                .map(|id| Machine {
                    label: label(&id).unwrap_or_else(|| id.clone()),
                    online: ready && s.environment_online(&id),
                    id,
                })
                .collect()
        });
        for member in members {
            if !machines.iter().any(|m| m.id == member.id) {
                machines.push(member);
            }
        }
        self.state.set_machines(machines)
    }

    /// Makes the subscriptions match what is wanted: each online machine's
    /// index while the page shows or a flow is open, the open flow's stream
    /// while one is open and its machine online. One whose machine went
    /// offline is left (the MC dropped it) and made again when it is back,
    /// resuming the copy kept.
    fn follow(&mut self, engine: &Engine) {
        let open = self.state.open_id().to_owned();
        let index_wanted = self.mc.is_ready() && (self.shown || !open.is_empty());
        let online: Vec<String> = self
            .state
            .machines()
            .iter()
            .filter(|m| index_wanted && m.online)
            .map(|m| m.id.clone())
            .collect();
        let left: Vec<String> = self
            .index_subscriptions
            .keys()
            .filter(|id| !online.contains(id))
            .cloned()
            .collect();
        for environment in left {
            if let Some(id) = self.index_subscriptions.remove(&environment) {
                self.mc.unsubscribe(id);
            }
        }
        for environment in online {
            if self.index_subscriptions.contains_key(&environment) {
                continue;
            }
            let me = self.me.clone();
            let stream = self.state.index(&environment);
            let from = environment.clone();
            let id = self.mc.subscribe(
                shape(&environment, INDEX_STREAM, &[]),
                Box::new(move |engine: &Engine, frame: &Frame| {
                    let frame = frame.clone();
                    let from = from.clone();
                    me.run_after(engine, move |c, engine| {
                        if c.state.receive_index(&from, &frame) {
                            c.follow(engine);
                        }
                    });
                }),
                Some(Box::new(move || {
                    stream
                        .try_borrow_mut()
                        .map(|mut s| s.subscribing().as_object().cloned().unwrap_or_default())
                        .unwrap_or_default()
                })),
            );
            self.index_subscriptions.insert(environment, id);
        }
        let generation = self.state.generation();
        let flow_environment = self.state.open_environment().to_owned();
        let flow_wanted =
            self.mc.is_ready() && !open.is_empty() && self.state.online(&flow_environment);
        if (!flow_wanted || self.followed != generation)
            && let Some(id) = self.flow_subscription.take()
        {
            self.mc.unsubscribe(id);
        }
        if flow_wanted && self.flow_subscription.is_none() {
            self.followed = generation;
            let me = self.me.clone();
            let stream = self.state.flow.clone();
            let kinds = flow_kinds(self.state.follows_runs());
            self.flow_subscription = Some(self.mc.subscribe(
                shape(&flow_environment, &flow_stream(&open), &kinds),
                Box::new(move |engine: &Engine, frame: &Frame| {
                    let frame = frame.clone();
                    me.run_after(engine, move |c, engine| {
                        // The MC never had the flow: it closes, and says why.
                        // Its machine out of reach is not that.
                        let never_had = (frame.get("t").and_then(Json::as_str) == Some("error")
                            && !unreachable(&frame)
                            && generation == c.state.generation()
                            && !c.state.open_id().is_empty())
                        .then(
                            || match frame.get("reason").and_then(Json::as_str).unwrap_or("") {
                                "" => "This flow is not on the MC.".to_owned(),
                                reason => reason.to_owned(),
                            },
                        );
                        if c.state.receive_flow(generation, &frame) {
                            c.follow(engine);
                        }
                        if let Some(message) = never_had {
                            c.state.answered("", Err(message.clone()));
                            toast_error(engine, &message);
                            c.publish(engine);
                        }
                    });
                }),
                Some(Box::new(move || {
                    stream
                        .try_borrow_mut()
                        .map(|mut s| s.subscribing().as_object().cloned().unwrap_or_default())
                        .unwrap_or_default()
                })),
            ));
        }
        let types = self.state.types_environment().to_owned();
        if index_wanted && self.state.online(&types) && !self.types_asked.contains(&types) {
            self.ask_types(&types);
        }
        self.publish(engine);
    }

    /// Asks `environment` for its node types: each machine has the plugins
    /// it runs.
    fn ask_types(&mut self, environment: &str) {
        self.types_asked.insert(environment.to_owned());
        let me = self.me.clone();
        let from = environment.to_owned();
        self.mc.call(
            environment,
            "flow.nodeTypes",
            json!({}),
            Box::new(move |engine: &Engine, result: Result<Json, McError>| {
                me.run(engine, move |c, engine| match result {
                    Ok(answer) => {
                        let types = answer
                            .get("nodeTypes")
                            .and_then(Json::as_array)
                            .cloned()
                            .unwrap_or_default();
                        c.state.set_node_types(&from, types);
                        c.publish(engine);
                    }
                    // Asked again with the next connection or page shown.
                    Err(_) => {
                        if !c.state.has_node_types(&from) {
                            c.types_asked.remove(&from);
                        }
                    }
                });
            }),
        );
    }

    /// Sends `method` with the open flow's id when the payload names none,
    /// to the machine that owns the flow (a new one's: the payload's, else
    /// this one).
    fn send(&mut self, engine: &Engine, method: &str, payload: &Json) {
        let mut payload = payload.clone();
        let token = str_of(&payload, "token").to_owned();
        let named_environment = str_of(&payload, "environmentId").to_owned();
        if let Some(map) = payload.as_object_mut() {
            map.remove("token");
            map.remove("environmentId");
            let named = map
                .get("flowId")
                .and_then(Value::as_str)
                .is_some_and(|id| !id.is_empty());
            if method != "flow.create" && !named {
                map.insert("flowId".into(), json!(self.state.open_id()));
            }
        }
        let flow_id = str_of(&payload, "flowId").to_owned();
        if flow_id.is_empty() && method != "flow.create" {
            // Answered like the MC's refusals, so whoever waits on the token hears.
            self.answered(engine, method, "", "", &token, Err(McError::new(NO_FLOW)));
            return;
        }
        let environment = match (named_environment.as_str(), method) {
            ("", "flow.create") => self.mc.environment(),
            ("", _) => self.environment_for(&Json::Null, &flow_id),
            (named, _) => named.to_owned(),
        };
        let method_owned = method.to_owned();
        let me = self.me.clone();
        let to = environment.clone();
        self.mc.call(
            &environment,
            method,
            payload,
            Box::new(move |engine: &Engine, result: Result<Json, McError>| {
                me.run(engine, move |c, engine| {
                    c.answered(engine, &method_owned, &to, &flow_id, &token, result);
                });
            }),
        );
    }

    fn answered(
        &mut self,
        engine: &Engine,
        method: &str,
        environment: &str,
        flow_id: &str,
        token: &str,
        result: Result<Json, McError>,
    ) {
        match result {
            Ok(answer) => {
                self.state.answered(token, Ok(answer.clone()));
                match method {
                    "flow.create" | "flow.duplicate" => {
                        let created = str_of(&answer, "flowId").to_owned();
                        self.open(engine, environment, &created, true);
                    }
                    "flow.delete"
                        if flow_id == self.state.open_id()
                            && environment == self.state.open_environment()
                            && self.state.close() =>
                    {
                        self.follow(engine);
                    }
                    _ => {}
                }
            }
            Err(e) => {
                let message = refusal(&e.message, &e.detail);
                self.state.answered(token, Err(message.clone()));
                toast_error(engine, &message);
            }
        }
        self.publish(engine);
    }

    fn ask_value(&mut self, engine: &Engine, payload: &Json) {
        let (run_id, node_id, port) = (
            str_of(payload, "runId").to_owned(),
            str_of(payload, "nodeId").to_owned(),
            str_of(payload, "port").to_owned(),
        );
        let flow_id = match str_of(payload, "flowId") {
            "" => self.state.open_id().to_owned(),
            id => id.to_owned(),
        };
        if run_id.is_empty() || node_id.is_empty() || port.is_empty() || flow_id.is_empty() {
            return;
        }
        self.state.value_asked(&run_id, &node_id, &port);
        self.publish(engine);
        let generation = self.state.generation();
        let me = self.me.clone();
        let environment = self.environment_for(payload, &flow_id);
        self.mc.call(
            &environment,
            "flow.run.value",
            json!({"flowId": flow_id, "runId": run_id, "nodeId": node_id, "port": port}),
            Box::new(move |engine: &Engine, result: Result<Json, McError>| {
                me.run(engine, move |c, engine| {
                    let result = result.map_err(|e| refusal(&e.message, &e.detail));
                    if c.state
                        .value_answered(generation, &run_id, &node_id, &port, result)
                    {
                        c.publish(engine);
                    }
                });
            }),
        );
    }

    fn publish(&self, engine: &Engine) {
        if self.active {
            self.bridge.publish(engine, KEY, self.state.json());
        }
    }
}
