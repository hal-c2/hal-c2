//! Moving through a long thread on the phone
//! (timeline/scrolling-and-links, mobile-qt's ScrollingSteps): the phone's
//! own thread screen opening another thread at its end, a tall reply
//! landing on its real end, a thread still loading opening at its latest
//! output and never showing another's messages, and a long thread with
//! every turn loaded offering nothing earlier at its top.

use chrono::Duration;
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::threads::ThreadStore;
use ljos::prelude::{ObjectId, Value as Lv};
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::phone::pairing::thread_list;
use crate::phone::thread::{have_thread, open_thread, shown_thread};
use crate::steps::local_cache::every_turn_loaded;
use crate::steps::stream::{
    FakeStreams, answer_waiting, change_quietly, describe, iso, now, read, role, row_count,
    sent_since, status,
};
use crate::world::World;
use crate::{expect, fail};

// Fewer calls a turn than the desktop's seed, so the turns fill several
// phone screens without scrolling away reaching the top.
const TURNS: i64 = 28;
const CALLS: i64 = 8;
const OTHER: &str = "Second thread";
/// The reply "the user is reading" a thread ends with.
const OWN_WORDS: &str = "Tax totals are done";

/// The threads given their long history by this scenario.
#[derive(Default)]
struct Seeded(Vec<String>);

/// The thread the user was reading before switching away.
#[derive(Default)]
struct Reading(String);

/// The frames sent before the step that is checked.
#[derive(Default)]
struct Sent(usize);

fn real(world: &World, item: ljos::ObjectId, name: &str) -> f64 {
    match PhoneWorld::read(world, item, name) {
        Lv::Real(r) => r,
        Lv::Int(n) => f64::from(n),
        _ => 0.0,
    }
}

/// The thread `id` given `TURNS` settled turns, each a question, `CALLS`
/// tool calls and "Answer <n>", then a running turn whose reply "reply"
/// is still being written: on the MC only, as nobody follows it yet.
fn seed_long(world: &mut World, id: &str) -> Outcome {
    if world.part::<Seeded>().0.iter().any(|seeded| seeded == id) {
        return Ok(());
    }
    world.part::<Seeded>().0.push(id.to_owned());
    let followed = std::mem::replace(&mut world.mc.part::<FakeStreams>().thread, id.to_owned());
    let seeded = seed_turns(world);
    world.mc.part::<FakeStreams>().thread = followed;
    seeded
}

/// What marks the seeded history of the thread `id` as its own.
fn mark(id: &str) -> String {
    format!("({id})")
}

fn seed_turns(world: &mut World) -> Outcome {
    fn next(world: &mut World) -> i64 {
        let fake = world.mc.part::<FakeStreams>();
        fake.ordinal += 1;
        fake.ordinal
    }
    fn put(world: &mut World, kind: &str, id: &str, mut fields: Json) -> Outcome {
        fields["id"] = json!(id);
        change_quietly(world, kind, id, json!({"s": fields}), true)
    }
    let thread = world.mc.part::<FakeStreams>().thread.clone();
    for n in 1..=TURNS {
        let started = now() - Duration::seconds(3600 - n * 60);
        let run = format!("run-{}", world.mc.part::<FakeStreams>().ordinal + 1);
        let ordinal = next(world);
        put(
            world,
            "run",
            &run,
            json!({"ordinal": ordinal, "status": "completed",
                   "requestedAt": iso(started), "startedAt": iso(started),
                   "completedAt": iso(started + Duration::seconds(30))}),
        )?;
        let item = |world: &mut World, kind: &str, more: Json| -> Outcome {
            let ordinal = next(world);
            let mut fields = json!({"type": kind, "runId": run, "status": "completed",
                                    "updatedAt": iso(started), "ordinal": ordinal});
            if let Some(more) = more.as_object() {
                for (k, v) in more {
                    fields[k] = v.clone();
                }
            }
            put(world, "turn-item", &format!("{kind}:{ordinal}"), fields)
        };
        item(
            world,
            "user_message",
            json!({"text": format!("Question {n} {}", mark(&thread))}),
        )?;
        for call in 1..=CALLS {
            item(
                world,
                "command_execution",
                json!({"input": format!("bun test {call}"), "exitCode": 0}),
            )?;
        }
        item(
            world,
            "assistant_message",
            json!({"text": format!("Answer {n} {}", mark(&thread))}),
        )?;
    }
    let run = format!("run-{}", world.mc.part::<FakeStreams>().ordinal + 1);
    let ordinal = next(world);
    put(
        world,
        "run",
        &run,
        json!({"ordinal": ordinal, "status": "running",
               "requestedAt": iso(now()), "startedAt": iso(now())}),
    )?;
    let ordinal = next(world);
    put(
        world,
        "turn-item",
        &format!("message:{run}"),
        json!({"type": "user_message", "runId": run, "ordinal": ordinal,
               "status": "completed", "text": "Add a tax line to the cart",
               "updatedAt": iso(now())}),
    )?;
    let ordinal = next(world);
    put(
        world,
        "turn-item",
        "reply",
        json!({"type": "assistant_message", "runId": run, "ordinal": ordinal,
               "status": "running", "text": "The cart", "streaming": true,
               "updatedAt": iso(now())}),
    )
}

