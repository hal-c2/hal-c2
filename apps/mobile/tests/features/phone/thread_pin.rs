//! Pinning, undoing and the order of the active threads on the phone
//! (features/threads/pinning-and-order.feature): actions from the thread
//! menu's sheet, its questions answered in the confirm dialog, and the
//! order read off the rows the list draws.

use chrono::{Duration, SecondsFormat};
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::pairing::thread_list;
use crate::phone::thread_menu_touch::{
    entry, finger, open_menu, pick, ready, row, row_now, screen, sent, toast_action,
};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::thread_menu::{answer, id_in, key_of, set_device, update_row};
use crate::world::World;
use crate::{expect, fail};

#[derive(Default)]
struct Pins {
    /// Where the row was before the change being undone.
    was: String,
    /// The active threads, top to bottom, before the scenario's change.
    order: Vec<String>,
    /// The scenario asked for a question, and answers it itself.
    asks: bool,
}

/// The shelf the list draws `title`'s row in: "pinned", "active",
/// "working", "snoozed" or "settled".
fn place(world: &World, title: &str) -> Option<String> {
    let item = row_now(world, title)?;
    Some(world.text_of(item, "section"))
}

/// Waits until the list, at its top level, draws `title`'s row as `wanted`.
pub(super) fn placed(world: &mut World, title: &str, wanted: &str) -> Outcome {
    row(world, title)?;
    world.wait_until(
        |world| place(world, title).as_deref() == Some(wanted),
        |world| {
            format!(
                "{title} {wanted}, it is {:?}: {}",
                place(world, title),
                screen(world)
            )
        },
    )
}

/// The titles of the active threads' rows, top to bottom as drawn.
fn active_on_screen(world: &World) -> Vec<String> {
    let engine = world.engine();
    let mut rows = Vec::new();
    for thread in world.mc.threads.values() {
        let title = text(&thread["title"]);
        if place(world, &title).as_deref() != Some("active") {
            continue;
        }
        let Some(item) = row_now(world, &title) else {
            continue;
        };
        if let Ok(ljos::prelude::Value::Point(point)) = engine.invoke_by_name(
            item,
            "mapToItem",
            &[
                ljos::prelude::Value::Null,
                ljos::prelude::Value::from(0.0),
                ljos::prelude::Value::from(0.0),
            ],
        ) {
            rows.push((point.y, title));
        }
    }
    rows.sort_by(|a, b| a.0.total_cmp(&b.0));
    rows.into_iter().map(|(_, title)| title).collect()
}

/// Touches the menu's `verb` for the thread `title`.
fn choose(world: &mut World, title: &str, verb: &str) -> Outcome {
    open_menu(world, title)?;
    if verb == "snooze" {
        // The first of the times offered.
        let first = hal_c2_shell::controllers::sidebar::snooze_presets(world.engine())
            .into_iter()
            .map(|preset| format!("snooze:{}", preset.id))
            .find(|id| entry(world, id).is_some());
        let Some(first) = first else {
            fail!("no snooze time is offered: {}", screen(world));
        };
        return pick(world, &first);
    }
    pick(world, verb)
}

