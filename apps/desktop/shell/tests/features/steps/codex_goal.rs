//! What the desktop shows of Codex's own goal (providers/codex.feature):
//! `/goal` goes to the MC as the user typed it, and the goal the MC
//! publishes on the thread's provider thread shows above the composer
//! (ThreadNotice) with its state and objective, while the run Codex
//! works toward it in stays Working. A goal the MC refuses fails the
//! turn with its reason over the thread (ThreadErrorBanner). The MC's
//! side is faked as the entities apps/server-ex writes
//! (HalC2.Codex.ThreadRuntime, HalC2.Orchestration.TurnWriter).

use serde_json::{Value, json};

use super::stream::{
    FakeStreams, THREAD, add_item, describe, iso, now, read, role, row_count, set, settle_run,
    start_run,
};
use super::thread_menu::update_row;
use super::usage_limits_command::{dispatched_texts, open_thread_on, send};
use crate::brick::{self, Brick};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const PROVIDER_THREAD: &str = "provider-thread-1";
/// The goal the MC's scenarios set (codex_goals_steps.exs).
const OBJECTIVE: &str = "ship the fix";

#[derive(Default)]
struct Goal {
    input: String,
    sent: String,
    commands_before: usize,
}

fn turn(world: &World) -> Value {
    world.state("turn")
}

fn working(world: &World) -> bool {
    read(world, |t| t.working()).unwrap_or(false) && turn(world)["running"] == json!(true)
}

/// The notices over and above the composer as ThreadView stacks them.
fn notices(world: &mut World) -> Outcome<Brick> {
    if world.part::<brick::Shown>().0.is_none() {
        Brick::show(
            world,
            "import QtQuick\nimport QtQuick.Layouts\nimport HalC2.Bricks\n\
             ColumnLayout {\n  spacing: 4\n\
               ThreadErrorBanner { Layout.fillWidth: true }\n\
               ThreadNotice { Layout.fillWidth: true }\n\
               NoticeStackPeek { Layout.fillWidth: true }\n\
               Item { Layout.fillHeight: true }\n}\n",
            820.0,
            400.0,
        )?;
    }
    brick::shown(world)
}

/// The goal as drawn above the composer: its title and objective, or
/// None when no goal shows.
fn goal_drawn(world: &World, view: &Brick) -> Option<(String, String)> {
    let notice = view.find(world, "threadNotice").ok().flatten()?;
    if !view.flag(world, notice, "visible") || !view.flag(world, notice, "goalShown") {
        return None;
    }
    let label = |name: &str| {
        view.find(world, name)
            .ok()
            .flatten()
            .map(|item| view.text_of(world, item, "text"))
            .unwrap_or_default()
    };
    Some((label("threadNoticeTitle"), label("threadNoticeDescription")))
}

fn goal_seen(world: &World, view: &Brick) -> String {
    format!(
        "the notice draws {:?}; the timeline's goal is {}; noticeStack is {}; threadNotice is {}",
        goal_drawn(world, view),
        read(world, |t| show(&Value::Object(t.goal()))).unwrap_or_default(),
        show(&world.state("noticeStack")),
        show(&world.state("threadNotice")),
    )
}

/// Waits for the goal `title` with `objective` to show, or no goal when
/// `title` is None.
fn goal_shows(world: &mut World, title: Option<&str>, objective: &str) -> Outcome {
    let view = notices(world)?;
    let wanted = title.map(|title| (title.to_owned(), objective.to_owned()));
    let what = match title {
        Some(title) => format!("\"{title}\" with \"{objective}\""),
        None => "no goal".to_owned(),
    };
    world.wait_for_with(
        move |w| goal_drawn(w, &view) == wanted,
        move |w| format!("the thread to show {what}; {}", goal_seen(w, &view)),
    )
}

