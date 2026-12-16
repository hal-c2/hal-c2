//! Stop and Force stop of a thread's turn (features/mc/orchestration/
//! runs.feature, upstream #27252): the client's side. The user's Stop is
//! `run.interrupt`; the MC records it as the run's interrupt request item,
//! flags it `unresponsiveAt` when the agent did not answer in 15 s, and
//! ends the run with an interrupt result. The fake MC writes what
//! apps/server-ex would; the thread says so in the ThreadNotice brick, and
//! Force stop there is `run.force-stop` of the run Stop went to.

use serde_json::{Value as Json, json};

use super::run_notice::{notice_says, seen, thread_view};
use super::stream::{FakeStreams, describe, iso, now, set, settle_run, start_run};
use super::thread_menu::{pick, update_row};
use crate::harness::{Outcome, Q, Steps, show};
use crate::world::World;
use crate::{expect, fail};
use hal_c2_shell::controllers::keybindings::Keymap;

/// The run Stop went to, and the commands sent before the user acted.
#[derive(Default)]
struct Stopped {
    run: String,
    commands_before: usize,
}

fn thread_id(world: &mut World) -> String {
    world.mc.part::<FakeStreams>().thread.clone()
}

fn begin_run(world: &mut World) -> Outcome<String> {
    let run = start_run(world, 0, "running")?;
    let thread = thread_id(world);
    update_row(world, &thread, |row| {
        row.insert("activeRunId".into(), json!(run));
        row.insert("latestRunId".into(), json!(run));
    })?;
    world.part::<Stopped>().run = run.clone();
    Ok(run)
}

fn request_id(run: &str) -> String {
    format!("turn-item:run:{run}:signal:interrupt-request")
}

/// The last command of `kind` the client sent since command `before`.
fn sent(world: &World, before: usize, kind: &str) -> Option<Json> {
    world.mc.commands[before.min(world.mc.commands.len())..]
        .iter()
        .rev()
        .find(|command| command["type"] == json!(kind))
        .cloned()
}

/// The command of `kind` the client sends after the user acted.
fn wait_sent(world: &mut World, kind: &str) -> Outcome<Json> {
    let before = world.part::<Stopped>().commands_before;
    let wanted = kind.to_owned();
    world.wait_for_with(
        move |w| sent(w, before, &wanted).is_some(),
        move |w| {
            format!(
                "the client to send {kind}; it sent {}",
                w.describe_commands()
            )
        },
    )?;
    Ok(sent(world, before, kind).unwrap_or(Json::Null))
}

/// The user presses Stop; the MC takes it and records the request, as
/// HalC2.Orchestration's interrupt does.
fn press_stop(world: &mut World) -> Outcome {
    world.part::<Stopped>().commands_before = world.mc.commands.len();
    world.dispatch("composer.interrupt", json!({}))?;
    let command = wait_sent(world, "run.interrupt")?;
    let run = world.part::<Stopped>().run.clone();
    expect!(
        command["runId"] == json!(run),
        "Stop went to another run: {}",
        show(&command)
    );
    let ordinal = {
        let fake = world.mc.part::<FakeStreams>();
        fake.ordinal += 1;
        fake.ordinal
    };
    let id = request_id(&run);
    set(
        world,
        "turn-item",
        &id,
        json!({"id": id, "type": "run_interrupt_request", "runId": run, "ordinal": ordinal,
               "status": "completed", "message": "Interrupt requested by user",
               "stoppedBy": "user", "startedAt": iso(now()), "updatedAt": iso(now())}),
    )
}

/// The MC gave up waiting for the agent to answer Stop.
fn unanswered(world: &mut World) -> Outcome {
    let run = world.part::<Stopped>().run.clone();
    let id = request_id(&run);
    set(
        world,
        "turn-item",
        &id,
        json!({"unresponsiveAt": iso(now())}),
    )
}

fn offers_force_stop(world: &mut World) -> Outcome {
    notice_says(world, "Agent not responding to Stop")?;
    let view = thread_view(world)?;
    world.wait_for_with(
        move |w| {
            view.find(w, "threadNoticeAction")
                .ok()
                .flatten()
                .is_some_and(|action| {
                    view.flag(w, action, "visible")
                        && view.flag(w, action, "enabled")
                        && view.text_of(w, action, "text") == "Force stop"
                })
        },
        |w| format!("the notice to offer Force stop; {}", seen(w)),
    )
}

