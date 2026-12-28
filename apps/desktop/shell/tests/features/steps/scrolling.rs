//! Following new output at the end of a long thread
//! (features/timeline/scrolling-and-links.feature): the Timeline brick
//! over the open thread holds the end while the agent writes, holds
//! still while nothing is written, stays where the user scrolled to,
//! and follows again from "Scroll to end": desktop-qt's
//! ScrollingSteps.cpp.
//!
//! The background's thread opens empty (the timeline steps'
//! look_at_thread), as the link scenarios of the file want it, so these
//! scenarios give it its turns in their first step.

use chrono::Duration;
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::threads::ThreadStore;
use ljos::item::{KeyEvent, key};
use ljos::prelude::{ObjectId, Value};
use serde_json::{Value as Json, json};

use super::composer_brick;
use super::stream::{
    FakeStreams, PROJECT, THREAD, answer_waiting, change, change_quietly, describe, followers, iso,
    look, now, read, role, row_count, sent_since, status, timeline_object,
};
use crate::brick::{self, Brick};
use crate::harness::{Outcome, Q, Steps, text};
use crate::world::World;
use crate::{expect, fail};

// Turns enough to fill several views, and more items than a client opens
// a thread with (the timeline's window).
const TURNS: i64 = 28;
const CALLS: i64 = 8;
/// The reply of the thread "the user is reading", which no other thread has.
const OWN_WORDS: &str = "Tax totals are done";
/// Why the MC refuses earlier turns.
const REFUSED: &str = "the thread's log is locked";

/// A thread as the window's centre shows it: its conversation over the
/// composer, which rests while the user reads away from the end.
/// "composerBrick" is the name the composer's steps look for.
const CONVERSATION: &str = r#"import QtQuick
import HalC2.Bricks
Item {
    objectName: "composerBrick"
    anchors.fill: parent
    readonly property bool composerReady: area.composer?.ready ?? false
    readonly property bool composerResting: area.composer?.resting ?? false

    ThreadArea {
        id: area
        anchors.fill: parent
        routeKind: "thread"
        bodies: null
    }
}
"#;

/// What a scenario watches across its steps.
#[derive(Default)]
struct Watch {
    /// The threads given their long history by this scenario.
    seeded: Vec<String>,
    content_y: f64,
    content_height: f64,
    reading: String,
    reading_y: f64,
    /// The thread the user was reading before switching away.
    left: String,
    /// The frames sent to the MC before the step that is checked.
    sent: usize,
    /// How far each key moved the view, as "Page Up, Home, Page Down and
    /// End" pressed them.
    moves: Vec<f64>,
    typed: String,
}

fn watch(world: &mut World) -> &mut Watch {
    world.mc.part::<Watch>()
}

fn real(world: &World, item: ObjectId, name: &str) -> f64 {
    match world.engine().read_by_name(item, name) {
        Value::Real(r) => r,
        Value::Int(n) => f64::from(n),
        _ => 0.0,
    }
}

fn flag(world: &World, item: ObjectId, name: &str) -> bool {
    world.engine().read_by_name(item, name) == Value::Bool(true)
}

fn rows(world: &mut World) -> Outcome<ObjectId> {
    let brick = timeline_brick(world)?;
    brick.item(world, "timelineRows")
}

/// As the brick reads its own end (Timeline.qml's nearEnd).
fn at_end(world: &World, list: ObjectId) -> bool {
    real(world, list, "contentY") + real(world, list, "height")
        >= real(world, list, "originY") + real(world, list, "contentHeight") - 4.0
}

fn describe_list(world: &World, list: ObjectId) -> String {
    format!(
        "at {} of {} from {}, {} high, following {}, away {}",
        real(world, list, "contentY"),
        real(world, list, "contentHeight"),
        real(world, list, "originY"),
        real(world, list, "height"),
        flag(world, list, "following"),
        flag(world, list, "away")
    )
}

fn timeline_brick(world: &mut World) -> Outcome<Brick> {
    brick::shown(world)
}

fn wait_at_end(world: &mut World) -> Outcome {
    let list = rows(world)?;
    world.wait_for_with(
        move |w| {
            real(w, list, "contentHeight") > real(w, list, "height")
                && at_end(w, list)
                && flag(w, list, "following")
        },
        move |w| {
            format!(
                "the view at the end of the thread; {}",
                describe_list(w, list)
            )
        },
    )
}

fn wait_still(world: &mut World) -> Outcome {
    let list = rows(world)?;
    world.wait_for("the timeline to stop scrolling", move |w| {
        !flag(w, list, "moving")
    })
}

/// What marks the seeded history of the thread `id` as its own.
fn mark(id: &str) -> String {
    format!("({id})")
}

fn key_of(world: &World, id: &str) -> String {
    format!("{}:{id}", world.mc.environment_id)
}

/// The id of the thread titled `title`, which the MC has from now on.
fn thread_titled(world: &mut World, title: &str) -> Outcome<String> {
    if let Some((id, _)) = world
        .mc
        .threads
        .iter()
        .find(|(_, row)| row["title"] == json!(title))
    {
        return Ok(id.to_string());
    }
    let id = format!("thread-{}", title.to_lowercase().replace(' ', "-"));
    let row = json!({"id": id, "title": title, "projectId": PROJECT,
                     "createdAt": "2026-09-23T09:00:00Z", "updatedAt": "2026-09-23T09:00:00Z"});
    world.mc.threads.insert(id.clone(), row.clone());
    world.mc.send_row(&id, &row);
    world.sync()?;
    Ok(id)
}

/// Runs `then` with the thread `id` as the one stream.rs's changes go to.
fn on_thread(world: &mut World, id: &str, then: impl FnOnce(&mut World) -> Outcome) -> Outcome {
    let was = std::mem::replace(&mut world.mc.part::<FakeStreams>().thread, id.to_owned());
    let done = then(world);
    world.mc.part::<FakeStreams>().thread = was;
    done
}

