//! What the `flows` controller knows, apart from the MC and the engine: the
//! `flows` index and the open flow's `flow:<id>` stream (each a
//! [`SpaceStream`]), the node type catalog, the value asked for, the last
//! refusal and the answers to tokened actions. [`FlowsState::json`] is the
//! published `flows`.
//!
//! The open flow's subscription has a generation: [`FlowsState::open`] and
//! [`FlowsState::close`] start a new one, and a frame or answer from an
//! earlier one is dropped, so a flow switched away from never shows in the
//! one switched to.

use std::cell::RefCell;
use std::collections::VecDeque;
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

pub struct FlowsState {
    pub index: Rc<RefCell<SpaceStream>>,
    pub flow: Rc<RefCell<SpaceStream>>,
    /// The open flow, "" for none.
    open: String,
    /// Whether the index has listed the open flow: one just created may
    /// open before it does.
    listed: bool,
    runs: bool,
    generation: u64,
    node_types: Vec<Json>,
    value: Json,
    error: String,
    replies: VecDeque<(String, Json)>,
}

impl Default for FlowsState {
    fn default() -> Self {
        FlowsState {
            index: Rc::new(RefCell::new(SpaceStream::new())),
            flow: Rc::new(RefCell::new(SpaceStream::new())),
            open: String::new(),
            listed: false,
            runs: false,
            generation: 0,
            node_types: Vec::new(),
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

    pub fn follows_runs(&self) -> bool {
        self.runs
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Opens `flow_id`; true when its subscription is to be made again
    /// (another flow, or the run kinds changed).
    pub fn open(&mut self, flow_id: &str, runs: bool) -> bool {
        if flow_id.is_empty() {
            return false;
        }
        if self.open == flow_id && self.runs == runs {
            return false;
        }
        // Another flow, or the same with other kinds: the copy is of the
        // old view, and a value asked in it would be answered to a
        // generation that is gone.
        self.flow.borrow_mut().clear();
        self.value = Json::Null;
        self.open = flow_id.to_owned();
        self.listed = self.index.borrow().has("flow", flow_id);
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
        self.runs = false;
        self.flow.borrow_mut().clear();
        self.value = Json::Null;
        self.generation += 1;
        true
    }

    /// A frame of the `flows` index; true when what is published changed.
    /// The open flow going from the index (deleted here or elsewhere)
    /// closes it.
    pub fn receive_index(&mut self, frame: &Frame) -> bool {
        let changed = self.index.borrow_mut().receive(frame);
        if changed && !self.open.is_empty() {
            let listed = self.index.borrow().has("flow", &self.open);
            if listed {
                self.listed = true;
            } else if self.listed {
                self.close();
            }
        }
        changed
    }

    /// A frame of the open flow's stream from subscription `generation`.
    pub fn receive_flow(&mut self, generation: u64, frame: &Frame) -> bool {
        if generation != self.generation || self.open.is_empty() {
            return false;
        }
        let t = frame.get("t").and_then(Value::as_str).unwrap_or("");
        if t == "error" || t == "end" {
            return self.close();
        }
        self.flow.borrow_mut().receive(frame)
    }

    pub fn set_node_types(&mut self, node_types: Vec<Json>) {
        self.node_types = node_types;
    }

    pub fn has_node_types(&self) -> bool {
        !self.node_types.is_empty()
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

    /// The flows, by name then id.
    pub fn flows(&self) -> Vec<Entity> {
        sorted(
            self.index.borrow().of("flow").values().cloned().collect(),
            "name",
        )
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
        let flow = if open {
            let index = self.index.borrow();
            index
                .of("flow")
                .get(&self.open)
                .cloned()
                .map_or(Json::Null, Value::Object)
        } else {
            Json::Null
        };
        let runs: Vec<Json> = if open {
            self.runs().into_iter().map(Value::Object).collect()
        } else {
            Vec::new()
        };
        let replies: Map<String, Value> = self.replies.iter().cloned().collect();
        json!({
            "flows": flows,
            "openFlowId": self.open,
            "flow": flow,
            "loading": open && !self.flow.borrow().has_copy(),
            "nodes": if open { self.shown("flowNode") } else { Vec::new() },
            "edges": if open { self.shown("flowEdge") } else { Vec::new() },
            "grants": if open { self.shown("flowGrant") } else { Vec::new() },
            "run": runs.first().cloned().unwrap_or(Json::Null),
            "runs": runs,
            "nodeTypes": self.node_types,
            "value": self.value,
            "error": self.error,
            "followsRuns": open && self.runs,
            "replies": replies,
        })
    }
}