/// The reply of the thread `id` (seeded) now reads `said`, on the MC only.
fn rewrite_reply(world: &mut World, id: &str, said: &str) -> Outcome {
    let followed = std::mem::replace(&mut world.mc.part::<FakeStreams>().thread, id.to_owned());
    let changed = change_quietly(
        world,
        "turn-item",
        "reply",
        json!({"s": {"text": said}}),
        true,
    );
    world.mc.part::<FakeStreams>().thread = followed;
    changed
}

/// The thread the scenario is about from now on: its stream is the one
/// stream.rs's changes go to.
fn follow(world: &mut World, id: &str) {
    world.phone().thread = id.to_owned();
    let environment = world.mc.environment_id.clone();
    let fake = world.mc.part::<FakeStreams>();
    fake.thread = id.to_owned();
    fake.environment = environment;
}

fn key_of(world: &World, id: &str) -> String {
    format!("{}:{id}", world.mc.environment_id)
}

/// Back to the thread list, the client forgetting what it held of `id`,
/// so opening it again loads it from its MC.
fn forget_thread(world: &mut World, id: &str) -> Outcome {
    let key = key_of(world, id);
    world.with::<Navigation, _>(|n, engine| n.open(engine, Route::Home))?;
    world.with::<ThreadStore, _>(|s, engine| s.close(engine, &key))?;
    if let Some(cache) = hal_c2_shell::store::cache(world.engine()) {
        cache.forget_thread(&key);
    }
    world.sync()?;
    thread_list(world).map(drop)
}

fn wait_live(world: &mut World) -> Outcome {
    world.wait_until(
        |w| status(w) == "live",
        |w| format!("the thread to follow its MC; {}", describe(w)),
    )
}

/// The user opens the long thread `title` from the thread list (seeding it
/// first), and it follows its MC.
fn open_long(world: &mut World, title: &str) -> Outcome {
    world.open()?;
    let id = have_thread(world, title);
    forget_thread(world, &id)?;
    seed_long(world, &id)?;
    follow(world, &id);
    open_thread(world, title)?;
    wait_live(world)
}

/// As the brick reads its own end (Timeline.qml's nearEnd).
fn at_end(world: &World, list: ObjectId) -> bool {
    real(world, list, "contentY") + real(world, list, "height")
        >= real(world, list, "originY") + real(world, list, "contentHeight") - 4.0
}

fn describe_list(world: &World, list: ObjectId) -> String {
    format!(
        "at {} of {} from {}, {} high, following {}, away {}",
        real(world, list, "contentY"),
        real(world, list, "contentHeight"),
        real(world, list, "originY"),
        real(world, list, "height"),
        PhoneWorld::flag(world, list, "following"),
        PhoneWorld::flag(world, list, "away")
    )
}

