//! The phone twist of the composer (mobile-qt's ComposerPhoneSteps): a
//! usage limit over the composer, a held queue of the agent's own wakes,
//! sending during a turn by a long press, dictation, the caret and the
//! keyboard, the @ menu, a refused send and attachments by touch. The
//! composer's own steps are composer.rs's; these reuse its helpers.

use std::io::Cursor;

use base64::Engine as _;
use ljos::item::TouchPhase;
use ljos::prelude::{ObjectId, Value};
use serde_json::{Value as Json, json};

use crate::harness::{Failure, Outcome, Q, Steps, show, text};
use crate::phone::composer::{
    commands_of, composer, flag_of, input_text, screen_texts, thread_id, turn, type_message,
    update_row, working_run, write_follow_up,
};
use crate::phone::terminal::{finger, hold, toast_says};
use crate::phone::thread::{editor, have_thread};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::composer_attach::FakeFileUploads;
use crate::steps::stream::{self, FakeStreams};
use crate::world::World;
use crate::{expect, fail};

const NOW: &str = "2026-09-23T10:00:00Z";

/// The fewest excerpts of 64,000 control characters over the 16,000,000 a
/// message's context can be as JSON, which writes each as six.
const OVERFLOWING_EXCERPTS: usize = 42;

/// What these steps carry from one step to the next (a World part).
#[derive(Default)]
struct PhoneComposing {
    /// The latest message seeded for the keyboard step.
    latest: String,
    /// The held run carrying the delegated task's result.
    wake_run: String,
    /// How many `queue.resume` the MC had when the wake was held.
    resumes_before: usize,
    /// How many uploads the MC had stored before the retry.
    stored_before: usize,
}

pub(crate) fn number(world: &World, item: ObjectId, name: &str) -> f64 {
    world.read(item, name).to_number()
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
        other => fail!("no point for the item: {other:?}"),
    }
}

/// Where `item`'s top-left corner is in the window.
pub(crate) fn scene_y(world: &World, item: ObjectId) -> Outcome<f64> {
    match world.engine().invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::from(0.0), Value::from(0.0)],
    ) {
        Ok(Value::Point(point)) => Ok(point.y),
        other => fail!("no point for the item: {other:?}"),
    }
}

/// The restart the MC was sent for `run` of `thread`, if any.
fn restart_of(world: &World, thread: &str, run: &str) -> Option<Json> {
    world
        .mc
        .commands
        .iter()
        .find(|command| {
            command["type"] == "message.dispatch"
                && command["deliveryIntent"] == "restart"
                && command["dispatchMode"]["type"] == "restart_active"
                && text(&command["dispatchMode"]["targetRunId"]) == run
                && text(&command["threadId"]) == thread
        })
        .cloned()
}

/// A run's status as the phone's timeline holds it.
fn run_status(world: &World, run: &str) -> String {
    stream::read(world, |timeline| {
        timeline
            .entities("run")
            .get(run)
            .map(|entity| text(entity.get("status").unwrap_or(&Json::Null)))
            .unwrap_or_default()
    })
    .unwrap_or_default()
}

fn dispatches(world: &mut World) -> Outcome<Vec<Json>> {
    commands_of(world, "message.dispatch")
}