/// The thread `id` given its long history, on the MC only, once.
fn seed(world: &mut World, id: &str) -> Outcome {
    if watch(world).seeded.iter().any(|seeded| seeded == id) {
        return Ok(());
    }
    watch(world).seeded.push(id.to_owned());
    on_thread(world, id, seed_turns)
}

/// The reply of the thread `id` (seeded) now reads `said`, on the MC only.
fn rewrite_reply(world: &mut World, id: &str, said: &str) -> Outcome {
    on_thread(world, id, |world| {
        change_quietly(
            world,
            "turn-item",
            "reply",
            json!({"s": {"text": said}}),
            true,
        )
    })
}

/// The client leaves the thread `id` and forgets what it held of it, so
/// opening it again loads it from its MC.
fn forget_thread(world: &mut World, id: &str) -> Outcome {
    let key = key_of(world, id);
    world.with::<Navigation, _>(|n, engine| n.open(engine, Route::Home))?;
    world.with::<ThreadStore, _>(|s, engine| s.close(engine, &key))?;
    if let Some(cache) = hal_c2_shell::store::cache(world.engine()) {
        cache.forget_thread(&key);
    }
    world.sync()
}

/// The thread `id` open, which the scenario is about from now on: its
/// stream is the one stream.rs's changes go to.
fn open_thread(world: &mut World, id: &str, live: bool) -> Outcome {
    let environment = world.mc.environment_id.clone();
    let fake = world.mc.part::<FakeStreams>();
    fake.thread = id.to_owned();
    fake.environment = environment;
    let key = key_of(world, id);
    look(world, &key, live)
}

/// The thread `id`, long, loaded afresh and shown as the window shows it.
fn show_conversation(world: &mut World, id: &str) -> Outcome {
    seed(world, id)?;
    forget_thread(world, id)?;
    open_thread(world, id, true)?;
    let (width, height) = crate::surface::WINDOW;
    Brick::show(world, CONVERSATION, width.min(900.0), height)?;
    let brick = timeline_brick(world)?;
    world.wait_for("the thread's composer", move |w| {
        brick
            .root(w)
            .is_some_and(|root| brick.flag(w, root, "composerReady"))
    })?;
    wait_at_end(world)
}

/// The scenario's thread, long, reopened from scratch and drawn by the
/// Timeline brick alone at its end.
fn seed_long(world: &mut World) -> Outcome {
    if watch(world).seeded.iter().any(|seeded| seeded == THREAD) {
        return Ok(());
    }
    forget_thread(world, THREAD)?;
    seed(world, THREAD)?;
    open_thread(world, THREAD, true)?;
    let brick = Brick::new(
        world,
        "import QtQuick\nimport HalC2.Bricks\nTimeline {}\n",
        820.0,
        600.0,
    )?;
    world.part::<brick::Shown>().0 = Some(brick);
    let timeline = timeline_object(world)?;
    let Some(root) = brick.root(world) else {
        fail!("the timeline brick has no root");
    };
    brick.write(world, root, "model", Value::Object(timeline))?;
    wait_at_end(world)
}

/// `TURNS` settled turns for the current thread, each a question,
/// `CALLS` tool calls and "Answer <n>" (the last with a table), then a
/// running turn whose reply "reply" is still being written; on the MC only.
fn seed_turns(world: &mut World) -> Outcome {
    fn next(world: &mut World) -> i64 {
        let fake = world.mc.part::<FakeStreams>();
        fake.ordinal += 1;
        fake.ordinal
    }
    fn put(world: &mut World, kind: &str, id: &str, mut fields: Json) -> Outcome {
        fields["id"] = json!(id);
        change_quietly(world, kind, id, json!({"s": fields}), true)
    }
    let thread = world.mc.part::<FakeStreams>().thread.clone();
    for n in 1..=TURNS {
        let started = now() - Duration::seconds(3600 - n * 60);
        let run = format!("run-{}", world.mc.part::<FakeStreams>().ordinal + 1);
        let ordinal = next(world);
        put(
            world,
            "run",
            &run,
            json!({"ordinal": ordinal, "status": "completed",
                   "requestedAt": iso(started), "startedAt": iso(started),
                   "completedAt": iso(started + Duration::seconds(30))}),
        )?;
        let item = |world: &mut World, kind: &str, more: Json| -> Outcome {
            let ordinal = next(world);
            let mut fields = json!({"type": kind, "runId": run, "status": "completed",
                                    "updatedAt": iso(started), "ordinal": ordinal});
            if let Some(more) = more.as_object() {
                for (k, v) in more {
                    fields[k] = v.clone();
                }
            }
            put(world, "turn-item", &format!("{kind}:{ordinal}"), fields)
        };
        item(
            world,
            "user_message",
            json!({"text": format!("Question {n} {}", mark(&thread))}),
        )?;
        for call in 1..=CALLS {
            item(
                world,
                "command_execution",
                json!({"input": format!("bun test {call}"), "exitCode": 0}),
            )?;
        }
        let mut answer = format!("Answer {n} {}", mark(&thread));
        if n == TURNS {
            answer += "\n\n| Item | Price |\n| --- | --- |\n| Cart | 3 |\n| Tax | 1 |";
        }
        item(world, "assistant_message", json!({"text": answer}))?;
    }
    let run = format!("run-{}", world.mc.part::<FakeStreams>().ordinal + 1);
    world.mc.part::<FakeStreams>().run = run.clone();
    let ordinal = next(world);
    put(
        world,
        "run",
        &run,
        json!({"ordinal": ordinal, "status": "running",
               "requestedAt": iso(now()), "startedAt": iso(now())}),
    )?;
    let ordinal = next(world);
    put(
        world,
        "turn-item",
        &format!("message:{run}"),
        json!({"type": "user_message", "runId": run, "ordinal": ordinal,
               "status": "completed", "text": "Add a tax line to the cart",
               "updatedAt": iso(now())}),
    )?;
    let ordinal = next(world);
    put(
        world,
        "turn-item",
        "reply",
        json!({"type": "assistant_message", "runId": run, "ordinal": ordinal,
               "status": "running", "text": "The cart", "streaming": true,
               "updatedAt": iso(now())}),
    )
}

