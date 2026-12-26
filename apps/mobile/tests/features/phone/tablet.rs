//! Windows with room for the desktop's layout, and hardware keyboards
//! (features/mobile/tablet-and-hardware-keyboard.feature), mobile-qt's
//! TabletSteps: the window at a tablet's or a phone's size, resized and
//! rotated while the app runs, and the keys of a keyboard pressed as the
//! window receives them.

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::terminals::Terminals;
use ljos::item::{KeyEvent, MouseButtons, PointerEvent, TouchPhase, key};
use ljos::prelude::{ObjectId, Value};
use serde_json::{Value as Json, json};

use crate::harness::{Failure, Outcome, Q, Steps, show, text};
use crate::phone::pairing::pair_with_environment;
use crate::phone::terminal::{finger as touch, press as key_press};
use crate::phone::thread::{data_of, have_thread, open_thread, shown_thread, thread_row};
use crate::phone::{PHONE, PhoneWorld, set_size};
use crate::steps::add_project::{
    count, highlighted, id_at, is_open as palette_open, kind_at, prop,
};
use crate::steps::keybinding::press_key;
use crate::world::World;
use crate::{expect, fail};

/// A small tablet on its side: wide enough for the desktop's layout that
/// way, and not when it is turned upright.
const TABLET: (f64, f64) = (960.0, 600.0);

fn screen_texts(world: &World) -> String {
    world.texts().join(" | ")
}

/// What the scenario's pointer did: the window's size before it
/// narrowed, where a menu was asked for, the row the list had picked up
/// when a drag ended, and the palette's second entry when it was run.
#[derive(Default)]
struct Tablet {
    size: (f64, f64),
    asked: (f64, f64),
    picked_up: String,
    commands: usize,
    run_kind: String,
    run_id: String,
    ran: Option<Rc<RefCell<Vec<String>>>>,
}

fn tablet(world: &mut World) -> &mut Tablet {
    world.part::<Tablet>()
}

fn resize(world: &mut World, (width, height): (f64, f64)) -> Outcome {
    tablet(world).size = (width, height);
    set_size(world, width, height)
}

fn name_of(world: &World, item: ObjectId) -> String {
    world.text_of(item, "objectName")
}

/// Where `item`'s point (x, y) is in the window.
fn scene(world: &World, item: ObjectId, x: f64, y: f64) -> Outcome<(f64, f64)> {
    match world.engine().invoke_by_name(
        item,
        "mapToItem",
        &[Value::Null, Value::from(x), Value::from(y)],
    ) {
        Ok(Value::Point(point)) => Ok((point.x, point.y)),
        other => fail!("no point for {}: {other:?}", name_of(world, item)),
    }
}

fn number(world: &World, item: ObjectId, name: &str) -> f64 {
    world.read(item, name).to_number()
}

fn centre(world: &World, item: ObjectId) -> Outcome<(f64, f64)> {
    let (width, height) = (number(world, item, "width"), number(world, item, "height"));
    scene(world, item, width / 2.0, height / 2.0)
}

/// The shell's window (MobileShell), which decides the layout.
fn shell(world: &World) -> Option<ObjectId> {
    world.find_where(|engine, item| {
        matches!(engine.read_by_name(item, "fits"), Value::Bool(_))
            && matches!(engine.read_by_name(item, "roomy"), Value::Bool(_))
    })
}

fn shell_text(world: &World, name: &str) -> String {
    shell(world)
        .map(|item| world.text_of(item, name))
        .unwrap_or_default()
}

fn shell_flag(world: &World, name: &str) -> Option<bool> {
    shell(world).map(|item| world.flag(item, name))
}

/// `item` and every item it sits in are visible: a row in a page the
/// stack keeps beneath the thread is not on screen.
pub(crate) fn on_screen(engine: &ljos::prelude::Engine, item: ObjectId) -> bool {
    let mut current = Some(item);
    while let Some(at) = current {
        if matches!(engine.read_by_name(at, "visible"), Value::Bool(false)) {
            return false;
        }
        current = match engine.read_by_name(at, "parent") {
            Value::Object(parent) => Some(parent),
            _ => None,
        };
    }
    true
}

/// The rows of the thread list on screen, top to bottom, by title.
fn listed_threads(world: &World) -> Vec<String> {
    let rows = RefCell::new(Vec::new());
    world.find_where(|engine, item| {
        let name = engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .to_string();
        if name.starts_with("threadRow:") && on_screen(engine, item) {
            let y = scene(world, item, 0.0, 0.0)
                .map(|(_, y)| y)
                .unwrap_or(f64::MAX);
            let title = text(&data_of(world, item, "item")["title"]).to_owned();
            rows.borrow_mut().push((y, title));
        }
        false
    });
    let mut rows = rows.into_inner();
    rows.sort_by(|a, b| a.0.total_cmp(&b.0));
    rows.into_iter().map(|(_, title)| title).collect()
}

