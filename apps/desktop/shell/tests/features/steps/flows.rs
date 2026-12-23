//! The Flows page and its node editor (features/flows/editor.feature): the
//! FlowsPage brick shown in the window against the real `flows`
//! controller, driven by pointer and keys as the user drives it. The MC's
//! side is flows_fake.rs.

use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::keybindings::{Focus, Keymap};
use hal_c2_shell::keybindings as keymap;
use ljos::item::{KeyEvent, MouseButtons, PointerEvent};
use ljos::prelude::{ObjectId, Value as Qml};
use serde_json::{Value, json};

use crate::brick::{self, Brick};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::steps::flows_fake::{self as fake, spec_labelled};
use crate::steps::stream::{FakeStreams, answer_waiting};
use crate::world::World;
use crate::{expect, fail};

const PAGE: &str = "import QtQuick\nimport HalC2.Bricks\nFlowsPage {}";
const WIDTH: f64 = 1280.0;
const HEIGHT: f64 = 800.0;
/// Where a scenario's nodes go: a row, a card's width and a gap apart.
const COLUMN: f64 = 260.0;

/// The names in a step's "A, B".
pub fn listed(names: &str) -> Vec<String> {
    names
        .split(", ")
        .filter(|n| !n.is_empty())
        .map(str::to_owned)
        .collect()
}

/// What a scenario's drag did, for the steps that check it.
#[derive(Default)]
struct Dragged {
    node: String,
    from: (f64, f64),
    to: (f64, f64),
    window_from: (f64, f64),
    /// Calls to `flow.node.move` before the drag.
    moves_before: usize,
}

/// The zoom before the scenario's wheel: opening a flow frames it, so the
/// next step is counted from there.
#[derive(Default)]
struct ZoomedFrom(f64);

/// The world point under where the scenario opened the add menu.
#[derive(Default)]
struct MenuAt(Option<(f64, f64)>);

/// The editor's zoom steps (nodeGraph.js).
const ZOOM_STEPS: [f64; 10] = [0.25, 0.33, 0.5, 0.67, 0.8, 1.0, 1.25, 1.5, 2.0, 3.0];

pub fn flows(world: &World) -> Value {
    world.state("flows")
}

fn describe(world: &World) -> String {
    let f = flows(world);
    format!(
        "flows {:?}; open {}; nodes {}; edges {}; run {}; error {:?}; calls {:?}",
        f["flows"]
            .as_array()
            .map(|a| a.iter().map(|x| text(&x["name"])).collect::<Vec<_>>())
            .unwrap_or_default(),
        text(&f["openFlowId"]),
        show(&f["nodes"]),
        show(&f["edges"]),
        show(&f["run"]),
        text(&f["error"]),
        world
            .mc
            .calls
            .iter()
            .filter(|c| c.method.starts_with("flow."))
            .map(|c| c.method.clone())
            .collect::<Vec<_>>(),
    )
}

fn expect_shown(world: &mut World, what: &str, condition: impl Fn(&World) -> bool) -> Outcome {
    let what = what.to_owned();
    world.wait_for_with(condition, move |w| format!("{what}; {}", describe(w)))
}

fn connected(world: &mut World) -> Outcome {
    if world.shell_subscriptions() == 0 {
        world.connect()?;
    }
    Ok(())
}

pub fn calls(world: &World, method: &str) -> Vec<Value> {
    world
        .mc
        .calls
        .iter()
        .filter(|c| c.method == method)
        .map(|c| c.payload.clone())
        .collect()
}

// --- What the MC holds ------------------------------------------------------

fn find_flow(world: &mut World, name: &str) -> Option<String> {
    fake::every_flow(&mut world.mc)
        .into_iter()
        .find(|f| text(&f["name"]) == name || text(&f["id"]) == name)
        .map(|f| text(&f["id"]))
}

pub fn flow_named(world: &mut World, name: &str) -> Outcome<String> {
    match find_flow(world, name) {
        Some(id) => Ok(id),
        None => fail!("the MC has no flow {name}"),
    }
}

pub fn given(world: &mut World, method: &str, input: Value) -> Outcome<Value> {
    given_on(world, "", method, input)
}

/// What the MC of the machine `environment` ("" for this one) answers.
pub fn given_on(
    world: &mut World,
    environment: &str,
    method: &str,
    input: Value,
) -> Outcome<Value> {
    match fake::call(&mut world.mc, environment, method, &input) {
        fake::Answer::Ok(result) => {
            world.sync()?;
            Ok(result)
        }
        fake::Answer::Refused(message, _) => fail!("the MC refused flow.{method}: {message}"),
    }
}

pub fn given_flow(world: &mut World, name: &str) -> Outcome<String> {
    connected(world)?;
    if let Some(id) = find_flow(world, name) {
        return Ok(id);
    }
    let made = given(world, "create", json!({"name": name}))?;
    Ok(text(&made["flowId"]))
}

/// The node `label` in `flow`, added in the next free column when it is not.
pub fn given_node(world: &mut World, flow: &str, label: &str) -> Outcome<String> {
    let flow_id = given_flow(world, flow)?;
    if let Some(id) = node_id(world, &flow_id, label) {
        return Ok(id);
    }
    let spec = spec_labelled(label);
    expect!(!spec.is_null(), "no node type is labelled {label}");
    let column = fake::of(&mut world.mc, &flow_id, "flowNode").len() as f64;
    let made = given(
        world,
        "node.add",
        json!({"flowId": flow_id, "type": spec["type"], "position": {"x": 40.0 + column * COLUMN, "y": 60.0}}),
    )?;
    Ok(text(&made["nodeId"]))
}

fn node_id(world: &mut World, flow_id: &str, label: &str) -> Option<String> {
    let spec = spec_labelled(label);
    fake::of(&mut world.mc, flow_id, "flowNode")
        .into_iter()
        .find(|n| text(&n["label"]) == label || (n["label"].is_null() && n["type"] == spec["type"]))
        .map(|n| text(&n["id"]))
}

pub fn node_named(world: &mut World, flow_id: &str, label: &str) -> Outcome<String> {
    match node_id(world, flow_id, label) {
        Some(id) => Ok(id),
        None => fail!("the flow has no {label} node"),
    }
}

/// The first output of `from` and the first input of `to`.
fn ports(from: &str, to: &str) -> (String, String) {
    (
        text(&spec_labelled(from)["outputs"][0]["id"]),
        text(&spec_labelled(to)["inputs"][0]["id"]),
    )
}

pub fn given_wire(world: &mut World, flow: &str, from: &str, to: &str) -> Outcome {
    let a = given_node(world, flow, from)?;
    let b = given_node(world, flow, to)?;
    let flow_id = flow_named(world, flow)?;
    let (out, input) = ports(from, to);
    given(
        world,
        "edge.connect",
        json!({"flowId": flow_id, "from": {"nodeId": a, "port": out}, "to": {"nodeId": b, "port": input}}),
    )
    .map(drop)
}

// --- The page ---------------------------------------------------------------

fn page(world: &mut World) -> Outcome<Brick> {
    if let Ok(brick) = brick::shown(world)
        && brick.find(world, "flowsPage")?.is_some()
    {
        return Ok(brick);
    }
    Brick::show(world, PAGE, WIDTH, HEIGHT)?;
    brick::shown(world)
}

fn open_page(world: &mut World) -> Outcome<Brick> {
    connected(world)?;
    if world.state("route")["kind"] != "flows" {
        world.dispatch("flows.open", json!({}))?;
    }
    let brick = page(world)?;
    let names: Vec<String> = fake::every_flow(&mut world.mc)
        .iter()
        .map(|f| text(&f["name"]))
        .collect();
    expect_shown(world, "the Flows page to list the MC's flows", move |w| {
        let shown = flows(w)["flows"].as_array().map_or(0, Vec::len);
        shown == names.len()
            && names.iter().all(|n| {
                brick
                    .find_visible(w, &format!("flowRow:{n}"))
                    .ok()
                    .flatten()
                    .is_some()
            })
    })?;
    Ok(brick)
}

/// The page, open before the MC has sent which flows there are.
pub fn open_unlisted(world: &mut World) -> Outcome {
    connected(world)?;
    world.mc.part::<FakeStreams>().slow = true;
    world.dispatch("flows.open", json!({}))?;
    page(world).map(drop)
}

/// The MC sends which flows there are.
pub fn list_arrives(world: &mut World) -> Outcome {
    world.mc.part::<FakeStreams>().slow = false;
    answer_waiting(world)
}

pub fn says_loading(world: &mut World) -> Outcome {
    let brick = page(world)?;
    expect_shown(world, "the Flows page to say it is loading", move |w| {
        let shown = |name: &str| matches!(brick.find_visible(w, name), Ok(Some(_)));
        shown("flowsLoading") && !shown("flowsEmpty")
    })
}

fn row(world: &mut World, brick: Brick, name: &str) -> Outcome<ObjectId> {
    brick.item(world, &format!("flowRow:{name}"))
}

fn click_item(world: &mut World, brick: Brick, item: ObjectId) -> Outcome {
    let (x, y) = brick.at(world, item, 0.5, 0.5)?;
    world.click_at(x, y)
}

/// The inspector's control for the setting `key`: the one its type shows.
fn setting_control(world: &mut World, key: &str) -> Outcome<(Brick, ObjectId)> {
    let brick = page(world)?;
    let setting = brick.item(world, &format!("nodeSetting:{key}"))?;
    let Some(control) = brick.visible_in(world, setting, "control")? else {
        fail!("the setting {key} shows no control");
    };
    Ok((brick, control))
}

