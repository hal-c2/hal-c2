//! The phone's terminal screen (features/mobile/terminal.feature and the
//! @mobile scenarios of features/terminal/): mobile-qt's TerminalSteps.cpp,
//! against the MC's terminal manager as desktop's FakeTerminals fakes
//! it. A soft keyboard has no offscreen form: its steps assert what the
//! screen asked of it and where the focus is.

use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::terminals::Terminals;
use ljos::item::{KeyEvent, Modifiers, PointerId, TouchEvent, TouchPhase, key, kurbo};
use ljos::prelude::{ObjectId, Value};
use serde_json::{Value as Json, json};

use crate::fake_mc::{FakeMc, Rpc};
use crate::harness::{Failure, Outcome, Q, Steps, at, show, text};
use crate::phone::thread::{be_in_thread, have_thread, open_panel, shown_thread};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::terminal::{
    FakeTerminals, Terminal, active_terminal, describe_terminal_calls, drawer_open, print,
    send_snapshot, send_terminal, send_terminals, terminal_key, terminal_summary, terminal_writes,
};
use crate::world::World;
use crate::{expect, fail};

/// What a scenario remembers between steps.
#[derive(Default)]
struct Seen {
    size: (i64, i64),
    scroll: f64,
    typed_at: String,
    writes: usize,
    calls: usize,
    clipboard: String,
    too_many_lines: bool,
    /// Where the keyboard was before the last key of the row (a diagnostic).
    focus_before_key: String,
    /// The terminal the user cleared.
    cleared: String,
    /// The thread's other live terminals before a shell exited under a screen.
    live_before: Vec<String>,
}

/// The MC's `terminal.close` answers waiting for "the MC closes".
#[derive(Default)]
struct HeldCloses {
    holding: bool,
    held: Vec<Rpc>,
}

/// The MC's terminal manager where the phone leans on it beyond what the
/// desktop's fake does: terminal.open starts a shell that has ended again,
/// terminal.clear empties the screen, and a close can be held.
fn extension(mc: &mut FakeMc) {
    mc.on_rpc("terminal.open", |mc, rpc| {
        let key = terminal_key(&rpc.payload);
        // A refused open starts nothing: the shared handler refuses it.
        let refused = !mc.part::<FakeTerminals>().refuse_open.is_empty();
        let restarted = match mc.part::<FakeTerminals>().terminals.get_mut(&key) {
            Some(terminal)
                if !refused
                    && matches!(
                        text(&terminal.summary["status"]).as_str(),
                        "exited" | "error"
                    ) =>
            {
                terminal.summary["status"] = json!("running");
                terminal.history.clear();
                Some(terminal.summary.clone())
            }
            _ => None,
        };
        if let Some(summary) = restarted {
            send_terminals(mc, &json!({"type": "upsert", "terminal": summary}));
            for id in mc.subscribers("terminal") {
                if terminal_key(&mc.shape_of(id)["input"]) == key {
                    send_snapshot(mc, id, &key);
                }
            }
        }
        mc.pass_on(rpc)
    });
    mc.on_rpc("terminal.clear", |mc, rpc| {
        let key = terminal_key(&rpc.payload);
        if let Some(terminal) = mc.part::<FakeTerminals>().terminals.get_mut(&key) {
            terminal.history.clear();
        }
        send_terminal(mc, &key, &json!({"type": "cleared"}));
        mc.pass_on(rpc)
    });
    mc.on_rpc("terminal.close", |mc, rpc| {
        if mc.part::<HeldCloses>().holding {
            mc.part::<FakeTerminals>()
                .calls
                .push(json!({"method": rpc.method, "payload": rpc.payload}));
            mc.part::<HeldCloses>().held.push(rpc.clone());
            return Ok(());
        }
        mc.pass_on(rpc)
    });
}

/// The ids of the thread's terminals whose shells are running.
fn live_terminals(world: &mut World) -> Vec<String> {
    let prefix = format!("{}/", world.phone().thread);
    world
        .mc
        .part::<FakeTerminals>()
        .terminals
        .iter()
        .filter(|(_, t)| text(&t.summary["status"]) == "running")
        .filter_map(|(key, _)| key.strip_prefix(&prefix).map(str::to_owned))
        .collect()
}

/// The thread's terminal `id` with `status`, in the shop's folder.
fn add_terminal(world: &mut World, id: &str, status: &str, busy: bool) {
    let thread = world.phone().thread.clone();
    let mut summary = terminal_summary(&thread, id, "/work/shop");
    summary["status"] = json!(status);
    summary["hasRunningSubprocess"] = json!(busy);
    world.mc.part::<FakeTerminals>().terminals.insert(
        format!("{thread}/{id}"),
        Terminal {
            summary: summary.clone(),
            history: String::new(),
            sequence: 0,
        },
    );
    send_terminals(
        &mut world.mc,
        &json!({"type": "upsert", "terminal": summary}),
    );
}

fn print_to(world: &mut World, id: &str, data: &str) {
    let thread = world.phone().thread.clone();
    print(&mut world.mc, &thread, id, data);
}

/// The shell in `id` exits: the terminal hears it, and so does the list.
fn end_shell(world: &mut World, id: &str) {
    let key = format!("{}/{id}", world.phone().thread);
    let Some(terminal) = world.mc.part::<FakeTerminals>().terminals.get_mut(&key) else {
        return;
    };
    terminal.summary["status"] = json!("exited");
    let summary = terminal.summary.clone();
    send_terminal(
        &mut world.mc,
        &key,
        &json!({"type": "exited", "exitCode": 0}),
    );
    send_terminals(
        &mut world.mc,
        &json!({"type": "upsert", "terminal": summary}),
    );
}

fn calls_named(world: &World, method: &str) -> Vec<Json> {
    world
        .mc
        .peek::<FakeTerminals>()
        .map(|fake| {
            fake.calls
                .iter()
                .filter(|call| call["method"] == method)
                .map(|call| call["payload"].clone())
                .collect()
        })
        .unwrap_or_default()
}

fn screen_texts(world: &World) -> String {
    world.texts().join(" | ")
}

fn name_of(world: &World, item: ObjectId) -> String {
    world.text_of(item, "objectName")
}

/// The scenarios of features/terminal/ have no Background: paired, in
/// "Fix checkout".
fn ensure_thread(world: &mut World) -> Outcome {
    if !world
        .peek_part::<crate::phone::Phone>()
        .is_none_or(|p| p.thread.is_empty())
        && world.is_open()
        && (drawer_open(world) || !shown_thread(world).is_empty())
    {
        return Ok(());
    }
    be_in_thread(world, "Fix checkout")
}

/// The terminal item the phone draws for the active terminal.
fn terminal_item(world: &World) -> Option<ObjectId> {
    let is_terminal = |engine: &ljos::prelude::Engine, item: ObjectId| {
        engine.to_js_string(&engine.read_by_name(item, "objectName")) == "HalC2Terminal"
            && matches!(engine.read_by_name(item, "visible"), Value::Bool(true))
    };
    match world.find(&format!("terminalCell-{}", active_terminal(world))) {
        Some(cell) => world.find_under(cell, is_terminal),
        None => world.find_where(is_terminal),
    }
}

fn number(world: &World, item: ObjectId, name: &str) -> f64 {
    world.read(item, name).to_number()
}

fn showing(world: &World, id: &str) -> bool {
    world
        .find("terminalScreen")
        .is_some_and(|screen| world.flag(screen, "visible"))
        && drawer_open(world)
        && active_terminal(world) == id
        && terminal_item(world).is_some()
}

fn describe_screen(world: &World) -> String {
    format!(
        "the active terminal is {} ({}; key row {}, terminal {}), and the screen says: {}",
        active_terminal(world),
        if drawer_open(world) { "open" } else { "shut" },
        if world
            .find("terminalKeyRow")
            .is_some_and(|r| world.flag(r, "visible"))
        {
            "shown"
        } else {
            "hidden"
        },
        match terminal_item(world) {
            Some(t) if world.flag(t, "activeFocus") => "focused",
            Some(_) => "unfocused",
            None => "missing",
        },
        screen_texts(world)
    )
}

pub(crate) fn wait_shown(world: &mut World, id: &str) -> Outcome {
    let wanted = id.to_owned();
    world.wait_until(
        move |w| showing(w, &wanted),
        |w| format!("{id} on the screen; {}", describe_screen(w)),
    )
}

/// The screen of the terminal opening picks, drawn and ready.
fn open_terminal(world: &mut World) -> Outcome {
    ensure_thread(world)?;
    world.touch("threadTerminal")?;
    world.wait_until(
        |w| {
            w.find("terminalScreen")
                .is_some_and(|s| w.flag(s, "visible"))
                && terminal_item(w).is_some()
        },
        |w| format!("the terminal's screen; {}", describe_screen(w)),
    )
}

fn ensure_shown(world: &mut World) -> Outcome<ObjectId> {
    ensure_thread(world)?;
    if !drawer_open(world) {
        open_terminal(world)?;
    }
    world.wait_until(
        |w| terminal_item(w).is_some(),
        |w| format!("a terminal; {}", describe_screen(w)),
    )?;
    world.sync()?;
    terminal_item(world).ok_or_else(|| Failure("no terminal".into()))
}

fn terminal_call(world: &World, method: &str) -> String {
    let Some(terminal) = terminal_item(world) else {
        return String::new();
    };
    match world.engine().invoke_by_name(terminal, method, &[]) {
        Ok(value) => world.engine().to_js_string(&value).to_string(),
        Err(_) => String::new(),
    }
}

fn terminal_text(world: &World) -> String {
    terminal_call(world, "text")
}

fn selected_text(world: &World) -> String {
    terminal_call(world, "selectedText")
}

fn has_selection(world: &World) -> bool {
    terminal_item(world).is_some_and(|t| world.flag(t, "hasSelection"))
}

fn wait_for_output(world: &mut World, wanted: &str) -> Outcome {
    let shown = wanted.to_owned();
    world.wait_until(
        move |w| terminal_text(w).contains(&shown),
        |w| {
            format!(
                "{wanted} on the terminal, which shows: {}",
                terminal_text(w)
            )
        },
    )
}

/// The lines of `fill`: a word as wide as the rest of the row, so the
/// middle of the terminal is on one.
fn fill_lines(rows: i64, columns: i64, extra: i64) -> Vec<String> {
    (0..rows + extra)
        .map(|row| {
            let line = format!("row {} 3 tests failed ", row + 1);
            let pad = (columns - 1 - line.len() as i64).max(1) as usize;
            format!("{line}{}", "x".repeat(pad))
        })
        .collect()
}

