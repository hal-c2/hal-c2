//! The composer's field, a refused send, the queue's card and the model
//! control by touch (mobile/composer.feature).

use ljos::item::{KeyEvent, key};
use ljos::prelude::Value;
use serde_json::{Value as Json, json};

use crate::harness::{Failure, Outcome, Q, Steps, show, text};
use crate::phone::composer::{
    commands_of, composer, flag_of, input_text, last_dispatch, listed_model, pick_in_sheet,
    pick_model, queue, queued_run, screen_texts, tap_queued, turn, type_message, wait_input,
    working, working_run,
};
use crate::phone::composer_models::{button_reads, close_control, open_control, send};
use crate::phone::composer_phone::{number, scene_y, send_touched};
use crate::phone::terminal::press;
use crate::phone::thread::{editor, shown_thread};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::stream;
use crate::steps::terminal_context::send_the_message;
use crate::world::World;
use crate::{expect, fail};

const REPLY: &str = "Thanks";
/// The MC's refusal (HalC2.Settings).
const TURNED_OFF: &str = "Codex is turned off for this project. Turn it on in the project's \
                          provider settings or pick another provider.";

/// What these steps carry from one step to the next (a World part).
#[derive(Default)]
struct Editing {
    /// The keyboard's correction, taken by the touch on Send.
    correction: String,
    /// How tall one line of the draft and the resting field are.
    line: f64,
    resting: f64,
    /// The queued message the scenario names.
    queued: String,
}

fn editing(world: &mut World) -> &mut Editing {
    world.part::<Editing>()
}

fn measure(world: &World, name: &str, property: &str) -> f64 {
    world
        .find(name)
        .map(|item| number(world, item, property))
        .unwrap_or_default()
}

/// The field holds two lines, and not a third, over the controls.
fn two_lines(world: &mut World) -> Outcome {
    let line = measure(world, "input", "contentHeight");
    editing(world).line = line;
    expect!(line > 0.0, "the draft has no line");
    let fits = |w: &World| {
        let height = measure(w, "promptScroll", "height");
        height >= line * 2.0 - 1.0 && height < line * 3.0
    };
    world.wait_until(fits, |w| {
        format!(
            "two lines of {line}; the field is {}",
            measure(w, "promptScroll", "height")
        )
    })?;
    let (field, controls) = (world.item("promptScroll")?, world.item("toolbar")?);
    let bottom = scene_y(world, field)? + number(world, field, "height");
    let top = scene_y(world, controls)?;
    expect!(
        bottom <= top + 1.0,
        "the draft ends at {bottom}, the controls start at {top}"
    );
    Ok(())
}

