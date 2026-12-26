//! The thread list as the phone draws it (features/threads/sidebar-list):
//! what a Then says is read from the rows on screen, where they are and what
//! they say, not from the list the controller holds.

use chrono::{DateTime, Duration, SecondsFormat, Utc};
use ljos::ObjectId;
use ljos::prelude::Value;
use serde_json::json;

use crate::harness::{Outcome, Steps, text};
use crate::phone::PhoneWorld;
use crate::phone::home::listed_threads;
use crate::phone::thread_menu_touch::{open_menu, ready, row, screen, to_list, unavailable};
use crate::steps::thread_list::fewest_listed;
use crate::world::World;
use crate::{expect, fail};

/// The item named `name` inside `row`.
pub(super) fn part(world: &World, row: ObjectId, name: &str) -> Outcome<ObjectId> {
    world
        .find_where(|engine, item| {
            if engine.to_js_string(&engine.read_by_name(item, "objectName")) != name {
                return false;
            }
            std::iter::successors(engine.visual_parent(item), |at| engine.visual_parent(*at))
                .any(|at| at == row)
        })
        .ok_or_else(|| format!("no {name} in the row; the screen says: {}", screen(world)).into())
}

/// Where the point `down` from `item`'s top, `across` its width, is in the
/// window.
fn at(world: &World, item: ObjectId, across: f64, down: f64) -> Outcome<(f64, f64)> {
    let engine = world.engine();
    let x = engine.read_by_name(item, "width").to_number() * across;
    match engine.invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::from(x), Value::from(down)],
    ) {
        Ok(Value::Point(point)) => Ok((point.x, point.y)),
        other => fail!("no place on screen: {other:?}"),
    }
}

/// The row of `title` comes before the row of `below` on screen.
fn above(world: &mut World, title: &str, below: &str) -> Outcome {
    let lower = row(world, below)?;
    let upper = row(world, title)?;
    let (upper, lower) = (at(world, upper, 0.0, 0.0)?.1, at(world, lower, 0.0, 0.0)?.1);
    expect!(
        upper < lower,
        "{title} is at {upper}, {below} at {lower}: {}",
        screen(world)
    );
    Ok(())
}

/// The shelves the list shows, folded or not.
fn shelves(world: &World) -> Vec<&'static str> {
    ["header:snoozed", "header:settled", "header:working"]
        .into_iter()
        .filter(|header| world.find(header).is_some())
        .collect()
}

