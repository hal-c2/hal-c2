//! What the `flows` controller knows, apart from the MC and the engine: the
//! machines of the cluster, each one's `flows` index and the open flow's
//! `flow:<id>` stream (each a [`SpaceStream`]), each machine's node type
//! catalog, the value asked for, the last refusal and the answers to tokened
//! actions. [`FlowsState::json`] is the published `flows`.
//!
//! A flow lives on one machine, whose MC owns its documents: the flows are
//! every machine's index together, each row naming its machine. A machine
//! that goes offline keeps its copy, its rows unavailable until it is back.
//!
//! The open flow's subscription has a generation: [`FlowsState::open`] and
//! [`FlowsState::close`] start a new one, and a frame or answer from an
//! earlier one is dropped, so a flow switched away from never shows in the
//! one switched to.

use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};
use std::rc::Rc;

use serde_json::{Map, Value, json};

use crate::controllers::space::stream::{Entity, SpaceStream, sorted, text};
use crate::json::Json;
use crate::mc::Frame;

/// How many tokened answers are kept: the editor reads each soon after.
pub const REPLIES_KEPT: usize = 32;
pub const INDEX_STREAM: &str = "flows";

pub fn flow_stream(flow_id: &str) -> String {
    format!("flow:{flow_id}")
}

/// The `sub` shape for `stream`, narrowed to `kinds` when there are any.
pub fn shape(environment: &str, stream: &str, kinds: &[&str]) -> Json {
    let mut shape = json!({"type": "stream", "environment": environment, "stream": stream});
    if !kinds.is_empty() {
        let kinds: Map<String, Value> = kinds.iter().map(|k| ((*k).into(), json!({}))).collect();
        shape["kinds"] = Value::Object(kinds);
    }
    shape
}

/// The kinds an editor follows (its grants, for revoking them), plus
/// `flowRun` for a run overlay.
pub fn flow_kinds(runs: bool) -> Vec<&'static str> {
    let mut kinds = vec!["flowNode", "flowEdge", "flowGrant"];
    if runs {
        kinds.push("flowRun");
    }
    kinds
}

/// What a refusal says to the user: the MC's message, or for a refused
/// wire whose message is empty, why in plain words.
pub fn refusal(message: &str, detail: &Json) -> String {
    if !message.is_empty() {
        return message.to_owned();
    }
    match detail.get("reason").and_then(Json::as_str) {
        Some("cycle") => "That would make a loop.".into(),
        Some("type") => "Those sockets carry different kinds of value.".into(),
        Some("port") => "That socket is not on the node.".into(),
        Some("node") => "That node is not in this flow.".into(),
        _ => "The MC refused that.".into(),
    }
}

/// Whether an error frame says the stream's MC is out of reach, as the MC
/// says when a member goes down: what was had stays, unavailable.
pub fn unreachable(frame: &Frame) -> bool {
    frame.get("t").and_then(Value::as_str) == Some("error")
        && frame
            .get("reason")
            .and_then(Value::as_str)
            .is_some_and(|r| r.starts_with("MC unavailable"))
}

/// A machine of the cluster: its environment, what the user knows it as,
/// and whether its MC is online.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Machine {
    pub id: String,
    pub label: String,
    pub online: bool,
}

pub struct FlowsState {
    /// Each machine's `flows` index, by environment.
    indexes: BTreeMap<String, Rc<RefCell<SpaceStream>>>,
    pub flow: Rc<RefCell<SpaceStream>>,
    /// This machine first.
    machines: Vec<Machine>,
    /// The open flow's machine and id, "" for none.
    open_environment: String,
    open: String,
    /// Whether the index has listed the open flow: one just created may
    /// open before it does.
    listed: bool,
    runs: bool,
    generation: u64,
    /// Each machine's node types, by environment.
    node_types: BTreeMap<String, Vec<Json>>,
    value: Json,
    error: String,
    replies: VecDeque<(String, Json)>,
}

impl Default for FlowsState {
    fn default() -> Self {
        FlowsState {
            indexes: BTreeMap::new(),
            flow: Rc::new(RefCell::new(SpaceStream::new())),
            machines: Vec::new(),
            open_environment: String::new(),
            open: String::new(),
            listed: false,
            runs: false,
            generation: 0,
            node_types: BTreeMap::new(),
            value: Json::Null,
            error: String::new(),
            replies: VecDeque::new(),
        }
    }
}

impl FlowsState {
    pub fn open_id(&self) -> &str {
        &self.open
    }

    /// The open flow's machine, "" for none.
    pub fn open_environment(&self) -> &str {
        &self.open_environment
    }

    pub fn machines(&self) -> &[Machine] {
        &self.machines
    }

    /// This machine's environment, "" before it is known.
    pub fn own(&self) -> &str {
        self.machines.first().map_or("", |m| m.id.as_str())
    }

    pub fn online(&self, environment: &str) -> bool {
        self.machines
            .iter()
            .any(|m| m.id == environment && m.online)
    }