fn force_stop(world: &mut World) -> Outcome {
    offers_force_stop(world)?;
    world.part::<Stopped>().commands_before = world.mc.commands.len();
    let view = thread_view(world)?;
    view.click(world, "threadNoticeAction")?;
    let command = wait_sent(world, "run.force-stop")?;
    let (run, thread) = (world.part::<Stopped>().run.clone(), thread_id(world));
    expect!(
        command["runId"] == json!(run) && command["threadId"] == json!(thread),
        "Force stop went elsewhere: {}",
        show(&command)
    );
    Ok(())
}

/// The run ends interrupted, saying `message`, as the MC ends it.
fn end_interrupted(world: &mut World, message: &str) -> Outcome {
    let run = world.part::<Stopped>().run.clone();
    let ordinal = {
        let fake = world.mc.part::<FakeStreams>();
        fake.ordinal += 1;
        fake.ordinal
    };
    let id = format!("turn-item:run:{run}:signal:interrupt-result");
    set(
        world,
        "turn-item",
        &id,
        json!({"id": id, "type": "run_interrupt_result", "runId": run, "ordinal": ordinal,
               "status": "interrupted", "message": message, "updatedAt": iso(now())}),
    )?;
    settle_run(world, "interrupted", 1)?;
    let thread = thread_id(world);
    update_row(world, &thread, |row| {
        row.insert("activeRunId".into(), Json::Null);
    })
}

fn shows(world: &World, wanted: &str) -> bool {
    describe(world).contains(wanted)
}

fn ended(world: &mut World, message: &str) -> Outcome {
    let wanted = message.to_owned();
    world.wait_for_with(
        move |w| {
            w.state("turn")["running"] != json!(true)
                && w.state("threadNotice")["kind"] != json!("stop")
                && shows(w, &wanted)
        },
        |w| {
            format!(
                "the turn to end; the turn is {}; {}",
                show(&w.state("turn")),
                seen(w)
            )
        },
    )
}

/// The user's next message starts a run of its own rather than waiting
/// behind the stopped one.
fn next_message_starts(world: &mut World) -> Outcome {
    world.part::<Stopped>().commands_before = world.mc.commands.len();
    world.dispatch(
        "composer.submit",
        json!({"edit": "", "text": "Try again", "intent": "foreground"}),
    )?;
    let command = wait_sent(world, "message.dispatch")?;
    expect!(
        command["dispatchMode"]["type"] == json!("start_immediately"),
        "the message waits behind the stopped run: {}",
        show(&command)
    );
    Ok(())
}

/// "the user chooses {Q}" (theme.rs) and "the user presses Stop"
/// (keybinding.rs) on a turn these steps started: Stop,
/// or Force stop once Stop went unanswered.
pub fn run_stop_chooses(world: &mut World, choice: &str) -> Outcome<bool> {
    if world.part::<Stopped>().run.is_empty() {
        return Ok(false);
    }
    match choice {
        "Stop" => press_stop(world)?,
        "Force stop" => {
            if world.state("threadNotice")["actionLabel"] != json!("Force stop") {
                press_stop(world)?;
                unanswered(world)?;
            }
            force_stop(world)?;
        }
        _ => return Ok(false),
    }
    Ok(true)
}

/// The Force stop the client sent for the run Stop went to, by any of its
/// entry points (navigation/keybindings.feature).
fn force_stopped(world: &mut World) -> Outcome {
    let command = wait_sent(world, "run.force-stop")?;
    let (run, thread) = (world.part::<Stopped>().run.clone(), thread_id(world));
    expect!(
        command["runId"] == json!(run) && command["threadId"] == json!(thread),
        "Force stop went elsewhere: {}",
        show(&command)
    );
    Ok(())
}

