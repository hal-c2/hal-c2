//! A finger on the thread list (features/mobile/gestures.feature): pulling a
//! row aside, long presses and the way back. Every swipe is a finger's own
//! press, moves and release through the window, and what is offered is read
//! from what the row then shows.

use chrono::{DateTime, Datelike, Duration, SecondsFormat, TimeZone, Utc};
use ljos::item::{MouseButtons, PointerEvent, PointerId, PointerSource};
use ljos::prelude::ObjectId;
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::home::open_archive;
use crate::phone::thread::{data_of, have_thread, open_thread, shown_thread};
use crate::phone::thread_archive::archived_row;
use crate::phone::thread_menu_touch::{
    entry, middle, open_menu, pick, ready, reveal, row, row_now, screen, sent, sheet_up, to_list,
    toast,
};
use crate::phone::thread_pin::placed;
use crate::phone::{PHONE, PhoneWorld};
use crate::steps::thread_menu::{project_thread_commands, update_row};
use crate::world::World;
use crate::{expect, fail};

/// The file these steps are written for.
pub(super) const FILE: &str = "mobile/gestures.feature";

/// The thread the scenarios call "a thread".
const THREAD: &str = "Refactor cart";

/// How far a finger pulls a row to see its actions, and to do the main one.
const REVEAL: f64 = 150.0;
const ACROSS: f64 = 320.0;

/// Where the scenario's finger is while it stays down (a World part), and
/// where the row under it was.
#[derive(Default)]
struct Finger {
    at: (f64, f64),
    row_y: f64,
}

/// What the screen said before a thread's menu opened over it, and whether
/// the app took the last Back (a World part).
#[derive(Default)]
struct UnderMenu {
    texts: Vec<String>,
    taken: bool,
}

/// What the window's own Back goes by, for a failure to show: whether a popup
/// holds its keys (ShellWindow.popupHoldsKeys, the scrim a modal popup shows)
/// and whether there is a step back under it.
fn back_state(world: &World) -> String {
    let Some(root) = crate::phone::root(world.engine()) else {
        return "no window".into();
    };
    ["popupHoldsKeys", "popupOpen", "canStepBack", "routeKind"]
        .iter()
        .map(|name| format!("{name}={:?}", world.engine().read_by_name(root, name)))
        .collect::<Vec<_>>()
        .join(" ")
}

/// The scenario's thread, with the fields that put it in `state`.
fn have_state(world: &mut World, title: &str, state: &str) -> Outcome {
    ready(world)?;
    let now = world.now();
    let iso = |at: DateTime<Utc>| at.to_rfc3339_opts(SecondsFormat::Millis, true);
    let id = have_thread(world, title);
    update_row(world, &id, |row| {
        row.insert("branch".into(), json!("cart"));
        let mut put = |key: &str, value: Json| row.insert(key.into(), value);
        match state {
            "pinned" => {
                put("pinnedAt", json!(iso(now)));
                put("pinOrderKey", json!("a0"));
            }
            "settled" => {
                put("settledOverride", json!("settled"));
                put("settledAt", json!(iso(now)));
            }
            "snoozed" => {
                put("snoozedAt", json!(iso(now)));
                put("snoozedUntil", json!(iso(now + Duration::days(1))));
            }
            _ => {}
        }
    })?;
    placed(world, title, state)
}

/// Enough threads that the list scrolls.
fn fill_list(world: &mut World) -> Outcome {
    ready(world)?;
    for n in 1..=30 {
        have_thread(world, &format!("Thread {n}"));
    }
    world.sync()?;
    to_list(world)
}

/// An environment from before settling, which had no snooze either.
fn predates_settling(world: &mut World) -> Outcome {
    ready(world)?;
    world.mc.capabilities["threadSettlement"] = json!(false);
    world.mc.capabilities["threadSnooze"] = json!(false);
    world.mc.send_snapshot();
    world.sync()
}

fn finger(event: PointerEvent) -> PointerEvent {
    event
        .with_source(PointerSource::FINGER)
        .with_id(PointerId(1))
}

/// The finger goes down at (`x`, `y`).
fn press(world: &mut World, x: f64, y: f64) -> Outcome {
    world.let_popups_settle()?;
    world.pointer(|now| finger(PointerEvent::press(x, y, now)))?;
    world.part::<Finger>().at = (x, y);
    Ok(())
}

