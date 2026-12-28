//! What the phone keeps and does while it cannot reach its environment,
//! and as the system sends it to the background and back
//! (features/mobile/offline-and-lifecycle.feature), as mobile-qt's
//! OfflineSteps. "Unreachable" is the MC taking no connection and dropping
//! the one it has; "reachable" is it taking them again, which the phone
//! finds on its own. The outbox's scenarios (messages waiting to send) are
//! not here: the Ljós shell's composer has no outbox yet.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use hal_c2_mc::Phase;
use hal_c2_mobile::resume::ResumeConnection;
use serde_json::json;

use crate::expect;
use crate::harness::{Outcome, Q, Steps, show};
use crate::phone::PhoneWorld;
use crate::phone::notifications::background;
use crate::phone::thread::{editor, have_thread, open_thread, shown_thread, thread_row};
use crate::steps::stream::{FakeStreams, change_quietly, set};
use crate::world::World;

const NOW: &str = "2026-09-23T10:00:00Z";
/// What the phone last saw of the Background's thread.
const LAST_SEEN: &str = "The checkout total includes tax now.";
/// A thread the phone lists and never opened.
const NEVER_OPENED: &str = "Release notes";
/// A thread started on another device while the phone was away.
const STARTED_AWAY: &str = "Ship it";
/// What the agent said while the app was away.
const WHILE_AWAY: &str = "Shipping is next.";

#[derive(Default)]
pub(super) struct Offline {
    pub(super) connections: usize,
    /// Whether the Background's thread holds what the phone last saw.
    seeded: bool,
    /// Each connection check's verdict since the app went away.
    checks: Rc<RefCell<Vec<bool>>>,
    watching: bool,
}

pub(super) fn offline(world: &mut World) -> &mut Offline {
    world.part::<Offline>()
}

pub(super) fn screen(world: &World) -> String {
    world.texts().join(" | ")
}

pub(super) fn connected(world: &World) -> bool {
    world.state("connection")["phase"] == "connected"
}

pub(super) fn shows(world: &World, said: &str) -> bool {
    world.texts().iter().any(|text| text.contains(said))
}

/// Back to home from a thread, if one is open.
pub(super) fn leave_thread(world: &mut World) -> Outcome {
    if world.find("threadScreen").is_some() {
        world.back()?;
        world.wait_until(
            |world| world.find("homeScreen").is_some(),
            |world| format!("home; the screen says: {}", screen(world)),
        )?;
    }
    Ok(())
}

pub(super) fn be_in(world: &mut World, title: &str) -> Outcome {
    if shown_thread(world) != title {
        leave_thread(world)?;
        open_thread(world, title)?;
    }
    Ok(())
}

/// A turn item of the Background's thread, as the MC sends it.
fn say(world: &mut World, id: &str, fields: serde_json::Value) -> Outcome {
    let thread = world.phone().thread.clone();
    world.mc.part::<FakeStreams>().thread = thread;
    set(world, "turn-item", id, fields)
}

/// The Background's thread holds a conversation, which the phone opened
/// and so keeps; and a second thread it lists and never opened.
pub(super) fn seed(world: &mut World) -> Outcome {
    // A scenario that reviewed the thread already holds a conversation the
    // phone opened; seeding another over its runs would replace it.
    if offline(world).seeded || world.phone().thread.is_empty() || super::review::reviewing(world) {
        return Ok(());
    }
    offline(world).seeded = true;
    let thread = world.phone().thread.clone();
    world.mc.part::<FakeStreams>().thread = thread;
    set(
        world,
        "run",
        "run-1",
        json!({"id": "run-1", "ordinal": 1, "status": "completed",
               "requestedAt": NOW, "startedAt": NOW, "completedAt": NOW}),
    )?;
    say(
        world,
        "reply:run-1",
        json!({"id": "reply:run-1", "type": "assistant_message", "runId": "run-1", "ordinal": 2,
               "status": "completed", "text": LAST_SEEN, "updatedAt": NOW}),
    )?;
    // The screen the scenario is on stays.
    let shown = shown_thread(world);
    leave_thread(world)?;
    have_thread(world, NEVER_OPENED);
    thread_row(world, NEVER_OPENED)?;
    open_thread(world, "Fix checkout")?;
    world.wait_until(
        |world| shows(world, LAST_SEEN),
        |world| format!("the conversation; the screen says: {}", screen(world)),
    )?;
    if shown == "Fix checkout" {
        return Ok(());
    }
    leave_thread(world)?;
    if !shown.is_empty() {
        open_thread(world, &shown)?;
    }
    Ok(())
}