/// The provider thread's goal, as the MC publishes it.
fn set_goal(world: &mut World, objective: &str, status: Option<&str>) -> Outcome {
    let goal = match status {
        Some(status) => json!({"objective": objective, "status": status, "tokensUsed": 0,
                               "tokenBudget": null, "timeUsedSeconds": 0}),
        None => Value::Null,
    };
    set(
        world,
        "provider-thread",
        PROVIDER_THREAD,
        json!({"id": PROVIDER_THREAD, "appThreadId": THREAD, "providerInstanceId": "codex",
               "status": "idle", "goal": goal, "updatedAt": iso(now())}),
    )
}

/// The run the MC starts for `message`, as the thread's row and stream
/// say it.
fn begin_run(world: &mut World, message: &str) -> Outcome<String> {
    let run = start_run(world, 0, "running")?;
    let id = format!("message:{run}");
    set(world, "turn-item", &id, json!({"text": message}))?;
    update_row(world, THREAD, |row| {
        row.insert("activeRunId".into(), json!(run));
        row.insert("latestRunId".into(), json!(run));
        row.insert("status".into(), json!("running"));
    })?;
    world.wait_for_with(working, |w| {
        format!("the thread to be Working; {}", describe(w))
    })?;
    Ok(run)
}

fn end_run(world: &mut World, status: &str, failure: Option<&str>) -> Outcome {
    settle_run(world, status, 30)?;
    if let Some(failure) = failure {
        let run = world.mc.part::<FakeStreams>().run.clone();
        set(world, "run", &run, json!({"failure": failure}))?;
    }
    update_row(world, THREAD, |row| {
        row.insert("activeRunId".into(), Value::Null);
        row.insert("status".into(), json!(status));
        if let Some(failure) = failure {
            row.insert("lastError".into(), json!(failure));
        }
    })?;
    world.wait_for_with(
        |w| !working(w),
        |w| format!("the run to end; {}", describe(w)),
    )
}

/// The user messages the timeline shows, in order.
fn asked(world: &World) -> Vec<String> {
    let rows = row_count(world).unwrap_or(0);
    (0..rows)
        .filter(|row| {
            role(world, *row, "kind") == "message" && role(world, *row, "author") == "user"
        })
        .map(|row| text(&role(world, row, "text")))
        .collect()
}

fn shows_text(world: &World, wanted: &str) -> bool {
    let rows = row_count(world).unwrap_or(0);
    (0..rows).any(|row| text(&role(world, row, "text")).contains(wanted))
}

/// Sends `message` from the composer and waits for the MC to be sent it
/// as typed: `/goal` is the MC's to run, not the client's.
fn send_to_mc(world: &mut World, message: &str) -> Outcome {
    let before = dispatched_texts(world).len();
    send(world, message)?;
    let wanted = message.to_owned();
    world.wait_for_with(
        move |w| dispatched_texts(w).len() > before,
        |w| format!("the message; the MC has {}", w.describe_commands()),
    )?;
    let sent = dispatched_texts(world).pop().unwrap_or_default();
    expect!(
        sent == wanted,
        "the MC was sent {} characters, not the {} typed",
        sent.chars().count(),
        wanted.chars().count()
    );
    world.part::<Goal>().sent = sent;
    Ok(())
}

/// A Codex thread whose provider thread already has `status` goal.
fn codex_thread(world: &mut World, status: Option<&str>, objective: &str) -> Outcome {
    open_thread_on(world, "codex", "gpt-5")?;
    set_goal(world, objective, status)?;
    let title = status.map(title_of);
    goal_shows(world, title, objective)
}