/// The confirm dialog's `button`, once the dialog asks.
fn press(world: &mut World, button: &str) -> Outcome {
    world.wait_until(
        |world| world.find(button).is_some(),
        |world| format!("a question to answer: {}", screen(world)),
    )?;
    finger(world, button)?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        "the user asked to confirm before (archiving|deleting|unpinning)",
        |world, c, _| {
            let key = match c[0].as_str() {
                "archiving" => "confirmThreadArchive",
                "deleting" => "confirmThreadDelete",
                _ => "confirmThreadUnpin",
            };
            world.part::<Pins>().asks = true;
            set_device(world, key, json!(true))
        },
    );
    steps.surface_step(
        &format!("the user (archives|deletes|pins|unpins) {Q}"),
        |world, c, _| {
            let verb = match c[0].as_str() {
                "archives" => "archive",
                "deletes" => "delete",
                verb => verb.trim_end_matches('s'),
            }
            .to_owned();
            choose(world, &c[1], &verb)?;
            // Deleting asks by default; a scenario that is not about the
            // question answers yes to it.
            if verb == "delete" && !world.part::<Pins>().asks {
                press(world, "confirmAccept")?;
            }
            Ok(())
        },
    );
    steps.surface_step(
        "the user is asked \"((?:Unpin|Delete|Archive)[^\"]*)\"",
        |world, c, _| {
            let expected = c[0].replace('\'', "\"");
            world.wait_until(
                |world| world.find("confirmAccept").is_some(),
                |world| format!("a question: {}", screen(world)),
            )?;
            let shown = world.texts();
            // The title, or the title and its description read as one.
            let asked = shown.iter().any(|line| {
                *line == expected
                    || shown
                        .iter()
                        .any(|more| format!("{line} {more}") == expected)
            });
            expect!(asked, "the screen says: {}", screen(world));
            Ok(())
        },
    );
    steps.surface_step("the user (confirms|cancels) the question", |world, c, _| {
        let confirms = c[0] == "confirms";
        // Other features' questions are not this file's to answer.
        if !world.part::<Scenario>().file.starts_with("threads/") {
            return answer(world, confirms);
        }
        press(
            world,
            if confirms {
                "confirmAccept"
            } else {
                "confirmCancel"
            },
        )
    });
    steps.surface_step(
        &format!("{Q} stays pinned until the user confirms"),
        |world, c, _| {
            world.sync()?;
            expect!(
                world.mc.commands.is_empty() && place(world, &c[0]).as_deref() == Some("pinned"),
                "the MC has {}: {}",
                world.describe_commands(),
                screen(world)
            );
            press(world, "confirmAccept")?;
            placed(world, &c[0], "active")
        },
    );
    steps.surface_step(
        &format!("{Q} (moves to the pinned section|returns to its place among the active threads)"),
        |world, c, _| {
            let wanted = if c[1].starts_with("moves") {
                "pinned"
            } else {
                "active"
            };
            placed(world, &c[0], wanted)
        },
    );

    // Undo.
    steps.surface_step(
        &format!("the user just (unpinned|settled|snoozed|archived) {Q}"),
        |world, c, _| {
            let title = c[1].clone();
            if c[0] == "unpinned" {
                let key = key_of(world, &title)?;
                let now = world.now().to_rfc3339_opts(SecondsFormat::Millis, true);
                update_row(world, id_in(&key), |row| {
                    row.insert("pinnedAt".into(), json!(now));
                })?;
            }
            row(world, &title)?;
            let was = place(world, &title).unwrap_or_default();
            world.part::<Pins>().was = was;
            let (verb, now) = match c[0].as_str() {
                "unpinned" => ("unpin", Some("active")),
                "settled" => ("settle", Some("settled")),
                "snoozed" => ("snooze", Some("snoozed")),
                _ => ("archive", None),
            };
            choose(world, &title, verb)?;
            thread_list(world)?;
            if let Some(now) = now {
                return placed(world, &title, now);
            }
            sent(world, "thread.archive", |_| true)?;
            world.wait_until(
                |world| row_now(world, &title).is_none(),
                |world| format!("the change to show: {}", screen(world)),
            )
        },
    );
    steps.surface_step(
        "the user undoes the change(?: within five seconds)?",
        |world, _, _| {
            world.sync()?;
            toast_action(world, "Undo")
        },
    );
    steps.surface_step(
        &format!("{Q} is back where it was before"),
        |world, c, _| {
            let was = world.part::<Pins>().was.clone();
            placed(world, &c[0], &was)
        },
    );

    // The order of the active threads.
    steps.surface_step(&format!("the agent finishes work in {Q}"), |world, c, _| {
        ready(world)?;
        thread_list(world)?;
        world.sync()?;
        world.part::<Pins>().order = active_on_screen(world);
        let key = key_of(world, &c[0])?;
        let now = world.now();
        let iso =
            |ago: i64| (now - Duration::seconds(ago)).to_rfc3339_opts(SecondsFormat::Millis, true);
        update_row(world, id_in(&key), |row| {
            for (field, value) in [
                ("latestRunId", json!("r1")),
                ("status", json!("completed")),
                ("latestRunStartedAt", json!(iso(900))),
                ("latestRunCompletedAt", json!(iso(0))),
                ("latestUserMessageAt", json!(iso(60))),
                ("updatedAt", json!(iso(0))),
            ] {
                row.insert(field.to_owned(), value as Json);
            }
        })
    });
    steps.surface_step(
        "the order of the active threads does not change",
        |world, _, _| {
            world.sync()?;
            let before = world.part::<Pins>().order.clone();
            let after = active_on_screen(world);
            expect!(
                before.len() > 1 && after == before,
                "the rows read {after:?}, before {before:?}"
            );
            Ok(())
        },
    );
    steps.surface_step(
        &format!("{Q} is the second active thread(?: again)?"),
        |world, c, _| {
            ready(world)?;
            thread_list(world)?;
            let title = c[0].clone();
            world.wait_until(
                |world| active_on_screen(world).get(1) == Some(&title),
                |world| {
                    format!(
                        "{title} second; the rows read {:?}",
                        active_on_screen(world)
                    )
                },
            )
        },
    );
    steps.surface_step(
        &format!("the user pins and then unpins {Q}"),
        |world, c, _| {
            choose(world, &c[0], "pin")?;
            placed(world, &c[0], "pinned")?;
            choose(world, &c[0], "unpin")?;
            placed(world, &c[0], "active")
        },
    );
}
