//! A stopped turn's Resume, a turn start that storage held up, and the run
//! clock across a steer (mc/orchestration/runs.feature, @shared): what the
//! client offers and sends, and what it shows of the entities the MC writes
//! (apps/server-ex HalC2.Orchestration), faked here.

use hal_c2_shell::commands::Commands;
use serde_json::{Value, json};

use super::stream::{
    FakeStreams, PROJECT, add_item, describe, iso, look_at_thread, now, role, row_count, set,
    settle_run, start_run,
};
use super::thread_menu::update_row;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

/// What the MC answers a Resume of a request its provider had accepted.
const CANNOT_RESUME: &str =
    "This provider cannot resume without a new message. Send a message to continue.";
/// The request every faked run was asked with (`start_run`).
const REQUEST: &str = "Add a tax line to the cart";
const DRAFT: &str = "Check the totals too";

#[derive(Default)]
struct Resume {
    stopped: String,
    asked: usize,
    markers: usize,
    commands_before: usize,
}

fn turn(world: &World) -> Value {
    world.state("turn")
}

/// Whether the palette's and Thread menu's Resume (thread.resume) can run.
fn resume_enabled(world: &World) -> bool {
    Commands::of(world.engine())
        .rows()
        .into_iter()
        .any(|row| row.command == "thread.resume" && row.enabled)
}

fn thread(world: &mut World) -> String {
    world.mc.part::<FakeStreams>().thread.clone()
}

fn thread_key(world: &mut World) -> String {
    let fake = world.mc.part::<FakeStreams>();
    format!("{}:{}", fake.environment, fake.thread)
}

fn draft(world: &World) -> String {
    text(&world.state("composer")["text"])
}

fn rows_where(world: &World, matches: impl Fn(usize) -> bool) -> usize {
    let rows = row_count(world).unwrap_or(0);
    (0..rows).filter(|row| matches(*row)).count()
}

fn user_messages(world: &World) -> usize {
    rows_where(world, |row| {
        role(world, row, "kind") == "message" && role(world, row, "author") == "user"
    })
}

fn working(world: &World) -> bool {
    super::stream::read(world, |t| t.working()).unwrap_or(false)
}

/// A run of the thread, `since` seconds old and in `status`, that the
/// thread is busy with.
fn begin(world: &mut World, since: i64, status: &str) -> Outcome<String> {
    let run = start_run(world, since, status)?;
    let id = thread(world);
    update_row(world, &id, |row| {
        row.insert("activeRunId".into(), json!(run));
        row.insert("latestRunId".into(), json!(run));
    })?;
    Ok(run)
}

/// The thread's turn, which the user stopped: Resume is offered for it.
fn stopped(world: &mut World) -> Outcome {
    let run = begin(world, 60, "running")?;
    settle_run(world, "interrupted", 5)?;
    let id = thread(world);
    update_row(world, &id, |row| {
        row.insert("activeRunId".into(), Value::Null);
    })?;
    world.wait_for_with(
        |w| turn(w)["resumable"] == json!(run),
        |w| format!("Resume to be offered; the turn is {}", show(&turn(w))),
    )?;
    expect!(
        resume_enabled(world),
        "the palette and menu cannot resume the stopped turn"
    );
    let asked = user_messages(world);
    let markers = interruption_markers(world);
    let resume = world.part::<Resume>();
    resume.stopped = run;
    resume.asked = asked;
    resume.markers = markers;
    Ok(())
}

/// The rows that say a turn was cut off, which a native resume must not
/// add to (providers/claude.feature, upstream #36526).
fn interruption_markers(world: &World) -> usize {
    rows_where(world, |row| {
        let title = text(&role(world, row, "title")).to_lowercase();
        let shown = text(&role(world, row, "text"));
        title == "you stopped this response"
            || title.contains("interrupted")
            || shown.contains("[Request interrupted")
    })
}

/// The Resume the client sent, once the MC has it.
fn sent_resume(world: &mut World) -> Outcome<Value> {
    let before = world.part::<Resume>().commands_before;
    let found = |w: &World| {
        w.mc.commands
            .iter()
            .skip(before)
            .find(|command| !command["manualContinuationOfRunId"].is_null())
            .cloned()
    };
    world.wait_for_with(
        |w| found(w).is_some(),
        |w| format!("the Resume; the MC was sent {}", w.describe_commands()),
    )?;
    let Some(command) = found(world) else {
        fail!("the Resume is gone");
    };
    Ok(command)
}

