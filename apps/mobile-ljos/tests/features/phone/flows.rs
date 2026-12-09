//! Flows on a phone (features/flows/mobile.feature), as mobile-qt's
//! FlowsSteps.cpp drives them: FlowsScreen's list, a flow as FlowOutline's
//! rows, wires made from SpaceSheet's pick lists, a node's settings in a
//! sheet; a tablet gets the desktop's FlowsPage with the node editor set up
//! for fingers. The MC's side is desktop-ljos's flows_fake.rs, and the
//! nodes are put there with desktop-ljos's flows steps.
//!
//! editor.feature's @mobile scenarios share some of these steps' words
//! and pass through the desktop's (the shared FlowsPage brick), so a step
//! both define takes the phone's way only in mobile.feature.

use hal_c2_shell::controllers::navigation::Navigation;
use ljos::prelude::{Engine, ObjectId, Value};
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::pairing::{await_popup, pair_with_environment, thread_list};
use crate::phone::thread::data_of;
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::flows::{self as desktop, listed};
use crate::steps::flows_fake::{self as fake, spec_labelled};
use crate::world::World;
use crate::{expect, fail};

/// The feature whose steps take the phone's way.
const FEATURE: &str = "flows/mobile.feature";
/// Narrower than this the phone shows FlowsScreen, wider FlowsPage
/// (MobileShell's `roomy`).
const ROOMY: f64 = 736.0;

fn ours(world: &World) -> bool {
    world
        .peek_part::<Scenario>()
        .is_some_and(|s| s.file == FEATURE)
}

fn narrow(world: &mut World) -> bool {
    world.phone().size.is_none_or(|(width, _)| width < ROOMY)
}

/// The app open and paired with the scenario's MC.
fn up(world: &mut World) -> Outcome {
    // A shell the Background connected is already paired; one that is
    // not shows the pairing screen, and pairs.
    world.open()?;
    if text(&world.state("pairing")["phase"]) != "paired" {
        pair_with_environment(world, false)?;
    }
    world.wait_until(
        |w| text(&w.state("connection")["phase"]) == "connected",
        |w| format!("the connection; it is {}", show(&w.state("connection"))),
    )?;
    // The Background's environment is empty, so a tablet opens on the
    // first-run wizard (the gate is decided at the first snapshot); the
    // user skips it.
    if text(&world.state("onboarding")["gate"]) == "wizard" {
        world.dispatch("onboarding.skip", json!({}))?;
    }
    thread_list(world).map(drop)
}

fn name_of(engine: &Engine, item: ObjectId) -> String {
    engine
        .to_js_string(&engine.read_by_name(item, "objectName"))
        .to_string()
}

fn says(world: &World) -> String {
    world.texts().join(" | ")
}

/// Every visible item under `from` named with `prefix`, in tree order.
fn named_under(world: &World, from: ObjectId, prefix: &str) -> Vec<ObjectId> {
    fn walk(
        engine: &Engine,
        item: ObjectId,
        prefix: &str,
        found: &mut Vec<ObjectId>,
        depth: usize,
    ) {
        if depth > 64 || matches!(engine.read_by_name(item, "visible"), Value::Bool(false)) {
            return;
        }
        if name_of(engine, item).starts_with(prefix) {
            found.push(item);
        }
        for child in engine.children(item) {
            walk(engine, child, prefix, found, depth + 1);
        }
    }
    let mut found = Vec::new();
    walk(world.engine(), from, prefix, &mut found, 0);
    found
}

/// The texts on screen under `from`, in tree order.
fn texts_under(world: &World, from: ObjectId) -> Vec<String> {
    fn walk(engine: &Engine, item: ObjectId, found: &mut Vec<String>, depth: usize) {
        if depth > 64 || matches!(engine.read_by_name(item, "visible"), Value::Bool(false)) {
            return;
        }
        let said = engine.read_by_name(item, "text");
        if !matches!(said, Value::Undefined | Value::Null) {
            let said = engine.to_js_string(&said).to_string();
            if !said.is_empty() {
                found.push(said);
            }
        }
        for child in engine.children(item) {
            walk(engine, child, found, depth + 1);
        }
    }
    let mut found = Vec::new();
    walk(world.engine(), from, &mut found, 0);
    found
}