/// Waits for a `flow.node.update` of the open flow's node `label` whose
/// `key` passes `wanted`.
fn asked_to_set(
    world: &mut World,
    label: &str,
    key: &str,
    wanted: impl Fn(&Value) -> bool + 'static,
) -> Outcome {
    let flow_id = open_flow_id(world);
    let node = node_named(world, &flow_id, label)?;
    let key = key.to_owned();
    expect_shown(world, &format!("flow.node.update of {key}"), move |w| {
        calls(w, "flow.node.update")
            .iter()
            .any(|p| text(&p["nodeId"]) == node && wanted(&p["config"][&key]))
    })
}

fn click_under(world: &mut World, brick: Brick, root: ObjectId, name: &str) -> Outcome {
    let Some(item) = brick.find_under(world, root, name)? else {
        fail!("nothing named {name} under the item");
    };
    click_item(world, brick, item)
}

/// Clicks the visible item `name` (a menu's, a popup's).
fn click_visible(world: &mut World, brick: Brick, name: &str) -> Outcome {
    let shown = name.to_owned();
    world.wait_for(&format!("{name} to be shown"), move |w| {
        brick.find_visible(w, &shown).ok().flatten().is_some()
    })?;
    let Some(item) = brick.find_visible(world, name)? else {
        fail!("{name} is not shown");
    };
    click_item(world, brick, item)
}

fn row_menu(world: &mut World, brick: Brick, name: &str, entry: &str) -> Outcome {
    let row = row(world, brick, name)?;
    click_under(world, brick, row, "flowMore")?;
    click_visible(world, brick, entry)
}

/// Types `text` into the name box and saves it.
fn name_box(world: &mut World, brick: Brick, name: &str) -> Outcome {
    click_visible(world, brick, "flowNameField")?;
    let field = brick.item(world, "flowNameField")?;
    brick.write(world, field, "text", Qml::from(name))?;
    click_visible(world, brick, "flowNameSave")?;
    world.sync()
}

pub fn open_flow(world: &mut World, name: &str) -> Outcome<Brick> {
    let flow_id = flow_named(world, name)?;
    let brick = open_page(world)?;
    if text(&flows(world)["openFlowId"]) != flow_id {
        let row = row(world, brick, name)?;
        click_item(world, brick, row)?;
    }
    let count = fake::of(&mut world.mc, &flow_id, "flowNode").len();
    expect_shown(
        world,
        &format!("the flow {name} to open with its {count} nodes"),
        move |w| {
            let f = flows(w);
            text(&f["openFlowId"]) == flow_id
                && f["loading"] == json!(false)
                && f["nodes"].as_array().map_or(0, Vec::len) == count
                && brick.find_visible(w, "nodeEditor").ok().flatten().is_some()
        },
    )?;
    Ok(brick)
}

pub fn open_flow_id(world: &World) -> String {
    text(&flows(world)["openFlowId"])
}

// --- The editor -------------------------------------------------------------

fn card(world: &World, brick: Brick, label: &str) -> Outcome<ObjectId> {
    match brick.find_visible(world, &format!("flowNode:{label}"))? {
        Some(card) => Ok(card),
        None => fail!("the editor shows no {label} node; {}", describe(world)),
    }
}

fn socket(world: &World, brick: Brick, label: &str, side: &str, port: &str) -> Outcome<ObjectId> {
    match brick.find_visible(world, &format!("flowSocket:{label}:{side}:{port}"))? {
        Some(socket) => Ok(socket),
        None => fail!("the {label} node shows no {side} socket {port}"),
    }
}

/// A left-button drag from `from` to `to` through a few moves, released
/// unless `hold`.
fn drag(world: &mut World, from: (f64, f64), to: (f64, f64), hold: bool) -> Outcome {
    world.pointer(|now| PointerEvent::press(from.0, from.1, now))?;
    for step in 1..=6 {
        let t = f64::from(step) / 6.0;
        let (x, y) = (from.0 + (to.0 - from.0) * t, from.1 + (to.1 - from.1) * t);
        world.pointer(|now| PointerEvent::moved(x, y, MouseButtons::LEFT, now))?;
    }
    if !hold {
        world.pointer(|now| PointerEvent::release(to.0, to.1, now))?;
    }
    world.sync()
}

fn wire(world: &mut World, from: &str, to: &str) -> Outcome {
    let brick = page(world)?;
    let (out, input) = ports(from, to);
    let a = socket(world, brick, from, "out", &out)?;
    let b = socket(world, brick, to, "in", &input)?;
    let a = brick.at(world, a, 0.5, 0.5)?;
    let b = brick.at(world, b, 0.5, 0.5)?;
    drag(world, a, b, false)
}

/// Clicks a card's header, away from its chevron.
fn pick(world: &mut World, label: &str) -> Outcome {
    let brick = page(world)?;
    let card = card(world, brick, label)?;
    let (x, y) = brick.at_px(world, card, 120.0, 14.0)?;
    world.click_at(x, y)
}

pub fn titles(world: &World) -> Vec<String> {
    let types = fake::node_types();
    flows(world)["nodes"]
        .as_array()
        .map(|nodes| {
            nodes
                .iter()
                .map(|n| {
                    if n["label"].is_string() && !text(&n["label"]).is_empty() {
                        return text(&n["label"]);
                    }
                    types
                        .as_array()
                        .and_then(|t| t.iter().find(|s| s["type"] == n["type"]))
                        .map(|s| text(&s["label"]))
                        .unwrap_or_else(|| text(&n["type"]))
                })
                .collect()
        })
        .unwrap_or_default()
}

fn wires_shown(world: &World, brick: Brick) -> usize {
    flows(world)["edges"]
        .as_array()
        .map(|edges| {
            edges
                .iter()
                .filter(|e| {
                    brick
                        .find_visible(world, &format!("flowWire:{}", text(&e["id"])))
                        .ok()
                        .flatten()
                        .is_some()
                })
                .count()
        })
        .unwrap_or(0)
}

fn position_of(world: &World, node_id: &str) -> (f64, f64) {
    flows(world)["nodes"]
        .as_array()
        .and_then(|nodes| nodes.iter().find(|n| text(&n["id"]) == node_id).cloned())
        .map(|n| {
            (
                n["position"]["x"].as_f64().unwrap_or(0.0),
                n["position"]["y"].as_f64().unwrap_or(0.0),
            )
        })
        .unwrap_or_default()
}

fn node_state(world: &World, node_id: &str) -> Value {
    flows(world)["nodes"]
        .as_array()
        .and_then(|nodes| nodes.iter().find(|n| text(&n["id"]) == node_id).cloned())
        .unwrap_or(Value::Null)
}

/// Whether `card` shows a run error under it.
fn failing(world: &World, brick: Brick, card: ObjectId) -> bool {
    brick
        .find_under(world, card, "flowNodeError")
        .ok()
        .flatten()
        .is_some_and(|e| brick.flag(world, e, "visible"))
}

fn three_in_a_row(world: &mut World) -> Outcome<Brick> {
    for label in ["Manual trigger", "Template", "Post to Slack"] {
        given_node(world, "Row", label)?;
    }
    open_flow(world, "Row")
}

fn editor(world: &World, brick: Brick) -> Outcome<ObjectId> {
    brick.item(world, "nodeEditor")
}

fn zoom(world: &World, brick: Brick) -> f64 {
    editor(world, brick)
        .ok()
        .and_then(|e| brick.text_of(world, e, "zoom").parse().ok())
        .unwrap_or(0.0)
}

/// The node a waiting run's proposal is on (a "Proposal" node the fake's
/// catalog has no type for: the run's entry is what the page reads).
pub const PROPOSAL_NODE: &str = "propose";

/// The button for the user's "approves" or "rejects".
pub fn proposal_button(verb: &str) -> &'static str {
    if verb.starts_with("approve") {
        "flowProposalApprove"
    } else {
        "flowProposalReject"
    }
}

/// The decision `flow.run.decide` carries for "approve" or "reject".
pub fn decision_of(verb: &str) -> &'static str {
    if verb.starts_with("approve") {
        "approved"
    } else {
        "rejected"
    }
}

/// The page shows the proposal `said` the run waits on.
pub fn proposal_shown(world: &mut World, said: &str) -> Outcome {
    let brick = page(world)?;
    let said = said.to_owned();
    expect_shown(world, &format!("the proposal {said}"), move |w| {
        brick
            .find_visible(w, "flowProposal")
            .ok()
            .flatten()
            .is_some_and(|p| brick.text_of(w, p, "text").contains(&said))
    })
}

/// The user "approves" or "rejects" the proposal on the page.
pub fn decide(world: &mut World, verb: &str) -> Outcome {
    let brick = page(world)?;
    brick.click(world, proposal_button(verb))?;
    world.sync()
}

/// The page shows no proposal.
pub fn no_proposal(world: &mut World) -> Outcome {
    let brick = page(world)?;
    expect_shown(world, "no proposal", move |w| {
        brick
            .find_visible(w, "flowProposal")
            .ok()
            .flatten()
            .is_none()
    })
}

/// Whether the MC was asked to decide the proposal of `run` as `decision`.
pub fn asked_to_decide(world: &World, flow_id: &str, run: &str, decision: &str) -> bool {
    calls(world, "flow.run.decide").iter().any(|p| {
        text(&p["flowId"]) == flow_id
            && text(&p["runId"]) == run
            && text(&p["nodeId"]) == PROPOSAL_NODE
            && text(&p["decision"]) == decision
    })
}

