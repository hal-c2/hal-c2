//! What the `flows` controller follows and says (`flows` published state,
//! features/flows/) as a state machine over what moves it, against a fake
//! MC that serves the streams and answers the calls (ported from
//! mobile-qt's `tst_FlowsProp`): the flows route opening and closing, a flow
//! opened with or without its runs, closed, made, switched on or off and
//! deleted (named, or the open one by default), another client editing or
//! deleting one, a flow that is not on the MC opened, and the connection
//! going and coming back.
//!
//! After each step, while connected, the MC has one subscription to the
//! `flows` index while the route is open or a flow is, and one to the open
//! flow's stream (with `flowRun` only when its runs are followed), and none
//! to any other flow (offline the shell may still hold the ones it had, never
//! more). What the controller says is the MC's: the flows it has, the open
//! flow's nodes and edges as last edited, its runs when followed, the last
//! refusal until a success, and each token's answer. The node type catalog is
//! asked once per connection that wants it.

use std::collections::{BTreeMap, HashSet};

use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::{Value, json};

use crate::Hub;

const FIRST_FLOWS: [&str; 2] = ["flow-a", "flow-b"];
/// A flow no MC has: opening it is refused.
const GONE: &str = "flow-gone";
const TOKENS: [&str; 3] = ["", "t1", "t2"];
const NOT_CONNECTED: &str = "not connected";
const OPEN_FIRST: &str = "Open a flow first.";

fn not_found(flow: &str) -> String {
    format!("No flow {flow}")
}

#[derive(Clone, Debug)]
enum Op {
    SetRoute(bool),
    OpenFlow {
        flow: usize,
        runs: bool,
    },
    CloseFlow,
    Create {
        token: usize,
    },
    SetEnabled {
        named: usize,
        enabled: bool,
        token: usize,
    },
    Delete {
        named: usize,
        token: usize,
        end_first: bool,
    },
    EditElsewhere {
        flow: usize,
    },
    DeleteElsewhere {
        flow: usize,
    },
    GoOffline,
    GoOnline,
}

/// `named` and `flow` index the flows the model has (and [`GONE`] past
/// them); 0 names none for the actions on the open flow by default.
fn ops() -> impl Strategy<Value = Vec<Op>> {
    let op = prop_oneof![
        2 => any::<bool>().prop_map(Op::SetRoute),
        3 => (0..8usize, any::<bool>()).prop_map(|(flow, runs)| Op::OpenFlow { flow, runs }),
        1 => Just(Op::CloseFlow),
        2 => (0..TOKENS.len()).prop_map(|token| Op::Create { token }),
        2 => (0..8usize, any::<bool>(), 0..TOKENS.len())
            .prop_map(|(named, enabled, token)| Op::SetEnabled { named, enabled, token }),
        2 => (0..8usize, 0..TOKENS.len(), any::<bool>())
            .prop_map(|(named, token, end_first)| Op::Delete { named, token, end_first }),
        2 => (0..8usize).prop_map(|flow| Op::EditElsewhere { flow }),
        1 => (0..8usize).prop_map(|flow| Op::DeleteElsewhere { flow }),
        1 => Just(Op::GoOffline),
        1 => Just(Op::GoOnline),
    ];
    prop::collection::vec(op, 1..40)
}

struct Model {
    route: bool,
    ready: bool,
    /// On the MC, oldest first.
    flows: Vec<String>,
    revision: BTreeMap<String, u32>,
    made: u32,
    open: String,
    runs: bool,
    error: String,
    /// Each token's answer: "" for a success, else the refusal.
    replies: BTreeMap<String, String>,
    /// flow.nodeTypes asked, and whether this connection has asked it.
    asks: usize,
    asked: bool,
}

impl Model {
    fn new() -> Model {
        Model {
            route: false,
            ready: true,
            flows: FIRST_FLOWS.iter().map(|f| (*f).to_owned()).collect(),
            revision: BTreeMap::new(),
            made: 0,
            open: String::new(),
            runs: true,
            error: String::new(),
            replies: BTreeMap::new(),
            asks: 0,
            asked: false,
        }
    }

    /// The catalog is wanted while anything flows is shown.
    fn settle(&mut self) {
        if self.ready && (self.route || !self.open.is_empty()) && !self.asked {
            self.asked = true;
            self.asks += 1;
        }
    }

    fn answer(&mut self, token: &str, refused: &str) {
        if !token.is_empty() {
            self.replies.insert(token.to_owned(), refused.to_owned());
        }
    }