fn y_of(world: &World, item: ObjectId) -> f64 {
    match world.engine().invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::from(0.0), Value::from(0.0)],
    ) {
        Ok(Value::Point(point)) => point.y,
        _ => f64::MAX,
    }
}

/// The outline's rows, top to bottom, with what each says.
fn rows(world: &World) -> Vec<(ObjectId, Json)> {
    let Some(outline) = world.find("flowOutline") else {
        return Vec::new();
    };
    let mut rows: Vec<(f64, ObjectId)> = named_under(world, outline, "flowOutlineNode:")
        .into_iter()
        .map(|row| (y_of(world, row), row))
        .collect();
    rows.sort_by(|a, b| a.0.total_cmp(&b.0));
    rows.into_iter()
        .map(|(_, row)| (row, data_of(world, row, "modelData")))
        .collect()
}

fn titles(world: &World) -> Vec<String> {
    rows(world)
        .iter()
        .map(|(_, data)| text(&data["title"]))
        .collect()
}

fn row_of(world: &mut World, label: &str) -> Outcome<ObjectId> {
    let wanted = label.to_owned();
    world.wait_until(
        |w| {
            rows(w)
                .iter()
                .any(|(_, data)| text(&data["title"]) == wanted)
        },
        |w| {
            format!(
                "the outline to have a {label} node; it lists {:?}",
                titles(w)
            )
        },
    )?;
    match rows(world)
        .into_iter()
        .find(|(_, data)| text(&data["title"]) == label)
    {
        Some((row, _)) => Ok(row),
        None => fail!("the outline has no {label} node"),
    }
}

fn touch_under(world: &mut World, row: ObjectId, name: &str) -> Outcome {
    let Some(item) = world.find_under(row, |engine, item| name_of(engine, item) == name) else {
        fail!("no {name} in the row");
    };
    world.touch_item(item)
}

fn sheet_rows(world: &World) -> Json {
    world
        .find("spaceSheet")
        .filter(|sheet| world.flag(*sheet, "visible"))
        .map_or(Json::Null, |sheet| data_of(world, sheet, "rows"))
}

/// The sheet's row `id`, once the sheet offers it.
fn pick(world: &mut World, id: &str) -> Outcome {
    let name = format!("spaceSheetItem:{id}");
    let wanted = id.to_owned();
    world.wait_until(
        |w| {
            sheet_rows(w)
                .as_array()
                .is_some_and(|rows| rows.iter().any(|r| text(&r["id"]) == wanted))
                && w.find(&name).is_some()
        },
        |w| {
            format!(
                "the sheet to offer {id}; it offers {}",
                show(&sheet_rows(w))
            )
        },
    )?;
    world.touch(&format!("spaceSheetItem:{id}"))
}

/// The node's menu, and `choice` from it.
fn from_menu(world: &mut World, label: &str, choice: &str) -> Outcome {
    let row = row_of(world, label)?;
    touch_under(world, row, "flowOutlineMenu")?;
    await_popup(world, "spaceSheet", true)?;
    pick(world, choice)
}

/// The Flows page, from home: Flows on a phone; on a tablet the route,
/// which a keybinding opens there. An open flow is closed back to the list.
fn open_page(world: &mut World) -> Outcome {
    up(world)?;
    if world.state("route")["kind"] != "flows" {
        if narrow(world) {
            world.touch("flows")?;
        } else {
            world.dispatch("flows.open", json!({}))?;
        }
    }
    // A phone hides the list while a flow is open: Back to it first.
    if !text(&world.state("flows")["openFlowId"]).is_empty() {
        world.back()?;
        world.wait_until(
            |w| text(&w.state("flows")["openFlowId"]).is_empty(),
            |w| format!("the flow to close; flows {}", show(&w.state("flows"))),
        )?;
    }
    world.wait_until(
        |w| w.find("flowsList").is_some(),
        |w| format!("the list of flows; the screen says: {}", says(w)),
    )
}