/// Enough output to fill the terminal, and `extra` rows more.
fn fill(world: &mut World, extra: i64) -> Outcome {
    let terminal = ensure_shown(world)?;
    let rows = number(world, terminal, "rows") as i64;
    let columns = number(world, terminal, "columns") as i64;
    let output: String = fill_lines(rows, columns, extra)
        .iter()
        .map(|line| format!("{line}\r\n"))
        .collect();
    let active = active_terminal(world);
    print_to(world, &active, &output);
    wait_for_output(world, &format!("row {}", rows + extra))
}

fn print_lines(world: &mut World, count: usize) -> Outcome {
    ensure_shown(world)?;
    let output: String = (1..=count)
        .map(|line| format!("output line {line}\r\n"))
        .collect();
    let active = active_terminal(world);
    print_to(world, &active, &output);
    wait_for_output(world, &format!("output line {count}"))
}

/// Where `item`'s centre is in the window.
fn centre(world: &World, item: ObjectId) -> Outcome<(f64, f64)> {
    let (width, height) = (number(world, item, "width"), number(world, item, "height"));
    match world.engine().invoke_by_name(
        item,
        "mapToItem",
        &[
            Value::Null,
            Value::from(width / 2.0),
            Value::from(height / 2.0),
        ],
    ) {
        Ok(Value::Point(point)) => Ok((point.x, point.y)),
        other => fail!("no point for {}: {other:?}", name_of(world, item)),
    }
}

/// One finger at (x, y) of the window, as a touch screen reports it.
pub(crate) fn finger(world: &mut World, phase: TouchPhase, x: f64, y: f64) -> Outcome<bool> {
    world.fingers(|time| {
        vec![TouchEvent {
            id: PointerId(7),
            phase,
            pos: kurbo::Point::new(x, y),
            time,
        }]
    })
}

/// A finger's tap on the item named `object_name`: the terminal's finger
/// area takes no mouse.
pub(crate) fn tap(world: &mut World, object_name: &str) -> Outcome {
    let item = world.item(object_name)?;
    let (x, y) = centre(world, item)?;
    finger(world, TouchPhase::Begin, x, y)?;
    finger(world, TouchPhase::End, x, y)?;
    Ok(())
}

/// A finger held on `item` until `done`, then lifted.
pub(crate) fn hold(
    world: &mut World,
    item: ObjectId,
    done: impl Fn(&World) -> bool,
    what: &str,
) -> Outcome {
    let (x, y) = centre(world, item)?;
    finger(world, TouchPhase::Begin, x, y)?;
    let mut waited = 0;
    while !done(world) && waited < 2000 {
        world.advance(50)?;
        waited += 50;
    }
    finger(world, TouchPhase::End, x, y)?;
    expect!(
        done(world),
        "held for {waited} ms, still no {what}; the screen says: {}",
        screen_texts(world)
    );
    Ok(())
}

/// A finger dragged `dy` down from `item`'s centre, a frame per step;
/// `before_lift` runs with it still down.
fn swipe(
    world: &mut World,
    item: ObjectId,
    dy: f64,
    before_lift: impl FnOnce(&mut World) -> Outcome,
) -> Outcome {
    let (x, y) = centre(world, item)?;
    finger(world, TouchPhase::Begin, x, y)?;
    let steps = 8;
    for step in 1..=steps {
        let moved = dy * f64::from(step) / f64::from(steps);
        world.advance(16)?;
        finger(world, TouchPhase::Move, x, y + moved)?;
    }
    before_lift(world)?;
    finger(world, TouchPhase::End, x, y + dy)?;
    Ok(())
}

/// A key of the row, scrolled to as a thumb would.
fn press_row_key(world: &mut World, name: &str) -> Outcome {
    let object_name = format!("terminalKey:{name}");
    let wanted = object_name.clone();
    world.wait_until(
        move |w| w.find(&wanted).is_some(),
        |w| {
            format!(
                "the key {name} on the row; the screen says: {}",
                screen_texts(w)
            )
        },
    )?;
    let key = world.item(&object_name)?;
    let focus = focus_holder(world);
    seen(world).focus_before_key = focus;
    let row = world.item("terminalKeyRow")?;
    let most = (number(world, row, "contentWidth") - number(world, row, "width")).max(0.0);
    let x = (number(world, key, "x")
        - (number(world, row, "width") - number(world, key, "width")) / 2.0)
        .clamp(0.0, most);
    world
        .engine()
        .write_by_name(row, "contentX", Value::from(x))
        .map_err(|e| Failure(format!("could not scroll the row: {e:?}")))?;
    world.sync()?;
    world.touch_item(key)
}

fn joined_writes(world: &World) -> String {
    terminal_writes(world, &active_terminal(world)).concat()
}

/// What the active terminal was sent after its first `from` writes is `data`.
fn wait_written_since(world: &mut World, from: usize, data: &str) -> Outcome {
    let since = move |w: &World| {
        terminal_writes(w, &active_terminal(w))
            .get(from..)
            .map(|writes| writes.concat())
            .unwrap_or_default()
    };
    let wanted = data.to_owned();
    world.wait_until(
        move |w| since(w) == wanted,
        move |w| {
            format!(
                "the terminal to be sent exactly {data:?}; it got {:?}, and the MC has {}",
                since(w),
                describe_terminal_calls(w)
            )
        },
    )
}

fn wait_written(world: &mut World, data: &str) -> Outcome {
    let wanted = data.to_owned();
    world.wait_until(
        move |w| joined_writes(w).ends_with(&wanted),
        |w| {
            format!(
                "the terminal to receive {data:?}; it got {:?} (the keyboard is on {}, and was on {} before the row's key; {}), and the MC has {}",
                joined_writes(w),
                focus_holder(w),
                w.peek_part::<Seen>().map(|s| s.focus_before_key.clone()).unwrap_or_default(),
                terminal_chain(w),
                describe_terminal_calls(w)
            )
        },
    )
}

/// What has the keyboard: the names along the focus chain, outermost first.
fn focus_holder(world: &World) -> String {
    let chain = std::cell::RefCell::new(Vec::new());
    world.find_where(|engine, item| {
        let name = engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .to_string();
        if matches!(engine.read_by_name(item, "activeFocus"), Value::Bool(true)) && !name.is_empty()
        {
            chain.borrow_mut().push(name);
        }
        false
    });
    chain.into_inner().join(" > ")
}

/// The terminal and the items above it, each as name(focus,activeFocus).
fn terminal_chain(world: &World) -> String {
    let Some(mut cur) = terminal_item(world) else {
        return "no terminal".into();
    };
    let engine = world.engine();
    let mut out = Vec::new();
    for _ in 0..40 {
        let name = engine
            .to_js_string(&engine.read_by_name(cur, "objectName"))
            .to_string();
        let flag = |p: &str| matches!(engine.read_by_name(cur, p), Value::Bool(true)) as u8;
        out.push(format!(
            "{}(f{} af{} en{})",
            if name.is_empty() {
                engine.to_js_string(&Value::Object(cur)).to_string()
            } else {
                name
            },
            flag("focus"),
            flag("activeFocus"),
            flag("enabled")
        ));
        match engine.visual_parent(cur) {
            Some(p) => cur = p,
            None => break,
        }
    }
    out.join(" < ")
}

fn held_modifier(world: &World) -> String {
    text(at(&world.state("mobileTerminal"), "held"))
}