/// Which of the other MCs is called `label`, if one is.
fn other_named(world: &World, label: &str) -> Option<usize> {
    world.others.iter().position(|mc| mc.label == label)
}

/// The scenario's own MC is the one named, or it has no name yet and
/// takes this one.
pub(super) fn the_main(world: &mut World, label: &str) -> Outcome {
    if world.mc.label.is_empty() {
        world.mc.label = label.to_owned();
    }
    expect!(
        world.mc.label == label,
        "no environment is called {label}; the phone's is {}",
        world.mc.label
    );
    Ok(())
}

/// The MC takes no connection and drops the one it has; the phone keeps
/// trying on its own, not so often that the scenario is busy with it.
pub(super) fn go_down(world: &mut World) -> Outcome {
    seed(world)?;
    world
        .client()
        .set_retry_delays(vec![Duration::from_millis(200)]);
    world.mc.stop_accepting();
    world.mc.drop_connection();
    world.wait_for_with(
        |w| w.client().phase() == Phase::Retrying,
        |w| {
            format!(
                "a retry to be scheduled; the connection is {}",
                show(&w.state("connection"))
            )
        },
    )
}

pub(super) fn come_back(world: &mut World) -> Outcome {
    let before = world.mc.connections.len();
    offline(world).connections = before;
    world.mc.start_accepting();
    world.wait_for_with(
        move |w| {
            w.mc.connections.len() > before
                && connected(w)
                && hal_c2_shell::store::with(w.engine(), |store| store.synchronized())
        },
        |w| {
            format!(
                "the phone to reconnect; it is {}",
                show(&w.state("connection"))
            )
        },
    )
}

/// The connection notice, open.
pub fn open_connection_notice(world: &mut World) -> Outcome {
    let notice = world.item("connectionNotice")?;
    if !world.flag(notice, "open") {
        world.touch("connectionNoticeButton")?;
    }
    world.wait_until(
        |world| {
            world
                .find("connectionNotice")
                .is_some_and(|notice| world.flag(notice, "open"))
        },
        |world| {
            format!(
                "the connection notice to open; the screen shows: {}",
                screen(world)
            )
        },
    )
}

pub fn past_grace(world: &mut World) -> Outcome {
    world.wait_until(
        |world| world.state("connection")["settling"] != true,
        |_| "the reconnect to be past its grace".into(),
    )
}

pub(super) fn type_into(world: &mut World, title: &str, text: &str) -> Outcome {
    be_in(world, title)?;
    let input = editor(world)?;
    world.touch_item(input)?;
    let before = world.text_of(input, "text");
    world.type_text(text)?;
    let after = world.text_of(input, "text");
    expect!(
        after == format!("{before}{text}"),
        "the composer reads {after}"
    );
    Ok(())
}