/// The user opens the flow `name` from the list, and it loads.
fn open_flow(world: &mut World, name: &str) -> Outcome {
    let flow_id = desktop::given_flow(world, name)?;
    open_page(world)?;
    if text(&world.state("flows")["openFlowId"]) != flow_id {
        let row = format!("flowRow:{name}");
        world.wait_until(
            |w| w.find(&row).is_some(),
            |w| format!("{row}; the screen says: {}", says(w)),
        )?;
        world.touch(&row)?;
    }
    let count = fake::of(&mut world.mc, &flow_id, "flowNode").len();
    let shown = if narrow(world) {
        "flowOutline"
    } else {
        "nodeEditor"
    };
    world.wait_until(
        |w| {
            let f = w.state("flows");
            text(&f["openFlowId"]) == flow_id
                && f["loading"] == json!(false)
                && f["nodeTypes"].as_array().is_some_and(|t| !t.is_empty())
                && f["nodes"].as_array().map_or(0, Vec::len) == count
                && w.find(shown).is_some()
        },
        |w| {
            format!(
                "the flow {name} to open with its {count} nodes; flows {}",
                show(&w.state("flows"))
            )
        },
    )
}

/// `label` added to `flow` at (40, y).
fn node_at(world: &mut World, flow: &str, label: &str, y: f64) -> Outcome<String> {
    let flow_id = desktop::given_flow(world, flow)?;
    let spec = spec_labelled(label);
    expect!(!spec.is_null(), "no node type is labelled {label}");
    let made = desktop::given(
        world,
        "node.add",
        json!({"flowId": flow_id, "type": spec["type"], "position": {"x": 40.0, "y": y}}),
    )?;
    Ok(text(&made["nodeId"]))
}

/// A wire from `from`'s first output to `to`'s first input.
fn wire(world: &mut World, flow: &str, from: &str, to: &str) -> Outcome {
    desktop::given_wire(world, flow, from, to)
}