    /// A call to the MC: refused offline, else by `on_mc` (the refusal, or "").
    fn called(&mut self, token: &str, on_mc: impl FnOnce(&mut Model) -> String) {
        let refused = if self.ready {
            on_mc(self)
        } else {
            NOT_CONNECTED.to_owned()
        };
        self.error = refused.clone();
        self.answer(token, &refused);
    }

    /// A flow named by index: the model's flows, then [`GONE`]; none for 0
    /// past the flows' end.
    fn named(&self, index: usize) -> Option<String> {
        let all: Vec<&str> = self
            .flows
            .iter()
            .map(String::as_str)
            .chain([GONE])
            .collect();
        // The first slot of every eight names none: the open one by default.
        if index == 0 {
            None
        } else {
            Some(all[(index - 1) % all.len()].to_owned())
        }
    }

    /// An action on one flow: the open one, or the one it names.
    fn on_flow(
        &mut self,
        named: &Option<String>,
        token: &str,
        done: impl FnOnce(&mut Model, &str),
    ) {
        let flow = named.clone().unwrap_or_else(|| self.open.clone());
        if flow.is_empty() {
            self.error = OPEN_FIRST.to_owned();
            self.answer(token, OPEN_FIRST);
            return;
        }
        self.called(token, |m| {
            if !m.flows.contains(&flow) {
                return not_found(&flow);
            }
            done(m, &flow);
            String::new()
        });
    }
}

/// The MC the controller talks to, and the hub it runs in.
struct Sut {
    hub: Hub,
    /// The MC's flows, oldest first.
    flows: Vec<String>,
    revision: BTreeMap<String, u32>,
    made: u32,
    asks: usize,
    /// Each stream's offset.
    seq: BTreeMap<String, i64>,
    /// Whether a deleted flow's stream ends before the delete is answered.
    end_first: bool,
    ready: bool,
    /// The subscriptions already answered with the stream.
    served: HashSet<u64>,
}

/// A stream the controller follows (the shell follows others too).
fn is_flows(stream: &str) -> bool {
    stream == "flows" || stream.starts_with("flow:")
}

fn flow_entity(id: &str) -> Value {
    json!({"id": id, "name": id, "enabled": true, "concurrency": 1,
           "owner": {"type": "user"}, "held": null,
           "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-01T10:00:00Z"})
}

fn node_entity(flow: &str, id: &str, revision: u32, hidden: bool) -> Value {
    json!({"id": id, "flowId": flow, "type": "core.note", "label": null,
           "config": {"rev": revision}, "position": {"x": 0, "y": 0},
           "collapsed": false, "origin": "user", "overrides": [], "hidden": hidden})
}

impl Sut {
    fn new() -> Sut {
        let hub = Hub::new();
        hub.mc.set_ready(&hub.engine, true);
        Sut {
            hub,
            flows: FIRST_FLOWS.iter().map(|f| (*f).to_owned()).collect(),
            revision: BTreeMap::new(),
            made: 0,
            asks: 0,
            seq: BTreeMap::new(),
            end_first: false,
            ready: true,
            served: HashSet::new(),
        }
    }

    fn rows(&self, stream: &str, runs: bool) -> Vec<Value> {
        if stream == "flows" {
            return self
                .flows
                .iter()
                .map(|f| json!(["flow", f, flow_entity(f)]))
                .collect();
        }
        let flow = &stream["flow:".len()..];
        let mut rows = vec![
            json!([
                "flowNode",
                "node-1",
                node_entity(
                    flow,
                    "node-1",
                    self.revision.get(flow).copied().unwrap_or(0),
                    false
                )
            ]),
            json!(["flowNode", "node-2", node_entity(flow, "node-2", 0, true)]),
            json!(["flowEdge", "edge-1", {
                "id": "edge-1", "flowId": flow,
                "from": {"nodeId": "node-1", "port": "out"},
                "to": {"nodeId": "node-1", "port": "in"},
                "origin": "user", "hidden": false}]),
        ];
        if runs {
            rows.push(json!(["flowRun", "run-1", {
                "id": "run-1", "flowId": flow, "status": "succeeded",
                "startedAt": "2026-12-01T10:00:00Z", "endedAt": null, "error": null,
                "nodes": {}}]));
        }
        rows
    }