fn menu_items(world: &World) -> Vec<Json> {
    at(&world.state("menu"), "items")
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn open_menu(world: &mut World) -> Outcome {
    ensure_thread(world)?;
    if drawer_open(world) {
        world.touch("terminalMenu")?;
    } else {
        let entry = world.item("threadTerminal")?;
        hold(world, entry, |w| !menu_items(w).is_empty(), "terminal menu")?;
    }
    world.wait_until(
        |w| w.find("mobileMenuItem:new").is_some(),
        |w| format!("the terminal menu; the screen says: {}", screen_texts(w)),
    )
}

/// The ids of the menu's rows, in order, without their groups'.
fn menu_rows(world: &World) -> Vec<String> {
    let mut rows = Vec::new();
    for item in menu_items(world) {
        match item["children"].as_array().filter(|c| !c.is_empty()) {
            Some(children) => rows.extend(children.iter().map(|c| text(&c["id"]))),
            None => rows.push(text(&item["id"])),
        }
    }
    rows
}

fn menu_row(world: &World, id: &str) -> Outcome<Json> {
    for item in menu_items(world) {
        if item["id"] == id {
            return Ok(item);
        }
        for child in item["children"].as_array().into_iter().flatten() {
            if child["id"] == id {
                return Ok(child.clone());
            }
        }
    }
    fail!("the menu has no {id}, only {}", menu_rows(world).join(", "))
}

fn choose(world: &mut World, id: &str) -> Outcome {
    world.touch(&format!("mobileMenuItem:{id}"))?;
    world.wait_until(
        |w| w.state("menu").is_null(),
        |w| format!("the menu to close; it is {}", show(&w.state("menu"))),
    )?;
    world.sync()
}

fn add_script(world: &mut World, name: &str, setup: bool) -> Outcome {
    let mut row = world
        .mc
        .projects
        .get("shop")
        .cloned()
        .unwrap_or_else(|| json!({}));
    let mut scripts = row["scripts"].as_array().cloned().unwrap_or_default();
    scripts.push(
        json!({"id": name, "name": name, "command": format!("bun run {name}"),
        "icon": "play", "runOnWorktreeCreate": setup}),
    );
    row["scripts"] = json!(scripts);
    world.mc.projects.insert("shop".into(), row.clone());
    world.mc.send_row_of("shop", &row, "project");
    world.sync()
}

fn listing_ids(world: &World) -> Vec<String> {
    world
        .with::<Terminals, _>(|t, _| t.listing())
        .map(|rows| rows.into_iter().map(|row| row.terminal_id).collect())
        .unwrap_or_default()
}

/// Terminals of the thread, as the phone has heard of them.
fn known(world: &mut World, ids: &[&str]) -> Outcome {
    let wanted: Vec<String> = ids.iter().map(|s| s.to_string()).collect();
    world.wait_until(
        move |w| {
            let listed = listing_ids(w);
            wanted.iter().all(|id| listed.contains(id))
        },
        |w| {
            format!(
                "the phone to hear of {ids:?}; it lists {:?}",
                listing_ids(w)
            )
        },
    )
}

fn have(world: &mut World, ids: &[&str]) -> Outcome {
    ensure_thread(world)?;
    for id in ids {
        add_terminal(world, id, "running", false);
    }
    known(world, ids)
}

fn open_on(world: &mut World, id: &str) -> Outcome {
    if !drawer_open(world) {
        open_terminal(world)?;
    }
    if active_terminal(world) != id {
        open_menu(world)?;
        choose(world, &format!("terminal:{id}"))?;
    }
    wait_shown(world, id)
}

pub(crate) fn press(world: &mut World, event: KeyEvent) -> Outcome {
    let release = KeyEvent::release(event.key).with_modifiers(event.modifiers);
    world.key(&event)?;
    world.key(&release)?;
    Ok(())
}

fn context_state(world: &World) -> Json {
    at(&world.state("mobileTerminal"), "context").clone()
}

fn draft_contexts(world: &World) -> Vec<Json> {
    at(&world.state("composer"), "terminalContexts")
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn wait_draft_range(world: &mut World, start: i64, end: i64) -> Outcome {
    world.wait_until(
        move |w| {
            draft_contexts(w).last().is_some_and(|last| {
                last["lineStart"].as_i64() == Some(start) && last["lineEnd"].as_i64() == Some(end)
            })
        },
        |w| {
            format!(
                "lines {start} to {end} in the draft, which has {:?}",
                draft_contexts(w)
            )
        },
    )
}

pub(crate) fn toast_says(world: &mut World, wanted: &str) -> Outcome {
    let said = wanted.to_owned();
    world.wait_until(
        move |w| show(&w.state("toasts")).contains(&said),
        |w| format!("{wanted} in the toasts: {}", show(&w.state("toasts"))),
    )
}

pub(crate) fn wait_shows(world: &mut World, wanted: &str) -> Outcome {
    let said = wanted.to_owned();
    world.wait_until(
        move |w| w.texts().iter().any(|t| t.contains(&said)),
        |w| format!("{wanted} on the screen, which says: {}", screen_texts(w)),
    )
}

fn select_word(world: &mut World) -> Outcome {
    let fingers = world.item("terminalFingers")?;
    hold(world, fingers, has_selection, "selected word")?;
    world.sync()
}

fn add_visible_lines(world: &mut World) -> Outcome {
    ensure_shown(world)?;
    open_menu(world)?;
    choose(world, "context")
}

fn seen(world: &mut World) -> &mut Seen {
    world.part::<Seen>()
}

/// What the scenarios spell a key as, and what the shell gets for it.
fn encoded(spelt: &str) -> &'static str {
    match spelt {
        "Escape" => "\x1b",
        "Tab" => "\t",
        "back-tab" => "\x1b[Z",
        "the Up arrow" => "\x1b[A",
        "the Left arrow" => "\x1b[D",
        "a tilde" => "~",
        "a pipe" => "|",
        "Control-C" | "a Control-C" => "\x03",
        "Control-Z" => "\x1a",
        "the delete key" => "\x7f",
        "Return" => "\r",
        "the Up arrow with Control" => "\x1b[1;5A",
        "the Left arrow with Meta" => "\x1b[1;3D",
        "the Up arrow with Meta" => "\x1b[1;3A",
        _ => "",
    }
}

pub fn register(steps: &mut Steps) {
    steps.extension(extension);
    register_opening(steps);
    register_several(steps);
    register_keys(steps);
    register_paste(steps);
    register_fingers(steps);
    register_menu(steps);
    register_context(steps);
    register_selecting(steps);
}

fn register_opening(steps: &mut Steps) {
    steps.surface_step("the user opens the terminal", |world, _, _| {
        open_terminal(world)
    });
    steps.step(
        "the user opens the terminal without choosing one",
        |world, _, _| open_terminal(world),
    );
    steps.step(
        "the user opens a terminal that has not been started",
        |world, _, _| open_terminal(world),
    );
    steps.step(
        "the user opens the thread's terminal on the phone",
        |world, _, _| open_terminal(world),
    );

    steps.step(
        "the user sees that the terminal is opening",
        |world, _, _| {
            world.wait_until(
                |w| w.find("terminalScreen").is_some(),
                |w| format!("the terminal's screen; it says: {}", screen_texts(w)),
            )
        },
    );

    steps.step("the thread's terminal session is shown", |world, _, _| {
        world.wait_until(
            |w| {
                let key = format!(
                    "{}/term-1",
                    w.peek_part::<crate::phone::Phone>()
                        .map(|p| p.thread.clone())
                        .unwrap_or_default()
                );
                !calls_named(w, "terminal.write").is_empty()
                    || w.mc
                        .peek::<FakeTerminals>()
                        .is_some_and(|f| f.terminals.contains_key(&key))
            },
            |w| {
                format!(
                    "the thread's terminal to start; the MC got {}",
                    describe_terminal_calls(w)
                )
            },
        )?;
        wait_shown(world, "term-1")
    });

    steps.step(
        &format!("the thread's shell {Q} is running and {Q} is not"),
        |world, c, _| {
            ensure_thread(world)?;
            add_terminal(world, &c[1], "exited", false);
            add_terminal(world, &c[0], "running", false);
            known(world, &[&c[0], &c[1]])
        },
    );

    steps.step(
        &format!("the thread has {Q} and {Q} running"),
        |world, c, _| have(world, &[&c[0], &c[1]]),
    );

    steps.step("the thread works in its own worktree", |world, _, _| {
        ensure_thread(world)?;
        let thread = world.phone().thread.clone();
        let mut row = world.mc.threads.get(&thread).cloned().unwrap_or_default();
        row["worktreePath"] = json!("/work/worktrees/checkout");
        world.mc.threads.insert(thread.clone(), row.clone());
        world.mc.send_row(&thread, &row);
        world.wait_until(
            |w| text(at(&w.state("workspace"), "worktreePath")) == "/work/worktrees/checkout",
            |w| {
                format!(
                    "the thread's worktree; the workspace is {}",
                    show(&w.state("workspace"))
                )
            },
        )
    });

    steps.step(
        "its shell starts in the thread's worktree",
        |world, _, _| {
            let key = format!("{}/term-1", world.phone().thread);
            let found = key.clone();
            world.wait_until(
                move |w| {
                    w.mc.peek::<FakeTerminals>()
                        .is_some_and(|f| f.terminals.contains_key(&found))
                },
                |w| {
                    format!(
                        "the shell to start; the MC got {}",
                        describe_terminal_calls(w)
                    )
                },
            )?;
            let cwd = text(&world.mc.part::<FakeTerminals>().terminals[&key].summary["cwd"]);
            expect!(cwd == "/work/worktrees/checkout", "it started in {cwd}");
            Ok(())
        },
    );

    steps.step(
        &format!("the user has opened {Q} on the phone before"),
        |world, c, _| {
            open_terminal(world)?;
            wait_shown(world, &c[0])?;
            world.wait_until(
                |w| !calls_named(w, "terminal.resize").is_empty(),
                |w| format!("the shell to hear the size: {}", describe_terminal_calls(w)),
            )?;
            let terminal = terminal_item(world).ok_or_else(|| Failure("no terminal".into()))?;
            let size = (
                number(world, terminal, "columns") as i64,
                number(world, terminal, "rows") as i64,
            );
            seen(world).size = size;
            world.back()?;
            world.wait_until(
                |w| !drawer_open(w),
                |w| format!("the terminal to be left; {}", describe_screen(w)),
            )?;
            let calls = world.mc.part::<FakeTerminals>().calls.len();
            seen(world).calls = calls;
            Ok(())
        },
    );

    steps.step(&format!("the user opens {Q} again"), |world, c, _| {
        open_terminal(world)?;
        wait_shown(world, &c[0])?;
        world.sync()
    });

    steps.step("it opens at the size it last had", |world, _, _| {
        let terminal = terminal_item(world).ok_or_else(|| Failure("no terminal".into()))?;
        let now = (
            number(world, terminal, "columns") as i64,
            number(world, terminal, "rows") as i64,
        );
        let was = seen(world).size;
        expect!(now == was, "it is {now:?}, and was {was:?}");
        Ok(())
    });

    steps.step("it does not briefly show another size", |world, _, _| {
        let (size, from) = (seen(world).size, seen(world).calls);
        let calls = world.mc.part::<FakeTerminals>().calls.clone();
        for call in calls
            .iter()
            .skip(from)
            .filter(|c| c["method"] == "terminal.resize")
        {
            let payload = &call["payload"];
            expect!(
                payload["cols"].as_i64() == Some(size.0)
                    && payload["rows"].as_i64() == Some(size.1),
                "the shell was told {payload}"
            );
        }
        Ok(())
    });

    steps.step(
        &format!("the environment {Q} is not connected"),
        |world, _, _| {
            world.client().set_retry_delays(vec![
                std::time::Duration::from_millis(20),
                std::time::Duration::from_secs(3600),
            ]);
            world.mc.stop_accepting();
            world.mc.drop_connection();
            world.wait_until(
                |w| text(at(&w.state("connection"), "phase")) != "connected",
                |w| {
                    format!(
                        "the phone to give up for now; it is {}",
                        show(&w.state("connection"))
                    )
                },
            )
        },
    );

    steps.step(
        "the user is told the terminal will load when the environment is ready",
        |world, _, _| {
            world.wait_until(
                |w| {
                    w.find("terminalWaiting")
                        .is_some_and(|n| w.flag(n, "visible"))
                },
                |w| format!("the notice; the screen says: {}", screen_texts(w)),
            )
        },
    );

    steps.step("the user is offered to reconnect it", |world, _, _| {
        let shown = world
            .find("terminalReconnect")
            .is_some_and(|b| world.flag(b, "visible"));
        expect!(
            shown,
            "no way to reconnect; the screen says: {}",
            screen_texts(world)
        );
        Ok(())
    });

    steps.step(
        "the terminal session is (running a task|waiting for input|starting|finished|failed to start|not started yet)",
        |world, c, _| {
            let status = match c[0].as_str() {
                "not started yet" => return Ok(()),
                "starting" => "starting",
                "finished" => "exited",
                "failed to start" => "error",
                _ => "running",
            };
            add_terminal(world, "term-1", status, c[0] == "running a task");
            known(world, &["term-1"])
        },
    );

    steps.step(&format!("the terminal is labelled {Q}"), |world, c, _| {
        let wanted = c[0].clone();
        world.wait_until(
            move |w| {
                w.find("threadTerminal")
                    .is_some_and(|e| w.text_of(e, "label").ends_with(&wanted))
            },
            |w| {
                format!(
                    "the label {}; the terminal's state is {}",
                    c[0],
                    show(&w.state("mobileTerminal"))
                )
            },
        )
    });

    steps.step("the thread has no workspace folder", |world, _, _| {
        let mut row = world
            .mc
            .projects
            .get("shop")
            .cloned()
            .unwrap_or_else(|| json!({}));
        row["workspaceRoot"] = json!("");
        world.mc.projects.insert("shop".into(), row.clone());
        world.mc.send_row_of("shop", &row, "project");
        world.sync()
    });

    steps.step("the thread offers no terminal", |world, _, _| {
        world.wait_until(
            |w| {
                w.find("threadTerminal")
                    .is_none_or(|e| !w.flag(e, "visible"))
            },
            |w| format!("no terminal to open; the screen says: {}", screen_texts(w)),
        )
    });

    steps.step(
        "a thread with a running terminal on a paired environment",
        |world, _, _| {
            have(world, &["term-1"])?;
            print_to(world, "term-1", "recent output\r\n");
            Ok(())
        },
    );

    steps.step(
        "the phone shows the same terminal and its recent output",
        |world, _, _| {
            wait_shown(world, "term-1")?;
            wait_for_output(world, "recent output")
        },
    );

    steps.step(
        &format!("{Q} was deleted on another device"),
        |world, c, _| {
            ensure_thread(world)?;
            let id = have_thread(world, &c[0]);
            world.mc.threads.remove(&id);
            world.mc.send_snapshot();
            world.sync()
        },
    );

    steps.step("the user opens its terminal", |world, _, _| {
        world.dispatch("terminal.toggle", json!({}))?;
        world.sync()
    });

    // Reconnecting.

    steps.step("the phone shows a running terminal", |world, _, _| {
        have(world, &["term-1"])?;
        open_on(world, "term-1")?;
        print_to(world, "term-1", "before the drop\r\n");
        wait_for_output(world, "before the drop")
    });

    steps.step(
        "the phone loses its connection and reconnects",
        |world, _, _| {
            world.client().set_retry_delays(vec![
                std::time::Duration::from_millis(20),
                std::time::Duration::from_millis(20),
            ]);
            let before = world.mc.connections.len();
            world.mc.drop_connection();
            world.wait_until(
                move |w| {
                    w.mc.connections.len() > before
                        && text(at(&w.state("connection"), "phase")) == "connected"
                },
                |w| {
                    format!(
                        "the phone to connect again; it is {}",
                        show(&w.state("connection"))
                    )
                },
            )?;
            world.sync()
        },
    );

    steps.step(
        "the terminal shows its history and continues streaming",
        |world, _, _| {
            world.wait_until(
                |w| showing(w, "term-1") && !w.mc.subscribers("terminal").is_empty(),
                |w| format!("the terminal attached again; {}", describe_screen(w)),
            )?;
            world.sync()?;
            wait_for_output(world, "before the drop")?;
            print_to(world, "term-1", "after the drop\r\n");
            wait_for_output(world, "after the drop")
        },
    );
}

fn register_several(steps: &mut Steps) {
    steps.step(&format!("the terminal {Q} is open"), |world, c, _| {
        have(world, &[&c[0]])?;
        open_on(world, &c[0])
    });

    steps.surface_step("the user opens a new terminal", |world, _, _| {
        open_menu(world)?;
        choose(world, "new")
    });

    steps.step("both terminals are listed", |world, _, _| {
        wait_shown(world, "term-2")?;
        open_menu(world)?;
        let rows = menu_rows(world);
        expect!(
            rows.iter().any(|r| r == "terminal:term-1")
                && rows.iter().any(|r| r == "terminal:term-2"),
            "the menu has {}",
            rows.join(", ")
        );
        Ok(())
    });

    steps.step(&format!("{Q} and {Q} are open"), |world, c, _| {
        have(world, &[&c[0], &c[1]])?;
        open_on(world, &c[1])
    });

    // A terminal's own name (term-1), not a thread's.
    steps.surface_step("the user switches to \"(term-[^\"]*)\"", |world, c, _| {
        open_menu(world)?;
        choose(world, &format!("terminal:{}", c[0]))
    });

    steps.step(
        &format!("{Q} and {Q} are open and the user is in {Q}"),
        |world, c, _| {
            have(world, &[&c[0], &c[1]])?;
            open_on(world, &c[2])
        },
    );

    steps.step(&format!("the shell in {Q} exits"), |world, c, _| {
        end_shell(world, &c[0]);
        world.sync()
    });

    steps.step(&format!("only {Q} is open"), |world, c, _| {
        have(world, &[&c[0]])?;
        open_on(world, &c[0])
    });

    steps.surface_step("the thread is shown", |world, _, _| {
        world.wait_until(
            |w| !drawer_open(w) && w.find("terminalScreen").is_none(),
            |w| format!("the thread; {}", describe_screen(w)),
        )?;
        let shown = world
            .find("threadTerminal")
            .is_some_and(|e| world.flag(e, "visible"));
        expect!(
            shown,
            "the thread's screen is not up: {}",
            screen_texts(world)
        );
        Ok(())
    });

    steps.step("the user has the thread's files open", |world, _, _| {
        ensure_thread(world)?;
        open_panel(world, "files")?;
        world.wait_until(
            |w| w.find("filesPanel").is_some(),
            |w| format!("the files; the screen says: {}", screen_texts(w)),
        )
    });

    steps.step("the user steps back from the terminal", |world, _, _| {
        world.back()?;
        world.sync()
    });

    steps.step("the thread's files are shown", |world, _, _| {
        world.wait_until(
            |w| {
                !drawer_open(w)
                    && w.find("terminalScreen").is_none()
                    && w.find("filesPanel").is_some()
            },
            |w| format!("the files; {}", describe_screen(w)),
        )
    });

    steps.step(
        &format!("the user is in {Q} and has opened another screen over it"),
        |world, c, _| {
            have(world, &[&c[0]])?;
            open_on(world, &c[0])?;
            seen(world).live_before = live_terminals(world)
                .into_iter()
                .filter(|id| *id != c[0])
                .collect();
            world.with::<Navigation, _>(|n, engine| {
                n.open(engine, Route::Settings(String::new()))
            })?;
            world.wait_until(
                |w| w.find("terminalScreen").is_none(),
                |w| {
                    format!(
                        "the other screen to cover the terminal; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )
        },
    );

    steps.step(
        &format!("{Q} starts again before the user returns"),
        |world, c, _| {
            add_terminal(world, &c[0], "running", false);
            world.sync()
        },
    );

    steps.step("the user returns to the terminal", |world, _, _| {
        world.back()?;
        world.sync()
    });

    steps.step(
        "the terminal is left for the previous live session or the thread",
        |world, _, _| {
            let live = seen(world).live_before.clone();
            world.wait_until(
                move |w| {
                    !drawer_open(w)
                        || (live.contains(&active_terminal(w))
                            && w.find("terminalScreen")
                                .is_some_and(|s| w.flag(s, "visible")))
                },
                |w| {
                    format!(
                        "the terminal to be left for {:?} or the thread; {} is on; {}",
                        w.peek_part::<Seen>()
                            .map(|s| s.live_before.clone())
                            .unwrap_or_default(),
                        active_terminal(w),
                        describe_screen(w)
                    )
                },
            )
        },
    );

    steps.step("the ended shell is not shown", |world, _, _| {
        expect!(
            world.find("terminalScreen").is_none(),
            "the terminal's screen is up: {}",
            screen_texts(world)
        );
        Ok(())
    });

    steps.step(
        &format!("{Q}, {Q} and {Q} are running and the user is in {Q}"),
        |world, c, _| {
            have(world, &[&c[0], &c[1], &c[2]])?;
            open_on(world, &c[3])
        },
    );

    steps.step(
        &format!("{Q} and {Q} are running and the user is in {Q}"),
        |world, c, _| {
            have(world, &[&c[0], &c[1]])?;
            open_on(world, &c[2])
        },
    );

    steps.step(
        &format!("{Q} ended while no terminal screen of the phone had it open"),
        |world, c, _| {
            add_terminal(world, &c[0], "exited", false);
            known(world, &[&c[0]])
        },
    );

    steps.step(&format!("{Q} starts a new shell"), |world, c, _| {
        let id = c[0].clone();
        world.wait_until(
            move |w| {
                calls_named(w, "terminal.open")
                    .iter()
                    .any(|o| o["terminalId"] == id.as_str())
                    && showing(w, &id)
            },
            |w| {
                format!(
                    "{} to start; the MC got {}; {}",
                    c[0],
                    describe_terminal_calls(w),
                    describe_screen(w)
                )
            },
        )
    });

    steps.step("a thread with two terminals", |world, _, _| {
        have(world, &["term-1", "term-2"])?;
        print_to(world, "term-1", "the first's output\r\n");
        print_to(world, "term-2", "the second's output\r\n");
        world.sync()
    });

    steps.step(
        "the user picks the second terminal on the phone",
        |world, _, _| {
            open_terminal(world)?;
            open_menu(world)?;
            choose(world, "terminal:term-2")
        },
    );

    steps.step(
        "the phone shows the second terminal's output",
        |world, _, _| {
            wait_shown(world, "term-2")?;
            wait_for_output(world, "the second's output")
        },
    );
}

fn register_keys(steps: &mut Steps) {
    steps.step("the phone shows a thread's terminal", |world, _, _| {
        ensure_shown(world)?;
        let active = active_terminal(world);
        wait_shown(world, &active)
    });

    steps.surface_step(
        &format!("the user types {Q} and sends it"),
        |world, c, _| {
            world.type_text(&c[0])?;
            press(world, KeyEvent::press(key::RETURN).with_text("\r"))
        },
    );

    steps.step(
        &format!("the shell runs {Q} and the phone shows its output"),
        |world, c, _| {
            wait_written(world, &format!("{}\r", c[0]))?;
            let active = active_terminal(world);
            print_to(world, &active, "On branch main\r\n");
            wait_for_output(world, "On branch main")
        },
    );

    steps.step("the user is typing in the terminal", |world, _, _| {
        ensure_shown(world)?;
        world.set_clipboard("from the clipboard");
        Ok(())
    });

    steps.step(
        &format!("the user presses {Q} on the accessory row"),
        |world, c, _| {
            ensure_shown(world)?;
            let writes = terminal_writes(world, &active_terminal(world)).len();
            seen(world).writes = writes;
            press_row_key(world, &c[0])
        },
    );

    steps.step(
        "the terminal receives (Escape|Tab|back-tab|the Up arrow(?: with Control| with Meta)?|the Left arrow(?: with Meta)?|a tilde|a pipe|Control-C|a Control-C|Control-Z|the delete key|Return)",
        |world, c, _| wait_written(world, encoded(&c[0])),
    );

    steps.step(
        &format!("the terminal receives {Q} with Meta"),
        |world, c, _| wait_written(world, &format!("\x1b{}", c[0])),
    );

    steps.step("the terminal receives a Control chord", |world, _, _| {
        world.wait_until(
            |w| held_modifier(w) == "ctrl",
            |w| {
                format!(
                    "ctrl to wait for a key; {}",
                    show(&w.state("mobileTerminal"))
                )
            },
        )?;
        world.type_text("c")?;
        wait_written(world, "\x03")
    });

    steps.step("the terminal receives an Alt chord", |world, _, _| {
        world.wait_until(
            |w| held_modifier(w) == "alt",
            |w| {
                format!(
                    "alt to wait for a key; {}",
                    show(&w.state("mobileTerminal"))
                )
            },
        )?;
        world.type_text("x")?;
        wait_written(world, "\x1bx")
    });

    steps.step(
        "the terminal receives the clipboard contents",
        |world, _, _| wait_written(world, "from the clipboard"),
    );

    steps.step(
        "the phone's clipboard is pasted into the terminal",
        |world, _, _| wait_written(world, "from the clipboard"),
    );

    steps.step(
        "the terminal is shown and the keyboard is hidden",
        |world, _, _| {
            ensure_shown(world)?;
            press_row_key(world, "hide")?;
            world.wait_until(
                |w| {
                    w.find("terminalShowKeyboard")
                        .is_some_and(|s| w.flag(s, "visible"))
                },
                |w| format!("the keyboard to go; the screen says: {}", screen_texts(w)),
            )
        },
    );

    steps.step("the user touches the terminal", |world, _, _| {
        tap(world, "terminalFingers")
    });

    // Offscreen there is no keyboard to rise: the screen wants it and the
    // terminal has the focus.
    steps.step("the keyboard is shown", |world, _, _| {
        world.wait_until(
            |w| {
                w.find("terminalKeyRow")
                    .is_some_and(|r| w.flag(r, "visible"))
                    && terminal_item(w).is_some_and(|t| w.flag(t, "activeFocus"))
            },
            |w| {
                format!(
                    "the screen to want the keyboard, with the focus in the terminal; {}",
                    describe_screen(w)
                )
            },
        )
    });

    steps.step(
        "the keyboard and the accessory row are showing",
        |world, _, _| {
            ensure_shown(world)?;
            let shown = world
                .find("terminalKeyRow")
                .is_some_and(|r| world.flag(r, "visible"));
            expect!(
                shown,
                "no row of keys; the screen says: {}",
                screen_texts(world)
            );
            Ok(())
        },
    );

    steps.step("the user hides the keyboard", |world, _, _| {
        press_row_key(world, "hide")
    });

    steps.step("the accessory row is hidden too", |world, _, _| {
        world.wait_until(
            |w| {
                w.find("terminalKeyRow")
                    .is_none_or(|r| !w.flag(r, "visible"))
            },
            |w| format!("the row to go; the screen says: {}", screen_texts(w)),
        )
    });

    steps.step(
        "the terminal offers a way to show the keyboard again",
        |world, _, _| {
            expect!(
                world.find("terminalShowKeyboard").is_some(),
                "no way back to the keyboard"
            );
            Ok(())
        },
    );

    steps.step("the user shows the keyboard", |world, _, _| {
        world.touch("terminalShowKeyboard")
    });

    steps.step(
        "the keyboard and the accessory row are back",
        |world, _, _| {
            world.wait_until(
                |w| {
                    w.find("terminalKeyRow")
                        .is_some_and(|r| w.flag(r, "visible"))
                        && terminal_item(w).is_some_and(|t| w.flag(t, "activeFocus"))
                },
                |w| format!("the row and the focus to come back; {}", describe_screen(w)),
            )
        },
    );

    // Modifiers.

    steps.step(
        "the thread's environment runs on (macOS|Linux|Windows)",
        |world, c, _| {
            let os = if c[0] == "macOS" {
                "darwin".to_owned()
            } else {
                c[0].to_lowercase()
            };
            let mut platform = serde_json::Map::new();
            platform.insert("os".into(), json!(os));
            world.mc.platform = platform;
            world.mc.announce_environment();
            world.sync()
        },
    );

    steps.step("the user opens the accessory row", |world, _, _| {
        ensure_shown(world).map(|_| ())
    });

    steps.step(
        "it offers the modifier keys (\\w+) and (\\w+)",
        |world, c, _| {
            let (a, b) = (c[0].clone(), c[1].clone());
            world.wait_until(
                move |w| {
                    at(&w.state("mobileTerminal"), "modifiers") == &json!([a, b])
                        && w.find(&format!("terminalKey:{a}")).is_some()
                        && w.find(&format!("terminalKey:{b}")).is_some()
                },
                |w| {
                    format!(
                        "{} and {}; the terminal's state is {}",
                        c[0],
                        c[1],
                        show(&w.state("mobileTerminal"))
                    )
                },
            )
        },
    );

    steps.step(
        &format!("the user has pressed {Q} on the accessory row"),
        |world, c, _| {
            ensure_shown(world)?;
            press_row_key(world, &c[0])?;
            let wanted = c[0].clone();
            world.wait_until(
                move |w| held_modifier(w) == wanted,
                |w| {
                    format!(
                        "{} to wait for a key; {}",
                        c[0],
                        show(&w.state("mobileTerminal"))
                    )
                },
            )?;
            world.set_clipboard("from the clipboard");
            Ok(())
        },
    );

    steps.step(
        &format!("{Q} is no longer waiting for a key"),
        |world, c, _| {
            let wanted = c[0].clone();
            world.wait_until(
                move |w| held_modifier(w) != wanted,
                |w| format!("{} to let go; {}", c[0], show(&w.state("mobileTerminal"))),
            )
        },
    );

    steps.surface_step(&format!("the user presses {Q} again"), |world, c, _| {
        press_row_key(world, &c[0])
    });

    steps.step(&format!("typing {Q} sends a plain {Q}"), |world, c, _| {
        let from = terminal_writes(world, &active_terminal(world)).len();
        world.type_text(&c[0])?;
        wait_written_since(world, from, &c[1])
    });

    // Into whatever has the keyboard: the terminal, or the palette's field.
    steps.surface_step(&format!("the user types {Q}"), |world, c, _| {
        world.type_text(&c[0])
    });

    steps.step("the user clears the terminal", |world, _, _| {
        ensure_shown(world)?;
        seen(world).cleared = active_terminal(world);
        press_row_key(world, "clear")
    });

    steps.step("the terminal shows earlier output", |world, _, _| {
        print_lines(world, 3)
    });

    // The same terminal, still shown, reads as empty: a closed one reads as
    // "" too, so the screen and the read are checked as well.
    steps.step("the terminal screen is empty", |world, _, _| {
        let cleared = seen(world).cleared.clone();
        let read = |w: &World| {
            let terminal = terminal_item(w)?;
            let value = w.engine().invoke_by_name(terminal, "text", &[]).ok()?;
            Some(w.engine().to_js_string(&value).to_string())
        };
        world.wait_until(
            move |w| {
                drawer_open(w)
                    && active_terminal(w) == cleared
                    && w.find("terminalScreen")
                        .is_some_and(|s| w.flag(s, "visible"))
                    && read(w).is_some_and(|text| text.trim().is_empty())
            },
            move |w| {
                format!(
                    "{} shown and empty; it shows {:?} on {}; {}",
                    w.peek_part::<Seen>()
                        .map(|s| s.cleared.clone())
                        .unwrap_or_default(),
                    read(w),
                    active_terminal(w),
                    describe_screen(w)
                )
            },
        )
    });

    // A hardware keyboard, in the layout a tablet has room for.
    steps.surface_step(
        &format!("the user presses {Q} in the terminal"),
        |world, c, _| {
            // Opened the way the user does, from the phone's bar or the
            // tablet's strip; the terminal must take the keyboard on its own.
            ensure_thread(world)?;
            if !drawer_open(world) {
                let toggle = if world.find("threadTerminal").is_some() {
                    "threadTerminal"
                } else {
                    "terminalToggle"
                };
                world.touch(toggle)?;
            }
            world.wait_until(
                |w| {
                    terminal_item(w).is_some_and(|t| w.flag(t, "activeFocus"))
                        && !active_terminal(w).is_empty()
                },
                |w| {
                    format!(
                        "the terminal to take the keyboard; {}; {}",
                        terminal_chain(w),
                        describe_screen(w)
                    )
                },
            )?;
            world.sync()?;
            let event = match c[0].as_str() {
                "Escape" => KeyEvent::press(key::ESCAPE),
                "Up" => KeyEvent::press(key::UP),
                "Left" => KeyEvent::press(key::LEFT),
                "Tab" => KeyEvent::press(key::TAB).with_text("\t"),
                "Shift-Tab" => KeyEvent::press(key::BACKTAB).with_modifiers(Modifiers::SHIFT),
                "Ctrl-C" => KeyEvent::press('C' as i32)
                    .with_modifiers(Modifiers::CONTROL)
                    .with_text("\x03"),
                "Ctrl-Z" => KeyEvent::press('Z' as i32)
                    .with_modifiers(Modifiers::CONTROL)
                    .with_text("\x1a"),
                "Backspace" => KeyEvent::press(key::BACKSPACE).with_text("\x08"),
                "Enter" => KeyEvent::press(key::RETURN).with_text("\r"),
                other => fail!("no key {other}"),
            };
            press(world, event)
        },
    );
}

fn register_paste(steps: &mut Steps) {
    steps.step(
        "the phone's clipboard holds two lines of text",
        |world, _, _| {
            world.set_clipboard("first\nsecond");
            Ok(())
        },
    );

    steps.step(
        "the terminal receives the two lines separated by Enter",
        |world, _, _| wait_written(world, "first\rsecond"),
    );

    steps.step("the paste is not wrapped in any markers", |world, _, _| {
        let got = joined_writes(world);
        expect!(got == "first\rsecond", "the terminal got {got:?}");
        Ok(())
    });

    steps.step(
        "the phone's clipboard holds text with tabs and with a hidden control character",
        |world, _, _| {
            world.set_clipboard("a\tb\x01c");
            Ok(())
        },
    );

    steps.step(
        "the terminal receives the tabs as they were",
        |world, _, _| wait_written(world, "a\tb c"),
    );

    steps.step(
        "each hidden control character reaches the terminal as a space",
        |world, _, _| {
            let got = joined_writes(world);
            expect!(
                !got.contains('\x01'),
                "the control character reached it: {got:?}"
            );
            Ok(())
        },
    );

    steps.step(
        "the phone's clipboard holds more than 65,000 characters",
        |world, _, _| {
            // An emoji straddles the 65,536-unit limit, so the first cut must
            // move off it; more of them after.
            let pasted = format!(
                "{}\u{1F600}{}",
                "x".repeat(65_535),
                "abc\u{1F600}".repeat(200)
            );
            world.set_clipboard(&pasted);
            seen(world).clipboard = pasted;
            Ok(())
        },
    );

    steps.step(
        "the terminal receives all of it in several writes",
        |world, _, _| {
            let pasted = seen(world).clipboard.clone();
            let wanted = pasted.clone();
            world.wait_until(
                move |w| joined_writes(w) == wanted,
                |w| {
                    format!(
                        "all of the paste; {} of {} bytes came",
                        joined_writes(w).len(),
                        pasted.len()
                    )
                },
            )?;
            let writes = terminal_writes(world, &active_terminal(world));
            expect!(writes.len() > 1, "it came in one write");
            for write in &writes {
                let units = write.encode_utf16().count();
                expect!(
                    units <= 65_536,
                    "a write of {units} UTF-16 units is over the limit"
                );
            }
            Ok(())
        },
    );

    // A write is a string: a cut through an emoji would have no place in one,
    // and the whole arriving in order (the step before) leaves none cut.
    steps.step(
        "no emoji or other character is cut in two",
        |world, _, _| {
            for write in terminal_writes(world, &active_terminal(world)) {
                expect!(
                    !write.contains('\u{FFFD}'),
                    "a write carries a broken character: {write:?}"
                );
            }
            Ok(())
        },
    );

    steps.step("the phone's clipboard holds a long text", |world, _, _| {
        let pasted = format!("{}!", "x".repeat(40000));
        world.set_clipboard(&pasted);
        seen(world).clipboard = pasted;
        Ok(())
    });

    steps.step(
        &format!("the user presses {Q} twice in a row"),
        |world, c, _| {
            ensure_shown(world)?;
            press_row_key(world, &c[0])?;
            press_row_key(world, &c[0])
        },
    );

    steps.step(
        "the terminal receives the first paste in full before the second begins",
        |world, _, _| {
            let pasted = seen(world).clipboard.clone();
            let wanted = pasted.repeat(2);
            world.wait_until(
                move |w| joined_writes(w) == wanted,
                |w| {
                    format!(
                        "both pastes in order; {} bytes came",
                        joined_writes(w).len()
                    )
                },
            )
        },
    );

    steps.step("the phone cannot read its clipboard", |world, _, _| {
        world.set_clipboard("");
        world.set_clipboard_fails(true);
        ensure_shown(world).map(|_| ())
    });

    steps.step("nothing is typed into the terminal", |world, _, _| {
        world.sync()?;
        let got = joined_writes(world);
        expect!(got.is_empty(), "the terminal got {got:?}");
        Ok(())
    });

    steps.step("the terminal stays usable", |world, _, _| {
        world.type_text("x")?;
        wait_written(world, "x")
    });

    steps.step("the terminal's shell has ended", |world, _, _| {
        have(world, &["term-1", "term-2"])?;
        open_on(world, "term-1")?;
        seen(world).typed_at = "term-1".into();
        end_shell(world, "term-1");
        world.wait_until(
            |w| active_terminal(w) == "term-2",
            |w| format!("the screen to move on; {}", describe_screen(w)),
        )
    });

    // What a key on the row sends is what the terminal's input is: a key
    // still in flight when the shell ended must not reach a session.
    steps.step(
        "the user presses a key on the accessory row",
        |world, _, _| {
            end_shell(world, "term-2");
            world.wait_until(
                |w| !drawer_open(w),
                |w| format!("the screen to shut; {}", describe_screen(w)),
            )?;
            world.dispatch("mobileTerminal.input", json!({"data": "x"}))?;
            world.sync()
        },
    );

    steps.step("nothing is sent to the terminal", |world, _, _| {
        expect!(
            calls_named(world, "terminal.write").is_empty(),
            "the MC got {}",
            describe_terminal_calls(world)
        );
        Ok(())
    });

    // Text size.

    steps.step(
        "the terminal text size is ([\\d.]+) points",
        |world, c, _| {
            ensure_shown(world)?;
            let points: f64 = c[0]
                .parse()
                .map_err(|_| Failure(format!("not a size: {}", c[0])))?;
            let now = at(&world.state("mobileTerminal"), "textSize")
                .as_f64()
                .unwrap_or_default();
            if seen(world).writes == 0 && now != points && !seen(world).typed_at.starts_with("size")
            {
                world.dispatch("mobileTerminal.textSize", json!({"points": points}))?;
                seen(world).typed_at = "size".into();
                return world.sync();
            }
            seen(world).typed_at = "size".into();
            world.wait_until(
                move |w| {
                    at(&w.state("mobileTerminal"), "textSize")
                        .as_f64()
                        .is_some_and(|size| (size - points).abs() < 1e-9)
                },
                |w| {
                    format!(
                        "{} points; the terminal's state is {}",
                        c[0],
                        show(&w.state("mobileTerminal"))
                    )
                },
            )
        },
    );

    steps.step(
        "the user (increases|decreases) the text size",
        |world, c, _| {
            open_menu(world)?;
            let id = if c[0] == "increases" {
                "larger"
            } else {
                "smaller"
            };
            if menu_row(world, id)?["enabled"] != json!(false) {
                return choose(world, id);
            }
            let request = at(&world.state("menu"), "requestId").clone();
            world.dispatch("menu.select", json!({"requestId": request, "id": null}))?;
            world.wait_until(
                |w| w.state("menu").is_null(),
                |w| format!("the menu to close; it is {}", show(&w.state("menu"))),
            )?;
            world.sync()
        },
    );
}

fn register_fingers(steps: &mut Steps) {
    steps.surface_step(
        "the terminal has more output than fits on screen",
        |world, _, _| {
            fill(world, 200)?;
            press_row_key(world, "hide")?;
            world.sync()
        },
    );

    steps.step(
        "the user drags a finger down the terminal",
        |world, _, _| {
            let terminal = terminal_item(world).ok_or_else(|| Failure("no terminal".into()))?;
            let before = number(world, terminal, "scrollOffset");
            let cell = number(world, terminal, "cellHeight").ceil();
            let fingers = world.item("terminalFingers")?;
            // A pixel more than five rows: the Terminal adds up rows as
            // fractions, and exactly five may come to just under it.
            swipe(world, fingers, cell * 5.0 + 1.0, |w| {
                let _ = w.wait_until(
                    move |w| {
                        terminal_item(w)
                            .is_some_and(|t| before - number(w, t, "scrollOffset") >= 5.0)
                    },
                    |_| "five rows scrolled".into(),
                );
                let now = terminal_item(w)
                    .map(|t| number(w, t, "scrollOffset"))
                    .unwrap_or(before);
                seen(w).scroll = before - now;
                Ok(())
            })
        },
    );

    steps.step("older output is shown", |world, _, _| {
        let terminal = terminal_item(world).ok_or_else(|| Failure("no terminal".into()))?;
        expect!(
            !world.flag(terminal, "atBottom"),
            "the terminal is still at its newest output"
        );
        Ok(())
    });

    steps.step(
        "the terminal scrolls one row for each row's height the finger moved",
        |world, _, _| {
            let scrolled = seen(world).scroll;
            expect!(
                scrolled.round() == 5.0,
                "five rows' height scrolled {scrolled} rows"
            );
            Ok(())
        },
    );

    steps.step("the user flicks the terminal", |world, _, _| {
        let terminal = terminal_item(world).ok_or_else(|| Failure("no terminal".into()))?;
        let cell = number(world, terminal, "cellHeight").ceil();
        let fingers = world.item("terminalFingers")?;
        swipe(world, fingers, cell * 4.0, |_| Ok(()))?;
        let lifted = number(world, terminal, "scrollOffset");
        seen(world).scroll = lifted;
        Ok(())
    });

    steps.step(
        "the terminal keeps scrolling for a moment",
        |world, _, _| {
            let lifted = seen(world).scroll;
            world.wait_until(
                move |w| terminal_item(w).is_some_and(|t| number(w, t, "scrollOffset") != lifted),
                |_| "the output to carry on after the finger lifted".into(),
            )?;
            let fingers = world.item("terminalFingers")?;
            expect!(world.flag(fingers, "flicking"), "the flick ended at once");
            Ok(())
        },
    );

    steps.step(
        "the user touches the terminal while it is scrolling",
        |world, _, _| tap(world, "terminalFingers"),
    );

    steps.step("it stops", |world, _, _| {
        let fingers = world.item("terminalFingers")?;
        expect!(!world.flag(fingers, "flicking"), "the output still scrolls");
        Ok(())
    });

    steps.surface_step("the terminal is shown", |world, _, _| {
        ensure_shown(world).map(|_| ())
    });

    steps.step(
        "the phone is turned or the keyboard opens",
        |world, _, _| {
            world.wait_until(
                |w| !calls_named(w, "terminal.resize").is_empty(),
                |w| {
                    format!(
                        "the shell to hear the first size: {}",
                        describe_terminal_calls(w)
                    )
                },
            )?;
            let terminal = terminal_item(world).ok_or_else(|| Failure("no terminal".into()))?;
            let size = (
                number(world, terminal, "columns") as i64,
                number(world, terminal, "rows") as i64,
            );
            let calls = calls_named(world, "terminal.resize").len();
            let seen = seen(world);
            seen.size = size;
            seen.calls = calls;
            world.resize(crate::phone::PHONE.1, crate::phone::PHONE.0)?;
            world.sync()?;
            expect!(
                terminal_item(world) == Some(terminal),
                "turning the phone built the terminal anew"
            );
            Ok(())
        },
    );

    steps.step(
        "the shell is told how many columns and rows now fit",
        |world, _, _| {
            world.wait_until(
                |w| {
                    let resizes = calls_named(w, "terminal.resize");
                    let told = w.peek_part::<Seen>().map(|s| s.calls).unwrap_or(0);
                    terminal_item(w).is_some_and(|t| {
                        resizes.len() > told
                            && resizes.last().is_some_and(|last| {
                                last["cols"].as_f64() == Some(number(w, t, "columns"))
                                    && last["rows"].as_f64() == Some(number(w, t, "rows"))
                            })
                    })
                },
                |w| {
                    format!(
                        "the shell to hear the new size: {}; {}",
                        describe_terminal_calls(w),
                        describe_screen(w)
                    )
                },
            )
        },
    );

    steps.step(
        "the shell is not told again while the size is unchanged",
        |world, _, _| {
            let told = calls_named(world, "terminal.resize").len();
            world.resize(crate::phone::PHONE.1, crate::phone::PHONE.0)?;
            world.sync()?;
            let now = calls_named(world, "terminal.resize").len();
            expect!(
                now == told,
                "the shell was told again: {}",
                describe_terminal_calls(world)
            );
            Ok(())
        },
    );
}

fn register_menu(steps: &mut Steps) {
    steps.step(
        "the user opens the terminal menu(?: of the thread)?",
        |world, _, _| open_menu(world),
    );

    steps.step(&format!("{Q} has the script {Q}"), |world, c, _| {
        add_script(world, &c[1], false)
    });

    steps.step(
        &format!("{Q} has the scripts {Q} and {Q}"),
        |world, c, _| {
            add_script(world, &c[1], false)?;
            add_script(world, &c[2], false)
        },
    );

    steps.step(&format!("{Q} has no saved scripts"), |_, _, _| Ok(()));

    steps.step(
        &format!("{Q} has the script {Q} that runs when a worktree is created"),
        |world, c, _| add_script(world, &c[1], true),
    );

    steps.step(
        "the thread has a terminal that is running and one that has ended",
        |world, _, _| {
            ensure_thread(world)?;
            add_terminal(world, "term-1", "running", false);
            add_terminal(world, "term-2", "exited", false);
            known(world, &["term-1", "term-2"])
        },
    );

    steps.step(
        &format!("{Q} and {Q} are listed with the commands they run"),
        |world, c, _| {
            for name in [&c[0], &c[1]] {
                let row = menu_row(world, &format!("script:{name}"))?;
                expect!(
                    text(&row["subtitle"]) == format!("bun run {name}"),
                    "{name} is listed as {row}"
                );
                wait_shows(world, &format!("bun run {name}"))?;
            }
            Ok(())
        },
    );

    steps.step(
        "the running terminal is listed with its state and the folder it is in",
        |world, _, _| {
            let row = menu_row(world, "terminal:term-1")?;
            expect!(
                text(&row["subtitle"]) == "Ready · shop",
                "it is listed as {row}"
            );
            Ok(())
        },
    );

    steps.step(
        "the user is(?: still)? offered to open a new terminal",
        |world, _, _| {
            let rows = menu_rows(world);
            expect!(
                rows.iter().any(|r| r == "new"),
                "the menu has {}",
                rows.join(", ")
            );
            Ok(())
        },
    );

    steps.step(
        "the menu says the project has no saved scripts yet",
        |world, _, _| wait_shows(world, "This project has no saved scripts yet"),
    );

    steps.step("no script can be chosen", |world, _, _| {
        for id in menu_rows(world) {
            expect!(!id.starts_with("script:"), "the menu offers {id}");
        }
        let notice = menu_row(world, "no-scripts")?;
        expect!(
            notice["enabled"] == json!(false),
            "the notice can be chosen: {notice}"
        );
        Ok(())
    });

    steps.step(
        &format!("the thread has {Q} running and {Q} ended"),
        |world, c, _| {
            ensure_thread(world)?;
            add_terminal(world, &c[0], "running", false);
            add_terminal(world, &c[1], "exited", false);
            known(world, &[&c[0], &c[1]])
        },
    );

    steps.step(&format!("the user is in {Q}"), |world, c, _| {
        // The lifecycle scenarios name a thread, the terminal's a terminal.
        if world.part::<super::Scenario>().file == "mobile/offline-and-lifecycle.feature" {
            return super::offline::be_in(world, &c[0]);
        }
        open_on(world, &c[0])
    });

    steps.surface_step(&format!("only {Q} is listed"), |world, c, _| {
        if world.part::<Scenario>().file == "mobile/new-task.feature" {
            return super::new_task::only_project_listed(world, &c[0]);
        }
        let listed: Vec<String> = menu_rows(world)
            .into_iter()
            .filter(|r| r.starts_with("terminal:"))
            .collect();
        expect!(
            listed == vec![format!("terminal:{}", c[0])],
            "the menu lists {}",
            listed.join(", ")
        );
        Ok(())
    });

    steps.step(
        &format!("the user is in {Q} and its shell has ended"),
        |world, c, _| {
            have(world, &[&c[0]])?;
            open_on(world, &c[0])?;
            end_shell(world, &c[0]);
            world.wait_until(
                |w| !drawer_open(w),
                |w| format!("the thread again; {}", describe_screen(w)),
            )
        },
    );

    steps.step(&format!("{Q} is listed with its state"), |world, c, _| {
        let row = menu_row(world, &format!("terminal:{}", c[0]))?;
        expect!(
            text(&row["subtitle"]).starts_with("Exited · "),
            "it is listed as {row}"
        );
        Ok(())
    });

    steps.step(
        &format!("the thread has {Q}, {Q} and {Q} running"),
        |world, c, _| have(world, &[&c[0], &c[1], &c[2]]),
    );

    steps.step(
        &format!("they are listed as {Q}, {Q} and {Q}"),
        |world, c, _| {
            let listed: Vec<String> = menu_rows(world)
                .into_iter()
                .filter(|r| r.starts_with("terminal:"))
                .collect();
            let wanted: Vec<String> = c
                .iter()
                .take(3)
                .map(|id| format!("terminal:{id}"))
                .collect();
            expect!(listed == wanted, "the menu lists {}", listed.join(", "));
            Ok(())
        },
    );

    steps.step(&format!("the thread works in the folder {Q}"), |_, _, _| {
        Ok(())
    });

    steps.step(
        &format!("the offer to open a new terminal says it starts in {Q}"),
        |world, c, _| {
            let said = format!("Start another shell in {}", c[0]);
            let row = menu_row(world, "new")?;
            expect!(text(&row["subtitle"]) == said, "the menu says: {row}");
            wait_shows(world, &said)
        },
    );

    steps.step(&format!("the script is listed as {Q}"), |world, c, _| {
        wait_shows(world, &c[0])
    });

    steps.step(
        &format!("the user runs {Q} from the terminal(?: menu)?"),
        |world, c, _| {
            ensure_thread(world)?;
            let known = world
                .mc
                .projects
                .get("shop")
                .and_then(|p| p["scripts"].as_array().cloned())
                .unwrap_or_default();
            if !known.iter().any(|s| s["id"] == c[0].as_str()) {
                add_script(world, &c[0], false)?;
            }
            open_menu(world)?;
            choose(world, &format!("script:{}", c[0]))
        },
    );

    steps.step(&format!("{Q} runs in a terminal session"), |world, c, _| {
        world.wait_until(
            |w| !calls_named(w, "terminal.write").is_empty(),
            |w| format!("{} to be typed: {}", c[0], describe_terminal_calls(w)),
        )?;
        wait_written(world, &format!("bun run {}\r", c[0]))
    });

    steps.step(&format!("{Q} runs in {Q}"), |world, c, _| {
        let (script, id) = (c[0].clone(), c[1].clone());
        world.wait_until(
            move |w| {
                terminal_writes(w, &id)
                    .concat()
                    .contains(&format!("bun run {script}"))
            },
            |w| format!("{} in {}: {}", c[0], c[1], describe_terminal_calls(w)),
        )
    });

    steps.step("the thread has no shell running", |world, _, _| {
        ensure_thread(world)
    });

    steps.step("the MC is slow to close a terminal", |world, _, _| {
        world.mc.part::<HeldCloses>().holding = true;
        Ok(())
    });

    steps.step(
        "the user closes the terminal from the terminal menu",
        |world, _, _| {
            open_menu(world)?;
            choose(world, "close")?;
            world.wait_until(
                |w| {
                    w.find("confirmAccept")
                        .is_some_and(|b| w.flag(b, "visible"))
                },
                |w| {
                    format!(
                        "the question to close; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )?;
            world.touch("confirmAccept")?;
            world.wait_until(
                |w| !calls_named(w, "terminal.close").is_empty(),
                |w| format!("terminal.close: {}", describe_terminal_calls(w)),
            )
        },
    );

    steps.step(&format!("the MC closes {Q}"), |world, _, _| {
        let held = {
            let closes = world.mc.part::<HeldCloses>();
            closes.holding = false;
            std::mem::take(&mut closes.held)
        };
        for rpc in held {
            let (thread, id) = (
                text(&rpc.payload["threadId"]),
                text(&rpc.payload["terminalId"]),
            );
            crate::steps::terminal::close_terminal(&mut world.mc, &thread, &id);
            world.mc.reply(&rpc, Json::Null);
        }
        world.sync()
    });

    steps.step(&format!("{Q} is still open"), |world, c, _| {
        // Output sent after the MC's `remove` and answer: once it shows,
        // both came.
        print_to(world, &c[0], "still here");
        wait_for_output(world, "still here")?;
        let listed = listing_ids(world);
        expect!(
            listed.contains(&c[0]),
            "{} is gone; the phone lists {listed:?}",
            c[0]
        );
        let active = active_terminal(world);
        expect!(active == c[0], "the user is in {active}");
        Ok(())
    });

    steps.step(&format!("the thread has {Q} running"), |world, c, _| {
        have(world, &[&c[0]])
    });

    steps.step(&format!("{Q} is left as it was"), |world, c, _| {
        let writes = terminal_writes(world, &c[0]);
        expect!(writes.is_empty(), "{} got {}", c[0], writes.join(", "));
        Ok(())
    });

    steps.step(
        &format!("{Q} is starting in a new terminal"),
        |world, c, _| {
            ensure_thread(world)?;
            add_script(world, &c[0], false)?;
            open_menu(world)?;
            choose(world, &format!("script:{}", c[0]))
        },
    );

    steps.step(
        "the terminal attaches and its output arrives",
        |world, _, _| {
            world.wait_until(
                |w| !active_terminal(w).is_empty() && terminal_item(w).is_some(),
                |w| format!("the terminal; {}", describe_screen(w)),
            )?;
            let active = active_terminal(world);
            print_to(world, &active, "$ ");
            wait_for_output(world, "$")
        },
    );

    steps.step("the command is typed into the shell once", |world, _, _| {
        wait_written(world, "bun run test\r")?;
        let got = joined_writes(world);
        expect!(got == "bun run test\r", "the shell got {got:?}");
        Ok(())
    });

    steps.step(
        "it is not typed again when the terminal is shown again",
        |world, _, _| {
            world.dispatch("terminal.toggle", json!({}))?;
            world.wait_until(
                |w| !drawer_open(w),
                |w| format!("the terminal to be left; {}", describe_screen(w)),
            )?;
            world.touch("threadTerminal")?;
            world.wait_until(
                |w| terminal_item(w).is_some(),
                |w| format!("the terminal back; {}", describe_screen(w)),
            )?;
            world.sync()?;
            let got = joined_writes(world);
            expect!(got == "bun run test\r", "the shell got {got:?}");
            Ok(())
        },
    );
}

fn register_context(steps: &mut Steps) {
    steps.step("the terminal shows a failing test", |world, _, _| {
        print_lines(world, 3)
    });
    steps.step("the terminal shows six lines", |world, _, _| {
        print_lines(world, 6)
    });
    steps.step("the terminal shows nothing", |world, _, _| {
        ensure_shown(world).map(|_| ())
    });

    // No terminal has rows enough on a phone to fill an item: what such a
    // screen would hand over.
    steps.step(
        "the user adds the visible lines as context",
        |world, _, _| {
            if seen(world).too_many_lines {
                let lines = vec!["x".repeat(1000); 70];
                return world.dispatch("mobileTerminal.context.open", json!({"lines": lines}));
            }
            add_visible_lines(world)
        },
    );

    steps.step("the user attaches the selected output", |world, _, _| {
        world.touch("terminalContextAttach")
    });

    steps.step("the draft carries those lines", |world, _, _| {
        wait_draft_range(world, 1, 3)
    });

    steps.step(
        "the draft already carries the most context items it can",
        |world, _, _| {
            use hal_c2_shell::controllers::composer::kept;
            print_lines(world, 2)?;
            let add = |world: &mut World, line: i64| {
                world.dispatch(
                    "composer.terminalContext.add",
                    json!({"terminalId": "term-1", "terminalLabel": "term-1", "lineStart": line,
                    "lineEnd": line, "text": format!("line {line}")}),
                )
            };
            // The first and last as a brick adds them; the rest straight into the
            // kept draft: each add publishes the whole draft, which over 200 of
            // them takes minutes.
            add(world, 1)?;
            let marked = kept::read(world.engine(), |d| {
                d.drafts
                    .iter()
                    .find(|(_, draft)| draft.excerpts.iter().any(|e| e.text == "line 1"))
                    .map(|(k, _)| k.clone())
            })
            .ok_or_else(|| Failure("the first context item reached no draft".into()))?;
            kept::edit_draft(world.engine(), &marked, |draft| {
                for line in 2..200 {
                    draft.excerpts.push(kept::Excerpt {
                        id: format!("seeded-{line}"),
                        terminal_id: "term-1".into(),
                        terminal_label: "term-1".into(),
                        line_start: line,
                        line_end: line,
                        text: format!("line {line}"),
                        ..kept::Excerpt::default()
                    });
                }
            });
            add(world, 200)?;
            world.wait_until(
                |w| draft_contexts(w).len() >= 200,
                |w| format!("the draft to fill; it has {}", draft_contexts(w).len()),
            )
        },
    );

    steps.step(
        "the user is told there are too many context items",
        |world, _, _| toast_says(world, "Too many context items"),
    );

    steps.step(
        "the user is told there is no visible output to attach",
        |world, _, _| toast_says(world, "There is no visible output to attach."),
    );

    steps.step("no list of lines is shown", |world, _, _| {
        let context = context_state(world);
        let empty = context.is_null() || context.as_object().is_some_and(|o| o.is_empty());
        expect!(
            empty && world.find("terminalContextLine:0").is_none(),
            "a list of lines is up: {}",
            screen_texts(world)
        );
        Ok(())
    });

    steps.step(
        "the user taps the second line and then the fourth",
        |world, _, _| {
            world.wait_until(
                |w| w.find("terminalContextLine:3").is_some(),
                |w| format!("the lines; the screen says: {}", screen_texts(w)),
            )?;
            world.touch("terminalContextLine:1")?;
            world.wait_until(
                |w| context_state(w)["end"].as_i64() == Some(1),
                |w| format!("the second line alone; the context is {}", context_state(w)),
            )?;
            world.touch("terminalContextLine:3")?;
            world.wait_until(
                |w| context_state(w)["end"].as_i64() == Some(3),
                |w| format!("lines two to four; the context is {}", context_state(w)),
            )
        },
    );

    steps.step("the draft carries lines 2 to 4", |world, _, _| {
        wait_draft_range(world, 2, 4)
    });

    steps.step(
        "the excerpt names the terminal and those lines",
        |world, _, _| {
            let excerpt = draft_contexts(world).last().cloned().unwrap_or_default();
            let active = active_terminal(world);
            let id = if active.is_empty() {
                "term-1".to_owned()
            } else {
                active
            };
            // The terminal as its tab names it, or by its id while it has no label.
            let shown = world
                .with::<Terminals, _>(|t, _| t.tabs())
                .unwrap_or_default()
                .into_iter()
                .find(|tab| tab.terminal_id == id)
                .map(|tab| tab.label)
                .filter(|label| !label.is_empty())
                .unwrap_or(id);
            let label = text(&excerpt["label"]);
            expect!(
                label.starts_with(&shown)
                    && excerpt["lineStart"].as_i64() == Some(2)
                    && excerpt["lineEnd"].as_i64() == Some(4),
                "the excerpt says {excerpt}, of the terminal {shown}"
            );
            Ok(())
        },
    );

    steps.step("all six lines are selected", |world, _, _| {
        world.wait_until(
            |w| w.find("terminalContextLine:5").is_some(),
            |w| format!("six lines; the screen says: {}", screen_texts(w)),
        )?;
        let context = context_state(world);
        expect!(
            context["start"].as_i64() == Some(0) && context["end"].as_i64() == Some(5),
            "the selection is {context}"
        );
        Ok(())
    });

    steps.step(
        "the terminal shows more lines than a context item can carry",
        |world, _, _| {
            ensure_shown(world)?;
            seen(world).too_many_lines = true;
            Ok(())
        },
    );

    steps.step("the user is told to select fewer lines", |world, _, _| {
        wait_shows(world, "Select fewer lines to fit the context limit.")
    });

    steps.step("the selection cannot be attached", |world, _, _| {
        let attach = world.item("terminalContextAttach")?;
        expect!(!world.flag(attach, "enabled"), "it can be attached");
        Ok(())
    });

    steps.step(
        "the user is choosing which visible lines to add",
        |world, _, _| {
            print_lines(world, 3)?;
            add_visible_lines(world)?;
            world.wait_until(
                |w| w.find("terminalContextCancel").is_some(),
                |w| format!("the list of lines; the screen says: {}", screen_texts(w)),
            )
        },
    );

    steps.surface_step("the user cancels", |world, _, _| {
        if world.part::<super::Scenario>().file == super::gestures::FILE {
            return super::gestures::cancel(world);
        }
        world.touch("terminalContextCancel")?;
        world.sync()
    });

    steps.step("the draft carries no terminal lines", |world, _, _| {
        let contexts = draft_contexts(world);
        expect!(contexts.is_empty(), "the draft has {contexts:?}");
        Ok(())
    });

    steps.step("the terminal is still shown", |world, _, _| {
        expect!(
            drawer_open(world) && terminal_item(world).is_some(),
            "the terminal went; {}",
            describe_screen(world)
        );
        Ok(())
    });

    steps.step(
        "the user selects output and adds it to the message",
        |world, _, _| {
            ensure_thread(world)?;
            print_lines(world, 3)?;
            add_visible_lines(world)?;
            world.wait_until(
                |w| w.find("terminalContextAttach").is_some(),
                |w| format!("the list of lines; the screen says: {}", screen_texts(w)),
            )?;
            world.touch("terminalContextAttach")
        },
    );

    steps.step(
        "the draft gains an excerpt naming the terminal and lines",
        |world, _, _| wait_draft_range(world, 1, 3),
    );
}

fn register_selecting(steps: &mut Steps) {
    steps.step(
        &format!("the terminal shows output with {Q}"),
        |world, _, _| fill(world, 0),
    );

    steps.step(
        "the user long presses a word in the output",
        |world, _, _| select_word(world),
    );

    steps.step("the user copies the selection", |world, _, _| {
        let selected = selected_text(world);
        seen(world).clipboard = selected;
        // The selection's own Copy, not the terminal menu's (closed) one.
        let menu = world.item("terminalSelectionMenu")?;
        let Some(copy) = world.find_under(menu, |engine, item| {
            engine.to_js_string(&engine.read_by_name(item, "objectName")) == "terminalCopy"
        }) else {
            fail!(
                "the selection menu has no Copy; the screen says: {}",
                screen_texts(world)
            );
        };
        world.touch_item(copy)
    });

    steps.surface_step("the selected text is on the clipboard", |world, _, _| {
        world.wait_until(|w| !w.clipboard().is_empty(), |_| "the clipboard".into())?;
        let (clipboard, selected) = (world.clipboard(), seen(world).clipboard.clone());
        expect!(
            clipboard == selected,
            "the clipboard has {clipboard}, and {selected} was selected"
        );
        expect!(
            !clipboard.contains(' ') && terminal_text(world).contains(&clipboard),
            "{clipboard} is not a word of the output"
        );
        Ok(())
    });

    steps.step(
        "the user has selected (?:a word|text) in the terminal",
        |world, _, _| {
            fill(world, 0)?;
            select_word(world)?;
            let selected = selected_text(world);
            seen(world).clipboard = selected;
            Ok(())
        },
    );

    steps.step(
        "the user drags a selection handle across the output",
        |world, _, _| {
            let handle = world.item("terminalSelectionHandle")?;
            swipe(world, handle, 60.0, |_| Ok(()))?;
            world.sync()
        },
    );

    steps.step(
        "the selection covers whole words from its start to the handle",
        |world, _, _| {
            let before = seen(world).clipboard.clone();
            let now = selected_text(world);
            expect!(
                now.len() > before.len() && now.contains(&before),
                "the selection went from {before} to {now}"
            );
            expect!(
                !now.ends_with(char::is_whitespace),
                "the selection ends in a space: {now:?}"
            );
            Ok(())
        },
    );

    steps.surface_step("the user chooses \"Select All\"", |world, _, _| {
        world.touch("terminalSelectAll")?;
        world.sync()
    });

    // The terminal holds only the fill: Select All takes all of it, every
    // row whole.
    steps.step("the whole terminal screen is selected", |world, _, _| {
        let terminal = ensure_shown(world)?;
        let rows = number(world, terminal, "rows") as i64;
        let columns = number(world, terminal, "columns") as i64;
        let lines = fill_lines(rows, columns, 0);
        let wanted = lines.join("\n");
        let normal = |text: &str| {
            let lines: Vec<&str> = text
                .split('\n')
                .map(|line| line.trim_end_matches(['\r', ' ']))
                .collect();
            lines.join("\n").trim_end_matches('\n').to_owned()
        };
        let selected = normal(&selected_text(world));
        expect!(
            selected == wanted,
            "selected {selected:?}, not all of {wanted:?}"
        );
        Ok(())
    });

    steps.step("the user closes the selection menu", |world, _, _| {
        world.touch("terminalSelectionClose")
    });

    steps.surface_step("nothing is selected in the terminal", |world, _, _| {
        world.wait_until(
            |w| !has_selection(w),
            |w| format!("no selection; {} is selected", selected_text(w)),
        )
    });

    steps.step("the terminal receives new output", |world, _, _| {
        let active = active_terminal(world);
        print_to(world, &active, "new output\r\n");
        wait_for_output(world, "new output")
    });
}
