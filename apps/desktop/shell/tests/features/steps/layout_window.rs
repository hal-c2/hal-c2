//! The built-in layout laid out in a whole window (navigation/layout.feature):
//! how its columns give way as the window narrows, the edges the user drags,
//! and the right panel's tab strip. What the controllers decide by themselves
//! is layout.rs and panel.rs.

use hal_c2_shell::controllers::panel::RightPanel;
use ljos::item::{Modifiers, MouseButtons, PointerEvent};
use ljos::prelude::{ObjectId, Value};
use serde_json::{Value as Json, json};

use super::panel::{active_id, describe_panel, docked_tabs, stage_tabs, tab_id_titled, tab_titles};
use super::stream::{PROJECT, THREAD, look_at_thread};
use crate::brick::{self, Brick};
use crate::harness::{Failure, Outcome, Q, Steps, at};
use crate::world::World;
use crate::{expect, fail};

/// The width the panel is given where it cannot have it.
const GIVEN_WIDTH: i64 = 720;
/// The width the user gives the thread list.
const CHOSEN_WIDTH: i64 = 340;
/// How far a drag moves an edge.
const DRAG: f64 = 60.0;
/// A thread in the list besides the one shown.
const OTHER: &str = "Another thread";

/// What the scenario did, for its outcomes to check.
#[derive(Default)]
struct Window {
    /// The window's width.
    width: f64,
    /// The threads whose panel an older version saved: one that keeps tabs
    /// and one left with none.
    saved: Option<(String, String)>,
    /// The tab that became active, or that the outcome is about.
    tab: String,
    /// The tabs before the user did something to them.
    before: Vec<String>,
    /// What the window showed before the user did something.
    state: Json,
    /// The thread whose tab fills the centre, and another one.
    threads: (String, String),
}

/// Where an item is in the window.
#[derive(Clone, Copy, Debug, Default)]
struct Bounds {
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,
}

impl Bounds {
    fn width(self) -> f64 {
        self.right - self.left
    }
}

fn bounds(world: &World, brick: Brick, item: ObjectId) -> Outcome<Bounds> {
    let (left, top) = brick.at(world, item, 0.0, 0.0)?;
    let (right, bottom) = brick.at(world, item, 1.0, 1.0)?;
    Ok(Bounds {
        left,
        top,
        right,
        bottom,
    })
}

fn bounds_of(world: &World, brick: Brick, name: &str) -> Outcome<Bounds> {
    bounds(world, brick, brick.item(world, name)?)
}

fn same(a: f64, b: f64) -> bool {
    (a - b).abs() < 1.0
}

/// The built-in layout in a window `width` wide, on a thread.
fn window(world: &mut World, width: f64) -> Outcome<Brick> {
    world.mc.projects.entry(PROJECT.to_owned()).or_insert_with(
        || json!({"id": PROJECT, "title": PROJECT, "workspaceRoot": "/work/shop", "scripts": []}),
    );
    if world.shell_subscriptions() == 0 {
        world.connect()?;
    }
    look_at_thread(world, PROJECT)?;
    draw(world, width)
}

fn draw(world: &mut World, width: f64) -> Outcome<Brick> {
    let qml = format!(
        "import QtQuick\nimport HalC2.Bricks\nimport HalC2.Shell\n\
         ShellWindow {{ id: root; width: {width}; height: 800; \
         readonly property color themeBorder: Theme.palette.color(\"border\", \"red\"); \
         DefaultLayout {{ anchors.fill: parent; window: root }} }}\n"
    );
    Brick::show(world, &qml, width, 800.0)?;
    world.sync()?;
    world.part::<Window>().width = width;
    brick::shown(world)
}

/// The user is writing, so the keyboard is on the composer.
fn write_in_composer(world: &mut World, brick: Brick) -> Outcome {
    brick.click(world, "composerCard")?;
    let card = brick.item(world, "composerCard")?;
    expect!(
        world.accessible_nodes(card)?.iter().any(|n| n.focused),
        "the composer did not take the keyboard"
    );
    Ok(())
}

/// The window drawn, or one with room for everything.
fn drawn(world: &mut World) -> Outcome<Brick> {
    if world.part::<brick::Shown>().0.is_none() {
        return window(world, 1400.0);
    }
    brick::shown(world)
}