pub fn latest_run(world: &mut World, flow_id: &str) -> Value {
    let mut runs = fake::of(&mut world.mc, flow_id, "flowRun");
    runs.sort_by_key(|r| text(&r["id"]));
    runs.pop().unwrap_or(Value::Null)
}

// --- What the phone's steps share -------------------------------------------

/// The Flows page is the route and its list is shown.
pub fn page_shown(world: &mut World) -> Outcome {
    expect_shown(world, "the route to be the Flows page", |w| {
        w.state("route")["kind"] == "flows"
    })?;
    // The centre shows FlowsPage for that route (js/centreViews.js); it lists them.
    let brick = page(world)?;
    expect_shown(world, "the Flows page's list", move |w| {
        brick.find_visible(w, "flowsList").ok().flatten().is_some()
    })
}

/// The Flows page lists `names` ("A, B"), in that order.
pub fn page_lists(world: &mut World, names: &str) -> Outcome {
    let brick = page(world)?;
    let what = format!("the Flows page to list {names}");
    let names = listed(names);
    expect_shown(world, &what, move |w| {
        let shown: Vec<String> = flows(w)["flows"]
            .as_array()
            .map(|a| a.iter().map(|f| text(&f["name"])).collect())
            .unwrap_or_default();
        shown == names
            && names.iter().all(|n| {
                brick
                    .find_visible(w, &format!("flowRow:{n}"))
                    .ok()
                    .flatten()
                    .is_some()
            })
    })
}

/// The flow `name` is open in the node editor.
pub fn open_in_editor(world: &mut World, name: &str) -> Outcome {
    let brick = page(world)?;
    let name = name.to_owned();
    expect_shown(world, &format!("{name} to be open"), move |w| {
        let f = flows(w);
        text(&f["flow"]["name"]) == name
            && brick
                .find_visible(w, "flowTitle")
                .ok()
                .flatten()
                .is_some_and(|t| brick.text_of(w, t, "text") == name)
            && brick.find_visible(w, "nodeEditor").ok().flatten().is_some()
    })
}

/// The editor shows the nodes `names` ("A, B").
pub fn editor_shows(world: &mut World, names: &str) -> Outcome {
    let brick = page(world)?;
    let what = format!("the editor to show {names}");
    let mut names = listed(names);
    names.sort();
    expect_shown(world, &what, move |w| {
        let mut shown = titles(w);
        shown.sort();
        names.iter().all(|n| {
            brick
                .find_visible(w, &format!("flowNode:{n}"))
                .ok()
                .flatten()
                .is_some()
        }) && (shown == names || (names.len() == 1 && shown.contains(&names[0])))
    })
}

/// The editor shows `count` wires.
pub fn editor_wires(world: &mut World, count: usize) -> Outcome {
    let brick = page(world)?;
    expect_shown(
        world,
        &format!("the editor to show {count} wires"),
        move |w| {
            flows(w)["edges"].as_array().map_or(0, Vec::len) == count
                && wires_shown(w, brick) == count
        },
    )
}

// --- A plugin's flow -------------------------------------------------------

/// The flow a plugin's scenario is about, for the steps that say "it".
#[derive(Default)]
pub struct PluginFlow(pub String);

/// Lists the plugin's flow `id` with a node of the user's own beside the
/// plugin's, and returns its name.
pub fn plugin_flow(world: &mut World, id: &str) -> Outcome<String> {
    expect!(id == fake::SHIPPER_FLOW, "the fake MC ships no flow {id}");
    connected(world)?;
    fake::put_shipper_flow(&mut world.mc);
    world.sync()?;
    world.part::<PluginFlow>().0 = id.to_owned();
    let name = fake::flows(&mut world.mc)
        .into_iter()
        .find(|f| f["id"] == id)
        .map(|f| text(&f["name"]))
        .unwrap_or_default();
    given_node(world, &name, "Template")?;
    Ok(name)
}

fn open_plugin_flow(world: &mut World) -> Outcome<Brick> {
    let id = world.part::<PluginFlow>().0.clone();
    let name = plugin_flow(world, &id)?;
    open_flow(world, &name)
}