/// The finger moves by (`dx`, `dy`) over a few frames, and stays down.
fn slide(world: &mut World, dx: f64, dy: f64) -> Outcome {
    let (x, y) = world.part::<Finger>().at;
    for step in 1..=10 {
        world.advance(16)?;
        let part = f64::from(step) / 10.0;
        let (x, y) = (x + dx * part, y + dy * part);
        world.pointer(|now| finger(PointerEvent::moved(x, y, MouseButtons::LEFT, now)))?;
    }
    world.part::<Finger>().at = (x + dx, y + dy);
    Ok(())
}

/// The finger lifts, and what it let go of comes to rest.
fn lift(world: &mut World) -> Outcome {
    let (x, y) = world.part::<Finger>().at;
    world.pointer(|now| finger(PointerEvent::release(x, y, now)))?;
    world.advance(500)?;
    world.sync()
}

/// Pulls the row of `title` left by `by`, drifting by `drift` on the way.
fn swipe(world: &mut World, title: &str, by: f64, drift: f64) -> Outcome {
    let item = row(world, title)?;
    world.sync()?;
    let (_, y) = middle(world, item)?;
    world.part::<Finger>().row_y = y;
    press(world, PHONE.0 - 40.0, y)?;
    slide(world, -by, drift)?;
    lift(world)
}

/// How far the row of `title` is pulled aside.
fn pulled(world: &World, title: &str) -> f64 {
    row_now(world, title).map_or(0.0, |row| world.read(row, "swiped").to_number())
}

/// The button `name` the pulled row of `title` shows, wholly in the window.
fn action(world: &World, title: &str, name: &str) -> Option<ObjectId> {
    let row = row_now(world, title)?;
    let found = world.find_under(row, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "objectName")) == name
    })?;
    let width = world.read(found, "width").to_number();
    let (x, _) = middle(world, found).ok()?;
    (world.flag(found, "visible")
        && width > 40.0
        && pulled(world, title) >= width
        && x + width / 2.0 <= PHONE.0)
        .then_some(found)
}

fn offers(world: &World, title: &str, name: &str, label: &str) -> Outcome {
    let shown = action(world, title, name).map(|item| world.text_of(item, "text"));
    expect!(
        shown.as_deref() == Some(label),
        "the row, {} aside, offers {shown:?}: {}",
        pulled(world, title),
        screen(world)
    );
    expect!(
        shown_thread(world).is_empty(),
        "the swipe opened the thread"
    );
    Ok(())
}

/// Touches Snooze on the pulled row, and waits for the times.
fn ask_snooze(world: &mut World) -> Outcome {
    swipe(world, THREAD, REVEAL, 0.0)?;
    offers(world, THREAD, "swipeSnooze", "Snooze")?;
    let Some(button) = action(world, THREAD, "swipeSnooze") else {
        fail!("no Snooze: {}", screen(world));
    };
    world.touch_item(button)?;
    world.wait_until(sheet_up, |world| {
        format!("the snooze times: {}", screen(world))
    })?;
    world.let_popups_settle()
}

/// The choice the ledger calls `preset`, and when it wakes from `now`.
fn preset(preset: &str, now: DateTime<Utc>) -> Outcome<(&'static str, DateTime<Utc>)> {
    let on = |days: i64, hour: u32| {
        let day = (now + Duration::days(days)).date_naive();
        Utc.with_ymd_and_hms(day.year(), day.month(), day.day(), hour, 0, 0)
            .single()
            .unwrap_or(now)
    };
    Ok(match preset {
        "in 1 hour" => ("after:60", now + Duration::hours(1)),
        "in 3 hours" => ("after:180", now + Duration::hours(3)),
        "this evening" => ("at:today:18:00", on(0, 18)),
        "tomorrow" => ("at:tomorrow:09:00", on(1, 9)),
        "next week" => (
            "at:monday:09:00",
            on(7 - i64::from(now.weekday().num_days_from_monday()), 9),
        ),
        other => fail!("no snooze time is called {other}"),
    })
}