fn describe_columns(world: &World, brick: Brick) -> String {
    let of = |name: &str| bounds_of(world, brick, name).unwrap_or_default();
    format!(
        "the header is at {:?}, the thread {:?}, the details {:?}, the panel {:?}; {}",
        of("workspace"),
        of("threadArea"),
        of("threadDetailsPanel"),
        of("rightPanel"),
        describe_panel(world)
    )
}

/// The thread reaches from the thread list to the window's right edge.
fn thread_has_full_width(world: &World, brick: Brick, width: f64) -> bool {
    let list = bounds_of(world, brick, "threadSidebar").unwrap_or_default();
    bounds_of(world, brick, "threadArea")
        .is_ok_and(|thread| same(thread.left, list.right) && same(thread.right, width))
}

/// The column `name` shows whole over the thread, from the header down.
fn lies_over_thread(world: &World, brick: Brick, name: &str, width: f64) -> bool {
    let Ok(column) = brick.item(world, name) else {
        return false;
    };
    let (Ok(over), Ok(thread), Ok(header)) = (
        bounds(world, brick, column),
        bounds_of(world, brick, "threadArea"),
        bounds_of(world, brick, "workspace"),
    ) else {
        return false;
    };
    brick.flag(world, column, "visible")
        && over.width() >= 280.0
        && over.left >= thread.left
        && over.left < thread.right - 1.0
        && over.right <= width + 1.0
        && same(over.top, header.bottom)
}

/// The window's width now, which a scenario may have changed since it was drawn.
fn shown_width(world: &World, brick: Brick) -> Outcome<f64> {
    let root = brick.root(world).ok_or("the window did not load")?;
    match brick.read(world, root, "width") {
        Value::Real(width) => Ok(width),
        Value::Int(width) => Ok(f64::from(width)),
        other => fail!("the window's width is {other:?}"),
    }
}

fn wait_over_thread(world: &mut World, name: &'static str) -> Outcome {
    let brick = brick::shown(world)?;
    let width = shown_width(world, brick)?;
    world.wait_for_with(
        move |w| lies_over_thread(w, brick, name, width),
        move |w| {
            format!(
                "{name} to lie over the thread; {}",
                describe_columns(w, brick)
            )
        },
    )
}

fn wait_full_width(world: &mut World) -> Outcome {
    let brick = brick::shown(world)?;
    let width = shown_width(world, brick)?;
    world.wait_for_with(
        move |w| thread_has_full_width(w, brick, width),
        move |w| {
            format!(
                "the thread to have the full width; {}",
                describe_columns(w, brick)
            )
        },
    )
}

fn panel_open(world: &World) -> bool {
    at(&world.state("panel"), "isOpen").as_bool() == Some(true)
}

fn details_open(world: &World) -> bool {
    at(&world.state("panel"), "detailsOpen").as_bool() == Some(true)
}

fn open_panel(world: &mut World) -> Outcome {
    world.with::<RightPanel, _>(|p, engine| p.set_open(engine, true))?;
    world.sync()?;
    expect!(panel_open(world), "{}", describe_panel(world));
    Ok(())
}

fn open_details(world: &mut World) -> Outcome {
    if !details_open(world) {
        world.dispatch("threadPanel.toggle", json!({}))?;
        world.sync()?;
    }
    expect!(details_open(world), "{}", describe_panel(world));
    Ok(())
}

/// What the window shows besides the thread list's width.
fn shown_state(world: &World) -> Json {
    let mut layout = world.state("layout");
    if let Some(layout) = layout.as_object_mut() {
        layout.remove("sidebarWidth");
        // The room the thread has follows from the list's width.
        layout.remove("window");
    }
    json!({"route": world.state("route"), "panel": world.state("panel"), "layout": layout})
}

fn sidebar_width(world: &World) -> i64 {
    world.state("layout")["sidebarWidth"].as_i64().unwrap_or(-1)
}

/// The thread list is `wanted` wide, both kept and drawn.
fn expect_sidebar_width(world: &mut World, wanted: i64) -> Outcome {
    let brick = brick::shown(world)?;
    world.pump()?;
    let shown = bounds_of(world, brick, "threadSidebar")?.width();
    expect!(
        sidebar_width(world) == wanted && same(shown, wanted as f64),
        "the list is {shown} wide; the layout is {}",
        world.state("layout")
    );
    Ok(())
}