pub fn register(steps: &mut Steps) {
    // --- Given ---
    steps.step(
        &format!("the flow {Q} has a {Q} node fed by a {Q} node fed by a {Q} node"),
        |world, c, _| {
            for label in &c[1..4] {
                desktop::given_node(world, &c[0], label)?;
            }
            wire(world, &c[0], &c[3], &c[2])?;
            wire(world, &c[0], &c[2], &c[1])
        },
    );
    steps.step(
        &format!("the flow {Q} has a {Q} node fed by a {Q} node below a {Q} node"),
        |world, c, _| {
            // The feeders' order on the screen is not the order they were added in.
            node_at(world, &c[0], &c[2], 160.0)?;
            node_at(world, &c[0], &c[3], 0.0)?;
            node_at(world, &c[0], &c[1], 320.0)?;
            wire(world, &c[0], &c[2], &c[1])?;
            wire(world, &c[0], &c[3], &c[1])
        },
    );
    steps.step(
        &format!("the flow {Q} has a {Q} node, a {Q} node and a {Q} node"),
        |world, c, _| {
            for label in &c[1..4] {
                desktop::given_node(world, &c[0], label)?;
            }
            Ok(())
        },
    );
    steps.step("the window is a tablet's", |world, _, _| {
        crate::phone::set_size(world, 960.0, 600.0)
    });

    // --- The list of flows ---
    steps.step("the user taps Flows on the home screen", |world, _, _| {
        up(world)?;
        world.touch("flows")
    });
    steps.surface_step("the Flows page is shown", |world, _, _| {
        // editor.feature's @mobile scenarios reach the page their own way
        // (the palette, a keybinding); either way the phone shows it.
        world.open()?;
        world.wait_until(
            |w| w.state("route")["kind"] == "flows" && w.find("flowsList").is_some(),
            |w| format!("the list of flows; the screen says: {}", says(w)),
        )
    });
    steps.surface_step(&format!("the Flows page lists {Q}"), |world, c, _| {
        if !ours(world) {
            return desktop::page_lists(world, &c[0]);
        }
        let names = listed(&c[0]);
        world.wait_until(
            |w| {
                let shown: Vec<String> = w.state("flows")["flows"]
                    .as_array()
                    .map(|a| a.iter().map(|f| text(&f["name"])).collect())
                    .unwrap_or_default();
                shown == names
                    && w.find("flowsList").is_some()
                    && names
                        .iter()
                        .all(|n| w.find(&format!("flowRow:{n}")).is_some())
            },
            |w| {
                format!(
                    "the list of flows to be {}; the screen says: {}",
                    c[0],
                    says(w)
                )
            },
        )
    });
    steps.step("the home screen is shown", |world, _, _| {
        world.wait_until(
            |w| w.state("route")["kind"] != "flows" && w.find("homeScreen").is_some(),
            |w| format!("the home screen; the screen says: {}", says(w)),
        )
    });

    // --- An open flow ---
    steps.surface_step(&format!("the user opens the flow {Q}"), |world, c, _| {
        if !ours(world) {
            desktop::given_flow(world, &c[0])?;
            return desktop::open_flow(world, &c[0]).map(drop);
        }
        open_flow(world, &c[0])
    });
    steps.surface_step(&format!("the user has the flow {Q} open"), |world, c, _| {
        if !ours(world) {
            desktop::given_flow(world, &c[0])?;
            return desktop::open_flow(world, &c[0]).map(drop);
        }
        open_flow(world, &c[0])
    });
    steps.surface_step(
        &format!("the flow {Q} is open in the editor"),
        |world, c, _| {
            if !ours(world) {
                return desktop::open_in_editor(world, &c[0]);
            }
            let name = c[0].clone();
            world.wait_until(
                |w| {
                    text(&w.state("flows")["flow"]["name"]) == name
                        && w.find("flowOutline").is_some()
                        && w.texts().contains(&name)
                },
                |w| format!("{name} to be open; the screen says: {}", says(w)),
            )
        },
    );
    steps.surface_step("the user goes back", |world, _, _| {
        if !ours(world) {
            return world.with::<Navigation, _>(|n, engine| n.back(engine));
        }
        world.back()
    });

    // --- The outline ---
    steps.step(&format!("the outline lists {Q}"), |world, c, _| {
        let names = listed(&c[0]);
        world.wait_until(
            |w| titles(w) == names,
            |w| format!("the outline to list {}; it lists {:?}", c[0], titles(w)),
        )
    });
    steps.step(&format!("the {Q} node says {Q}"), |world, c, _| {
        let row = row_of(world, &c[0])?;
        let said = c[1].clone();
        world.wait_until(
            |w| texts_under(w, row).contains(&said),
            |w| {
                format!(
                    "the {} node to say {said}; it says {:?}",
                    c[0],
                    texts_under(w, row)
                )
            },
        )
    });
    steps.step(
        &format!("the {Q} node's feeders read {Q}"),
        |world, c, _| {
            let row = row_of(world, &c[0])?;
            let wanted = listed(&c[1]);
            let feeders = |w: &World| -> Vec<String> {
                texts_under(w, row)
                    .into_iter()
                    .filter(|t| t.contains('←'))
                    .collect()
            };
            world.wait_until(
                |w| feeders(w) == wanted,
                |w| format!("the feeders to read {}; they read {:?}", c[1], feeders(w)),
            )
        },
    );
    steps.surface_step(
        &format!("the editor shows the nodes? {Q}"),
        |world, c, _| {
            if !ours(world) {
                return desktop::editor_shows(world, &c[0]);
            }
            let mut names = listed(&c[0]);
            names.sort();
            world.wait_until(
                |w| {
                    let mut shown = titles(w);
                    shown.sort();
                    shown == names
                },
                |w| format!("the outline to show {}; it lists {:?}", c[0], titles(w)),
            )
        },
    );
    steps.surface_step("the editor shows (\\d+) wires?", |world, c, _| {
        let count: usize = c[0].parse().unwrap_or(0);
        if !ours(world) {
            return desktop::editor_wires(world, count);
        }
        // Each wire is one row's input.
        let fed = |w: &World| -> usize {
            rows(w)
                .iter()
                .map(|(_, data)| data["inputs"].as_array().map_or(0, Vec::len))
                .sum()
        };
        // The outline must be there and the MC's edges known: no outline
        // or no edges is not zero wires.
        world.wait_until(
            |w| {
                w.find("flowOutline").is_some()
                    && w.state("flows")["edges"]
                        .as_array()
                        .is_some_and(|edges| edges.len() == count)
                    && fed(w) == count
            },
            |w| {
                format!(
                    "{count} wires; the outline shows {} (outline there: {}), the MC's edges are {}",
                    fed(w),
                    w.find("flowOutline").is_some(),
                    show(&w.state("flows")["edges"])
                )
            },
        )
    });

    // --- Editing from lists and sheets ---
    steps.step(
        &format!("the user asks to connect the {Q} node's {Q} input"),
        |world, c, _| {
            let spec = spec_labelled(&c[0]);
            let Some(port) = spec["inputs"]
                .as_array()
                .and_then(|ports| ports.iter().find(|p| text(&p["label"]) == c[1]))
                .map(|p| text(&p["id"]))
            else {
                fail!("{} has no input {}", c[0], c[1]);
            };
            let row = row_of(world, &c[0])?;
            touch_under(world, row, "flowOutlineConnect")?;
            await_popup(world, "spaceSheet", true)?;
            pick(world, &format!("in:{port}"))
        },
    );
    steps.surface_step(&format!("the user is offered {Q}"), |world, c, _| {
        if !ours(world) {
            return crate::steps::legacy_tree::offered_in_toast(world, &c[0]);
        }
        let wanted = listed(&c[0]);
        let labels = |w: &World| -> Vec<String> {
            sheet_rows(w)
                .as_array()
                .map(|rows| rows.iter().map(|r| text(&r["label"])).collect())
                .unwrap_or_default()
        };
        world.wait_until(
            |w| labels(w) == wanted,
            |w| format!("the sheet to offer {}; it offers {:?}", c[0], labels(w)),
        )
    });
    steps.step(&format!("the user taps the {Q} node"), |world, c, _| {
        let row = row_of(world, &c[0])?;
        world.touch_item(row)?;
        await_popup(world, "flowInspectorSheet", true)
    });
    steps.step("the node's settings are shown", |world, _, _| {
        await_popup(world, "flowInspectorSheet", true)?;
        world.wait_until(
            |w| w.find("nodeInspector").is_some(),
            |w| format!("the node's settings; the screen says: {}", says(w)),
        )
    });
    steps.step("the node's settings are not shown", |world, _, _| {
        await_popup(world, "flowInspectorSheet", false)
    });
    steps.step(
        &format!("the user removes the {Q} node from its menu"),
        |world, c, _| {
            from_menu(world, &c[0], "remove")?;
            await_popup(world, "spaceSheet", false)
        },
    );
    steps.step(
        &format!("the user runs the flow from the {Q} node"),
        |world, c, _| from_menu(world, &c[0], "run"),
    );
    steps.step(
        &format!("the MC is asked to run {Q} from the {Q} node"),
        |world, c, _| {
            let flow_id = desktop::flow_named(world, &c[0])?;
            let node_id = desktop::node_named(world, &flow_id, &c[1])?;
            world.wait_until(
                |w| {
                    desktop::calls(w, "flow.runNow")
                        .iter()
                        .any(|p| text(&p["flowId"]) == flow_id && text(&p["nodeId"]) == node_id)
                },
                |w| {
                    format!(
                        "flow.runNow from {}; asked {:?}",
                        c[1],
                        desktop::calls(w, "flow.runNow")
                    )
                },
            )
        },
    );

    // --- A run waiting on a proposal ---
    steps.surface_step(&format!("the proposal {Q} is shown"), |world, c, _| {
        if !ours(world) {
            return desktop::proposal_shown(world, &c[0]);
        }
        let said = c[0].clone();
        world.wait_until(
            |w| {
                w.find("flowProposal")
                    .is_some_and(|p| w.text_of(p, "text").contains(&said))
            },
            |w| format!("the proposal {said}; the screen says: {}", says(w)),
        )
    });
    steps.surface_step("the user (approves|rejects) the proposal", |world, c, _| {
        if !ours(world) {
            return desktop::decide(world, &c[0]);
        }
        world.touch(desktop::proposal_button(&c[0]))
    });
    steps.surface_step("no proposal is shown", |world, _, _| {
        if !ours(world) {
            return desktop::no_proposal(world);
        }
        world.wait_until(
            |w| w.find("flowProposal").is_none(),
            |w| format!("no proposal; the screen says: {}", says(w)),
        )
    });

    // --- A tablet ---
    steps.step("the node editor is shown", |world, _, _| {
        world.wait_until(
            |w| w.find("nodeEditor").is_some(),
            |w| format!("the node editor; the screen says: {}", says(w)),
        )
    });
    steps.step(
        "the node editor has bigger sockets, pinch zoom, long press for the add menu and tap to connect",
        |world, _, _| {
            let editor = world.item("nodeEditor")?;
            for flag in ["touchTargets", "pinchZoom", "longPressAddMenu", "tapToConnect"] {
                expect!(world.flag(editor, flag), "the node editor's {flag} is off");
            }
            Ok(())
        },
    );
}