fn title_of(status: &str) -> &'static str {
    match status {
        "active" => "Goal active",
        "paused" => "Goal paused",
        "complete" => "Goal complete",
        _ => "Goal",
    }
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the user sends {Q} in a Codex thread"),
        |world, c, _| {
            let input = c[0].clone();
            // The goal the MC's scenario starts from for each command.
            let seeded = match input.as_str() {
                "/goal pause" => Some("active"),
                "/goal resume" | "/goal clear" | "/goal" => Some("paused"),
                _ => None,
            };
            codex_thread(world, seeded, OBJECTIVE)?;
            world.part::<Goal>().input = input.clone();
            send_to_mc(world, &input)?;
            begin_run(world, &input).map(drop)
        },
    );
    steps.step("the thread uses Codex's goal for it", |world, _, _| {
        let input = world.part::<Goal>().input.clone();
        match input.as_str() {
            // Setting or resuming it starts Codex working toward it.
            "/goal resume" => {
                set_goal(world, OBJECTIVE, Some("active"))?;
                goal_shows(world, Some("Goal active"), OBJECTIVE)
            }
            "/goal pause" => {
                set_goal(world, OBJECTIVE, Some("paused"))?;
                end_run(world, "completed", None)?;
                goal_shows(world, Some("Goal paused"), OBJECTIVE)
            }
            "/goal clear" => {
                set_goal(world, OBJECTIVE, None)?;
                end_run(world, "completed", None)?;
                goal_shows(world, None, "")
            }
            "/goal" => {
                add_item(
                    world,
                    "assistant_message",
                    json!({"text": format!("Goal paused: {OBJECTIVE}")}),
                )?;
                end_run(world, "completed", None)?;
                goal_shows(world, Some("Goal paused"), OBJECTIVE)?;
                expect!(
                    shows_text(world, &format!("Goal paused: {OBJECTIVE}")),
                    "the answer is not shown: {}",
                    describe(world)
                );
                Ok(())
            }
            input => match input.strip_prefix("/goal ") {
                Some(objective) => {
                    set_goal(world, objective, Some("active"))?;
                    goal_shows(world, Some("Goal active"), objective)
                }
                None => fail!("not a /goal command: {input}"),
            },
        }
    });
    steps.step(
        "while a goal is active, Codex's follow-up turns stay in the same run and the thread stays Working",
        |world, _, _| {
            let input = world.part::<Goal>().input.clone();
            let continues = input == "/goal resume"
                || (input.starts_with("/goal ")
                    && !["/goal pause", "/goal clear"].contains(&input.as_str()));
            if !continues {
                expect!(
                    !working(world) && asked(world).len() == 1,
                    "the thread asked {:?}; {}",
                    asked(world),
                    describe(world)
                );
                return Ok(());
            }
            let objective = input.strip_prefix("/goal ").unwrap_or(OBJECTIVE);
            let objective = if objective == "resume" {
                OBJECTIVE
            } else {
                objective
            };
            // Codex starts a turn of its own for the goal after each one ends:
            // the same run, which nothing ends in between.
            let run = world.mc.part::<FakeStreams>().run.clone();
            for n in 1..=2 {
                add_item(
                    world,
                    "assistant_message",
                    json!({"text": format!("Working toward the goal ({n})")}),
                )?;
                world.sync()?;
                let shown = format!("Working toward the goal ({n})");
                expect!(
                    shows_text(world, &shown)
                        && working(world)
                        && world.mc.part::<FakeStreams>().run == run,
                    "between the goal's turns the thread shows {}; the turn is {}",
                    describe(world),
                    show(&turn(world))
                );
                goal_shows(world, Some("Goal active"), objective)?;
            }
            expect!(
                asked(world) == vec![input.clone()],
                "the follow-up turns read as messages: {:?}",
                asked(world)
            );
            // The last turn completes the goal and with it the run.
            set_goal(world, objective, Some("complete"))?;
            end_run(world, "completed", None)?;
            goal_shows(world, Some("Goal complete"), objective)
        },
    );

    steps.step("a Codex thread is working toward a goal", |world, _, _| {
        codex_thread(world, Some("active"), OBJECTIVE)?;
        begin_run(world, &format!("/goal {OBJECTIVE}"))?;
        add_item(
            world,
            "assistant_message",
            json!({"text": "Working toward the goal (1)"}),
        )
        .map(drop)
    });
    steps.step(
        "the run ends and Codex does not continue the goal within five seconds",
        |world, _, _| {
            // The MC pauses the goal as the run ends (HalC2.Codex.ThreadRuntime).
            set_goal(world, OBJECTIVE, Some("paused"))?;
            end_run(world, "completed", None)
        },
    );
    steps.step("the goal shows as paused", |world, _, _| {
        goal_shows(world, Some("Goal paused"), OBJECTIVE)?;
        expect!(
            !working(world),
            "the thread is still Working: {}",
            show(&turn(world))
        );
        Ok(())
    });
    steps.step(
        "a turn Codex starts for it later is stopped",
        |world, _, _| {
            // The MC stops the turn without recording a run: the thread stays
            // as it was, and the client asks nothing of the MC on its own.
            world.part::<Goal>().commands_before = world.mc.commands.len();
            let runs = world.mc.part::<FakeStreams>().ordinal;
            world.sync()?;
            goal_shows(world, Some("Goal paused"), OBJECTIVE)?;
            let before = world.part::<Goal>().commands_before;
            expect!(
                !working(world)
                    && world.mc.part::<FakeStreams>().ordinal == runs
                    && world.mc.commands.len() == before,
                "the thread is {}; the client sent {}",
                show(&turn(world)),
                world.describe_commands()
            );
            Ok(())
        },
    );

    steps.step(
        &format!("a Codex thread is working toward {Q}"),
        |world, c, _| codex_thread(world, Some("active"), &c[0]),
    );
    steps.step(
        &format!(r#"the user sends {Q} with an objective of ([\d,]+) characters"#),
        |world, c, _| {
            let count: usize = c[1].replace(',', "").parse().unwrap_or(0);
            // Counted as Codex counts them: characters, not bytes.
            let message = format!("{} {}", c[0], "é".repeat(count));
            send_to_mc(world, &message)?;
            begin_run(world, &message).map(drop)
        },
    );
    steps.step(
        r"the turn fails saying the objective has ([\d,]+) characters and must be at most ([\d,]+)",
        |world, c, _| {
            // HalC2.Codex.Goals.check's refusal, the run's failure and the
            // thread's last error.
            let message = format!(
                "The goal objective has {} characters; Codex takes at most {}. \
                 Shorten it and send /goal again. The current goal was not changed.",
                c[0], c[1]
            );
            end_run(world, "failed", Some(&message))?;
            let view = notices(world)?;
            let (count, max) = (format!("{} characters", c[0]), format!("at most {}", c[1]));
            world.wait_for_with(
                move |w| {
                    let shown = view
                        .find_visible(w, "threadErrorMessage")
                        .ok()
                        .flatten()
                        .map(|m| view.text_of(w, m, "text"))
                        .unwrap_or_default();
                    shown.contains(&count) && shown.contains(&max)
                },
                |w| {
                    format!(
                        "the refusal over the thread; threadError is {}",
                        show(&w.state("threadError"))
                    )
                },
            )
        },
    );
    steps.step("the message stays in the thread", |world, _, _| {
        let sent = world.part::<Goal>().sent.clone();
        expect!(
            asked(world).contains(&sent),
            "the thread no longer shows the message it was sent; {}",
            describe(world)
        );
        Ok(())
    });
    steps.step(
        &format!("the thread is still working toward {Q}"),
        |world, c, _| {
            // The thread still holds the goal while the refusal is in front;
            // once the user has read and dismissed it, the goal shows.
            let held = read(world, |t| t.goal())?;
            expect!(
                held.get("status") == Some(&json!("active"))
                    && held.get("objective") == Some(&json!(c[0])),
                "the thread's goal is {}",
                show(&Value::Object(held))
            );
            notices(world)?.click(world, "threadErrorDismiss")?;
            goal_shows(world, Some("Goal active"), &c[0])
        },
    );
}
