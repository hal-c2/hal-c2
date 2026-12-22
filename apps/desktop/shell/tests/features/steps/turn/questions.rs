//! Answering from the composer's question card
//! (composer/question-answers.feature): one question of a request at a
//! time, picked, typed and stepped through as the user does (desktop-qt's
//! TurnSteps.cpp).

use ljos::item::{KeyEvent, Modifiers, key};
use ljos::prelude::ObjectId;
use serde_json::{Value, json};

use super::{
    QUESTION, commands_of, expect_question_shown, first, last_command, listed, question_shown_now,
    request, thread_key, turn,
};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::steps::composer_brick::{
    composer_brick, composer_brick_shown, composer_part, editor, type_in_composer,
};
use crate::steps::stream::{self, FakeStreams};
use crate::world::World;
use crate::{expect, fail};

/// Several questions in one request, as Claude's AskUserQuestion asks
/// them: each with its id and two options.
fn asked(text: &str) -> Option<(&'static str, [&'static str; 2])> {
    match text {
        "Which database?" => Some(("database", ["Postgres", "SQLite"])),
        "Which cache?" => Some(("cache", ["Redis", "Memcached"])),
        "Which queue?" => Some(("queue", ["RabbitMQ", "SQS"])),
        _ => None,
    }
}

/// The questions `texts` in one request, in place of the one the agent
/// asked first.
fn ask_together(world: &mut World, texts: &[String]) -> Outcome {
    let request_id = text(&first(world, "questions")?["requestId"]).to_owned();
    stream::set(
        world,
        "runtime-request",
        &request_id,
        json!({"status": "resolved"}),
    )?;
    ask(world, texts).map(drop)
}

/// The questions `texts` in one new request; its id.
fn ask(world: &mut World, texts: &[String]) -> Outcome<String> {
    let mut questions = Vec::new();
    for asked_text in texts {
        let Some((id, labels)) = asked(asked_text) else {
            fail!("no question \"{asked_text}\" to ask");
        };
        questions.push(json!({
            "id": id, "header": id, "question": asked_text,
            "options": labels.map(|label| json!({"label": label, "description": ""})),
            "multiSelect": false, "allowCustomAnswer": true,
        }));
    }
    request(
        world,
        "user_input_request",
        json!({"questions": questions}),
        "live",
    )
}

/// Whether the composer's card asks `text`, one of the questions the steps
/// ask: false while no question waits, so `"…" is shown` can name a thread.
pub(super) fn question_shown(world: &mut World, text: &str) -> Outcome<bool> {
    let waiting = !super::listed(world, "questions").is_empty();
    if !composer_brick_shown(world) || !waiting || asked(text).is_none() {
        return Ok(false);
    }
    settle_question(world)?;
    super::expect_question_shown(world, text)?;
    Ok(true)
}

/// The question card above the composer on screen (TurnRequests.qml), once
/// no pick is still about to move it to the next question.
pub(super) fn settle_question(world: &mut World) -> Outcome {
    let brick = composer_brick(world)?;
    world.wait_for("the question card to stop moving on", move |w| {
        crate::steps::composer_brick::composer_part_now(w, "turnRequests")
            .is_some_and(|requests| !brick.flag(w, requests, "advancing"))
    })
}

fn part(world: &mut World, name: &str) -> Outcome<ObjectId> {
    match composer_part(world, name)? {
        Some(item) => Ok(item),
        None => fail!("the composer has no {name}"),
    }
}

fn option_picked(world: &mut World, label: &str) -> Outcome<bool> {
    let brick = composer_brick(world)?;
    Ok(composer_part(world, &format!("questionOption-{label}"))?
        .is_some_and(|option| brick.flag(world, option, "checked")))
}

pub(super) fn click_part(world: &mut World, name: &str) -> Outcome {
    let brick = composer_brick(world)?;
    let item = composer_part(world, name)?;
    let Some(item) =
        item.filter(|&i| brick.flag(world, i, "visible") && brick.flag(world, i, "enabled"))
    else {
        let state = item.map_or("none".to_owned(), |i| {
            format!(
                "visible {}, enabled {}",
                brick.flag(world, i, "visible"),
                brick.flag(world, i, "enabled")
            )
        });
        fail!("{name} cannot be clicked ({state})");
    };
    let (x, y) = brick.at(world, item, 0.5, 0.5)?;
    world.click_at(x, y)?;
    world.sync()
}

/// A key typed where the keyboard is.
fn type_key(world: &mut World, ch: char) -> Outcome {
    let event = KeyEvent::press(ch.to_ascii_uppercase() as i32).with_text(ch.to_string());
    world.key(&event)?;
    world.key(&KeyEvent::release(ch.to_ascii_uppercase() as i32).with_text(ch.to_string()))?;
    world.sync()
}

/// Takes the keyboard off the composer to the question card, as a click on
/// the card does: number keys pick only there.
fn keyboard_to_card(world: &mut World) -> Outcome {
    let (brick, input) = editor(world)?;
    brick.write(world, input, "focus", ljos::prelude::Value::Bool(false))?;
    let card = part(world, "questionCard")?;
    expect!(
        brick.flag(world, card, "visible"),
        "no question card is shown"
    );
    let _ = world.engine().invoke_by_name(card, "forceActiveFocus", &[]);
    world.sync()?;
    expect!(
        brick.flag(world, card, "activeFocus"),
        "the question card did not take the keyboard"
    );
    Ok(())
}

