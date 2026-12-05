//! The phone's thread as it streams (features/timeline/streaming.feature's
//! @mobile scenarios), mobile-qt's StreamingSteps: a thread with nothing in
//! it yet, and which settled turns the phone folds behind how long they
//! took. The stream is desktop-ljos's stream.rs; the rows are read from the
//! timeline and from the Timeline brick drawing it (timeline_activity.rs).

use serde_json::json;

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::phone::thread::{have_thread, shown_thread};
use crate::steps::stream::{
    FakeStreams, add_command, add_item, change, describe, look, now, role, settle_run, start_run,
};
use crate::steps::timeline::{last_row_of, row_showing, rows_of};
use crate::steps::timeline_activity::{drawn, draws};
use crate::world::World;
use crate::{expect, fail};

const FAILURE: &str = "The agent stopped responding.";

/// How the next "the turn settles" ends the turn a step here started.
#[derive(Default)]
struct SettlesAs(Option<&'static str>);

/// The thread "a thread has no messages" made, for "the user opens it".
#[derive(Default)]
struct Fresh(Option<String>);

fn add_reply(world: &mut World, id: &str, said: &str, streaming: bool) -> Outcome {
    add_item(
        world,
        "assistant_message",
        json!({"id": id, "text": said, "streaming": streaming}),
    )
    .map(drop)
}

/// No fold row whose title starts with `title`.
fn no_fold_starting_with(world: &World, title: &str) -> Outcome<bool> {
    Ok(rows_of(world, "fold")?
        .into_iter()
        .all(|row| !text(&role(world, row, "title")).starts_with(title)))
}

/// The turn's work folds, closed, behind `label`, and no call is shown.
fn expect_folded(world: &mut World, label: &str) -> Outcome {
    let fold = last_row_of(world, "fold")?;
    let title = text(&role(world, fold, "title"));
    expect!(title == label, "the work folds behind \"{title}\"");
    expect!(
        role(world, fold, "expanded") != json!(true) && rows_of(world, "work")?.is_empty(),
        "the work is not folded away; {}",
        describe(world)
    );
    draws(world, label)
}

pub fn register(steps: &mut Steps) {
    // A thread with nothing in it yet.
    steps.step(
        "a thread has no messages and no work has started",
        |world, _, _| {
            let id = have_thread(world, "Fresh start");
            world.part::<Fresh>().0 = Some(id);
            world.pump()
        },
    );
    // Only the phone's empty thread is opened by these words on the phone
    // (the desktop's are the attachment viewer's).
    steps.surface_step("the user opens it", |world, _, _| {
        let Some(id) = world.part::<Fresh>().0.clone() else {
            fail!("no thread to open");
        };
        // The background's thread is open in the shell; the phone's screen
        // shows once the app is.
        world.open()?;
        let key = format!("{}:{id}", world.mc.environment_id);
        look(world, &key, false)?;
        world.wait_until(
            |world| shown_thread(world) == "Fresh start",
            |world| format!("the thread; the screen says: {}", world.texts().join(" | ")),
        )
    });
    steps.step("it says there is no conversation yet", |world, _, _| {
        on_screen(world, "No conversation yet")
    });
    steps.step(
        "it suggests asking the agent to inspect the repository, run a command or continue the thread",
        |world, _, _| {
            on_screen(
                world,
                "Ask the agent to inspect the repo, run a command, or continue the active thread.",
            )
        },
    );

    // How the phone folds a settled turn.
    steps.step(
        "the agent ran three tool calls and the turn then failed",
        |world, _, _| {
            start_run(world, 30, "running")?;
            for n in 1..=3 {
                add_command(world, n, "completed")?;
            }
            add_item(world, "error", json!({"id": "failure", "title": FAILURE}))?;
            world.part::<SettlesAs>().0 = Some("failed");
            Ok(())
        },
    );
    // A turn these steps started settles as they said; any other as the
    // desktop's: stopped by the user.
    steps.surface_step("the turn settles", |world, _, _| {
        let status = world.part::<SettlesAs>().0.unwrap_or("interrupted");
        let started = world.mc.part::<FakeStreams>().run_started;
        settle_run(
            world,
            status,
            started.map_or(0, |s| (now() - s).num_seconds()),
        )
    });
    steps.step(
        "the three tool calls are shown one row each",
        |world, _, _| {
            let work = rows_of(world, "work")?;
            let single = work.len() == 3
                && work.iter().all(|row| {
                    role(world, *row, "entries")
                        .as_array()
                        .is_some_and(|calls| calls.len() == 1)
                });
            expect!(single, "the calls are shown as {}", describe(world));
            for n in 1..=3 {
                draws(world, &format!("bun test cart-{n}"))?;
            }
            Ok(())
        },
    );
    steps.step("the failure is shown after them", |world, _, _| {
        let failure = row_showing(world, "failure")?;
        expect!(
            role(world, failure, "kind") == "error" && failure > last_row_of(world, "work")?,
            "the failure is not after the calls; {}",
            describe(world)
        );
        draws(world, FAILURE)
    });
    steps.step(
        &format!("no {Q} row (?:hides them|is added)"),
        |world, c, _| {
            expect!(
                no_fold_starting_with(world, &c[0])?,
                "a fold was added; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        "a turn in which the agent wrote a first reply, ran tool calls, wrote a reply in the middle and wrote a final reply",
        |world, _, _| {
            start_run(world, 60, "running")?;
            add_reply(world, "first", "I will look at the cart first.", false)?;
            add_command(world, 1, "completed")?;
            add_reply(world, "middle", "The cart sums its lines.", false)?;
            add_command(world, 2, "completed")?;
            add_reply(world, "final", "The cart now shows tax.", false)
        },
    );
    steps.step(
        "a notice from an automation arrived during the turn",
        |world, _, _| {
            add_item(
                world,
                "notification",
                json!({"id": "notice", "summary": "Nightly checks finished", "outcome": "completed"}),
            )
            .map(drop)
        },
    );
    steps.step(
        &format!("the tool calls and the reply in the middle fold behind {Q}"),
        |world, c, _| {
            let fold = last_row_of(world, "fold")?;
            expect!(
                text(&role(world, fold, "title")).starts_with(c[0].as_str())
                    && role(world, fold, "expanded") != json!(true),
                "the turn does not fold; {}",
                describe(world)
            );
            expect!(
                rows_of(world, "work")?.is_empty() && row_showing(world, "middle").is_err(),
                "the calls or the middle reply are shown; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the first reply, the final reply and the notice stay shown",
        |world, _, _| {
            for id in ["first", "final", "notice"] {
                row_showing(world, id)?;
            }
            // On the phone's own thread screen, the notice drawn too.
            for said in [
                "I will look at the cart first.",
                "The cart now shows tax.",
                "Nightly checks finished",
            ] {
                on_screen(world, said)?;
            }
            Ok(())
        },
    );
    steps.step(
        "the only work in a finished turn is a context compaction",
        |world, _, _| {
            start_run(world, 30, "running")?;
            add_item(
                world,
                "compaction",
                json!({"id": "compaction", "summary": "Earlier turns"}),
            )?;
            world.part::<SettlesAs>().0 = Some("completed");
            Ok(())
        },
    );
    steps.step("the compaction is shown on its own", |world, _, _| {
        let row = row_showing(world, "compaction")?;
        expect!(
            role(world, row, "kind") == "marker",
            "the compaction is shown as {}",
            describe(world)
        );
        drawn(world, "markerTitle").map(drop)
    });
    steps.step(
        "the run has ended but its last reply is still arriving",
        |world, _, _| {
            start_run(world, 30, "running")?;
            add_command(world, 1, "completed")?;
            add_reply(world, "reply", "The cart", true)?;
            settle_run(world, "completed", 30)
        },
    );
    steps.step("the turn's work is shown", |world, _, _| {
        expect!(
            !rows_of(world, "work")?.is_empty() && rows_of(world, "fold")?.is_empty(),
            "the work is not shown; {}",
            describe(world)
        );
        draws(world, "bun test cart-1")
    });
    steps.step("the reply is complete", |world, _, _| {
        change(
            world,
            "turn-item",
            "reply",
            json!({"a": {"text": " now shows tax."}, "s": {"streaming": false}}),
        )
    });
    steps.step(
        "the turn's work folds behind how long it took",
        |world, _, _| expect_folded(world, "Worked for 30s"),
    );
}

/// `said` is on the phone's screen.
fn on_screen(world: &mut World, said: &str) -> Outcome {
    world.wait_until(
        |world| world.texts().iter().any(|t| t == said),
        |world| format!("\"{said}\"; the screen says: {}", world.texts().join(" | ")),
    )
}
