//! The phone's activity log (features/timeline/tool-calls.feature's @mobile
//! scenarios), mobile-qt's ToolCallSteps: a turn's failure and a usage
//! limit, the rows that stand alone between groups of calls, calls stopped
//! or declined, and delegations. The stream is desktop-ljos's stream.rs; the
//! rows are read from the timeline and from the Timeline brick drawing it
//! (timeline_activity.rs).

use ljos::prelude::{Engine, ObjectId, Value as Js};
use serde_json::{Value, json};

use crate::fake_mc::Download;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::thread::shown_thread;
use crate::steps::stream::{
    THREAD, add_command, add_item, describe, look, now, role, set, settle_run, start_run,
};
use crate::steps::timeline::{last_row_of, rows_of};
use crate::steps::timeline_activity::{
    drawn, draws, entries, finish_turn, hal_c2_call, last_call, open_fold, summary, timeline_brick,
    toggle_group,
};
use crate::world::World;
use crate::{expect, fail};

const STOPPED: &str = "The provider stopped responding.";
const LIMIT: &str = "You've hit your usage limit.";

/// A failure that failed the turn: the provider's error item.
fn add_failure(world: &mut World, failure: Value) -> Outcome {
    add_item(
        world,
        "error",
        json!({"status": "failed", "failure": failure}),
    )
    .map(drop)
}

/// A turn that failed with `failure`, settled.
fn failed_turn(world: &mut World, failure: Value) -> Outcome {
    start_run(world, 30, "running")?;
    add_failure(world, failure)?;
    settle_run(world, "failed", 30)
}

/// The phone's row for the turn's failure.
fn failure_row(world: &mut World) -> Outcome<ljos::ObjectId> {
    drawn(world, "errorLine")
}

/// The Timeline brick's colour `name` ("errorColor", "warningColor").
fn colour(world: &mut World, name: &str) -> Outcome<String> {
    let brick = timeline_brick(world)?;
    let Some(root) = brick.root(world) else {
        fail!("the timeline brick has no root");
    };
    Ok(brick.text_of(world, root, name))
}

fn work_rows(world: &World) -> Outcome<Vec<usize>> {
    rows_of(world, "work")
}

/// The agent's call to delegate_task, with `more` over its defaults.
fn delegate(world: &mut World, more: Value) -> Outcome {
    start_run(world, 30, "running")?;
    let mut call = hal_c2_call(
        "delegate_task",
        json!({"prompt": "write the tax tests"}),
        json!({"taskId": "task-1"}),
    );
    call["id"] = json!("delegate:1");
    if let Some(more) = more.as_object() {
        for (k, v) in more {
            call[k] = v.clone();
        }
    }
    add_item(world, "dynamic_tool", call).map(drop)
}

/// The subagent card of `task`.
fn card(world: &mut World, task: &str) -> Outcome {
    add_item(
        world,
        "subagent",
        json!({"origin": "app_owned", "subagentId": task, "title": "write the tax tests",
               "status": "running", "childThreadId": "thread-child"}),
    )
    .map(drop)
}

