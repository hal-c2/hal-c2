//! The phone twist of the composer (mobile-qt's ComposerPhoneSteps): a
//! usage limit over the composer, a held queue of the agent's own wakes,
//! sending during a turn by a long press, dictation, the caret and the
//! keyboard, the @ menu, a refused send and attachments by touch. The
//! composer's own steps are composer.rs's; these reuse its helpers.

use std::io::Cursor;

use base64::Engine as _;
use ljos::prelude::{ObjectId, Value};
use serde_json::{Value as Json, json};

use crate::harness::{Failure, Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::composer::{
    commands_of, composer, flag_of, input_text, screen_texts, thread_id, turn, type_message,
    update_row, write_follow_up,
};
use crate::phone::terminal::{hold, toast_says};
use crate::phone::thread::{editor, have_thread};
use crate::steps::composer_attach::FakeFileUploads;
use crate::steps::stream::{self, FakeStreams};
use crate::world::World;
use crate::{expect, fail};

const NOW: &str = "2026-09-23T10:00:00Z";

/// What these steps carry from one step to the next (a World part).
#[derive(Default)]
struct PhoneComposing {
    /// The latest message seeded for the keyboard step.
    latest: String,
}

fn number(world: &World, item: ObjectId, name: &str) -> f64 {
    world.read(item, name).to_number()
}

/// Where `item`'s top-left corner is in the window.
fn scene_y(world: &World, item: ObjectId) -> Outcome<f64> {
    match world.engine().invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::from(0.0), Value::from(0.0)],
    ) {
        Ok(Value::Point(point)) => Ok(point.y),
        other => fail!("no point for the item: {other:?}"),
    }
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

fn send_touched(world: &mut World) -> Outcome {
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

fn visible_text_item(world: &World, wanted: &str) -> Option<ObjectId> {
    world.find_where(|engine, item| {
        matches!(engine.read_by_name(item, "visible"), Value::Bool(true))
            && engine
                .to_js_string(&engine.read_by_name(item, "text"))
                .to_string()
                == wanted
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
        let resumed = commands_of(world, "queue.resume")?
            .iter()
            .any(|command| text(&command["threadId"]) == thread);
        expect!(
            resumed,
            "the MC has no queue.resume for the thread; it has {}",
            world.describe_commands()
        );
        Ok(())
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
            // Held well past a long press: nothing opens.
            let offered = |w: &World| flag_of(w, "sendModeRestart", "visible");
            let mut seen = false;
            let held = hold(world, action, |w| offered(w), "other way to send");
            seen |= offered(world);
            expect!(
                held.is_err() && !seen,
                "a long press offered another way to send"
            );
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
            world.wait_until(
                move |w| {
                    w.mc.commands.iter().any(|command| {
                        command["type"] == "message.dispatch"
                            && command["deliveryIntent"] == "restart"
                            && text(&command["threadId"]) == thread
                    })
                },
                |w| {
                    format!(
                        "the MC to be told to restart the turn; it has {}",
                        w.describe_commands()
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
            let composer_item = world.item("composer")?;
            let composer_top = scene_y(world, composer_item)?;
            let latest = world.part::<PhoneComposing>().latest.clone();
            let wanted = latest.clone();
            world.wait_until(
                move |w| visible_text_item(w, &wanted).is_some(),
                |w| format!("the latest message; the screen says: {}", screen_texts(w)),
            )?;
            let Some(item) = visible_text_item(world, &latest) else {
                fail!("the latest message went away");
            };
            let top = scene_y(world, item)?;
            let bottom = top + number(world, item, "height");
            expect!(
                bottom <= composer_top + 1.0,
                "the latest message at {top}..{bottom} is not above the composer at {composer_top}"
            );
            Ok(())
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
        world.mc.part::<FakeFileUploads>().refuse = "upload refused".into();
        attach_file(world, "report.pdf", b"%PDF-fake", "application/pdf")?;
        world.wait_until(
            |w| text(&attachment(w, "report.pdf")["status"]) == "failed",
            |w| format!("the failed upload; the composer is {}", show(&composer(w))),
        )
    });
    steps.step("the user retries the upload", |world, _, _| {
        world.mc.part::<FakeFileUploads>().refuse.clear();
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
        let stored = world.mc.part::<FakeFileUploads>().stored.clone();
        expect!(!stored.is_empty(), "{} stored nothing", c[0]);
        Ok(())
    });
}
