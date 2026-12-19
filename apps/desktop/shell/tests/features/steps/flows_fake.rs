//! The MC's `flow.*` calls faked as the MC answers them (packages/contracts
//! src/flow.ts). The `flows` index and each `flow:<id>` stream are served
//! as every `stream` is (stream.rs); `put` writes them.

use std::collections::HashMap;

use serde_json::{Value, json};

use crate::fake_mc::FakeMc;
use crate::harness::text;
use crate::steps::space_fake::{all, put};
use crate::steps::stream::{iso, keyed, now};

pub const INDEX: &str = "flows";

pub fn stream_of(flow_id: &str) -> String {
    format!("flow:{flow_id}")
}

/// The node types the scenarios use: two that mention Slack in different
/// categories (the add menu's search), a text output and a number input
/// (a dragged wire's hint), two triggers to feed one input, the shipper
/// plugin's action (plugin-flows.feature) and the MC's AWS reader, which
/// needs a grant (capabilities.feature), and a filter with a setting of each
/// typed kind (editor.feature's typed settings).
pub fn node_types() -> Value {
    json!([
        {"type": "trigger.manual", "label": "Manual trigger", "description": "Starts when someone runs the flow.",
         "category": "trigger", "role": "source", "pluginId": null, "inputs": [],
         "outputs": [{"id": "event", "label": "Event", "type": "event"}], "config": [], "permissions": []},
        {"type": "trigger.schedule", "label": "Schedule", "description": "Starts on a timer.",
         "category": "trigger", "role": "source", "pluginId": null, "inputs": [],
         "outputs": [{"id": "event", "label": "Event", "type": "event"}], "config": [], "permissions": []},
        {"type": "slack.read", "label": "Slack message", "description": "A message from a channel.",
         "category": "read", "role": "step", "pluginId": "slack",
         "inputs": [{"id": "channel", "label": "Channel", "type": "text", "optional": false}],
         "outputs": [{"id": "message", "label": "Message", "type": "slackMessage"}], "config": [], "permissions": []},
        {"type": "text.template", "label": "Template", "description": "Fills in a text from values.",
         "category": "transform", "role": "step", "pluginId": null,
         "inputs": [{"id": "input", "label": "Input", "type": "any", "optional": true}],
         "outputs": [{"id": "text", "label": "Text", "type": "text"}],
         "config": [{"key": "template", "label": "Template", "type": "text"}], "permissions": []},
        {"type": "math.count", "label": "Count", "description": "Counts up to a number.",
         "category": "transform", "role": "step", "pluginId": null,
         "inputs": [{"id": "number", "label": "Number", "type": "number", "optional": false}],
         "outputs": [{"id": "count", "label": "Count", "type": "number"}], "config": [], "permissions": []},
        {"type": "slack.post", "label": "Post to Slack", "description": "Posts the text to a channel.",
         "category": "effect", "role": "sink", "pluginId": "slack",
         "inputs": [{"id": "text", "label": "Text", "type": "text", "optional": false}],
         "outputs": [], "config": [], "permissions": []},
        {"type": "shipper.action", "label": "Action", "description": "Asks an agent with a prompt.",
         "category": "transform", "role": "step", "pluginId": "shipper",
         "inputs": [{"id": "input", "label": "Input", "type": "any", "optional": true}],
         "outputs": [{"id": "text", "label": "Text", "type": "text"}],
         "config": [{"key": "prompt", "label": "Prompt", "type": "text"}], "permissions": []},
        {"type": "aws.billing", "label": "AWS Cost Explorer", "description": "Reads AWS costs with the connections it was granted.",
         "category": "read", "role": "step", "pluginId": null,
         "inputs": [{"id": "requests", "label": "Requests", "type": "list", "optional": false}],
         "outputs": [{"id": "answers", "label": "Answers", "type": "json"}],
         "config": [{"key": "connections", "label": "AWS connections", "type": "list"}],
         "permissions": ["aws:read"]},
        {"type": "text.filter", "label": "Filter", "description": "Keeps the messages that match.",
         "category": "transform", "role": "step", "pluginId": null,
         "inputs": [{"id": "input", "label": "Input", "type": "any", "optional": true}],
         "outputs": [{"id": "kept", "label": "Kept", "type": "list"}],
         "config": [
             {"key": "limit", "label": "At most", "type": "number"},
             {"key": "ignoreCase", "label": "Ignore case", "type": "boolean"},
             {"key": "match", "label": "Match", "type": "choice", "options": [
                 {"value": "exact", "label": "Exactly"},
                 {"value": "prefix", "label": "Starts with"},
                 {"value": "contains", "label": "Contains"}]},
             {"key": "channels", "label": "Channels", "type": "list"}],
         "permissions": []},
    ])
}