fn typed_answer(world: &mut World, id: &str, typed: &str) -> Outcome {
    let brick = composer_brick(world)?;
    let field = part(world, &format!("questionAnswer-{id}"))?;
    let (x, y) = brick.at(world, field, 0.5, 0.5)?;
    world.click_at(x, y)?;
    type_in_composer(world, typed)?;
    let read = brick.text_of(world, field, "text");
    expect!(read == typed, "the answer reads \"{read}\"");
    Ok(())
}

/// Each of `parts` is shown above the composer's editor.
fn above_editor(world: &mut World, parts: &[&str]) -> Outcome {
    let (brick, input) = editor(world)?;
    let (_, editor_top) = brick.at(world, input, 0.0, 0.0)?;
    for name in parts {
        let item = part(world, name)?;
        let (_, top) = brick.at(world, item, 0.0, 0.0)?;
        let (_, bottom) = brick.at(world, item, 0.0, 1.0)?;
        expect!(
            brick.flag(world, item, "visible") && top >= 0.0 && bottom <= editor_top,
            "{name} (visible: {}) spans {top}..{bottom}, the editor starts at {editor_top}",
            brick.flag(world, item, "visible")
        );
    }
    Ok(())
}

/// Presses `key` (with `text`, and `modifiers`) where the keyboard is.
fn press(world: &mut World, key: i32, text: &str, modifiers: Modifiers) -> Outcome {
    world.key(
        &KeyEvent::press(key)
            .with_text(text)
            .with_modifiers(modifiers),
    )?;
    world.key(
        &KeyEvent::release(key)
            .with_text(text)
            .with_modifiers(modifiers),
    )?;
    world.sync()
}

/// The review comment the steps add: a note on lines of a diff.
const REVIEW_NOTE: &str = "Check the token's expiry here";
const REVIEW_DIFF: &str = "-  if (token) {\n+  if (token && !expired(token)) {";

/// Adds a review comment as the diff panel's comment box does.
fn add_review_comment(world: &mut World, path: &str, first: i64, last: i64) -> Outcome {
    world.dispatch(
        "composer.reviewComment.add",
        json!({"filePath": path, "lineStart": first, "lineEnd": last,
               "startIndex": 3, "endIndex": 7, "rangeLabel": format!("lines {first}-{last}"),
               "text": REVIEW_NOTE, "diff": REVIEW_DIFF}),
    )?;
    world.sync()
}

/// The review comments the waiting question's answer carries.
fn answer_comments(world: &World) -> Vec<Value> {
    listed(world, "questions")
        .first()
        .and_then(|q| q["questions"][0]["reviewComments"].as_array().cloned())
        .unwrap_or_default()
}

/// The one answer the MC was sent.
fn the_answer(world: &mut World) -> Outcome<Value> {
    settle_question(world)?;
    let sent = commands_of(world, "runtime-request.respond")?;
    expect!(sent.len() == 1, "the MC has {}", world.describe_commands());
    Ok(sent[0].clone())
}

/// What the MC records once it took `sent` (orchestration.ex `response/2`):
/// the request resolved, its item answered with the answers as sent and
/// the context beside them.
fn record_answer(world: &mut World, sent: &Value) -> Outcome {
    let request_id = text(&sent["requestId"]).to_owned();
    let item = {
        let fake = world.mc.part::<FakeStreams>();
        let thread = fake.thread.clone();
        fake.threads
            .get(&thread)
            .into_iter()
            .flatten()
            .find(|(key, entity)| {
                key.starts_with("turn-item\n") && text(&entity["requestId"]) == request_id
            })
            .map(|(_, entity)| text(&entity["id"]).to_owned())
    };
    let Some(item) = item else {
        fail!("no item asked {request_id}");
    };
    let mut answer = json!({"requestId": request_id, "answers": sent["answers"],
                            "attachmentsByQuestionId": {}});
    if !sent["context"].is_null() {
        answer["context"] = sent["context"].clone();
    }
    stream::set(
        world,
        "runtime-request",
        &request_id,
        json!({"status": "resolved"}),
    )?;
    stream::set(
        world,
        "turn-item",
        &item,
        json!({"status": "completed", "questionAnswer": answer}),
    )
}

/// The previews the timeline's rows show, wherever a row keeps them.
fn previews(world: &World) -> Vec<String> {
    fn gather(value: &Value, into: &mut Vec<String>) {
        match value {
            Value::Object(map) => {
                for (key, inner) in map {
                    match inner {
                        Value::String(s) if key == "preview" && !s.is_empty() => {
                            into.push(s.clone());
                        }
                        _ => gather(inner, into),
                    }
                }
            }
            Value::Array(items) => items.iter().for_each(|i| gather(i, into)),
            _ => {}
        }
    }
    let mut found = Vec::new();
    let rows = stream::row_count(world).unwrap_or(0);
    for row in 0..rows {
        for name in ["preview", "entries"] {
            match stream::role(world, row, name) {
                Value::String(s) if !s.is_empty() => found.push(s),
                other => gather(&other, &mut found),
            }
        }
    }
    found
}

/// The literal XML a step types as an answer.
const TYPED_XML: &str = "<retry>3</retry>";