/// The list shows exactly these threads, and no shelf that could hold more.
fn lists(world: &mut World, titles: &[&str]) -> Outcome {
    to_list(world)?;
    let mut wanted: Vec<String> = titles.iter().map(|title| (*title).to_owned()).collect();
    wanted.sort();
    world.wait_until(
        |world| listed_threads(world) == wanted && shelves(world).is_empty(),
        |world| {
            format!(
                "{}; the list has {} and the shelves {:?}",
                wanted.join(", "),
                listed_threads(world).join(", "),
                shelves(world)
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    steps.surface_step("the user looks at the settled section", |world, _, _| {
        ready(world)?;
        to_list(world)?;
        world.sync()?;
        // The shelf starts folded.
        if listed_threads(world).is_empty() {
            world.touch("header:settled")?;
        }
        world.sync()
    });
    steps.surface_step("\"(Alpha)\" is listed above \"(Beta)\"", |world, c, _| {
        above(world, &c[0], &c[1])
    });
    steps.surface_step(
        "the rows for \"(Alpha)\" and \"(Beta)\" count their ages from when they settled",
        |world, c, _| {
            for title in [&c[0], &c[1]] {
                let settled = world
                    .mc
                    .threads
                    .values()
                    .find(|thread| text(&thread["title"]) == *title)
                    .map(|thread| text(&thread["settledAt"]))
                    .unwrap_or_default();
                let Ok(settled) = DateTime::parse_from_rfc3339(&settled) else {
                    fail!("{title} has not settled");
                };
                let minutes = (world.now() - settled.with_timezone(&Utc)).num_minutes();
                let item = row(world, title)?;
                let age = part(world, item, "rowAge")?;
                let read = world.text_of(age, "text");
                expect!(
                    read == format!("{minutes}m"),
                    "{title} settled {minutes} minutes ago; its row reads {read}"
                );
            }
            Ok(())
        },
    );

    steps.surface_step("the helper thread is not listed", |world, _, _| {
        lists(world, &["Alpha"])
    });
    steps.surface_step(
        "both threads are listed without reloading the whole list",
        |world, _, _| {
            to_list(world)?;
            world.wait_until(
                |world| {
                    let listed = listed_threads(world);
                    listed.len() == 3
                        && ["Made offline one", "Made offline two"]
                            .iter()
                            .all(|title| listed.iter().any(|one| one == title))
                },
                |world| format!("both threads; the list has {:?}", listed_threads(world)),
            )?;
            let fewest = fewest_listed(world);
            expect!(
                fewest >= 1,
                "the list held as few as {fewest} threads while it reconnected"
            );
            Ok(())
        },
    );
    steps.surface_step("the lost thread is no longer listed", |world, _, _| {
        lists(world, &["Earlier work"])
    });

    steps.surface_step(
        "the threads from \"(work)\" are listed as unavailable",
        |world, c, _| {
            let item = row(world, "Deploy")?;
            world.wait_until(
                |world| {
                    let held = crate::phone::thread::data_of(world, item, "item");
                    held["environmentId"] == json!(c[0])
                        && held["offline"] == json!(true)
                        && world.text_of(item, "recedes") == "true"
                },
                |world| format!("Deploy's row dimmed as offline: {}", screen(world)),
            )
        },
    );
    steps.surface_step(
        "actions that need \"(work)\" are unavailable",
        |world, _, _| {
            open_menu(world, "Deploy")?;
            // In the sheet's order. Snooze itself is a heading, which nothing
            // can choose; its choices are what it offers.
            for id in ["pin", "settle", "snooze:custom", "rename", "delete"] {
                unavailable(world, id)?;
            }
            Ok(())
        },
    );

    steps.surface_step(
        "the thread \"(Keep the terminal's scrollback when it reopens)\" in \"(shop)\" was last worked on (11) months ago",
        |world, c, _| {
            ready(world)?;
            let months: i64 = c[2].parse().unwrap_or(0);
            let worked = (world.now() - Duration::days(months * 30 + 1))
                .to_rfc3339_opts(SecondsFormat::Secs, true);
            let row = json!({"id": "t-old", "projectId": c[1], "title": c[0],
                             "createdAt": worked, "updatedAt": worked});
            world.mc.threads.insert("t-old".into(), row.clone());
            world.mc.send_row("t-old", &row);
            world.sync()
        },
    );
    steps.surface_step(
        "the user looks at its row in the thread list",
        |world, _, _| {
            row(world, "Keep the terminal's scrollback when it reopens")?;
            world.sync()
        },
    );
    steps.surface_step(
        "the title is cut short before the time \"(11mo)\"",
        |world, c, _| {
            let item = row(world, "Keep the terminal's scrollback when it reopens")?;
            let (title, age) = (
                part(world, item, "cardTitle")?,
                part(world, item, "rowAge")?,
            );
            let read = world.text_of(age, "text");
            let title_end = at(world, title, 1.0, 0.0)?.0;
            let age_start = at(world, age, 0.0, 0.0)?.0;
            expect!(
                read == c[0]
                    && world.text_of(title, "truncated") == "true"
                    && age_start - title_end >= 8.0,
                "the time reads {read}, {} px after the title",
                age_start - title_end
            );
            Ok(())
        },
    );
    steps.surface_step("the title and the time stand on one line", |world, _, _| {
        let item = row(world, "Keep the terminal's scrollback when it reopens")?;
        let mut baselines = Vec::new();
        for name in ["cardTitle", "rowAge"] {
            let one = part(world, item, name)?;
            let baseline = world
                .engine()
                .read_by_name(one, "baselineOffset")
                .to_number();
            baselines.push(at(world, one, 0.0, baseline)?.1);
        }
        expect!(
            (baselines[0] - baselines[1]).abs() < 0.5,
            "their baselines are at {baselines:?}"
        );
        Ok(())
    });

    steps.surface_step(
        "a screen reader reaches a thread's status marker",
        |world, _, _| {
            ready(world)?;
            let started =
                (world.now() - Duration::seconds(60)).to_rfc3339_opts(SecondsFormat::Secs, true);
            for (id, title, asks) in [
                ("t-build", "Build", None),
                ("t-ask", "Ask", Some("user_input")),
                ("t-approve", "Approve", Some("command_approval")),
            ] {
                let mut row = json!({"id": id, "projectId": "shop", "title": title,
                                     "createdAt": started, "updatedAt": started,
                                     "status": "running", "latestRunId": "r",
                                     "activeRunId": "r", "latestRunRequestedAt": started});
                if let Some(kind) = asks {
                    row["pendingRuntimeRequest"] = json!({"kind": kind});
                }
                world.mc.threads.insert(id.into(), row.clone());
                world.mc.send_row(id, &row);
            }
            world.sync()
        },
    );
    steps.surface_step(
        "it announces Working, Needs answer or Needs approval",
        |world, _, _| {
            for (title, name) in [
                ("Build", "Working"),
                ("Ask", "Needs answer"),
                ("Approve", "Needs approval"),
            ] {
                let item = row(world, title)?;
                let marker = part(world, item, "statusIcon")?;
                let announced = world.accessible_name(marker)?;
                expect!(
                    announced == name,
                    "{title}'s marker is announced as \"{announced}\""
                );
            }
            Ok(())
        },
    );
}
