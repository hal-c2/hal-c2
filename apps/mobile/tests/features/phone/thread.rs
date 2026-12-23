//! A thread on the phone: its row in the thread list and the screen a
//! touch on it opens (mobile-qt's ThreadSteps and ComposerSteps' "the
//! user is in the thread"), on the MC the scenario paired with.

use ljos::prelude::{ObjectId, Value};
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, show};
use crate::phone::pairing::{pair_with_environment, thread_list};
use crate::phone::{PHONE, PhoneWorld, set_size};
use crate::steps::stream::FakeStreams;
use crate::world::World;
use crate::{expect, fail};

fn screen_texts(world: &World) -> String {
    world.texts().join(" | ")
}

/// The thread titled `title` on the scenario's MC, made in the shop
/// project if it has none; to a phone already connected it arrives as a
/// row, and the next snapshot has it either way. Its id.
pub fn have_thread(world: &mut World, title: &str) -> String {
    let known = world
        .mc
        .threads
        .iter()
        .find(|(_, row)| row["title"] == title)
        .map(|(id, _)| id.clone());
    if let Some(id) = known {
        return id;
    }
    // The first free `thread-<n>`: the scenario's first thread is
    // stream.rs's THREAD, as the desktop's turn steps name it.
    let id = (1..)
        .map(|n| format!("thread-{n}"))
        .find(|id| !world.mc.threads.contains_key(id))
        .unwrap_or_default();
    let row = json!({
        "id": id, "title": title, "projectId": "shop",
        "createdAt": "2026-09-23T09:00:00Z", "updatedAt": "2026-09-23T09:00:00Z",
    });
    world.mc.threads.insert(id.clone(), row.clone());
    world.mc.send_row(&id, &row);
    id
}

/// What a list row (`item`) or delegate (`modelData`) holds, as JSON.
pub fn data_of(world: &World, item: ObjectId, name: &str) -> Json {
    let engine = world.engine();
    hal_c2_shell::json::from_value(engine, &engine.read_by_name(item, name))
}

/// The row of the thread titled `title` in the thread list.
pub fn thread_row(world: &mut World, title: &str) -> Outcome<ObjectId> {
    let find = |world: &World| {
        world.find_where(|engine, item| {
            engine
                .to_js_string(&engine.read_by_name(item, "objectName"))
                .to_string()
                .starts_with("threadRow:")
                && data_of(world, item, "item")["title"] == title
        })
    };
    world.wait_until(
        |world| find(world).is_some(),
        |world| {
            format!(
                "{title} in the thread list; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    find(world).ok_or_else(|| crate::harness::Failure(format!("no row for {title}")))
}

/// The title of the thread the screen shows, or "".
pub fn shown_thread(world: &World) -> String {
    if let Some(screen) = world.find("threadScreen") {
        return world
            .find_under(screen, |engine, item| {
                engine.to_js_string(&engine.read_by_name(item, "objectName")) == "title"
            })
            .map(|title| world.text_of(title, "text"))
            .unwrap_or_default();
    }
    match (world.find("threadLabel"), world.find("desktopLayout")) {
        (Some(label), Some(_)) => world.text_of(label, "text"),
        _ => String::new(),
    }
}

/// The user touches the thread's row in the list, and the thread opens.
pub fn open_thread(world: &mut World, title: &str) -> Outcome {
    thread_list(world)?;
    let row = thread_row(world, title)?;
    world.touch_item(row)?;
    world.wait_until(
        |world| shown_thread(world) == title,
        |world| {
            format!(
                "the thread {title}; the screen says: {}",
                screen_texts(world)
            )
        },
    )
}

/// The composer's text field, once it takes text.
pub fn editor(world: &mut World) -> Outcome<ObjectId> {
    world.wait_until(
        |world| {
            world
                .find("input")
                .is_some_and(|input| world.flag(input, "enabled"))
        },
        |world| {
            format!(
                "the composer to take text; it is {}",
                show(&world.state("composer"))
            )
        },
    )?;
    world.item("input")
}

/// The user opens the thread's `panel` ("diff", "files" or
/// "pull-requests"): by its button on the bar, or from the thread's menu when
/// the bar has no room for it.
pub fn open_panel(world: &mut World, panel: &str) -> Outcome {
    let button = match panel {
        "diff" => "openDiff",
        "files" => "openFiles",
        _ => "openPullRequests",
    };
    let on_bar = world
        .find(button)
        .is_some_and(|button| world.flag(button, "visible"));
    if on_bar {
        return world.touch(button);
    }
    open_from_menu(world, panel)
}

fn open_from_menu(world: &mut World, panel: &str) -> Outcome {
    let item = format!("mobileMenuItem:panel-{panel}");
    world.touch("threadMenu")?;
    world.wait_until(
        |world| world.find(&item).is_some(),
        |world| {
            format!(
                "{panel} in the thread's menu; it is {}",
                show(&world.state("menu"))
            )
        },
    )?;
    world.touch(&item)
}

/// Where `item` starts and ends across the window.
fn across(world: &World, item: ObjectId) -> Outcome<(f64, f64)> {
    let engine = world.engine();
    let width = engine.read_by_name(item, "width").to_number();
    match engine.invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::from(0.0), Value::from(0.0)],
    ) {
        Ok(Value::Point(point)) => Ok((point.x, point.x + width)),
        other => fail!("no place for the item: {other:?}"),
    }
}

/// Paired, then in the thread titled `title`: the thread the scenario is
/// about.
pub fn be_in_thread(world: &mut World, title: &str) -> Outcome {
    if !world.is_open() || world.state("connection")["phase"] != "connected" {
        pair_with_environment(world, true)?;
    }
    let id = have_thread(world, title);
    world.phone().thread = id.clone();
    // The thread's stream is the one stream.rs's changes go to.
    let environment = world.mc.environment_id.clone();
    let fake = world.mc.part::<FakeStreams>();
    fake.thread = id;
    fake.environment = environment;
    open_thread(world, title)
}

/// The bar title's width, and the height of a line of it.
fn title_room(world: &World) -> Option<(f64, f64)> {
    let engine = world.engine();
    let title = world.find_under(world.find("threadScreen")?, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "objectName")) == "title"
    })?;
    Some((
        engine.read_by_name(title, "width").to_number(),
        engine.read_by_name(title, "implicitHeight").to_number(),
    ))
}