/// The run that failed to start, as the MC records it once storage is back:
/// one error item, the run failed, the thread released.
fn failed_to_start(world: &mut World) -> Outcome {
    add_item(
        world,
        "error",
        json!({"status": "failed", "title": "Turn failed to start",
               "failure": {"class": "provider_error", "code": "turn_start_failed",
                           "message": "database is locked", "retryable": true}}),
    )?;
    settle_run(world, "failed", 5)?;
    let id = thread(world);
    update_row(world, &id, |row| {
        row.insert("activeRunId".into(), Value::Null);
    })
}

fn failed_rows(world: &World, title: &str) -> usize {
    rows_where(world, |row| text(&role(world, row, "title")) == title)
}

/// Whether the thread has let go of its turn: nothing running or starting.
fn released(world: &World) -> bool {
    !working(world) && turn(world)["running"] != json!(true)
}

fn queued(world: &World) -> Vec<String> {
    turn(world)["queue"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|entry| text(&entry["text"]))
        .collect()
}

pub fn register(steps: &mut Steps) {
    // Resume (upstream #36526).
    steps.step(
        "a stopped thread has no unsent request and its provider lacks native resume",
        |world, _, _| {
            stopped(world)?;
            world
                .mc
                .refusals
                .insert("message.dispatch".into(), CANNOT_RESUME.into());
            Ok(())
        },
    );
    steps.step(
        "a provider never accepted the request before the user stopped the turn",
        |world, _, _| {
            stopped(world)?;
            let key = thread_key(world);
            world.dispatch(
                "composer.text.set",
                json!({"target": key, "text": DRAFT, "cursor": DRAFT.encode_utf16().count()}),
            )?;
            expect!(
                draft(world) == DRAFT,
                "the draft reads \"{}\"",
                draft(world)
            );
            Ok(())
        },
    );
    steps.step("the user chooses Resume", |world, _, _| {
        world.part::<Resume>().commands_before = world.mc.commands.len();
        // As the palette and the Thread menu run it.
        expect!(
            Commands::of(world.engine()).run(world.engine(), "thread.resume"),
            "there is no thread.resume command"
        );
        world.sync()?;
        sent_resume(world)?;
        if world.mc.refusals.contains_key("message.dispatch") {
            return Ok(());
        }
        // As the MC sends the unsent request again: a message with its
        // text, shown as "Resumed thread", that starts a new run.
        let stopped = world.part::<Resume>().stopped.clone();
        let run = start_run(world, 0, "running")?;
        let message = format!("message:{run}");
        set(
            world,
            "turn-item",
            &message,
            json!({"type": "notification", "summary": "Resumed thread",
                   "source": {"kind": "system"}, "outcome": "updated"}),
        )?;
        set(
            world,
            "message",
            &message,
            json!({"id": message, "role": "user", "text": REQUEST, "resumedRunId": stopped}),
        )?;
        let id = thread(world);
        update_row(world, &id, |row| {
            row.insert("activeRunId".into(), json!(run));
            row.insert("latestRunId".into(), json!(run));
        })
    });
    steps.step(
        "the user sees why resume is unavailable and no message is added",
        |world, _, _| {
            let stopped = world.part::<Resume>().stopped.clone();
            let command = sent_resume(world)?;
            expect!(
                command["type"] == "message.dispatch"
                    && command["manualContinuationOfRunId"] == json!(stopped)
                    && command["text"] == "",
                "the client sent {}",
                show(&command)
            );
            let told = |w: &World| {
                w.state("toasts")["items"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|toast| text(&toast["description"]).contains(CANNOT_RESUME))
            };
            world.wait_for_with(told, |w| {
                format!("the reason; the toasts are {}", show(&w.state("toasts")))
            })?;
            let asked = world.part::<Resume>().asked;
            expect!(
                user_messages(world) == asked
                    && turn(world)["running"] != json!(true)
                    && turn(world)["resumable"] == json!(stopped),
                "the thread shows {}; the turn is {}",
                describe(world),
                show(&turn(world))
            );
            Ok(())
        },
    );
    steps.step(
        "the composer retains the original request and the provider receives it",
        |world, _, _| {
            let stopped = world.part::<Resume>().stopped.clone();
            let command = sent_resume(world)?;
            expect!(
                command["manualContinuationOfRunId"] == json!(stopped)
                    && command["text"] == ""
                    && command["dispatchMode"]["type"] == "start_immediately",
                "the client sent {}",
                show(&command)
            );
            world.wait_for_with(
                |w| {
                    turn(w)["running"] == json!(true)
                        && rows_where(w, |row| text(&role(w, row, "title")) == "Resumed thread")
                            == 1
                },
                |w| {
                    format!(
                        "the resumed run; the thread shows {}; the turn is {}",
                        describe(w),
                        show(&turn(w))
                    )
                },
            )?;
            expect!(
                draft(world) == DRAFT && turn(world)["resumable"] == "" && !resume_enabled(world),
                "the draft reads \"{}\"; the turn is {}",
                draft(world),
                show(&turn(world))
            );
            Ok(())
        },
    );

    // Claude's own resume, which continues the accepted request from the
    // history it already has (providers/claude.feature, upstream #36526).
    steps.step(
        "the user resumes an interrupted Claude turn whose input was accepted",
        |world, _, _| {
            look_at_thread(world, PROJECT)?;
            stopped(world)?;
            world.part::<Resume>().commands_before = world.mc.commands.len();
            expect!(
                Commands::of(world.engine()).run(world.engine(), "thread.resume"),
                "there is no thread.resume command"
            );
            world.sync()?;
            sent_resume(world)?;
            // Claude resumes the run it already accepted: the MC starts a
            // replacement run and says so, and writes no user message.
            let stopped = world.part::<Resume>().stopped.clone();
            let ordinal = {
                let fake = world.mc.part::<FakeStreams>();
                fake.ordinal += 1;
                fake.ordinal
            };
            let next = format!("run-{ordinal}");
            set(
                world,
                "run",
                &next,
                json!({"id": next, "ordinal": ordinal, "status": "running",
                       "requestedAt": iso(now()), "startedAt": iso(now()),
                       "manualContinuationOfRunId": stopped}),
            )?;
            world.mc.part::<FakeStreams>().run = next.clone();
            add_item(
                world,
                "notification",
                json!({"summary": "Resumed thread", "source": {"kind": "system"},
                       "outcome": "updated"}),
            )?;
            let id = thread(world);
            update_row(world, &id, |row| {
                row.insert("activeRunId".into(), json!(next));
                row.insert("latestRunId".into(), json!(next));
            })
        },
    );
    steps.step(
        "Claude continues from the last valid history entry without interruption markers or another user message",
        |world, _, _| {
            let stopped = world.part::<Resume>().stopped.clone();
            let command = sent_resume(world)?;
            expect!(
                command["type"] == "message.dispatch"
                    && command["manualContinuationOfRunId"] == json!(stopped)
                    && command["text"] == "",
                "the client sent {}",
                show(&command)
            );
            world.wait_for_with(
                |w| {
                    turn(w)["running"] == json!(true)
                        && rows_where(w, |row| text(&role(w, row, "title")) == "Resumed thread")
                            == 1
                },
                |w| {
                    format!(
                        "the resumed run; the thread shows {}; the turn is {}",
                        describe(w),
                        show(&turn(w))
                    )
                },
            )?;
            let (asked, markers) = {
                let resume = world.part::<Resume>();
                (resume.asked, resume.markers)
            };
            expect!(
                user_messages(world) == asked,
                "the resume added a user message; the thread shows {}",
                describe(world)
            );
            expect!(
                interruption_markers(world) == markers,
                "the resumed turn is marked interrupted; the thread shows {}",
                describe(world)
            );
            expect!(
                turn(world)["resumable"] == "" && !resume_enabled(world),
                "the turn is {}",
                show(&turn(world))
            );
            Ok(())
        },
    );

    // A turn start that storage held up (upstream #36635, #14424).
    steps.step(
        "a database lock prevented recording the outcome of a failed turn start",
        |world, _, _| {
            begin(world, 10, "starting")?;
            world.wait_for("the thread to be starting", working)
        },
    );
    steps.step("the lock clears", |world, _, _| failed_to_start(world));
    steps.step(
        &format!("the MC can retry or report failure and the thread leaves {Q}"),
        |world, _, _| {
            world.wait_for_with(released, |w| {
                format!(
                    "the thread to let go; it shows {}; the turn is {}",
                    describe(w),
                    show(&turn(w))
                )
            })?;
            expect!(
                failed_rows(world, "Turn failed to start") == 1,
                "the thread shows {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the MC exhausted its attempts to start a turn while storage was unavailable",
        |world, _, _| {
            begin(world, 10, "starting")?;
            // A follow-up the user queued behind it.
            let message = "message-queued".to_owned();
            set(
                world,
                "message",
                &message,
                json!({"id": message, "role": "user", "text": "Then the totals"}),
            )?;
            let ordinal = {
                let fake = world.mc.part::<FakeStreams>();
                fake.ordinal += 1;
                fake.ordinal
            };
            set(
                world,
                "run",
                "run-queued",
                json!({"id": "run-queued", "ordinal": ordinal, "status": "queued",
                       "queuePosition": 1, "userMessageId": message}),
            )?;
            world.wait_for_with(
                |w| working(w) && queued(w) == ["Then the totals"],
                |w| format!("the queued turn; the turn is {}", show(&turn(w))),
            )
        },
    );
    steps.step("storage recovers", |world, _, _| failed_to_start(world));
    steps.step(&format!("the thread shows {Q} once"), |world, c, _| {
        world.wait_for_with(
            |w| !working(w) && failed_rows(w, &c[0]) > 0,
            |w| format!("the failure; the thread shows {}", describe(w)),
        )?;
        expect!(
            failed_rows(world, &c[0]) == 1,
            "the thread shows {}",
            describe(world)
        );
        Ok(())
    });
    steps.step("the next queued message can run", |world, _, _| {
        // The MC starts the queued run on the released thread.
        set(
            world,
            "run",
            "run-queued",
            json!({"status": "running", "queuePosition": null,
                   "startedAt": iso(now()), "requestedAt": iso(now())}),
        )?;
        let id = thread(world);
        update_row(world, &id, |row| {
            row.insert("activeRunId".into(), json!("run-queued"));
            row.insert("latestRunId".into(), json!("run-queued"));
        })?;
        world.wait_for_with(
            |w| working(w) && queued(w).is_empty() && turn(w)["running"] == json!(true),
            |w| format!("the queued turn to run; the turn is {}", show(&turn(w))),
        )?;
        set(world, "run", "run-queued", json!({"status": "completed"}))?;
        update_row(world, &id, |row| {
            row.insert("activeRunId".into(), Value::Null);
        })?;
        world.wait_for_with(released, |w| {
            format!("the queued turn to finish; the turn is {}", show(&turn(w)))
        })?;
        expect!(
            failed_rows(world, "Turn failed to start") == 1,
            "the thread shows {}",
            describe(world)
        );
        Ok(())
    });

    // The run clock across a steer (upstream #31640).
    steps.step("a run started five minutes ago", |world, _, _| {
        begin(world, 300, "running")?;
        Ok(())
    });
    steps.step("a steer starts a replacement attempt", |world, _, _| {
        let (old, started, ordinal) = {
            let fake = world.mc.part::<FakeStreams>();
            fake.ordinal += 1;
            (fake.run.clone(), fake.run_started, fake.ordinal)
        };
        let Some(started) = started else {
            fail!("the run never started");
        };
        let next = format!("run-{ordinal}");
        // The replacement keeps the run's start; it is asked for now.
        set(
            world,
            "run",
            &next,
            json!({"id": next, "ordinal": ordinal, "status": "running",
                   "requestedAt": iso(now()), "startedAt": iso(started)}),
        )?;
        set(
            world,
            "run",
            &old,
            json!({"status": "interrupted", "steeredByRunId": next,
                   "completedAt": iso(now())}),
        )?;
        world.mc.part::<FakeStreams>().run = next.clone();
        let id = thread(world);
        update_row(world, &id, |row| {
            row.insert("activeRunId".into(), json!(next));
            row.insert("latestRunId".into(), json!(next));
        })
    });
    steps.step(
        "every client counts those five minutes in the run's elapsed time",
        |world, _, _| {
            world.wait_for("the replacement to run", working)?;
            let label = super::stream::read(world, |t| t.working_label())?;
            expect!(
                label.starts_with("Working for 5m"),
                "the thread says \"{label}\""
            );
            Ok(())
        },
    );
}