/// The phone's conversation, once drawn, at the end of the thread.
fn wait_at_end(world: &mut World) -> Outcome {
    world.wait_until(
        |w| {
            PhoneWorld::find(w, "timelineRows").is_some_and(|list| {
                real(w, list, "contentHeight") > real(w, list, "height")
                    && at_end(w, list)
                    && PhoneWorld::flag(w, list, "following")
            })
        },
        |w| match PhoneWorld::find(w, "timelineRows") {
            Some(list) => format!(
                "the view at the end of the thread; {}",
                describe_list(w, list)
            ),
            None => format!(
                "the conversation; the screen says: {}",
                w.texts().join(" | ")
            ),
        },
    )
}

/// The middle of `list`, in the window.
fn centre(world: &World, list: ObjectId) -> Outcome<(f64, f64)> {
    let (width, height) = (real(world, list, "width"), real(world, list, "height"));
    match world.engine().invoke_by_name(
        list,
        "mapToItem",
        &[Lv::Null, Lv::from(width / 2.0), Lv::from(height / 2.0)],
    ) {
        Ok(Lv::Point(point)) => Ok((point.x, point.y)),
        other => fail!("no point for the rows: {other:?}"),
    }
}

/// The wheel turned up until the view is more than a page from the end.
fn scroll_away(world: &mut World) -> Outcome {
    wait_at_end(world)?;
    let list = world.item("timelineRows")?;
    let (x, y) = centre(world, list)?;
    let far = |w: &World| {
        !PhoneWorld::flag(w, list, "following")
            && real(w, list, "originY") + real(w, list, "contentHeight")
                - (real(w, list, "contentY") + real(w, list, "height"))
                > real(w, list, "height")
    };
    for _ in 0..200 {
        if far(world) {
            return world.wait_until(
                |w| !PhoneWorld::flag(w, list, "moving"),
                |_| "the timeline to stop scrolling".into(),
            );
        }
        world.wheel(x, y, 1.0)?;
        world.advance(50)?;
    }
    fail!("the view away from the end; {}", describe_list(world, list))
}

/// Whether the screen shows text containing `said`.
fn shows(world: &World, said: &str) -> bool {
    world.texts().iter().any(|t| t.contains(said))
}