fn register_kept_answers(steps: &mut Steps) {
    steps.step(
        &format!("the user presses Enter before answering {Q}"),
        |world, c, _| {
            settle_question(world)?;
            expect_question_shown(world, &c[0])?;
            // In the composer's editor, and in the question's empty answer.
            let (brick, input) = editor(world)?;
            let (x, y) = brick.at(world, input, 0.5, 0.5)?;
            world.click_at(x, y)?;
            press(world, key::RETURN, "\r", Modifiers::empty())?;
            let Some((id, _)) = asked(&c[0]) else {
                fail!("no question \"{}\" was asked", c[0]);
            };
            let field = part(world, &format!("questionAnswer-{id}"))?;
            let (x, y) = brick.at(world, field, 0.5, 0.5)?;
            world.click_at(x, y)?;
            expect!(
                brick.flag(world, field, "activeFocus"),
                "the answer field did not take the keyboard"
            );
            press(world, key::RETURN, "\r", Modifiers::empty())
        },
    );
    steps.step(
        &format!("{Q} is still shown and Next stays unavailable"),
        |world, c, _| {
            settle_question(world)?;
            expect_question_shown(world, &c[0])?;
            let brick = composer_brick(world)?;
            let button = part(world, "questionSubmit")?;
            expect!(
                !brick.flag(world, button, "enabled"),
                "\"{}\" can be pressed",
                brick.text_of(world, button, "text")
            );
            expect!(
                commands_of(world, "runtime-request.respond")?.is_empty(),
                "the MC has {}",
                world.describe_commands()
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user picks {Q} and then {Q}"),
        |world, c, _| {
            settle_question(world)?;
            click_part(world, &format!("questionOption-{}", c[0]))?;
            expect_question_shown(world, "Which cache?")?;
            click_part(world, &format!("questionOption-{}", c[1]))
        },
    );
    steps.step("both answers are sent to the agent", |world, _, _| {
        let sent = the_answer(world)?;
        expect!(
            sent["answers"] == json!({"database": "Postgres", "cache": "Redis"}),
            "the MC was sent {}",
            show(&sent)
        );
        Ok(())
    });

    steps.step(
        "the agent is waiting on an answer to a pending question",
        |world, _, _| {
            settle_question(world)?;
            expect_question_shown(world, "Which database?")
        },
    );
    steps.step(
        &format!("the user adds a review comment on {Q} lines (\\d+) to (\\d+) to the answer"),
        |world, c, _| {
            let (first, last) = (c[1].parse().unwrap_or(1), c[2].parse().unwrap_or(1));
            add_review_comment(world, &c[0], first, last)?;
            let comments = answer_comments(world);
            expect!(
                comments.len() == 1,
                "the answer carries {}; the draft {}",
                show(&Value::Array(comments)),
                show(&world.state("composer")["reviewComments"])
            );
            // On the question card, where its chip takes it off again.
            let id = text(&comments[0]["id"]).to_owned();
            let brick = composer_brick(world)?;
            let chip = part(world, &format!("reviewComment-{id}"))?;
            expect!(
                brick.flag(world, chip, "visible"),
                "the comment is not shown on the question"
            );
            Ok(())
        },
    );
    steps.step("the user submits the answer", |world, _, _| {
        typed_answer(world, "database", "Keep the session check")?;
        click_part(world, "questionSubmit")
    });
    steps.step(
        "the agent receives the file path, line range, comment text and diff lines of that review comment",
        |world, _, _| {
            let sent = the_answer(world)?;
            let answer = text(&sent["answers"]["database"]).to_owned();
            let records = sent["context"]["records"].as_array().cloned().unwrap_or_default();
            let Some(record) = records.first() else {
                fail!("the answer carried no context: {}", show(&sent));
            };
            let context_id = text(&record["contextId"]);
            expect!(
                answer.starts_with("Keep the session check")
                    && answer.contains(&format!(
                        "(hal-c2-context://v1/review-comment/{context_id})"
                    )),
                "the answer reads {answer}"
            );
            expect!(
                records.len() == 1
                    && text(&record["kind"]) == "review-comment"
                    && text(&record["filePath"]) == "src/auth.ts"
                    && text(&record["rangeLabel"]) == "lines 10-14"
                    && text(&record["label"]) == "src/auth.ts L10-14"
                    && text(&record["text"]) == REVIEW_NOTE
                    && text(&record["diff"]) == REVIEW_DIFF,
                "the answer carried {}",
                show(&sent["context"])
            );
            // Sent once, with the answer only.
            world.wait_for("the answer to let go of the comment", |w| {
                answer_comments(w).is_empty()
            })?;
            let draft = world.state("composer")["reviewComments"].clone();
            expect!(
                draft.as_array().is_none_or(Vec::is_empty),
                "the draft keeps {}",
                show(&draft)
            );
            Ok(())
        },
    );

    steps.step(
        "the user types an answer and chooses an option instead",
        |world, _, _| {
            ask_together(world, &["Which database?".into(), "Which cache?".into()])?;
            settle_question(world)?;
            expect_question_shown(world, "Which database?")?;
            typed_answer(world, "database", "MySQL")?;
            click_part(world, "questionOption-Postgres")?;
            expect_question_shown(world, "Which cache?")
        },
    );
    steps.step(
        "the user restores the text with Undo and submits it",
        |world, _, _| {
            click_part(world, "questionPrevious")?;
            expect_question_shown(world, "Which database?")?;
            let brick = composer_brick(world)?;
            let field = part(world, "questionAnswer-database")?;
            let (x, y) = brick.at(world, field, 0.5, 0.5)?;
            world.click_at(x, y)?;
            press(world, 'Z' as i32, "", Modifiers::CONTROL)?;
            let read = brick.text_of(world, field, "text");
            expect!(read == "MySQL", "Undo left the answer reading \"{read}\"");
            expect!(
                !option_picked(world, "Postgres")?,
                "\"Postgres\" is still picked"
            );
            click_part(world, "questionSubmit")?;
            expect_question_shown(world, "Which cache?")?;
            click_part(world, "questionOption-Redis")?;
            let sent = the_answer(world)?;
            expect!(
                sent["answers"] == json!({"database": "MySQL", "cache": "Redis"}),
                "the MC was sent {}",
                show(&sent)
            );
            Ok(())
        },
    );
    steps.step(
        "the thread draft no longer contains that answer",
        |world, _, _| {
            let draft = super::open_draft(world);
            expect!(!draft.contains("MySQL"), "the draft reads \"{draft}\"");
            Ok(())
        },
    );

    steps.step(
        "the user submits a review comment with an answer containing literal XML",
        |world, _, _| {
            settle_question(world)?;
            add_review_comment(world, "src/auth.ts", 10, 14)?;
            typed_answer(world, "database", TYPED_XML)?;
            click_part(world, "questionSubmit")?;
            let sent = the_answer(world)?;
            record_answer(world, &sent)
        },
    );
    steps.step("the user reads the answer in history", |world, _, _| {
        world.wait_for_with(
            |w| !previews(w).is_empty(),
            |w| format!("the answer in history; {}", stream::describe(w)),
        )
    });
    steps.step(
        "the typed XML remains and the provider's context envelope is hidden",
        |world, _, _| {
            let shown = previews(world);
            let Some(answer) = shown.iter().find(|p| p.contains(TYPED_XML)) else {
                fail!("history shows {}", shown.join(" | "));
            };
            expect!(
                !answer.contains("hal-c2-context")
                    && !answer.contains("hal_c2_context")
                    && !answer.contains(REVIEW_NOTE)
                    && !answer.contains("expired(token)"),
                "history shows {answer}"
            );
            Ok(())
        },
    );
}

pub fn register(steps: &mut Steps) {
    register_kept_answers(steps);
    register_ended_answers(steps);
    register_answered_elsewhere(steps);
    steps.step(
        "each question, its options and the answer button sit above the composer's editor as the user steps through them",
        |world, _, _| {
            composer_brick(world)?;
            world.wait_for("the second question to arrive", |w| {
                crate::steps::composer_brick::composer_part_now(w, "questionAnswer-direction")
                    .is_some()
            })?;
            above_editor(
                world,
                &[
                    "questionTitle",
                    "questionOption-Yes, start now (Recommended)",
                    "questionAnswer-lint",
                    "questionNext",
                    "questionSubmit",
                ],
            )?;
            click_part(world, "questionNext")?;
            above_editor(
                world,
                &[
                    "questionTitle",
                    "questionOption-Decide later",
                    "questionAnswer-direction",
                    "questionSubmit",
                ],
            )
        },
    );
    steps.step(
        &format!("the agent asked {Q} and {Q} in one request"),
        |world, c, _| ask_together(world, &c[0..2]),
    );
    steps.step(
        &format!("the agent asked {Q}, {Q} and {Q} in one request"),
        |world, c, _| ask_together(world, &c[0..3]),
    );
    steps.step(
        &format!("{Q} is shown with {Q} kept as the first answer"),
        |world, c, _| {
            expect_question_shown(world, &c[0])?;
            expect!(
                option_picked(world, &c[1])?,
                "\"{}\" is no longer picked",
                c[1]
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is still shown so {Q} can be picked too"),
        |world, c, _| {
            settle_question(world)?;
            expect_question_shown(world, &c[0])?;
            let brick = composer_brick(world)?;
            let option = composer_part(world, &format!("questionOption-{}", c[1]))?;
            let can = option.is_some_and(|o| {
                brick.flag(world, o, "visible") && brick.flag(world, o, "enabled")
            });
            expect!(
                can && !option_picked(world, &c[1])?,
                "\"{}\" cannot be picked",
                c[1]
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is still shown a moment later"),
        |world, c, _| {
            settle_question(world)?;
            expect_question_shown(world, &c[0])
        },
    );
    steps.step(
        &format!(
            "the user picks {Q} and at once (presses Next|goes back to a question already shown)"
        ),
        |world, c, _| {
            // The pick's move to the next question is still to come when
            // the user moves.
            click_part(world, &format!("questionOption-{}", c[0]))?;
            let brick = composer_brick(world)?;
            let requests = part(world, "turnRequests")?;
            expect!(
                brick.flag(world, requests, "advancing"),
                "the pick did not wait to move on"
            );
            click_part(world, "questionNext")?;
            if c[1] == "goes back to a question already shown" {
                click_part(world, "questionPrevious")?;
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the question is marked {Q} and the user can go on to the next question"),
        |world, c, _| {
            let brick = composer_brick(world)?;
            let wanted = c[0].clone();
            world.wait_for_with(
                {
                    let wanted = wanted.clone();
                    move |w| {
                        crate::steps::composer_brick::composer_part_now(w, "questionPosition")
                            .is_some_and(|p| brick.text_of(w, p, "text") == wanted)
                    }
                },
                move |_| format!("the question to be marked {wanted}"),
            )?;
            click_part(world, "questionNext")?;
            expect_question_shown(world, "Which cache?")
        },
    );
    steps.step("the user answers both questions", |world, _, _| {
        click_part(world, "questionPrevious")?;
        expect_question_shown(world, "Which database?")?;
        click_part(world, "questionOption-Postgres")?;
        // Typed, as a pick on the last question would send the answers at
        // once.
        expect_question_shown(world, "Which cache?")?;
        typed_answer(world, "cache", "Redis")
    });
    steps.step(
        "the user can go back to the previous question to change its answer",
        |world, _, _| {
            click_part(world, "questionPrevious")?;
            expect_question_shown(world, "Which database?")?;
            click_part(world, "questionOption-SQLite")?;
            expect!(
                option_picked(world, "SQLite")? && !option_picked(world, "Postgres")?,
                "the answer did not change"
            );
            Ok(())
        },
    );
    steps.step(
        "submitting sends both answers to the agent together",
        |world, _, _| {
            settle_question(world)?;
            click_part(world, "questionSubmit")?;
            let sent = commands_of(world, "runtime-request.respond")?;
            let answers = sent
                .last()
                .map(|s| s["answers"].clone())
                .unwrap_or(Value::Null);
            expect!(
                sent.len() == 1
                    && answers["database"] == json!("SQLite")
                    && answers["cache"] == json!("Redis"),
                "the MC has {}",
                world.describe_commands()
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user types {Q} as the answer to {Q}"),
        |world, c, _| {
            settle_question(world)?;
            expect_question_shown(world, &c[1])?;
            let Some((id, _)) = asked(&c[1]) else {
                fail!("no question \"{}\" was asked", c[1]);
            };
            typed_answer(world, id, &c[0])
        },
    );
    steps.step(
        &format!("the user went on to {Q} without answering {Q}"),
        |world, c, _| {
            expect_question_shown(world, &c[1])?;
            click_part(world, "questionNext")?;
            expect_question_shown(world, &c[0])
        },
    );
    steps.step(&format!("the answer button reads {Q}"), |world, c, _| {
        let brick = composer_brick(world)?;
        let button = part(world, "questionSubmit")?;
        let read = brick.text_of(world, button, "text");
        expect!(
            read == c[0] && brick.flag(world, button, "visible"),
            "the answer button reads \"{read}\""
        );
        Ok(())
    });
    steps.step("the user presses Enter in the answer", |world, _, _| {
        let event = KeyEvent::press(key::RETURN).with_text("\r");
        world.key(&event)?;
        world.key(&KeyEvent::release(key::RETURN).with_text("\r"))?;
        world.sync()
    });
    steps.step("the user presses the answer button", |world, _, _| {
        click_part(world, "questionSubmit")
    });
    steps.step("no answer has been sent", |world, _, _| {
        settle_question(world)?;
        expect!(
            commands_of(world, "runtime-request.respond")?.is_empty(),
            "the MC has {}",
            world.describe_commands()
        );
        Ok(())
    });
    steps.step(
        &format!("the user answered {Q} and left the thread"),
        |world, c, _| {
            expect_question_shown(world, &c[0])?;
            click_part(world, "questionOption-Postgres")?;
            expect_question_shown(world, "Which cache?")?;
            // Back on the first question, so coming back is what moves on.
            click_part(world, "questionPrevious")?;
            expect_question_shown(world, &c[0])?;
            world.start_new_thread(json!({}))?;
            world.wait_for("the question to go with the thread", |w| {
                question_shown_now(w).is_empty()
            })
        },
    );
    steps.step("the user opens the thread again", |world, _, _| {
        let key = thread_key(world);
        stream::look(world, &key, true)
    });
    steps.step("the user is not typing in the composer", |world, _, _| {
        composer_brick(world)?;
        settle_question(world)?;
        keyboard_to_card(world)
    });
    steps.step(&format!("{Q} is picked"), |world, c, _| {
        expect!(option_picked(world, &c[0])?, "\"{}\" is not picked", c[0]);
        Ok(())
    });
    steps.step(
        "the user is typing an answer and presses (\\d)",
        |world, c, _| {
            let brick = composer_brick(world)?;
            let field = composer_part(world, &format!("questionAnswer-{QUESTION}"))?;
            let Some(field) = field.filter(|&f| brick.flag(world, f, "visible")) else {
                fail!("the question takes no typed answer");
            };
            let (x, y) = brick.at(world, field, 0.5, 0.5)?;
            world.click_at(x, y)?;
            expect!(
                brick.flag(world, field, "activeFocus"),
                "the answer field did not take the keyboard"
            );
            type_key(world, c[0].chars().next().unwrap_or('1'))
        },
    );
    steps.step(
        &format!("{Q} is typed into the answer and no option is picked"),
        |world, c, _| {
            let brick = composer_brick(world)?;
            let field = part(world, &format!("questionAnswer-{QUESTION}"))?;
            let read = brick.text_of(world, field, "text");
            expect!(read == c[0], "the answer reads \"{read}\"");
            for label in ["Postgres", "SQLite"] {
                expect!(!option_picked(world, label)?, "\"{label}\" is picked");
            }
            Ok(())
        },
    );
    steps.step(
        "the user hides the question and its options",
        |world, _, _| {
            composer_brick(world)?;
            settle_question(world)?;
            click_part(world, "questionFold")
        },
    );
    steps.step(
        "only the question's title stays above the composer",
        |world, _, _| {
            let brick = composer_brick(world)?;
            let title = composer_part(world, "questionTitle")?;
            expect!(
                title.is_some_and(|t| brick.flag(world, t, "visible")
                    && brick.text_of(world, t, "text") == "Which database?"),
                "the question's title is gone"
            );
            for name in [
                "questionOption-Postgres",
                "questionAnswer-database",
                "questionSubmit",
            ] {
                let item = part(world, name)?;
                expect!(!brick.flag(world, item, "visible"), "{name} is still shown");
            }
            Ok(())
        },
    );
    steps.step(
        "number keys pick nothing while it is hidden",
        |world, _, _| {
            keyboard_to_card(world)?;
            type_key(world, '1')?;
            expect!(!option_picked(world, "Postgres")?, "1 picked \"Postgres\"");
            Ok(())
        },
    );
    steps.step("the user shows the question again", |world, _, _| {
        click_part(world, "questionFold")
    });
    steps.step(
        "the options and what the user already picked are shown",
        |world, _, _| {
            let brick = composer_brick(world)?;
            for name in [
                "questionOption-Postgres",
                "questionOption-SQLite",
                "questionAnswer-database",
                "questionSubmit",
            ] {
                let item = part(world, name)?;
                expect!(brick.flag(world, item, "visible"), "{name} is not shown");
            }
            expect!(
                !option_picked(world, "Postgres")? && !option_picked(world, "SQLite")?,
                "an option was picked while hidden"
            );
            Ok(())
        },
    );
    steps.step(
        "the environment refuses to dismiss the question",
        |world, _, _| {
            world.mc.refusals.insert(
                "thread.user-input.dismiss".into(),
                "The provider is still writing the question".into(),
            );
            Ok(())
        },
    );
    steps.step(
        "the question is still waiting for an answer",
        |world, _, _| {
            world.wait_for("the dismissal to settle", |w| {
                listed(w, "questions")
                    .first()
                    .is_some_and(|q| q["responding"] != json!(true))
            })?;
            let shown = first(world, "questions")?;
            expect!(
                shown["canRespond"] == json!(true),
                "the question is {}",
                show(&shown)
            );
            Ok(())
        },
    );
    steps.step(
        "the agent asked the question while its turn is still running",
        |world, _, _| {
            expect!(
                turn(world)["running"] == json!(true) && !listed(world, "questions").is_empty(),
                "the turn is {}",
                show(&turn(world))
            );
            Ok(())
        },
    );
    steps.step(
        "the user can stop the turn as well as answer the question",
        |world, _, _| {
            let brick = composer_brick(world)?;
            settle_question(world)?;
            let option = composer_part(world, "questionOption-Postgres")?;
            expect!(
                option.is_some_and(
                    |o| brick.flag(world, o, "visible") && brick.flag(world, o, "enabled")
                ),
                "the question cannot be answered"
            );
            let action = composer_part(world, "primaryAction")?;
            expect!(
                action.is_some_and(
                    |a| brick.flag(world, a, "visible") && brick.flag(world, a, "stopMode")
                ),
                "the composer offers no Stop"
            );
            click_part(world, "primaryAction")?;
            let command = last_command(world, "run.interrupt")?;
            let run = world.mc.part::<FakeStreams>().run.clone();
            // The user's Stop also stops what the thread delegated
            // (delegation.feature).
            expect!(
                text(&command["runId"]) == run && command["stopDelegated"] == json!(true),
                "the MC was told {}",
                show(&command)
            );
            Ok(())
        },
    );
}

/// What the composer held before a question ended unanswered here: its
/// ordinary draft, the queued-message edit it shows instead, if one is open,
/// and what the answer held besides its text.
#[derive(Clone, Default)]
struct BeforeEnding {
    draft: String,
    edit: Option<Value>,
    files: Vec<String>,
    comments: Vec<Value>,
}

/// What the composer shows of a queued-message edit: its text, which
/// message, and the files and review comments beside it.
fn shown_edit(world: &World) -> Value {
    let composer = world.state("composer");
    json!({
        "text": composer["text"],
        "runId": composer["editingQueuedRunId"],
        "files": crate::steps::composer_attach::carried(world),
        "comments": composer["reviewComments"],
    })
}

fn remember_composer(world: &mut World) {
    let editing = !world.state("composer")["editingQueuedRunId"].is_null();
    let draft = super::open_draft(world);
    let files = crate::steps::composer_attach::answer_files(world)
        .iter()
        .map(|file| text(&file["name"]).to_owned())
        .collect();
    let comments = answer_comments(world);
    let before = world.mc.part::<BeforeEnding>();
    // The draft an edit set aside was remembered when the edit opened.
    if !editing {
        before.draft = draft;
    }
    before.files = files;
    before.comments = comments;
}

/// The request the waiting question belongs to.
fn waiting_request(world: &mut World) -> Outcome<String> {
    settle_question(world)?;
    Ok(text(&first(world, "questions")?["requestId"]).to_owned())
}

/// The draft's review comments, as the composer shows them.
fn draft_comments(world: &World) -> Vec<Value> {
    world.state("composer")["reviewComments"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

/// What a review comment says, wherever it is shown.
fn comment_of(comment: &Value) -> Value {
    json!({"filePath": comment["filePath"], "lineStart": comment["lineStart"],
           "lineEnd": comment["lineEnd"], "text": comment["text"]})
}

/// The thread's draft once the ended answer is back in it, failing with
/// what the draft and the question hold.
fn await_draft(world: &mut World, want: &str) -> Outcome {
    let want = want.to_owned();
    world.wait_for_with(
        move |w| super::open_draft(w) == want,
        |w| {
            format!(
                "the answer to return to the draft; it reads {:?}, the questions are {}",
                super::open_draft(w),
                show(&Value::Array(listed(w, "questions")))
            )
        },
    )
}

/// A question that ends without this device answering it (#3511, upstream
/// #23617): what was typed into its answer, and the files and review
/// comments held with it, go back to the thread's draft.
fn register_ended_answers(steps: &mut Steps) {
    steps.step(
        &format!("the thread's ordinary draft reads {Q}"),
        |world, c, _| {
            let target = super::composer_target(world);
            world.dispatch(
                "composer.text.set",
                json!({"target": target, "text": c[0], "cursor": c[0].chars().count()}),
            )?;
            let want = c[0].clone();
            world.wait_for("the draft to read it", move |w| {
                super::open_draft(w) == want
            })?;
            world.mc.part::<BeforeEnding>().draft = c[0].clone();
            Ok(())
        },
    );
    steps.step(
        &format!("the user is editing a queued message when the agent asks {Q} again"),
        |world, c, _| {
            // A waiting question keeps the queue from being edited
            // (`queueEditBlocked`): the edit opens before the agent asks.
            let request_id = waiting_request(world)?;
            stream::set(
                world,
                "runtime-request",
                &request_id,
                json!({"status": "resolved"}),
            )?;
            world.wait_for("the question to go", |w| listed(w, "questions").is_empty())?;
            super::queue::edit_queued_message(world, "then the docs")?;
            world.mc.part::<BeforeEnding>().edit = Some(shown_edit(world));
            ask(world, std::slice::from_ref(&c[0]))?;
            let asked_text = c[0].clone();
            world.wait_for("the question to be asked", move |w| {
                question_shown_now(w) == asked_text
            })
        },
    );
    steps.step(
        &format!("the user typed {Q} as a custom answer to {Q} without submitting"),
        |world, c, _| {
            settle_question(world)?;
            expect_question_shown(world, &c[1])?;
            let Some((id, _)) = asked(&c[1]) else {
                fail!("no question \"{}\" was asked", c[1]);
            };
            typed_answer(world, id, &c[0])?;
            // The MC cancels what still waits on the user when the run stops.
            world
                .mc
                .part::<crate::steps::composer::StopEndsRequests>()
                .0 = true;
            remember_composer(world);
            Ok(())
        },
    );
    steps.step(
        &format!("the user attached {Q} and a review comment on {Q} lines (\\d+) to (\\d+) to that answer"),
        |world, c, _| {
            crate::steps::composer_attach::attach_to_answer(world, &c[0])?;
            let (first, last) = (c[2].parse().unwrap_or(1), c[3].parse().unwrap_or(1));
            add_review_comment(world, &c[1], first, last)?;
            let comments = answer_comments(world);
            expect!(
                comments.len() == 1 && draft_comments(world).is_empty(),
                "the answer carries {}; the draft {}",
                show(&Value::Array(comments)),
                show(&Value::Array(draft_comments(world)))
            );
            remember_composer(world);
            Ok(())
        },
    );
    steps.step("the turn ends without an answer", |world, _, _| {
        let request_id = waiting_request(world)?;
        stream::set(
            world,
            "runtime-request",
            &request_id,
            json!({"status": "expired"}),
        )?;
        world.sync()
    });
    steps.step(
        &format!("{Q} is appended to the thread's ordinary draft without disturbing any queued-message edit"),
        |world, c, _| {
            let before = world.mc.part::<BeforeEnding>().clone();
            world.wait_for_with(
                |w| listed(w, "questions").is_empty(),
                |w| {
                    format!(
                        "the question to go; the questions are {}",
                        show(&Value::Array(listed(w, "questions")))
                    )
                },
            )?;
            world.sync()?;
            if let Some(edit) = &before.edit {
                // The edit on screen is as it was; its draft, set aside,
                // took the answer and comes back once the edit ends.
                let now = shown_edit(world);
                expect!(
                    now == *edit,
                    "the queued-message edit showed {}, now {}",
                    show(edit),
                    show(&now)
                );
                world.dispatch("composer.queue.edit.cancel", json!({}))?;
                world.wait_for("the edit to end", |w| {
                    w.state("composer")["editingQueuedRunId"].is_null()
                })?;
            }
            await_draft(world, &format!("{}\n\n{}", before.draft, c[0]))?;
            let files = crate::steps::composer_attach::carried(world);
            expect!(
                files == before.files,
                "the draft carries {files:?}, the answer held {:?}",
                before.files
            );
            let held: Vec<_> = before.comments.iter().map(comment_of).collect();
            let comments: Vec<_> = draft_comments(world).iter().map(comment_of).collect();
            expect!(
                comments == held,
                "the draft's review comments are {}, the answer held {}",
                show(&Value::Array(comments)),
                show(&Value::Array(held))
            );
            Ok(())
        },
    );
    steps.step(
        "untouched suggested answers are not copied into the draft",
        |world, _, _| {
            let draft = super::open_draft(world);
            expect!(
                !draft.contains("SQLite") && draft.matches("Postgres").count() == 1,
                "the draft reads {draft:?}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!(
            "the thread's draft holds {Q}, {Q} and the review comment on {Q} lines (\\d+) to (\\d+)"
        ),
        |world, c, _| {
            let before = std::mem::take(world.mc.part::<BeforeEnding>());
            let want = if before.draft.is_empty() {
                c[0].clone()
            } else {
                format!("{}\n\n{}", before.draft, c[0])
            };
            await_draft(world, &want)?;
            let files = crate::steps::composer_attach::carried(world);
            expect!(files == [c[1].clone()], "the draft carries {files:?}");
            let (first, last): (i64, i64) = (c[3].parse().unwrap_or(1), c[4].parse().unwrap_or(1));
            let comments = draft_comments(world);
            expect!(
                comments.len() == 1
                    && text(&comments[0]["filePath"]) == c[2]
                    && comments[0]["lineStart"] == json!(first)
                    && comments[0]["lineEnd"] == json!(last)
                    && text(&comments[0]["text"]) == REVIEW_NOTE,
                "the draft's review comments are {}",
                show(&Value::Array(comments))
            );
            Ok(())
        },
    );
    steps.step(
        "the question's answer no longer holds them",
        |world, _, _| {
            expect!(
                listed(world, "questions").is_empty()
                    && crate::steps::composer_attach::answer_files(world).is_empty()
                    && answer_comments(world).is_empty(),
                "the question still holds {}",
                show(&Value::Array(listed(world, "questions")))
            );
            // Returned once: the thread changing again brings nothing back twice.
            let draft = super::open_draft(world);
            let files = crate::steps::composer_attach::carried(world);
            let comments = draft_comments(world).len();
            stream::add_item(world, "assistant_message", json!({"text": "Noted."}))?;
            world.sync()?;
            let now = super::open_draft(world);
            let carried = crate::steps::composer_attach::carried(world);
            expect!(
                now == draft && carried == files && draft_comments(world).len() == comments,
                "the draft became {now:?} carrying {carried:?} and {} comments",
                draft_comments(world).len()
            );
            Ok(())
        },
    );
}

/// What the user typed into an answer another client then gave.
const HALF_WRITTEN: &str = "Use Postgres";
const HALF_FILE: &str = "schema.sql";

/// The request another client answers.
#[derive(Default)]
struct AnsweredElsewhere(String);

/// Whether nothing of the half-written answer is left: not in the question,
/// which no longer waits, and not in the thread's draft.
fn half_answer_gone(world: &mut World, when: &str) -> Outcome {
    let thread = thread_key(world);
    stream::look(world, &thread, true)?;
    world.sync()?;
    let questions = listed(world, "questions");
    let draft = super::open_draft(world);
    let files = crate::steps::composer_attach::carried(world);
    let comments = draft_comments(world);
    expect!(
        questions.is_empty() && draft.is_empty() && files.is_empty() && comments.is_empty(),
        "{when}, the questions are {}, the draft reads {draft:?} carrying {files:?} and {}",
        show(&Value::Array(questions)),
        show(&Value::Array(comments))
    );
    Ok(())
}

/// A question another client answered lets go of the answer this device
/// half wrote (upstream #25457): only one that ends unanswered gives it
/// back to the draft.
fn register_answered_elsewhere(steps: &mut Steps) {
    steps.step(
        &format!("the user typed an answer and attached a file to {Q} without sending"),
        |world, c, _| {
            settle_question(world)?;
            expect_question_shown(world, &c[0])?;
            let Some((id, _)) = asked(&c[0]) else {
                fail!("no question \"{}\" was asked", c[0]);
            };
            typed_answer(world, id, HALF_WRITTEN)?;
            crate::steps::composer_attach::attach_to_answer(world, HALF_FILE)?;
            let request = waiting_request(world)?;
            world.mc.part::<AnsweredElsewhere>().0 = request;
            Ok(())
        },
    );
    steps.step("the user opened another thread", |world, _, _| {
        let other = super::thread_b(world)?;
        stream::look(world, &other, true)
    });
    steps.step("another client answers the question", |world, _, _| {
        let request = world.mc.part::<AnsweredElsewhere>().0.clone();
        expect!(!request.is_empty(), "no question waits on an answer");
        record_answer(
            world,
            &json!({"requestId": request, "answers": {"database": "SQLite"}}),
        )?;
        world.sync()?;
        expect!(
            commands_of(world, "runtime-request.respond")?.is_empty(),
            "this device answered too: {}",
            world.describe_commands()
        );
        Ok(())
    });
    steps.step(
        "the typed answer and the file are gone, after a restart too",
        |world, _, _| {
            half_answer_gone(world, "back on the thread")?;
            world.restart()?;
            world.connect()?;
            world.sync()?;
            half_answer_gone(world, "after a restart")
        },
    );
    steps.step(
        "when the agent asks a new question it starts from its suggested answer",
        |world, _, _| {
            ask(world, &["Which database?".to_owned()])?;
            // After the restart no composer is on screen until one is shown.
            settle_question(world)?;
            expect_question_shown(world, "Which database?")?;
            let brick = composer_brick(world)?;
            let field = part(world, "questionAnswer-database")?;
            let typed = brick.text_of(world, field, "text");
            let picked = option_picked(world, "Postgres")? || option_picked(world, "SQLite")?;
            let files = crate::steps::composer_attach::answer_files(world);
            expect!(
                typed.is_empty()
                    && !picked
                    && files.is_empty()
                    && answer_comments(world).is_empty(),
                "the new question starts from \"{typed}\", picked {picked}, with files {}",
                show(&Value::Array(files))
            );
            Ok(())
        },
    );
}
