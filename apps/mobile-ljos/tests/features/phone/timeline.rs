//! The phone's activity log (features/timeline/tool-calls.feature's @mobile
//! scenarios), mobile-qt's ToolCallSteps: a turn's failure and a usage
//! limit, the rows that stand alone between groups of calls, calls stopped
//! or declined, and delegations. The stream is desktop-ljos's stream.rs; the
//! rows are read from the timeline and from the Timeline brick drawing it
//! (timeline_activity.rs).

use serde_json::{Value, json};

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::phone::thread::shown_thread;
use crate::steps::stream::{
    THREAD, add_command, add_item, describe, look, now, role, set, settle_run, start_run,
};
use crate::steps::timeline::{last_row_of, rows_of};
use crate::steps::timeline_activity::{
    drawn, draws, entries, finish_turn, hal_c2_call, last_call, open_fold, timeline_brick,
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
}

/// `said` is on the phone's screen.
fn on_screen(world: &mut World, said: &str) -> Outcome {
    world.wait_until(
        |world| world.texts().iter().any(|t| t.contains(said)),
        |world| format!("\"{said}\"; the screen says: {}", world.texts().join(" | ")),
    )
}