/// The agent writes another paragraph of "reply".
fn grow(world: &mut World) -> Outcome {
    change(
        world,
        "turn-item",
        "reply",
        json!({"a": {"text": "\n\nAnother paragraph of the reply, written just now, with enough words to take a line or two of the view."}}),
    )?;
    world.sync()
}

/// The wheel turned up until the view is more than a page from the end.
fn scroll_away(world: &mut World) -> Outcome {
    let list = rows(world)?;
    let brick = timeline_brick(world)?;
    let (x, y) = brick.at(world, list, 0.5, 0.5)?;
    let far = |w: &World| {
        !flag(w, list, "following")
            && real(w, list, "originY") + real(w, list, "contentHeight")
                - (real(w, list, "contentY") + real(w, list, "height"))
                > real(w, list, "height")
    };
    // The wait cannot turn the wheel itself, so turn it between checks;
    // each notch glides, so time passes between them.
    world.hover_at(x, y)?;
    for _ in 0..200 {
        if far(world) {
            return wait_still(world);
        }
        world.wheel(x, y, 1.0)?;
        world.advance(50)?;
    }
    fail!("the view away from the end; {}", describe_list(world, list))
}

/// The drawn row `row_id`, or none while the list has not made it.
fn drawn_row(world: &World, list: ObjectId, row_id: &str) -> Option<ObjectId> {
    let count = super::stream::row_count(world).ok()?;
    let index = (0..count).find(|&row| text(&role(world, row, "rowId")) == row_id)?;
    match world
        .engine()
        .invoke_by_name(list, "itemAtIndex", &[Value::Int(index as i32)])
    {
        Ok(Value::Object(item)) => Some(item),
        _ => None,
    }
}

fn drawn_at(world: &mut World, row_id: &str) -> Outcome<f64> {
    let list = rows(world)?;
    let Some(row) = drawn_row(world, list, row_id) else {
        fail!("the row {row_id} is not drawn");
    };
    let brick = timeline_brick(world)?;
    Ok(brick.at(world, row, 0.0, 0.0)?.1)
}

/// The row at the top of the view, where the brick's own hold looks.
fn top_row(world: &mut World) -> Outcome<String> {
    let list = rows(world)?;
    let y = real(world, list, "contentY") + real(world, list, "topMargin") + 1.0;
    let index = match world.engine().invoke_by_name(
        list,
        "indexAt",
        &[
            Value::from(real(world, list, "width") / 2.0),
            Value::from(y),
        ],
    ) {
        Ok(Value::Int(index)) => index,
        Ok(other) => fail!("indexAt gave {other:?}"),
        Err(error) => fail!("indexAt: {error}"),
    };
    if index < 0 {
        fail!(
            "no row at the top of the view; {}",
            describe_list(world, list)
        );
    }
    Ok(text(&role(world, index as usize, "rowId")))
}

/// Whether the reply's drawn row ends inside the view.
fn reply_end_in_view(world: &World, brick: Brick, list: ObjectId) -> bool {
    let Some(row) = drawn_row(world, list, "reply") else {
        return false;
    };
    let (Ok((_, top)), Ok((_, bottom))) = (
        brick.at(world, list, 0.0, 0.0),
        brick.at(world, row, 0.0, 1.0),
    ) else {
        return false;
    };
    let bottom = bottom - top;
    bottom > 0.0 && bottom <= real(world, list, "height") + 1.0
}

fn wait_jump(world: &mut World) -> Outcome<ObjectId> {
    let brick = timeline_brick(world)?;
    world.wait_for("\"Scroll to end\" to be offered", move |w| {
        matches!(brick.find_visible(w, "jumpToLatest"), Ok(Some(_)))
    })?;
    match brick.find_visible(world, "jumpToLatest")? {
        Some(jump) => Ok(jump),
        None => fail!("\"Scroll to end\" is not offered"),
    }
}

/// The keyboard on the conversation, as a click beside its messages
/// leaves it.
fn focus_conversation(world: &mut World) -> Outcome {
    let list = rows(world)?;
    let brick = timeline_brick(world)?;
    let (x, y) = brick.at_px(world, list, 3.0, 40.0)?;
    world.click_at(x, y)?;
    world.pump()?;
    expect!(
        brick.focused_named(world, "timelineRows")?,
        "a click on the conversation did not give it the keyboard"
    );
    Ok(())
}

/// Presses `key` on whatever has the keyboard, and lets the view stop.
fn press(world: &mut World, key: &str) -> Outcome {
    let brick = timeline_brick(world)?;
    brick.press(world, key)?;
    world.sync()?;
    wait_still(world)
}

/// The row of the thread's first message, once it is loaded.
fn first_message(world: &World) -> Option<usize> {
    let first = format!("Question 1 {}", mark(&active_thread(world)?));
    (0..row_count(world).ok()?).find(|&row| text(&role(world, row, "text")) == first)
}

/// The id of the thread on screen.
fn active_thread(world: &World) -> Option<String> {
    let key = hal_c2_shell::controllers::threads::active(world.engine());
    key.split_once(':').map(|(_, id)| id.to_owned())
}

fn wait_first_message(world: &mut World) -> Outcome {
    let list = rows(world)?;
    let brick = timeline_brick(world)?;
    let height = real(world, list, "height");
    let seen = move |w: &World| {
        let row = first_message(w)?;
        let item = drawn_row(w, list, &text(&role(w, row, "rowId")))?;
        let view = brick.at(w, list, 0.0, 0.0).ok()?.1;
        let (top, bottom) = (
            brick.at(w, item, 0.0, 0.0).ok()?.1 - view,
            brick.at(w, item, 0.0, 1.0).ok()?.1 - view,
        );
        Some((top, bottom))
    };
    world.wait_for_with(
        move |w| seen(w).is_some_and(|(top, bottom)| top >= -1.0 && bottom <= height),
        move |w| {
            format!(
                "the thread's first message in view; its row is at {:?}; {}",
                seen(w),
                describe_list(w, list)
            )
        },
    )
}

