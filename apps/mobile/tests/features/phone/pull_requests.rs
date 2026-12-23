//! The phone's Pull requests screen (source-control/pull-request-threads.
//! feature), mobile-qt's PullRequestSteps: the thread's linked reviews and
//! the stacks they are layers of; and a pull request's review, where a
//! tapped link in someone else's text shows its address before it opens.

use std::rc::Rc;

use ljos::item::{MouseButtons, PointerEvent, PointerId, PointerSource};
use ljos::prelude::{Engine, ObjectId, Value as Js};

use crate::expect;
use crate::harness::Outcome;
use crate::harness::{Q, Steps};
use crate::phone::PhoneWorld;
use crate::steps::pull_request::{
    FakePullRequests, commented, describe, look_at, open_review, sync_links, wait_for_row,
};
use crate::steps::stream::{THREAD, add_item, settle_run, start_run};
use crate::world::World;

/// Where `words` are drawn in a piece of prose on screen, in the window.
fn prose_point(world: &World, words: &str) -> Option<(f64, f64)> {
    let holds = |engine: &Engine, item: ObjectId| -> Option<usize> {
        if !matches!(engine.read_by_name(item, "objectName"),
                     Js::String(name) if name.as_str() == "markdownProse")
        {
            return None;
        }
        let length = engine.read_by_name(item, "length");
        let drawn = engine
            .invoke_by_name(item, "getText", &[Js::from(0.0), length])
            .ok()?;
        let drawn = engine.to_js_string(&drawn).to_string();
        let at = drawn.find(words)?;
        Some(drawn[..at].encode_utf16().count())
    };
    let item = world.find_where(|engine, item| holds(engine, item).is_some())?;
    let engine = world.engine();
    let at = holds(engine, item)?;
    let Ok(Js::Rect(place)) =
        engine.invoke_by_name(item, "positionToRectangle", &[Js::from(at as f64)])
    else {
        return None;
    };
    match engine.invoke_by_name(
        item,
        "mapToItem",
        &[
            Js::Null,
            Js::from(place.x + 4.0),
            Js::from(place.y + place.height / 2.0),
        ],
    ) {
        Ok(Js::Point(point)) => Some((point.x, point.y)),
        _ => None,
    }
}

/// The host of `address`, as the confirmation names it: no `user@`, and a
/// backslash ends it as a slash does.
fn host_of(address: &str) -> &str {
    let rest = address.split_once("://").map_or(address, |(_, rest)| rest);
    let authority = rest.split(['/', '\\', '?', '#']).next().unwrap_or(rest);
    authority.rsplit('@').next().unwrap_or(authority)
}

/// Whether `item` is drawn wholly inside the phone's window.
fn within_window(world: &World, item: ObjectId) -> bool {
    let engine = world.engine();
    let Some(window) = crate::phone::root(engine) else {
        return false;
    };
    let size = |of: ObjectId| {
        (
            engine.read_by_name(of, "width").to_number(),
            engine.read_by_name(of, "height").to_number(),
        )
    };
    let ((width, height), (right, bottom)) = (size(window), size(item));
    let corner = |x: f64, y: f64| match engine.invoke_by_name(
        item,
        "mapToItem",
        &[Js::Null, Js::from(x), Js::from(y)],
    ) {
        Ok(Js::Point(point)) => Some((point.x, point.y)),
        _ => None,
    };
    let inside = |at: Option<(f64, f64)>| {
        at.is_some_and(|(x, y)| x >= 0.0 && y >= 0.0 && x <= width && y <= height)
    };
    inside(corner(0.0, 0.0)) && inside(corner(right, bottom))
}

/// The confirmation shows `address` and its host.
fn confirmation_shows(world: &World, address: &str) -> bool {
    let text = |name: &str| world.find(name).map(|item| world.text_of(item, "text"));
    world
        .find("webLinkConfirm")
        .is_some_and(|dialog| world.flag(dialog, "visible"))
        && text("webLinkAddress").as_deref() == Some(address)
        && text("webLinkHost").as_deref() == Some(host_of(address))
}

/// A finger on the screen, as the phone's own touches are.
fn finger(event: PointerEvent) -> PointerEvent {
    event
        .with_source(PointerSource::FINGER)
        .with_id(PointerId(1))
}