pub fn register(steps: &mut Steps) {
    // "X is shown" (the thread or terminal the phone shows) is tablet.rs's.
    steps.surface_step(&format!("{Q} has the thread {Q}"), |world, c, _| {
        expect!(
            c[0] == world.mc.label,
            "the phone is paired with {}",
            world.mc.label
        );
        have_thread(world, &c[1]);
        thread_row(world, &c[1]).map(|_| ())
    });

    // The app's scheme alone, as a launcher or another app may open it.
    steps.step(
        "the phone opens the app with a link that has no path",
        |world, _, _| {
            world.follow_link("hal-c2://")?;
            world.sync()
        },
    );

    steps.step(
        &format!("the environment has the thread {Q}"),
        |world, c, _| {
            have_thread(world, &c[0]);
            world.pump()
        },
    );

    steps.step(
        &format!("the user opens {Q} from the home screen"),
        |world, c, _| open_thread(world, &c[0]),
    );

    steps.step(&format!("the user is in the thread {Q}"), |world, c, _| {
        be_in_thread(world, &c[0])?;
        editor(world).map(|_| ())
    });

    steps.step(
        &format!("the user has opened the thread {Q} before"),
        |world, c, _| {
            be_in_thread(world, &c[0])?;
            world.back()?;
            world.wait_until(
                |world| world.find("homeScreen").is_some(),
                |world| format!("home; the screen says: {}", screen_texts(world)),
            )
        },
    );

    steps.step("going back returns to the home screen", |world, _, _| {
        world.item("threadScreen")?;
        world.back()?;
        world.wait_until(
            |world| world.find("homeScreen").is_some() && world.find("threadScreen").is_none(),
            |world| format!("the home screen; the screen says: {}", screen_texts(world)),
        )?;
        let route = world.state("route");
        expect!(route["kind"] == "home", "the route is {}", show(&route));
        Ok(())
    });
    // The narrowest phone Android calls normal.
    steps.step("the phone's screen is 360 points wide", |world, _, _| {
        set_size(world, 360.0, 640.0)
    });

    steps.step(
        "the thread's title can still be read on the bar",
        |world, _, _| {
            // Room for a few letters, whatever their size.
            world.wait_until(
                |world| title_room(world).is_some_and(|(width, line)| width >= 1.5 * line),
                |world| format!("room for the title; it has {:?}", title_room(world)),
            )
        },
    );

    steps.step(
        "every button on the thread's bar is within the screen",
        |world, _, _| {
            let width = world.phone().size.map_or(PHONE.0, |size| size.0);
            for name in [
                "back",
                "muteAlerts",
                "unmuteAlerts",
                "openFiles",
                "threadTerminal",
                "openDiff",
                "gitActions",
                "openPullRequests",
                "threadMenu",
            ] {
                let Some(button) = world.find(name) else {
                    continue;
                };
                if !world.flag(button, "visible") {
                    continue;
                }
                let (start, end) = across(world, button)?;
                expect!(
                    start >= 0.0 && end <= width,
                    "{name} runs from {start} to {end} on a screen {width} wide"
                );
            }
            world.item("threadMenu").map(|_| ())
        },
    );

    steps.step(
        "the user opens the pull requests from the thread's menu",
        |world, _, _| open_from_menu(world, "pull-requests"),
    );

    steps.step("the thread's pull requests are shown", |world, _, _| {
        world.wait_until(crate::phone::pull_requests::panel_open, |world| {
            format!(
                "the Pull requests screen; the screen says: {}",
                screen_texts(world)
            )
        })
    });

    // The MC settled it: the phone's list moves it under Settled, and the
    // phone did not settle it itself.
    steps.step(
        &format!("{Q} is shown as settled on the phone"),
        |world, c, _| {
            crate::steps::thread_list::wait_for_section(world, &c[0], "settled")?;
            let settles = world
                .mc
                .commands
                .iter()
                .filter(|command| command["type"] == "thread.settle")
                .count();
            expect!(settles == 0, "the phone settled {} itself", c[0]);
            Ok(())
        },
    );
}
