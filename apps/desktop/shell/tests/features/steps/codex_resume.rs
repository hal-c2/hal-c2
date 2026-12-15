//! Resuming a stopped turn from an empty prompt ("Resume thread",
//! `run.resume`): features/providers/codex.feature and
//! features/composer/drafting-and-sending.feature.

use serde_json::{Value, json};

use crate::expect;
use crate::harness::{Outcome, Steps, text};
use crate::steps::composer_brick::{composer_brick, press_in_composer, settle_composer};
use crate::steps::model::seed_codex_and_claude;
use crate::steps::stream::{self, THREAD};
use crate::steps::turn::open_turn_thread;
use crate::world::World;

fn commands(world: &mut World, kind: &str) -> Outcome<Vec<Value>> {
    world.sync()?;
    Ok(world
        .mc
        .commands
        .iter()
        .filter(|command| text(&command["type"]) == kind)
        .cloned()
        .collect())
}

/// The thread's latest run on Codex, taken up by Codex and then stopped.
fn stopped_codex_turn(world: &mut World) -> Outcome {
    seed_codex_and_claude(world);
    open_turn_thread(world)?;
    let run = stream::start_run(world, 60, "interrupted")?;
    stream::set(world, "run", &run, json!({"providerInstanceId": "codex"}))?;
    world.wait_for_with(
        |w| w.state("composer")["resume"] == json!(true),
        |w| {
            format!(
                "the composer to offer to resume; it has {}",
                w.state("composer")
            )
        },
    )
}

/// The composer's primary button names the resume, with nothing typed.
fn offers_resume(world: &mut World) -> Outcome {
    let brick = composer_brick(world)?;
    settle_composer(world)?;
    let Some(button) = brick.find(world, "primaryAction")? else {
        crate::fail!("the composer has no primary action");
    };
    let label = brick.text_of(world, button, "label");
    expect!(
        label == "Resume thread",
        "the primary action reads \"{label}\""
    );
    let typed = text(&world.state("composer")["text"]);
    expect!(typed.is_empty(), "the prompt holds \"{typed}\"");
    Ok(())
}

/// One `run.resume` for the thread, and no message.
fn resumed(world: &mut World) -> Outcome {
    let resumes = commands(world, "run.resume")?;
    expect!(
        resumes.len() == 1 && text(&resumes[0]["threadId"]) == THREAD,
        "the MC has {}",
        world.describe_commands()
    );
    let sent = commands(world, "message.dispatch")?;
    expect!(sent.is_empty(), "the MC has {}", world.describe_commands());
    Ok(())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "the user resumes a stopped Codex turn whose input was accepted",
        |world, _, _| {
            stopped_codex_turn(world)?;
            offers_resume(world)?;
            expect!(
                press_in_composer(world, "Enter")?,
                "the composer did not take Enter"
            );
            Ok(())
        },
    );
    steps.step(
        "Codex continues its saved session with an empty prompt",
        |world, _, _| resumed(world),
    );
    steps.step(
        "a thread's latest run was interrupted so the composer's primary action is \"Resume thread\"",
        |world, _, _| {
            stopped_codex_turn(world)?;
            offers_resume(world)
        },
    );
    steps.step("the prompt is empty", |world, _, _| {
        let typed = text(&world.state("composer")["text"]);
        expect!(typed.is_empty(), "the prompt holds \"{typed}\"");
        Ok(())
    });
    steps.step("the interrupted thread resumes", |world, _, _| {
        resumed(world)
    });
}
