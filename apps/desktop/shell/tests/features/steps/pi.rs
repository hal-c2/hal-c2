//! What the timeline shows of Pi's own items (features/providers/pi.feature):
//! an extension's notification, a row of its own with every line, out of the
//! work groups and in view when its turn folds. The stream is stream.rs's, as
//! the MC writes Pi's `notify` dialog (HalC2.Pi.ThreadRuntime).

use serde_json::json;

use super::stream::{PROJECT, add_command, add_item, describe, look_at_thread, role, start_run};
use super::timeline::{last_row_of, rows_of};
use super::timeline_activity::{drawn, finish_turn, open_fold, timeline_brick};
use crate::expect;
use crate::harness::{Outcome, Q, Steps, text};
use crate::world::World;

/// The notice the scenario's extension sent.
#[derive(Default)]
struct Notice {
    id: String,
}

/// The rows whose calls include the notice.
fn groups_with_notice(world: &World, id: &str) -> Outcome<Vec<usize>> {
    Ok(rows_of(world, "work")?
        .into_iter()
        .filter(|row| {
            role(world, *row, "entries")
                .as_array()
                .into_iter()
                .flatten()
                .any(|entry| entry["id"] == id)
        })
        .collect())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("a Pi extension sends the notification {Q}"),
        |world, c, _| {
            let message = c[0].replace("\\n", "\n");
            look_at_thread(world, PROJECT)?;
            start_run(world, 60, "running")?;
            add_command(world, 1, "completed")?;
            let id = add_item(
                world,
                "system_notice",
                json!({"title": message, "message": message, "origin": "extension"}),
            )?;
            world.mc.part::<Notice>().id = id;
            add_command(world, 2, "completed")?;
            finish_turn(world)
        },
    );
    steps.step(
        "the thread shows a notice with both lines",
        |world, _, _| {
            world.sync()?;
            let row = last_row_of(world, "notice")?;
            let id = world.mc.part::<Notice>().id.clone();
            expect!(
                role(world, row, "rowId") == id.as_str(),
                "{}",
                describe(world)
            );
            expect!(
                text(&role(world, row, "title")) == "Lint finished"
                    && text(&role(world, row, "text")) == "3 warnings",
                "{}",
                describe(world)
            );
            // Drawn: its first line, and the line after it.
            let line = drawn(world, "noticeLine")?;
            let body = drawn(world, "noticeText")?;
            let brick = timeline_brick(world)?;
            let (label, rest) = (
                brick.text_of(world, line, "label"),
                brick.text_of(world, body, "text"),
            );
            expect!(
                label == "Lint finished" && rest == "3 warnings",
                "drawn {label:?} then {rest:?}"
            );
            Ok(())
        },
    );
    steps.step("it is not folded into the tool calls", |world, _, _| {
        let id = world.mc.part::<Notice>().id.clone();
        // In view with the settled turn's work folded away.
        let fold = last_row_of(world, "fold")?;
        expect!(
            role(world, fold, "expanded") != json!(true),
            "{}",
            describe(world)
        );
        expect!(last_row_of(world, "notice").is_ok(), "{}", describe(world));
        // Opened, the commands are the turn's calls and the notice not one of them.
        open_fold(world)?;
        world.sync()?;
        expect!(
            groups_with_notice(world, &id)?.is_empty(),
            "{}",
            describe(world)
        );
        let summaries: Vec<String> = rows_of(world, "work")?
            .into_iter()
            .map(|row| text(&role(world, row, "summary")))
            .collect();
        expect!(
            summaries.iter().all(|summary| !summary.contains("update")),
            "{summaries:?}"
        );
        expect!(rows_of(world, "notice")?.len() == 1, "{}", describe(world));
        Ok(())
    });
}
