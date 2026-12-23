//! What the `flows` controller publishes against a model of the MC: any
//! order of opening and closing flows, the MC editing any flow, frames from
//! a subscription already left, the index losing and regaining flows,
//! tokened answers and value fetches. The editor shows exactly the open
//! flow's visible nodes and edges once its copy arrives, never a frame of a
//! flow switched away from; the run is the newest; a value never outlives
//! the flow it was asked in; a flow gone from the index closes; and the
//! answers kept stay bounded.
//!
//! The flows live on two machines. Every machine's flows are listed, each
//! naming its machine; one whose machine is offline stays listed,
//! unavailable, and an open flow there keeps what it showed until its copy
//! comes again.

use std::collections::BTreeMap;

use hal_c2_shell::controllers::flows::state::{FlowsState, Machine, REPLIES_KEPT};
use hal_c2_shell::mc::Frame;
use proptest::prelude::*;
use serde_json::{Value, json};

const FLOWS: [&str; 3] = ["f0", "f1", "f2"];
/// This machine, then the other member.
const MACHINES: [&str; 2] = ["here", "studio"];
const LABELS: [&str; 2] = ["This machine", "Studio"];

/// The machine a flow lives on: f1 is the other member's.
fn home(flow: usize) -> usize {
    flow % 2
}

fn machines(studio_online: bool) -> Vec<Machine> {
    MACHINES
        .iter()
        .zip(LABELS)
        .enumerate()
        .map(|(i, (id, label))| Machine {
            id: (*id).to_owned(),
            label: label.to_owned(),
            online: i == 0 || studio_online,
        })
        .collect()
}

#[derive(Clone, Debug)]
enum Op {
    Open {
        flow: usize,
        runs: bool,
    },
    Close,
    /// The MC sends the open flow's copy to the latest subscription.
    Copy,
    /// The MC edits a flow: a node (or edge, or run) `n` set, hidden or gone.
    Edit {
        flow: usize,
        kind: usize,
        n: u8,
        change: u8,
    },
    /// A frame for the subscription before the current one.
    Stale {
        n: u8,
    },
    IndexGone {
        flow: usize,
    },
    IndexBack {
        flow: usize,
    },
    Answer {
        token: u8,
        ok: bool,
    },
    AskValue {
        n: u8,
    },
    /// The value's answer, asked `generations_ago` subscriptions back.
    ValueAnswer {
        n: u8,
        generations_ago: u8,
    },
    /// The other member goes offline (its MC drops our subscriptions with
    /// "MC unavailable") or comes back (we follow again, resuming).
    Studio {
        online: bool,
    },
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => (0..FLOWS.len(), any::<bool>()).prop_map(|(flow, runs)| Op::Open { flow, runs }),
        1 => Just(Op::Close),
        3 => Just(Op::Copy),
        6 => (0..FLOWS.len(), 0..KINDS.len(), 0..4u8, 0..4u8)
            .prop_map(|(flow, kind, n, change)| Op::Edit { flow, kind, n, change }),
        2 => (0..4u8).prop_map(|n| Op::Stale { n }),
        1 => (0..FLOWS.len()).prop_map(|flow| Op::IndexGone { flow }),
        1 => (0..FLOWS.len()).prop_map(|flow| Op::IndexBack { flow }),
        2 => (0..48u8, any::<bool>()).prop_map(|(token, ok)| Op::Answer { token, ok }),
        1 => (0..3u8).prop_map(|n| Op::AskValue { n }),
        1 => (0..3u8, 0..2u8).prop_map(|(n, generations_ago)| Op::ValueAnswer { n, generations_ago }),
        2 => any::<bool>().prop_map(|online| Op::Studio { online }),
    ]
}

const KINDS: [&str; 4] = ["flowNode", "flowEdge", "flowGrant", "flowRun"];

/// One flow's stream on the MC: kind -> id -> entity, and its offset.
#[derive(Default)]
struct McFlow {
    entities: BTreeMap<&'static str, BTreeMap<String, Value>>,
    offset: i64,
}

fn frame(value: Value) -> Frame {
    value.as_object().cloned().unwrap_or_default()
}