/// The title the editor gives the node `node_id` of the open flow.
fn title_of(world: &World, node_id: &str) -> Outcome<String> {
    let nodes = flows(world)["nodes"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    let Some(at) = nodes.iter().position(|n| text(&n["id"]) == node_id) else {
        fail!("the open flow has no node {node_id}; {}", describe(world));
    };
    Ok(titles(world)[at].clone())
}

/// Opens the inspector on the node `node_id` of the open flow.
fn inspect(world: &mut World, node_id: &str) -> Outcome<Brick> {
    let brick = page(world)?;
    let title = title_of(world, node_id)?;
    pick(world, &title)?;
    expect_shown(world, &format!("the inspector to show {title}"), move |w| {
        brick
            .find_visible(w, "nodeInspectorLabel")
            .ok()
            .flatten()
            .is_some_and(|l| {
                brick.text_of(w, l, "text") == title
                    || brick.text_of(w, l, "placeholderText") == title
            })
    })?;
    Ok(brick)
}

/// Whether `name` under `root` is shown.
fn shows(world: &World, brick: Brick, root: ObjectId, name: &str) -> bool {
    brick
        .find_under(world, root, name)
        .ok()
        .flatten()
        .is_some_and(|item| brick.flag(world, item, "visible"))
}

/// Changes the plugin's prompt on `node` of the plugin's flow, as the MC takes it.
fn change_prompt(world: &mut World, flow: &str, node: &str, prompt: &str) -> Outcome {
    plugin_flow(world, flow)?;
    given(
        world,
        "node.update",
        json!({"flowId": flow, "nodeId": node, "config": {"prompt": prompt}}),
    )
    .map(drop)
}

/// The open flow shows no node as changed from its plugin's.
fn no_changes(world: &mut World) -> Outcome {
    let brick = page(world)?;
    expect_shown(world, "no node to show changes", move |w| {
        let nodes = flows(w)["nodes"].as_array().cloned().unwrap_or_default();
        let titles = titles(w);
        !nodes.is_empty()
            && nodes.iter().zip(&titles).all(|(node, title)| {
                node["overrides"].as_array().is_none_or(Vec::is_empty)
                    && brick
                        .find_visible(w, &format!("flowNode:{title}"))
                        .ok()
                        .flatten()
                        .is_some_and(|card| !shows(w, brick, card, "flowNodeChanged"))
            })
            && brick.find_visible(w, "nodeReset").ok().flatten().is_none()
    })
}

fn register_plugin_flows(steps: &mut Steps) {
    steps.step(
        &format!("the flow {Q} open in the editor"),
        |world, c, _| {
            plugin_flow(world, &c[0])?;
            open_plugin_flow(world).map(drop)
        },
    );
    steps.step(
        &format!("the node {Q} shows that it came from the plugin {Q}"),
        |world, c, _| {
            let brick = page(world)?;
            let title = title_of(world, &c[0])?;
            let mine = card(world, brick, "Template")?;
            let theirs = card(world, brick, &title)?;
            expect!(
                shows(world, brick, theirs, "flowNodeOrigin"),
                "the {title} node does not show it came from a plugin"
            );
            expect!(
                !shows(world, brick, mine, "flowNodeOrigin"),
                "the user's own node shows it came from a plugin"
            );
            inspect(world, &c[0])?;
            let said = format!("From the plugin {}", c[1]);
            expect_shown(world, &format!("the inspector to say {said}"), move |w| {
                brick
                    .find_visible(w, "nodeInspectorOrigin")
                    .ok()
                    .flatten()
                    .is_some_and(|l| brick.text_of(w, l, "text") == said)
            })
        },
    );
    steps.step(
        &format!("the user set the prompt of the node {Q} in the flow {Q} to {Q}"),
        |world, c, _| change_prompt(world, &c[1], &c[0], &c[2]),
    );
    steps.step(
        &format!("the user changed the node {Q} in the flow {Q}"),
        |world, c, _| change_prompt(world, &c[1], &c[0], "Be brief."),
    );
    steps.step(&format!("the user inspects the node {Q}"), |world, c, _| {
        open_plugin_flow(world)?;
        inspect(world, &c[0]).map(drop)
    });
    steps.step(
        &format!("the prompt shows {Q} with the plugin's prompt as a ghost beside it"),
        |world, c, _| {
            let brick = page(world)?;
            let theirs = text(&fake::spec_shipped(&mut world.mc, "ask")["config"]["prompt"]);
            let (mine, ghost) = (c[0].clone(), format!("The plugin's: {theirs}"));
            expect_shown(
                world,
                &format!("the prompt to show {mine} beside {ghost}"),
                move |w| {
                    let Ok(Some(setting)) = brick.find_visible(w, "nodeSetting:prompt") else {
                        return false;
                    };
                    let field = brick.find_under(w, setting, "control").ok().flatten();
                    let shadow = brick
                        .find_under(w, setting, "nodeSettingGhost")
                        .ok()
                        .flatten();
                    field.is_some_and(|f| brick.text_of(w, f, "text") == mine)
                        && shadow.is_some_and(|g| {
                            brick.flag(w, g, "visible") && brick.text_of(w, g, "text") == ghost
                        })
                },
            )
        },
    );
    steps.step(
        &format!("the user resets the node {Q} from the editor"),
        |world, c, _| {
            open_plugin_flow(world)?;
            let brick = inspect(world, &c[0])?;
            click_visible(world, brick, "nodeReset")?;
            world.sync()
        },
    );
    steps.step(&format!("the node {Q} shows no changes"), |world, c, _| {
        let node = c[0].clone();
        expect_shown(world, "the MC to be asked to reset it", move |w| {
            calls(w, "flow.node.reset")
                .iter()
                .any(|p| p["nodeIds"] == json!([node]))
        })?;
        no_changes(world)
    });
    steps.step(
        &format!("the flow {Q} held because an override conflicts"),
        |world, c, _| {
            change_prompt(world, &c[0], "ask", "Be brief.")?;
            crate::steps::space_fake::put(
                &mut world.mc,
                fake::INDEX,
                "flow",
                &c[0],
                json!({"s": {"held": {
                    "code": "overrideConflict", "nodeId": "ask",
                    "reason": "The plugin's update made “Ask” a different kind of node. Reset it to take the plugin's.",
                }}}),
            );
            world.sync()
        },
    );
    steps.step("the user opens it in the editor", |world, _, _| {
        open_plugin_flow(world).map(drop)
    });
    steps.step(
        "the editor says why it is held and offers to reset the node it names",
        |world, _, _| {
            let brick = page(world)?;
            let flow_id = open_flow_id(world);
            let reason = text(
                &fake::flows(&mut world.mc)
                    .into_iter()
                    .find(|f| text(&f["id"]) == flow_id)
                    .map(|f| f["held"]["reason"].clone())
                    .unwrap_or(Value::Null),
            );
            expect!(!reason.is_empty(), "the MC does not hold the flow");
            expect_shown(world, &format!("the editor to say {reason}"), move |w| {
                brick
                    .find_visible(w, "flowHeld")
                    .ok()
                    .flatten()
                    .is_some_and(|l| brick.text_of(w, l, "text") == reason)
                    && brick
                        .find_visible(w, "flowHeldResetNode")
                        .ok()
                        .flatten()
                        .is_some_and(|b| brick.text_of(w, b, "text") == "Reset Ask")
            })?;
            // Taking the offer puts the node back and lets the flow go.
            click_visible(world, brick, "flowHeldResetNode")?;
            expect_shown(world, "the hold to go once the node is reset", move |w| {
                calls(w, "flow.node.reset")
                    .iter()
                    .any(|p| text(&p["flowId"]) == flow_id && p["nodeIds"] == json!(["ask"]))
                    && flows(w)["flow"]["held"].is_null()
                    && brick.find_visible(w, "flowHeld").ok().flatten().is_none()
            })
        },
    );
    steps.step("the user resets the flow from the editor", |world, _, _| {
        let brick = open_plugin_flow(world)?;
        brick.click(world, "flowEditorMore")?;
        click_visible(world, brick, "flowEditorReset")?;
        click_visible(world, brick, "flowResetConfirm")?;
        world.sync()
    });
    steps.step("no node of the flow shows changes", |world, _, _| {
        let flow_id = open_flow_id(world);
        expect_shown(world, "the MC to be asked to reset the flow", move |w| {
            calls(w, "flow.reset")
                .iter()
                .any(|p| text(&p["flowId"]) == flow_id)
        })?;
        no_changes(world)?;
        let brick = page(world)?;
        expect_shown(
            world,
            "the user's own node to go with the reset",
            move |w| {
                brick
                    .find_visible(w, "flowNode:Template")
                    .ok()
                    .flatten()
                    .is_none()
            },
        )
    });
    steps.step(
        &format!("the user duplicates the flow from the editor as {Q}"),
        |world, c, _| {
            let brick = page(world)?;
            brick.click(world, "flowEditorMore")?;
            click_visible(world, brick, "flowEditorDuplicate")?;
            name_box(world, brick, &c[0])
        },
    );
    steps.step(
        &format!("the editor opens the user's flow {Q}"),
        |world, c, _| {
            open_in_editor(world, &c[0])?;
            let brick = page(world)?;
            expect_shown(world, "the copy to be the user's own", move |w| {
                let f = flows(w);
                f["flow"]["owner"]["type"] == "user"
                    && f["nodes"].as_array().is_some_and(|nodes| {
                        !nodes.is_empty() && nodes.iter().all(|n| n["origin"] == "user")
                    })
                    && brick
                        .find_visible(w, "flowNodeOrigin")
                        .ok()
                        .flatten()
                        .is_none()
            })
        },
    );

    // --- What a held flow waits for (capabilities.feature) ---
    steps.step(
        &format!("the flow {Q} held for its aws.billing node reading with {Q}"),
        |world, c, _| {
            let node = given_node(world, &c[0], "AWS Cost Explorer")?;
            let flow_id = flow_named(world, &c[0])?;
            given(
                world,
                "node.update",
                json!({"flowId": flow_id, "nodeId": node, "config": {"connections": ["prod"]}}),
            )?;
            let need = json!({
                "nodeId": node, "permission": "aws:read",
                "scope": {"connections": ["prod"], "ops": ["ce:GetCostAndUsage"]},
                "consent": format!("AWS Cost Explorer may read billing data with {}", c[1]),
            });
            fake::fake(&mut world.mc)
                .needs
                .insert(flow_id.clone(), vec![need]);
            fake::rehold(&mut world.mc, &flow_id);
            world.sync()
        },
    );
    steps.step(&format!("the aws.billing node says {Q}"), |world, c, _| {
        let brick = page(world)?;
        let said = c[0].clone();
        expect_shown(world, &format!("the node to say {said}"), move |w| {
            brick
                .find_visible(w, "flowNode:AWS Cost Explorer")
                .ok()
                .flatten()
                .and_then(|card| brick.find_under(w, card, "flowNodeNeeds").ok().flatten())
                .is_some_and(|l| brick.flag(w, l, "visible") && brick.text_of(w, l, "text") == said)
        })
    });
    steps.step("the user grants it", |world, _, _| {
        let brick = page(world)?;
        // The held banner shows the node; its inspector asks for the grant.
        click_visible(world, brick, "flowHeldShowNode")?;
        click_visible(world, brick, "nodeGrant")?;
        world.sync()
    });
    steps.step(&format!("the flow {Q} is no longer held"), |world, c, _| {
        let flow_id = flow_named(world, &c[0])?;
        let brick = page(world)?;
        expect_shown(
            world,
            "the hold to go, and the grant to be listed",
            move |w| {
                calls(w, "flow.grant").iter().any(|p| {
                text(&p["flowId"]) == flow_id && text(&p["permission"]) == "aws:read"
            }) && flows(w)["flow"]["held"].is_null()
                && brick.find_visible(w, "flowHeld").ok().flatten().is_none()
                // The way back: the grant is listed with its revoke.
                && brick
                    .find_visible(w, "nodeGranted:aws:read")
                    .ok()
                    .flatten()
                    .is_some_and(|g| shows(w, brick, g, "nodeRevoke"))
            },
        )
    });
}

// --- Every machine's flows (features/flows/cluster.feature) ----------------

/// The label the Flows page gives the machine `machine`.
fn machine_label(machine: &str) -> String {
    if machine == "this machine" {
        "This machine".into()
    } else {
        machine.to_owned()
    }
}

/// Joins `name` to this machine's cluster, once.
fn member(world: &mut World, name: &str) -> Outcome {
    connected(world)?;
    if !world.mc.members.iter().any(|m| m == name) {
        world.mc.join_named(name);
    }
    world.sync()
}

/// What a flow row says of its machine, "" when it says nothing.
fn row_machine(world: &World, brick: Brick, name: &str) -> String {
    let Ok(Some(row)) = brick.find_visible(world, &format!("flowRow:{name}")) else {
        return String::new();
    };
    match brick.visible_in(world, row, "flowMachine") {
        Ok(Some(caption)) => brick.text_of(world, caption, "text"),
        _ => String::new(),
    }
}

/// Picks `label` in the new flow's machine choice, with the keyboard.
fn choose_machine(world: &mut World, brick: Brick, label: &str) -> Outcome {
    let choice = brick.item(world, "flowMachineChoice")?;
    expect!(
        brick.flag(world, choice, "visible"),
        "the new flow offers no machine choice"
    );
    brick.write(world, choice, "focus", Qml::Bool(true))?;
    for _ in 0..8 {
        if brick.text_of(world, choice, "displayText") == label {
            return Ok(());
        }
        expect!(
            brick.press(world, "arrowdown")?,
            "the machine choice took no key"
        );
    }
    let shown = brick.text_of(world, choice, "displayText");
    fail!("the machine choice cannot reach {label}; it shows {shown}")
}

/// The flows' subscriptions to the machine `environment`, as the MC sees them.
fn followed_on(world: &World, environment: &str) -> Vec<i64> {
    world
        .mc
        .subscribers("stream")
        .into_iter()
        .filter(|id| {
            let shape = world.mc.shape_of(*id);
            text(&shape["environment"]) == environment
                && (shape["stream"] == "flows" || text(&shape["stream"]).starts_with("flow:"))
        })
        .collect()
}

fn register_cluster(steps: &mut Steps) {
    steps.step(
        &format!("the machine {Q} is in this machine's cluster"),
        |world, c, _| member(world, &c[0]),
    );
    steps.step(&format!("the flow {Q} on this machine"), |world, c, _| {
        given_flow(world, &c[0]).map(|_| ())
    });
    steps.step(&format!("the flow {Q} on {Q}"), |world, c, _| {
        member(world, &c[1])?;
        given_on(world, &c[1], "create", json!({"name": c[0]})).map(|_| ())
    });
    steps.step(
        &format!("the user creates a flow {Q} on {Q}"),
        |world, c, _| {
            let brick = open_page(world)?;
            brick.click(world, "flowsNew")?;
            choose_machine(world, brick, &machine_label(&c[1]))?;
            name_box(world, brick, &c[0])
        },
    );
    steps.step(
        &format!("the flow {Q} is listed on (this machine|{Q})(?: as (available|unavailable))?"),
        |world, c, _| {
            let name = c[0].clone();
            let label = machine_label(if c[1] == "this machine" { &c[1] } else { &c[2] });
            let available = c.get(3).filter(|a| !a.is_empty()).map(|a| a == "available");
            let brick = page(world)?;
            let caption = match available {
                Some(false) => format!("{label} · offline"),
                _ => label.clone(),
            };
            expect_shown(
                world,
                &format!("the flow {name} to be listed on {caption}"),
                move |w| {
                    let listed = flows(w)["flows"].as_array().cloned().unwrap_or_default();
                    let Some(row) = listed.iter().find(|f| text(&f["name"]) == name) else {
                        return false;
                    };
                    text(&row["environmentLabel"]) == label
                        && available.is_none_or(|a| row["available"] == a)
                        && row_machine(w, brick, &name) == caption
                },
            )
        },
    );
    steps.step(
        &format!("the machine {Q} was asked to rename the flow"),
        |world, c, _| {
            let asked = world
                .mc
                .calls
                .iter()
                .any(|call| call.method == "flow.rename" && call.environment == c[0]);
            expect!(
                asked,
                "{} was not asked to rename it; {}",
                c[0],
                describe(world)
            );
            Ok(())
        },
    );
    steps.step("this machine was not asked to rename it", |world, _, _| {
        let own = world.mc.environment_id.clone();
        let asked = world.mc.calls.iter().any(|call| {
            call.method == "flow.rename" && (call.environment.is_empty() || call.environment == own)
        });
        expect!(
            !asked,
            "this machine was asked to rename it; {}",
            describe(world)
        );
        Ok(())
    });
    // As the MC does when a member is lost: each subscription to it ends
    // with an error and is forgotten, and `shell.mc` says it is down.
    steps.step(&format!("the machine {Q} goes offline"), |world, c, _| {
        world.mc.set_online(&c[0], false);
        for id in followed_on(world, &c[0]) {
            world
                .mc
                .send(&json!({"t": "error", "id": id, "reason": crate::fake_mc::UNAVAILABLE}));
            world.mc.forget(id);
        }
        world.sync()
    });
    steps.step(&format!("the machine {Q} comes back"), |world, c, _| {
        world.mc.set_online(&c[0], true);
        world.sync()
    });
}

pub fn register(steps: &mut Steps) {
    register_cluster(steps);
    register_plugin_flows(steps);
    steps.extension(fake::extension);

    // --- The page ---
    steps.step(
        &format!("the user runs {Q} from the command palette"),
        |world, c, _| {
            connected(world)?;
            let commands = Commands::of(world.engine());
            let Some(row) = commands.rows().into_iter().find(|r| r.title == c[0]) else {
                fail!("the palette has no command {}", c[0]);
            };
            expect!(
                commands.run(world.engine(), &row.command),
                "{} did not run",
                c[0]
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the user presses the {Q} keybinding"),
        |world, c, _| {
            connected(world)?;
            let keymap = Keymap::of(world.engine());
            let Some(binding) = keymap.bindings().into_iter().find(|b| b.command == c[0]) else {
                fail!("nothing is bound to {}", c[0]);
            };
            let sequence = keymap::sequence(&binding.shortcut, keymap.mac());
            expect!(
                keymap.press(world.engine(), &sequence, Focus::default()),
                "{sequence} did nothing"
            );
            world.sync()
        },
    );
    steps.step("the Flows page is shown", |world, _, _| page_shown(world));
    steps.step(
        &format!("the environment has flows {Q}(?: and {Q})?"),
        |world, c, _| {
            for name in c.iter().filter(|n| !n.is_empty()) {
                given_flow(world, name)?;
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the environment has a flow {Q} held because {Q}"),
        |world, c, _| {
            let id = given_flow(world, &c[0])?;
            crate::steps::space_fake::put(
                &mut world.mc,
                fake::INDEX,
                "flow",
                &id,
                json!({"s": {"held": {"code": "pluginOff", "reason": c[1]}}}),
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the environment has a flow {Q} whose trigger says {Q}"),
        |world, c, _| {
            let id = given_flow(world, &c[0])?;
            let patch = json!({"s": {"triggerError": c[1]}});
            crate::steps::space_fake::put(&mut world.mc, fake::INDEX, "flow", &id, patch);
            world.sync()
        },
    );
    steps.step(
        &format!("the trigger of {Q} reaches its source again"),
        |world, c, _| {
            let id = flow_named(world, &c[0])?;
            let patch = json!({"s": {"triggerError": null}});
            crate::steps::space_fake::put(&mut world.mc, fake::INDEX, "flow", &id, patch);
            world.sync()
        },
    );
    steps.step("the user opens the Flows page", |world, _, _| {
        open_page(world).map(drop)
    });
    steps.step(
        "the user opens the Flows page before the environment has listed its flows",
        |world, _, _| open_unlisted(world),
    );
    steps.step(
        "the Flows page says it is loading the flows",
        |world, _, _| says_loading(world),
    );
    steps.step("the environment lists its flows", |world, _, _| {
        list_arrives(world)
    });
    steps.step(&format!("the Flows page lists {Q}"), |world, c, _| {
        page_lists(world, &c[0])
    });
    steps.step(
        &format!("the user creates a flow named {Q}"),
        |world, c, _| {
            let brick = open_page(world)?;
            brick.click(world, "flowsNew")?;
            name_box(world, brick, &c[0])
        },
    );
    steps.step(
        &format!("the flow {Q} is open in the editor"),
        |world, c, _| open_in_editor(world, &c[0]),
    );
    steps.step(
        &format!("the user renames the flow {Q} to {Q}"),
        |world, c, _| {
            let brick = open_page(world)?;
            row_menu(world, brick, &c[0], "flowMenuRename")?;
            name_box(world, brick, &c[1])
        },
    );
    steps.step(&format!("the user deletes the flow {Q}"), |world, c, _| {
        let brick = open_page(world)?;
        row_menu(world, brick, &c[0], "flowMenuDelete")?;
        click_visible(world, brick, "flowDeleteConfirm")?;
        world.sync()
    });
    steps.step(
        &format!("the user turns the flow {Q} (on|off)"),
        |world, c, _| {
            let id = flow_named(world, &c[0])?;
            let on = c[1] == "on";
            // The scenario starts from the other state.
            crate::steps::space_fake::put(
                &mut world.mc,
                fake::INDEX,
                "flow",
                &id,
                json!({"s": {"enabled": !on}}),
            );
            world.sync()?;
            let brick = open_page(world)?;
            expect_shown(world, "the switch to show the flow's state", move |w| {
                brick
                    .find_visible(w, "flowEnabled")
                    .ok()
                    .flatten()
                    .is_some_and(|s| brick.flag(w, s, "checked") != on)
            })?;
            let row = row(world, brick, &c[0])?;
            click_under(world, brick, row, "flowEnabled")?;
            world.sync()
        },
    );
    steps.step(
        &format!("the user stops the flow {Q} keeping its trigger's values"),
        |world, c, _| {
            let brick = open_page(world)?;
            row_menu(world, brick, &c[0], "flowMenuKeepTriggerValues")?;
            world.sync()
        },
    );
    steps.step(
        &format!("the MC is asked to stop {Q} keeping its trigger's values"),
        |world, c, _| {
            let flow_id = flow_named(world, &c[0])?;
            expect_shown(world, "flow.setKeepTriggerValues", move |w| {
                calls(w, "flow.setKeepTriggerValues").iter().any(|p| {
                    text(&p["flowId"]) == flow_id && p["keepTriggerValues"] == json!(false)
                }) && flows(w)["flows"].as_array().is_some_and(|a| {
                    a.iter().any(|f| {
                        text(&f["id"]) == flow_id && f["keepTriggerValues"] == json!(false)
                    })
                })
            })
        },
    );
    steps.step(&format!("the flow {Q} is shown (on|off)"), |world, c, _| {
        let brick = page(world)?;
        let (name, on) = (c[0].clone(), c[1] == "on");
        expect_shown(world, &format!("{name} to be shown {}", c[1]), move |w| {
            let listed_on = flows(w)["flows"]
                .as_array()
                .and_then(|a| a.iter().find(|f| text(&f["name"]) == name).cloned())
                .is_some_and(|f| f["enabled"] == json!(on));
            let Ok(row) = brick.item(w, &format!("flowRow:{name}")) else {
                return false;
            };
            let switch = brick.find_under(w, row, "flowEnabled").ok().flatten();
            let status = brick.find_under(w, row, "flowStatus").ok().flatten();
            listed_on
                && switch.is_some_and(|s| brick.flag(w, s, "checked") == on)
                && status
                    .is_some_and(|s| brick.text_of(w, s, "text") == if on { "On" } else { "Off" })
        })
    });
    steps.step(
        &format!("the flow {Q} (says|no longer says) {Q}"),
        |world, c, _| {
            let brick = page(world)?;
            let (name, says, said) = (c[0].clone(), c[1] == "says", c[2].clone());
            expect_shown(world, &format!("{name} to {} {said}", c[1]), move |w| {
                let Ok(row) = brick.item(w, &format!("flowRow:{name}")) else {
                    return false;
                };
                let status = brick.find_under(w, row, "flowStatus").ok().flatten();
                status.is_some_and(|s| (brick.text_of(w, s, "text") == said) == says)
            })
        },
    );

    // --- The graph ---
    steps.step(
        &format!("the flow {Q} has a {Q} node wired to a {Q} node"),
        |world, c, _| given_wire(world, &c[0], &c[1], &c[2]),
    );
    steps.step(
        &format!("the flow {Q} has a {Q} node and a {Q} node"),
        |world, c, _| {
            given_node(world, &c[0], &c[1])?;
            given_node(world, &c[0], &c[2]).map(drop)
        },
    );
    steps.step(&format!("the flow {Q} has a {Q} node"), |world, c, _| {
        given_node(world, &c[0], &c[1]).map(drop)
    });
    steps.step(
        &format!("the flow {Q} has a collapsed {Q} node"),
        |world, c, _| {
            let node = given_node(world, &c[0], &c[1])?;
            let flow_id = flow_named(world, &c[0])?;
            given(
                world,
                "node.update",
                json!({"flowId": flow_id, "nodeId": node, "collapsed": true}),
            )
            .map(drop)
        },
    );
    steps.step(&format!("the user opens the flow {Q}"), |world, c, _| {
        given_flow(world, &c[0])?;
        open_flow(world, &c[0]).map(drop)
    });
    steps.step(&format!("the user has the flow {Q} open"), |world, c, _| {
        given_flow(world, &c[0])?;
        open_flow(world, &c[0]).map(drop)
    });
    steps.step(
        &format!("the editor shows the nodes? {Q}"),
        |world, c, _| editor_shows(world, &c[0]),
    );
    steps.step("the editor shows (\\d+) wires?", |world, c, _| {
        editor_wires(world, c[0].parse().unwrap_or(0))
    });
    steps.step(
        &format!("another client adds a {Q} node to {Q}"),
        |world, c, _| given_node(world, &c[1], &c[0]).map(drop),
    );
    steps.step("the user closes the flow", |world, _, _| {
        let brick = page(world)?;
        brick.click(world, "flowClose")?;
        world.sync()
    });
    steps.step(
        &format!("the client no longer follows the flow {Q}"),
        |world, c, _| {
            let stream = fake::stream_of(&flow_named(world, &c[0])?);
            expect_shown(world, &format!("nobody to follow {stream}"), move |w| {
                text(&flows(w)["openFlowId"]).is_empty()
                    && !w
                        .mc
                        .subscribers("stream")
                        .into_iter()
                        .any(|id| text(&w.mc.shape_of(id)["stream"]) == stream)
            })
        },
    );

    // --- Editing ---
    steps.step(
        &format!("the user adds a {Q} node from the add menu"),
        |world, c, _| {
            let brick = page(world)?;
            brick.click(world, "flowAddNode")?;
            click_visible(world, brick, &format!("nodeAddType:{}", c[0]))?;
            world.sync()
        },
    );
    steps.step(
        &format!("the MC is asked to add a {Q} node to {Q}"),
        |world, c, _| {
            let flow_id = flow_named(world, &c[1])?;
            let (kind, flow) = (c[0].clone(), flow_id);
            expect_shown(world, &format!("flow.node.add {kind}"), move |w| {
                calls(w, "flow.node.add")
                    .iter()
                    .any(|p| text(&p["type"]) == kind && text(&p["flowId"]) == flow)
            })
        },
    );
    steps.step(
        &format!("the user opens the add menu on the canvas and adds a {Q} node"),
        |world, c, _| {
            let brick = page(world)?;
            let editor = editor(world, brick)?;
            let number = |name: &str| {
                brick
                    .text_of(world, editor, name)
                    .parse::<f64>()
                    .unwrap_or(f64::NAN)
            };
            let (width, height) = (number("width"), number("height"));
            let (pan_x, pan_y, zoom) = (number("panX"), number("panY"), number("zoom"));
            // Low on the right, clear of the cards the flow opens with.
            let (fx, fy) = (0.85, 0.85);
            let (x, y) = brick.at(world, editor, fx, fy)?;
            world.part::<MenuAt>().0 =
                Some(((fx * width - pan_x) / zoom, (fy * height - pan_y) / zoom));
            world.click_at_with(x, y, MouseButtons::RIGHT, ljos::item::Modifiers::empty())?;
            click_visible(world, brick, &format!("nodeAddType:{}", c[0]))?;
            world.sync()
        },
    );
    steps.step(
        "the MC is asked to add the node under where the add menu was opened",
        |world, _, _| {
            let Some((x, y)) = world.part::<MenuAt>().0 else {
                fail!("the add menu was not opened on the canvas");
            };
            let at = (x.round(), y.round());
            expect_shown(world, &format!("flow.node.add at {at:?}"), move |w| {
                calls(w, "flow.node.add").iter().any(|p| {
                    p["position"]["x"].as_f64() == Some(at.0)
                        && p["position"]["y"].as_f64() == Some(at.1)
                })
            })
        },
    );
    steps.step(
        &format!("the user searches the add menu for {Q}"),
        |world, c, _| {
            let brick = page(world)?;
            brick.click(world, "flowAddNode")?;
            world.wait_for("the add menu's search to take keys", move |w| {
                brick.focused_named(w, "nodeAddSearch").unwrap_or(false)
            })?;
            world.type_text(&c[0])?;
            world.sync()
        },
    );
    steps.step(&format!("the add menu offers {Q}"), |world, c, _| {
        let brick = page(world)?;
        let offered = listed(&c[0]);
        let mut ys = Vec::new();
        for label in &offered {
            let Some(item) = brick.find_visible(world, &format!("nodeAddType:{label}"))? else {
                fail!("the add menu does not offer {label}");
            };
            ys.push(brick.at(world, item, 0.5, 0.5)?.1);
        }
        expect!(
            ys.windows(2).all(|p| p[0] < p[1]),
            "the add menu offers them out of order: {ys:?}"
        );
        let types = fake::node_types();
        for spec in types.as_array().into_iter().flatten() {
            let label = text(&spec["label"]);
            if !offered.contains(&label) {
                expect!(
                    brick
                        .find_visible(world, &format!("nodeAddType:{label}"))?
                        .is_none(),
                    "the add menu also offers {label}"
                );
            }
        }
        Ok(())
    });
    steps.step(&format!("the user wires {Q} to {Q}"), |world, c, _| {
        wire(world, &c[0], &c[1])
    });
    steps.step(
        &format!("the MC is asked to connect {Q} to {Q}"),
        |world, c, _| {
            let flow_id = open_flow_id(world);
            let a = node_named(world, &flow_id, &c[0])?;
            let b = node_named(world, &flow_id, &c[1])?;
            expect_shown(world, "flow.edge.connect", move |w| {
                calls(w, "flow.edge.connect")
                    .iter()
                    .any(|p| text(&p["from"]["nodeId"]) == a && text(&p["to"]["nodeId"]) == b)
            })
        },
    );
    steps.step("the MC is not asked to connect anything", |world, _, _| {
        world.sync()?;
        let asked = calls(world, "flow.edge.connect");
        expect!(
            asked.is_empty(),
            "flow.edge.connect was sent: {}",
            show(&Value::Array(asked))
        );
        Ok(())
    });
    steps.step(
        &format!("the MC refuses wires in {Q} because {Q}"),
        |world, c, _| {
            let flow_id = given_flow(world, &c[0])?;
            fake::fake(&mut world.mc)
                .refuse_wires
                .insert(flow_id, c[1].clone());
            Ok(())
        },
    );
    steps.step(
        "the user has a flow open with a text output and a number input",
        |world, _, _| {
            given_node(world, "Sums", "Template")?;
            given_node(world, "Sums", "Count")?;
            open_flow(world, "Sums").map(drop)
        },
    );
    steps.step(
        "the user drags a wire from the text output",
        |world, _, _| {
            let brick = page(world)?;
            let out = socket(world, brick, "Template", "out", "text")?;
            let from = brick.at(world, out, 0.5, 0.5)?;
            drag(world, from, (from.0 + 60.0, from.1 + 40.0), true)
        },
    );
    steps.step(
        "the number input is marked as not taking it",
        |world, _, _| {
            let brick = page(world)?;
            let input = socket(world, brick, "Count", "in", "number")?;
            expect!(
                !brick.flag(world, input, "takes"),
                "the number input takes a text wire"
            );
            let (x, y) = brick.at(world, input, 0.5, 0.5)?;
            world.pointer(|now| PointerEvent::release(x, y, now))?;
            world.sync()
        },
    );
    steps.step(
        &format!("the user removes the wire from {Q} to {Q}"),
        |world, c, _| {
            let brick = page(world)?;
            let (out, input) = ports(&c[0], &c[1]);
            let a = socket(world, brick, &c[0], "out", &out)?;
            let b = socket(world, brick, &c[1], "in", &input)?;
            let a = brick.at(world, a, 0.5, 0.5)?;
            let b = brick.at(world, b, 0.5, 0.5)?;
            // The middle of the wire's curve, which leaves and arrives level.
            let d = ((b.0 - a.0).abs() / 2.0).max(40.0);
            let x = (a.0 + 3.0 * (a.0 + d) + 3.0 * (b.0 - d) + b.0) / 8.0;
            world.click_at(x, f64::midpoint(a.1, b.1))?;
            expect!(
                brick.press(world, "delete")?,
                "the editor did not take Delete"
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the user drags the {Q} node somewhere else"),
        |world, c, _| {
            let brick = page(world)?;
            let flow_id = open_flow_id(world);
            let node = node_named(world, &flow_id, &c[0])?;
            let from = position_of(world, &node);
            let card = card(world, brick, &c[0])?;
            let start = brick.at_px(world, card, 120.0, 14.0)?;
            let window_from = brick.at(world, card, 0.0, 0.0)?;
            let moves_before = calls(world, "flow.node.move").len();
            drag(world, start, (start.0 + 120.0, start.1 + 80.0), false)?;
            *world.part::<Dragged>() = Dragged {
                node,
                from,
                to: (from.0 + 120.0, from.1 + 80.0),
                window_from,
                moves_before,
            };
            Ok(())
        },
    );
    steps.step("the MC is asked to move it once", |world, _, _| {
        let (node, to, before) = {
            let d = world.part::<Dragged>();
            (d.node.clone(), d.to, d.moves_before)
        };
        expect_shown(world, "the node to move", move |w| {
            position_of(w, &node) == to
        })?;
        let moves = calls(world, "flow.node.move");
        expect!(
            moves.len() == before + 1,
            "flow.node.move was sent {} times",
            moves.len() - before
        );
        Ok(())
    });
    steps.step(
        &format!("the {Q} node stays where it was dropped"),
        |world, c, _| {
            let brick = page(world)?;
            let (node, to, window_from) = {
                let d = world.part::<Dragged>();
                (d.node.clone(), d.to, d.window_from)
            };
            expect!(position_of(world, &node) == to, "{}", describe(world));
            let card = card(world, brick, &c[0])?;
            let now = brick.at(world, card, 0.0, 0.0)?;
            expect!(
                (now.0 - window_from.0 - 120.0).abs() < 1.0
                    && (now.1 - window_from.1 - 80.0).abs() < 1.0,
                "the card is at {now:?}, from {window_from:?}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user selects {Q} and deletes the selection"),
        |world, c, _| {
            pick(world, &c[0])?;
            let brick = page(world)?;
            expect!(
                brick.press(world, "delete")?,
                "the editor did not take Delete"
            );
            world.sync()
        },
    );
    steps.step(
        "the user has a flow open with three nodes in a row",
        |world, _, _| three_in_a_row(world).map(drop),
    );
    steps.step(
        "the user drags a box around the first two",
        |world, _, _| {
            let brick = page(world)?;
            let first = card(world, brick, "Manual trigger")?;
            let second = card(world, brick, "Template")?;
            let a = brick.at(world, first, 0.0, 0.0)?;
            let b = brick.at(world, second, 1.0, 1.0)?;
            drag(
                world,
                (a.0 - 20.0, a.1 - 20.0),
                (b.0 + 10.0, b.1 + 20.0),
                false,
            )
        },
    );
    steps.step("the first two nodes are selected", |world, _, _| {
        let brick = page(world)?;
        for (label, selected) in [
            ("Manual trigger", true),
            ("Template", true),
            ("Post to Slack", false),
        ] {
            let card = card(world, brick, label)?;
            expect!(
                brick.flag(world, card, "selected") == selected,
                "{label} is {}selected",
                if selected { "not " } else { "" }
            );
        }
        Ok(())
    });
    steps.step(
        &format!("the user (collapses|expands) the {Q} node"),
        |world, c, _| {
            let brick = page(world)?;
            let card = card(world, brick, &c[1])?;
            click_under(world, brick, card, "flowNodeCollapse")?;
            world.sync()
        },
    );
    steps.step(
        &format!("the {Q} node shows (only its title|its sockets)"),
        |world, c, _| {
            let brick = page(world)?;
            let flow_id = open_flow_id(world);
            let node = node_named(world, &flow_id, &c[0])?;
            let (label, collapsed) = (c[0].clone(), c[1] == "only its title");
            expect_shown(
                world,
                &format!(
                    "{label} to be {}",
                    if collapsed { "collapsed" } else { "expanded" }
                ),
                move |w| {
                    let Ok(Some(card)) = brick.find_visible(w, &format!("flowNode:{label}")) else {
                        return false;
                    };
                    let height: f64 = brick.text_of(w, card, "height").parse().unwrap_or(0.0);
                    node_state(w, &node)["collapsed"] == json!(collapsed)
                        && (height <= 28.5) == collapsed
                },
            )
        },
    );
    steps.step(&format!("the user selects the {Q} node"), |world, c, _| {
        pick(world, &c[0])?;
        let brick = page(world)?;
        let label = c[0].clone();
        expect_shown(world, "the inspector to show the node", move |w| {
            brick
                .find_visible(w, "nodeInspectorLabel")
                .ok()
                .flatten()
                .is_some_and(|l| {
                    brick.text_of(w, l, "text").contains(&label)
                        || brick.text_of(w, l, "placeholderText").contains(&label)
                })
        })
    });
    steps.step(&format!("the user sets its {Q} to {Q}"), |world, c, _| {
        let brick = page(world)?;
        let setting = brick.item(world, &format!("nodeSetting:{}", c[0]))?;
        let Some(field) = brick.find_under(world, setting, "control")? else {
            fail!("the setting {} has no control", c[0]);
        };
        click_item(world, brick, field)?;
        world.type_text(&c[1])?;
        brick.press(world, "enter")?;
        world.sync()
    });
    steps.step(&format!("the user turns on its {Q}"), |world, c, _| {
        let (brick, control) = setting_control(world, &c[0])?;
        expect!(
            !brick.flag(world, control, "checked"),
            "{} is already on",
            c[0]
        );
        click_item(world, brick, control)?;
        world.sync()
    });
    steps.step(
        &format!("the user chooses {Q} for its {Q}"),
        |world, c, _| {
            let (brick, combo) = setting_control(world, &c[1])?;
            let offered: Vec<String> =
                hal_c2_shell::json::from_value(world.engine(), &brick.read(world, combo, "model"))
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(text)
                    .collect();
            let Some(index) = offered.iter().position(|l| *l == c[0]) else {
                fail!("{} offers {}", c[1], offered.join(", "));
            };
            let popup = match brick.read(world, combo, "popup") {
                Qml::Object(popup) => popup,
                _ => fail!("the setting {} is not a choice", c[1]),
            };
            click_item(world, brick, combo)?;
            world.wait_for_with(
                |w| brick.flag(w, popup, "opened"),
                |_| format!("the {} options to open", c[1]),
            )?;
            let highlighted = |w: &World| {
                brick
                    .text_of(w, combo, "highlightedIndex")
                    .parse::<f64>()
                    .map_or(-1, |n| n as i64)
            };
            for _ in 0..offered.len() + 1 {
                let at = highlighted(world);
                if at == index as i64 {
                    break;
                }
                brick.press(world, if at < index as i64 { "down" } else { "up" })?;
                world.sync()?;
            }
            expect!(
                highlighted(world) == index as i64,
                "the {} options cannot reach {}",
                c[1],
                c[0]
            );
            // A ComboBox picks on the key's release.
            let event = brick::key_event("return")?;
            world.key(&event)?;
            world.key(&KeyEvent::release(event.key).with_modifiers(event.modifiers))?;
            world.sync()
        },
    );
    steps.step(
        &format!("the user writes the lines {Q} and {Q} in its {Q}"),
        |world, c, _| {
            let (brick, area) = setting_control(world, &c[2])?;
            click_item(world, brick, area)?;
            world.type_text(&c[0])?;
            brick.press(world, "enter")?;
            world.type_text(&c[1])?;
            // Leaving the field sends what it holds.
            let label = brick.item(world, "nodeInspectorLabel")?;
            click_item(world, brick, label)?;
            world.sync()
        },
    );
    steps.step(
        &format!("the MC is asked to set the {Q} node's {Q} to the number (\\d+)"),
        |world, c, _| {
            let want: f64 = c[2].parse().unwrap_or(f64::NAN);
            asked_to_set(world, &c[0], &c[1], move |v| v.as_f64() == Some(want))
        },
    );
    steps.step(
        &format!("the MC is asked to set the {Q} node's {Q} to on"),
        |world, c, _| asked_to_set(world, &c[0], &c[1], |v| *v == json!(true)),
    );
    steps.step(
        &format!("the MC is asked to set the {Q} node's {Q} to the entries {Q} and {Q}"),
        |world, c, _| {
            let want = json!([c[2], c[3]]);
            asked_to_set(world, &c[0], &c[1], move |v| *v == want)
        },
    );
    steps.step(
        &format!("the MC is asked to set the {Q} node's {Q} to {Q}"),
        |world, c, _| {
            let flow_id = open_flow_id(world);
            let node = node_named(world, &flow_id, &c[0])?;
            let (key, value) = (c[1].clone(), c[2].clone());
            expect_shown(world, "flow.node.update", move |w| {
                calls(w, "flow.node.update")
                    .iter()
                    .any(|p| text(&p["nodeId"]) == node && text(&p["config"][&key]) == value)
            })
        },
    );
    steps.step("the user (undoes|redoes)", |world, c, _| {
        let brick = page(world)?;
        brick.click(
            world,
            if c[0] == "undoes" {
                "flowUndo"
            } else {
                "flowRedo"
            },
        )?;
        world.sync()
    });
    steps.step(
        &format!("the MC is asked to move the {Q} node (back|where it was dropped)"),
        |world, c, _| {
            let (node, at) = {
                let d = world.part::<Dragged>();
                (d.node.clone(), if c[1] == "back" { d.from } else { d.to })
            };
            expect_shown(
                world,
                &format!("the last move to put it at {at:?}"),
                move |w| {
                    calls(w, "flow.node.move").last().is_some_and(|p| {
                        p["moves"].as_array().is_some_and(|moves| {
                            moves.iter().any(|m| {
                                text(&m["nodeId"]) == node
                                    && m["position"]["x"].as_f64() == Some(at.0)
                                    && m["position"]["y"].as_f64() == Some(at.1)
                            })
                        })
                    }) && position_of(w, &node) == at
                },
            )
        },
    );
    steps.step("the user zooms in once", |world, _, _| {
        let brick = page(world)?;
        let editor = editor(world, brick)?;
        let (x, y) = brick.at(world, editor, 0.5, 0.5)?;
        world.part::<ZoomedFrom>().0 = zoom(world, brick);
        expect!(world.wheel(x, y, 1.0)?, "the editor did not take the wheel");
        world.sync()
    });
    steps.step("the editor is at the next zoom step", |world, _, _| {
        let brick = page(world)?;
        let from = world.part::<ZoomedFrom>().0;
        let at = ZOOM_STEPS.iter().position(|z| (z - from).abs() < 1e-6);
        expect!(
            at.is_some_and(|i| i + 1 < ZOOM_STEPS.len()),
            "the zoom was {from}, not a step below the last"
        );
        let next = ZOOM_STEPS[at.unwrap_or(0) + 1];
        let now = zoom(world, brick);
        expect!(
            (now - next).abs() < 1e-6,
            "the zoom is {now} after {from}, not {next}"
        );
        Ok(())
    });
    steps.step("the user frames the whole graph", |world, _, _| {
        let brick = page(world)?;
        brick.click(world, "flowFrame")?;
        world.sync()
    });
    steps.step("every node is in view", |world, _, _| {
        let brick = page(world)?;
        let editor = editor(world, brick)?;
        let (left, top) = brick.at(world, editor, 0.0, 0.0)?;
        let (right, bottom) = brick.at(world, editor, 1.0, 1.0)?;
        for label in ["Manual trigger", "Template", "Post to Slack"] {
            let card = card(world, brick, label)?;
            let a = brick.at(world, card, 0.0, 0.0)?;
            let b = brick.at(world, card, 1.0, 1.0)?;
            expect!(
                a.0 >= left && a.1 >= top && b.0 <= right && b.1 <= bottom,
                "{label} is at {a:?}–{b:?}, the editor {left},{top}–{right},{bottom}"
            );
        }
        Ok(())
    });

    // --- Runs ---
    steps.step("the user runs the flow now", |world, _, _| {
        let brick = page(world)?;
        brick.click(world, "flowRunNow")?;
        world.sync()
    });
    steps.step(&format!("the MC is asked to run {Q}"), |world, c, _| {
        let flow_id = flow_named(world, &c[0])?;
        expect_shown(world, "flow.runNow", move |w| {
            calls(w, "flow.runNow")
                .iter()
                .any(|p| text(&p["flowId"]) == flow_id)
                && text(&flows(w)["run"]["status"]) == "running"
        })
    });
    steps.step(
        &format!("the latest run of {Q} completed {Q} and failed {Q} with {Q}"),
        |world, c, _| {
            let flow_id = given_flow(world, &c[0])?;
            let done = given_node(world, &c[0], &c[1])?;
            let failed = given_node(world, &c[0], &c[2])?;
            fake::put_run(
                &mut world.mc,
                &flow_id,
                "failed",
                json!({
                    done: {"status": "completed"},
                    failed: {"status": "failed", "error": c[3]},
                }),
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the latest run of {Q} failed {Q} with {Q} and skipped {Q}"),
        |world, c, _| {
            let flow_id = given_flow(world, &c[0])?;
            let failed = given_node(world, &c[0], &c[1])?;
            let skipped = given_node(world, &c[0], &c[3])?;
            fake::put_run(
                &mut world.mc,
                &flow_id,
                "failed",
                json!({
                    failed: {"status": "failed", "error": c[2]},
                    skipped: {"status": "skipped"},
                }),
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the {Q} node is shown (completed|failed|skipped)(?: with {Q})?"),
        |world, c, _| {
            let brick = page(world)?;
            let (label, status, error) = (c[0].clone(), c[1].clone(), c[2].clone());
            expect_shown(world, &format!("{label} to be shown {status}"), move |w| {
                let Ok(Some(card)) = brick.find_visible(w, &format!("flowNode:{label}")) else {
                    return false;
                };
                let said = error.is_empty()
                    || brick
                        .find_under(w, card, "flowNodeError")
                        .ok()
                        .flatten()
                        .is_some_and(|e| {
                            brick.flag(w, e, "visible") && brick.text_of(w, e, "text") == error
                        });
                // A skipped node is dimmed and says no error; only a failed
                // one is drawn as failing.
                let dimmed = brick
                    .text_of(w, card, "opacity")
                    .parse::<f64>()
                    .unwrap_or(1.0)
                    < 1.0;
                let shape = match status.as_str() {
                    "skipped" => dimmed && !failing(w, brick, card),
                    _ => !dimmed,
                };
                brick.text_of(w, card, "status") == status && said && shape
            })
        },
    );
    steps.step(
        &format!("the flow {Q} has a run in progress"),
        |world, c, _| {
            let flow_id = given_flow(world, &c[0])?;
            fake::put_run(&mut world.mc, &flow_id, "running", json!({}));
            world.sync()
        },
    );
    steps.step("the user cancels the run", |world, _, _| {
        let brick = page(world)?;
        brick.click(world, "flowCancelRun")?;
        world.sync()
    });
    steps.step("the MC is asked to cancel that run", |world, _, _| {
        let flow_id = open_flow_id(world);
        let run = text(&latest_run(world, &flow_id)["id"]);
        expect_shown(world, "flow.run.cancel", move |w| {
            calls(w, "flow.run.cancel")
                .iter()
                .any(|p| text(&p["runId"]) == run && text(&p["flowId"]) == flow_id)
        })
    });
    steps.step(
        &format!("the flow {Q} has a run waiting on the proposal {Q}"),
        |world, c, _| {
            let flow_id = given_flow(world, &c[0])?;
            fake::put_run(
                &mut world.mc,
                &flow_id,
                "waiting",
                json!({PROPOSAL_NODE: {"status": "waiting", "proposal": c[1]}}),
            );
            world.sync()
        },
    );
    steps.step(&format!("the proposal {Q} is shown"), |world, c, _| {
        proposal_shown(world, &c[0])
    });
    steps.step("the user (approves|rejects) the proposal", |world, c, _| {
        decide(world, &c[0])
    });
    steps.step(
        "the MC is asked to (approve|reject) that proposal",
        |world, c, _| {
            let flow_id = open_flow_id(world);
            let run = text(&latest_run(world, &flow_id)["id"]);
            let decision = decision_of(&c[0]);
            expect_shown(world, &format!("flow.run.decide {decision}"), move |w| {
                asked_to_decide(w, &flow_id, &run, decision)
            })
        },
    );
    steps.step("no proposal is shown", |world, _, _| no_proposal(world));
    steps.step(
        &format!("the latest run of {Q} gave the {Q} node the preview {Q}"),
        |world, c, _| {
            let flow_id = given_flow(world, &c[0])?;
            let node = given_node(world, &c[0], &c[1])?;
            let run = fake::put_run(
                &mut world.mc,
                &flow_id,
                "completed",
                json!({
                    node.clone(): {"status": "completed", "preview": c[2]},
                }),
            );
            let port = text(&spec_labelled(&c[1])["outputs"][0]["id"]);
            fake::fake(&mut world.mc).values.insert(
                format!("{run}\n{node}\n{port}"),
                (
                    "text".into(),
                    json!(format!("{}, and welcome aboard.", c[2])),
                ),
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the latest run of {Q} did not keep the {Q} node's {Q} output"),
        |world, c, _| {
            let flow_id = given_flow(world, &c[0])?;
            let node = given_node(world, &c[0], &c[1])?;
            fake::put_run(
                &mut world.mc,
                &flow_id,
                "completed",
                json!({
                    node.clone(): {"status": "completed", "notKept": [c[2]]},
                }),
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the inspector shows the {Q} output as not kept"),
        |world, c, _| {
            let brick = page(world)?;
            let port = c[0].clone();
            expect_shown(world, &format!("{port} to show as not kept"), move |w| {
                brick
                    .find_visible(w, &format!("nodeNotKept:{port}"))
                    .ok()
                    .flatten()
                    .is_some()
                    && brick
                        .find_visible(w, &format!("nodeValue:{port}"))
                        .ok()
                        .flatten()
                        .is_none()
            })
        },
    );
    steps.step(&format!("the inspector shows {Q}"), |world, c, _| {
        let brick = page(world)?;
        let said = c[0].clone();
        expect_shown(world, &format!("the inspector to show {said}"), move |w| {
            brick
                .find_visible(w, "nodeRunPreview")
                .ok()
                .flatten()
                .is_some_and(|p| brick.text_of(w, p, "text").contains(&said))
        })
    });
    steps.step(
        "the MC has not been asked for the full value",
        |world, _, _| {
            expect!(
                calls(world, "flow.run.value").is_empty(),
                "{}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user asks for the full value of the {Q} node's {Q} output"),
        |world, c, _| {
            let brick = page(world)?;
            click_visible(world, brick, &format!("nodeValue:{}", c[1]))?;
            world.sync()
        },
    );
    steps.step("the MC is asked for that value once", |world, _, _| {
        let brick = page(world)?;
        expect_shown(world, "the full value to be shown", move |w| {
            flows(w)["value"]["loading"] == json!(false)
                && brick
                    .find_visible(w, "nodeRunValue")
                    .ok()
                    .flatten()
                    .is_some_and(|v| brick.text_of(w, v, "text").contains("welcome aboard"))
        })?;
        let asked = calls(world, "flow.run.value");
        expect!(
            asked.len() == 1,
            "flow.run.value was sent {} times",
            asked.len()
        );
        Ok(())
    });
}