    /// Answers each subscription not answered yet, with the stream's whole
    /// copy; a flow the MC lacks is an error.
    fn serve(&mut self) -> bool {
        let mut moved = false;
        for (id, shape) in self.hub.mc.subscriptions() {
            let stream = shape["stream"].as_str().unwrap_or("").to_owned();
            if !is_flows(&stream) || !self.served.insert(id.0) {
                continue;
            }
            moved = true;
            if let Some(flow) = stream.strip_prefix("flow:")
                && !self.flows.iter().any(|f| f == flow)
            {
                let frame = json!({"t": "error", "reason": not_found(flow)});
                self.hub.mc.frame_to(&self.hub.engine, id, frame);
                continue;
            }
            let runs = shape["kinds"].get("flowRun").is_some();
            let at = self.seq.get(&stream).copied().unwrap_or(0);
            let snapshot = json!({"t": "snapshot", "offset": at, "part": 0, "done": true,
                "rows": self.rows(&stream, runs), "handle": format!("h-{stream}")});
            self.hub.mc.frame_to(&self.hub.engine, id, snapshot);
            let live = json!({"t": "live", "offset": at});
            self.hub.mc.frame_to(&self.hub.engine, id, live);
        }
        moved
    }

    /// One event on `stream`, to each of its subscribers.
    fn emit(&mut self, stream: &str, kind: &str, id: &str, patch: Value) {
        let at = {
            let at = self.seq.entry(stream.to_owned()).or_insert(0);
            *at += 1;
            *at
        };
        let frame = json!({"t": "events", "offset": at, "events": [[at, kind, id, patch]]});
        let stream = stream.to_owned();
        self.hub.mc.frame_where(
            &self.hub.engine,
            move |shape| shape["stream"].as_str() == Some(&stream),
            frame,
        );
    }

    fn edit(&mut self, flow: &str) {
        let rev = {
            let rev = self.revision.entry(flow.to_owned()).or_insert(0);
            *rev += 1;
            *rev
        };
        self.emit(
            &format!("flow:{flow}"),
            "flowNode",
            "node-1",
            json!({"s": {"config": {"rev": rev}}}),
        );
    }

    fn remove(&mut self, flow: &str) {
        self.flows.retain(|f| f != flow);
        self.emit("flows", "flow", flow, json!({"d": true}));
        let stream = format!("flow:{flow}");
        let ending: Vec<_> = self
            .hub
            .mc
            .subscriptions()
            .into_iter()
            .filter(|(_, shape)| shape["stream"].as_str() == Some(&stream))
            .collect();
        for (id, _) in ending {
            self.hub
                .mc
                .frame_to(&self.hub.engine, id, json!({"t": "end"}));
            // The MC forgets it; the shell may still hold the handle.
            self.served.insert(id.0);
        }
    }

    fn answer(&mut self, index: usize) {
        let (_, method, payload) = self.hub.mc.calls.borrow()[index].clone();
        let engine = &self.hub.engine.clone();
        let flow = payload["flowId"].as_str().unwrap_or("").to_owned();
        if !self.ready {
            self.hub
                .mc
                .reply(engine, index, Err(McError::new(NOT_CONNECTED)));
            return;
        }
        match method.as_str() {
            "flow.nodeTypes" => {
                self.asks += 1;
                self.hub.mc.reply(
                    engine,
                    index,
                    Ok(json!({"nodeTypes": [{"type": "core.note"}]})),
                );
            }
            "flow.create" => {
                self.made += 1;
                let id = format!("flow-n{}", self.made);
                self.flows.push(id.clone());
                self.emit(
                    "flows",
                    "flow",
                    &id,
                    json!({"d": true, "s": flow_entity(&id)}),
                );
                self.hub.mc.reply(engine, index, Ok(json!({"flowId": id})));
            }
            _ if !self.flows.contains(&flow) => {
                let detail = json!({"_tag": "FlowNotFound", "message": not_found(&flow)});
                let mut error = McError::new(not_found(&flow));
                error.detail = detail;
                self.hub.mc.reply(engine, index, Err(error));
            }
            "flow.delete" => {
                if self.end_first {
                    self.remove(&flow);
                }
                self.hub.mc.reply(engine, index, Ok(json!({})));
                if !self.end_first {
                    self.remove(&flow);
                }
            }
            _ => {
                self.hub.mc.reply(engine, index, Ok(json!({})));
            }
        }
    }

    /// The MC does everything it has been asked until nothing is left.
    fn pump(&mut self) {
        loop {
            self.hub.advance(0);
            let mut moved = self.serve();
            let calls = self.hub.mc.calls.borrow().len();
            for index in 0..calls {
                if self.hub.mc.is_pending(index) {
                    self.answer(index);
                    moved = true;
                }
            }
            if !moved {
                break;
            }
        }
    }