pub fn register(steps: &mut Steps) {
    // Another thread opens at its end.
    steps.surface_step(
        "the user has scrolled away from the end of the thread",
        |world, _, _| {
            open_long(world, "Tax line")?;
            scroll_away(world)
        },
    );
    steps.surface_step("the user opens another thread", |world, _, _| {
        let other = have_thread(world, OTHER);
        seed_long(world, &other)?;
        world.back()?;
        thread_list(world)?;
        follow(world, &other);
        open_thread(world, OTHER)?;
        wait_live(world)
    });
    steps.surface_step("the other thread shows its latest output", |world, _, _| {
        wait_at_end(world)
    });
    steps.surface_step("the composer is not resting", |world, _, _| {
        // The composer rests on one line while the user reads away from
        // the end (Composer.conversationScrolled, fed by the timeline's
        // scrolledAway).
        let list = world.item("timelineRows")?;
        expect!(
            !PhoneWorld::flag(world, list, "away"),
            "the view counts as scrolled away; {}",
            describe_list(world, list)
        );
        // And the composer itself has left its one-line rest.
        let composer = world.item("composer")?;
        world.wait_until(
            move |w| {
                PhoneWorld::flag(w, composer, "visible")
                    && !PhoneWorld::flag(w, composer, "resting")
            },
            move |w| {
                format!(
                    "the composer to leave its rest; it is resting {}, scrolled {}",
                    PhoneWorld::flag(w, composer, "resting"),
                    PhoneWorld::flag(w, composer, "conversationScrolled")
                )
            },
        )
    });

    // A tall reply that arrived while the user was elsewhere (upstream
    // #24622): taller than the view, with a table in it.
    steps.surface_step(
        &format!("{Q} got a long reply while the user was in another thread"),
        |world, c, _| {
            world.open()?;
            let id = have_thread(world, &c[0]);
            seed_long(world, &id)?;
            let words =
                "words that run on long enough to wrap the column they are in onto a second line";
            let mut said =
                format!("A paragraph before the table, {words}.\n\nAnother one, {words}.\n\n");
            said += "| Item | Finding | Now |\n|---|---|---|\n";
            for i in 0..16 {
                said += &format!(
                    "| #{} | `code` and {words} | a worker fixing it, with {words} |\n",
                    400 + i
                );
            }
            said += "\nThese are still going:\n";
            for i in 0..3 {
                said += &format!("- **#{}:** {words}.\n", 470 + i);
            }
            said += &format!("\nA paragraph after the list, {words}.");
            rewrite_reply(world, &id, &said)
        },
    );
    // Only this outline's tall-reply thread: any other quoted name must
    // stay the desktop's (panel.rs), not open a thread invented here.
    steps.surface_step("the user switches to \"Fix checkout\"", |world, _, _| {
        let title = "Fix checkout";
        let id = have_thread(world, title);
        expect!(
            world.part::<Seeded>().0.contains(&id),
            "\"{title}\" is not a thread this scenario seeded"
        );
        to_thread_list(world)?;
        follow(world, &id);
        open_thread(world, title)?;
        wait_live(world)
    });
    steps.surface_step(&format!("the user presses {Q} in {Q}"), |world, c, _| {
        expect!(c[0] == "Scroll to end", "no such control as {}", c[0]);
        let id = have_thread(world, &c[1]);
        to_thread_list(world)?;
        follow(world, &id);
        open_thread(world, &c[1])?;
        wait_live(world)?;
        scroll_away(world)?;
        world.wait_until(
            |w| {
                PhoneWorld::find(w, "jumpToLatest")
                    .is_some_and(|j| PhoneWorld::flag(w, j, "visible"))
            },
            |_| "\"Scroll to end\" to be offered".into(),
        )?;
        world.touch("jumpToLatest")
    });
    steps.surface_step(
        &format!("the end of the reply is in view, with no {Q} left to press"),
        |world, _, _| {
            wait_at_end(world)?;
            world.wait_until(
                |w| shows(w, "A paragraph after the list"),
                |w| {
                    format!(
                        "the end of the reply on screen; the screen says: {}",
                        w.texts().join(" | ")
                    )
                },
            )?;
            world.wait_until(
                |w| {
                    !PhoneWorld::find(w, "jumpToLatest")
                        .is_some_and(|j| PhoneWorld::flag(w, j, "visible"))
                },
                |_| "\"Scroll to end\" to go at the end".into(),
            )
        },
    );

    // A thread still loading, and switching to one.
    steps.surface_step(
        "the user opens a thread whose agent is still working",
        |world, _, _| {
            world.open()?;
            let id = have_thread(world, "Tax line");
            seed_long(world, &id)?;
            forget_thread(world, &id)?;
            follow(world, &id);
            // Its messages are held back: the MC is slow to answer.
            world.mc.part::<FakeStreams>().slow = true;
            open_thread(world, "Tax line")?;
            expect!(
                status(world) != "live",
                "the thread's messages arrived at once; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.surface_step("the thread's messages arrive", |world, _, _| release(world));
    steps.surface_step(
        "the view shows the latest output at the end, not the start of the thread",
        |world, _, _| {
            wait_at_end(world)?;
            world.wait_until(
                |w| shows(w, "The cart"),
                |w| {
                    format!(
                        "the latest output on screen; the screen says: {}",
                        w.texts().join(" | ")
                    )
                },
            )
        },
    );
    steps.surface_step(
        &format!("the user switches to {Q} while its messages are still loading"),
        |world, c, _| {
            // The thread being read ("the user is reading" is tablet.rs's)
            // gets its own long history first, so its words showing here
            // would show.
            let reading = shown_thread(world);
            let current = have_thread(world, &reading);
            world.part::<Reading>().0 = current.clone();
            seed_long(world, &current)?;
            rewrite_reply(world, &current, OWN_WORDS)?;
            forget_thread(world, &current)?;
            follow(world, &current);
            open_thread(world, &reading)?;
            wait_live(world)?;
            world.wait_until(
                |w| shows(w, OWN_WORDS),
                |w| {
                    format!(
                        "{reading}'s own reply on screen; the screen says: {}",
                        w.texts().join(" | ")
                    )
                },
            )?;
            to_thread_list(world)?;
            let id = have_thread(world, &c[0]);
            seed_long(world, &id)?;
            forget_thread(world, &id)?;
            follow(world, &id);
            world.mc.part::<FakeStreams>().slow = true;
            open_thread(world, &c[0])?;
            expect!(
                status(world) != "live",
                "the thread's messages arrived at once; {}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        &format!("no message of {Q} is shown under {Q}"),
        |world, c, _| {
            let shown = shown_thread(world);
            expect!(shown == c[1], "the screen shows {shown}");
            expect!(
                !shows(world, OWN_WORDS),
                "a message of {} is shown under {}; the screen says: {}",
                c[0],
                c[1],
                world.texts().join(" | ")
            );
            // Neither its last reply nor any earlier message of its own.
            let old = mark(&world.part::<Reading>().0);
            expect!(
                !world.texts().iter().any(|t| t.contains(&old)),
                "{}'s history is shown under {}; the screen says: {}",
                c[0],
                c[1],
                world.texts().join(" | ")
            );
            let foreign = (0..row_count(world)?).any(|row| {
                let said = text(&role(world, row, "text"));
                said.contains("Tax totals") || said.contains(&old)
            });
            expect!(
                !foreign,
                "the open thread holds {}'s messages; {}",
                c[0],
                describe(world)
            );
            // The held messages arrive, for a clean end.
            release(world)
        },
    );

    steps.step("every turn of the thread is loaded", |world, _, _| {
        world.open()?;
        let sent = every_turn_loaded(world)?;
        world.part::<Sent>().0 = sent;
        Ok(())
    });
    steps.step("no way to load earlier turns is offered", |world, _, _| {
        expect!(
            !read(world, |t| t.has_earlier())?,
            "the thread still has earlier turns"
        );
        // The phone's rows, up to their top.
        let list = world.item("timelineRows")?;
        let (width, height) = (real(world, list, "width"), real(world, list, "height"));
        let (x, y) = match world.engine().invoke_by_name(
            list,
            "mapToItem",
            &[Lv::Null, Lv::from(width / 2.0), Lv::from(height / 2.0)],
        ) {
            Ok(Lv::Point(point)) => (point.x, point.y),
            other => fail!("no point for the rows: {other:?}"),
        };
        let mut tries = 0;
        // At the top of what is loaded, as the brick reads it (originY,
        // which earlier rows move above zero).
        let at_top = |w: &World| {
            PhoneWorld::flag(w, list, "atYBeginning")
                || real(w, list, "contentY") <= real(w, list, "originY") + 1.0
        };
        while !at_top(world) {
            tries += 1;
            expect!(
                tries <= 30,
                "the view never reached the top; it is at {} from {} of {}",
                real(world, list, "contentY"),
                real(world, list, "originY"),
                real(world, list, "contentHeight")
            );
            world.wheel(x, y, 8.0)?;
            world.advance(50)?;
        }
        world.sync()?;
        let from = world.part::<Sent>().0;
        let asked = sent_since(world, from, "more");
        expect!(
            asked.is_empty(),
            "the MC was asked for earlier turns there are none of"
        );
        expect!(
            !world
                .find("loadingEarlier")
                .is_some_and(|item| PhoneWorld::flag(world, item, "visible")),
            "the thread says earlier turns are loading"
        );
        Ok(())
    });
}

/// Back to the thread list from the thread screen.
fn to_thread_list(world: &mut World) -> Outcome {
    if world.find("homeScreen").is_none() {
        world.back()?;
    }
    thread_list(world).map(drop)
}

/// The MC answers the thread it held back, and the thread follows it.
fn release(world: &mut World) -> Outcome {
    world.mc.part::<FakeStreams>().slow = false;
    answer_waiting(world)?;
    wait_live(world)
}