/// The node type labelled `label`.
pub fn spec_labelled(label: &str) -> Value {
    node_types()
        .as_array()
        .and_then(|types| types.iter().find(|t| text(&t["label"]) == label).cloned())
        .unwrap_or(Value::Null)
}

#[derive(Default)]
pub struct FakeFlows {
    pub ids: i64,
    /// Flows whose wires the MC refuses, with what it says.
    pub refuse_wires: HashMap<String, String>,
    /// A run's whole output values by "run\nnode\nport": (type, value).
    pub values: HashMap<String, (String, Value)>,
    /// A plugin's flows as it ships them: its nodes by flow and node id.
    pub shipped: HashMap<String, HashMap<String, Value>>,
    /// The grants each flow's nodes need (`FlowGrantNeed`s), by flow.
    pub needs: HashMap<String, Vec<Value>>,
}

/// The flow the shipper plugin ships, as `plugin:<pluginId>:<id>`.
pub const SHIPPER_FLOW: &str = "plugin:shipper:actions";

/// Lists the shipper plugin's flow "Actions" with its node "ask" as the
/// plugin ships it, unless it is listed.
pub fn put_shipper_flow(mc: &mut FakeMc) {
    if flows(mc).iter().any(|f| f["id"] == SHIPPER_FLOW) {
        return;
    }
    let at = iso(now());
    put(
        mc,
        INDEX,
        "flow",
        SHIPPER_FLOW,
        json!({"s": {
            "id": SHIPPER_FLOW, "name": "Actions", "description": "", "enabled": true,
            "concurrency": 1, "held": null, "createdAt": at, "updatedAt": at,
            "owner": {"type": "plugin", "pluginId": "shipper", "flowId": "actions", "revision": "1"},
        }}),
    );
    let ask = json!({
        "id": "ask", "flowId": SHIPPER_FLOW, "type": "shipper.action", "label": "Ask",
        "config": {"prompt": "Answer in full."}, "position": {"x": 40.0, "y": 60.0},
        "collapsed": false, "origin": "plugin", "overrides": [], "hidden": false,
    });
    fake(mc)
        .shipped
        .entry(SHIPPER_FLOW.to_owned())
        .or_default()
        .insert("ask".into(), ask.clone());
    put(
        mc,
        &stream_of(SHIPPER_FLOW),
        "flowNode",
        "ask",
        json!({"s": ask}),
    );
}

/// The node `node_id` of the shipper's flow as the plugin ships it.
pub fn spec_shipped(mc: &mut FakeMc, node_id: &str) -> Value {
    fake(mc)
        .shipped
        .get(SHIPPER_FLOW)
        .and_then(|nodes| nodes.get(node_id))
        .cloned()
        .unwrap_or(Value::Null)
}

/// What a plugin's node holds for `key` ("config.prompt", "label"), as
/// `HalC2.Flows.Overrides` names it.
fn field(node: &Value, key: &str) -> Option<Value> {
    match key.strip_prefix("config.") {
        Some(setting) => node["config"].get(setting).cloned(),
        None => node.get(key).cloned(),
    }
}

/// `set` (fields of the node `node_id`) with what it overrides recorded on
/// a plugin's node: its keys, and the plugin's value of each in `base`
/// (`HalC2.Flows.Overrides.record/3`).
fn record(mc: &mut FakeMc, flow_id: &str, node: &Value, mut set: Value, keys: &[String]) -> Value {
    if node["origin"] != "plugin" {
        return set;
    }
    let shipped = fake(mc)
        .shipped
        .get(flow_id)
        .and_then(|nodes| nodes.get(&text(&node["id"])))
        .cloned()
        .unwrap_or(Value::Null);
    let mut overrides: Vec<String> = node["overrides"]
        .as_array()
        .map(|o| o.iter().map(text).collect())
        .unwrap_or_default();
    let mut base = node["base"].as_object().cloned().unwrap_or_default();
    for key in keys {
        if let Some(value) = field(&shipped, key) {
            base.insert(key.clone(), value);
        }
        overrides.push(key.clone());
    }
    overrides.sort();
    overrides.dedup();
    set["overrides"] = json!(overrides);
    set["base"] = if base.is_empty() {
        Value::Null
    } else {
        Value::Object(base)
    };
    set
}