fn snapshot(rows: Vec<Value>, offset: i64) -> Frame {
    frame(json!({"t": "snapshot", "part": 0, "done": true, "offset": offset, "rows": rows}))
}

fn events(offset: i64, kind: &str, id: &str, patch: Value) -> Frame {
    frame(json!({"t": "events", "offset": offset, "events": [[offset, kind, id, patch]]}))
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

fn unavailable() -> Frame {
    frame(json!({"t": "error", "id": 1, "reason": "MC unavailable: noconnection"}))
}

/// `machine`'s index sent whole, as on (re)subscribing: the flows listed
/// there.
fn index_copy(state: &mut FlowsState, machine: usize, listed: &[bool; 3], offset: i64) {
    let index = state.index(MACHINES[machine]);
    index.borrow_mut().subscribing();
    let rows: Vec<Value> = FLOWS
        .iter()
        .enumerate()
        .filter(|(i, _)| listed[*i] && home(*i) == machine)
        .map(|(_, id)| json!(["flow", id, {"id": id, "name": id, "enabled": true}]))
        .collect();
    state.receive_index(MACHINES[machine], &snapshot(rows, offset));
}

/// What the editor shows: nodes, edges, grants, and the run.
type View = (Vec<String>, Vec<String>, Vec<String>, Value);

fn view(published: &Value) -> View {
    (
        ids(&published["nodes"]),
        ids(&published["edges"]),
        ids(&published["grants"]),
        published["run"].get("id").cloned().unwrap_or(Value::Null),
    )
}

proptest! {
    #[test]
    fn the_editor_shows_only_the_open_flow_as_the_mc_has_it(ops in prop::collection::vec(op(), 1..60)) {
        let mut state = FlowsState::default();
        let mut studio_online = true;
        prop_assert!(state.set_machines(machines(studio_online)));
        let mut mc: Vec<McFlow> = FLOWS.iter().map(|_| McFlow::default()).collect();
        // What each machine lists, and what our copy of its index shows.
        let mut listed = [true; 3];
        let mut seen = listed;
        let mut index_offset = [0i64; 2];
        prop_assert_eq!(&state.json()["listing"], &json!(true));
        // Only this machine's list says whether there are flows here.
        index_copy(&mut state, 1, &listed, 0);
        prop_assert_eq!(&state.json()["listing"], &json!(true));
        index_copy(&mut state, 0, &listed, 0);
        // The open flow's index in FLOWS, whether its copy is live, whether
        // one ever came, and whether the index listed it since it opened.
        let mut open: Option<usize> = None;
        let mut copied = false;
        let mut had_copy = false;
        let mut open_listed = false;
        // What an open flow on an offline machine showed when it went.
        let mut frozen: Option<View> = None;
        let mut runs = false;
        let mut started = 0;
        let online = |machine: usize, studio_online: bool| machine == 0 || studio_online;

        for op in ops {
            match op {
                Op::Open { flow, runs: with_runs } => {
                    let again = state.open(MACHINES[home(flow)], FLOWS[flow], with_runs);
                    let switched = open != Some(flow);
                    prop_assert_eq!(again, switched || runs != with_runs);
                    if again {
                        state.flow.borrow_mut().subscribing();
                        copied = false;
                        had_copy = false;
                        frozen = None;
                        open_listed = seen[flow];
                        prop_assert!(state.json()["value"].is_null(), "a value outlived its subscription");
                    }
                    open = Some(flow);
                    runs = with_runs;
                }
                Op::Close => {
                    prop_assert_eq!(state.close(), open.is_some());
                    open = None;
                    copied = false;
                    had_copy = false;
                    frozen = None;
                    prop_assert!(state.json()["value"].is_null());
                }
                Op::Copy => {
                    if let Some(flow) = open.filter(|f| online(home(*f), studio_online)) {
                        let followed: &[&str] = if runs { &KINDS } else { &KINDS[..3] };
                        let rows: Vec<Value> = mc[flow]
                            .entities
                            .iter()
                            .filter(|(k, _)| followed.contains(k))
                            .flat_map(|(k, of)| of.iter().map(move |(id, e)| json!([k, id, e])))
                            .collect();
                        state.receive_flow(state.generation(), &snapshot(rows, mc[flow].offset));
                        copied = true;
                        had_copy = true;
                        frozen = None;
                    }
                }
                Op::Edit { flow, kind, n, change } => {
                    let kind = KINDS[kind];
                    let id = format!("{kind}-{n}");
                    let mut entity = json!({"id": id, "flowId": FLOWS[flow], "hidden": change == 1});
                    if kind == "flowRun" {
                        started += 1;
                        entity["startedAt"] = json!(format!("2026-12-01T00:00:{started:02}Z"));
                        entity["status"] = json!("running");
                    }
                    let stream = &mut mc[flow];
                    stream.offset += 1;
                    let patch = if change == 3 {
                        stream.entities.entry(kind).or_default().remove(&id);
                        json!({"d": true})
                    } else {
                        stream.entities.entry(kind).or_default().insert(id.clone(), entity.clone());
                        json!({"d": true, "s": entity})
                    };
                    let followed = kind != "flowRun" || runs;
                    if open == Some(flow) && copied && followed {
                        state.receive_flow(state.generation(), &events(stream.offset, kind, &id, patch));
                    }
                }
                Op::Stale { n } => {
                    let generation = state.generation();
                    if generation > 0 {
                        let id = format!("stale-{n}");
                        let patch = json!({"s": {"id": id, "hidden": false}});
                        let changed = state.receive_flow(generation - 1, &events(1_000 + i64::from(n), "flowNode", &id, patch));
                        prop_assert!(!changed, "a frame from a left subscription changed the view");
                    }
                }
                Op::IndexGone { flow } | Op::IndexBack { flow } => {
                    let back = matches!(op, Op::IndexBack { .. });
                    if listed[flow] == back {
                        continue;
                    }
                    listed[flow] = back;
                    let machine = home(flow);
                    index_offset[machine] += 1;
                    // An offline machine's change reaches us when it is back.
                    if !online(machine, studio_online) {
                        continue;
                    }
                    seen[flow] = back;
                    let id = FLOWS[flow];
                    let patch = if back {
                        json!({"d": true, "s": {"id": id, "name": id, "enabled": true}})
                    } else {
                        json!({"d": true})
                    };
                    state.receive_index(MACHINES[machine], &events(index_offset[machine], "flow", id, patch));
                    if open == Some(flow) {
                        if back {
                            open_listed = true;
                        } else if open_listed {
                            prop_assert_eq!(state.open_id(), "", "a deleted flow stayed open");
                            open = None;
                            copied = false;
                            had_copy = false;
                            frozen = None;
                        }
                    }
                }
                Op::Studio { online: up } => {
                    if up == studio_online {
                        continue;
                    }
                    let before = state.json();
                    studio_online = up;
                    prop_assert!(state.set_machines(machines(up)));
                    let on_studio = open.is_some_and(|f| home(f) == 1);
                    if !up {
                        // The MC drops what we followed there: what we had stays.
                        prop_assert!(!state.receive_index(MACHINES[1], &unavailable()));
                        if on_studio {
                            prop_assert!(!state.receive_flow(state.generation(), &unavailable()));
                            prop_assert_eq!(state.open_id(), FLOWS[open.unwrap()], "an unreachable flow closed");
                            if copied {
                                frozen = Some(view(&before));
                            }
                            copied = false;
                        }
                    } else {
                        // Followed again: the index comes whole, the open
                        // flow resumes from the copy kept.
                        if on_studio {
                            state.flow.borrow_mut().subscribing();
                        }
                        index_copy(&mut state, 1, &listed, index_offset[1]);
                        for flow in (0..FLOWS.len()).filter(|f| home(*f) == 1) {
                            seen[flow] = listed[flow];
                            if open == Some(flow) {
                                if listed[flow] {
                                    open_listed = true;
                                } else if open_listed {
                                    prop_assert_eq!(state.open_id(), "", "a flow deleted while away stayed open");
                                    open = None;
                                    copied = false;
                                    had_copy = false;
                                    frozen = None;
                                }
                            }
                        }
                    }
                }
                Op::Answer { token, ok } => {
                    let token = format!("t{token}");
                    let result = if ok { Ok(json!({})) } else { Err("refused".to_owned()) };
                    state.answered(&token, result);
                    let published = state.json();
                    prop_assert!(published["replies"].as_object().unwrap().len() <= REPLIES_KEPT);
                    prop_assert!(published["replies"].get(&token).is_some(), "the latest answer was dropped");
                    prop_assert_eq!(published["error"].as_str().unwrap(), if ok { "" } else { "refused" });
                }
                Op::AskValue { n } => {
                    if open.is_some() {
                        state.value_asked("run", &format!("node-{n}"), "out");
                    }
                }
                Op::ValueAnswer { n, generations_ago } => {
                    let generation = state.generation().saturating_sub(u64::from(generations_ago));
                    let node = format!("node-{n}");
                    let before = state.json()["value"].clone();
                    let shown = state.value_answered(generation, "run", &node, "out", Ok(json!({"type": "text", "value": n})));
                    let asked = before["nodeId"] == json!(node) && before["loading"] == json!(true);
                    if shown {
                        prop_assert!(generations_ago == 0 || generation == state.generation());
                        prop_assert_eq!(&state.json()["value"]["nodeId"], &json!(node));
                    }
                    if generations_ago == 0 && asked {
                        prop_assert!(shown, "the answer to the value shown was dropped");
                    }
                }
            }

            // What is published matches the model.
            let published = state.json();
            let open_id = open.map_or("", |f| FLOWS[f]);
            prop_assert_eq!(published["openFlowId"].as_str().unwrap(), open_id);
            prop_assert_eq!(
                published["openEnvironmentId"].as_str().unwrap(),
                open.map_or("", |f| MACHINES[home(f)])
            );
            prop_assert_eq!(published["loading"].as_bool().unwrap(), open.is_some() && !had_copy);
            // Once it came, nothing makes this machine's list unknown again.
            prop_assert_eq!(&published["listing"], &json!(false));

            // Every machine's flows, each on its machine, available while
            // that machine is online.
            let rows = published["flows"].as_array().unwrap();
            let want: Vec<&str> = FLOWS.iter().enumerate().filter(|(i, _)| seen[*i]).map(|(_, f)| *f).collect();
            prop_assert_eq!(ids(&published["flows"]), want);
            for row in rows {
                let flow = FLOWS.iter().position(|f| row["id"] == json!(f)).unwrap();
                let machine = home(flow);
                prop_assert_eq!(&row["environmentId"], &json!(MACHINES[machine]));
                prop_assert_eq!(&row["environmentLabel"], &json!(LABELS[machine]));
                prop_assert_eq!(&row["available"], &json!(online(machine, studio_online)));
            }
            if let Some(flow) = open.filter(|f| seen[*f]) {
                prop_assert_eq!(&published["flow"]["environmentId"], &json!(MACHINES[home(flow)]));
            }

            let shown = view(&published);
            if let Some(frozen) = &frozen {
                prop_assert_eq!(&shown, frozen, "an unreachable flow's view changed");
            } else {
                for (kind, of) in [("flowNode", &shown.0), ("flowEdge", &shown.1), ("flowGrant", &shown.2)] {
                    let want: Vec<String> = match open {
                        Some(flow) if copied => mc[flow]
                            .entities
                            .get(kind)
                            .map(|of| {
                                of.iter()
                                    .filter(|(_, e)| e["hidden"] != json!(true))
                                    .map(|(id, _)| id.clone())
                                    .collect()
                            })
                            .unwrap_or_default(),
                        _ => Vec::new(),
                    };
                    prop_assert_eq!(of, &want, "{} of {:?}", kind, open_id);
                }
                let newest = match open {
                    Some(flow) if copied && runs => mc[flow]
                        .entities
                        .get("flowRun")
                        .and_then(|of| {
                            of.values()
                                .max_by_key(|r| (r["startedAt"].as_str().unwrap_or("").to_owned(), r["id"].as_str().unwrap_or("").to_owned()))
                                .map(|r| r["id"].clone())
                        })
                        .unwrap_or(Value::Null),
                    _ => Value::Null,
                };
                prop_assert_eq!(&shown.3, &newest);
            }
            prop_assert_eq!(published["followsRuns"].as_bool().unwrap(), open.is_some() && runs);
            if open.is_none() {
                prop_assert!(published["value"].is_null());
            }
        }
    }
}