    /// The machines, this one first; true when they changed. A machine that
    /// left the cluster takes its flows with it (one offline keeps them),
    /// and its open flow closes.
    pub fn set_machines(&mut self, machines: Vec<Machine>) -> bool {
        if machines == self.machines {
            return false;
        }
        self.indexes
            .retain(|id, _| machines.iter().any(|m| &m.id == id));
        self.node_types
            .retain(|id, _| machines.iter().any(|m| &m.id == id));
        let left = !machines.iter().any(|m| m.id == self.open_environment);
        self.machines = machines;
        if left {
            self.close();
        }
        true
    }

    /// `environment`'s index, made on first asking.
    pub fn index(&mut self, environment: &str) -> Rc<RefCell<SpaceStream>> {
        self.indexes
            .entry(environment.to_owned())
            .or_insert_with(|| Rc::new(RefCell::new(SpaceStream::new())))
            .clone()
    }

    /// The machine whose index lists `flow_id` (ids are unique across
    /// machines), else the open flow's when it is that one.
    pub fn environment_of(&self, flow_id: &str) -> Option<String> {
        if !flow_id.is_empty() && flow_id == self.open {
            return Some(self.open_environment.clone());
        }
        self.indexes
            .iter()
            .find(|(_, index)| index.borrow().has("flow", flow_id))
            .map(|(id, _)| id.clone())
    }