/// The thread with `pull_requests` (host, number) of acme/shop linked.
fn link(world: &mut World, pull_requests: &[(&str, i64)]) -> Outcome {
    let links: Vec<Json> = pull_requests
        .iter()
        .map(|(host, number)| {
            json!({"host": host, "repository": "acme/shop", "number": number,
                   "url": format!("https://{host}/acme/shop/pull/{number}"),
                   "source": "agent", "snapshot": null})
        })
        .collect();
    let mut row = world
        .mc
        .threads
        .get(THREAD)
        .cloned()
        .unwrap_or_else(|| json!({}));
    row["pullRequests"] = json!(links);
    world.mc.threads.insert(THREAD.into(), row.clone());
    world.mc.send_row(THREAD, &row);
    world.sync()
}

/// The user opens pull request `number` of acme/shop from the thread's links.
fn review(world: &mut World, host: &str, number: i64) -> Outcome {
    world.dispatch(
        "rightPanel.review",
        json!({"key": format!("{}/acme/shop#{number}", host.to_lowercase())}),
    )?;
    world.sync()
}

fn add(world: &mut World, kind: &str) -> Outcome {
    world.dispatch("rightPanel.add", json!({ "kind": kind }))?;
    world.sync()
}

/// The panel's tab strip, and whether the item `name` is whole inside it.
fn in_strip(world: &World, brick: Brick, name: &str) -> bool {
    let (Ok(strip), Ok(Some(item))) = (
        bounds_of(world, brick, "panelTabs"),
        brick.find(world, name),
    ) else {
        return false;
    };
    bounds(world, brick, item)
        .is_ok_and(|tab| tab.left >= strip.left - 1.0 && tab.right <= strip.right + 1.0)
}

fn describe_strip(world: &World, brick: Brick) -> String {
    let strip = bounds_of(world, brick, "panelTabs").unwrap_or_default();
    let tabs: Vec<String> = docked_tabs(world)
        .iter()
        .map(|id| {
            let item = brick.find(world, &format!("panelTab-{id}")).ok().flatten();
            match item.map(|item| bounds(world, brick, item)) {
                Some(Ok(tab)) => format!("{id} {:.0}–{:.0}", tab.left, tab.right),
                _ => format!("{id} not built"),
            }
        })
        .collect();
    format!(
        "the strip is {:.0}–{:.0}, its tabs {}",
        strip.left,
        strip.right,
        tabs.join(", ")
    )
}

/// Whether the strip offers to scroll left and right.
fn scrolls(world: &World, brick: Brick) -> Outcome<(bool, bool)> {
    let left = brick.item(world, "panelScrollLeft")?;
    let right = brick.item(world, "panelScrollRight")?;
    Ok((
        brick.flag(world, left, "enabled"),
        brick.flag(world, right, "enabled"),
    ))
}

/// The user turns the wheel over the strip until it stops.
fn scroll_strip(world: &mut World, notches: f64) -> Outcome {
    let brick = brick::shown(world)?;
    let strip = brick.item(world, "panelTabs")?;
    let (x, y) = brick.at(world, strip, 0.5, 0.5)?;
    for _ in 0..40 {
        world.wheel(x, y, notches)?;
    }
    world.advance(500)?;
    world.sync()
}

/// The user's panel, written as an older version left it.
fn save_older_panel(world: &mut World) -> Outcome {
    if world.shell_subscriptions() == 0 {
        world.connect()?;
    }
    let keeps = super::thread_list::ensure_thread(world, "Kept tabs", "")?;
    let loses = super::thread_list::ensure_thread(world, "Lost tabs", "")?;
    world.sync()?;
    world.quit()?;
    let file = world.home_dir().join("state/shell-panel.json");
    let saved = json!({"width": 540, "threads": [
        {"threadKey": keeps, "open": true, "tabs": ["whiteboard", "files", "diff"],
         "active": "whiteboard"},
        {"threadKey": loses, "open": true, "tabs": ["whiteboard"], "active": "whiteboard"},
    ]});
    std::fs::write(&file, saved.to_string())
        .map_err(|e| Failure(format!("{}: {e}", file.display())))?;
    world.launch();
    world.connect()?;
    world.sync()?;
    world.part::<Window>().saved = Some((keeps, loses));
    Ok(())
}

/// Opens the thread whose panel an older version saved; false when the
/// scenario is about another one.
pub fn opened_saved_panel(world: &mut World) -> Outcome<bool> {
    let Some((keeps, _)) = world.part::<Window>().saved.clone() else {
        return Ok(false);
    };
    super::thread_menu::view(world, &keeps)?;
    world.sync()?;
    Ok(true)
}