pub fn register(steps: &mut Steps) {
    // Coming back to the app.
    steps.surface_step(
        "the user switched away from the app for (5 seconds|a minute)",
        |world, c, _| {
            seed(world)?;
            let now = Rc::new(Cell::new(0_i64));
            let clock = now.clone();
            let threshold = world.with::<ResumeConnection, _>(|resume, _| {
                resume.set_clock(move || clock.get());
                resume.threshold()
            })?;
            if !offline(world).watching {
                offline(world).watching = true;
                let checks = offline(world).checks.clone();
                world
                    .client()
                    .on_checked(move |alive| checks.borrow_mut().push(alive));
            }
            offline(world).checks.borrow_mut().clear();
            offline(world).connections = world.mc.connections.len();
            background(world)?;
            let long = c[0] == "a minute";
            if long {
                // The agent answered meanwhile, in the thread the phone has
                // open no more.
                // The frozen socket hears none of it: only the new
                // connection's catch-up can bring it.
                let thread = world.phone().thread.clone();
                world.mc.part::<FakeStreams>().thread = thread;
                change_quietly(
                    world,
                    "turn-item",
                    "reply:away",
                    json!({"s": {"id": "reply:away", "type": "assistant_message", "ordinal": 9,
                                 "status": "completed", "text": WHILE_AWAY, "updatedAt": NOW}}),
                    true,
                )?;
            }
            now.set(now.get() + if long { 60_000 } else { 5_000 });
            expect!(
                threshold == 10_000,
                "the phone replaces its connection after {threshold} ms away"
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the phone checks the existing connection instead of reconnecting",
        |world, _, _| {
            let checks = offline(world).checks.clone();
            let seen = checks.clone();
            world.wait_for("the connection to be checked", move |_| {
                !seen.borrow().is_empty()
            })?;
            world.sync()?;
            let alive = checks.borrow().last().copied().unwrap_or(false);
            let before = offline(world).connections;
            expect!(
                alive && world.mc.connections.len() == before && connected(world),
                "{} connections, {before} before; the check found it {}",
                world.mc.connections.len(),
                if alive { "alive" } else { "dead" }
            );
            Ok(())
        },
    );
    steps.surface_step(&format!("the phone reconnects to {Q}"), |world, _, _| {
        let before = offline(world).connections;
        world.wait_for_with(
            move |w| w.mc.connections.len() > before && connected(w),
            |w| {
                format!(
                    "a new connection; there are {} and it is {}",
                    w.mc.connections.len(),
                    show(&w.state("connection"))
                )
            },
        )
    });
    steps.surface_step(
        &format!("{Q} catches up on what happened while the app was away"),
        |world, c, _| {
            be_in(world, &c[0])?;
            world.wait_until(
                |world| shows(world, WHILE_AWAY),
                |world| {
                    format!(
                        "what the agent said meanwhile; the screen says: {}",
                        screen(world)
                    )
                },
            )
        },
    );

    // No connection.
    steps.surface_step(&format!("{Q} is unreachable"), |world, c, _| {
        if let Some(other) = other_named(world, &c[0]) {
            let mc = &mut world.others[other];
            mc.stop_accepting();
            mc.drop_connection();
            return world.wait_for_with(
                move |w| !w.others[other].connected(),
                |w| format!("the phone to lose {}", w.others[other].label),
            );
        }
        the_main(world, &c[0])?;
        go_down(world)
    });
    steps.surface_step(&format!("{Q} becomes reachable"), |world, c, _| {
        if let Some(other) = other_named(world, &c[0]) {
            world.others[other].start_accepting();
            return world.wait_for_with(
                move |w| w.others[other].connected(),
                |w| format!("the phone to reach {} again", w.others[other].label),
            );
        }
        the_main(world, &c[0])?;
        come_back(world)
    });
    steps.surface_step("the last known conversation is shown", |world, _, _| {
        world.wait_until(
            |world| shows(world, LAST_SEEN),
            |world| {
                format!(
                    "the conversation the phone kept; the screen says: {}",
                    screen(world)
                )
            },
        )
    });
    steps.surface_step(
        "the user is told cached data remains available until the connection returns",
        |world, _, _| {
            past_grace(world)?;
            open_connection_notice(world)?;
            expect!(
                shows(
                    world,
                    "What was loaded stays readable until the connection returns."
                ),
                "the notice says: {}",
                screen(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the user is told the app will keep retrying automatically",
        |world, _, _| {
            // Something changed meanwhile, which the phone hears of once it
            // is back.
            world.mc.threads.insert(
                "thread-away".into(),
                json!({"id": "thread-away", "title": STARTED_AWAY, "projectId": "shop",
                       "createdAt": NOW, "updatedAt": NOW}),
            );
            past_grace(world)?;
            open_connection_notice(world)?;
            expect!(
                shows(world, "HAL-C2 keeps trying."),
                "the notice says: {}",
                screen(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the thread list is current again without the user doing anything",
        |world, _, _| {
            leave_thread(world)?;
            thread_row(world, STARTED_AWAY).map(drop)
        },
    );

    // Suspended and stopped.
    steps.surface_step(&format!("the user has typed {Q} in {Q}"), |world, c, _| {
        type_into(world, &c[1], &c[0])
    });
    steps.surface_step(
        "the system suspends and later terminates the app",
        |world, _, _| {
            background(world)?;
            world.close()
        },
    );
    steps.surface_step("the user opens the app again", |world, _, _| world.open());
    steps.surface_step(
        &format!("the draft in {Q} still reads {Q}"),
        |world, c, _| {
            world.wait_until(connected, |world| {
                format!(
                    "the reopened app to connect; it is {}",
                    show(&world.state("connection"))
                )
            })?;
            // The app opens where it was closed, or at home: the thread is a
            // tap away.
            world.wait_until(
                |world| world.find("threadScreen").is_some() || world.find("homeScreen").is_some(),
                |world| format!("a screen; the app says: {}", screen(world)),
            )?;
            if world.find("threadScreen").is_none() {
                open_thread(world, &c[0])?;
            }
            world.wait_until(
                |world| shown_thread(world) == c[0],
                |world| format!("{}; the screen says: {}", c[0], screen(world)),
            )?;
            let input = editor(world)?;
            world.wait_until(
                |world| world.text_of(input, "text") == c[1],
                |world| {
                    format!(
                        "the draft; the composer reads: {}",
                        world.text_of(input, "text")
                    )
                },
            )
        },
    );
}