/// Opens the pull request a step commented on at its conversation, and
/// tells where `words` are drawn in the comment.
fn reach_comment(world: &mut World, words: &str) -> Outcome<(f64, f64)> {
    let number = commented(world);
    open_review(world, number)?;
    world.open()?;
    // The comment is in the review's conversation.
    world.touch("reviewSection-conversation")?;
    world.wait_until(
        |w| prose_point(w, words).is_some(),
        |w| {
            format!(
                "the comment to show \"{words}\"; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    Ok(prose_point(world, words).unwrap_or_default())
}

pub fn panel_open(world: &World) -> bool {
    world
        .find("pullRequestsPanel")
        .is_some_and(|panel| world.flag(panel, "visible"))
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the user opens the git overview of {Q} on the phone"),
        |world, c, _| {
            // GitHub holds the link as the middle layer of a stack the MC has
            // synced; the thread is on its Pull requests screen already, so
            // back to the thread, then in again.
            look_at(world, &c[0])?;
            world.open()?;
            world.wait_until(panel_open, |w| {
                format!(
                    "the Pull requests screen; the screen says: {}",
                    w.texts().join(" | ")
                )
            })?;
            world.mc.part::<FakePullRequests>().stack = vec![41, 42, 43];
            sync_links(&mut world.mc, THREAD);
            world.sync()?;
            world.back()?;
            world.wait_until(
                |w| !panel_open(w) && w.find("composer").is_some(),
                |w| format!("the thread; the screen says: {}", w.texts().join(" | ")),
            )?;
            crate::phone::thread::open_panel(world, "pull-requests")?;
            world.wait_until(panel_open, |w| {
                format!(
                    "the Pull requests screen; the screen says: {}",
                    w.texts().join(" | ")
                )
            })
        },
    );
    // A finger has nothing to rest on a link: pointing at one is a tap.
    steps.step(
        &format!("the user points at {Q} in the comment"),
        |world, c, _| {
            let (x, y) = reach_comment(world, &c[0])?;
            world.pointer(|now| finger(PointerEvent::press(x, y, now)))?;
            world.pointer(|now| finger(PointerEvent::release(x, y, now)))?;
            world.on_settings_page.insert(
                "isShown".into(),
                Rc::new(|world: &mut World, c: &Vec<String>| -> Outcome {
                    let address = c[0].clone();
                    world.wait_until(
                        |w| confirmation_shows(w, &address),
                        |w| {
                            format!(
                                "the link's address and host to be shown before it opens; the screen says: {}",
                                w.texts().join(" | ")
                            )
                        },
                    )
                }),
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user taps {Q} under the address"),
        |world, c, _| {
            let name = match c[0].as_str() {
                "Open" => "webLinkOpen",
                "Copy" => "webLinkCopy",
                "Cancel" => "webLinkCancel",
                other => {
                    return Err(crate::harness::Failure(format!(
                        "no {other} under the address"
                    )));
                }
            };
            world.touch(name)?;
            world.wait_until(
                |w| {
                    !w.find("webLinkConfirm")
                        .is_some_and(|dialog| w.flag(dialog, "visible"))
                },
                |w| {
                    format!(
                        "the address to go; the screen says: {}",
                        w.texts().join(" | ")
                    )
                },
            )
        },
    );
    // A finger resting on a link: it shakes a little, as one does, and
    // stays until the link's menu shows.
    steps.step(
        &format!("the user holds a finger on {Q} in the comment"),
        |world, c, _| {
            let (x, y) = reach_comment(world, &c[0])?;
            world.pointer(|now| finger(PointerEvent::press(x, y, now)))?;
            world
                .pointer(|now| finger(PointerEvent::moved(x + 1.0, y, MouseButtons::LEFT, now)))?;
            let mut held = 0;
            while !world
                .find("webLinkMenu")
                .is_some_and(|menu| world.flag(menu, "visible"))
                && held < 3000
            {
                world.advance(100)?;
                held += 100;
            }
            expect!(
                world.find("webLinkMenu").is_some(),
                "the link's menu after holding for {held} ms; the screen says: {}",
                world.texts().join(" | ")
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} under the address is within the window"),
        |world, c, _| {
            let name = format!("webLink{}", c[0]);
            world.wait_until(
                |w| {
                    w.find(&name).is_some_and(|button| {
                        w.flag(button, "visible")
                            && w.flag(button, "enabled")
                            && within_window(w, button)
                    })
                },
                |w| {
                    let place = w.find(&name).map(|button| {
                        let engine = w.engine();
                        engine.invoke_by_name(
                            button,
                            "mapToItem",
                            &[Js::Null, Js::from(0.0), Js::from(0.0)],
                        )
                    });
                    let window = crate::phone::root(w.engine()).map(|window| {
                        (
                            w.engine().read_by_name(window, "width").to_number(),
                            w.engine().read_by_name(window, "height").to_number(),
                        )
                    });
                    format!("{name} inside the window {window:?}; it is at {place:?}")
                },
            )
        },
    );
    steps.step(
        &format!("{Q} under the address is disabled"),
        |world, c, _| {
            let name = format!("webLink{}", c[0]);
            world.wait_until(
                |w| {
                    w.find(&name).is_some_and(|button| {
                        w.flag(button, "visible") && !w.flag(button, "enabled")
                    })
                },
                |w| {
                    format!(
                        "{name} shown and disabled; the screen says: {}",
                        w.texts().join(" | ")
                    )
                },
            )
        },
    );
    steps.step(
        &format!("{Q} in the link's menu is (enabled|disabled)"),
        |world, c, _| {
            expect!(
                c[0] == "Open link",
                "only the menu's Open link is known, not {}",
                c[0]
            );
            let want = c[1] == "enabled";
            world.wait_until(
                |w| {
                    w.find("openWebLink").is_some_and(|item| {
                        w.flag(item, "visible") && w.flag(item, "enabled") == want
                    })
                },
                |w| {
                    format!(
                        "Open link {}; the screen says: {}",
                        c[1],
                        w.texts().join(" | ")
                    )
                },
            )
        },
    );
    steps.step(
        &format!("the host shown is {Q} and the address {Q}"),
        |world, c, _| {
            let (host, address) = (c[0].clone(), c[1].clone());
            let text = |w: &World, name: &str| w.find(name).map(|item| w.text_of(item, "text"));
            world.wait_until(
                |w| {
                    w.find("webLinkConfirm")
                        .is_some_and(|dialog| w.flag(dialog, "visible"))
                        && text(w, "webLinkHost").as_deref() == Some(host.as_str())
                        && text(w, "webLinkAddress").as_deref() == Some(address.as_str())
                },
                |w| {
                    format!(
                        "the host {host} above {address}; the host shown is {:?}, the address {:?}",
                        text(w, "webLinkHost"),
                        text(w, "webLinkAddress")
                    )
                },
            )
        },
    );
    // The desktop's hint shows after a pointer has rested on the link a while.
    // The thread's conversation on the phone is the thread itself: no tab
    // lists the pull request there, as the desktop's panel does.
    steps.surface_step(&format!("a message in {Q} mentions {Q}"), |world, c, _| {
        look_at(world, &c[0])?;
        world.mc.part::<FakePullRequests>().mentioned = c[1].clone();
        start_run(world, 30, "running")?;
        add_item(
            world,
            "assistant_message",
            serde_json::json!({"text": format!("I opened {} for the tax line.", c[1])}),
        )?;
        settle_run(world, "completed", 30)?;
        world.open()?;
        if panel_open(world) {
            world.back()?;
        }
        world.wait_until(
            |w| !panel_open(w) && w.find("composer").is_some(),
            |w| format!("the thread; the screen says: {}", w.texts().join(" | ")),
        )
    });
    // The same finger on the link a message mentions, in the conversation.
    steps.step("the user holds a finger on that link", |world, _, _| {
        let mentioned = world.mc.part::<FakePullRequests>().mentioned.clone();
        world.wait_until(
            |w| prose_point(w, &mentioned).is_some(),
            |w| {
                format!(
                    "the message to show its link; the screen says: {}",
                    w.texts().join(" | ")
                )
            },
        )?;
        let (x, y) = prose_point(world, &mentioned).unwrap_or_default();
        world.pointer(|now| finger(PointerEvent::press(x, y, now)))?;
        world.pointer(|now| finger(PointerEvent::moved(x + 1.0, y, MouseButtons::LEFT, now)))?;
        // Past the card's delay, short of the hold that opens the link's menu.
        world.advance(450)?;
        world.sync()
    });
    steps.step("no hover card is shown", |world, _, _| {
        world.advance(1000)?;
        world.sync()?;
        let card = world.find("pullRequestLinkCard");
        expect!(
            !card.is_some_and(|card| world.flag(card, "visible")),
            "the phone shows the pull request's card; the screen says: {}",
            world.texts().join(" | ")
        );
        Ok(())
    });
    steps.step("no hint to Ctrl-click the link is shown", |world, _, _| {
        world.advance(1000)?;
        world.sync()?;
        let hints = |w: &World| {
            let found = std::cell::RefCell::new(Vec::new());
            w.find_where(|engine, item| {
                let text = engine
                    .to_js_string(&engine.read_by_name(item, "text"))
                    .to_string();
                if text.contains("-click to open")
                    && matches!(engine.read_by_name(item, "visible"), Js::Bool(true))
                {
                    found.borrow_mut().push(text);
                }
                false
            });
            found.into_inner()
        };
        let shown = hints(world);
        expect!(shown.is_empty(), "the phone shows {shown:?}");
        Ok(())
    });
    steps.step(
        r"pull request (\d+) is listed with its stack",
        |world, c, _| {
            wait_for_row(world, c[0].parse().unwrap_or(0), true)?;
            world.wait_until(
                |w| w.texts().iter().any(|t| t.contains("Layer 2 of 3")),
                |w| format!("\"Layer 2 of 3\"; {}", describe(w)),
            )?;
            expect!(panel_open(world), "the Pull requests screen closed");
            Ok(())
        },
    );
}