/// The menu's id and words for what the ledger calls `action`.
fn named(action: &str) -> Outcome<(&'static str, &'static str)> {
    Ok(match action {
        "Settle" => ("settle", "Settle thread"),
        "Un-settle" => ("unsettle", "Un-settle thread"),
        "Snooze" => ("snooze", "Snooze"),
        "Wake thread" => ("unsnooze", "Wake thread"),
        "Pin" => ("pin", "Pin thread"),
        "Unpin" => ("unpin", "Unpin thread"),
        "Rename" => ("rename", "Rename"),
        "Regenerate title" => ("regenerate-title", "Regenerate title"),
        "Copy thread ID" => ("copy-thread-id", "Thread ID"),
        "New thread on branch" => ("new-thread-on-branch", "New thread on cart"),
        "Delete" => ("delete", "Delete"),
        "Archive" => ("archive", "Archive"),
        "Move up" => ("move-up", "Move up"),
        "Move down" => ("move-down", "Move down"),
        other => fail!("no menu entry is called {other}"),
    })
}

/// The sheet shows `action` where a finger reaches it, and it can be chosen.
fn menu_offers(world: &mut World, action: &str) -> Outcome {
    let (id, label) = named(action)?;
    let item = reveal(world, id)?;
    let data = data_of(world, item, "modelData");
    expect!(
        text(&data["label"]).starts_with(label) && data["enabled"] != json!(false),
        "the sheet has {data}"
    );
    if action.starts_with("Copy ") {
        let menu = world.state("menu");
        let under = menu["items"].as_array().into_iter().flatten().find(|item| {
            let children = item["children"].as_array();
            children.is_some_and(|c| c.iter().any(|child| child["id"] == id))
        });
        expect!(
            under.is_some_and(|group| group["label"] == "Copy"),
            "{label} is not under Copy: {menu}"
        );
    }
    Ok(())
}

/// Every id the open sheet lists, those below what it shows too.
fn menu_ids(world: &World) -> Outcome<Vec<String>> {
    expect!(sheet_up(world), "no menu is open: {}", screen(world));
    Ok(world.state("menu")["items"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|item| text(&item["id"]))
        .collect())
}

fn was_sent(world: &World, kind: &str) -> bool {
    world.mc.commands.iter().any(|c| text(&c["type"]) == kind)
}

/// "the user tries to archive the thread", where a swipe's main action is
/// Archive.
pub(super) fn try_archive(world: &mut World) -> Outcome {
    swipe(world, THREAD, REVEAL, 0.0)?;
    offers(world, THREAD, "swipePrimary", "Archive")?;
    let Some(button) = action(world, THREAD, "swipePrimary") else {
        fail!("no Archive: {}", screen(world));
    };
    world.touch_item(button)?;
    world.sync()
}

