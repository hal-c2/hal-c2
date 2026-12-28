//! The thread's composer on the phone (mobile-qt's ComposerSteps): a turn
//! the agent works on, the send control that says what sending does, and
//! the queue under the composer, edited, cancelled and resumed by touch.
//! The thread's stream is stream.rs's, bound to the phone's thread by
//! `be_in_thread`.

use hal_c2_shell::controllers::settings::Settings;
use ljos::item::{KeyEvent, Modifiers, key};
use ljos::prelude::ApplicationState;
use serde_json::{Value as Json, json};

use crate::harness::{Failure, Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::terminal::press;
use crate::phone::thread::{be_in_thread, editor, open_thread, shown_thread};
use crate::steps::stream::{self, FakeStreams};
use crate::world::World;
use crate::{expect, fail};

/// What the composer steps carry from one step to the next (a World part).
#[derive(Default)]
struct Composing {
    /// The text of the message queued last.
    last_queued: String,
    /// The edit's text once the user changed it.
    edited_text: String,
    /// The thread's own draft when the edit started.
    prior_draft: String,
    /// The command the queue step is to have sent.
    expected_command: String,
    /// The run the agent is working on.
    run: String,
    /// The queued run whose card the user edited or removed.
    selected_run: String,
    /// How many `queue.resume` the MC had before the user resumed.
    resumes_before: usize,
}

fn composing(world: &mut World) -> &mut Composing {
    world.part::<Composing>()
}

pub(crate) fn composer(world: &World) -> Json {
    world.state("composer")
}

pub(crate) fn turn(world: &World) -> Json {
    world.state("turn")
}

pub(crate) fn screen_texts(world: &World) -> String {
    world.texts().join(" | ")
}

pub(crate) fn thread_id(world: &mut World) -> String {
    world.mc.part::<FakeStreams>().thread.clone()
}

/// The commands of a type the MC received, oldest first.
pub(crate) fn commands_of(world: &mut World, kind: &str) -> Outcome<Vec<Json>> {
    world.sync()?;
    Ok(world
        .mc
        .commands
        .iter()
        .filter(|command| text(&command["type"]) == kind)
        .cloned()
        .collect())
}

/// The thread's row on the MC, with `fields` over it.
pub(crate) fn update_row(world: &mut World, fields: Json) -> Outcome {
    let id = thread_id(world);
    let row = world
        .mc
        .threads
        .entry(id.clone())
        .or_insert_with(|| json!({"id": id}));
    if let (Some(row), Some(fields)) = (row.as_object_mut(), fields.as_object()) {
        for (k, v) in fields {
            row.insert(k.clone(), v.clone());
        }
    }
    let row = row.clone();
    world.mc.send_row(&id, &row);
    world.sync()
}

pub(crate) fn flag_of(world: &World, name: &str, property: &str) -> bool {
    world
        .find(name)
        .is_some_and(|item| world.flag(item, property))
}

/// A run of the thread, running, with the message that asked for it.
/// The run `working` started.
pub(crate) fn working_run(world: &mut World) -> String {
    composing(world).run.clone()
}

pub(crate) fn working(world: &mut World) -> Outcome {
    let run = stream::start_running(world)?;
    composing(world).run = run.clone();
    update_row(world, json!({"activeRunId": run, "latestRunId": run}))?;
    world.wait_until(
        |w| flag_of(w, "primaryAction", "stopMode"),
        |w| format!("the composer to offer Stop; it is {}", show(&composer(w))),
    )
}

/// A queued run behind the running turn and its message; `fields` are what
/// the message carries beyond its text.
pub(crate) fn queue(world: &mut World, typed: &str, fields: Json) -> Outcome {
    *composing(world) = Composing {
        run: composing(world).run.clone(),
        ..Composing::default()
    };
    let ordinal = {
        let fake = world.mc.part::<FakeStreams>();
        fake.ordinal += 1;
        fake.ordinal
    };
    let run = format!("run-{ordinal}");
    let message = format!("message:{run}");
    let mut row = json!({"id": message, "role": "user", "text": typed});
    if let Some(fields) = fields.as_object() {
        for (k, v) in fields {
            row[k] = v.clone();
        }
    }
    stream::set(world, "message", &message, row)?;
    stream::set(
        world,
        "run",
        &run,
        json!({"id": run, "ordinal": ordinal, "status": "queued", "queuePosition": ordinal,
               "userMessageId": message, "requestedAt": stream::iso(stream::now())}),
    )
}

/// The queued run showing `typed`, from what the composer lists.
pub(crate) fn queued_run(world: &World, typed: &str) -> Outcome<String> {
    for entry in turn(world)["queue"].as_array().cloned().unwrap_or_default() {
        if text(&entry["text"]) == typed {
            return Ok(text(&entry["runId"]));
        }
    }
    fail!(
        "\"{typed}\" is not queued; the turn is {}",
        show(&turn(world))
    )
}

/// Notes the queued run showing `typed` as the one the user acts on.
fn select_queued(world: &mut World, typed: &str) -> Outcome {
    let wanted = typed.to_owned();
    world.wait_until(
        |w| queued_run(w, &wanted).is_ok(),
        |w| format!("\"{wanted}\" in the queue; the turn is {}", show(&turn(w))),
    )?;
    composing(world).selected_run = queued_run(world, typed)?;
    Ok(())
}

/// The card's button for a queued message, touched as a finger does; a
/// folded queue is opened from its header first.
pub(crate) fn tap_queued(world: &mut World, button: &str, typed: &str) -> Outcome {
    let typed = typed.to_owned();
    world.wait_until(
        |w| queued_run(w, &typed).is_ok(),
        |w| format!("\"{typed}\" in the queue; the turn is {}", show(&turn(w))),
    )?;
    let name = format!("{button}-{}", queued_run(world, &typed)?);
    if world.find(&name).is_none() && world.find("queueToggle").is_some() {
        world.touch("queueToggle")?;
    }
    world.wait_until(
        |w| flag_of(w, &name, "visible"),
        |w| format!("{name}; the screen says: {}", screen_texts(w)),
    )?;
    world.touch(&name)?;
    world.sync()
}

pub(crate) fn input_text(world: &World) -> String {
    world
        .find("input")
        .map(|input| world.text_of(input, "text"))
        .unwrap_or_default()
}

pub(crate) fn wait_input(world: &mut World, wanted: &str) -> Outcome {
    let wanted = wanted.to_owned();
    world.wait_until(
        |w| input_text(w) == wanted,
        |w| {
            format!(
                "the composer to read \"{wanted}\"; it reads \"{}\"",
                input_text(w)
            )
        },
    )
}

/// The user touches the composer and types `typed` into it.
pub(crate) fn type_message(world: &mut World, typed: &str) -> Outcome {
    let input = editor(world)?;
    world.touch_item(input)?;
    world.type_text(typed)?;
    world.sync()
}

pub(crate) fn select_all(world: &mut World) -> Outcome {
    press(
        world,
        KeyEvent::press('A' as i32).with_modifiers(Modifiers::CONTROL),
    )
}

/// Editing from the card: the message goes into the composer.
fn start_edit(world: &mut World, typed: &str) -> Outcome {
    queue(world, typed, json!({}))?;
    composing(world).last_queued = typed.to_owned();
    composing(world).prior_draft = text(&composer(world)["text"]);
    tap_queued(world, "queueEdit", typed)?;
    editor(world)?;
    wait_input(world, typed)
}

pub(crate) fn write_follow_up(world: &mut World, behaviour: &str) -> Outcome {
    let engine = world.engine().clone();
    Settings::of(&engine).write_device(&engine, "followUpBehavior", json!(behaviour));
    world.pump()
}

/// The phone leaves the front, as it does before the system stops the app.
pub(crate) fn background(world: &mut World) -> Outcome {
    ljos::testing::set_application_state(world.engine(), ApplicationState::Inactive);
    world.pump()
}

/// The app leaves the front, is stopped and opened again.
pub(crate) fn close_and_open(world: &mut World) -> Outcome {
    world.quit()?;
    world.launch();
    world.open()
}

/// The reopened app, connected, in the thread titled `title`.
pub(crate) fn back_in_thread(world: &mut World, title: &str) -> Outcome {
    world.wait_until(
        |w| w.state("connection")["phase"] == "connected",
        |w| {
            format!(
                "the reopened app to connect; it is {}",
                show(&w.state("connection"))
            )
        },
    )?;
    world.wait_until(
        |w| w.find("threadScreen").is_some() || w.find("homeScreen").is_some(),
        |w| format!("a screen; the app says: {}", screen_texts(w)),
    )?;
    if world.find("threadScreen").is_none() {
        open_thread(world, title)?;
    }
    let title = title.to_owned();
    world.wait_until(
        |w| shown_thread(w) == title,
        |w| format!("{title}; the screen says: {}", screen_texts(w)),
    )?;
    editor(world).map(|_| ())
}

fn thread_title(world: &mut World) -> String {
    let id = thread_id(world);
    text(&world.mc.threads.get(&id).cloned().unwrap_or_default()["title"])
}

pub(crate) fn last_dispatch(world: &mut World) -> Outcome<Json> {
    commands_of(world, "message.dispatch")?
        .pop()
        .ok_or_else(|| {
            Failure(format!(
                "no message.dispatch; the MC has {}",
                world.describe_commands()
            ))
        })
}

/// A model at three reasoning levels; Opus, as Claude lists it, also offers
/// fast mode and a 200k or 1M context window.
fn claude_model(slug: &str, name: &str) -> Json {
    let levels: Vec<Json> = ["Low", "Medium", "High"]
        .iter()
        .map(|level| json!({"id": level.to_lowercase(), "label": level}))
        .collect();
    let mut descriptors = vec![json!({"id": "reasoningEffort", "label": "Reasoning",
                                      "type": "select", "options": levels, "currentValue": "low"})];
    if slug == "claude-opus" {
        descriptors.push(json!({"id": "fastMode", "label": "Fast Mode", "type": "boolean"}));
        descriptors.push(json!({"id": "contextWindow", "label": "Context Window", "type": "select",
                                "options": [{"id": "200k", "label": "200k"}, {"id": "1m", "label": "1M"}],
                                "currentValue": "200k"}));
    }
    json!({"slug": slug, "name": name, "capabilities": {"optionDescriptors": descriptors}})
}

/// The model the picker lists under `name`: its provider instance and slug.
pub(crate) fn listed_model(world: &World, name: &str) -> Outcome<(String, String)> {
    let instances = world.state("modelPicker")["instances"].clone();
    for instance in instances.as_array().into_iter().flatten() {
        for entry in instance["models"].as_array().into_iter().flatten() {
            if entry["name"] == name {
                return Ok((text(&instance["instanceId"]), text(&entry["slug"])));
            }
        }
    }
    fail!(
        "no provider offers {name}; the picker offers {}",
        show(&instances)
    )
}

/// Claude offers Sonnet and Opus, and the thread runs on neither: the user
/// picks `name` from the model picker.
pub(crate) fn pick_model(world: &mut World, name: &str) -> Outcome {
    crate::steps::settings::publish_providers(
        &mut world.mc,
        vec![
            json!({"instanceId": "claudeAgent", "driver": "claudeAgent", "displayName": "Claude",
                    "enabled": true, "installed": true, "status": "ready",
                    "models": [claude_model("claude-sonnet", "Sonnet"), claude_model("claude-opus", "Opus")]}),
        ],
    );
    world.sync()?;
    editor(world)?;
    world.wait_until(
        |w| listed_model(w, name).is_ok(),
        |w| {
            format!(
                "{name} to be offered; the picker is {}",
                show(&w.state("modelPicker"))
            )
        },
    )?;
    let (instance, slug) = listed_model(world, name)?;
    expect!(
        world.state("composer")["selectedModel"] != json!(slug),
        "the thread already runs on {name}"
    );
    pick_in_sheet(world, &instance, &slug)
}

/// The user touches the model button and `slug`'s row on `instance`'s rail.
pub(crate) fn pick_in_sheet(world: &mut World, instance: &str, slug: &str) -> Outcome {
    world.touch("modelPicker")?;
    let row = format!("modelPickerRow:{instance}:{slug}");
    let rail = format!("modelPickerProvider:{instance}");
    world.wait_until(
        |w| w.find(&row).is_some() || w.find(&rail).is_some(),
        |w| format!("the picker; the screen says: {}", screen_texts(w)),
    )?;
    if world.find(&row).is_none() {
        world.touch(&rail)?;
    }
    world.wait_until(
        |w| w.find(&row).is_some(),
        |w| format!("{slug} in the picker; the screen says: {}", screen_texts(w)),
    )?;
    world.touch(&row)?;
    world.wait_until(
        |w| w.state("composer")["selectedModel"] == json!(slug),
        |w| {
            format!(
                "the composer to choose {slug}; it is {}",
                show(&w.state("composer"))
            )
        },
    )?;
    world.wait_until(
        |w| w.find(&row).is_none(),
        |_| "the model picker to close".into(),
    )
}

/// The value of the chosen model's option `id`, as the composer has it.
fn option_value(world: &World, id: &str) -> Json {
    world.state("composer")["options"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|option| option["id"] == id)
        .map_or(Json::Null, |option| option["value"].clone())
}

fn shown(world: &World, name: &str) -> bool {
    world
        .find(name)
        .is_some_and(|item| world.flag(item, "visible"))
}

/// A row of an open list or menu reading `label`.
pub(crate) fn menu_row(world: &World, label: &str) -> Option<ljos::prelude::ObjectId> {
    world.find_where(|engine, item| {
        engine
            .to_js_string(&engine.read_by_name(item, "text"))
            .to_string()
            .eq_ignore_ascii_case(label)
            && matches!(
                engine.read_by_name(item, "highlighted"),
                ljos::prelude::Value::Bool(_)
            )
    })
}

/// The open overflow menu's row named `name`, and the submenu it opens.
fn overflow_row(
    world: &World,
    name: &str,
) -> Option<(ljos::prelude::ObjectId, Option<ljos::prelude::ObjectId>)> {
    use ljos::prelude::Value;
    let composer = world.find("composer")?;
    let Value::Object(menu) = world.read(composer, "overflowMenu") else {
        return None;
    };
    let engine = world.engine();
    let count = world.read(menu, "count").to_number() as usize;
    (0..count).find_map(|at| {
        let Ok(Value::Object(item)) =
            engine.invoke_by_name(menu, "itemAt", &[Value::from(at as f64)])
        else {
            return None;
        };
        let sub = match world.read(item, "subMenu") {
            Value::Object(sub) => Some(sub),
            _ => None,
        };
        let named = engine
            .to_js_string(&engine.read_by_name(sub.unwrap_or(item), "objectName"))
            .to_string();
        (named == name).then_some((item, sub))
    })
}

/// The row of the menu `sub` reading `label`, once it shows.
fn sub_row(
    world: &World,
    sub: ljos::prelude::ObjectId,
    label: &str,
) -> Option<ljos::prelude::ObjectId> {
    let engine = world.engine();
    let count = world.read(sub, "count").to_number() as usize;
    (0..count).find_map(|at| {
        match engine.invoke_by_name(sub, "itemAt", &[ljos::prelude::Value::from(at as f64)]) {
            Ok(ljos::prelude::Value::Object(item))
                if world.flag(item, "visible")
                    && engine
                        .to_js_string(&engine.read_by_name(item, "text"))
                        .to_string()
                        .eq_ignore_ascii_case(label) =>
            {
                Some(item)
            }
            _ => None,
        }
    })
}

/// The user touches the choice `label` of the list a picker opened.
fn choose(world: &mut World, label: Option<&str>) -> Outcome {
    let Some(label) = label else {
        return Ok(());
    };
    world.wait_until(
        |w| menu_row(w, label).is_some(),
        |w| {
            format!(
                "{label} to be offered; the screen says: {}",
                screen_texts(w)
            )
        },
    )?;
    let Some(item) = menu_row(world, label) else {
        fail!("{label} is not offered");
    };
    world.touch_item(item)
}

/// The user sets the option `id` to `value` from its toolbar chip `chip`,
/// or from the overflow chip's menu where the phone folded it: a picker's
/// choice by its `label`, a toggle by a touch.
pub(crate) fn set_option(
    world: &mut World,
    chip: &str,
    label: Option<&str>,
    id: &str,
    value: Json,
) -> Outcome {
    world.wait_until(
        |w| shown(w, chip) || shown(w, "composerOverflow"),
        |w| {
            format!(
                "the composer's {chip}; the screen says: {}",
                screen_texts(w)
            )
        },
    )?;
    if !shown(world, chip) {
        close_overflow(world)?;
        world.touch("composerOverflow")?;
        // The menu's rows are made without a parent, outside the phone's
        // tree: they are read from the menu itself, a toggle's row by its
        // name and a picker's by its submenu's.
        let row = format!("composerOverflow:{chip}");
        world.wait_until(
            |w| overflow_row(w, &row).is_some(),
            |w| {
                format!(
                    "{chip} in the overflow menu; the screen says: {}",
                    screen_texts(w)
                )
            },
        )?;
        let Some((item, sub)) = overflow_row(world, &row) else {
            fail!("{chip} is not in the overflow menu");
        };
        world.touch_item(item)?;
        if let Some(sub) = sub {
            let label = label.unwrap_or_default();
            world.wait_until(
                |w| sub_row(w, sub, label).is_some(),
                |w| {
                    format!(
                        "{label} in the {chip} menu; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )?;
            let Some(choice) = sub_row(world, sub, label) else {
                fail!("{label} is not offered");
            };
            world.touch_item(choice)?;
        }
    } else {
        world.touch(chip)?;
        choose(world, label)?;
    }
    world.wait_until(
        |w| option_value(w, id) == value,
        |w| {
            format!(
                "{id} to be {value}; the composer has {}",
                show(&w.state("composer")["options"])
            )
        },
    )?;
    close_overflow(world)
}

/// The overflow chip's menu, open while the chip is checked, closes.
fn close_overflow(world: &mut World) -> Outcome {
    let open = |w: &World| {
        w.find("composerOverflow")
            .is_some_and(|chip| w.flag(chip, "checked"))
    };
    if open(world) {
        world.touch("composerOverflow")?;
    }
    world.wait_until(|w| !open(w), |_| "the overflow menu to close".into())
}

/// The user sends "next turn"; the message the MC got runs on `name` with
/// the options `options` has.
fn next_message_runs(world: &mut World, name: &str, options: &[(&str, Json)]) -> Outcome {
    let (instance, slug) = listed_model(world, name)?;
    let before = commands_of(world, "message.dispatch")?.len();
    type_message(world, "next turn")?;
    world.touch("primaryAction")?;
    world.wait_until(
        |w| {
            w.mc.commands
                .iter()
                .filter(|command| command["type"] == "message.dispatch")
                .count()
                > before
        },
        |w| format!("the message; the MC has {}", w.describe_commands()),
    )?;
    let message = last_dispatch(world)?;
    let selection = &message["modelSelection"];
    let has = |id: &str, value: &Json| {
        selection["options"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|option| option["id"] == id && option["value"] == *value)
    };
    expect!(
        message["threadId"] == json!(thread_id(world))
            && selection["instanceId"] == json!(instance)
            && selection["model"] == json!(slug)
            && options.iter().all(|(id, value)| has(id, value)),
        "the message was {}",
        show(&message)
    );
    Ok(())
}

pub fn register(steps: &mut Steps) {
    // Each model has three reasoning levels and the thread runs at low:
    // picking Opus and high changes both.
    steps.step(
        &format!("the user picks the model {Q} with (low|medium|high) reasoning"),
        |world, c, _| {
            pick_model(world, &c[0])?;
            set_option(
                world,
                "effortPicker",
                Some(&c[1]),
                "reasoningEffort",
                json!(c[1]),
            )
        },
    );
    steps.step(
        &format!("the next message is sent to {Q} with (low|medium|high) reasoning"),
        |world, c, _| next_message_runs(world, &c[0], &[("reasoningEffort", json!(c[1]))]),
    );
    // Opus's other options, from the toolbar beside its reasoning picker.
    steps.step(
        &format!("the user picks the model {Q} with the 1M context window and fast mode on"),
        |world, c, _| {
            pick_model(world, &c[0])?;
            set_option(
                world,
                "optionPicker:contextWindow",
                Some("1M"),
                "contextWindow",
                json!("1m"),
            )?;
            set_option(
                world,
                "optionToggle:fastMode",
                None,
                "fastMode",
                json!(true),
            )
        },
    );
    steps.step(
        &format!("the next message is sent to {Q} with the 1M context window and fast mode on"),
        |world, c, _| {
            next_message_runs(
                world,
                &c[0],
                &[("contextWindow", json!("1m")), ("fastMode", json!(true))],
            )
        },
    );

    steps.step("the agent is working on a turn", |world, _, _| {
        working(world)
    });

    steps.step(
        &format!("the message {Q} is waiting for the current turn"),
        |world, c, _| {
            queue(world, &c[0], json!({}))?;
            composing(world).last_queued = c[0].clone();
            Ok(())
        },
    );
    // As apps/server-ex/lib/hal_c2/orchestration/delegation.ex queues it.
    steps.step(
        &format!("the result of the delegated task {Q} is waiting for the current turn"),
        |world, c, _| {
            let body = format!(
                "<delegated_task_result taskId=\"task:1\" title=\"{}\" status=\"completed\" childThreadId=\"thread-9\">\ndone\n</delegated_task_result>",
                c[0]
            );
            queue(
                world,
                &body,
                json!({"createdBy": "system",
                       "delegatedCompletion": {"taskId": "task:1", "status": "completed"},
                       "notification": {"summary": format!("{} finished", c[0]), "outcome": "completed"}}),
            )
        },
    );
    steps.step(&format!("the composer lists {Q} with {Q} waiting behind it"), |world, c, _| {
        // Every visible match: a Repeater's delegates are only in the item tree.
        fn texts(world: &World, prefix: &str) -> Vec<String> {
            let found = std::cell::RefCell::new(Vec::new());
            world.find_where(|engine, item| {
                let name = engine.to_js_string(&engine.read_by_name(item, "objectName")).to_string();
                if name.starts_with(prefix) && matches!(engine.read_by_name(item, "visible"), ljos::prelude::Value::Bool(true)) {
                    found.borrow_mut().push(engine.to_js_string(&engine.read_by_name(item, "text")).to_string());
                }
                false
            });
            found.into_inner()
        }
        let (first, behind) = (c[0].clone(), c[1].clone());
        world.wait_until(
            |w| texts(w, "queueText-") == [first.clone()] && texts(w, "queueWaiting-") == [behind.clone()],
            |w| {
                format!(
                    "the queue to list {first} then {behind}; it lists {:?}, then {:?}, of the turn {}",
                    texts(w, "queueText-"),
                    texts(w, "queueWaiting-"),
                    show(&turn(w))
                )
            },
        )
    });

    // ---- The queue, edited and cancelled from its card.
    steps.step(&format!("the user edits it to {Q}"), |world, c, _| {
        composing(world).expected_command = "queued-run.edit".into();
        let queued = composing(world).last_queued.clone();
        select_queued(world, &queued)?;
        tap_queued(world, "queueEdit", &queued)?;
        let input = editor(world)?;
        wait_input(world, &queued)?;
        world.touch_item(input)?;
        select_all(world)?;
        world.type_text(&c[0])?;
        expect!(
            input_text(world) == c[0],
            "the composer reads \"{}\"",
            input_text(world)
        );
        world.touch("primaryAction")?;
        world.sync()
    });
    steps.surface_step(
        &format!("{Q} runs after the current turn"),
        |world, c, _| {
            let expected = composing(world).expected_command.clone();
            expect!(!expected.is_empty(), "no step sent the edit or the resume");
            let sent = commands_of(world, &expected)?;
            expect!(
                !sent.is_empty(),
                "the MC to get {expected}; it has {}",
                world.describe_commands()
            );
            let last = sent.last().cloned().unwrap_or_default();
            let thread = thread_id(world);
            if expected == "queued-run.edit" {
                let selected = composing(world).selected_run.clone();
                expect!(
                    text(&last["text"]) == c[0]
                        && text(&last["threadId"]) == thread
                        && text(&last["runId"]) == selected,
                    "the edit of {selected} to carry {}; the MC has {}",
                    c[0],
                    world.describe_commands()
                );
                return Ok(());
            }
            // A resume: a new one, for this thread.
            let before = composing(world).resumes_before;
            expect!(
                sent.len() > before && text(&last["threadId"]) == thread,
                "a new queue.resume for {thread}; the MC has {}",
                world.describe_commands()
            );
            // The MC lets the held runs go; the message waits behind the
            // current turn, no longer held.
            let held: Vec<String> = turn(world)["queue"]
                .as_array()
                .cloned()
                .unwrap_or_default()
                .iter()
                .map(|entry| text(&entry["runId"]))
                .collect();
            for run in &held {
                stream::set(world, "run", run, json!({"queueHeld": false}))?;
            }
            let typed = c[0].clone();
            world.wait_until(
                |w| turn(w)["queueHeld"] == false && queued_run(w, &typed).is_ok(),
                |w| {
                    format!(
                        "\"{typed}\" queued and no longer held; the turn is {}",
                        show(&turn(w))
                    )
                },
            )?;
            world.wait_until(
                |w| w.find("queueHeld").is_none(),
                |w| {
                    format!(
                        "the held notice to go; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )
        },
    );
    steps.step("the user cancels it", |world, _, _| {
        let queued = composing(world).last_queued.clone();
        select_queued(world, &queued)?;
        tap_queued(world, "queueRemove", &queued)
    });
    steps.step("it does not run", |world, _, _| {
        let cancels = commands_of(world, "queued-run.cancel")?;
        let thread = thread_id(world);
        let selected = composing(world).selected_run.clone();
        expect!(
            cancels.len() == 1
                && text(&cancels[0]["threadId"]) == thread
                && text(&cancels[0]["runId"]) == selected,
            "the MC has {}",
            world.describe_commands()
        );
        Ok(())
    });

    // composer/queue-and-steer.feature, on the phone.
    // Its Background: the phone in the thread while its agent works.
    steps.surface_step(
        "a thread whose agent is working on a turn",
        |world, _, _| {
            world.mc.label = "My MacBook".into();
            be_in_thread(world, "Fix checkout")?;
            editor(world)?;
            working(world)
        },
    );
    steps.step(
        &format!("the user sends {Q} the opposite way from the phone"),
        |world, c, _| {
            type_message(world, &c[0])?;
            // A long press on the send control offers the other way.
            let action = world.item("primaryAction")?;
            crate::phone::terminal::hold(
                world,
                action,
                |w| flag_of(w, "sendModeSteer", "visible"),
                "steer way to send",
            )?;
            world.touch("sendModeSteer")?;
            world.sync()
        },
    );
    steps.step(
        "the user removes a queued message on the phone",
        |world, _, _| {
            queue(world, "later", json!({}))?;
            composing(world).last_queued = "later".into();
            select_queued(world, "later")?;
            tap_queued(world, "queueRemove", "later")
        },
    );
    steps.step("the queued message is cancelled", |world, _, _| {
        let thread = thread_id(world);
        world.wait_until(
            |w| {
                w.mc.commands
                    .iter()
                    .any(|command| command["type"] == "queued-run.cancel")
            },
            |w| format!("the cancel; the MC has {}", w.describe_commands()),
        )?;
        let cancels = commands_of(world, "queued-run.cancel")?;
        expect!(
            cancels.len() == 1
                && text(&cancels[0]["threadId"]) == thread
                && text(&cancels[0]["runId"]) == composing(world).selected_run,
            "the MC has {}",
            world.describe_commands()
        );
        Ok(())
    });

    steps.step(
        &format!("the user is editing the queued message {Q}"),
        |world, c, _| start_edit(world, &c[0]),
    );
    steps.step(
        &format!("the user is editing the queued message {Q} and has changed its text"),
        |world, c, _| {
            start_edit(world, &c[0])?;
            let input = editor(world)?;
            world.touch_item(input)?;
            world.type_text(" and more")?;
            let edited = input_text(world);
            composing(world).edited_text = edited.clone();
            // The controller has the text once the composer's debounce is through.
            world.wait_until(
                |w| text(&composer(w)["text"]) == edited,
                |w| {
                    format!(
                        "the draft to reach the controller; the composer is {}",
                        show(&composer(w))
                    )
                },
            )
        },
    );
    steps.surface_step("the user is editing a queued message", |world, _, _| {
        start_edit(world, "also update docs")
    });
    steps.step("the user clears the text and saves", |world, _, _| {
        let input = editor(world)?;
        world.touch_item(input)?;
        select_all(world)?;
        press(world, KeyEvent::press(key::BACKSPACE))?;
        expect!(
            input_text(world).is_empty(),
            "the composer reads \"{}\"",
            input_text(world)
        );
        world.touch("primaryAction")?;
        world.sync()
    });
    steps.step(
        "the user is told a queued message cannot be left empty",
        |world, _, _| {
            world.wait_until(
                |w| {
                    w.texts()
                        .iter()
                        .any(|t| t.contains("A queued message cannot be left empty"))
                },
                |w| format!("the notice; the screen says: {}", screen_texts(w)),
            )
        },
    );
    steps.step("the message is not changed", |world, _, _| {
        let edits = commands_of(world, "queued-run.edit")?;
        expect!(edits.is_empty(), "the MC has {}", world.describe_commands());
        Ok(())
    });
    steps.step("the composer's own draft is empty", |world, _, _| {
        let prior = composing(world).prior_draft.clone();
        expect!(
            prior.is_empty(),
            "the thread's draft before the edit read \"{prior}\""
        );
        Ok(())
    });
    steps.step(
        "the message starts running on another device",
        |world, _, _| {
            let run = format!("run-{}", world.mc.part::<FakeStreams>().ordinal);
            stream::set(world, "run", &run, json!({"status": "running"}))
        },
    );
    steps.step("the edit mode ends", |world, _, _| {
        world.wait_until(
            |w| composer(w)["editingQueuedRunId"].is_null(),
            |w| format!("the edit to end; the composer is {}", show(&composer(w))),
        )
    });
    steps.step("the edited text is in the composer", |world, _, _| {
        let edited = composing(world).edited_text.clone();
        world.wait_until(
            |w| text(&composer(w)["text"]) == edited,
            |w| format!("the edit; the composer is {}", show(&composer(w))),
        )
    });
    steps.step(
        "the user is told the message already started and the edit is back in the composer",
        |world, _, _| {
            world.wait_until(
                |w| {
                    show(&w.state("toasts")).contains("Your unsaved edit was kept in the composer.")
                        || w.texts()
                            .iter()
                            .any(|t| t.contains("Your unsaved edit was kept in the composer."))
                },
                |w| format!("the notice; the screen says: {}", screen_texts(w)),
            )
        },
    );
    steps.step("the app restarts", |world, _, _| {
        background(world)?;
        close_and_open(world)
    });
    steps.step("the composer is not in edit mode", |world, _, _| {
        let title = thread_title(world);
        back_in_thread(world, &title)?;
        world.wait_until(
            |w| composer(w)["editingQueuedRunId"].is_null(),
            |w| format!("no edit; the composer is {}", show(&composer(w))),
        )
    });
    steps.step(
        "the composer holds the draft the user had before the edit",
        |world, _, _| {
            let prior = composing(world).prior_draft.clone();
            let now = text(&composer(world)["text"]);
            expect!(
                now == prior,
                "the composer is {}; the draft before the edit read \"{prior}\"",
                show(&composer(world))
            );
            Ok(())
        },
    );

    // ---- A queue the MC holds after its restart.
    steps.step(
        &format!("{Q} was queued when {Q} restarted"),
        |world, c, _| {
            queue(world, &c[0], json!({}))?;
            let typed = c[0].clone();
            world.wait_until(
                |w| queued_run(w, &typed).is_ok(),
                |w| format!("\"{typed}\" in the queue; the turn is {}", show(&turn(w))),
            )?;
            for entry in turn(world)["queue"].as_array().cloned().unwrap_or_default() {
                stream::set(
                    world,
                    "run",
                    &text(&entry["runId"]),
                    json!({"queueHeld": true}),
                )?;
            }
            Ok(())
        },
    );
    steps.step("the user opens the queued messages", |world, _, _| {
        world.wait_until(
            |w| w.find("queueCard").is_some(),
            |w| format!("the queue; the screen says: {}", screen_texts(w)),
        )
    });
    steps.step("the user is told the queue is held", |world, _, _| {
        world.wait_until(
            |w| w.find("queueHeld").is_some(),
            |w| format!("the held queue; the screen says: {}", screen_texts(w)),
        )
    });
    // The desktop's mounts TurnRequests on its own; the phone's is under
    // the thread's composer.
    steps.surface_step("the user resumes the queue", |world, _, _| {
        composing(world).expected_command = "queue.resume".into();
        composing(world).resumes_before = commands_of(world, "queue.resume")?.len();
        world.wait_until(
            |w| flag_of(w, "queueResume", "visible"),
            |w| format!("the queue's Resume; the screen says: {}", screen_texts(w)),
        )?;
        world.touch("queueResume")?;
        world.sync()
    });

    // ---- The keyboard and the draft.
    steps.step("the user dismisses the keyboard", |world, _, _| {
        // The input method hides its keyboard: the input keeps its text,
        // and the keyboard's focus goes with the panel.
        let engine = world.engine().clone();
        if let Some(input) = world.find("input") {
            engine
                .write_by_name(input, "focus", ljos::prelude::Value::Bool(false))
                .map_err(|e| Failure(format!("could not drop the focus: {e:?}")))?;
        }
        world.sync()
    });
    steps.surface_step(&format!("the draft still reads {Q}"), |world, c, _| {
        let input = editor(world)?;
        let reads = world.text_of(input, "text");
        expect!(reads == c[0], "the composer reads \"{reads}\"");
        Ok(())
    });
    steps.step("the app is closed and reopened", |world, _, _| {
        // Right after the last key, inside Composer.qml's debounce: a phone
        // stops the app as it leaves the front, and what is typed has to be
        // kept by then.
        let typed = input_text(world);
        background(world)?;
        let kept = text(&composer(world)["text"]);
        expect!(
            kept == typed,
            "the app left the front without keeping the draft; the composer is {}",
            show(&composer(world))
        );
        close_and_open(world)
    });
    steps.step(
        &format!("the draft in {Q} still reads {Q}"),
        |world, c, _| {
            back_in_thread(world, &c[0])?;
            wait_input(world, &c[1])
        },
    );

    // ---- The send control.
    steps.step(
        "the agent is idle and the message leaves at once",
        |world, _, _| {
            editor(world)?;
            let idle = turn(world)["running"] != true;
            expect!(idle, "the agent is working: {}", show(&turn(world)));
            let before = commands_of(world, "message.dispatch")?.len();
            type_message(world, "fix the tests")?;
            world.touch("primaryAction")?;
            let thread = thread_id(world);
            world.wait_until(
                |w| {
                    w.mc.commands
                        .iter()
                        .filter(|c| c["type"] == "message.dispatch")
                        .count()
                        > before
                },
                |w| format!("the message to leave; the MC has {}", w.describe_commands()),
            )?;
            let message = last_dispatch(world)?;
            expect!(
                text(&message["threadId"]) == thread
                    && text(&message["text"]) == "fix the tests"
                    && message["dispatchMode"]["type"] == "start_immediately"
                    && message["deliveryIntent"] != "queue",
                "the MC was sent {}",
                show(&message)
            );
            Ok(())
        },
    );
    steps.step(
        "the agent is working and the follow-up setting is (queue|steer)",
        |world, c, _| {
            write_follow_up(world, &c[0])?;
            working(world)
        },
    );
    steps.step(&format!("the send control reads {Q}"), |world, c, _| {
        editor(world)?;
        if input_text(world).is_empty() {
            type_message(world, "tweak")?;
        }
        let wanted = c[0].clone();
        world.wait_until(
            |w| {
                w.find("primaryAction")
                    .is_some_and(|a| w.text_of(a, "label") == wanted)
            },
            |w| {
                format!(
                    "the send control to read {wanted}; it reads {}",
                    w.find("primaryAction")
                        .map(|a| w.text_of(a, "label"))
                        .unwrap_or_default()
                )
            },
        )
    });
    steps.step(
        &format!("the user sends {Q} to (run after the current turn|steer now)"),
        |world, c, _| {
            write_follow_up(
                world,
                if c[1] == "steer now" {
                    "steer"
                } else {
                    "queue"
                },
            )?;
            type_message(world, &c[0])?;
            world.touch("primaryAction")?;
            world.wait_until(
                |w| {
                    w.mc.commands
                        .iter()
                        .any(|m| m["type"] == "message.dispatch")
                },
                |w| format!("the message; the MC has {}", w.describe_commands()),
            )
        },
    );
    steps.step(
        "the message waits until the current turn ends",
        |world, _, _| {
            let message = last_dispatch(world)?;
            expect!(
                message["dispatchMode"]["type"] == "queue_after_active"
                    && message.get("deliveryIntent").is_none_or(Json::is_null),
                "the MC was sent {}",
                show(&message)
            );
            Ok(())
        },
    );
    steps.step(
        "the agent receives the message during the turn",
        |world, _, _| {
            let message = last_dispatch(world)?;
            expect!(
                message["deliveryIntent"] == "steer"
                    && message["dispatchMode"]["type"] == "start_immediately",
                "the MC was sent {}",
                show(&message)
            );
            Ok(())
        },
    );
    steps.step("the user stops the agent", |world, _, _| {
        expect!(
            flag_of(world, "primaryAction", "stopMode"),
            "the composer does not offer Stop"
        );
        world.touch("primaryAction")?;
        world.sync()
    });
    steps.surface_step("the turn ends", |world, _, _| {
        let interrupts = commands_of(world, "run.interrupt")?;
        let (run, thread) = (composing(world).run.clone(), thread_id(world));
        expect!(
            interrupts.len() == 1
                && text(&interrupts[0]["runId"]) == run
                && text(&interrupts[0]["threadId"]) == thread,
            "the MC has {}",
            world.describe_commands()
        );
        // The MC's projection ends the run it was told to.
        stream::set(
            world,
            "run",
            &run,
            json!({"status": "interrupted", "completedAt": stream::iso(stream::now())}),
        )?;
        update_row(world, json!({"activeRunId": null}))?;
        // The composer is back to sending once the MC says the run is over.
        world.wait_until(
            |w| composer(w)["isRunning"] != true && !flag_of(w, "primaryAction", "stopMode"),
            |w| format!("the turn to end; the composer is {}", show(&composer(w))),
        )
    });
}