/// Puts the nodes `ids` of a plugin's flow back as the plugin ships them,
/// and lets go of a hold over one of them.
fn reset_nodes(mc: &mut FakeMc, flow_id: &str, ids: &[String]) {
    let stream = stream_of(flow_id);
    for id in ids {
        let shipped = fake(mc)
            .shipped
            .get(flow_id)
            .and_then(|nodes| nodes.get(id))
            .cloned();
        if let Some(mut node) = shipped {
            node["base"] = Value::Null;
            put(mc, &stream, "flowNode", id, json!({"s": node}));
        }
    }
    let held = flows(mc)
        .into_iter()
        .find(|f| text(&f["id"]) == flow_id)
        .map(|f| f["held"].clone())
        .unwrap_or(Value::Null);
    if held["code"] == "overrideConflict" && ids.contains(&text(&held["nodeId"])) {
        put(mc, INDEX, "flow", flow_id, json!({"s": {"held": null}}));
    }
}

/// Holds `flow_id` for the grants its nodes need and lack, or lets it go
/// (`HalC2.Flows.Grants.hold/2`).
pub fn rehold(mc: &mut FakeMc, flow_id: &str) {
    let needs = fake(mc).needs.get(flow_id).cloned().unwrap_or_default();
    let granted: Vec<String> = of(mc, flow_id, "flowGrant")
        .iter()
        .map(|g| text(&g["id"]))
        .collect();
    let missing: Vec<Value> = needs
        .into_iter()
        .filter(|n| {
            !granted.contains(&format!(
                "{}:{}",
                text(&n["nodeId"]),
                text(&n["permission"])
            ))
        })
        .collect();
    let held = if missing.is_empty() {
        Value::Null
    } else {
        let sentences: Vec<String> = missing.iter().map(|n| text(&n["consent"])).collect();
        json!({
            "code": "awaitingGrant",
            "reason": format!("Waiting for a grant: {}.", sentences.join("; ")),
            "missing": missing,
        })
    };
    put(mc, INDEX, "flow", flow_id, json!({"s": {"held": held}}));
}

pub fn fake(mc: &mut FakeMc) -> &mut FakeFlows {
    mc.part::<FakeFlows>()
}

fn next_id(mc: &mut FakeMc, prefix: &str) -> String {
    let flows = fake(mc);
    flows.ids += 1;
    format!("{prefix}-{}", flows.ids)
}

/// This MC's flows.
pub fn flows(mc: &mut FakeMc) -> Vec<Value> {
    all(mc, INDEX, "flow")
}

/// The flows of the machine `environment` ("" for this one).
pub fn flows_on(mc: &mut FakeMc, environment: &str) -> Vec<Value> {
    let index = keyed(mc, environment, INDEX);
    all(mc, &index, "flow")
}

/// Every machine's flows: this one's, then each member's.
pub fn every_flow(mc: &mut FakeMc) -> Vec<Value> {
    let members = mc.members.clone();
    let mut every = flows(mc);
    for member in members {
        every.extend(flows_on(mc, &member));
    }
    every
}

/// The machine whose index lists `flow_id` ("" for this one).
pub fn environment_of(mc: &mut FakeMc, flow_id: &str) -> String {
    let members = mc.members.clone();
    members
        .into_iter()
        .find(|member| {
            flows_on(mc, member)
                .iter()
                .any(|f| text(&f["id"]) == flow_id)
        })
        .unwrap_or_default()
}

/// The entities of `kind` in the flow `flow_id`, wherever it is.
pub fn of(mc: &mut FakeMc, flow_id: &str, kind: &str) -> Vec<Value> {
    let environment = environment_of(mc, flow_id);
    let stream = keyed(mc, &environment, &stream_of(flow_id));
    all(mc, &stream, kind)
}