fn delegation_listed(world: &World) -> Outcome<bool> {
    for row in work_rows(world)? {
        let calls = role(world, row, "entries");
        if calls
            .as_array()
            .into_iter()
            .flatten()
            .any(|call| call["id"] == "delegate:1")
        {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The id of the tool a turn left running in the background.
#[derive(Default)]
struct BackgroundTool(String);

/// A subagent of the running turn named `title`, with `more` over its
/// defaults: its entity and the item that shows it (delegation.ex).
fn start_subagent(world: &mut World, title: &str, more: Value) -> Outcome {
    let (thread, run) = {
        let fake = world.mc.part::<crate::steps::stream::FakeStreams>();
        (fake.thread.clone(), fake.run.clone())
    };
    let slug = title.to_lowercase().replace(' ', "-");
    let id = format!("task-{slug}");
    let started = crate::steps::stream::iso(now());
    let mut entity = json!({"id": id, "threadId": thread, "runId": run,
                            "childThreadId": format!("thread-{slug}"), "title": title,
                            "prompt": format!("write the {}", title.to_lowercase()),
                            "status": "running", "startedAt": started, "updatedAt": started});
    let mut item = json!({"id": format!("turn-item:subagent:{id}"), "subagentId": id,
                          "origin": "app_owned", "childThreadId": format!("thread-{slug}"),
                          "title": title, "status": "running", "startedAt": started});
    for (k, v) in more.as_object().into_iter().flatten() {
        entity[k] = v.clone();
        item[k] = v.clone();
    }
    set(world, "subagent", &id, entity)?;
    add_item(world, "subagent", item).map(drop)
}

/// Every call the timeline lists, across its rows.
fn all_entries(world: &World) -> Vec<Value> {
    (0..crate::steps::stream::row_count(world).unwrap_or(0))
        .flat_map(|row| {
            role(world, row, "entries")
                .as_array()
                .cloned()
                .unwrap_or_default()
        })
        .collect()
}

fn object_name(engine: &Engine, item: ObjectId) -> String {
    match engine.read_by_name(item, "objectName") {
        Js::String(s) => s.as_str().to_owned(),
        _ => String::new(),
    }
}

/// First descendant of `item` (or `item` itself) named `name`, even if hidden.
fn find_any_under(engine: &Engine, item: ObjectId, name: &str) -> Option<ObjectId> {
    if object_name(engine, item) == name {
        return Some(item);
    }
    engine
        .children(item)
        .into_iter()
        .find_map(|child| find_any_under(engine, child, name))
}

fn collect_visible(engine: &Engine, item: ObjectId, name: &str, out: &mut Vec<ObjectId>) {
    if engine.read_by_name(item, "visible") != Js::Bool(true) {
        return;
    }
    if object_name(engine, item) == name {
        out.push(item);
    }
    for child in engine.children(item) {
        collect_visible(engine, child, name, out);
    }
}

fn visible_texts(engine: &Engine, item: ObjectId, out: &mut Vec<String>) {
    if engine.read_by_name(item, "visible") != Js::Bool(true) {
        return;
    }
    if let Js::String(s) = engine.read_by_name(item, "text")
        && !s.as_str().is_empty()
    {
        out.push(s.as_str().to_owned());
    }
    for child in engine.children(item) {
        visible_texts(engine, child, out);
    }
}

fn brick_texts(world: &mut World) -> Outcome<Vec<String>> {
    let brick = timeline_brick(world)?;
    let mut out = Vec::new();
    if let Some(root) = brick.root(world) {
        visible_texts(world.engine(), root, &mut out);
    }
    Ok(out)
}

fn parent_of(world: &World, item: ObjectId) -> Option<ObjectId> {
    match world.engine().read_by_name(item, "parent") {
        Js::Object(parent) => Some(parent),
        _ => None,
    }
}

fn call_field(world: &World, item: ObjectId, name: &str) -> String {
    let engine = world.engine();
    let data = engine.read_by_name(item, "modelData");
    let json = hal_c2_shell::json::from_value(engine, &data);
    if let Some(found) = json.get(name) {
        return text(found);
    }
    match data {
        Js::Object(entry) => match engine.read_by_name(entry, name) {
            Js::String(s) => s.as_str().to_owned(),
            _ => String::new(),
        },
        _ => String::new(),
    }
}

/// The visible WorkLine drawn for the tool call `id`.
fn call_line(world: &mut World, id: &str) -> Outcome<ObjectId> {
    let brick = timeline_brick(world)?;
    let id = id.to_owned();
    let mut found = None;
    world.wait_for(&format!("the timeline to draw call {id}"), |w| {
        let mut items = Vec::new();
        if let Some(root) = brick.root(w) {
            collect_visible(w.engine(), root, "workCall", &mut items);
        }
        found = items
            .into_iter()
            .rev()
            .find(|&item| parent_of(w, item).is_some_and(|p| call_field(w, p, "id") == id));
        found.is_some()
    })?;
    match found {
        Some(item) => Ok(item),
        None => fail!("no drawn call line for {id}"),
    }
}

/// The icon item (`workLineIcon` or `workLineOwnIcon`) on the newest call's line.
fn line_icon(world: &mut World, name: &str) -> Outcome<ObjectId> {
    let id = text(&last_call(world)?["id"]);
    let line = call_line(world, &id)?;
    match find_any_under(world.engine(), line, name) {
        Some(icon) => Ok(icon),
        None => fail!("the call's line has no {name}"),
    }
}

fn image_status(world: &World, item: ObjectId) -> i64 {
    match world.engine().read_by_name(item, "status") {
        Js::Int(n) => i64::from(n),
        Js::Real(r) => r as i64,
        _ => -1,
    }
}

/// A small PNG, as a site, a logo host or the environment serves an icon.
fn picture() -> Vec<u8> {
    let image = image::RgbImage::from_pixel(40, 20, image::Rgb([0, 139, 139]));
    let mut png = std::io::Cursor::new(Vec::new());
    let _ = image.write_to(&mut png, image::ImageFormat::Png);
    png.into_inner()
}

fn serve_picture(world: &mut World, path: &str) {
    let bytes = picture();
    world.mc.on_download(path, move |_| Download {
        status: 200,
        content_type: "image/png",
        body: bytes.clone(),
    });
}

/// Waits for the newest call's line to draw `source` as its own icon and hide the generic one.
fn expect_own_icon(world: &mut World, source: &str) -> Outcome {
    let id = text(&last_call(world)?["id"]);
    let _ = call_line(world, &id)?;
    let brick = timeline_brick(world)?;
    let source = source.to_owned();
    let find_pair = {
        let id = id.clone();
        move |w: &World| -> Option<(ObjectId, ObjectId)> {
            let mut items = Vec::new();
            if let Some(root) = brick.root(w) {
                collect_visible(w.engine(), root, "workCall", &mut items);
            }
            let line = items
                .into_iter()
                .rev()
                .find(|&item| parent_of(w, item).is_some_and(|p| call_field(w, p, "id") == id))?;
            let own = find_any_under(w.engine(), line, "workLineOwnIcon")?;
            let generic = find_any_under(w.engine(), line, "workLineIcon")?;
            Some((own, generic))
        }
    };
    let find_again = find_pair.clone();
    let expected = source.clone();
    world.wait_for_with(
        move |w| {
            find_pair(w).is_some_and(|(own, generic)| {
                let got = w.text_of(own, "source");
                got == expected
                    && image_status(w, own) == 1
                    && w.flag(own, "visible")
                    && !w.flag(generic, "visible")
            })
        },
        move |w| match find_again(w) {
            Some((own, generic)) => format!(
                "the call to show {source}; it shows {} (status {}, visible {}, generic visible {})",
                w.text_of(own, "source"),
                image_status(w, own),
                w.flag(own, "visible"),
                w.flag(generic, "visible"),
            ),
            None => format!("the call to show {source}; no call line drawn"),
        },
    )
}

/// Long presses `line` until it copies `expected` and shows "Copied".
fn copies(world: &mut World, line: ObjectId, expected: &str) -> Outcome {
    world.set_clipboard("");
    world.hold(line, |w| !w.clipboard().is_empty(), "the row to copy")?;
    let copied = world.clipboard();
    expect!(
        copied == expected,
        "the long press copied \"{copied}\", expected \"{expected}\""
    );
    world.wait_for("the row to say it copied", |w| {
        find_any_under(w.engine(), line, "workLineCopied")
            .is_some_and(|item| w.flag(item, "visible"))
    })
}

fn group_line(world: &World) -> Outcome<String> {
    let read = summary(world)?;
    let shown = entries(world)?;
    Ok(if !read.is_empty() || shown.len() != 1 {
        read
    } else {
        text(&shown[0]["label"])
    })
}

pub fn register(steps: &mut Steps) {
    // A turn's failure.
    steps.step("the turn ended with an error", |world, _, _| {
        failed_turn(world, json!({"message": STOPPED}))
    });
    steps.step(
        r"the turn ended at a provider usage limit that resets at (\d+):(\d+)",
        |world, c, _| {
            use chrono::{Local, TimeZone};
            let day = now().with_timezone(&Local).date_naive();
            let (h, m) = (c[0].parse().unwrap_or(0), c[1].parse().unwrap_or(0));
            let Some(reset) = day
                .and_hms_opt(h, m, 0)
                .and_then(|at| Local.from_local_datetime(&at).single())
            else {
                fail!("no time {}:{}", c[0], c[1]);
            };
            let reset = crate::steps::stream::iso(reset.with_timezone(&chrono::Utc));
            failed_turn(
                world,
                json!({"class": "usage_limit", "message": LIMIT, "resetAt": reset}),
            )
        },
    );
    steps.step(
        "the turn ended at a provider usage limit with no reset time",
        |world, _, _| failed_turn(world, json!({"class": "usage_limit", "message": LIMIT})),
    );
    steps.step(
        "the activity log shows the error's title, its message and when it happened",
        |world, _, _| {
            let row = last_row_of(world, "error")?;
            let title = text(&role(world, row, "title"));
            expect!(
                !title.is_empty(),
                "the failure has no title; {}",
                describe(world)
            );
            let stamp = text(&role(world, row, "time"));
            expect!(
                !stamp.is_empty(),
                "the failure says not when; {}",
                describe(world)
            );
            // The phone's own thread screen draws them: a finger has no
            // hover, so it shows a row's time always, as it is set up to.
            let thread = world
                .mc
                .threads
                .get(THREAD)
                .map(|row| text(&row["title"]))
                .unwrap_or_default();
            // The shell is on the thread already; the phone's screen shows
            // once the app is.
            world.open()?;
            let key = format!("{}:{THREAD}", world.mc.environment_id);
            look(world, &key, false)?;
            world.wait_until(
                |w| shown_thread(w) == thread,
                |w| format!("the thread; the screen says: {}", w.texts().join(" | ")),
            )?;
            for line in [STOPPED, title.as_str(), stamp.as_str()] {
                on_screen(world, line)?;
            }
            Ok(())
        },
    );
    steps.step(
        "the activity log shows \"Usage limit reached. Retry after\" that time, without the message",
        |world, _, _| {
            let row = last_row_of(world, "error")?;
            let title = text(&role(world, row, "title"));
            let at = regex::Regex::new(r"(17:00|5:00\WPM)").map_err(|e| crate::harness::Failure(e.to_string()))?;
            expect!(
                title.starts_with("Usage limit reached. Retry after ") && at.is_match(&title),
                "the row reads \"{title}\""
            );
            draws(world, &title)?;
            let brick = timeline_brick(world)?;
            expect!(!brick.shows(world, LIMIT)?, "the row shows the provider's message");
            Ok(())
        },
    );
    steps.step(
        "the activity log shows \"Usage limit reached.\" alone",
        |world, _, _| {
            draws(world, "Usage limit reached.")?;
            let brick = timeline_brick(world)?;
            expect!(
                !brick.shows(world, LIMIT)?,
                "the row shows the provider's message"
            );
            Ok(())
        },
    );

    // Rows that stand alone between groups.
    steps.step(
        "the agent made tool calls, then (.+), then made more tool calls",
        |world, c, _| {
            start_run(world, 30, "running")?;
            add_command(world, 1, "completed")?;
            add_command(world, 2, "completed")?;
            match c[0].as_str() {
                "a context compaction" => add_item(world, "compaction", json!({}))?,
                "a context handoff" => add_item(world, "handoff", json!({}))?,
                "a notification" => {
                    add_item(world, "notification", json!({"summary": "Tests are green"}))?
                }
                "a provider error that failed the turn" => {
                    add_failure(world, json!({"message": STOPPED}))?;
                    String::new()
                }
                other => fail!("no event described as \"{other}\""),
            };
            add_command(world, 3, "completed")?;
            add_command(world, 4, "completed").map(drop)
        },
    );
    steps.step(
        "the tool calls before and after are two groups",
        |world, _, _| {
            let groups = work_rows(world)?;
            expect!(
                groups.len() == 2 && groups[1] - groups[0] == 2,
                "the calls are not two groups around one row; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step("(.+) is shown on its own between them", |world, c, _| {
        let groups = work_rows(world)?;
        let Some(first) = groups.first() else {
            fail!("no group of calls; {}", describe(world));
        };
        let between = first + 1;
        let (kind, title) = match c[0].as_str() {
            "a context compaction" => ("marker", "Context compacted"),
            "a context handoff" => ("marker", "Context handoff"),
            "a notification" => ("marker", "Tests are green"),
            "a provider error that failed the turn" => ("error", ""),
            other => fail!("no event described as \"{other}\""),
        };
        expect!(
            role(world, between, "kind") == kind
                && (title.is_empty() || role(world, between, "title") == title),
            "between the groups is {}",
            describe(world)
        );
        draws(world, if title.is_empty() { STOPPED } else { title })
    });

    // Calls stopped or declined stay listed.
    steps.step(
        "a settled turn has a tool call that was interrupted and one that the user declined",
        |world, _, _| {
            start_run(world, 30, "running")?;
            add_command(world, 1, "interrupted")?;
            set(
                world,
                "runtime-request",
                "request-1",
                json!({"id": "request-1", "status": "resolved", "decision": "decline"}),
            )?;
            add_item(
                world,
                "approval_request",
                json!({"requestId": "request-1", "prompt": "Run rm -rf dist?"}),
            )?;
            finish_turn(world)?;
            open_fold(world)
        },
    );
    steps.step(
        &format!("both are listed with {Q} and {Q}"),
        |world, c, _| {
            let work = last_row_of(world, "work")?;
            if role(world, work, "entries").as_array().map_or(0, Vec::len) < 2 {
                toggle_group(world)?;
            }
            world.wait_for("both calls", |w| entries(w).map_or(false, |e| e.len() == 2))?;
            let labels: Vec<String> = entries(world)?
                .iter()
                .map(|call| text(&call["statusLabel"]))
                .collect();
            expect!(
                labels == [c[0].clone(), c[1].clone()],
                "the calls are marked {}",
                labels.join(", ")
            );
            draws(world, &c[0])?;
            draws(world, &c[1])
        },
    );

    // A delegation and its subagent's card.
    steps.step(
        &format!("the agent delegated {Q} and the delegation failed"),
        |world, _, _| {
            delegate(world, json!({"status": "failed"}))?;
            card(world, "task-1")
        },
    );
    steps.step(
        &format!("the agent delegated {Q} and the delegation is still being started"),
        |world, _, _| {
            // No task yet: the call has not answered.
            delegate(world, json!({"status": "running", "output": null}))?;
            card(world, "task-1")
        },
    );
    steps.step(
        &format!("the agent delegated {Q} and no subagent card matches the delegation"),
        |world, _, _| {
            delegate(world, json!({}))?;
            card(world, "task-2")
        },
    );
    steps.step(
        "the delegating call is listed among the tool calls",
        |world, _, _| {
            expect!(
                delegation_listed(world)?,
                "the delegation is not listed; {}",
                describe(world)
            );
            draws(world, "Delegate a child task")
        },
    );

    // A usage limit is no failure.
    steps.step(
        "the turn stopped at the provider's usage limit",
        |world, _, _| failed_turn(world, json!({"class": "usage_limit", "message": LIMIT})),
    );
    steps.step(
        &format!("the row {Q} is shown without a failure mark"),
        |world, c, _| {
            let row = failure_row(world)?;
            let brick = timeline_brick(world)?;
            let label = brick.text_of(world, row, "label");
            expect!(label.starts_with(&c[0]), "the row reads \"{label}\"");
            let shown = brick.text_of(world, row, "labelColor");
            let (warning, error) = (colour(world, "warningColor")?, colour(world, "errorColor")?);
            expect!(
                shown == warning && shown != error,
                "the row reads in {shown}"
            );
            Ok(())
        },
    );
    steps.step(
        "a provider error that is not a usage limit is shown with a failure mark",
        |world, _, _| {
            failed_turn(world, json!({"message": STOPPED}))?;
            let brick = timeline_brick(world)?;
            world.wait_for("the second failure", |w| {
                brick
                    .find_visible_nth(w, "errorLine", 1)
                    .ok()
                    .flatten()
                    .is_some()
            })?;
            let Some(row) = brick.find_visible_nth(world, "errorLine", 1)? else {
                fail!("the second failure went away");
            };
            let shown = brick.text_of(world, row, "labelColor");
            let error = colour(world, "errorColor")?;
            expect!(shown == error, "the failure reads in {shown}");
            Ok(())
        },
    );

    // A failure is all there is to see.
    steps.step("the turn failed with a provider error", |world, _, _| {
        failed_turn(world, json!({"message": STOPPED}))
    });
    steps.step(
        "the failure row stays open with its message",
        |world, _, _| {
            let row = failure_row(world)?;
            draws(world, STOPPED)?;
            let brick = timeline_brick(world)?;
            expect!(
                !brick.flag(world, row, "interactive"),
                "the failure row opens"
            );
            Ok(())
        },
    );
    steps.step("the row has nothing more to expand", |world, _, _| {
        // A tap leaves the row as it was: no details open under it.
        let before = describe(world);
        let row = failure_row(world)?;
        crate::steps::timeline_activity::click(world, row)?;
        world.sync()?;
        let brick = timeline_brick(world)?;
        expect!(
            describe(world) == before && !brick.shows(world, "$ ")?,
            "the failure opened into {}",
            describe(world)
        );
        Ok(())
    });

    // Subagents started together, and alone.
    // mobile-qt's group has one of each: the desktop's starts all three working.
    steps.surface_step(
        &format!("the agent started the subagents {Q}, {Q} and {Q} together"),
        |world, c, _| {
            start_run(world, 30, "running")?;
            let turn = json!({"providerTurnId": "turn-a"});
            start_subagent(world, &c[0], turn.clone())?;
            start_subagent(world, &c[1], json!({"providerTurnId": "turn-a", "status": "completed", "result": "Docs written"}))?;
            start_subagent(world, &c[2], json!({"providerTurnId": "turn-a", "status": "failed", "result": "Lint crashed"}))
        },
    );
    steps.step(
        &format!(
            "the timeline shows one entry reading {Q} with how many are working, done or failed"
        ),
        |world, c, _| {
            world.wait_for("one group", |w| {
                rows_of(w, "subagents").map_or(false, |r| r.len() == 1)
            })?;
            let row = rows_of(world, "subagents")?[0];
            let counts = "1 working · 1 done · 1 failed";
            expect!(
                role(world, row, "title") == c[0].as_str() && role(world, row, "text") == counts,
                "{}",
                describe(world)
            );
            let brick = timeline_brick(world)?;
            let title = drawn(world, "subagentGroupTitle")?;
            expect!(
                brick.text_of(world, title, "text") == c[0],
                "the group is not drawn as \"{}\"",
                c[0]
            );
            let summary = drawn(world, "subagentGroupSummary")?;
            expect!(
                brick.text_of(world, summary, "text") == counts,
                "the group's counts are not drawn"
            );
            Ok(())
        },
    );
    // mobile-qt's also names the rows, in order, and the entry as open.
    steps.surface_step(
        "the rows of the subagents are shown only once the user opens the entry",
        |world, _, _| {
            let brick = timeline_brick(world)?;
            expect!(
                rows_of(world, "subagent")?.is_empty()
                    && brick.find_visible(world, "subagentRow")?.is_none(),
                "{}",
                describe(world)
            );
            let group = drawn(world, "subagentGroup")?;
            crate::steps::timeline_activity::click(world, group)?;
            world.wait_for("the group to open", |w| {
                rows_of(w, "subagent").map_or(false, |r| r.len() == 3)
            })?;
            let titles: Vec<String> = rows_of(world, "subagent")?
                .into_iter()
                .map(|row| text(&role(world, row, "title")))
                .collect();
            expect!(
                titles == ["Tax tests", "Docs", "Lint"],
                "the group opens to {}",
                titles.join(", ")
            );
            let groups = rows_of(world, "subagents")?;
            expect!(
                groups.len() == 1 && role(world, groups[0], "expanded") == json!(true),
                "{}",
                describe(world)
            );
            drawn(world, "subagentRow").map(drop)
        },
    );
    steps.step(
        &format!("the agent started the subagent {Q} alone"),
        |world, c, _| {
            start_run(world, 30, "running")?;
            start_subagent(world, &c[0], json!({}))
        },
    );
    steps.step(
        &format!("the timeline shows the row of {Q} directly"),
        |world, c, _| {
            let row = last_row_of(world, "subagent")?;
            expect!(
                role(world, row, "title") == c[0].as_str(),
                "{}",
                describe(world)
            );
            expect!(
                rows_of(world, "subagents")?.is_empty(),
                "{}",
                describe(world)
            );
            drawn(world, "subagentRow")?;
            let brick = timeline_brick(world)?;
            expect!(
                brick.find_visible(world, "subagentGroup")?.is_none(),
                "a group is drawn"
            );
            Ok(())
        },
    );

    // Background work a settled turn left running.
    steps.step(
        &format!("a later turn left {Q} running without saying it ended"),
        |world, c, _| {
            start_run(world, 10, "running")?;
            add_item(
                world,
                "command_execution",
                json!({"input": c[0], "status": "running"}),
            )?;
            settle_run(world, "completed", 10)
        },
    );
    steps.step(
        &format!("a turn left the tool {Q} running in the background"),
        |world, c, _| {
            // A tool with no title of its own: the MC names its task after
            // the tool and keys it by the call's native id.
            start_run(world, 30, "running")?;
            let id = add_item(
                world,
                "dynamic_tool",
                json!({"toolName": c[0], "input": {"url": "http://localhost:3000"},
                       "status": "running", "nativeItemRef": {"nativeId": "native-watch"}}),
            )?;
            world.part::<BackgroundTool>().0 = id;
            settle_run(world, "completed", 30)?;
            let thread = world
                .mc
                .part::<crate::steps::stream::FakeStreams>()
                .thread
                .clone();
            let row = {
                let row = world
                    .mc
                    .threads
                    .entry(thread.clone())
                    .or_insert_with(|| json!({"id": thread}));
                row["activeRunId"] = Value::Null;
                row["pendingBackgroundTasks"] = json!([{"taskId": "native-watch",
                    "taskType": "dynamic_tool", "description": c[0]}]);
                row.clone()
            };
            world.mc.send_row(&thread, &row);
            world.sync()
        },
    );
    steps.step("the tool is still shown as running", |world, _, _| {
        let id = world.part::<BackgroundTool>().0.clone();
        let running = all_entries(world)
            .iter()
            .any(|call| call["id"] == id.as_str() && call["statusLabel"] == "Running");
        expect!(running, "{}", describe(world));
        Ok(())
    });
    steps.step(&format!("the command {Q} is not listed"), |world, c, _| {
        let listed = all_entries(world)
            .iter()
            .any(|call| call["command"] == c[0].as_str());
        expect!(!listed, "{}", describe(world));
        let brick = timeline_brick(world)?;
        expect!(!brick.shows(world, &c[0])?, "the timeline draws {}", c[0]);
        Ok(())
    });

    // The one live row of a running turn.
    steps.step("the agent is working", |world, _, _| {
        start_run(world, 30, "running").map(drop)
    });
    steps.step("it has not made a tool call yet", |_, _, _| Ok(()));
    steps.step("its latest tool call failed", |world, _, _| {
        add_command(world, 1, "failed").map(drop)
    });
    steps.step("its latest tool call was stopped", |world, _, _| {
        add_command(world, 1, "interrupted").map(drop)
    });
    steps.step("its latest tool call is still running", |world, _, _| {
        add_command(world, 1, "running").map(drop)
    });
    steps.step(
        "its latest tool call succeeded and none followed",
        |world, _, _| add_command(world, 1, "completed").map(drop),
    );
    steps.step(
        &format!("the last row of the activity log reads {Q}"),
        |world, c, _| {
            let count = crate::steps::stream::row_count(world)?;
            expect!(count > 0, "the timeline has no rows");
            let kind = text(&role(world, count - 1, "kind"));
            let thinking = rows_of(world, "thinking")?;
            if c[0] == "Thinking" {
                expect!(
                    kind == "thinking" && thinking.len() == 1,
                    "the last row is not Thinking; {}",
                    describe(world)
                );
                let row = drawn(world, "thinkingRow")?;
                let brick = timeline_brick(world)?;
                let label = brick.text_of(world, row, "label");
                expect!(label == "Thinking", "the live row reads \"{label}\"");
                return Ok(());
            }
            // What the call is doing ("Running bun") or did ("Ran bun").
            let verb = if c[0] == "what that call is doing" {
                "Running "
            } else {
                "Ran "
            };
            expect!(
                kind == "work" && thinking.is_empty(),
                "the last row is not the call; {}",
                describe(world)
            );
            let label = text(&last_call(world)?["label"]);
            expect!(label.starts_with(verb), "the live row reads \"{label}\"");
            draws(world, &label)?;
            let brick = timeline_brick(world)?;
            expect!(
                brick.find_visible(world, "thinkingRow")?.is_none(),
                "the phone draws a Thinking row too"
            );
            Ok(())
        },
    );

    // A call's own icon: a website's, an integration's logo, an app's from the environment.
    steps.step(
        "the agent's tool call (used a website|used an integration that has its own logo|drove an app on the environment's machine|used a website whose icon cannot be loaded)",
        |world, c, _| {
            let origin = world.mc.origin();
            let mut fields = json!({
                "toolName": "mcp__chrome__navigate",
                "input": {"url": format!("{origin}/shop")},
            });
            match c[0].as_str() {
                "used a website" => {
                    // A page the provider named no icon for: its site's favicon.ico.
                    serve_picture(world, "/favicon.ico");
                    fields["toolIcon"] = json!({
                        "_tag": "website",
                        "pageUrl": format!("{origin}/shop"),
                    });
                }
                "used an integration that has its own logo" => {
                    serve_picture(world, "/logo-light.png");
                    serve_picture(world, "/logo-dark.png");
                    fields["toolSource"] = json!({
                        "key": "linear",
                        "name": "Linear",
                        "kind": "integration",
                        "icon": {
                            "_tag": "themed-logo",
                            "logoUrl": format!("{origin}/logo-light.png"),
                            "logoUrlDark": format!("{origin}/logo-dark.png"),
                        },
                    });
                }
                "drove an app on the environment's machine" => {
                    // The environment signs the app's icon (assets.createUrl's native-app-icon) and serves it.
                    let expires = (world.now() + chrono::Duration::hours(1)).timestamp_millis() as f64;
                    world.mc.on_rpc("assets.createUrl", move |mc, rpc| {
                        let resource = &rpc.payload["resource"];
                        let calculator = resource["_tag"] == "native-app-icon"
                            && resource["app"]["displayName"] == "Calculator";
                        if !calculator {
                            mc.refuse(rpc, "no such asset");
                            return Ok(());
                        }
                        mc.reply(
                            rpc,
                            json!({
                                "relativeUrl": "/api/assets/app-icon",
                                "expiresAt": expires,
                            }),
                        );
                        Ok(())
                    });
                    serve_picture(world, "/api/assets/app-icon");
                    fields = json!({
                        "toolName": "mcp__computer-use__click",
                        "toolIcon": {
                            "_tag": "native-app",
                            "app": {
                                "_tag": "display-name",
                                "displayName": "Calculator",
                            },
                        },
                    });
                }
                _ => {
                    // Nothing is served there.
                    world.mc.on_download("/missing.png", |_| Download {
                        status: 404,
                        content_type: "text/plain",
                        body: Vec::new(),
                    });
                    fields["toolIcon"] = json!({
                        "_tag": "website",
                        "pageUrl": format!("{origin}/shop"),
                        "faviconUrl": format!("{origin}/missing.png"),
                    });
                }
            }
            start_run(world, 30, "running")?;
            add_item(world, "dynamic_tool", fields).map(drop)
        },
    );
    steps.step(
        "the call is shown with that website's own icon",
        |world, _, _| {
            let source = format!("{}/favicon.ico", world.mc.origin());
            expect_own_icon(world, &source)
        },
    );
    steps.step(
        "the call is shown with the logo made for the phone's light or dark appearance",
        |world, _, _| {
            let origin = world.mc.origin();
            for mode in ["light", "dark"] {
                world.dispatch("theme.mode", json!({"mode": mode}))?;
                expect_own_icon(world, &format!("{origin}/logo-{mode}.png"))?;
            }
            Ok(())
        },
    );
    steps.step(
        "the call is shown with that app's icon, fetched from the environment",
        |world, _, _| {
            let source = format!("{}/api/assets/app-icon", world.mc.origin());
            expect_own_icon(world, &source)
        },
    );
    steps.step(
        "the call is shown with the generic icon for that kind of work, without a gap",
        |world, _, _| {
            let id = text(&last_call(world)?["id"]);
            let _ = call_line(world, &id)?;
            let brick = timeline_brick(world)?;
            let find_own = move |w: &World| -> Option<ObjectId> {
                let mut items = Vec::new();
                if let Some(root) = brick.root(w) {
                    collect_visible(w.engine(), root, "workCall", &mut items);
                }
                let line = items
                    .into_iter()
                    .rev()
                    .find(|&item| parent_of(w, item).is_some_and(|p| call_field(w, p, "id") == id))?;
                find_any_under(w.engine(), line, "workLineOwnIcon")
            };
            let find_again = find_own.clone();
            world.wait_for_with(
                move |w| find_own(w).is_some_and(|own| image_status(w, own) == 3),
                move |w| {
                    format!(
                        "the icon to fail to load; it is {}",
                        find_again(w).map_or(-1, |own| image_status(w, own))
                    )
                },
            )?;
            let kind = line_icon(world, "workLineIcon")?;
            let own = line_icon(world, "workLineOwnIcon")?;
            let expected = text(&last_call(world)?["icon"]);
            let shown = world.text_of(kind, "name");
            let visible = world.flag(kind, "visible");
            let own_visible = world.flag(own, "visible");
            expect!(
                visible && shown == expected && !own_visible,
                "the call shows the \"{shown}\" icon (expected \"{expected}\"), visible {visible}, own visible {own_visible}"
            );
            Ok(())
        },
    );

    // Long pressing a tool call or a failure copies what it says.
    steps.step(
        "the activity log shows a tool call and a failed turn",
        |world, _, _| {
            start_run(world, 30, "running")?;
            add_item(
                world,
                "command_execution",
                json!({"input": "bun test cart", "output": "12 passed", "exitCode": 0}),
            )?;
            add_failure(world, json!({"message": STOPPED}))?;
            settle_run(world, "failed", 30)?;
            if !rows_of(world, "fold")?.is_empty() {
                open_fold(world)?;
            }
            Ok(())
        },
    );
    steps.step("the user long presses the tool call", |world, _, _| {
        let id = text(&last_call(world)?["id"]);
        let line = call_line(world, &id)?;
        copies(world, line, "bun test cart\n12 passed")
    });
    steps.step("the user long presses the failure", |world, _, _| {
        let row = last_row_of(world, "error")?;
        let title = text(&role(world, row, "title"));
        let line = failure_row(world)?;
        copies(world, line, &format!("{title}\n{STOPPED}"))
    });
    for pattern in [
        format!("its text is copied and the row says {Q} for a moment"),
        format!("the failure message is copied and the row says {Q} for a moment"),
    ] {
        steps.step(&pattern, |world, _, _| {
            let brick = timeline_brick(world)?;
            // "Copied" goes again on its own after the 1500 ms timer.
            world.wait_for("\"Copied\" to go", move |w| {
                brick
                    .find_visible(w, "workLineCopied")
                    .ok()
                    .flatten()
                    .is_none()
            })
        });
    }

    // Calls the phone does not list.
    steps.step(
        "a tool call in a turn that has settled never reported that it ended",
        |world, _, _| {
            start_run(world, 30, "running")?;
            add_command(world, 1, "completed")?;
            add_item(
                world,
                "command_execution",
                json!({"id": "command:lost", "input": "bun run watch", "status": "running"}),
            )?;
            finish_turn(world)?;
            open_fold(world)
        },
    );
    steps.step(
        "the call is not listed among the turn's tool calls",
        |world, _, _| {
            let calls = entries(world)?;
            expect!(
                calls.iter().all(|call| call["id"] != "command:lost"),
                "the calls are {}",
                show(&Value::Array(calls))
            );
            draws(world, "bun test cart-1")?;
            let shown = brick_texts(world)?;
            expect!(
                !shown.iter().any(|t| t.contains("bun run watch")),
                "the phone draws the call that never ended: {}",
                shown.join(" | ")
            );
            Ok(())
        },
    );

    // A delegation whose subagent already has a card.
    steps.step(
        &format!("the agent delegated {Q} and the subagent's card is in the timeline"),
        |world, _, _| {
            delegate(world, json!({}))?;
            card(world, "task-1")
        },
    );
    steps.step(
        "the delegating call is not also listed among the tool calls",
        |world, _, _| {
            expect!(
                !delegation_listed(world)?,
                "the delegation is listed; {}",
                describe(world)
            );
            expect!(
                !rows_of(world, "subagent")?.is_empty(),
                "the card is gone; {}",
                describe(world)
            );
            let _ = timeline_brick(world)?;
            let shown = brick_texts(world)?;
            expect!(
                !shown.iter().any(|t| t.contains("Delegate a child task")),
                "the phone draws the delegation: {}",
                shown.join(" | ")
            );
            Ok(())
        },
    );

    // The workspace's preparation.
    steps.step(
        "the MC prepared the thread's workspace before the first turn",
        |world, _, _| {
            start_run(world, 30, "running")?;
            add_item(
                world,
                "command_execution",
                json!({"input": "Preparing workspace", "exitCode": 0}),
            )?;
            add_command(world, 1, "completed")?;
            finish_turn(world)?;
            open_fold(world)
        },
    );
    steps.step(
        "the activity log does not show a command for preparing the workspace",
        |world, _, _| {
            let line = group_line(world)?;
            let sum = summary(world)?;
            expect!(
                line == "bun test cart-1" || sum == "Ran 1 command",
                "the group is {}",
                describe(world)
            );
            let _ = timeline_brick(world)?;
            let shown = brick_texts(world)?;
            expect!(
                !shown.iter().any(|t| t.contains("Preparing workspace")),
                "the phone draws the workspace's preparation: {}",
                shown.join(" | ")
            );
            Ok(())
        },
    );
}

/// `said` is on the phone's screen.
fn on_screen(world: &mut World, said: &str) -> Outcome {
    world.wait_until(
        |world| world.texts().iter().any(|t| t.contains(said)),
        |world| format!("\"{said}\"; the screen says: {}", world.texts().join(" | ")),
    )
}