fn register_field(steps: &mut Steps) {
    steps.step(
        &format!("the user typed {Q} and the keyboard offers to correct it to {Q}"),
        |world, c, _| {
            // The last word is still the keyboard's.
            let Some((kept, word)) = c[0].rsplit_once(' ') else {
                fail!("no word to correct in \"{}\"", c[0]);
            };
            type_message(world, &format!("{kept} "))?;
            let taken = world.preedit(word)?;
            expect!(taken, "the composer takes no input method");
            editing(world).correction = c[1].clone();
            Ok(())
        },
    );
    steps.surface_step("the user sends the message", |world, _, _| {
        if world.part::<Scenario>().file != "mobile/composer.feature" {
            return send_the_message(world);
        }
        let correction = std::mem::take(&mut editing(world).correction);
        if !correction.is_empty() {
            world.preedit(&correction)?;
        }
        send_touched(world)
    });
    steps.step("the composer is empty afterwards", |world, _, _| {
        // Past the field's debounced edit, when a late word would return.
        world.advance(1000)?;
        world.sync()?;
        let input = world.item("input")?;
        let (reads, composing) = (input_text(world), world.text_of(input, "preeditText"));
        let held = text(&composer(world)["text"]);
        expect!(
            reads.is_empty() && composing.is_empty() && held.is_empty(),
            "the field reads \"{reads}\" and composes \"{composing}\"; the draft is \"{held}\""
        );
        Ok(())
    });

    steps.step(
        &format!("the user is typing a one-word reply in {Q}"),
        |world, c, _| {
            let shown = shown_thread(world);
            expect!(shown == c[0], "the screen shows \"{shown}\"");
            type_message(world, REPLY)
        },
    );
    steps.step(
        "the draft sits above the composer's controls with room for two lines",
        |world, _, _| {
            two_lines(world)?;
            editing(world).resting = measure(world, "promptScroll", "height");
            Ok(())
        },
    );
    steps.step("the draft no longer fits on two lines", |world, _, _| {
        world.type_text(&" for the fix".repeat(12))?;
        world.sync()?;
        let line = editing(world).line;
        let written = measure(world, "input", "contentHeight");
        expect!(written > line * 2.5, "the draft is {written} tall");
        Ok(())
    });
    steps.step(
        "the composer grows with it up to two fifths of the window's height, then scrolls",
        |world, _, _| {
            let resting = editing(world).resting;
            let line = editing(world).line;
            let height = |w: &World| measure(w, "promptScroll", "height");
            let written = |w: &World| measure(w, "input", "contentHeight");
            world.wait_until(
                |w| height(w) > resting && height(w) >= written(w) - 1.0,
                |w| format!("room for {}; the field is {}", written(w), height(w)),
            )?;
            world.type_text(&" and the tests".repeat(60))?;
            world.sync()?;
            let most = crate::phone::PHONE.1 * 0.4;
            let card = |w: &World| measure(w, "composerCard", "height");
            world.wait_until(
                |w| card(w) <= most + 1.0 && card(w) > most - line * 2.0,
                |w| format!("a card of {most}; it is {}", card(w)),
            )?;
            // The end being typed is in view: the text above it scrolled.
            let field = world.item("promptScroll")?;
            let Value::Object(flick) = world.read(field, "contentItem") else {
                fail!("the field does not scroll");
            };
            let scrolled = number(world, flick, "contentY");
            expect!(
                written(world) > height(world) + line && scrolled > line,
                "{} is written in {}, scrolled by {scrolled}",
                written(world),
                height(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the user deletes back to a one-word reply",
        |world, _, _| {
            let input = world.item("input")?;
            let end = input_text(world).encode_utf16().count() as f64;
            world
                .engine()
                .invoke_by_name(
                    input,
                    "select",
                    &[Value::from(REPLY.len() as f64), Value::from(end)],
                )
                .map_err(|e| Failure(format!("the field: {e:?}")))?;
            press(world, KeyEvent::press(key::BACKSPACE))?;
            wait_input(world, REPLY)
        },
    );
    steps.step("the draft has room for two lines again", |world, _, _| {
        two_lines(world)?;
        let resting = editing(world).resting;
        let now = measure(world, "promptScroll", "height");
        expect!(
            (now - resting).abs() < 1.0,
            "the field was {resting} and is {now}"
        );
        Ok(())
    });
}

fn register_refusal(steps: &mut Steps) {
    steps.step(
        "the thread's project turned off the provider of its selected model",
        |world, _, _| {
            world
                .mc
                .refusals
                .insert("message.dispatch".into(), TURNED_OFF.into());
            Ok(())
        },
    );
    steps.step(&format!("{Q} is back in the composer"), |world, c, _| {
        let sent = commands_of(world, "message.dispatch")?;
        expect!(
            sent.len() == 1 && text(&sent[0]["text"]) == c[0],
            "the MC was sent {}",
            show(&json!(sent))
        );
        wait_input(world, &c[0])
    });
    steps.step(
        "the reason above it says the provider is turned off for this project and to turn it on in the project's provider settings",
        |world, _, _| {
            let reason = |w: &World| {
                w.find_where(|engine, item| {
                    engine
                        .to_js_string(&engine.read_by_name(item, "text"))
                        .to_string()
                        .contains(TURNED_OFF)
                })
            };
            world.wait_until(
                |w| reason(w).is_some(),
                |w| format!("the reason; the screen says: {}", screen_texts(w)),
            )?;
            let Some(shown) = reason(world) else {
                fail!("the reason went away");
            };
            let bottom = scene_y(world, shown)? + number(world, shown, "height");
            let input = world.item("input")?;
            let top = scene_y(world, input)?;
            expect!(bottom <= top, "the reason ends at {bottom}, the draft starts at {top}");
            Ok(())
        },
    );
}

fn register_queue(steps: &mut Steps) {
    steps.step(
        &format!("the agent is working and {Q} is queued"),
        |world, c, _| {
            editor(world)?;
            working(world)?;
            queue(world, &c[0], json!({}))?;
            editing(world).queued = c[0].clone();
            world.wait_until(
                |w| queued_run(w, &c[0]).is_ok(),
                |w| format!("\"{}\" queued; the turn is {}", c[0], show(&turn(w))),
            )
        },
    );
    steps.step(
        &format!("the user is editing {Q} in the composer"),
        |world, c, _| {
            tap_queued(world, "queueEdit", &c[0])?;
            wait_input(world, &c[0])
        },
    );
    steps.step(&format!("{Q} is marked as being edited"), |world, c, _| {
        let run = queued_run(world, &c[0])?;
        let row = format!("queueText-{run}");
        world.wait_until(
            |w| {
                w.find(&row)
                    .is_some_and(|item| w.text_of(item, "text") == c[0])
                    && flag_of(w, &format!("queueEditCancel-{run}"), "visible")
            },
            |w| format!("the row's mark; the screen says: {}", screen_texts(w)),
        )?;
        let editing_run = composer(world)["editingQueuedRunId"].clone();
        expect!(editing_run == json!(run), "the edit is of {editing_run}");
        Ok(())
    });
    steps.step(
        "it cannot be edited or steered until the edit ends",
        |world, _, _| {
            let queued = editing(world).queued.clone();
            let run = queued_run(world, &queued)?;
            let offered = |w: &World| {
                ["queueEdit", "queueSendNow"]
                    .map(|button| flag_of(w, &format!("{button}-{run}"), "visible"))
            };
            expect!(
                offered(world) == [false, false],
                "edit and steer are offered: {:?}",
                offered(world)
            );
            world.touch(&format!("queueEditCancel-{run}"))?;
            world.wait_until(
                |w| offered(w) == [true, true],
                |w| format!("both once the edit ended; {:?}", offered(w)),
            )
        },
    );

    steps.step("the user has the queued messages open", |world, _, _| {
        if !flag_of(world, "queueList", "visible") {
            world.touch("queueToggle")?;
        }
        world.wait_until(
            |w| flag_of(w, "queueList", "visible"),
            |w| format!("the queue; the screen says: {}", screen_texts(w)),
        )
    });
    // One message removed, another started: each leaves the queue its way,
    // and it stays open while the other waits.
    steps.step(
        "the queued message starts running or is removed",
        |world, _, _| {
            let removed = editing(world).queued.clone();
            let run = queued_run(world, &removed)?;
            queue(world, "run the linter", json!({}))?;
            tap_queued(world, "queueRemove", &removed)?;
            let cancels = commands_of(world, "queued-run.cancel")?;
            expect!(
                cancels.len() == 1 && cancels[0]["runId"] == json!(run),
                "the MC has {}",
                world.describe_commands()
            );
            stream::set(world, "run", &run, json!({"status": "cancelled"}))?;
            world.wait_until(
                |w| queued_run(w, &removed).is_err() && flag_of(w, "queueList", "visible"),
                |w| format!("one message left; the turn is {}", show(&turn(w))),
            )?;
            let next = queued_run(world, "run the linter")?;
            let ran = working_run(world);
            stream::set(world, "run", &ran, json!({"status": "completed"}))?;
            stream::set(world, "run", &next, json!({"status": "running"}))
        },
    );
    steps.step("the queued messages close", |world, _, _| {
        world.wait_until(
            |w| !flag_of(w, "queueCard", "visible") && !flag_of(w, "queueList", "visible"),
            |w| format!("no queue; the screen says: {}", screen_texts(w)),
        )
    });
    steps.step("the user is back in the thread", |world, _, _| {
        let shown = shown_thread(world);
        expect!(shown == "Fix checkout", "the screen shows \"{shown}\"");
        type_message(world, "thanks")?;
        wait_input(world, "thanks")
    });
}

fn register_model(steps: &mut Steps) {
    steps.step(&format!("the composer is using {Q}"), |world, c, _| {
        pick_model(world, &c[0])
    });
    steps.step(
        &format!("the user picks {Q} in the model control"),
        |world, c, _| {
            let (instance, slug) = listed_model(world, &c[0])?;
            pick_in_sheet(world, &instance, &slug)
        },
    );
    steps.step(&format!("the composer uses {Q}"), |world, c, _| {
        let (_, slug) = listed_model(world, &c[0])?;
        button_reads(world, &slug)
    });
    steps.step(
        &format!("closing the model control keeps {Q}"),
        |world, c, _| {
            let (instance, slug) = listed_model(world, &c[0])?;
            // Choosing closed it; opened again, it closes without a choice.
            open_control(world)?;
            close_control(world)?;
            button_reads(world, &slug)?;
            send(world, "next turn")?;
            let selection: Json = last_dispatch(world)?["modelSelection"].clone();
            expect!(
                selection["instanceId"] == json!(instance) && selection["model"] == json!(slug),
                "the message runs on {}",
                show(&selection)
            );
            Ok(())
        },
    );
}

pub fn register(steps: &mut Steps) {
    register_field(steps);
    register_refusal(steps);
    register_queue(steps);
    register_model(steps);
}