/// The thread list is on screen with the conversation of `title` to its
/// right.
fn side_by_side(world: &World, title: &str) -> bool {
    let (Some(list), Some(thread)) = (world.find("threadSidebar"), world.find("routeView")) else {
        return false;
    };
    if shown_thread(world) != title || !listed_threads(world).iter().any(|t| t == title) {
        return false;
    }
    let (Ok((list_right, _)), Ok((thread_left, _))) = (
        scene(world, list, number(world, list, "width"), 0.0),
        scene(world, thread, 0.0, 0.0),
    ) else {
        return false;
    };
    list_right <= thread_left && number(world, thread, "width") > 0.0
}

/// The conversation of `title` has the window to itself.
fn one_at_a_time(world: &World, title: &str) -> bool {
    world.find("threadScreen").is_some()
        && shown_thread(world) == title
        && listed_threads(world).is_empty()
}

/// The paired window at `size`, reading the thread `title`.
fn read_thread(world: &mut World, size: (f64, f64), title: &str) -> Outcome {
    resize(world, size)?;
    pair_with_environment(world, true)?;
    let id = have_thread(world, title);
    world.phone().thread = id;
    // A finger's tap, which leaves no pointer resting on the row.
    let row = thread_row(world, title)?;
    let (x, y) = centre(world, row)?;
    touch(world, TouchPhase::Begin, x, y)?;
    touch(world, TouchPhase::End, x, y)?;
    let wanted = title.to_owned();
    world.wait_until(
        move |w| shown_thread(w) == wanted,
        |w| format!("the thread {title}; the screen says: {}", screen_texts(w)),
    )
}

fn wait_side_by_side(world: &mut World, title: &str) -> Outcome {
    world.wait_until(
        |w| side_by_side(w, title),
        |w| {
            format!(
                "the list beside {title}; the screen says: {}",
                screen_texts(w)
            )
        },
    )
}

/// The button that draws the icon `name`.
fn icon_button(world: &mut World, name: &str) -> Outcome<ObjectId> {
    let find = |w: &World| {
        w.find_where(|engine, item| {
            engine.to_js_string(&engine.read_by_name(item, "iconName")) == name
                && matches!(engine.read_by_name(item, "visible"), Value::Bool(true))
        })
    };
    world.wait_until(
        |w| find(w).is_some(),
        |w| format!("a {name} button; the screen says: {}", screen_texts(w)),
    )?;
    find(world).ok_or_else(|| Failure(format!("no {name} button")))
}

/// The thread list's own list, which scrolls and arranges.
fn row_list(world: &mut World) -> Outcome<ObjectId> {
    let find = |w: &World| {
        w.find_where(|engine, item| {
            engine.to_js_string(&engine.read_by_name(item, "objectName")) == "list"
                && !matches!(engine.read_by_name(item, "dragKey"), Value::Undefined)
        })
    };
    world.wait_until(
        |w| find(w).is_some(),
        |w| format!("the thread list; the screen says: {}", screen_texts(w)),
    )?;
    find(world).ok_or_else(|| Failure("no thread list".into()))
}

fn menu(world: &World) -> Json {
    world.state("menu")
}

fn wait_popup(world: &mut World, name: &str, shown: bool) -> Outcome {
    world.wait_until(
        |w| w.find(name).is_some_and(|p| w.flag(p, "visible")) == shown,
        |w| {
            format!(
                "{name} to be {}; the screen says: {}",
                if shown { "shown" } else { "gone" },
                screen_texts(w)
            )
        },
    )
}

fn palette_field_focused(world: &World) -> bool {
    world
        .find("commandPaletteSearch")
        .is_some_and(|f| world.flag(f, "activeFocus"))
}

/// Waits for the command palette, its field taking the keys.
fn wait_palette(world: &mut World) -> Outcome {
    world.wait_until(palette_open, |w| {
        format!("the command palette; the screen says: {}", screen_texts(w))
    })?;
    world.wait_until(palette_field_focused, |_| {
        "the palette's field to have the keyboard".into()
    })
}

/// A finger dragged `dy` from `item`'s centre, a frame per step (or the
/// mouse's left button), with `look` run before it lifts.
fn drag(
    world: &mut World,
    item: ObjectId,
    dy: f64,
    finger: bool,
    look: impl FnOnce(&mut World),
) -> Outcome {
    let (x, y) = centre(world, item)?;
    let at = |world: &mut World, phase: TouchPhase, y: f64| -> Outcome<bool> {
        if finger {
            return touch(world, phase, x, y);
        }
        world.pointer(|now| match phase {
            TouchPhase::Begin => PointerEvent::press(x, y, now),
            TouchPhase::Move => PointerEvent::moved(x, y, MouseButtons::LEFT, now),
            _ => PointerEvent::release(x, y, now),
        })
    };
    at(world, TouchPhase::Begin, y)?;
    let steps = 8;
    for step in 1..=steps {
        let moved = dy * f64::from(step) / f64::from(steps);
        world.advance(16)?;
        at(world, TouchPhase::Move, y + moved)?;
    }
    look(world);
    at(world, TouchPhase::End, y + dy)?;
    Ok(())
}

