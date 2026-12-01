//! The MC's `flow.*` calls faked as the MC answers them (packages/contracts
//! src/flow.ts). The `flows` index and each `flow:<id>` stream are served
//! as every `stream` is (stream.rs); `put` writes them.

use std::collections::HashMap;

use serde_json::{Value, json};

use crate::fake_mc::FakeMc;
use crate::harness::text;
use crate::steps::space_fake::{all, put};
use crate::steps::stream::{iso, now};

pub const INDEX: &str = "flows";

pub fn stream_of(flow_id: &str) -> String {
    format!("flow:{flow_id}")
}

/// The node types the scenarios use: two that mention Slack in different
/// categories (the add menu's search), a text output and a number input
/// (a dragged wire's hint), and two triggers to feed one input.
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
         "inputs": [{"id": "values", "label": "Values", "type": "any", "optional": true}],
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
}

pub fn fake(mc: &mut FakeMc) -> &mut FakeFlows {
    mc.part::<FakeFlows>()
}

fn next_id(mc: &mut FakeMc, prefix: &str) -> String {
    let flows = fake(mc);
    flows.ids += 1;
    format!("{prefix}-{}", flows.ids)
}

pub fn flows(mc: &mut FakeMc) -> Vec<Value> {
    all(mc, INDEX, "flow")
}

pub fn of(mc: &mut FakeMc, flow_id: &str, kind: &str) -> Vec<Value> {
    all(mc, &stream_of(flow_id), kind)
}

pub enum Answer {
    Ok(Value),
    Refused(String, Value),
}

/// What the MC does with `method` (`flow.` dropped) and its input.
pub fn call(mc: &mut FakeMc, method: &str, input: &Value) -> Answer {
    let flow_id = text(&input["flowId"]);
    let stream = stream_of(&flow_id);
    let at = iso(now());
    match method {
        "nodeTypes" => Answer::Ok(json!({"nodeTypes": node_types()})),
        "create" => {
            let id = next_id(mc, "flow");
            put(
                mc,
                INDEX,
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
                INDEX,
                "flow",
                &flow_id,
                json!({"s": {"name": input["name"], "updatedAt": at}}),
            );
            Answer::Ok(json!({}))
        }
        "setEnabled" => {
            put(
                mc,
                INDEX,
                "flow",
                &flow_id,
                json!({"s": {"enabled": input["enabled"], "updatedAt": at}}),
            );
            Answer::Ok(json!({}))
        }
        "delete" => {
            put(mc, INDEX, "flow", &flow_id, json!({"d": true}));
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
            if let Some(changes) = input["config"].as_object() {
                let mut config = node["config"].clone();
                for (k, v) in changes {
                    config[k] = v.clone();
                }
                set["config"] = config;
            }
            for key in ["label", "collapsed"] {
                if let Some(v) = input.get(key) {
                    set[key] = v.clone();
                }
            }
            put(mc, &stream, "flowNode", &node_id, json!({"s": set}));
            Answer::Ok(json!({}))
        }
        "node.move" => {
            for mv in input["moves"].as_array().cloned().unwrap_or_default() {
                put(
                    mc,
                    &stream,
                    "flowNode",
                    &text(&mv["nodeId"]),
                    json!({"s": {"position": mv["position"]}}),
                );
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
        match call(mc, &method, &rpc.payload) {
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
            "endedAt": if status == "running" { Value::Null } else { json!(at) },
            "error": null, "nodes": nodes,
        }}),
    );
    id
}