    pub fn follows_runs(&self) -> bool {
        self.runs
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Opens `flow_id` on `environment`; true when its subscription is to
    /// be made again (another flow, or the run kinds changed).
    pub fn open(&mut self, environment: &str, flow_id: &str, runs: bool) -> bool {
        if flow_id.is_empty() || environment.is_empty() {
            return false;
        }
        if self.open == flow_id && self.open_environment == environment && self.runs == runs {
            return false;
        }
        // Another flow, or the same with other kinds: the copy is of the
        // old view, and a value asked in it would be answered to a
        // generation that is gone.
        self.flow.borrow_mut().clear();
        self.value = Json::Null;
        self.open = flow_id.to_owned();
        self.open_environment = environment.to_owned();
        self.listed = self.index(environment).borrow().has("flow", flow_id);
        self.runs = runs;
        self.generation += 1;
        true
    }

    /// Closes the open flow; true when one was open.
    pub fn close(&mut self) -> bool {
        if self.open.is_empty() {
            return false;
        }
        self.open.clear();
        self.open_environment.clear();
        self.runs = false;
        self.flow.borrow_mut().clear();
        self.value = Json::Null;
        self.generation += 1;
        true
    }

    /// A frame of `environment`'s `flows` index; true when what is
    /// published changed. The open flow going from its index (deleted here
    /// or elsewhere) closes it.
    pub fn receive_index(&mut self, environment: &str, frame: &Frame) -> bool {
        let index = self.index(environment);
        let changed = index.borrow_mut().receive(frame);
        if changed && environment == self.open_environment && !self.open.is_empty() {
            let listed = index.borrow().has("flow", &self.open);
            if listed {
                self.listed = true;
            } else if self.listed {
                self.close();
            }
        }
        changed
    }

    /// A frame of the open flow's stream from subscription `generation`.
    /// Its machine going out of reach keeps the copy, to be followed again
    /// when it is back.
    pub fn receive_flow(&mut self, generation: u64, frame: &Frame) -> bool {
        if generation != self.generation || self.open.is_empty() || unreachable(frame) {
            return false;
        }
        let t = frame.get("t").and_then(Value::as_str).unwrap_or("");
        if t == "error" || t == "end" {
            return self.close();
        }
        self.flow.borrow_mut().receive(frame)
    }

    pub fn set_node_types(&mut self, environment: &str, node_types: Vec<Json>) {
        self.node_types.insert(environment.to_owned(), node_types);
    }

    pub fn has_node_types(&self, environment: &str) -> bool {
        self.node_types
            .get(environment)
            .is_some_and(|t| !t.is_empty())
    }

    /// The machine whose node types the editor offers: the open flow's,
    /// else this one's.
    pub fn types_environment(&self) -> &str {
        if self.open.is_empty() {
            self.own()
        } else {
            &self.open_environment
        }
    }

    /// `entity` with its machine named: `environmentId`,
    /// `environmentLabel`, and `available` while its MC is online.
    fn on_machine(&self, environment: &str, mut entity: Entity) -> Entity {
        let machine = self.machines.iter().find(|m| m.id == environment);
        entity.insert("environmentId".into(), json!(environment));
        entity.insert(
            "environmentLabel".into(),
            json!(machine.map_or(environment, |m| m.label.as_str())),
        );
        entity.insert("available".into(), json!(machine.is_some_and(|m| m.online)));
        entity
    }

    /// An action's answer: a success clears the last refusal, a refusal
    /// becomes it; either is kept under `token` when there is one.
    pub fn answered(&mut self, token: &str, result: Result<Json, String>) {
        let reply = match &result {
            Ok(value) => json!({"result": value, "error": null}),
            Err(message) => json!({"result": null, "error": message}),
        };
        match result {
            Ok(_) => self.error.clear(),
            Err(message) => self.error = message,
        }
        if token.is_empty() {
            return;
        }
        self.replies.retain(|(t, _)| t != token);
        self.replies.push_back((token.to_owned(), reply));
        while self.replies.len() > REPLIES_KEPT {
            self.replies.pop_front();
        }
    }

    pub fn error(&self) -> &str {
        &self.error
    }

    /// A value asked for: loading until [`FlowsState::value_answered`].
    pub fn value_asked(&mut self, run_id: &str, node_id: &str, port: &str) {
        self.value = json!({"runId": run_id, "nodeId": node_id, "port": port,
            "type": null, "value": null, "loading": true, "error": ""});
    }

    /// The answer to a value asked for in `generation`; dropped when the
    /// value shown is another's by now.
    pub fn value_answered(
        &mut self,
        generation: u64,
        run_id: &str,
        node_id: &str,
        port: &str,
        result: Result<Json, String>,
    ) -> bool {
        let same = generation == self.generation
            && self.value.get("runId").and_then(Value::as_str) == Some(run_id)
            && self.value.get("nodeId").and_then(Value::as_str) == Some(node_id)
            && self.value.get("port").and_then(Value::as_str) == Some(port);
        if !same {
            return false;
        }
        self.value["loading"] = json!(false);
        match result {
            Ok(answer) => {
                self.value["type"] = answer.get("type").cloned().unwrap_or(Json::Null);
                self.value["value"] = answer.get("value").cloned().unwrap_or(Json::Null);
            }
            Err(message) => self.value["error"] = json!(message),
        }
        true
    }

    pub fn clear_value(&mut self) -> bool {
        !std::mem::replace(&mut self.value, Json::Null).is_null()
    }

    /// Every machine's flows, each naming its machine, by name then id.
    pub fn flows(&self) -> Vec<Entity> {
        let mut flows = Vec::new();
        for machine in &self.machines {
            if let Some(index) = self.indexes.get(&machine.id) {
                for flow in index.borrow().of("flow").values() {
                    flows.push(self.on_machine(&machine.id, flow.clone()));
                }
            }
        }
        sorted(flows, "name")
    }

    /// The open flow's runs, newest first.
    pub fn runs(&self) -> Vec<Entity> {
        let mut runs: Vec<Entity> = self.flow.borrow().of("flowRun").values().cloned().collect();
        runs.sort_by(|a, b| {
            text(b, "startedAt")
                .cmp(&text(a, "startedAt"))
                .then_with(|| text(b, "id").cmp(&text(a, "id")))
        });
        runs
    }

    /// Whether this machine's list is still to come: until it has, an empty
    /// list does not mean there are no flows.
    pub fn listing(&self) -> bool {
        self.indexes
            .get(self.own())
            .is_none_or(|index| !index.borrow().has_copy())
    }

    fn shown(&self, kind: &str) -> Vec<Json> {
        let visible: Vec<Entity> = self
            .flow
            .borrow()
            .of(kind)
            .values()
            .filter(|e| e.get("hidden").and_then(Value::as_bool) != Some(true))
            .cloned()
            .collect();
        sorted(visible, "id")
            .into_iter()
            .map(Value::Object)
            .collect()
    }

    pub fn json(&self) -> Json {
        let flows: Vec<Json> = self.flows().into_iter().map(Value::Object).collect();
        let open = !self.open.is_empty();
        let flow = self
            .indexes
            .get(&self.open_environment)
            .filter(|_| open)
            .and_then(|index| index.borrow().of("flow").get(&self.open).cloned())
            .map_or(Json::Null, |f| {
                Value::Object(self.on_machine(&self.open_environment, f))
            });
        let machines: Vec<Json> = self
            .machines
            .iter()
            .enumerate()
            .map(|(i, m)| json!({"id": m.id, "label": m.label, "online": m.online, "own": i == 0}))
            .collect();
        let runs: Vec<Json> = if open {
            self.runs().into_iter().map(Value::Object).collect()
        } else {
            Vec::new()
        };
        let replies: Map<String, Value> = self.replies.iter().cloned().collect();
        json!({
            "flows": flows,
            "listing": self.listing(),
            "openFlowId": self.open,
            "openEnvironmentId": self.open_environment,
            "machines": machines,
            "flow": flow,
            "loading": open && !self.flow.borrow().has_copy(),
            "nodes": if open { self.shown("flowNode") } else { Vec::new() },
            "edges": if open { self.shown("flowEdge") } else { Vec::new() },
            "grants": if open { self.shown("flowGrant") } else { Vec::new() },
            "run": runs.first().cloned().unwrap_or(Json::Null),
            "runs": runs,
            "nodeTypes": self.node_types.get(self.types_environment()).cloned().unwrap_or_default(),
            "value": self.value,
            "error": self.error,
            "followsRuns": open && self.runs,
            "replies": replies,
        })
    }
}