fn attachments(world: &World) -> Vec<Json> {
    composer(world)["attachments"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn attachment(world: &World, name: &str) -> Json {
    attachments(world)
        .into_iter()
        .find(|entry| entry["name"] == name)
        .unwrap_or(Json::Null)
}

fn photo_base64() -> Outcome<String> {
    let image = image::RgbImage::from_pixel(8, 6, image::Rgb([139, 0, 139]));
    let mut bytes = Cursor::new(Vec::new());
    image
        .write_to(&mut bytes, image::ImageFormat::Png)
        .map_err(|e| Failure(format!("could not make a photo: {e}")))?;
    Ok(base64::engine::general_purpose::STANDARD.encode(bytes.into_inner()))
}

/// A file on the phone, as picked from its files, attached to the draft.
fn attach_file(world: &mut World, name: &str, bytes: &[u8], mime: &str) -> Outcome {
    let path = world.home_dir().join(name);
    std::fs::write(&path, bytes)
        .map_err(|e| Failure(format!("could not write {}: {e}", path.display())))?;
    world.dispatch(
        "composer.attach",
        json!({"files": [{"name": name, "mimeType": mime, "path": path.to_string_lossy()}]}),
    )?;
    world.sync()
}

/// The user touches the composer, ready to type.
fn touch_input(world: &mut World) -> Outcome<ObjectId> {
    let input = editor(world)?;
    world.wait_until(
        move |w| w.flag(input, "enabled"),
        |_| "the composer to take text".into(),
    )?;
    world.touch_item(input)?;
    Ok(input)
}

pub(crate) fn send_touched(world: &mut World) -> Outcome {
    world.touch("primaryAction")?;
    world.sync()
}

/// A user message of the thread, as delivered long ago.
fn seed_message(world: &mut World, id: &str, typed: &str, at: &str) -> Outcome {
    let (run_ordinal, item_ordinal) = {
        let fake = world.mc.part::<FakeStreams>();
        fake.ordinal += 2;
        (fake.ordinal - 1, fake.ordinal)
    };
    let run = format!("run-for-{id}");
    stream::set(
        world,
        "run",
        &run,
        json!({"id": run, "ordinal": run_ordinal, "status": "completed",
               "requestedAt": at, "startedAt": at, "completedAt": at}),
    )?;
    stream::set(
        world,
        "message",
        id,
        json!({"id": id, "role": "user", "createdBy": "user", "text": typed, "createdAt": at}),
    )?;
    stream::set(
        world,
        "turn-item",
        &format!("item-{id}"),
        json!({"id": format!("item-{id}"), "type": "user_message", "runId": run,
               "ordinal": item_ordinal, "status": "completed", "text": typed, "updatedAt": at}),
    )
}

fn at_minute(n: u32) -> String {
    format!("2026-09-23T{:02}:{:02}:00Z", 9 + n / 60, n % 60)
}

pub(crate) fn visible_text_item(world: &World, wanted: &str) -> Option<ObjectId> {
    world.find_where(|engine, item| {
        matches!(engine.read_by_name(item, "visible"), Value::Bool(true))
            && engine.to_js_string(&engine.read_by_name(item, "text")) == wanted
    })
}

pub fn register(steps: &mut Steps) {
    // ---- A usage limit over the composer (limit_recovery.rs reads the
    // thread row: a failed run whose last error is the limit, and when it
    // resets).
    steps.step(
        "the provider has hit its usage limit for the thread",
        |world, _, _| {
            update_row(
                world,
                json!({"latestRunId": "run-1", "status": "failed", "activityRunStatus": "failed",
                   "lastErrorClass": "usage_limit", "usageLimitResetAt": "2027-01-01T10:00:00Z",
                   "latestRunRequestedAt": NOW, "latestRunStartedAt": NOW,
                   "latestRunCompletedAt": NOW}),
            )
        },
    );
    steps.step("the user is told when the limit resets", |world, _, _| {
        world.wait_until(
            |w| w.find("limitRecovery").is_some(),
            |w| format!("the limit banner; the screen says: {}", screen_texts(w)),
        )?;
        let description = world.item("limitRecoveryDescription")?;
        world.wait_until(
            move |w| w.text_of(description, "text").starts_with("Resets"),
            move |w| {
                format!(
                    "the reset; the banner says {}",
                    w.text_of(description, "text")
                )
            },
        )
    });
    steps.step(
        "the user is offered to snooze the thread until the reset",
        |world, _, _| {
            expect!(
                flag_of(world, "limitRecoverySnooze", "visible"),
                "no snooze is offered"
            );
            Ok(())
        },
    );

    // ---- A held queue carrying only a delegated task's result.
    steps.step(
        "the user stopped a turn while a delegated task result was queued in the thread",
        |world, _, _| {
            let ordinal = {
                let fake = world.mc.part::<FakeStreams>();
                fake.ordinal += 1;
                fake.ordinal
            };
            let run = format!("run-{ordinal}");
            let resumes = commands_of(world, "queue.resume")?.len();
            let part = world.part::<PhoneComposing>();
            part.wake_run = run.clone();
            part.resumes_before = resumes;
            let message = format!("message:{run}");
            stream::set(
                world,
                "message",
                &message,
                json!({"id": message, "role": "user",
                       "text": "<delegated_task_result taskId=\"task:1\" title=\"Tax tests\" status=\"completed\" childThreadId=\"thread-9\">\ndone\n</delegated_task_result>",
                       "createdBy": "system",
                       "delegatedCompletion": {"taskId": "task:1", "status": "completed"},
                       "notification": {"summary": "Tax tests finished", "outcome": "completed"}}),
            )?;
            stream::set(
                world,
                "run",
                &run,
                json!({"id": run, "ordinal": ordinal, "status": "queued", "queuePosition": ordinal,
                       "userMessageId": message, "requestedAt": NOW, "queueHeld": true}),
            )?;
            world.sync()
        },
    );
    steps.step("no message of the user's is queued", |world, _, _| {
        world.wait_until(
            |w| {
                turn(w)["waiting"]
                    .as_array()
                    .is_some_and(|waiting| !waiting.is_empty())
            },
            |w| format!("the wake to wait; the turn is {}", show(&turn(w))),
        )?;
        let queue = turn(world)["queue"].as_array().cloned().unwrap_or_default();
        expect!(
            queue.is_empty(),
            "the user's queue is {}",
            show(&turn(world))
        );
        Ok(())
    });
    steps.step("the composer offers to resume the queue", |world, _, _| {
        world.wait_until(
            |w| flag_of(w, "queueResume", "visible"),
            |w| format!("the resume; the screen says: {}", screen_texts(w)),
        )
    });
    steps.step("the turn carrying the task result starts", |world, _, _| {
        let thread = thread_id(world);
        let (run, before) = {
            let part = world.part::<PhoneComposing>();
            (part.wake_run.clone(), part.resumes_before)
        };
        let resumed = commands_of(world, "queue.resume")?
            .iter()
            .skip(before)
            .any(|command| text(&command["threadId"]) == thread);
        expect!(
            resumed,
            "the MC has no new queue.resume for the thread; it has {}",
            world.describe_commands()
        );
        // The MC lets the wake go and starts its run.
        stream::set(
            world,
            "run",
            &run,
            json!({"status": "running", "queueHeld": false, "startedAt": NOW}),
        )?;
        update_row(world, json!({"activeRunId": run, "latestRunId": run}))?;
        world.wait_until(
            |w| {
                let turn = turn(w);
                let waits = turn["waiting"].as_array().is_some_and(|waiting| {
                    waiting.iter().any(|entry| text(&entry["runId"]) == run)
                });
                run_status(w, &run) == "running"
                    && turn["running"] == true
                    && turn["queueHeld"] != true
                    && !waits
            },
            |w| {
                format!(
                    "{run} running; it is {}, the turn {}",
                    run_status(w, &run),
                    show(&turn(w))
                )
            },
        )
    });

    // ---- Sending during a turn: a provider that cannot steer, and
    // restarting by a long press on the send control.
    steps.step(
        "the agent's provider cannot steer a running turn",
        |world, _, _| {
            stream::set(
                world,
                "provider-session",
                "session-1",
                json!({"id": "session-1", "status": "ready",
                   "capabilities": {"turns": {"supportsActiveSteering": false}}}),
            )?;
            // The running turn is the session's: only the active session
            // speaks for the thread.
            stream::set(
                world,
                "provider-thread",
                "provider-thread-1",
                json!({"id": "provider-thread-1", "providerSessionId": "session-1"}),
            )?;
            let run = working_run(world);
            stream::set(
                world,
                "run",
                &run,
                json!({"providerThreadId": "provider-thread-1"}),
            )?;
            world.sync()
        },
    );
    steps.step("the follow-up setting is (queue|steer)", |world, c, _| {
        write_follow_up(world, &c[0])
    });
    steps.step(
        "the user is not offered another way to send the follow-up",
        |world, _, _| {
            let action = world.item("primaryAction")?;
            expect!(
                !world.flag(action, "sendModesOffered"),
                "the send control still offers other ways"
            );
            // Held well past a long press, watched all the way: nothing
            // opens, and the finger did reach the control.
            let (x, y) = centre(world, action)?;
            let taken = finger(world, TouchPhase::Begin, x, y)?;
            let mut pressed = world.flag(action, "pressed");
            let mut opened = Vec::new();
            for _ in 0..30 {
                world.advance(50)?;
                pressed |= world.flag(action, "pressed");
                for menu in ["sendModeRestart", "sendModeSteer", "sendModeQueue"] {
                    if flag_of(world, menu, "visible") && !opened.contains(&menu) {
                        opened.push(menu);
                    }
                }
            }
            finger(world, TouchPhase::End, x, y)?;
            expect!(
                taken && pressed,
                "the long press never reached the send control"
            );
            expect!(opened.is_empty(), "a long press offered {opened:?}");
            Ok(())
        },
    );
    steps.step(
        &format!("the user sends {Q} to restart the turn"),
        |world, c, _| {
            touch_input(world)?;
            world.type_text(&c[0])?;
            expect!(
                input_text(world) == c[0],
                "the composer reads \"{}\"",
                input_text(world)
            );
            let action = world.item("primaryAction")?;
            hold(
                world,
                action,
                |w| flag_of(w, "sendModeRestart", "visible"),
                "restart way to send",
            )?;
            world.touch("sendModeRestart")?;
            world.sync()
        },
    );
    steps.step(
        "the current turn stops and a new one starts",
        |world, _, _| {
            let thread = thread_id(world);
            let active =
                text(&world.mc.threads.get(&thread).cloned().unwrap_or_default()["activeRunId"]);
            expect!(!active.is_empty(), "the thread has no active run on the MC");
            // The restart names the run the user saw.
            let wanted = (thread.clone(), active.clone());
            world.wait_until(
                move |w| restart_of(w, &wanted.0, &wanted.1).is_some(),
                |w| {
                    format!(
                        "the MC to be told to restart the turn; it has {}",
                        w.describe_commands()
                    )
                },
            )?;
            let restart = restart_of(world, &thread, &active).unwrap_or_default();
            // The MC interrupts that run and starts the restart's own.
            stream::set(
                world,
                "run",
                &active,
                json!({"status": "interrupted", "completedAt": NOW}),
            )?;
            let ordinal = {
                let fake = world.mc.part::<FakeStreams>();
                fake.ordinal += 1;
                fake.ordinal
            };
            let next = format!("run-{ordinal}");
            stream::set(
                world,
                "run",
                &next,
                json!({"id": next, "ordinal": ordinal, "status": "running", "requestedAt": NOW,
                       "startedAt": NOW, "userMessageId": restart["messageId"].clone()}),
            )?;
            world.mc.part::<FakeStreams>().run = next.clone();
            update_row(world, json!({"activeRunId": next, "latestRunId": next}))?;
            world.wait_until(
                |w| {
                    run_status(w, &active) == "interrupted"
                        && run_status(w, &next) == "running"
                        && turn(w)["running"] == true
                        && flag_of(w, "primaryAction", "stopMode")
                },
                |w| {
                    format!(
                        "{active} interrupted and {next} running; they are {} and {}, the turn {}",
                        run_status(w, &active),
                        run_status(w, &next),
                        show(&turn(w))
                    )
                },
            )
        },
    );

    // ---- Dictation lands as the input method's composing text, then its
    // commit.
    steps.step(
        "the user dictated into the draft and dictation has finished",
        |world, _, _| {
            let input = touch_input(world)?;
            expect!(
                world.flag(input, "activeFocus"),
                "the composer did not take the keyboard"
            );
            world.preedit("fix the bug")?;
            world.type_text("fix the bug")?;
            world.sync()?;
            let reads = input_text(world);
            expect!(
                reads == "fix the bug",
                "the dictation landed as \"{reads}\""
            );
            Ok(())
        },
    );
    steps.step(&format!("the draft ends with {Q}"), |world, c, _| {
        let wanted = c[0].clone();
        world.wait_until(
            move |w| text(&composer(w)["text"]).ends_with(&wanted),
            |w| format!("the draft to end so; it is {}", show(&composer(w))),
        )
    });
    steps.surface_step("the message can be sent", |world, _, _| {
        send_touched(world)?;
        world.wait_until(
            |w| {
                w.mc.commands
                    .iter()
                    .any(|command| command["type"] == "message.dispatch")
            },
            |w| {
                format!(
                    "the message to be sent; the MC has {}",
                    w.describe_commands()
                )
            },
        )?;
        let sent = dispatches(world)?;
        // After a retried upload the message goes with its file.
        if world.part::<Scenario>().file == "composer/attachments.feature" {
            expect!(
                sent.len() == 1 && sent[0]["attachments"][0]["name"] == "design.pdf",
                "the MC was sent {}",
                show(&Json::Array(sent))
            );
            return Ok(());
        }
        expect!(
            sent.len() == 1 && text(&sent[0]["text"]).ends_with("and the tests"),
            "the MC was sent {}",
            show(&Json::Array(sent))
        );
        Ok(())
    });

    // ---- The caret stays in view however the prompt is being written.
    steps.step(
        "an Android phone using (FUTO|HeliBoard|Gboard)",
        |_, _, _| {
            // The keyboard's make changes nothing the editor owes the caret.
            Ok(())
        },
    );
    steps.step("a new thread with no project", |world, _, _| {
        world.back()?;
        world.wait_until(
            |w| w.state("route")["kind"] == "home" && w.find("newThread").is_some(),
            |w| format!("the home screen; the screen says: {}", screen_texts(w)),
        )?;
        world.touch("newThread")?;
        world.wait_until(
            |w| w.state("route")["kind"] == "draft",
            |w| format!("a draft; the route is {}", show(&w.state("route"))),
        )?;
        world.item("composer").map(|_| ())
    });
    steps.step(
        "a saved draft reopened from the thread list",
        |world, _, _| {
            type_message(
                world,
                "a draft kept from before, with enough words to matter",
            )?;
            world.wait_until(
                |w| text(&composer(w)["text"]).starts_with("a draft kept"),
                |w| {
                    format!(
                        "the draft to be kept; the composer is {}",
                        show(&composer(w))
                    )
                },
            )?;
            let title = {
                let id = thread_id(world);
                text(&world.mc.threads.get(&id).cloned().unwrap_or_default()["title"])
            };
            world.back()?;
            world.wait_until(
                |w| w.find("homeScreen").is_some(),
                |w| format!("the home screen; the screen says: {}", screen_texts(w)),
            )?;
            crate::phone::thread::open_thread(world, &title)?;
            editor(world)?;
            world.wait_until(
                |w| input_text(w).starts_with("a draft kept"),
                |w| format!("the saved draft; the composer reads \"{}\"", input_text(w)),
            )
        },
    );
    steps.step(
        "the user types until the prompt wraps past the lines the composer shows",
        |world, _, _| {
            let input = touch_input(world)?;
            for _ in 0..24 {
                world.type_text("and then the checkout totals are checked again ")?;
            }
            world.sync()?;
            let scroll = world.item("promptScroll")?;
            let Some(flick) = world.read(scroll, "contentItem").as_object() else {
                fail!("the prompt has no scroller");
            };
            expect!(
                number(world, input, "contentHeight") > number(world, flick, "height"),
                "the prompt fits the lines shown after all"
            );
            Ok(())
        },
    );
    steps.step("the line with the caret stays in view", |world, _, _| {
        let input = world.item("input")?;
        let scroll = world.item("promptScroll")?;
        let Some(flick) = world.read(scroll, "contentItem").as_object() else {
            fail!("the prompt has no scroller");
        };
        let caret = move |w: &World| {
            let rect = w.read(input, "cursorRectangle");
            let y = number(w, input, "y") + rect.member("y").map_or(0.0, |v| v.to_number());
            let height = rect.member("height").map_or(0.0, |v| v.to_number());
            let top = number(w, flick, "contentY");
            (y, height, top, top + number(w, flick, "height"))
        };
        world.wait_until(
            move |w| {
                let (y, height, top, bottom) = caret(w);
                y >= top - 1.0 && y + height <= bottom + 1.0
            },
            move |w| {
                let (y, _, top, bottom) = caret(w);
                format!("the caret at {y} in view {top}..{bottom}")
            },
        )
    });

    // ---- The keyboard up: offscreen there is none to rise, and Android may
    // instead resize the window for it; the window shrunk to the room above
    // the keyboard is that shape.
    steps.step("the user starts typing a message", |world, _, _| {
        seed_message(world, "latest-1", "the latest word on it", &at_minute(1))?;
        world.part::<PhoneComposing>().latest = "the latest word on it".into();
        type_message(world, "and one more thing")?;
        world.resize(412.0, 480.0)?;
        world.sync()
    });
    steps.step(
        "the message being written stays visible above the keyboard",
        |world, _, _| {
            let input = world.item("input")?;
            let top = scene_y(world, input)?;
            let bottom = top + number(world, input, "height");
            expect!(
                world.flag(input, "visible") && top >= 0.0 && bottom <= 480.0,
                "the composer sits at {top}..{bottom} of 480"
            );
            expect!(
                input_text(world) == "and one more thing",
                "the draft reads \"{}\"",
                input_text(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the latest messages stay visible above the composer",
        |world, _, _| {
            let latest = world.part::<PhoneComposing>().latest.clone();
            // Read together, once the layout settles: the message is inside
            // the history's viewport and ends above the composer.
            let wanted = latest.clone();
            let placed = move |w: &World| -> Option<(f64, f64, f64, f64)> {
                let item = visible_text_item(w, &wanted)?;
                let history = w.find("timelineRows")?;
                let composer = w.find("composer")?;
                let top = scene_y(w, item).ok()?;
                let bottom = top + number(w, item, "height");
                Some((
                    top,
                    bottom,
                    scene_y(w, history).ok()?,
                    scene_y(w, composer).ok()?,
                ))
            };
            let inside = |(top, bottom, history, composer): (f64, f64, f64, f64)| {
                bottom > top && top >= history - 1.0 && bottom <= composer + 1.0
            };
            let check = placed.clone();
            world.wait_until(
                move |w| check(w).is_some_and(inside),
                move |w| match placed(w) {
                    Some((top, bottom, history, composer)) => format!(
                        "the latest message at {top}..{bottom} inside the history from {history} \
                         and above the composer at {composer}"
                    ),
                    None => format!("the latest message; the screen says: {}", screen_texts(w)),
                },
            )
        },
    );

    // ---- Another thread carried as context from the @ menu.
    steps.step(
        &format!("the user chooses {Q} after typing \"@\" in the composer"),
        |world, c, _| {
            have_thread(world, &c[0]);
            touch_input(world)?;
            world.type_text("@")?;
            let label = c[0].clone();
            world.wait_until(
                move |w| {
                    composer(w)["suggestions"]
                        .as_array()
                        .is_some_and(|list| list.iter().any(|entry| text(&entry["label"]) == label))
                },
                |w| {
                    format!(
                        "the suggestion; they are {}",
                        show(&composer(w)["suggestions"])
                    )
                },
            )?;
            // The row the list shows for it, touched as a finger does.
            let label = c[0].clone();
            world.wait_until(
                move |w| visible_text_item(w, &label).is_some(),
                |w| format!("the suggestion row; the screen says: {}", screen_texts(w)),
            )?;
            let Some(row) = visible_text_item(world, &c[0]) else {
                fail!("the suggestion row went away");
            };
            world.touch_item(row)?;
            world.sync()
        },
    );
    steps.step(
        &format!("the draft references {Q} and carries it as context"),
        |world, c, _| {
            let label = c[0].clone();
            world.wait_until(
                move |w| {
                    let state = composer(w);
                    let contexts = state["threadContexts"]
                        .as_array()
                        .cloned()
                        .unwrap_or_default();
                    text(&state["text"])
                        .contains(&format!("[@{label}](hal-c2-context://v1/thread/"))
                        && contexts.len() == 1
                        && text(&contexts[0]["label"]) == label
                },
                |w| format!("the reference; the composer is {}", show(&composer(w))),
            )?;
            send_touched(world)?;
            world.wait_until(
                |w| {
                    w.mc.commands
                        .iter()
                        .any(|command| command["type"] == "message.dispatch")
                },
                |w| {
                    format!(
                        "the message to be sent; the MC has {}",
                        w.describe_commands()
                    )
                },
            )?;
            let sent = dispatches(world)?;
            let records = sent[0]["context"]["records"]
                .as_array()
                .cloned()
                .unwrap_or_default();
            expect!(
                records.len() == 1
                    && records[0]["kind"] == "thread"
                    && text(&records[0]["title"]) == c[0],
                "the message carries {}",
                show(&Json::Array(records))
            );
            Ok(())
        },
    );

    // ---- A send the MC refuses: the words come back and the reason is
    // the thread's.
    steps.step("the MC refuses a sent message", |world, _, _| {
        world
            .mc
            .refusals
            .insert("message.dispatch".into(), "Provider unavailable".into());
        Ok(())
    });
    steps.step("the text returns to the composer", |world, _, _| {
        type_message(world, "add a test")?;
        send_touched(world)?;
        // The returning text is the refusal's doing, not the typing never
        // sent: wait for the MC's no before reading the composer back.
        toast_says(world, "Provider unavailable")?;
        expect!(!world.mc.commands.is_empty(), "the MC was never asked");
        world.wait_until(
            |w| text(&composer(w)["text"]) == "add a test",
            |w| format!("the text back; the composer is {}", show(&composer(w))),
        )
    });
    steps.step(
        "the reason shows above that thread's composer",
        |world, _, _| {
            toast_says(world, "Provider unavailable")?;
            world.wait_until(
                |w| {
                    w.find_where(|engine, item| {
                        matches!(engine.read_by_name(item, "visible"), Value::Bool(true))
                            && engine
                                .to_js_string(&engine.read_by_name(item, "text"))
                                .to_string()
                                .contains("Provider unavailable")
                    })
                    .is_some()
                },
                |w| {
                    format!(
                        "the reason over the composer; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )
        },
    );
    steps.step(
        "it is not shown on the add-environment screen",
        |world, _, _| {
            world.dispatch("pairing.add", json!({}))?;
            world.wait_until(
                |w| w.find("pairingScreen").is_some(),
                |w| {
                    format!(
                        "the add-environment screen; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )?;
            let shown = world
                .find_where(|engine, item| {
                    matches!(engine.read_by_name(item, "visible"), Value::Bool(true))
                        && engine
                            .to_js_string(&engine.read_by_name(item, "text"))
                            .to_string()
                            .contains("Provider unavailable")
                })
                .is_some();
            expect!(!shown, "the reason followed the user to the pairing screen");
            Ok(())
        },
    );

    // ---- Attachments by touch: opened from the draft and taken off, and a
    // failed upload retried from its chip.
    steps.step("the draft has a photo attached", |world, _, _| {
        let photo = photo_base64()?;
        world.dispatch(
            "composer.attach",
            json!({"files": [{"name": "photo.png", "mimeType": "image/png", "base64": photo}]}),
        )?;
        world.wait_until(
            |w| attachments(w).len() == 1,
            |w| format!("the photo; the composer is {}", show(&composer(w))),
        )
    });
    steps.step(
        "the user opens the photo and removes it from the draft",
        |world, _, _| {
            world.wait_until(
                |w| flag_of(w, "attachmentOpen:photo.png", "visible"),
                |w| format!("the photo's chip; the screen says: {}", screen_texts(w)),
            )?;
            world.touch("attachmentOpen:photo.png")?;
            world.wait_until(
                |w| w.state("attachmentViewer")["name"] == "photo.png",
                |w| {
                    format!(
                        "the photo to open; the viewer is {}",
                        show(&w.state("attachmentViewer"))
                    )
                },
            )?;
            world.wait_until(
                |w| flag_of(w, "attachmentViewerRemove", "visible"),
                |w| format!("the viewer's Remove; the screen says: {}", screen_texts(w)),
            )?;
            world.touch("attachmentViewerRemove")?;
            world.sync()
        },
    );
    steps.step("the draft has no attachments", |world, _, _| {
        world.wait_until(
            |w| attachments(w).is_empty(),
            |w| format!("no attachments; the composer is {}", show(&composer(w))),
        )
    });
    steps.step("an attachment failed to upload", |world, _, _| {
        if world.mc.label.is_empty() {
            world.mc.label = "My MacBook".into();
        }
        world.mc.part::<FakeFileUploads>().refuse = "upload refused".into();
        attach_file(world, "report.pdf", b"%PDF-fake", "application/pdf")?;
        world.wait_until(
            |w| text(&attachment(w, "report.pdf")["status"]) == "failed",
            |w| format!("the failed upload; the composer is {}", show(&composer(w))),
        )
    });
    steps.step("the user retries the upload", |world, _, _| {
        let uploads = world.mc.part::<FakeFileUploads>();
        uploads.refuse.clear();
        let stored = uploads.stored.len();
        world.part::<PhoneComposing>().stored_before = stored;
        world.wait_until(
            |w| flag_of(w, "attachmentRetry:report.pdf", "visible"),
            |w| format!("the retry; the screen says: {}", screen_texts(w)),
        )?;
        world.touch("attachmentRetry:report.pdf")?;
        world.sync()
    });
    steps.step(&format!("the attachment uploads to {Q}"), |world, c, _| {
        let to = c[0].clone();
        world.wait_until(
            |w| {
                !attachment(w, "report.pdf").is_null()
                    && text(&attachment(w, "report.pdf")["status"]).is_empty()
            },
            move |w| format!("the upload to {to}; the composer is {}", show(&composer(w))),
        )?;
        // The retry's bytes reached the MC named, as a file named so, and
        // no other MC.
        let before = world.part::<PhoneComposing>().stored_before;
        expect!(
            world.mc.label == c[0],
            "the thread's MC is \"{}\", not {}",
            world.mc.label,
            c[0]
        );
        let uploads = world.mc.part::<FakeFileUploads>();
        let asked = uploads.asked.last().cloned().unwrap_or_default();
        expect!(
            uploads.stored.len() > before && text(&asked["name"]) == "report.pdf",
            "{} stored {:?} after the retry, {before} before; it was last asked for {}",
            c[0],
            uploads.stored,
            show(&asked)
        );
        for other in &mut world.others {
            let label = other.label.clone();
            let stored = other.part::<FakeFileUploads>().stored.clone();
            expect!(stored.is_empty(), "{label} stored {stored:?}");
        }
        Ok(())
    });

    // ---- More attachments or referenced context than one message can carry:
    // refused before leaving the phone, leaving the draft as it was.
    steps.step("the draft has more than 100 attachments", |world, _, _| {
        let photo = photo_base64()?;
        let files: Vec<Json> = (0..101)
            .map(|i| {
                json!({
                    "name": format!("p{i}.png"),
                    "mimeType": "image/png",
                    "base64": photo,
                })
            })
            .collect();
        world.dispatch("composer.attach", json!({"files": files}))?;
        world.wait_until(
            |w| attachments(w).len() == 101,
            |w| format!("101 attachments; the composer has {}", attachments(w).len()),
        )
    });
    steps.step(
        "the user is told to remove attachments until there are at most 100",
        |world, _, _| {
            toast_says(world, "Remove attachments until there are at most 100")?;
            expect!(
                attachments(world).len() == 101,
                "the draft kept {} attachments",
                attachments(world).len()
            );
            expect!(
                turn(world)["waiting"].as_array().is_none_or(Vec::is_empty),
                "the message waited in the outbox: {}",
                show(&turn(world))
            );
            Ok(())
        },
    );
    steps.step(
        "the draft carries more referenced context than a message can hold",
        |world, _, _| {
            let engine = world.engine().clone();
            for _ in 0..OVERFLOWING_EXCERPTS {
                hal_c2_shell::bridge::Bridge::of(&engine).dispatch(
                    &engine,
                    "composer.terminalContext.add",
                    json!({
                        "terminalId": "term-1",
                        "terminalLabel": "Shell",
                        "lineStart": 1,
                        "lineEnd": 1,
                        "text": "\u{1}".repeat(64_000),
                    }),
                );
            }
            world.sync()?;
            world.wait_until(
                |w| {
                    composer(w)["terminalContexts"].as_array().map(Vec::len)
                        == Some(OVERFLOWING_EXCERPTS)
                },
                |w| {
                    format!(
                        "{OVERFLOWING_EXCERPTS} contexts; the composer is {}",
                        show(&composer(w))
                    )
                },
            )
        },
    );
    steps.step(
        "the user is told the context is too much and why",
        |world, _, _| {
            toast_says(world, "This draft has too much context to send")?;
            let count = composer(world)["terminalContexts"]
                .as_array()
                .map_or(0, Vec::len);
            expect!(
                count == OVERFLOWING_EXCERPTS,
                "the draft kept {count} contexts"
            );
            expect!(
                turn(world)["waiting"].as_array().is_none_or(Vec::is_empty),
                "the message waited in the outbox: {}",
                show(&turn(world))
            );
            Ok(())
        },
    );

    // ---- An Antigravity model that has not been set up cannot be sent to.
    steps.step(
        &format!("the thread uses an Antigravity model that {Q} has not set up"),
        |world, _, _| {
            crate::steps::settings::publish_providers(
                &mut world.mc,
                vec![json!({
                    "instanceId": "antigravity",
                    "driver": "antigravity",
                    "displayName": "Antigravity",
                    "enabled": true,
                    "installed": false,
                    "status": "error",
                    "models": [{"slug": "gemini-3", "name": "Gemini 3"}],
                })],
            );
            update_row(
                world,
                json!({"modelSelection": {"instanceId": "antigravity", "model": "gemini-3"}}),
            )?;
            world.sync()?;
            world.wait_until(
                |w| text(&composer(w)["selectedModel"]) == "gemini-3",
                |w| {
                    format!(
                        "the Antigravity model; the composer is {}",
                        show(&composer(w))
                    )
                },
            )
        },
    );
    steps.step(
        "the user is told to set Antigravity up on the desktop or choose another model",
        |world, _, _| {
            toast_says(
                world,
                "Set up Antigravity on the desktop, or choose another model",
            )
        },
    );
}