    fn streams(&self) -> Vec<String> {
        let mut streams: Vec<String> = self
            .hub
            .mc
            .subscriptions()
            .iter()
            .filter(|(_, shape)| is_flows(shape["stream"].as_str().unwrap_or("")))
            .map(|(_, shape)| {
                let runs = shape["kinds"].get("flowRun").is_some();
                format!(
                    "{}{}",
                    shape["stream"].as_str().unwrap_or(""),
                    if runs { "+runs" } else { "" }
                )
            })
            .collect();
        streams.sort();
        streams
    }

    fn ids(list: &Value) -> Vec<String> {
        list.as_array()
            .map(|a| {
                a.iter()
                    .map(|e| e["id"].as_str().unwrap_or("").to_owned())
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Holds what the controller says to the model.
    fn check(&mut self, model: &Model) -> Result<(), TestCaseError> {
        self.pump();
        let mut wanted: Vec<String> = Vec::new();
        if model.route || !model.open.is_empty() {
            wanted.push("flows".into());
        }
        if !model.open.is_empty() {
            let runs = if model.runs { "+runs" } else { "" };
            wanted.push(format!("flow:{}{runs}", model.open));
        }
        wanted.sort();
        let streams = self.streams();
        if model.ready {
            prop_assert_eq!(&streams, &wanted);
        } else {
            // Offline the shell may hold what it had, and never more.
            for stream in &streams {
                prop_assert!(wanted.contains(stream), "{stream} followed offline");
            }
            let mut unique = streams.clone();
            unique.dedup();
            prop_assert_eq!(unique.len(), streams.len());
        }
        prop_assert_eq!(self.asks, model.asks);
        let now = self.hub.published("flows");
        prop_assert_eq!(
            now["openFlowId"].as_str().unwrap_or(""),
            model.open.as_str()
        );
        prop_assert_eq!(now["error"].as_str().unwrap_or(""), model.error.as_str());
        let said: BTreeMap<String, String> = now["replies"]
            .as_object()
            .map(|all| {
                all.iter()
                    .map(|(token, reply)| {
                        (
                            token.clone(),
                            reply["error"].as_str().unwrap_or("").to_owned(),
                        )
                    })
                    .collect()
            })
            .unwrap_or_default();
        prop_assert_eq!(&said, &model.replies);
        if model.ready && !model.open.is_empty() {
            prop_assert_eq!(now["loading"].as_bool(), Some(false));
            prop_assert_eq!(Sut::ids(&now["nodes"]), vec!["node-1".to_owned()]);
            prop_assert_eq!(
                now["nodes"][0]["config"]["rev"].as_u64(),
                Some(u64::from(
                    model.revision.get(&model.open).copied().unwrap_or(0)
                ))
            );
            prop_assert_eq!(Sut::ids(&now["edges"]), vec!["edge-1".to_owned()]);
            let runs = if model.runs {
                vec!["run-1".to_owned()]
            } else {
                Vec::new()
            };
            prop_assert_eq!(Sut::ids(&now["runs"]), runs);
            prop_assert_eq!(
                now["flow"]["id"].as_str().unwrap_or(""),
                model.open.as_str()
            );
        }
        if model.ready && (model.route || !model.open.is_empty()) {
            let mut shown = Sut::ids(&now["flows"]);
            shown.sort();
            let mut flows = model.flows.clone();
            flows.sort();
            prop_assert_eq!(shown, flows);
        }
        if model.open.is_empty() {
            prop_assert!(now["nodes"].as_array().is_none_or(Vec::is_empty));
            prop_assert_eq!(now["followsRuns"].as_bool(), Some(false));
        } else {
            prop_assert_eq!(now["followsRuns"].as_bool(), Some(model.runs));
        }
        if model.asks > 0 && model.ready {
            prop_assert!(!now["nodeTypes"].as_array().is_none_or(Vec::is_empty));
        }
        Ok(())
    }

    fn payload(named: &Option<String>, token: &str) -> Value {
        let mut payload = json!({});
        if let Some(named) = named {
            payload["flowId"] = json!(named);
        }
        if !token.is_empty() {
            payload["token"] = json!(token);
        }
        payload
    }
}

fn step(sut: &mut Sut, model: &mut Model, op: &Op) {
    match op {
        Op::SetRoute(open) => {
            model.route = *open;
            model.settle();
            let route = if *open { Route::Flows } else { Route::Usage };
            sut.hub
                .with_controller::<Navigation, _>(|n, engine| n.open(engine, route));
        }
        Op::OpenFlow { flow, runs } => {
            let flows: Vec<String> = model
                .flows
                .iter()
                .cloned()
                .chain([GONE.to_owned()])
                .collect();
            let flow = flows[flow % flows.len()].clone();
            model.open = flow.clone();
            model.runs = *runs;
            // The catalog is asked as the flow opens, before the MC refuses it.
            model.settle();
            if model.ready && !model.flows.contains(&flow) {
                model.open.clear();
                model.error = not_found(&flow);
            }
            sut.hub
                .dispatch("flow.open", json!({"flowId": flow, "runs": runs}));
        }
        Op::CloseFlow => {
            model.open.clear();
            model.settle();
            sut.hub.dispatch("flow.close", json!({}));
        }
        Op::Create { token } => {
            let token = TOKENS[*token];
            let mut made = None;
            model.called(token, |m| {
                m.made += 1;
                let id = format!("flow-n{}", m.made);
                m.flows.push(id.clone());
                made = Some(id);
                String::new()
            });
            if let Some(id) = made {
                model.open = id;
                model.runs = true;
            }
            model.settle();
            let mut payload = json!({"name": "New flow"});
            if !token.is_empty() {
                payload["token"] = json!(token);
            }
            sut.hub.dispatch("flow.create", payload);
        }
        Op::SetEnabled {
            named,
            enabled,
            token,
        } => {
            let named = model.named(*named);
            let token = TOKENS[*token];
            model.on_flow(&named, token, |_, _| {});
            model.settle();
            let mut payload = Sut::payload(&named, token);
            payload["enabled"] = json!(enabled);
            sut.hub.dispatch("flow.setEnabled", payload);
        }
        Op::Delete {
            named,
            token,
            end_first,
        } => {
            let named = model.named(*named);
            let token = TOKENS[*token];
            model.on_flow(&named, token, |m, flow| {
                m.flows.retain(|f| f != flow);
                if m.open == flow {
                    m.open.clear();
                }
            });
            model.settle();
            sut.end_first = *end_first;
            sut.hub.dispatch("flow.delete", Sut::payload(&named, token));
        }
        Op::EditElsewhere { flow } => {
            if !model.ready || model.flows.is_empty() {
                return;
            }
            let flow = model.flows[flow % model.flows.len()].clone();
            *model.revision.entry(flow.clone()).or_insert(0) += 1;
            sut.edit(&flow);
        }
        Op::DeleteElsewhere { flow } => {
            if !model.ready || model.flows.is_empty() {
                return;
            }
            let flow = model.flows[flow % model.flows.len()].clone();
            model.flows.retain(|f| *f != flow);
            if model.open == flow {
                model.open.clear();
            }
            model.settle();
            sut.remove(&flow);
        }
        Op::GoOffline => {
            if !model.ready {
                return;
            }
            model.ready = false;
            model.asked = false;
            sut.ready = false;
            sut.hub.mc.set_ready(&sut.hub.engine, false);
        }
        Op::GoOnline => {
            if model.ready {
                return;
            }
            model.ready = true;
            model.settle();
            // A flow opened offline that the MC does not have is refused on
            // the way back.
            if !model.open.is_empty() && !model.flows.contains(&model.open) {
                model.error = not_found(&model.open);
                model.open.clear();
            }
            sut.ready = true;
            // The connection starts the streams again.
            sut.served.clear();
            sut.hub.mc.set_ready(&sut.hub.engine, true);
        }
    }
}

/// A shell with no shell store (no MC origin) still lists this machine,
/// which it knows from the connection, and follows its index once the route
/// opens (the property's first step, which found the store was needed).
#[test]
fn this_machine_s_flows_are_followed_without_a_shell_store() {
    let mut sut = Sut::new();
    sut.pump();
    sut.hub
        .with_controller::<Navigation, _>(|n, engine| n.open(engine, Route::Flows));
    sut.pump();
    let index: Vec<Value> = sut
        .hub
        .mc
        .subscriptions()
        .into_iter()
        .map(|(_, shape)| shape)
        .filter(|shape| shape["stream"] == "flows")
        .collect();
    assert_eq!(index.len(), 1, "{index:?}");
    assert_eq!(index[0]["environment"], "env-1");
    assert_eq!(sut.asks, 1, "this machine's node types are asked once");
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    /// The controller follows the index and the open flow only, and says
    /// what the MC has.
    #[test]
    fn the_controller_follows_the_index_and_the_open_flow_only_and_says_what_the_mc_has(
        ops in ops()
    ) {
        let mut sut = Sut::new();
        let mut model = Model::new();
        sut.pump();
        for op in &ops {
            step(&mut sut, &mut model, op);
            sut.check(&model)?;
        }
    }
}