/// The thread `title` shown (or, a terminal's id, that terminal), alone
/// in the phone layout or beside the list in the desktop one.
fn still_shown(world: &mut World, title: &str) -> Outcome {
    if title.starts_with("term-") {
        return crate::phone::terminal::wait_shown(world, title);
    }
    world.wait_until(
        |w| {
            let (Some(roomy), Some(fits)) = (shell_flag(w, "roomy"), shell_flag(w, "fits")) else {
                return false;
            };
            roomy == fits
                && if roomy {
                    side_by_side(w, title)
                } else {
                    one_at_a_time(w, title)
                }
        },
        |w| format!("{title} still shown; the screen says: {}", screen_texts(w)),
    )?;
    let route = world.state("route");
    let thread = world.phone().thread.clone();
    expect!(
        route["kind"] == "thread" && text(&route["threadKey"]).ends_with(&format!(":{thread}")),
        "the route is {}",
        show(&route)
    );
    Ok(())
}

fn composer_reads(world: &World) -> (String, String) {
    let field = world
        .find("input")
        .map(|i| world.text_of(i, "text"))
        .unwrap_or_default();
    (field, text(&world.state("composer")["text"]).to_owned())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "the app window is (\\d+) wide and (\\d+) tall",
        |world, c, _| {
            let size = (c[0].parse().unwrap_or(0.0), c[1].parse().unwrap_or(0.0));
            read_thread(world, size, "Tax line")
        },
    );

    steps.step(
        "the thread list and the thread are shown (side by side|one at a time)",
        |world, c, _| {
            let split = c[0] == "side by side";
            world.wait_until(
                |w| {
                    if split {
                        side_by_side(w, "Tax line")
                    } else {
                        one_at_a_time(w, "Tax line")
                    }
                },
                |w| {
                    let size = w.peek_part::<Tablet>().map(|t| t.size).unwrap_or_default();
                    format!(
                        "the list and the thread {} in a {}x{} window; the screen says: {}",
                        c[0],
                        size.0,
                        size.1,
                        screen_texts(w)
                    )
                },
            )
        },
    );

    steps.step("the thread list shows its full rows", |world, _, _| {
        let find = |w: &World| {
            w.find_where(|engine, item| {
                matches!(engine.read_by_name(item, "visible"), Value::Bool(true))
                    && !matches!(engine.read_by_name(item, "rail"), Value::Undefined)
                    && !matches!(engine.read_by_name(item, "density"), Value::Undefined)
            })
        };
        world.wait_until(
            |w| find(w).is_some(),
            |w| format!("the thread list; the screen says: {}", screen_texts(w)),
        )?;
        let sidebar = find(world).ok_or_else(|| Failure("no thread list".into()))?;
        let density = world.text_of(sidebar, "density");
        expect!(density == "full", "the thread list is drawn {density}");
        Ok(())
    });

    steps.step("the layout is split", |world, _, _| {
        read_thread(world, TABLET, "Tax line")?;
        wait_side_by_side(world, "Tax line")
    });

    // The list's own button hides it, and the header's brings it back.
    steps.step("the user maximizes the content", |world, _, _| {
        let button = icon_button(world, "panel-left-close")?;
        world.touch_item(button)
    });

    steps.step("the user shows the thread sidebar", |world, _, _| {
        let button = icon_button(world, "panel-left")?;
        world.touch_item(button)
    });

    steps.step("the thread sidebar is (hidden|shown)", |world, c, _| {
        let shown = c[0] == "shown";
        world.wait_until(
            |w| {
                if shown {
                    side_by_side(w, "Tax line")
                } else {
                    w.find("threadSidebar")
                        .is_none_or(|s| !on_screen(w.engine(), s))
                        && listed_threads(w).is_empty()
                }
            },
            |w| {
                format!(
                    "the thread sidebar to be {}; the screen says: {}",
                    c[0],
                    screen_texts(w)
                )
            },
        )?;
        // The thread keeps the window either way.
        expect!(
            shown_thread(world) == "Tax line",
            "the thread is no longer shown; the screen says: {}",
            screen_texts(world)
        );
        Ok(())
    });

    // The thread open, beside the list on a wide window; its own page on a
    // phone, from the list.
    steps.surface_step(&format!("the user is reading {Q}"), |world, c, _| {
        if world.state("connection")["phase"] != "connected" {
            pair_with_environment(world, true)?;
        } else {
            // Connected by the scenario's background: the app only opens.
            world.open()?;
        }
        let id = have_thread(world, &c[0]);
        if world.find("phoneLayout").is_some() && world.find("homeScreen").is_none() {
            world.back()?;
            world.item("homeScreen")?;
        }
        world.phone().thread = id;
        open_thread(world, &c[0])
    });

    // The one-side-column rule (navigation/layout.feature): the tablet's
    // desktop layout is DefaultLayout in MobileShell, so the window is the
    // app's own at the width, reading a thread, with the controllers the
    // rule lives in. 800 tall, as the desktop's built-in layout steps have.
    steps.surface_step(
        "the user's shell is the built-in layout in a (\\d+) pixel window",
        |world, c, _| {
            let width: f64 = c[0].parse().unwrap_or(1280.0);
            resize(world, (width, 800.0))?;
            if world.state("connection")["phase"] != "connected" {
                pair_with_environment(world, true)?;
            } else {
                world.open()?;
            }
            let id = have_thread(world, "Fix login");
            world.phone().thread = id;
            open_thread(world, "Fix login")?;
            wait_side_by_side(world, "Fix login")
        },
    );

    steps.surface_step("the window is resized to (\\d+) pixels", |world, c, _| {
        let width: f64 = c[0].parse().unwrap_or(1280.0);
        resize(world, (width, 800.0))
    });

    steps.step(
        &format!("the user is reading {Q} side by side with the list"),
        |world, c, _| {
            read_thread(world, TABLET, &c[0])?;
            wait_side_by_side(world, &c[0])
        },
    );

    steps.step(
        "the user rotates the tablet to a narrow window",
        |world, _, _| resize(world, (TABLET.1, TABLET.0)),
    );

    // Shared with mobile/spaces.feature's unfolded phone: the window's
    // last chosen size, else a phone's.
    steps.step("the window narrows to a phone's width", |world, _, _| {
        let wide = world.phone().size.unwrap_or(PHONE);
        resize(world, (400.0, wide.1))?;
        tablet(world).asked = wide;
        Ok(())
    });

    steps.step("the window widens again", |world, _, _| {
        let wide = tablet(world).asked;
        resize(world, wide)
    });

    steps.surface_step(&format!("{Q} is still shown"), |world, c, _| {
        still_shown(world, &c[0])
    });

    steps.step(
        &format!("{Q} is shown side by side with the list"),
        |world, c, _| wait_side_by_side(world, &c[0]),
    );

    steps.surface_step(&format!("{Q} is shown"), |world, c, _| {
        // What an earlier step showed, as on the desktop.
        if let Some(shown) = world.on_settings_page.get("isShown").cloned() {
            return shown(world, c);
        }
        if c[0].starts_with("term-") {
            return crate::phone::terminal::wait_shown(world, &c[0]);
        }
        if let Some(asks) = crate::phone::question::card_asks(world, &c[0]) {
            return asks;
        }
        let title = c[0].clone();
        world.wait_until(
            |w| shown_thread(w) == title,
            |w| {
                format!(
                    "{title}; the screen shows {} and says: {}",
                    shown_thread(w),
                    screen_texts(w)
                )
            },
        )
    });

    // Choosing a row of the split layout's list: the thread beside the
    // list swaps, and Back does not walk a stack of threads.
    steps.step(
        &format!("the user chooses {Q} in the thread list"),
        |world, c, _| {
            have_thread(world, &c[0]);
            let row = thread_row(world, &c[0])?;
            world.touch_item(row)?;
            world.sync()
        },
    );

    steps.step(
        "the user chooses to start a new task from the thread's header",
        |world, _, _| {
            world.touch("newThread")?;
            world.sync()
        },
    );

    // The split layout's right side, opened from the list's own button.
    steps.step("a new task is open", |world, _, _| {
        world.touch("newThread")?;
        world.wait_until(
            |w| w.state("route")["kind"] == "draft",
            |w| {
                format!(
                    "a new task to open; the route is {}",
                    show(&w.state("route"))
                )
            },
        )
    });

    steps.step(
        "the thread list is (shown|hidden) beside Settings",
        |world, c, _| {
            let shown = c[0] == "shown";
            world.wait_until(
                |w| {
                    w.state("route")["kind"] == "settings"
                        && if shown {
                            listed_threads(w).iter().any(|t| t == "Tax line")
                        } else {
                            w.find("threadSidebar")
                                .is_none_or(|s| !on_screen(w.engine(), s))
                                && listed_threads(w).is_empty()
                        }
                },
                |w| {
                    format!(
                        "the thread list to be {} beside Settings; the screen says: {}",
                        c[0],
                        screen_texts(w)
                    )
                },
            )
        },
    );

    steps.step("Settings is open", |world, _, _| {
        world.dispatch("settings.open", json!({}))?;
        world.wait_until(
            |w| w.state("route")["kind"] == "settings",
            |w| format!("Settings to open; the route is {}", show(&w.state("route"))),
        )
    });

    steps.step(
        &format!("{Q} takes the place of {Q} beside the list without sliding in"),
        |world, c, _| {
            let (shown, replaced) = (c[0].clone(), c[1].clone());
            world.wait_until(
                |w| {
                    shell_text(w, "layout") == "desktop"
                        && side_by_side(w, &shown)
                        && shown_thread(w) == shown
                        && shown_thread(w) != replaced
                },
                |w| {
                    format!(
                        "{shown} to replace {replaced} beside the list (layout {}); shows {} and says: {}",
                        shell_text(w, "layout"),
                        shown_thread(w),
                        screen_texts(w)
                    )
                },
            )
        },
    );

    steps.step(
        &format!("the user does not return to {Q}"),
        |world, c, _| {
            let title = c[0].clone();
            world.wait_until(
                |w| shown_thread(w) != title,
                |w| {
                    format!(
                        "back not to return to {title}; the screen shows {} and says: {}",
                        shown_thread(w),
                        screen_texts(w)
                    )
                },
            )
        },
    );

    steps.step("the new task opens", |world, _, _| {
        world.wait_until(
            |w| w.state("route")["kind"] == "draft",
            |w| format!("a new task; the route is {}", show(&w.state("route"))),
        )
    });

    steps.step(
        &format!("going back does not stay on {Q}"),
        |world, c, _| {
            world.back()?;
            let title = c[0].clone();
            world.wait_until(
                |w| shown_thread(w) != title,
                |w| {
                    format!(
                        "back to leave {title}; the screen shows {} and says: {}",
                        shown_thread(w),
                        screen_texts(w)
                    )
                },
            )
        },
    );

    // Enough threads that the list does not fit the tablet's height.
    steps.step(
        "the thread list is longer than the window",
        |world, _, _| {
            for index in 1..=24 {
                have_thread(world, &format!("Chore {index}"));
            }
            let list = row_list(world)?;
            world.wait_until(
                |w| number(w, list, "contentHeight") > number(w, list, "height") + 200.0,
                |w| {
                    format!(
                        "a list taller than its {} pixels; it is {}",
                        number(w, list, "height"),
                        number(w, list, "contentHeight")
                    )
                },
            )
        },
    );

    steps.step(
        "the user drags (a finger|the mouse) up the thread list",
        |world, c, _| {
            let list = row_list(world)?;
            world.sync()?;
            let commands = world.mc.commands.len();
            tablet(world).commands = commands;
            let row = thread_row(world, "Chore 12")?;
            drag(world, row, -160.0, c[0] == "a finger", |w| {
                let picked = w.text_of(list, "dragKey");
                tablet(w).picked_up = picked;
            })
        },
    );

    steps.surface_step("the list scrolls", |world, _, _| {
        let list = row_list(world)?;
        world.wait_until(
            |w| number(w, list, "contentY") > 0.0,
            |_| "the list to scroll; it is still at its top".into(),
        )?;
        let picked = tablet(world).picked_up.clone();
        expect!(picked.is_empty(), "the drag picked up {picked} to arrange");
        world.sync()?;
        expect!(
            world.mc.commands.len() == tablet(world).commands,
            "the drag changed something on the environment"
        );
        Ok(())
    });

    steps.step("the thread is picked up to be arranged", |world, _, _| {
        let id = have_thread(world, "Chore 12");
        let picked = tablet(world).picked_up.clone();
        expect!(
            picked.ends_with(&format!(":{id}")),
            "the list picked up {picked:?}"
        );
        let list = row_list(world)?;
        expect!(
            number(world, list, "contentY") == 0.0,
            "the list scrolled instead"
        );
        Ok(())
    });

    steps.step(
        &format!("the user holds a finger on {Q} in the list"),
        |world, c, _| {
            let row = thread_row(world, &c[0])?;
            let (x, y) = centre(world, row)?;
            tablet(world).asked = (x, y);
            touch(world, TouchPhase::Begin, x, y)?;
            let mut waited = 0;
            while menu(world).is_null() && waited < 2000 {
                world.advance(50)?;
                waited += 50;
            }
            touch(world, TouchPhase::End, x, y)?;
            expect!(
                !menu(world).is_null(),
                "held for {waited} ms, still no menu for the thread"
            );
            Ok(())
        },
    );

    steps.step(
        &format!("the user right-clicks {Q} in the list"),
        |world, c, _| {
            let row = thread_row(world, &c[0])?;
            let (x, y) = centre(world, row)?;
            tablet(world).asked = (x, y);
            world.pointer(|now| PointerEvent::press(x, y, now).with_button(MouseButtons::RIGHT))?;
            world
                .pointer(|now| PointerEvent::release(x, y, now).with_button(MouseButtons::RIGHT))?;
            Ok(())
        },
    );

    steps.step(
        &format!("the user rests the mouse on {Q} in the list"),
        |world, c, _| {
            expect!(
                world
                    .find("settleAction")
                    .is_none_or(|a| !on_screen(world.engine(), a)),
                "the row's actions show before the pointer is on it"
            );
            let row = thread_row(world, &c[0])?;
            let (x, y) = centre(world, row)?;
            world.hover_at(x, y)
        },
    );

    steps.step("the thread's actions are offered on its row", |world, _, _| {
        let row = thread_row(world, "Tax line")?;
        // Both actions belong to the Tax line row, not to some other row.
        let shows = move |w: &World, name: &str| {
            w.find_under(row, |engine, item| {
                engine.to_js_string(&engine.read_by_name(item, "objectName")) == name
            })
            .is_some_and(|a| on_screen(w.engine(), a))
        };
        world.wait_until(
            |w| shows(w, "settleAction") && shows(w, "snoozeAction"),
            |w| {
                format!(
                    "the row to offer to settle and snooze; its thread is {} and it shows actions: {}",
                    show(&data_of(w, row, "item")),
                    w.flag(row, "showActions")
                )
            },
        )
    });

    // The desktop's popup, its corner at the finger or the pointer, and
    // not the phone layout's sheet.
    steps.step(
        "the thread's menu opens where it was asked for",
        |world, _, _| {
            wait_popup(world, "contextMenu", true)?;
            let menu = menu(world);
            let (x, y) = tablet(world).asked;
            let items = menu["items"].as_array().cloned().unwrap_or_default();
            expect!(
                !items.is_empty(),
                "the menu offers nothing: {}",
                show(&menu)
            );
            let (mx, my) = (
                menu["x"].as_f64().unwrap_or(-99.0),
                menu["y"].as_f64().unwrap_or(-99.0),
            );
            expect!(
                (mx - x).abs() <= 2.0 && (my - y).abs() <= 2.0,
                "the menu was asked for at {mx},{my}, not {x},{y}"
            );
            expect!(
                world.find("phoneLayout").is_none(),
                "the phone layout is showing"
            );
            let first = text(&items[0]["label"]).to_owned();
            // The menu's rows are in its popup's own list, not the window's tree.
            let popup = world.item("contextMenu")?;
            let Value::Object(rows) = world.read(popup, "contentItem") else {
                fail!("the menu has no rows");
            };
            // Its rows, as the list lays them out.
            let row_text = |w: &World, at: usize| -> Option<String> {
                let engine = w.engine();
                match engine.invoke_by_name(rows, "itemAtIndex", &[Value::from(at as f64)]) {
                    Ok(Value::Object(item)) if on_screen(engine, item) => Some(
                        engine
                            .to_js_string(&engine.read_by_name(item, "text"))
                            .to_string(),
                    ),
                    _ => None,
                }
            };
            let texts = move |w: &World| -> Vec<String> {
                let count = w.read(rows, "count").to_number() as usize;
                (0..count).filter_map(|at| row_text(w, at)).collect()
            };
            let wanted = first.clone();
            world.wait_until(
                |w| w.flag(popup, "opened") && texts(w).contains(&wanted),
                |w| {
                    format!(
                        "the menu's {first} on screen; the menu shows {:?}",
                        texts(w)
                    )
                },
            )?;
            // Where the popup is drawn, in the window: its corner at the
            // point asked for (the list's rows sit well inside the window,
            // so nothing pushes it back on screen).
            let Value::Object(drawn) = world.read(rows, "parent") else {
                fail!("the menu's rows are not in a popup");
            };
            let (px, py) = scene(world, drawn, 0.0, 0.0)?;
            expect!(
                (px - x).abs() <= 2.0 && (py - y).abs() <= 2.0,
                "the menu opened at {px},{py}, not at {x},{y}"
            );
            Ok(())
        },
    );

    // In the field on screen and in what the app keeps of it.
    steps.step(&format!("the composer still reads {Q}"), |world, c, _| {
        let wanted = c[0].clone();
        world.wait_until(
            |w| composer_reads(w) == (wanted.clone(), wanted.clone()),
            |w| {
                let (field, kept) = composer_reads(w);
                format!("the composer to read {wanted}; it reads {field} and the app keeps {kept}")
            },
        )
    });

    steps.step(
        "a hardware keyboard is attached to a (tablet|phone)",
        |world, c, _| {
            let size = if c[0] == "tablet" { TABLET } else { PHONE };
            resize(world, size)?;
            pair_with_environment(world, true)?;
            // The root settles its layout a moment after the window's size.
            let layout = if c[0] == "tablet" { "desktop" } else { "phone" };
            world.wait_until(
                |w| shell_text(w, "layout") == layout,
                |w| format!("the {layout} layout; it is {}", shell_text(w, "layout")),
            )
        },
    );

    // What main.rs does in a build without the terminal.
    steps.step("the app was built without the terminal", |world, _, _| {
        expect!(!world.is_open(), "the app is already open");
        let phone = world.phone();
        phone.no_terminal = true;
        phone.changed = true;
        Ok(())
    });

    steps.step("the thread has no terminal to open", |world, _, _| {
        world.item("workspace")?;
        expect!(
            world
                .find("terminalToggle")
                .is_none_or(|t| !on_screen(world.engine(), t)),
            "the header offers a terminal"
        );
        let available = world.with::<Terminals, _>(|t, _| t.available())?;
        expect!(!available, "the thread has a place for terminals");
        Ok(())
    });

    // What a project action's key and its header button both dispatch.
    steps.step("the user asks for a project action", |world, _, _| {
        world.dispatch("workspace.runScript", json!({"scriptId": "test"}))?;
        world.sync()
    });

    steps.step("the user presses the terminal's key", |world, _, _| {
        press_key(world, "mod+j")?;
        world.sync()
    });

    steps.step(
        "the thread's terminal opens on its own screen",
        |world, _, _| {
            world.wait_until(
                |w| w.find("terminalScreen").is_some(),
                |w| {
                    format!(
                        "the terminal's screen; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )
        },
    );

    steps.step("the terminal's key does nothing", |world, _, _| {
        press_key(world, "mod+j")?;
        world.sync()?;
        let open = world.with::<Terminals, _>(|t, _| t.is_open())?;
        expect!(!open, "the terminal drawer counts as open");
        expect!(
            world.find("terminalTab").is_none() && world.find("HalC2Terminal").is_none(),
            "a terminal is on screen, which says: {}",
            screen_texts(world)
        );
        if let Some(call) = world
            .mc
            .peek::<crate::steps::terminal::FakeTerminals>()
            .map(|t| t.calls.clone())
            .unwrap_or_default()
            .into_iter()
            .next()
        {
            fail!("the environment was asked for {}", show(&call));
        }
        for asked in &world.mc.subscriptions {
            expect!(
                !show(asked).contains("terminal"),
                "the environment was asked to follow {}",
                show(asked)
            );
        }
        Ok(())
    });

    steps.step(
        "the command palette lists no terminal command",
        |world, _, _| {
            press_key(world, "mod+k")?;
            wait_palette(world)?;
            world.type_text(">terminal")?;
            world.wait_until(
                |w| prop(w, "query").is_ok_and(|q| q == ">terminal"),
                |_| "the palette to take the query".into(),
            )?;
            for row in 0..count(world) {
                let id = id_at(world, row);
                expect!(!id.starts_with("terminal."), "the palette offers {id}");
            }
            Ok(())
        },
    );

    steps.step("the environment has no projects yet", |world, _, _| {
        expect!(!world.is_open(), "the app is already open");
        world.mc.projects.clear();
        world.mc.threads.clear();
        world.phone().empty = true;
        Ok(())
    });

    steps.step("the user pairs a (tablet|phone) with it", |world, c, _| {
        let size = if c[0] == "tablet" { TABLET } else { PHONE };
        resize(world, size)?;
        // A tablet's empty environment opens the wizard, not the thread list.
        pair_with_environment(world, c[0] != "tablet")?;
        world.sync()
    });

    // The desktop's first-run wizard, on its first step.
    steps.step("the user is walked through setting it up", |world, _, _| {
        let shows = |w: &World, s: &str| w.texts().iter().any(|t| t.contains(s));
        world.wait_until(
            |w| w.find("welcomeWizard").is_some() && shows(w, "Connect your computers"),
            |w| {
                format!(
                    "the wizard; onboarding is {} and the screen says: {}",
                    show(&w.state("onboarding")["gate"]),
                    screen_texts(w)
                )
            },
        )?;
        let label = world.mc.label.clone();
        expect!(
            shows(world, &label),
            "the wizard does not offer {label}; the screen says: {}",
            screen_texts(world)
        );
        Ok(())
    });

    steps.step(
        "the user is told projects are added on the environment's machine",
        |world, _, _| {
            world.wait_until(
                |w| w.find("noProjectsHint").is_some(),
                |w| format!("the hint; the screen says: {}", screen_texts(w)),
            )?;
            let hint = world.item("noProjectsHint")?;
            expect!(
                world
                    .text_of(hint, "text")
                    .contains("Add a project in HAL-C2 on the environment's machine"),
                "the screen says: {}",
                screen_texts(world)
            );
            expect!(
                world
                    .find("welcomeWizard")
                    .is_none_or(|w| !on_screen(world.engine(), w)),
                "the desktop's wizard covers the phone layout"
            );
            // The desktop sidebar's Add project button once drew over the hint.
            expect!(
                world
                    .find("emptyAddProject")
                    .is_none_or(|a| !world.flag(a, "visible")),
                "Add project is drawn over the hint"
            );
            Ok(())
        },
    );

    steps.surface_step("the user presses Cmd-([A-Za-z0-9])", |world, c, _| {
        press_key(world, &format!("mod+{}", c[0].to_lowercase()))?;
        world.sync()
    });

    steps.surface_step("the command palette opens", |world, _, _| {
        wait_palette(world)
    });

    // The palette is the search: a thread's title typed there finds it,
    // and Return opens it.
    steps.step("the user can search the thread list", |world, _, _| {
        wait_palette(world)?;
        world.type_text("Tax")?;
        world.wait_until(
            |w| {
                let at = highlighted(w);
                count(w) > 0 && at >= 0 && kind_at(w, at as usize) == "thread"
            },
            |w| {
                format!(
                    "the thread among the results; the screen says: {}",
                    screen_texts(w)
                )
            },
        )?;
        key_press(world, KeyEvent::press(key::RETURN).with_text("\r"))?;
        world.wait_until(
            |w| shown_thread(w) == "Tax line",
            |w| {
                format!(
                    "the thread found to open; the screen says: {}",
                    screen_texts(w)
                )
            },
        )
    });

    steps.surface_step("the command palette is open", |world, _, _| {
        pair_with_environment(world, true)?;
        press_key(world, "mod+k")?;
        wait_palette(world)
    });

    steps.step("the user presses Down and then Return", |world, _, _| {
        expect!(
            count(world) > 1 && highlighted(world) == 0,
            "the palette lists {} entries",
            count(world)
        );
        let (kind, id) = (kind_at(world, 1), id_at(world, 1));
        let ran = Rc::new(RefCell::new(Vec::new()));
        let noted = ran.clone();
        Commands::of(world.engine())
            .on_ran(move |_, command| noted.borrow_mut().push(command.to_owned()));
        let state = tablet(world);
        state.run_kind = kind;
        state.run_id = id;
        state.ran = Some(ran);
        // The keyboard's keys reach the palette's field, which has them.
        key_press(world, KeyEvent::press(key::DOWN))?;
        expect!(
            highlighted(world) == 1,
            "Down highlighted entry {}",
            highlighted(world)
        );
        key_press(world, KeyEvent::press(key::RETURN).with_text("\r"))?;
        world.sync()
    });

    steps.step("the second entry runs", |world, _, _| {
        let (kind, id) = (tablet(world).run_kind.clone(), tablet(world).run_id.clone());
        let ran = tablet(world).ran.clone().unwrap_or_default();
        match kind.as_str() {
            "action" => world.wait_until(
                |_| ran.borrow().iter().any(|c| c == &id),
                |_| format!("the command {id} to run; ran: {}", ran.borrow().join(", ")),
            ),
            "thread" => world.wait_until(
                |w| text(&w.state("route")["threadKey"]) == id,
                |_| format!("the thread {id} to open"),
            ),
            other => fail!("the second entry is a {other}, which this step cannot tell ran"),
        }
    });

    steps.step(
        "the user opens the palette again and presses Escape",
        |world, _, _| {
            // An entry with choices of its own left the palette up, on them:
            // its key puts it away first.
            if palette_open(world) {
                press_key(world, "mod+k")?;
                world.wait_until(|w| !palette_open(w), |_| "the palette to close".into())?;
            }
            press_key(world, "mod+k")?;
            wait_palette(world)?;
            press_key(world, "Escape")
        },
    );

    steps.surface_step("the command palette is closed", |world, _, _| {
        world.wait_until(
            |w| !palette_open(w),
            |w| format!("the palette to close; the screen says: {}", screen_texts(w)),
        )
    });

    steps.surface_step("only actions are listed", |world, _, _| {
        let field = world.item("commandPaletteSearch")?;
        let typed = world.text_of(field, "text");
        expect!(typed == ">", "the field reads {typed}");
        let kinds = |w: &World| {
            let mut found: Vec<String> = (0..count(w)).map(|row| kind_at(w, row)).collect();
            found.dedup();
            found
        };
        world.wait_until(
            |w| kinds(w) == vec!["action".to_owned()],
            |w| format!("only actions; the palette lists {}", kinds(w).join(", ")),
        )?;
        // And none of the threads it listed before the sign.
        let listed = world.find_where(|engine, item| {
            !matches!(engine.read_by_name(item, "runnable"), Value::Undefined)
                && engine.to_js_string(&engine.read_by_name(item, "title")) == "Tax line"
        });
        expect!(
            listed.is_none(),
            "a thread is still listed; the screen says: {}",
            screen_texts(world)
        );
        Ok(())
    });

    // Newest first is the list's order: each is made a minute older than
    // the one before.
    steps.surface_step(
        &format!("the sidebar lists {Q}, {Q} and {Q} in that order"),
        |world, c, _| {
            for (index, title) in c.iter().enumerate() {
                let id = format!("ordered-{}", index + 1);
                let at = format!("2026-09-24T10:0{}:00Z", 9 - index);
                let row = json!({"id": id, "title": title, "projectId": "shop", "createdAt": at, "updatedAt": at});
                world.mc.threads.insert(id.clone(), row.clone());
                world.mc.send_row(&id, &row);
            }
            let wanted: Vec<String> = c.to_vec();
            world.wait_until(
                |w| listed_threads(w).iter().take(wanted.len()).cloned().collect::<Vec<_>>() == wanted,
                |w| format!("{} first in the list; it has {}", wanted.join(", "), listed_threads(w).join(", ")),
            )
        },
    );
}