/// Whether the app menu bar's item for `command` can be chosen, as
/// AppMenuBar.qml's CommandItem reads it.
fn menu_bar_enabled(world: &mut World, command: &str) -> Outcome<bool> {
    world.sync()?;
    let menu = Keymap::of(world.engine()).menu();
    Ok(menu[command]["enabled"] == json!(true))
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the agent leaves the Stop of {Q} unanswered"),
        |world, _, _| {
            unanswered(world)?;
            offers_force_stop(world)
        },
    );
    steps.step(&format!("{Q} is not force stopped"), |world, _, _| {
        world.sync()?;
        expect!(
            sent(world, 0, "run.force-stop").is_none(),
            "{}",
            world.describe_commands()
        );
        Ok(())
    });
    steps.step(
        &format!("the run of {Q} its Stop went to is force stopped"),
        |world, _, _| force_stopped(world),
    );
    steps.step(
        &format!("the menu bar's {Q} (can|cannot) be chosen"),
        |world, c, _| {
            let enabled = menu_bar_enabled(world, &c[0])?;
            expect!(
                enabled == (c[1] == "can"),
                "the menu bar has {}",
                show(&Keymap::of(world.engine()).menu()[c[0].as_str()])
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user chooses {Q} from the menu"),
        |world, c, _| {
            world.part::<Stopped>().commands_before = world.mc.commands.len();
            pick(world, &c[0])
        },
    );
    steps.step(
        &format!("{Q} has a run still running whose provider turn already completed"),
        |world, _, _| begin_run(world).map(drop),
    );
    steps.step(
        &format!("{Q} has a running turn whose provider does not answer"),
        |world, _, _| begin_run(world).map(drop),
    );
    steps.step(
        &format!("the user was offered \"Force stop\" for {Q}"),
        |world, _, _| {
            begin_run(world)?;
            press_stop(world)?;
            unanswered(world)?;
            offers_force_stop(world)
        },
    );
    steps.step("the run ends as interrupted", |world, _, _| {
        let forced = sent(world, 0, "run.force-stop").is_some();
        let message = if forced {
            "Force stopped by user"
        } else {
            "Stopped by user"
        };
        end_interrupted(world, message)?;
        ended(world, message)
    });
    steps.step(
        &format!("the next message to {Q} starts a (?:fresh provider session|run)"),
        |world, _, _| next_message_starts(world),
    );
    steps.step(
        "the thread says \"Stopping\" until the turn really ends",
        |world, _, _| {
            notice_says(world, "Stopping")?;
            let action = world.state("threadNotice")["actionLabel"].clone();
            expect!(
                action == json!("") && world.state("turn")["running"] == json!(true),
                "Stopping offers {}; the turn is {}",
                show(&action),
                show(&world.state("turn"))
            );
            Ok(())
        },
    );
    steps.step(
        "after 15 seconds it says \"Agent not responding to Stop\" and offers \"Force stop\"",
        |world, _, _| {
            unanswered(world)?;
            offers_force_stop(world)
        },
    );
    steps.step(
        "the turn is not marked stopped while the agent may still be running",
        |world, _, _| {
            world.sync()?;
            if world.state("turn")["running"] != json!(true) || shows(world, "Run interrupted") {
                fail!(
                    "the turn reads stopped: {}; {}",
                    show(&world.state("turn")),
                    seen(world)
                );
            }
            Ok(())
        },
    );
    steps.step(
        &format!("later actions on {Q} are not held behind the Stop"),
        |world, _, _| {
            // A follow-up goes to the MC at once, while the Stop is unanswered.
            world.part::<Stopped>().commands_before = world.mc.commands.len();
            world.dispatch(
                "composer.submit",
                json!({"edit": "", "text": "Meanwhile", "intent": "foreground"}),
            )?;
            wait_sent(world, "message.dispatch").map(drop)
        },
    );
    steps.step(
        &format!(
            "the agent of {Q} and its processes are killed, even while the kernel throttles them"
        ),
        |world, _, _| {
            // The MC's to do; the client asked for it by the run Stop went to.
            let run = world.part::<Stopped>().run.clone();
            let command = sent(world, 0, "run.force-stop").unwrap_or(Json::Null);
            expect!(
                command["runId"] == json!(run),
                "{}",
                world.describe_commands()
            );
            Ok(())
        },
    );
    steps.step(&format!("the turn ends saying {Q}"), |world, c, _| {
        end_interrupted(world, &c[0])?;
        ended(world, &c[0])
    });
}
