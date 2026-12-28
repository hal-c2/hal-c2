//! Answering the agent's questions on the phone
//! (composer/question-answers.feature, mobile-qt's QuestionSteps.cpp): the
//! card above the composer, its options and answers touched as a finger
//! does.

use ljos::prelude::ObjectId;
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::composer::{commands_of, screen_texts, turn, update_row, working};
use crate::phone::tablet::on_screen;
use crate::phone::thread::be_in_thread;
use crate::steps::stream;
use crate::world::World;
use crate::{expect, fail};

/// The questions a step can ask, by their text: the id the answer goes
/// under and the options offered.
fn asked(question: &str) -> Option<(&'static str, [&'static str; 2])> {
    match question {
        "Which database?" => Some(("database", ["Postgres", "SQLite"])),
        "Which cache?" => Some(("cache", ["Redis", "Memcached"])),
        _ => None,
    }
}

/// The question the composer shows first.
fn shown(world: &World) -> Json {
    turn(world)["questions"][0].clone()
}

/// `question` as the agent asks it, with the options `asked` gives it.
fn question(asked_text: &str, multi_select: bool, custom: bool) -> Outcome<Json> {
    let Some((_, labels)) = asked(asked_text) else {
        fail!("no question \"{asked_text}\" to ask");
    };
    Ok(offering(asked_text, &labels, multi_select, custom))
}

pub(crate) fn offering(
    asked_text: &str,
    labels: &[&str],
    multi_select: bool,
    custom: bool,
) -> Json {
    let id = asked(asked_text).map_or("question", |(id, _)| id);
    json!({"id": id, "header": id, "question": asked_text, "multiSelect": multi_select,
              "allowCustomAnswer": custom,
              "options": labels.iter().map(|label| json!({"label": label, "description": ""})).collect::<Vec<_>>()})
}

/// `questions` in one new request, in place of the one shown; its session
/// takes the answer as `capability` says.
pub(crate) fn ask(world: &mut World, questions: Vec<Json>, capability: &str) -> Outcome {
    let before = text(&shown(world)["requestId"]);
    if !before.is_empty() {
        stream::set(
            world,
            "runtime-request",
            &before,
            json!({"status": "resolved"}),
        )?;
    }
    let id = format!(
        "request-{}",
        world.mc.part::<stream::FakeStreams>().ordinal + 1
    );
    stream::set(
        world,
        "runtime-request",
        &id,
        json!({"id": id, "status": "pending", "responseCapability": {"type": capability}}),
    )?;
    stream::add_item(
        world,
        "user_input_request",
        json!({"requestId": id, "status": "waiting", "questions": questions}),
    )?;
    let wanted = id.clone();
    world.wait_until(
        move |w| text(&shown(w)["requestId"]) == wanted,
        |w| format!("the question to be asked; the turn is {}", show(&turn(w))),
    )
}

/// The card's control `name`, once a pick is no longer about to move it on.
fn part(world: &mut World, name: &str) -> Outcome<ObjectId> {
    world.wait_until(
        |w| {
            w.find("turnRequests")
                .is_some_and(|requests| !w.flag(requests, "advancing"))
        },
        |_| "the pick to settle".into(),
    )?;
    world.item(name)
}

fn tap(world: &mut World, name: &str) -> Outcome {
    let item = part(world, name)?;
    world.touch_item(item)?;
    world.sync()
}

fn picked(world: &World, label: &str) -> bool {
    world
        .find(&format!("questionOption-{label}"))
        .is_some_and(|option| world.flag(option, "checked"))
}

fn title(world: &World) -> String {
    world
        .find("questionTitle")
        .filter(|&t| on_screen(world.engine(), t))
        .map(|t| world.text_of(t, "text"))
        .unwrap_or_default()
}

pub(crate) fn wait_title(world: &mut World, wanted: &str) -> Outcome {
    let wanted = wanted.to_owned();
    world.wait_until(
        {
            let wanted = wanted.clone();
            move |w| title(w) == wanted
        },
        move |w| format!("\"{wanted}\"; the card asks \"{}\"", title(w)),
    )
}

fn answers_sent(world: &mut World) -> Outcome<Vec<Json>> {
    commands_of(world, "runtime-request.respond")
}

fn first_option(asked_text: &str) -> Outcome<&'static str> {
    match asked(asked_text) {
        Some((_, labels)) => Ok(labels[0]),
        None => fail!("no question \"{asked_text}\" was asked"),
    }
}

/// Waits for the card to ask `asked_text`, when that is one of the questions
/// the steps ask and a question card is up.
pub(crate) fn card_asks(world: &mut World, asked_text: &str) -> Option<Outcome> {
    (asked(asked_text).is_some() && world.find("questionTitle").is_some())
        .then(|| wait_title(world, asked_text))
}