fn has_earlier(world: &World) -> bool {
    read(world, |t| t.has_earlier()).unwrap_or(false)
}

fn wait_every_turn(world: &mut World) -> Outcome {
    world.wait_for_with(
        |w| !has_earlier(w) && first_message(w).is_some(),
        |w| format!("every earlier turn; the thread is {}", status(w)),
    )
}

/// How often the MC was asked for earlier turns since the step noted `sent`.
fn asked_earlier(world: &mut World) -> usize {
    let from = watch(world).sent;
    sent_since(world, from, "more").len()
}

fn note_sent(world: &mut World) {
    let sent = world.mc.part::<FakeStreams>().sent.len();
    watch(world).sent = sent;
}

/// The MC answers the thread it held back, and the thread follows it.
fn release(world: &mut World) -> Outcome {
    world.mc.part::<FakeStreams>().slow = false;
    answer_waiting(world)?;
    world.wait_for_with(
        |w| status(w) == "live",
        |w| format!("the thread to follow its MC; {}", describe(w)),
    )
}

/// Every text drawn under `item`.
fn drawn_texts(world: &World, item: ObjectId, out: &mut Vec<String>) {
    let engine = world.engine();
    if !flag(world, item, "visible") {
        return;
    }
    if let Value::String(said) = engine.read_by_name(item, "text") {
        out.push(said.as_str().to_owned());
    }
    for child in engine.children(item) {
        drawn_texts(world, child, out);
    }
}

/// "the user switches to <title>" for a thread this scenario gave its
/// history; any other name is a tab of the right panel (panel.rs).
pub fn switch_to(world: &mut World, title: &str) -> Outcome<bool> {
    let seeded = watch(world).seeded.clone();
    let id = seeded.into_iter().find(|id| {
        world
            .mc
            .threads
            .get(id.as_str())
            .is_some_and(|row| row["title"] == json!(title))
    });
    let Some(id) = id else {
        return Ok(false);
    };
    open_thread(world, &id, true)?;
    Ok(true)
}

/// "the user is reading <title>": the long thread of that title on
/// screen, its reply one no other thread has.
pub fn read_titled(world: &mut World, title: &str) -> Outcome {
    let id = thread_titled(world, title)?;
    seed(world, &id)?;
    rewrite_reply(world, &id, OWN_WORDS)?;
    show_conversation(world, &id)?;
    watch(world).left = id;
    let (list, brick) = (rows(world)?, timeline_brick(world)?);
    world.wait_for("the thread's own reply in view", move |w| {
        reply_end_in_view(w, brick, list)
    })
}

/// "the user presses Home" with a long thread on screen; any other
/// scenario's Home is a shortcut's (keybinding.rs).
pub fn home_scrolls(world: &mut World) -> Outcome<bool> {
    if watch(world).seeded.is_empty() {
        return Ok(false);
    }
    note_sent(world);
    press(world, "home")?;
    Ok(true)
}

/// The view held where it is by the scenario's Given.
fn note_view(world: &mut World) -> Outcome {
    let list = rows(world)?;
    watch(world).content_y = real(world, list, "contentY");
    Ok(())
}

/// What the agent wrote in a thread while the user was elsewhere.
const WRITTEN_AWAY: &str = "Written while you were away.";

/// The agent adds `more` to the reply of the thread `id`, whoever follows it.
fn write_in(world: &mut World, id: &str, more: &str) -> Outcome {
    on_thread(world, id, |world| {
        change(world, "turn-item", "reply", json!({"a": {"text": more}}))
    })?;
    world.sync()
}

/// A long reply comes in quickly: paragraph after paragraph, with no time
/// for the view to settle between them.
fn write_quickly(world: &mut World, id: &str) -> Outcome {
    for n in 0..12 {
        on_thread(world, id, |world| {
            change(
                world,
                "turn-item",
                "reply",
                json!({"a": {"text": format!(
                    "\n\nFast paragraph {n}, with enough words in it to take a line or two of the view it is read in."
                )}}),
            )
        })?;
    }
    world.pump()
}

/// The thread `id` is on screen at its end, and the last of its reply says
/// `said`.
fn wait_latest(world: &mut World, id: &str, said: &'static str) -> Outcome {
    let key = key_of(world, id);
    expect!(
        hal_c2_shell::controllers::threads::active(world.engine()) == key,
        "the thread on screen is not {key}"
    );
    world.wait_for_with(
        move |w| {
            (0..row_count(w).unwrap_or(0)).any(|row| text(&role(w, row, "text")).ends_with(said))
        },
        |w| format!("the reply as the agent left it; {}", describe(w)),
    )?;
    wait_at_end(world)?;
    let (list, brick) = (rows(world)?, timeline_brick(world)?);
    world.wait_for_with(
        move |w| reply_end_in_view(w, brick, list),
        move |w| format!("the reply's end in view; {}", describe_list(w, list)),
    )
}

/// The view, at the end and following, keeps the end as the agent writes.
fn follows_new_output(world: &mut World) -> Outcome {
    let (list, brick) = (rows(world)?, timeline_brick(world)?);
    expect!(
        flag(world, list, "following"),
        "the view is not following; {}",
        describe_list(world, list)
    );
    let before = real(world, list, "contentHeight");
    grow(world)?;
    world.wait_for_with(
        move |w| {
            real(w, list, "contentHeight") > before
                && at_end(w, list)
                && reply_end_in_view(w, brick, list)
        },
        move |w| format!("the view to follow new output; {}", describe_list(w, list)),
    )
}

/// The table of the reply being written that is wider than the view.
fn wide_table(world: &mut World) -> Outcome<ObjectId> {
    let brick = timeline_brick(world)?;
    for nth in 0.. {
        let Some(table) = brick.find_visible_nth(world, "tableScroll", nth)? else {
            break;
        };
        if real(world, table, "contentWidth") > real(world, table, "width") + 100.0 {
            return Ok(table);
        }
    }
    fail!("no table drawn is wider than the view")
}