/// Escape pressed in the window drawn; false when the scenario drew none.
pub fn escape(world: &mut World) -> Outcome<bool> {
    if world.part::<Window>().width == 0.0 {
        return Ok(false);
    }
    brick::shown(world)?.press(world, "escape")?;
    world.sync()?;
    Ok(true)
}

pub fn register(steps: &mut Steps) {
    register_columns(steps);
    register_sidebar(steps);
    register_tabs(steps);
    register_strip(steps);
}

fn register_columns(steps: &mut Steps) {
    steps.step(r"the window is (\d+) pixels wide", |world, c, _| {
        let brick = window(world, c[0].parse().unwrap_or(1400.0))?;
        write_in_composer(world, brick)
    });
    steps.step(
        "the window is too narrow to show the thread and the right panel side by side|\
         the desktop window is narrow so the right panel opens as a sheet dialog|\
         the thread would be under 480 pixels wide beside the thread details|\
         the conversation would be too narrow with the thread details beside it",
        |world, _, _| {
            let brick = window(world, 960.0)?;
            write_in_composer(world, brick)
        },
    );
    steps.step(
        "the right panel and the thread details are open",
        |world, _, _| {
            add(world, "diff")?;
            world.dispatch("rightPanel.resize", json!({ "width": GIVEN_WIDTH }))?;
            open_details(world)?;
            open_panel(world)?;
            expect!(details_open(world), "{}", describe_panel(world));
            Ok(())
        },
    );
    steps.step(
        "the thread details are open beside the thread",
        |world, _, _| {
            open_details(world)?;
            let brick = brick::shown(world)?;
            world.wait_for_with(
                move |w| {
                    let of = |name: &str| bounds_of(w, brick, name).unwrap_or_default();
                    let (thread, details) = (of("threadArea"), of("threadDetailsPanel"));
                    details_open(w)
                        && thread.width() > 0.0
                        && details.width() > 0.0
                        && thread.right <= details.left + 1.0
                },
                move |w| describe_columns(w, brick),
            )
        },
    );
    steps.step(r"the thread keeps at least (\d+) pixels", |world, c, _| {
        let least: f64 = c[0].parse().unwrap_or(0.0);
        let brick = brick::shown(world)?;
        world.wait_for_with(
            move |w| bounds_of(w, brick, "threadArea").is_ok_and(|thread| thread.width() >= least),
            move |w| describe_columns(w, brick),
        )
    });
    steps.step(
        r"the thread is at least (\d+) pixels wide",
        |world, c, _| {
            let least: f64 = c[0].parse().unwrap_or(0.0);
            let brick = brick::shown(world)?;
            // Beside both columns, neither covering it.
            world.wait_for_with(
                move |w| {
                    let of = |name: &str| bounds_of(w, brick, name).unwrap_or_default();
                    let (thread, details) = (of("threadArea"), of("threadDetailsPanel"));
                    thread.width() >= least
                        && thread.right <= details.left + 1.0
                        && details.right <= of("rightPanel").left + 1.0
                },
                move |w| describe_columns(w, brick),
            )
        },
    );
    steps.step(
        "the right panel is narrower than the width it was given",
        |world, _, _| {
            let brick = brick::shown(world)?;
            let shown = bounds_of(world, brick, "rightPanel")?.width();
            let given = at(&world.state("panel"), "width").as_i64();
            expect!(
                given == Some(GIVEN_WIDTH) && shown >= 360.0 && shown < GIVEN_WIDTH as f64,
                "the panel is {shown} wide of {given:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "it is shown as a sheet over the thread, under the header|\
         the right panel slides over the thread",
        |world, _, _| {
            expect!(panel_open(world), "{}", describe_panel(world));
            wait_over_thread(world, "rightPanel")?;
            wait_full_width(world)
        },
    );
    steps.step(
        "they are shown over the thread, under the header|\
         the thread details open over the conversation instead of beside it",
        |world, _, _| {
            expect!(details_open(world), "{}", describe_panel(world));
            wait_over_thread(world, "threadDetailsPanel")?;
            wait_full_width(world)
        },
    );
    steps.step("the thread keeps the full width", |world, _, _| {
        wait_full_width(world)
    });
    steps.step("the right panel cannot be resized", |world, _, _| {
        let brick = brick::shown(world)?;
        let before = bounds_of(world, brick, "rightPanel")?;
        let kept = at(&world.state("panel"), "width").clone();
        let y = (before.top + before.bottom) / 2.0;
        // Just inside its leading edge, where a docked panel is dragged.
        let x = before.left + 2.0;
        world.pointer(|now| PointerEvent::press(x, y, now))?;
        world.pointer(|now| PointerEvent::moved(x - DRAG, y, MouseButtons::LEFT, now))?;
        world.pointer(|now| PointerEvent::release(x - DRAG, y, now))?;
        world.sync()?;
        let after = bounds_of(world, brick, "rightPanel")?;
        expect!(
            same(after.width(), before.width()) && *at(&world.state("panel"), "width") == kept,
            "dragged, the panel went from {before:?} to {after:?}; {}",
            describe_panel(world)
        );
        Ok(())
    });
    steps.step(
        "the user clicks the thread beside the right panel",
        |world, _, _| {
            wait_over_thread(world, "rightPanel")?;
            let brick = brick::shown(world)?;
            let thread = bounds_of(world, brick, "threadArea")?;
            world.click_at(thread.left + 40.0, (thread.top + thread.bottom) / 2.0)?;
            world.sync()
        },
    );
    steps.step("dismissing it shows the thread again", |world, _, _| {
        let brick = brick::shown(world)?;
        brick.press(world, "escape")?;
        world.sync()?;
        expect!(!panel_open(world), "{}", describe_panel(world));
        let scrim = brick.item(world, "panelScrim")?;
        expect!(
            !brick.flag(world, scrim, "visible"),
            "the thread is still covered"
        );
        wait_full_width(world)
    });
    steps.step(
        "the dialog exposes the accessible name \"Workspace panel\"",
        |world, _, _| {
            let brick = brick::shown(world)?;
            let panel = brick.item(world, "rightPanel")?;
            let nodes = world.accessible_nodes(panel)?;
            expect!(
                nodes
                    .iter()
                    .any(|n| n.role == "dialog" && n.name == "Workspace panel"),
                "a screen reader is told of {:?}",
                nodes
                    .iter()
                    .map(|n| format!("{} {}", n.role, n.name))
                    .collect::<Vec<_>>()
            );
            Ok(())
        },
    );
    steps.step("the user opens the thread details", |world, _, _| {
        let brick = brick::shown(world)?;
        expect!(!details_open(world), "{}", describe_panel(world));
        // The header's button, or its entry in the header's menu.
        if brick.find_visible(world, "threadDetailsToggle")?.is_some() {
            brick.click(world, "threadDetailsToggle")?;
        } else {
            world.dispatch("threadPanel.toggle", json!({}))?;
        }
        world.sync()
    });
    steps.step(
        "the thread details are open over the conversation",
        |world, _, _| {
            window(world, 960.0)?;
            open_details(world)?;
            wait_over_thread(world, "threadDetailsPanel")
        },
    );
    steps.step("the floating thread details close", |world, _, _| {
        let brick = brick::shown(world)?;
        let details = brick.item(world, "threadDetailsPanel")?;
        expect!(
            panel_open(world) && !details_open(world) && !brick.flag(world, details, "visible"),
            "{}",
            describe_columns(world, brick)
        );
        Ok(())
    });
    steps.step(
        "a 1 px border in the theme's border colour marks its leading edge",
        |world, _, _| {
            // The Given opened the panel; its window is drawn around it.
            let brick = drawn(world)?;
            open_panel(world)?;
            let border = brick.item(world, "panelBorder")?;
            let (line, panel) = (
                bounds(world, brick, border)?,
                bounds_of(world, brick, "rightPanel")?,
            );
            let Some(root) = brick.root(world) else {
                fail!("the window did not load");
            };
            let (drawn, theme) = (
                brick.text_of(world, border, "color"),
                brick.text_of(world, root, "themeBorder"),
            );
            expect!(
                brick.flag(world, border, "visible")
                    && same(line.width(), 1.0)
                    && same(line.left, panel.left)
                    && same(line.bottom - line.top, panel.bottom - panel.top)
                    && drawn == theme,
                "the border is {drawn} at {line:?}, the theme's {theme}, the panel at {panel:?}"
            );
            Ok(())
        },
    );
}

/// The thread list's edge.
fn register_sidebar(steps: &mut Steps) {
    steps.step(
        "the sidebar is open at a width the user chose",
        |world, _, _| {
            window(world, 1400.0)?;
            world.dispatch("sidebar.resize", json!({ "width": CHOSEN_WIDTH }))?;
            world.sync()?;
            expect_sidebar_width(world, CHOSEN_WIDTH)
        },
    );
    steps.step(
        "the user clicks the sidebar's edge without moving",
        |world, _, _| {
            brick::shown(world)?.click(world, "sidebarEdge")?;
            world.sync()
        },
    );
    steps.step("the sidebar keeps its width", |world, _, _| {
        expect_sidebar_width(world, CHOSEN_WIDTH)
    });
    steps.step("the sidebar stays open", |world, _, _| {
        let brick = brick::shown(world)?;
        let list = brick.item(world, "threadSidebar")?;
        expect!(
            world.state("layout")["sidebarCollapsed"] == json!(false)
                && brick.flag(world, list, "visible"),
            "{}",
            world.state("layout")
        );
        Ok(())
    });
    steps.step(
        "the user drags the sidebar's edge and lets go",
        |world, _, _| {
            let brick = window(world, 1400.0)?;
            let other = super::thread_list::ensure_thread(world, OTHER, "")?;
            world.dispatch("sidebar.resize", json!({ "width": CHOSEN_WIDTH }))?;
            world.sync()?;
            let state = shown_state(world);
            world.part::<Window>().state = state;
            world.clear_brick_actions();
            // Narrower, along another thread's row: let go over the list, a
            // click would open that thread.
            let edge = bounds_of(world, brick, "sidebarEdge")?;
            let row = bounds_of(world, brick, &format!("threadRow:{other}"))?;
            let (x, y) = ((edge.left + edge.right) / 2.0, (row.top + row.bottom) / 2.0);
            world.pointer(|now| PointerEvent::press(x, y, now))?;
            for step in 1..=4 {
                let to = x - DRAG * f64::from(step) / 4.0;
                world.pointer(|now| PointerEvent::moved(to, y, MouseButtons::LEFT, now))?;
            }
            world.pointer(|now| PointerEvent::release(x - DRAG, y, now))?;
            world.sync()
        },
    );
    steps.step(
        "the sidebar has the width where it was released",
        |world, _, _| expect_sidebar_width(world, CHOSEN_WIDTH - DRAG as i64),
    );
    steps.step("nothing else is activated by the release", |world, _, _| {
        let before = world.part::<Window>().state.clone();
        let after = shown_state(world);
        expect!(
            after == before && world.brick_actions().is_empty(),
            "the drag sent {} and left {after}; it was {before}",
            world.describe_brick_actions()
        );
        Ok(())
    });
}

fn register_tabs(steps: &mut Steps) {
    steps.step(
        &format!("the right panel has {Q}, {Q} and {Q} tabs and {Q} is active"),
        |world, c, _| {
            look_at_thread(world, PROJECT)?;
            for title in &c[..3] {
                add(world, &title.to_lowercase())?;
            }
            let titles = c[..3].to_vec();
            world.wait_for_with(
                move |w| {
                    let shown = tab_titles(w);
                    shown.len() == 3 && shown.iter().zip(&titles).all(|(a, b)| a.starts_with(b))
                },
                describe_panel,
            )?;
            let id = tab_id_titled(world, &c[3])?;
            world.dispatch("rightPanel.activate", json!({ "id": id }))?;
            world.sync()?;
            expect!(active_id(world) == id, "{}", describe_panel(world));
            Ok(())
        },
    );
    steps.step("a neighbouring tab is active", |world, _, _| {
        // Two are left, each beside where the closed one was.
        let (tabs, active) = (docked_tabs(world), active_id(world));
        expect!(
            tabs.len() == 2 && tabs.contains(&active),
            "{}",
            describe_panel(world)
        );
        Ok(())
    });
    steps.step("the right panel stays open", |world, _, _| {
        expect!(panel_open(world), "{}", describe_panel(world));
        Ok(())
    });
    steps.step(
        &format!("the right panel has only a {Q} tab"),
        |world, c, _| {
            look_at_thread(world, PROJECT)?;
            add(world, &c[0].to_lowercase())?;
            expect!(
                panel_open(world) && tab_titles(world) == [c[0].clone()],
                "{}",
                describe_panel(world)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user middle-clicks the {Q} tab"),
        |world, c, _| {
            let brick = drawn(world)?;
            open_panel(world)?;
            let id = tab_id_titled(world, &c[0])?;
            let tab = brick.item(world, &format!("panelTab-{id}"))?;
            let (x, y) = brick.at(world, tab, 0.3, 0.5)?;
            world.click_at_with(x, y, MouseButtons::MIDDLE, Modifiers::empty())?;
            world.sync()
        },
    );
    steps.step(
        "the right panel has a tab showing the thread's linked pull requests",
        |world, _, _| {
            look_at_thread(world, PROJECT)?;
            link(world, &[("github.com", 42)])?;
            add(world, "pull-requests")
        },
    );

    // Kept across visits and versions.
    steps.step(
        "the right panel was saved by an older version with a tab kind that no longer exists",
        |world, _, _| save_older_panel(world),
    );
    steps.step(
        "the remaining tabs are shown and the first of them is active",
        |world, _, _| {
            expect!(
                panel_open(world)
                    && tab_titles(world) == ["Files", "Diff"]
                    && active_id(world) == "files",
                "{}",
                describe_panel(world)
            );
            Ok(())
        },
    );
    steps.step("a panel left with no tabs stays closed", |world, _, _| {
        let Some((_, loses)) = world.part::<Window>().saved.clone() else {
            fail!("no panel was saved");
        };
        super::thread_menu::view(world, &loses)?;
        world.sync()?;
        expect!(
            !panel_open(world) && tab_titles(world).is_empty(),
            "{}",
            describe_panel(world)
        );
        Ok(())
    });
    steps.step(
        &format!("the right panel's tab of {Q} is open in the thread's centre"),
        |world, c, _| {
            let here = super::thread_list::ensure_thread(world, &c[0], "")?;
            let other = super::thread_list::ensure_thread(world, "Another thread", "")?;
            super::thread_menu::view(world, &other)?;
            add(world, "files")?;
            super::thread_menu::view(world, &here)?;
            add(world, "diff")?;
            world.dispatch("rightPanel.toggleMaximized", json!({}))?;
            world.sync()?;
            world.part::<Window>().threads = (here, other);
            expect_centre(world)
        },
    );
    steps.step(
        &format!("the user visits Settings or another thread and returns to {Q}"),
        |world, _, _| {
            let (here, other) = world.part::<Window>().threads.clone();
            world.dispatch("settings.open", json!({}))?;
            world.sync()?;
            expect!(
                world.state("panel").is_null(),
                "settings show {}",
                describe_panel(world)
            );
            world.dispatch("settings.back", json!({}))?;
            world.sync()?;
            expect_centre(world)?;
            super::thread_menu::view(world, &other)?;
            world.sync()?;
            super::thread_menu::view(world, &here)?;
            world.sync()
        },
    );
    steps.step(
        &format!("the tab still fills {Q}'s centre"),
        |world, _, _| expect_centre(world),
    );
    steps.step(
        "another thread's right panel stays where its user left it",
        |world, _, _| {
            let (_, other) = world.part::<Window>().threads.clone();
            super::thread_menu::view(world, &other)?;
            world.sync()?;
            expect!(
                panel_open(world)
                    && docked_tabs(world) == ["files"]
                    && active_id(world) == "files"
                    && stage_tabs(world).is_empty(),
                "{}",
                describe_panel(world)
            );
            Ok(())
        },
    );

    // Pull requests.
    steps.step(
        "the right panel has tabs for pull requests 42 and 43 of \"acme/shop\"",
        |world, _, _| {
            look_at_thread(world, PROJECT)?;
            link(world, &[("github.com", 42), ("github.com", 43)])?;
            review(world, "github.com", 42)?;
            review(world, "github.com", 43)?;
            let tabs = tab_titles(world);
            expect!(tabs == ["PR #42", "PR #43"], "{}", describe_panel(world));
            world.part::<Window>().before = docked_tabs(world);
            Ok(())
        },
    );
    steps.step("the user opens pull request 42 again", |world, _, _| {
        review(world, "github.com", 42)
    });
    steps.step("its tab is active", |world, _, _| {
        let id = tab_id_titled(world, "PR #42")?;
        expect!(active_id(world) == id, "{}", describe_panel(world));
        Ok(())
    });
    steps.step("no tab is added", |world, _, _| {
        let before = world.part::<Window>().before.clone();
        expect!(docked_tabs(world) == before, "{}", describe_panel(world));
        Ok(())
    });
}

/// The shown thread's diff fills its centre, the timeline put away.
fn expect_centre(world: &World) -> Outcome {
    let state = world.state("panel");
    expect!(
        stage_tabs(world) == ["diff"]
            && at(&state, "stage.focus").as_bool() == Some(true)
            && docked_tabs(world).is_empty(),
        "{}",
        describe_panel(world)
    );
    Ok(())
}

fn register_strip(steps: &mut Steps) {
    steps.step(
        "the right panel has more tabs than fit(?: across it)?",
        |world, _, _| {
            let brick = window(world, 1400.0)?;
            link(
                world,
                &[1, 2, 3, 4, 5, 6].map(|number| ("github.com", number)),
            )?;
            for kind in ["files", "diff", "agents", "previews", "pull-requests"] {
                add(world, kind)?;
            }
            for number in 1..=6 {
                review(world, "github.com", number)?;
            }
            open_panel(world)?;
            let buttons = brick.item(world, "panelScrollTabs")?;
            world.wait_for_with(
                move |w| {
                    brick.flag(w, buttons, "visible")
                        && in_strip(w, brick, &format!("panelTab-{}", active_id(w)))
                },
                move |w| {
                    format!(
                        "the tabs not to fit, {} in view; {}",
                        active_id(w),
                        describe_strip(w, brick)
                    )
                },
            )
        },
    );
    steps.step("the user scrolls the tabs sideways", |world, _, _| {
        let brick = brick::shown(world)?;
        // The last tab is the active one, so the first ones are cut off.
        let first = docked_tabs(world).first().cloned().unwrap_or_default();
        expect!(
            !in_strip(world, brick, &format!("panelTab-{first}")),
            "{}",
            describe_strip(world, brick)
        );
        world.part::<Window>().tab = first;
        scroll_strip(world, 1.0)
    });
    steps.step(
        "the tabs that were out of view come into view",
        |world, _, _| {
            let brick = brick::shown(world)?;
            let tab = world.part::<Window>().tab.clone();
            expect!(
                in_strip(world, brick, &format!("panelTab-{tab}")),
                "{}",
                describe_strip(world, brick)
            );
            Ok(())
        },
    );
    steps.step(
        "scrolling further is not offered at either end",
        |world, _, _| {
            let brick = brick::shown(world)?;
            let at_start = scrolls(world, brick)?;
            scroll_strip(world, -1.0)?;
            let last = docked_tabs(world).last().cloned().unwrap_or_default();
            let at_end = scrolls(world, brick)?;
            expect!(
                at_start == (false, true)
                    && at_end == (true, false)
                    && in_strip(world, brick, &format!("panelTab-{last}")),
                "left and right are offered {at_start:?} at the start, {at_end:?} at the end; {}",
                describe_strip(world, brick)
            );
            Ok(())
        },
    );
    steps.step("a tab that is out of view becomes active", |world, _, _| {
        let brick = brick::shown(world)?;
        let first = docked_tabs(world).first().cloned().unwrap_or_default();
        expect!(
            !in_strip(world, brick, &format!("panelTab-{first}")),
            "{}",
            describe_strip(world, brick)
        );
        world.dispatch("rightPanel.activate", json!({ "id": first }))?;
        world.part::<Window>().tab = first;
        world.sync()
    });
    steps.step("that tab is scrolled into view", |world, _, _| {
        let brick = brick::shown(world)?;
        let tab = world.part::<Window>().tab.clone();
        expect!(active_id(world) == tab, "{}", describe_panel(world));
        wait_in_strip(world, brick, format!("panelTab-{tab}"))
    });
    steps.step(
        "the Device tab and its close button are in view",
        |world, _, _| {
            let brick = brick::shown(world)?;
            let id = active_id(world);
            let title = tab_titles(world).last().cloned().unwrap_or_default();
            expect!(title == "Device", "{}", describe_panel(world));
            wait_in_strip(world, brick, format!("panelTab-{id}"))?;
            wait_in_strip(world, brick, format!("panelClose-{id}"))
        },
    );
    steps.step("scroll buttons are offered", |world, _, _| {
        let brick = brick::shown(world)?;
        let buttons = brick.item(world, "panelScrollTabs")?;
        let offered = scrolls(world, brick)?;
        // At the last tab there is only the way back.
        expect!(
            brick.flag(world, buttons, "visible") && offered.0,
            "left and right are offered {offered:?}"
        );
        Ok(())
    });
}

fn wait_in_strip(world: &mut World, brick: Brick, name: String) -> Outcome {
    let wanted = name.clone();
    world.wait_for_with(
        move |w| in_strip(w, brick, &name),
        move |w| format!("{wanted} in view; {}", describe_strip(w, brick)),
    )
}
