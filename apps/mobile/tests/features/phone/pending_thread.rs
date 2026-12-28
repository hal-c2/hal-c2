//! A thread asked for from a notification or a link before the phone has
//! it, one whose conversation the environment refuses, and one deleted
//! elsewhere while it is open
//! (features/mobile/offline-and-lifecycle.feature).

use serde_json::{Value, json};

use super::offline::{be_in, come_back, connected, go_down, past_grace, screen, shows, the_main};
use super::thread::{have_thread, shown_thread};
use crate::expect;
use crate::harness::{Outcome, Q, Steps, show};
use crate::phone::PhoneWorld;
use crate::steps::stream::{FakeStreams, followers};
use crate::world::World;

/// A thread the phone has never heard of.
const NEVER_LOADED: &str = "Release checklist";
const NEVER_LOADED_ID: &str = "thread-never-loaded";
const WHEN: &str = "2026-09-23T09:00:00Z";
/// What the environment says when it refuses a thread's stream.
const REFUSAL: &str = "unknown environment";

const OPENING: &str = "Opening the thread…";
const UNAVAILABLE: &str = "Thread unavailable";

fn link(world: &World, thread: &str) -> String {
    format!("hal-c2://thread/{}/{thread}", world.mc.environment_id)
}

/// The labels of the buttons the shown toasts offer.
fn offered(world: &World) -> Vec<String> {
    let toasts = world.state("toasts");
    let items = toasts["items"].as_array().cloned().unwrap_or_default();
    items
        .iter()
        .flat_map(|toast| toast["actions"].as_array().cloned().unwrap_or_default())
        .filter_map(|action| action["label"].as_str().map(str::to_owned))
        .filter(|label| shows(world, label))
        .collect()
}

fn wait_to_show(world: &mut World, title: &str) -> Outcome {
    world.wait_until(
        |w| shown_thread(w) == title,
        |w| format!("{title} to open; the screen says: {}", screen(w)),
    )
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        &format!("{Q} is reconnecting after a failed connection"),
        |world, c, _| {
            the_main(world, &c[0])?;
            go_down(world)?;
            past_grace(world)
        },
    );
    steps.surface_step(
        "the user opens a thread the phone has never loaded, from a notification or a link",
        |world, _, _| {
            // The environment has it; the phone was not there to hear so.
            world.mc.threads.insert(
                NEVER_LOADED_ID.into(),
                json!({"id": NEVER_LOADED_ID, "title": NEVER_LOADED, "projectId": "shop",
                       "createdAt": WHEN, "updatedAt": WHEN}),
            );
            let link = link(world, NEVER_LOADED_ID);
            world.follow_link(&link)
        },
    );
    steps.surface_step(
        "the user is told the thread is unavailable for now and offered to reconnect",
        |world, _, _| {
            world.wait_until(
                |w| {
                    shows(w, "Thread unavailable for now")
                        && offered(w).iter().any(|label| label == "Reconnect")
                },
                |w| {
                    format!(
                        "the thread to be unavailable with a Reconnect; the toasts are {}, the screen says: {}",
                        show(&w.state("toasts")),
                        screen(w)
                    )
                },
            )
        },
    );
    steps.surface_step("no new task's draft takes its place", |world, _, _| {
        world.sync()?;
        let route = world.state("route");
        expect!(
            world.find("homeScreen").is_some() && world.find("threadScreen").is_none(),
            "the phone went to {}",
            show(&route)
        );
        Ok(())
    });
    steps.surface_step(
        &format!("once {Q} has synced the thread, it opens by itself"),
        |world, c, _| {
            the_main(world, &c[0])?;
            come_back(world)?;
            wait_to_show(world, NEVER_LOADED)?;
            expect!(
                !shows(world, UNAVAILABLE),
                "it is open and still called unavailable: {}",
                screen(world)
            );
            Ok(())
        },
    );

    steps.surface_step(
        "the phone is still loading its environments",
        |world, _, _| {
            // It starts with no copy of the thread list, and the environment
            // takes its connection without having described itself.
            world.close()?;
            let cache = world.home_dir().join("cache");
            if cache.exists() {
                std::fs::remove_dir_all(&cache)
                    .map_err(|e| crate::harness::Failure(e.to_string()))?;
            }
            world.mc.say_hello = false;
            world.open()
        },
    );
    steps.surface_step(&format!("the user opens a link to {Q}"), |world, c, _| {
        let id = have_thread(world, &c[0]);
        let link = link(world, &id);
        world.follow_link(&link)
    });
    steps.surface_step("the user sees that the thread is opening", |world, _, _| {
        world.wait_until(
            |w| shows(w, OPENING),
            |w| {
                format!(
                    "the thread to be opening; the connection is {}, the screen says: {}",
                    show(&w.state("connection")),
                    screen(w)
                )
            },
        )
    });
    steps.surface_step("the thread is not reported unavailable", |world, _, _| {
        world.advance(2_000)?;
        expect!(
            shows(world, OPENING) && !shows(world, UNAVAILABLE),
            "while it loads the screen says: {}",
            screen(world)
        );
        Ok(())
    });

    steps.surface_step(
        &format!("{Q} is connected and refuses to send {Q}"),
        |world, c, _| {
            the_main(world, &c[0])?;
            let environment = world.mc.environment_id.clone();
            world.mc.part::<FakeStreams>().offline.insert(environment);
            // The phone may follow it already, from when it was open before.
            let id = have_thread(world, &c[1]);
            for stream in followers(&world.mc, &id) {
                world
                    .mc
                    .send(&json!({"t": "error", "id": stream, "reason": REFUSAL}));
                world.mc.forget(stream);
            }
            world.sync()?;
            expect!(
                connected(world),
                "the connection is {}",
                show(&world.state("connection"))
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the user is told the conversation could not be loaded and the reason given",
        |world, _, _| {
            let said = format!("This conversation could not be loaded: {REFUSAL}");
            world.wait_until(
                |w| shows(w, &said),
                |w| format!("\"{said}\"; the screen says: {}", screen(w)),
            )
        },
    );

    steps.surface_step(&format!("{Q} is open on the phone"), |world, c, _| {
        have_thread(world, &c[0]);
        be_in(world, &c[0])
    });
    steps.surface_step(
        &format!("{Q} is deleted on another device"),
        |world, c, _| {
            let id = have_thread(world, &c[0]);
            let mut gone = world.mc.threads.remove(&id).unwrap_or(Value::Null);
            gone["deletedAt"] = json!(WHEN);
            world.mc.send_row(&id, &gone);
            world.sync()
        },
    );
    steps.surface_step(
        "the user is told the thread was deleted or is no longer available",
        |world, _, _| {
            world.wait_until(
                |w| {
                    shown_thread(w).is_empty()
                        && shows(w, "This thread was deleted or is no longer available")
                },
                |w| {
                    format!(
                        "to be told the thread is gone; the screen says: {}",
                        screen(w)
                    )
                },
            )
        },
    );
}