pub fn register(steps: &mut Steps) {
    // Following the end.
    steps.step("the user is at the end of the thread", |world, _, _| {
        seed_long(world)?;
        wait_at_end(world)
    });
    steps.step("the agent writes more of its reply", |world, _, _| {
        let list = rows(world)?;
        watch(world).content_height = real(world, list, "contentHeight");
        grow(world)?;
        grow(world)
    });
    steps.step("the new text stays in view", |world, _, _| {
        let list = rows(world)?;
        let brick = timeline_brick(world)?;
        let before = watch(world).content_height;
        world.wait_for_with(
            move |w| {
                real(w, list, "contentHeight") > before
                    && at_end(w, list)
                    && reply_end_in_view(w, brick, list)
            },
            move |w| {
                format!(
                    "the new text in view; {} (was {before} high, reply drawn {}, its end in view {})",
                    describe_list(w, list),
                    drawn_row(w, list, "reply").is_some(),
                    reply_end_in_view(w, brick, list)
                )
            },
        )?;
        expect!(
            flag(world, list, "following"),
            "the view stopped following; {}",
            describe_list(world, list)
        );
        Ok(())
    });

    // The end holding still.
    steps.step(
        "a reply with a table sits just above the end",
        |world, _, _| {
            let rows = read(world, |t| t.row_count())?;
            let table = (0..rows).any(|row| text(&role(world, row, "text")).contains("| Cart |"));
            expect!(
                table,
                "no reply with a table is loaded; {}",
                describe(world)
            );
            wait_at_end(world)
        },
    );
    steps.step("nothing new is written", |world, _, _| {
        world.pump()?;
        wait_still(world)?;
        let list = rows(world)?;
        watch(world).content_y = real(world, list, "contentY");
        Ok(())
    });
    steps.step("the view does not move", |world, _, _| {
        world.sync()?;
        world.pump()?;
        wait_still(world)?;
        let list = rows(world)?;
        let y = real(world, list, "contentY");
        let was = watch(world).content_y;
        expect!((y - was).abs() < 1.0, "the view moved from {was} to {y}");
        Ok(())
    });

    // Scrolling away and coming back.
    steps.step("the agent is writing its reply", |world, _, _| {
        seed_long(world)?;
        let rows = read(world, |t| t.row_count())?;
        let streaming = (0..rows).any(|row| role(world, row, "streaming") == json!(true));
        expect!(streaming, "no reply is being written; {}", describe(world));
        wait_at_end(world)
    });
    steps.step(
        "the user scrolls up to an earlier message",
        |world, _, _| {
            scroll_away(world)?;
            world.pump()?;
            let reading = top_row(world)?;
            let y = drawn_at(world, &reading)?;
            let seen = watch(world);
            seen.reading = reading;
            seen.reading_y = y;
            grow(world)
        },
    );
    steps.step(
        "the view stays on that message while the reply grows",
        |world, _, _| {
            grow(world)?;
            world.pump()?;
            let reading = watch(world).reading.clone();
            let y = drawn_at(world, &reading)?;
            let was = watch(world).reading_y;
            expect!(
                (y - was).abs() < 1.0,
                "the message being read moved from {was} to {y} while the reply grew"
            );
            let list = rows(world)?;
            expect!(
                !flag(world, list, "following"),
                "the view is following again; {}",
                describe_list(world, list)
            );
            Ok(())
        },
    );
    steps.step(
        "the user is offered a way to scroll to the end",
        |world, _, _| {
            wait_jump(world)?;
            Ok(())
        },
    );
    steps.step(
        "the user has scrolled away from the end while the agent writes",
        |world, _, _| {
            seed_long(world)?;
            scroll_away(world)?;
            grow(world)
        },
    );
    steps.step("the user scrolls to the end", |world, _, _| {
        let jump = wait_jump(world)?;
        let brick = timeline_brick(world)?;
        let (x, y) = brick.at(world, jump, 0.5, 0.5)?;
        world.click_at(x, y)
    });
    steps.step("the latest output is shown", |world, _, _| {
        wait_at_end(world)?;
        let list = rows(world)?;
        let brick = timeline_brick(world)?;
        world.wait_for_with(
            move |w| reply_end_in_view(w, brick, list),
            move |w| format!("the reply's end in view; {}", describe_list(w, list)),
        )
    });
    steps.step("the view follows new output again", |world, _, _| {
        let list = rows(world)?;
        expect!(
            flag(world, list, "following"),
            "the view is not following; {}",
            describe_list(world, list)
        );
        let before = real(world, list, "contentHeight");
        grow(world)?;
        world.wait_for_with(
            move |w| real(w, list, "contentHeight") > before && at_end(w, list),
            move |w| format!("the view to follow new output; {}", describe_list(w, list)),
        )
    });

    // Another thread opens at its end.
    steps.step(
        "the user has scrolled away from the end of the thread",
        |world, _, _| {
            show_conversation(world, THREAD)?;
            scroll_away(world)
        },
    );
    steps.step("the user opens another thread", |world, _, _| {
        let other = thread_titled(world, "Second thread")?;
        seed(world, &other)?;
        open_thread(world, &other, true)
    });
    steps.step("the other thread shows its latest output", |world, _, _| {
        wait_at_end(world)?;
        let (list, brick) = (rows(world)?, timeline_brick(world)?);
        world.wait_for_with(
            move |w| reply_end_in_view(w, brick, list),
            move |w| format!("the reply's end in view; {}", describe_list(w, list)),
        )
    });
    steps.step("the composer is not resting", |world, _, _| {
        let brick = timeline_brick(world)?;
        world.wait_for("the composer to leave its one-line rest", move |w| {
            brick
                .root(w)
                .is_some_and(|root| !brick.flag(w, root, "composerResting"))
        })
    });

    // A tall reply that arrived while the user was elsewhere: taller than
    // the view, with a table in it.
    steps.step(
        &format!("{Q} got a long reply while the user was in another thread"),
        |world, c, _| {
            show_conversation(world, THREAD)?;
            let id = thread_titled(world, &c[0])?;
            seed(world, &id)?;
            let words =
                "words that run on long enough to wrap the column they are in onto a second line";
            let mut said =
                format!("A paragraph before the table, {words}.\n\nAnother one, {words}.\n\n");
            said += "| Item | Finding | Now |\n|---|---|---|\n";
            for i in 0..16 {
                said += &format!(
                    "| #{} | `code` and {words} | a worker fixing it, with {words} |\n",
                    400 + i
                );
            }
            said += "\nThese are still going:\n";
            for i in 0..3 {
                said += &format!("- **#{}:** {words}.\n", 470 + i);
            }
            said += &format!("\nA paragraph after the list, {words}.");
            rewrite_reply(world, &id, &said)
        },
    );
    steps.step(&format!("the user presses {Q} in {Q}"), |world, c, _| {
        expect!(c[0] == "Scroll to end", "no such control as {}", c[0]);
        let id = thread_titled(world, &c[1])?;
        open_thread(world, &id, true)?;
        wait_at_end(world)?;
        scroll_away(world)?;
        let jump = wait_jump(world)?;
        let brick = timeline_brick(world)?;
        let (x, y) = brick.at(world, jump, 0.5, 0.5)?;
        world.click_at(x, y)
    });
    steps.step(
        &format!("the end of the reply is in view, with no {Q} left to press"),
        |world, _, _| {
            wait_at_end(world)?;
            wait_still(world)?;
            let (list, brick) = (rows(world)?, timeline_brick(world)?);
            let long = (0..row_count(world)?)
                .any(|row| text(&role(world, row, "text")).contains("A paragraph after the list"));
            expect!(long, "the long reply is not loaded; {}", describe(world));
            world.wait_for_with(
                move |w| reply_end_in_view(w, brick, list),
                move |w| format!("the reply's end in view; {}", describe_list(w, list)),
            )?;
            expect!(
                brick.find_visible(world, "jumpToLatest")?.is_none(),
                "\"Scroll to end\" is still offered; {}",
                describe_list(world, list)
            );
            Ok(())
        },
    );

    // A thread still loading, and switching to one.
    steps.step(
        "the user opens a thread whose agent is still working",
        |world, _, _| {
            show_conversation(world, THREAD)?;
            let id = thread_titled(world, "Fix checkout")?;
            seed(world, &id)?;
            world.mc.part::<FakeStreams>().slow = true;
            open_thread(world, &id, false)?;
            world.sync()?;
            expect!(
                status(world) != "live",
                "the thread's messages arrived at once; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step("the thread's messages arrive", |world, _, _| release(world));
    steps.step(
        "the view shows the latest output at the end, not the start of the thread",
        |world, _, _| {
            wait_at_end(world)?;
            let (list, brick) = (rows(world)?, timeline_brick(world)?);
            world.wait_for_with(
                move |w| reply_end_in_view(w, brick, list),
                move |w| format!("the reply's end in view; {}", describe_list(w, list)),
            )
        },
    );
    steps.step(
        &format!("the user switches to {Q} while its messages are still loading"),
        |world, c, _| {
            let id = thread_titled(world, &c[0])?;
            seed(world, &id)?;
            world.mc.part::<FakeStreams>().slow = true;
            open_thread(world, &id, false)?;
            world.sync()?;
            expect!(
                status(world) != "live",
                "the thread's messages arrived at once; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("no message of {Q} is shown under {Q}"),
        |world, c, _| {
            let shown = active_thread(world).unwrap_or_default();
            let wanted = thread_titled(world, &c[1])?;
            expect!(shown == wanted, "the window shows {shown}");
            let old = mark(&watch(world).left.clone());
            let foreign = |said: &str| said.contains(OWN_WORDS) || said.contains(&old);
            let list = rows(world)?;
            let check = |world: &World| -> Outcome {
                let mut drawn = Vec::new();
                drawn_texts(world, list, &mut drawn);
                expect!(
                    !drawn.iter().any(|said| foreign(said)),
                    "a message of {} is drawn under {}: {}",
                    c[0],
                    c[1],
                    drawn.join(" | ")
                );
                let held =
                    (0..row_count(world)?).any(|row| foreign(&text(&role(world, row, "text"))));
                expect!(!held, "{} holds {}'s messages", c[1], c[0]);
                Ok(())
            };
            check(world)?;
            // Nor once its own arrive, which show that messages are read here.
            release(world)?;
            wait_at_end(world)?;
            check(world)?;
            let mut drawn = Vec::new();
            drawn_texts(world, list, &mut drawn);
            expect!(
                drawn.iter().any(|said| said.contains(&mark(&wanted))),
                "{} shows none of its own messages: {}",
                c[1],
                drawn.join(" | ")
            );
            Ok(())
        },
    );

    // The keyboard in the conversation.
    steps.step("a long thread with the keyboard on it", |world, _, _| {
        show_conversation(world, THREAD)?;
        focus_conversation(world)
    });
    steps.step(
        "the user presses Page Up, Home, Page Down and End",
        |world, _, _| {
            let list = rows(world)?;
            let mut moves = Vec::new();
            for key in ["pageup", "home", "pagedown", "end"] {
                let before = real(world, list, "contentY");
                press(world, key)?;
                if key == "home" {
                    // Not all of it was loaded: Home lands once it is.
                    wait_every_turn(world)?;
                    wait_first_message(world)?;
                    wait_still(world)?;
                }
                moves.push(real(world, list, "contentY") - before);
            }
            watch(world).moves = moves;
            Ok(())
        },
    );
    steps.step(
        "the view scrolls a page up, to the start, a page down and to the end",
        |world, _, _| {
            let list = rows(world)?;
            let height = real(world, list, "height");
            let moves = watch(world).moves.clone();
            // A page keeps a line or two of the last one, to read on from.
            let page = |moved: f64| moved > height * 0.75 && moved < height;
            expect!(page(-moves[0]), "Page Up moved the view by {}", moves[0]);
            expect!(page(moves[2]), "Page Down moved the view by {}", moves[2]);
            wait_at_end(world)
        },
    );
    steps.step(
        "the view follows new output again once it is at the end",
        |world, _, _| {
            let list = rows(world)?;
            let brick = timeline_brick(world)?;
            let before = real(world, list, "contentHeight");
            grow(world)?;
            world.wait_for_with(
                move |w| {
                    real(w, list, "contentHeight") > before
                        && at_end(w, list)
                        && reply_end_in_view(w, brick, list)
                },
                move |w| format!("the view to follow new output; {}", describe_list(w, list)),
            )
        },
    );
    steps.step(
        "a long thread with earlier turns not loaded yet",
        |world, _, _| {
            show_conversation(world, THREAD)?;
            expect!(has_earlier(world), "the whole thread is loaded");
            focus_conversation(world)?;
            note_view(world)?;
            note_sent(world);
            Ok(())
        },
    );
    steps.step("the earlier turns are loaded", |world, _, _| {
        if world.mc.holding("pages") {
            let asked = asked_earlier(world);
            expect!(
                asked == 1,
                "the turns on their way were asked for {asked} times"
            );
            world.mc.answer_held();
            world.sync()?;
        }
        wait_every_turn(world)
    });
    steps.step("the thread's first message is in view", |world, _, _| {
        wait_first_message(world)
    });
    steps.step("End still returns to the end", |world, _, _| {
        press(world, "end")?;
        wait_at_end(world)
    });
    steps.step(
        "the user asks for earlier turns and presses Home before they arrive",
        |world, _, _| {
            world.mc.hold("pages");
            // The user reads up to the top of what is loaded, which asks.
            let list = rows(world)?;
            let brick = timeline_brick(world)?;
            let (x, y) = brick.at(world, list, 0.5, 0.5)?;
            world.hover_at(x, y)?;
            for _ in 0..400 {
                if read(world, |t| t.loading_earlier())? {
                    break;
                }
                world.wheel(x, y, 2.0)?;
                world.advance(50)?;
            }
            expect!(
                read(world, |t| t.loading_earlier())?,
                "the top of what is loaded asked for nothing; {}",
                describe_list(world, list)
            );
            press(world, "home")
        },
    );
    steps.step(
        "the user presses Home and the MC refuses the earlier turns",
        |world, _, _| {
            world.mc.hold("pages");
            press(world, "home")?;
            world.mc.drop_held();
            for id in followers(&world.mc, THREAD) {
                world
                    .mc
                    .send(&json!({"t": "error", "id": id, "reason": REFUSED}));
                world.mc.forget(id);
            }
            world.sync()
        },
    );
    steps.step("the earlier turns were asked for once", |world, _, _| {
        world.sync()?;
        let asked = asked_earlier(world);
        expect!(asked == 1, "the earlier turns were asked for {asked} times");
        Ok(())
    });
    steps.step(
        "the user is told why they could not be loaded",
        |world, _, _| {
            let brick = timeline_brick(world)?;
            let told = move |w: &World| {
                let mut said = Vec::new();
                if let Ok(Some(bar)) = brick.find_visible(w, "threadProblem") {
                    drawn_texts(w, bar, &mut said);
                }
                said.join(" | ")
            };
            world.wait_for_with(
                move |w| told(w).contains(REFUSED),
                move |w| format!("why the turns did not load; the thread says {:?}", told(w)),
            )
        },
    );
    // The line saying why takes some height off the view, so what stays is
    // the end the user was reading.
    steps.step("the view has not moved", |world, _, _| {
        wait_still(world)?;
        wait_at_end(world)?;
        let (list, brick) = (rows(world)?, timeline_brick(world)?);
        expect!(
            reply_end_in_view(world, brick, list),
            "the reply being read left the view; {}",
            describe_list(world, list)
        );
        Ok(())
    });
    steps.step(
        "the user presses Home and then End before the earlier turns arrive",
        |world, _, _| {
            world.mc.hold("pages");
            press(world, "home")?;
            expect!(
                read(world, |t| t.loading_earlier())?,
                "Home asked for no earlier turns"
            );
            press(world, "end")
        },
    );
    steps.step(
        "the view stays at the end once the earlier turns arrive",
        |world, _, _| {
            let before = row_count(world)?;
            world.mc.answer_held();
            world.sync()?;
            world.wait_for("the earlier turns", move |w| {
                row_count(w).is_ok_and(|rows| rows > before)
            })?;
            world.pump()?;
            wait_still(world)?;
            wait_at_end(world)?;
            let asked = asked_earlier(world);
            expect!(asked == 1, "Home went on asking after End, {asked} times");
            Ok(())
        },
    );

    // The keys from the composer, and the control.
    steps.step(
        "the user is typing a short message in the composer",
        |world, _, _| {
            show_conversation(world, THREAD)?;
            let (brick, editor) = composer_brick::editor(world)?;
            let (x, y) = brick.at(world, editor, 0.5, 0.5)?;
            world.click_at(x, y)?;
            world.type_text("Please check the tax")?;
            expect!(
                brick.flag(world, editor, "activeFocus")
                    && brick.text_of(world, editor, "text") == "Please check the tax",
                "the composer holds {:?}",
                brick.text_of(world, editor, "text")
            );
            watch(world).typed = "Please check the tax".into();
            Ok(())
        },
    );
    steps.step("the user presses Page Up", |world, _, _| {
        note_view(world)?;
        press(world, "pageup")
    });
    steps.step("the conversation scrolls a page up", |world, _, _| {
        let list = rows(world)?;
        let height = real(world, list, "height");
        let moved = watch(world).content_y - real(world, list, "contentY");
        expect!(
            moved > height * 0.75 && moved < height,
            "Page Up moved the view up by {moved} of {height}"
        );
        let (brick, editor) = composer_brick::editor(world)?;
        let typed = watch(world).typed.clone();
        expect!(
            brick.text_of(world, editor, "text") == typed,
            "the message being typed became {:?}",
            brick.text_of(world, editor, "text")
        );
        Ok(())
    });
    steps.step("the user has scrolled away from the end", |world, _, _| {
        show_conversation(world, THREAD)?;
        scroll_away(world)
    });
    steps.step(
        &format!("{Q} is a raised button the keyboard reaches"),
        |world, c, _| {
            let jump = wait_jump(world)?;
            let brick = timeline_brick(world)?;
            expect!(
                brick.text_of(world, jump, "text") == c[0],
                "the control says {:?}",
                brick.text_of(world, jump, "text")
            );
            // Raised: a surface of its own, with an edge, over the messages.
            let Value::Object(background) = brick.read(world, jump, "background") else {
                fail!("\"{}\" is bare text", c[0]);
            };
            let canvas = match brick.find(world, "jumpToLatestBand")? {
                Some(band) => format!("{:?}", brick.read(world, band, "color")),
                None => fail!("nothing lies under \"{}\"", c[0]),
            };
            let engine = world.engine();
            let raised = engine.children(background).into_iter().any(|face| {
                real(world, face, "border.width") > 0.0
                    && format!("{:?}", engine.read_by_name(face, "color")) != canvas
            });
            expect!(raised, "\"{}\" does not stand out from the messages", c[0]);
            focus_conversation(world)?;
            for _ in 0..40 {
                if brick.focused_named(world, "jumpToLatest")? {
                    return Ok(());
                }
                brick.press(world, "tab")?;
            }
            fail!("Tab never reaches \"{}\"", c[0]);
        },
    );
    steps.step(
        "pressing it with the keyboard returns to the end",
        |world, _, _| {
            // A button is pressed once Space comes up again.
            press(world, "space")?;
            world.key(&KeyEvent::release(key::SPACE))?;
            wait_at_end(world)?;
            let brick = timeline_brick(world)?;
            world.wait_for("\"Scroll to end\" to go", move |w| {
                matches!(brick.find_visible(w, "jumpToLatest"), Ok(None))
            })
        },
    );

    // Coming back to a thread that was followed.
    steps.step(
        &format!("the user left the thread {Q} at its end"),
        |world, c, _| {
            let id = thread_titled(world, &c[0])?;
            show_conversation(world, &id)?;
            let other = thread_titled(world, "Second thread")?;
            seed(world, &other)?;
            open_thread(world, &other, true)?;
            wait_at_end(world)
        },
    );
    steps.step(
        &format!("the user comes back to {Q} after the agent wrote more"),
        |world, c, _| {
            let id = thread_titled(world, &c[0])?;
            write_quickly(world, &id)?;
            write_in(world, &id, &format!("\n\n{WRITTEN_AWAY}"))?;
            open_thread(world, &id, true)
        },
    );
    steps.step("the view shows the latest output", |world, _, _| {
        let id = world.mc.part::<FakeStreams>().thread.clone();
        wait_latest(world, &id, WRITTEN_AWAY)
    });
    steps.step("the view follows new output", |world, _, _| {
        follows_new_output(world)
    });
    // The whole window: Settings takes the thread's place in it.
    steps.step(
        &format!("the agent is writing a long reply quickly in {Q} and the view is following it"),
        |world, c, _| {
            let id = thread_titled(world, &c[0])?;
            seed(world, &id)?;
            forget_thread(world, &id)?;
            open_thread(world, &id, true)?;
            super::stage::shell_window(world, "default")?;
            wait_at_end(world)?;
            write_quickly(world, &id)
        },
    );
    steps.step(
        &format!("the user (opens Settings|switches to another thread) and comes back to {Q}"),
        |world, c, _| {
            let id = thread_titled(world, &c[1])?;
            let list = rows(world)?;
            expect!(
                flag(world, list, "following"),
                "the view stopped following a fast reply; {}",
                describe_list(world, list)
            );
            if c[0] == "opens Settings" {
                let settings = Route::Settings("general".into());
                world.with::<Navigation, _>(|n, engine| n.open(engine, settings))?;
            } else {
                let other = thread_titled(world, "Second thread")?;
                seed(world, &other)?;
                open_thread(world, &other, true)?;
            }
            world.sync()?;
            write_quickly(world, &id)?;
            write_in(world, &id, &format!("\n\n{WRITTEN_AWAY}"))?;
            open_thread(world, &id, true)
        },
    );

    // Sideways over a wide table.
    steps.step(
        "the timeline is following a streaming reply",
        |world, _, _| {
            seed_long(world)?;
            let row = |cell: &str| {
                let cells: Vec<String> = (1..=14).map(|n| format!("{cell}-{n:02}")).collect();
                format!("| {} |\n", cells.join(" | "))
            };
            let mut table = format!("\n\n{}", row("Measurement"));
            table += &format!("|{}\n", "---|".repeat(14));
            for _ in 0..6 {
                table += &row("unbroken_value");
            }
            write_in(world, THREAD, &table)?;
            wait_at_end(world)?;
            wide_table(world).map(drop)
        },
    );
    steps.step(
        "the user scrolls horizontally across a table with a slight upward drift",
        |world, _, _| {
            let table = wide_table(world)?;
            let (x, y) = timeline_brick(world)?.at(world, table, 0.5, 0.5)?;
            world.hover_at(x, y)?;
            for _ in 0..10 {
                world.wheel_sideways(x, y, -24.0, 2.0)?;
                world.advance(16)?;
            }
            wait_still(world)?;
            let moved = real(world, table, "contentX");
            expect!(moved > 100.0, "the table scrolled sideways by {moved}");
            Ok(())
        },
    );
    steps.step("the timeline keeps following new text", |world, _, _| {
        follows_new_output(world)
    });
}