/// "the user cancels" the question the phone asks.
pub(super) fn cancel(world: &mut World) -> Outcome {
    world.touch("confirmCancel")?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "the phone is paired with an environment that supports settling threads",
        |world, _, _| {
            project_thread_commands(world);
            ready(world)
        },
    );
    steps.step("the environment can settle threads", |world, _, _| {
        expect!(
            world.mc.capabilities["threadSettlement"] == json!(true),
            "the environment cannot settle threads"
        );
        have_state(world, THREAD, "active")
    });
    steps.step(
        "the environment predates settling threads",
        |world, _, _| {
            have_state(world, THREAD, "active")?;
            predates_settling(world)
        },
    );
    steps.step(
        "a thread is (active|pinned|settled|snoozed)(?: until tomorrow)?",
        |world, c, _| have_state(world, THREAD, &c[0]),
    );
    steps.surface_step("a thread has a turn running", |world, _, _| {
        if world.part::<super::Scenario>().file != FILE {
            return super::home::put_state(world, "has a turn running");
        }
        let id = have_thread(world, THREAD);
        update_row(world, &id, |row| {
            row.insert("latestRunId".into(), json!("r1"));
            row.insert("activeRunId".into(), json!("r1"));
            row.insert("status".into(), json!("running"));
        })?;
        super::home::unfold_working(world, THREAD)
    });

    // Swipes.
    steps.step(
        "the user swipes (?:the|an active) thread to reveal its actions",
        |world, _, _| swipe(world, THREAD, REVEAL, 0.0),
    );
    steps.step(&format!("the main action offered is {Q}"), |world, c, _| {
        offers(world, THREAD, "swipePrimary", &c[0])
    });
    steps.step("the user is also offered to snooze it", |world, _, _| {
        offers(world, THREAD, "swipeSnooze", "Snooze")
    });
    steps.step(
        "the user swipes the thread all the way across",
        |world, _, _| swipe(world, THREAD, ACROSS, 0.0),
    );
    steps.step("the thread is settled", |world, _, _| {
        sent(world, "thread.settle", |_| true)?;
        placed(world, THREAD, "settled")
    });
    steps.step("the thread is active again", |world, _, _| {
        sent(world, "thread.unsettle", |_| true)?;
        placed(world, THREAD, "active")
    });
    steps.step("the thread is no longer snoozed", |world, _, _| {
        sent(world, "thread.unsnooze", |_| true)?;
        placed(world, THREAD, "active")
    });
    steps.step(
        "the user swipes the thread and chooses to snooze it until (in 1 hour|in 3 hours|this evening|tomorrow|next week)",
        |world, c, _| {
            ask_snooze(world)?;
            let (id, _) = preset(&c[0], world.now())?;
            pick(world, &format!("snooze:{id}"))
        },
    );
    steps.step(
        "the thread is snoozed until (in 1 hour|in 3 hours|this evening|tomorrow|next week)",
        |world, c, _| {
            let (_, wake) = preset(&c[0], world.now())?;
            sent(world, "thread.snooze", |command| {
                command["snoozedUntil"]
                    .as_str()
                    .and_then(|at| DateTime::parse_from_rfc3339(at).ok())
                    .is_some_and(|at| at.timestamp() == wake.timestamp())
            })?;
            placed(world, THREAD, "snoozed")
        },
    );
    steps.step(
        "the user swipes the thread to snooze it but dismisses the choice",
        |world, _, _| {
            ask_snooze(world)?;
            world.back()?;
            world.wait_until(
                |world| !sheet_up(world),
                |world| format!("the choice to go: {}", screen(world)),
            )?;
            world.let_popups_settle()
        },
    );
    steps.step("the thread is still active", |world, _, _| {
        expect!(
            world.mc.commands.is_empty(),
            "the MC has {}",
            world.describe_commands()
        );
        placed(world, THREAD, "active")
    });
    steps.step(
        "the environment will reject settling the thread",
        |world, _, _| {
            have_state(world, THREAD, "active")?;
            world
                .mc
                .refusals
                .insert("thread.settle".into(), "The agent is busy".into());
            Ok(())
        },
    );
    steps.step(
        "the thread returns to its place in the list",
        |world, _, _| {
            sent(world, "thread.settle", |_| true)?;
            placed(world, THREAD, "active")?;
            world.wait_until(
                |world| pulled(world, THREAD) == 0.0,
                |world| format!("the row to come back from {}", pulled(world, THREAD)),
            )?;
            let Some(item) = row_now(world, THREAD) else {
                fail!("no row for {THREAD}: {}", screen(world));
            };
            let (at, was) = (middle(world, item)?.1, world.part::<Finger>().row_y);
            expect!((at - was).abs() < 1.0, "the row went from {was} to {at}");
            Ok(())
        },
    );
    steps.step("the user is told the action failed", |world, _, _| {
        toast(world, "Failed to settle thread")?;
        toast(world, "The agent is busy")
    });
    steps.step("the thread is not archived", |world, _, _| {
        expect!(
            !was_sent(world, "thread.archive") && world.find("confirmAccept").is_none(),
            "the MC has {}: {}",
            world.describe_commands(),
            screen(world)
        );
        row(world, THREAD).map(|_| ())
    });
    steps.step(
        "the user is told to wait for the agent or stop it first",
        |world, _, _| toast(world, "Wait for it to finish, or stop it first"),
    );

    // A finger that is scrolling.
    steps.step("the user is scrolling the thread list", |world, _, _| {
        fill_list(world)?;
        let item = row(world, "Thread 14")?;
        let (_, y) = middle(world, item)?;
        press(world, PHONE.0 - 40.0, y)?;
        slide(world, 0.0, -120.0)?;
        let now = row_now(world, "Thread 14").map(|row| middle(world, row));
        let Some(Ok((_, now))) = now else {
            fail!("the row under the finger went: {}", screen(world));
        };
        expect!(now < y - 60.0, "the list has not scrolled: {y} to {now}");
        Ok(())
    });
    steps.step(
        "the user's finger moves sideways over a thread",
        |world, _, _| slide(world, -REVEAL, 0.0),
    );
    steps.step("no thread action is revealed", |world, _, _| {
        let revealed = |world: &World| {
            world
                .find_where(|engine, item| engine.read_by_name(item, "swiped").to_number() > 0.0)
                .is_some()
        };
        expect!(!revealed(world), "a row is aside under the finger");
        lift(world)?;
        expect!(!revealed(world), "a row is aside: {}", screen(world));
        expect!(
            world.mc.commands.is_empty(),
            "the MC has {}",
            world.describe_commands()
        );
        Ok(())
    });
    steps.step("the Android thread list is at rest", |world, _, _| {
        have_state(world, THREAD, "active")?;
        fill_list(world)
    });
    steps.step(
        "the user swipes a thread sideways with some upward drift",
        |world, _, _| swipe(world, THREAD, REVEAL, -60.0),
    );
    steps.step(
        "its actions open without scrolling the list",
        |world, _, _| {
            offers(world, THREAD, "swipePrimary", "Settle")?;
            offers(world, THREAD, "swipeSnooze", "Snooze")?;
            let Some(item) = row_now(world, THREAD) else {
                fail!("no row for {THREAD}: {}", screen(world));
            };
            let (at, was) = (middle(world, item)?.1, world.part::<Finger>().row_y);
            expect!((at - was).abs() < 1.0, "the list went from {was} to {at}");
            Ok(())
        },
    );

    // Long presses.
    steps.step(
        "the user long presses (?:the|an active) thread",
        |world, _, _| open_menu(world, THREAD),
    );
    steps.step(
        "the user opens the menu of an active thread",
        |world, _, _| open_menu(world, THREAD),
    );
    steps.step(&format!("the user is offered to {Q}"), |world, c, _| {
        menu_offers(world, &c[0])
    });
    steps.surface_step("\"(Archive)\" is offered", |world, c, _| {
        menu_offers(world, &c[0])
    });
    steps.step(
        &format!("the user is not offered to {Q} or {Q}"),
        |world, c, _| {
            let ids = menu_ids(world)?;
            for action in [&c[0], &c[1]] {
                let (id, _) = named(action)?;
                expect!(!ids.iter().any(|i| i == id), "the menu has {ids:?}");
            }
            Ok(())
        },
    );
    steps.surface_step("the user chooses \"Archive\"", |world, _, _| {
        pick(world, "archive")
    });
    steps.step("the thread is archived", |world, _, _| {
        sent(world, "thread.archive", |_| true)?;
        world.wait_until(
            |world| row_now(world, THREAD).is_none(),
            |world| format!("{THREAD} off the list: {}", screen(world)),
        )
    });
    steps.step(
        "the user chooses to delete a thread from its long-press menu",
        |world, _, _| {
            have_state(world, THREAD, "active")?;
            open_menu(world, THREAD)?;
            pick(world, "delete")
        },
    );
    steps.step("the user is asked to confirm", |world, _, _| {
        world.wait_until(
            |world| world.find("confirmAccept").is_some() && screen(world).contains(THREAD),
            |world| format!("the question: {}", screen(world)),
        )?;
        expect!(!was_sent(world, "thread.delete"), "it is deleted already");
        world.let_popups_settle()
    });
    steps.step("the thread is still listed", |world, _, _| {
        world.wait_until(
            |world| world.find("confirmAccept").is_none(),
            |world| format!("the question to go: {}", screen(world)),
        )?;
        expect!(!was_sent(world, "thread.delete"), "the thread is deleted");
        row(world, THREAD).map(|_| ())
    });
    steps.step(
        "(?:the user is looking at|a thread is shown in the) archived threads",
        |world, _, _| {
            let id = have_thread(world, THREAD);
            update_row(world, &id, |row| {
                row.insert("archivedAt".into(), json!("2026-09-23T09:30:00Z"));
            })?;
            open_archive(world)?;
            world.wait_until(
                |world| archived_row(world, THREAD).is_some(),
                |world| format!("{THREAD} in the archive: {}", screen(world)),
            )
        },
    );
    steps.step("the user long presses an archived thread", |world, _, _| {
        let Some(item) = archived_row(world, THREAD) else {
            fail!("no archived row: {}", screen(world));
        };
        world.hold(item, sheet_up, "the archived thread's menu")?;
        world.let_popups_settle()
    });
    steps.step(
        "the user is offered to (unarchive|delete) it",
        |world, c, _| {
            let Some(item) = entry(world, &c[0]) else {
                fail!("the menu has no {}: {}", c[0], screen(world));
            };
            expect!(world.flag(item, "enabled"), "{} cannot be chosen", c[0]);
            Ok(())
        },
    );

    // Back over a thread's menu.
    steps.step("a thread is shown in the thread list", |world, _, _| {
        have_state(world, THREAD, "active")?;
        row(world, THREAD).map(drop)
    });
    steps.step("the user long presses a thread there", |world, _, _| {
        let Some(item) = archived_row(world, THREAD).or_else(|| row_now(world, THREAD)) else {
            fail!("no row of {THREAD}: {}", screen(world));
        };
        world.part::<UnderMenu>().texts = world.texts();
        world.hold(item, sheet_up, "the thread's menu")?;
        world.let_popups_settle()
    });
    steps.step(
        "the user presses the phone's Back(?: again)?",
        |world, _, _| {
            let taken = world.back()?;
            world.part::<UnderMenu>().taken = taken;
            world.let_popups_settle()
        },
    );
    steps.step(
        "the thread's menu is gone and the screen under it is as it was",
        |world, _, _| {
            expect!(world.part::<UnderMenu>().taken, "Back left the app");
            expect!(!sheet_up(world), "the menu is up: {}", screen(world));
            let before = world.part::<UnderMenu>().texts.join(" | ");
            let now = screen(world);
            expect!(now == before, "the screen was {before}, and is {now}");
            Ok(())
        },
    );
    // A dialog of the shell's own: it has no Back of its own, so the window's
    // takes it (its scrim is what says so), and the screen under the dialog is
    // left where it is.
    steps.step(
        "the user is renaming it in a dialog over the thread",
        |world, _, _| {
            open_menu(world, THREAD)?;
            pick(world, "rename")?;
            world.wait_until(
                |world| world.find("renameThreadTitle").is_some(),
                |world| format!("the rename dialog: {}", screen(world)),
            )?;
            world.let_popups_settle()
        },
    );
    steps.step(
        "the app is still in front and the same thread is still the screen under it",
        |world, _, _| {
            expect!(
                world.part::<UnderMenu>().taken,
                "Back left the app: {}",
                back_state(world)
            );
            world.sync()?;
            expect!(
                world.find("threadScreen").is_some() && shown_thread(world) == THREAD,
                "{THREAD} under the dialog, not {}; the window has {}",
                screen(world),
                back_state(world)
            );
            Ok(())
        },
    );
    steps.step("the phone leaves the app", |world, _, _| {
        expect!(!world.part::<UnderMenu>().taken, "the app took Back");
        Ok(())
    });
    steps.step("the list of settings shows", |world, _, _| {
        world.wait_until(
            |world| {
                world.find("settingsSections").is_some() && world.find("archivedThreads").is_none()
            },
            |world| format!("the list of settings: {}", screen(world)),
        )
    });

    // The way back. Android turns the finger's swipe from the screen's edge
    // into Back before the app sees it, so Back is what the app is given.
    steps.step(
        "the user opened a thread from the home screen",
        |world, _, _| {
            have_state(world, THREAD, "active")?;
            open_thread(world, THREAD)
        },
    );
    steps.step(
        "the user swipes from the leading edge of the screen",
        |world, _, _| {
            expect!(world.back()?, "Back left the app");
            Ok(())
        },
    );
    steps.step("the home screen shows", |world, _, _| {
        world.wait_until(
            |world| world.find("homeScreen").is_some() && world.find("threadScreen").is_none(),
            |world| format!("the home screen: {}", screen(world)),
        )
    });
}