/// The user touches `question`'s own answer field and types.
fn type_answer(world: &mut World, typed: &str, question: &str) -> Outcome {
    let Some((id, _)) = asked(question) else {
        fail!("no question \"{question}\" was asked");
    };
    wait_title(world, question)?;
    let field = part(world, &format!("questionAnswer-{id}"))?;
    world.touch_item(field)?;
    world.type_text(typed)?;
    world.sync()?;
    let read = world.text_of(field, "text");
    expect!(read == typed, "the answer reads \"{read}\"");
    Ok(())
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        &format!("the user types {Q} as the answer to {Q}"),
        |world, c, _| type_answer(world, &c[0], &c[1]),
    );
    steps.surface_step(
        &format!("the user went on to {Q} without answering {Q}"),
        |world, c, _| {
            wait_title(world, &c[1])?;
            tap(world, "questionNext")?;
            wait_title(world, &c[0])
        },
    );
    steps.surface_step(&format!("the answer button reads {Q}"), |world, c, _| {
        let wanted = c[0].clone();
        world.wait_until(
            move |w| {
                w.find("questionSubmit").is_some_and(|button| {
                    on_screen(w.engine(), button) && w.text_of(button, "text") == wanted
                })
            },
            |w| format!("the answer button; the screen says: {}", screen_texts(w)),
        )
    });
    steps.surface_step("the user presses the answer button", |world, _, _| {
        tap(world, "questionSubmit")
    });
    // The Background: the phone in the thread, its agent asking.
    steps.surface_step(
        &format!("the agent has asked {Q} with options {Q} and {Q}"),
        |world, c, _| {
            be_in_thread(world, "Pick a database")?;
            working(world)?;
            update_row(world, json!({"hasPendingUserInput": true}))?;
            let asked = offering(&c[0], &[&c[1], &c[2]], false, true);
            ask(world, vec![asked], "live")
        },
    );
    steps.step(
        "the agent asked a question and its session can no longer take the answer",
        |world, _, _| {
            let asked = question("Which database?", false, true)?;
            ask(world, vec![asked], "not_resumable")
        },
    );
    steps.step(
        "the question allows only its listed options",
        |world, _, _| {
            let asked = question("Which database?", false, false)?;
            ask(world, vec![asked], "live")
        },
    );
    steps.step(
        &format!("the user typed {Q} as the answer to {Q}"),
        |world, c, _| type_answer(world, &c[0], &c[1]),
    );
    steps.step("the user folds the question panel away", |world, _, _| {
        tap(world, "questionFold")
    });
    steps.step(
        "the conversation can be read and the question stays pending",
        |world, _, _| {
            let controls = [
                "questionOption-Postgres",
                "questionOption-Redis",
                "questionAnswer-database",
                "questionAnswer-cache",
                "questionSubmit",
            ];
            world.wait_until(
                move |w| {
                    controls
                        .iter()
                        .all(|name| w.find(name).is_none_or(|item| !on_screen(w.engine(), item)))
                },
                |w| {
                    format!(
                        "the question's options to fold away; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )?;
            expect!(
                !title(world).is_empty(),
                "the folded question shows no title"
            );
            let request = shown(world);
            expect!(
                request["canRespond"] == json!(true) && request["responding"] != json!(true),
                "the question is no longer pending: {}",
                show(&request)
            );
            expect!(
                answers_sent(world)?.is_empty(),
                "folding the question answered it"
            );
            Ok(())
        },
    );
    steps.step("the user opens the question panel again", |world, _, _| {
        tap(world, "questionFold")
    });
    steps.step(
        &format!("{Q} still reads {Q} and {Q} still has {Q} picked"),
        |world, c, _| {
            let Some((id, _)) = asked(&c[0]) else {
                fail!("no question \"{}\" was asked", c[0]);
            };
            wait_title(world, &c[0])?;
            let field = part(world, &format!("questionAnswer-{id}"))?;
            let read = world.text_of(field, "text");
            expect!(
                on_screen(world.engine(), field) && read == c[1],
                "the answer to {} reads \"{read}\"",
                c[0]
            );
            tap(world, "questionPrevious")?;
            wait_title(world, &c[2])?;
            expect!(picked(world, &c[3]), "\"{}\" is no longer picked", c[3]);
            Ok(())
        },
    );
    steps.step("the user cannot submit an answer to it", |world, _, _| {
        let submit = part(world, "questionSubmit")?;
        let option = world.item("questionOption-Postgres")?;
        let field = world.item("questionAnswer-database")?;
        expect!(
            !world.flag(submit, "enabled")
                && !world.flag(option, "enabled")
                && !world.flag(field, "enabled"),
            "the question's controls still take an answer"
        );
        // A touch on the option takes nothing either.
        let _ = world.touch_item(option);
        world.sync()?;
        expect!(
            !picked(world, "Postgres") && answers_sent(world)?.is_empty(),
            "an answer was taken"
        );
        Ok(())
    });
    steps.step(
        &format!("the user submitted the answer to {Q}"),
        |world, c, _| {
            world.mc.hold("answers");
            // One question that takes one answer is sent by the pick.
            let label = first_option(&c[0])?;
            tap(world, &format!("questionOption-{label}"))
        },
    );
    steps.step(
        "the answer is still on its way to the agent",
        |world, _, _| {
            world.wait_until(
                |w| shown(w)["responding"] == json!(true),
                |w| {
                    format!(
                        "the answer to be on its way; the turn is {}",
                        show(&turn(w))
                    )
                },
            )
        },
    );
    steps.step("submitting is unavailable", |world, _, _| {
        let submit = world.item("questionSubmit")?;
        expect!(
            !world.flag(submit, "enabled"),
            "the answer can be submitted again"
        );
        let sent = answers_sent(world)?.len();
        expect!(sent == 1, "the answer was sent {sent} times");
        world.mc.drop_held();
        Ok(())
    });
    steps.step(&format!("the user picked {Q} and {Q}"), |world, c, _| {
        tap(world, &format!("questionOption-{}", c[0]))?;
        tap(world, &format!("questionOption-{}", c[1]))
    });
    // An option of the questions asked here: review-diffs' "picks … again"
    // stays the shared one.
    steps.surface_step(
        "the user picks \"(Postgres|SQLite|Redis|Memcached)\" again",
        |world, c, _| tap(world, &format!("questionOption-{}", c[0])),
    );
    steps.step(&format!("only {Q} is picked"), |world, c, _| {
        for label in ["Postgres", "SQLite"] {
            let is = picked(world, label);
            expect!(
                is == (label == c[0]),
                "{label} is {}picked",
                if is { "" } else { "not " }
            );
        }
        Ok(())
    });
    steps.step(
        "the user submits without picking an option",
        |world, _, _| {
            let field = world.find("questionAnswer-database");
            expect!(
                field.is_none_or(|f| !on_screen(world.engine(), f)),
                "the question offers a typed answer"
            );
            // Nothing picked, nothing to submit: the button cannot be tapped.
            let submit = part(world, "questionSubmit")?;
            expect!(
                !world.flag(submit, "enabled"),
                "an empty answer can be submitted"
            );
            let _ = world.touch_item(submit);
            world.sync()
        },
    );
    // Neither an answer nor a message reached the MC.
    steps.surface_step("nothing is sent", |world, _, _| {
        world.sync()?;
        for command in &world.mc.commands {
            let kind = text(&command["type"]);
            expect!(
                kind != "runtime-request.respond" && kind != "message.dispatch",
                "the agent was sent {}",
                show(command)
            );
        }
        Ok(())
    });
    steps.step(&format!("the user answered only {Q}"), |world, c, _| {
        let label = first_option(&c[0])?;
        tap(world, &format!("questionOption-{label}"))?;
        // The pick moves on to the question still unanswered.
        world.wait_until(
            |w| {
                w.find("questionOption-Redis")
                    .is_some_and(|o| on_screen(w.engine(), o))
            },
            |w| format!("the next question; the screen says: {}", screen_texts(w)),
        )
    });
    steps.step("the answers cannot be submitted", |world, _, _| {
        let submit = part(world, "questionSubmit")?;
        expect!(
            !world.flag(submit, "enabled"),
            "half the answers can be submitted"
        );
        expect!(
            answers_sent(world)?.is_empty(),
            "half the answers were sent"
        );
        Ok(())
    });
    steps.step(&format!("the user answers {Q} too"), |world, c, _| {
        // A pick on the last question sends them all.
        let label = first_option(&c[0])?;
        tap(world, &format!("questionOption-{label}"))
    });
    steps.step("both answers are sent together", |world, _, _| {
        world.wait_until(
            |w| {
                w.mc.commands
                    .iter()
                    .any(|c| c["type"] == "runtime-request.respond")
            },
            |w| format!("the answers; the MC has {}", w.describe_commands()),
        )?;
        let sent = answers_sent(world)?;
        let answers = &sent[0]["answers"];
        expect!(
            sent.len() == 1
                && answers["database"] == json!("Postgres")
                && answers["cache"] == json!("Redis"),
            "the agent was sent {}",
            show(&sent[0])
        );
        Ok(())
    });
}