pub enum Answer {
    Ok(Value),
    Refused(String, Value),
}

/// What the MC of `environment` ("" for this one) does with `method`
/// (`flow.` dropped) and its input.
pub fn call(mc: &mut FakeMc, environment: &str, method: &str, input: &Value) -> Answer {
    let flow_id = text(&input["flowId"]);
    let stream = keyed(mc, environment, &stream_of(&flow_id));
    let index = keyed(mc, environment, INDEX);
    let at = iso(now());
    match method {
        "nodeTypes" => Answer::Ok(json!({"nodeTypes": node_types()})),
        "create" => {
            let id = next_id(mc, "flow");
            put(
                mc,
                &index,
                "flow",
                &id,
                json!({"s": {
                    "id": id, "name": text(&input["name"]), "description": "", "enabled": true,
                    "concurrency": 1, "owner": {"type": "user"}, "held": null,
                    "createdAt": at, "updatedAt": at,
                }}),
            );
            Answer::Ok(json!({"flowId": id}))
        }
        "rename" => {
            put(
                mc,
                &index,
                "flow",
                &flow_id,
                json!({"s": {"name": input["name"], "updatedAt": at}}),
            );
            Answer::Ok(json!({}))
        }
        "setEnabled" => {
            put(
                mc,
                &index,
                "flow",
                &flow_id,
                json!({"s": {"enabled": input["enabled"], "updatedAt": at}}),
            );
            Answer::Ok(json!({}))
        }
        "setKeepTriggerValues" => {
            put(
                mc,
                &index,
                "flow",
                &flow_id,
                json!({"s": {"keepTriggerValues": input["keepTriggerValues"], "updatedAt": at}}),
            );
            Answer::Ok(json!({}))
        }
        "delete" => {
            put(mc, &index, "flow", &flow_id, json!({"d": true}));
            Answer::Ok(json!({}))
        }
        "node.add" => {
            let id = next_id(mc, "node");
            let config = if input["config"].is_object() {
                input["config"].clone()
            } else {
                json!({})
            };
            put(
                mc,
                &stream,
                "flowNode",
                &id,
                json!({"s": {
                    "id": id, "flowId": flow_id, "type": input["type"],
                    "label": input.get("label").cloned().unwrap_or(Value::Null),
                    "config": config, "position": input["position"], "collapsed": false,
                    "origin": "user", "overrides": [], "hidden": false,
                }}),
            );
            Answer::Ok(json!({"nodeId": id}))
        }
        "node.update" => {
            let node_id = text(&input["nodeId"]);
            let Some(node) = of(mc, &flow_id, "flowNode")
                .into_iter()
                .find(|n| text(&n["id"]) == node_id)
            else {
                return Answer::Refused("That node is not in this flow.".into(), Value::Null);
            };
            let mut set = json!({});
            let mut keys = Vec::new();
            if let Some(changes) = input["config"].as_object() {
                let mut config = node["config"].clone();
                for (k, v) in changes {
                    config[k] = v.clone();
                    keys.push(format!("config.{k}"));
                }
                set["config"] = config;
            }
            for key in ["label", "collapsed"] {
                if let Some(v) = input.get(key) {
                    set[key] = v.clone();
                }
            }
            if input.get("label").is_some() {
                keys.push("label".into());
            }
            let set = record(mc, &flow_id, &node, set, &keys);
            put(mc, &stream, "flowNode", &node_id, json!({"s": set}));
            Answer::Ok(json!({}))
        }
        "node.move" => {
            let nodes = of(mc, &flow_id, "flowNode");
            for mv in input["moves"].as_array().cloned().unwrap_or_default() {
                let id = text(&mv["nodeId"]);
                let set = json!({"position": mv["position"]});
                let set = match nodes.iter().find(|n| text(&n["id"]) == id) {
                    Some(node) => record(mc, &flow_id, node, set, &["position".into()]),
                    None => set,
                };
                put(mc, &stream, "flowNode", &id, json!({"s": set}));
            }
            Answer::Ok(json!({}))
        }
        "node.remove" => {
            let doomed: Vec<String> = input["nodeIds"]
                .as_array()
                .map(|ids| ids.iter().map(text).collect())
                .unwrap_or_default();
            for edge in of(mc, &flow_id, "flowEdge") {
                if doomed.contains(&text(&edge["from"]["nodeId"]))
                    || doomed.contains(&text(&edge["to"]["nodeId"]))
                {
                    put(
                        mc,
                        &stream,
                        "flowEdge",
                        &text(&edge["id"]),
                        json!({"d": true}),
                    );
                }
            }
            for id in doomed {
                put(mc, &stream, "flowNode", &id, json!({"d": true}));
            }
            Answer::Ok(json!({}))
        }
        "node.reset" => {
            let ids: Vec<String> = input["nodeIds"]
                .as_array()
                .map(|ids| ids.iter().map(text).collect())
                .unwrap_or_default();
            reset_nodes(mc, &flow_id, &ids);
            Answer::Ok(json!({}))
        }
        "reset" => {
            let Some(shipped) = fake(mc).shipped.get(&flow_id).cloned() else {
                return Answer::Refused("Only a plugin's flow can be reset.".into(), Value::Null);
            };
            for node in of(mc, &flow_id, "flowNode") {
                let id = text(&node["id"]);
                if !shipped.contains_key(&id) {
                    put(mc, &stream, "flowNode", &id, json!({"d": true}));
                }
            }
            for edge in of(mc, &flow_id, "flowEdge") {
                if edge["origin"] != "plugin" {
                    put(
                        mc,
                        &stream,
                        "flowEdge",
                        &text(&edge["id"]),
                        json!({"d": true}),
                    );
                }
            }
            let ids: Vec<String> = shipped.keys().cloned().collect();
            reset_nodes(mc, &flow_id, &ids);
            Answer::Ok(json!({}))
        }
        "duplicate" => {
            let id = next_id(mc, "flow");
            put(
                mc,
                &index,
                "flow",
                &id,
                json!({"s": {
                    "id": id, "name": text(&input["name"]), "description": "", "enabled": true,
                    "concurrency": 1, "owner": {"type": "user"}, "held": null,
                    "createdAt": at, "updatedAt": at,
                }}),
            );
            let copy = keyed(mc, environment, &stream_of(&id));
            for mut node in of(mc, &flow_id, "flowNode") {
                node["flowId"] = json!(id);
                node["origin"] = json!("user");
                node["overrides"] = json!([]);
                node["base"] = Value::Null;
                put(
                    mc,
                    &copy,
                    "flowNode",
                    &text(&node["id"]),
                    json!({"s": node}),
                );
            }
            for mut edge in of(mc, &flow_id, "flowEdge") {
                edge["flowId"] = json!(id);
                edge["origin"] = json!("user");
                put(
                    mc,
                    &copy,
                    "flowEdge",
                    &text(&edge["id"]),
                    json!({"s": edge}),
                );
            }
            Answer::Ok(json!({"flowId": id}))
        }
        "grant" => {
            let node_id = text(&input["nodeId"]);
            let permission = text(&input["permission"]);
            let id = format!("{node_id}:{permission}");
            put(
                mc,
                &stream,
                "flowGrant",
                &id,
                json!({"s": {
                    "id": id, "flowId": flow_id, "nodeId": node_id, "permission": permission,
                    "scope": input["scope"], "grantedAt": at,
                }}),
            );
            rehold(mc, &flow_id);
            Answer::Ok(json!({}))
        }
        "revoke" => {
            let id = format!("{}:{}", text(&input["nodeId"]), text(&input["permission"]));
            put(mc, &stream, "flowGrant", &id, json!({"d": true}));
            rehold(mc, &flow_id);
            Answer::Ok(json!({}))
        }
        "edge.connect" => {
            if let Some(message) = fake(mc).refuse_wires.get(&flow_id).cloned() {
                let detail =
                    json!({"_tag": "FlowEdgeRefused", "reason": "cycle", "message": message});
                return Answer::Refused(message, detail);
            }
            // An input takes several wires, but the same two ports join once
            // (HalC2.Flows.Graph.connect): the edge already there is kept.
            if let Some(kept) = of(mc, &flow_id, "flowEdge")
                .into_iter()
                .find(|e| e["from"] == input["from"] && e["to"] == input["to"])
            {
                return Answer::Ok(json!({"edgeId": kept["id"]}));
            }
            let id = next_id(mc, "edge");
            put(
                mc,
                &stream,
                "flowEdge",
                &id,
                json!({"s": {
                    "id": id, "flowId": flow_id, "from": input["from"], "to": input["to"],
                    "origin": "user", "hidden": false,
                }}),
            );
            Answer::Ok(json!({"edgeId": id}))
        }
        "edge.disconnect" => {
            for id in input["edgeIds"].as_array().cloned().unwrap_or_default() {
                put(mc, &stream, "flowEdge", &text(&id), json!({"d": true}));
            }
            Answer::Ok(json!({}))
        }
        "runNow" => {
            let id = next_id(mc, "run");
            put(
                mc,
                &stream,
                "flowRun",
                &id,
                json!({"s": {
                    "id": id, "flowId": flow_id,
                    "trigger": {"nodeId": "", "key": "manual", "summary": "Run now"},
                    "status": "running", "startedAt": at, "endedAt": null, "error": null, "nodes": {},
                }}),
            );
            Answer::Ok(json!({"runId": id}))
        }
        "run.cancel" => {
            put(
                mc,
                &stream,
                "flowRun",
                &text(&input["runId"]),
                json!({"s": {"status": "cancelled", "endedAt": at}}),
            );
            Answer::Ok(json!({}))
        }
        "run.decide" => {
            // As the MC: a proposal is decided once, while its run waits on it.
            let run_id = text(&input["runId"]);
            let node_id = text(&input["nodeId"]);
            let Some(run) = of(mc, &flow_id, "flowRun")
                .into_iter()
                .find(|r| text(&r["id"]) == run_id)
            else {
                return Answer::Refused(
                    "That run is not waiting on a proposal there.".into(),
                    Value::Null,
                );
            };
            let mut nodes = run["nodes"].clone();
            let entry = &mut nodes[node_id.as_str()];
            if text(&entry["status"]) != "waiting" || entry.get("proposal").is_none() {
                return Answer::Refused(
                    "That run is not waiting on a proposal there.".into(),
                    Value::Null,
                );
            }
            if entry.get("decision").is_some() {
                return Answer::Refused("That proposal was decided already.".into(), Value::Null);
            }
            entry["decision"] = input["decision"].clone();
            put(
                mc,
                &stream,
                "flowRun",
                &run_id,
                json!({"s": {"nodes": nodes}}),
            );
            Answer::Ok(json!({}))
        }
        "run.value" => {
            let key = format!(
                "{}\n{}\n{}",
                text(&input["runId"]),
                text(&input["nodeId"]),
                text(&input["port"])
            );
            match fake(mc).values.get(&key).cloned() {
                Some((kind, value)) => Answer::Ok(json!({"type": kind, "value": value})),
                None => Answer::Refused("That run kept no such value.".into(), Value::Null),
            }
        }
        _ => Answer::Refused(format!("flow.{method} is not known"), Value::Null),
    }
}

pub fn extension(mc: &mut FakeMc) {
    mc.on_rpc("flow.", |mc, rpc| {
        let method = rpc.method.trim_start_matches("flow.").to_owned();
        match call(mc, &rpc.environment.clone(), &method, &rpc.payload) {
            Answer::Ok(result) => mc.reply(rpc, result),
            Answer::Refused(message, detail) => mc.refuse_with(rpc, &message, detail),
        }
        Ok(())
    });
}

/// A run of `flow_id` as the MC keeps it, newest by its start.
pub fn put_run(mc: &mut FakeMc, flow_id: &str, status: &str, nodes: Value) -> String {
    let id = next_id(mc, "run");
    let at = iso(now());
    put(
        mc,
        &stream_of(flow_id),
        "flowRun",
        &id,
        json!({"s": {
            "id": id, "flowId": flow_id,
            "trigger": {"nodeId": "", "key": "manual", "summary": "Run now"},
            "status": status, "startedAt": at,
            "endedAt": if status == "running" || status == "waiting" { Value::Null } else { json!(at) },
            "error": null, "nodes": nodes,
        }}),
    );
    id
}
