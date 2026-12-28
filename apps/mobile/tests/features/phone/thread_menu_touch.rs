//! A thread's actions by touch: a long press on its row (or the open
//! thread's menu button) and a touch in the bottom sheet, for the steps the
//! shared definitions dispatch to a controller. What a Then says is read from
//! the rows, sheets and toasts the phone shows, or from what the MC was sent.

use ljos::item::{KeyEvent, Modifiers, MouseButtons, PointerEvent, PointerId, PointerSource};
use ljos::prelude::ObjectId;
use serde_json::Value as Json;

use crate::harness::{Outcome, show, text};
use crate::phone::home::back_home;
use crate::phone::pairing::{pair_with_environment, thread_list};
use crate::phone::thread::{data_of, shown_thread};
use crate::phone::{PHONE, PhoneWorld};
use crate::world::World;
use crate::{expect, fail};

fn name_of(engine: &ljos::prelude::Engine, item: ObjectId) -> String {
    engine
        .to_js_string(&engine.read_by_name(item, "objectName"))
        .to_string()
}

pub(super) fn screen(world: &World) -> String {
    world.texts().join(" | ")
}

/// The first item on screen whose objectName starts with `prefix` and
/// whose `property` (a JSON object) `matches`.
fn find_named(
    world: &World,
    prefix: &str,
    property: &str,
    matches: impl Fn(&Json) -> bool,
) -> Option<ObjectId> {
    world.find_where(|engine, item| {
        name_of(engine, item).starts_with(prefix) && matches(&data_of(world, item, property))
    })
}

/// The app open and paired with the scenario's MC, as the user finds it. A
/// scenario with projects of its own gets no thread added to them.
pub(super) fn ready(world: &mut World) -> Outcome {
    if !world.is_open() {
        world.open()?;
        world.wait_until(
            |world| {
                ["homeScreen", "threadScreen", "threadSidebar", "pairingLink"]
                    .iter()
                    .any(|shown| world.find(shown).is_some())
            },
            |world| format!("the app to open: {}", screen(world)),
        )?;
    }
    if world.find("pairingLink").is_some() {
        if !world.mc.projects.is_empty() {
            world.phone().empty = true;
        }
        pair_with_environment(world, true)?;
    }
    world.sync()
}

/// The thread list, stepping back to it from a thread.
pub(super) fn to_list(world: &mut World) -> Outcome {
    ready(world)?;
    if world.find("homeScreen").is_none() && world.find("threadSidebar").is_none() {
        back_home(world)?;
    }
    thread_list(world).map(|_| ())
}

/// The row of the thread titled `title`, if the list shows it now.
pub(super) fn row_now(world: &World, title: &str) -> Option<ObjectId> {
    find_named(world, "threadRow:", "item", |row| row["title"] == title)
}

/// The row of the thread titled `title`, in the thread list, unfolding the
/// shelf that holds it.
pub(super) fn row(world: &mut World, title: &str) -> Outcome<ObjectId> {
    to_list(world)?;
    world.sync()?;
    if row_now(world, title).is_none() {
        for header in ["header:snoozed", "header:settled", "header:working"] {
            if world.find(header).is_some() {
                // Unfold it; put it back when the row is not in it.
                world.touch(header)?;
                world.sync()?;
                if row_now(world, title).is_some() {
                    break;
                }
                if world.find(header).is_some() {
                    world.touch(header)?;
                    world.sync()?;
                }
            }
        }
    }
    world.wait_until(
        |world| row_now(world, title).is_some(),
        |world| format!("{title} in the list; the screen says: {}", screen(world)),
    )?;
    row_now(world, title).map_or_else(|| fail!("no row for {title}"), Ok)
}

pub(super) fn sheet_up(world: &World) -> bool {
    world
        .find("mobileMenu")
        .is_some_and(|sheet| world.flag(sheet, "visible"))
}

/// The thread's menu: the open thread's from its bar, any other's from a
/// long press on its row.
pub(super) fn open_menu(world: &mut World, title: &str) -> Outcome {
    ready(world)?;
    world.sync()?;
    if world.find("threadScreen").is_some() && shown_thread(world) == title {
        world.touch("threadMenu")?;
    } else {
        let row = row(world, title)?;
        world.hold(row, sheet_up, "the thread's menu")?;
    }
    world.wait_until(sheet_up, |world| {
        format!("the thread's menu; the screen says: {}", screen(world))
    })?;
    world.let_popups_settle()
}

/// The sheet's row for the menu entry `id`, if the sheet shows it now.
pub(super) fn entry(world: &World, id: &str) -> Option<ObjectId> {
    world.find(&format!("mobileMenuItem:{id}"))
}

/// Where `item`'s middle is in the window.
pub(super) fn middle(world: &World, item: ObjectId) -> Outcome<(f64, f64)> {
    use ljos::prelude::Value;
    let engine = world.engine();
    let half = |name: &str| engine.read_by_name(item, name).to_number() / 2.0;
    match engine.invoke_by_name(
        item,
        "mapToItem",
        &[
            Value::Null,
            Value::from(half("width")),
            Value::from(half("height")),
        ],
    ) {
        Ok(Value::Point(point)) => Ok((point.x, point.y)),
        other => fail!("no point for {}: {other:?}", name_of(engine, item)),
    }
}

/// A finger dragged up by `by` from the middle of `item`, scrolling what
/// holds it.
pub(crate) fn drag_up(world: &mut World, item: ObjectId, by: f64) -> Outcome {
    let (x, y) = middle(world, item)?;
    let finger = |event: PointerEvent| {
        event
            .with_source(PointerSource::FINGER)
            .with_id(PointerId(1))
    };
    world.pointer(|now| finger(PointerEvent::press(x, y, now)))?;
    for step in 1..=8 {
        world.advance(16)?;
        let to = y - by * f64::from(step) / 8.0;
        world.pointer(|now| finger(PointerEvent::moved(x, to, MouseButtons::LEFT, now)))?;
    }
    // Held still before lifting, so the list does not fling past the row.
    world.advance(200)?;
    world.pointer(|now| finger(PointerEvent::release(x, y - by, now)))?;
    world.advance(500)?;
    Ok(())
}

/// The sheet's entry `id` where a finger reaches it, scrolling the sheet down
/// to it: the sheet makes only the rows near what it shows. Ask for several in
/// the menu's order.
pub(super) fn reveal(world: &mut World, id: &str) -> Outcome<ObjectId> {
    let in_reach = |world: &World| {
        entry(world, id)
            .filter(|item| middle(world, *item).is_ok_and(|(_, y)| y > 32.0 && y < PHONE.1 - 16.0))
    };
    for _ in 0..12 {
        if in_reach(world).is_some() {
            break;
        }
        let held = world.find_where(|engine, item| {
            name_of(engine, item).starts_with("mobileMenuItem:")
                && middle(world, item).is_ok_and(|(_, y)| y > PHONE.1 / 2.0 && y < PHONE.1 - 60.0)
        });
        let Some(held) = held else {
            break;
        };
        drag_up(world, held, 160.0)?;
    }
    let Some(item) = in_reach(world) else {
        fail!("the menu has no {id}; the screen says: {}", screen(world));
    };
    Ok(item)
}

/// The sheet shows the entry `id`, and it cannot be chosen.
pub(super) fn unavailable(world: &mut World, id: &str) -> Outcome {
    let item = reveal(world, id)?;
    expect!(
        !world.flag(item, "enabled"),
        "the menu offers {id}: {}",
        screen(world)
    );
    Ok(())
}

/// Touches the sheet's entry `id`, scrolling the sheet to it, and waits for
/// the sheet to go.
pub(super) fn pick(world: &mut World, id: &str) -> Outcome {
    let item = reveal(world, id)?;
    world.touch_item(item)?;
    world.wait_until(
        |world| !sheet_up(world),
        |world| format!("the menu to close; the screen says: {}", screen(world)),
    )?;
    world.sync()
}

/// Puts `typed` in place of what the field `object_name` holds.
pub(super) fn retype(world: &mut World, object_name: &str, typed: &str) -> Outcome {
    world.touch(object_name)?;
    world.key(&KeyEvent::press('A' as i32).with_modifiers(Modifiers::CONTROL))?;
    world.key(&KeyEvent::release('A' as i32).with_modifiers(Modifiers::CONTROL))?;
    world.type_text(typed)
}

/// The toast titled with `title` that the phone shows.
pub(super) fn toast(world: &mut World, title: &str) -> Outcome {
    world.wait_until(
        |world| world.texts().iter().any(|line| line.starts_with(title)),
        |world| format!("\"{title}\" on screen; it says: {}", screen(world)),
    )
}

/// Touches the shown toast's action labelled `label`.
pub(super) fn toast_action(world: &mut World, label: &str) -> Outcome {
    let button = |world: &World| {
        find_named(world, "notificationAction-", "modelData", |action| {
            action["label"] == label
        })
    };
    world.wait_until(
        |world| button(world).is_some(),
        |world| format!("{label} on a toast; the screen says: {}", screen(world)),
    )?;
    let Some(item) = button(world) else {
        fail!("no {label}");
    };
    world.touch_item(item)?;
    world.sync()
}

/// Waits for the MC to have been sent a command of `kind` that `matches`.
pub(super) fn sent(world: &mut World, kind: &str, matches: impl Fn(&Json) -> bool) -> Outcome {
    world.wait_until(
        |world| {
            world
                .mc
                .commands
                .iter()
                .any(|command| text(&command["type"]) == kind && matches(command))
        },
        |world| format!("{kind}; the MC has {}", world.describe_commands()),
    )
}

/// What the row of `title` in the list says for `key` of its item.
pub(super) fn row_says(world: &mut World, title: &str, key: &str) -> Outcome<String> {
    let item = row(world, title)?;
    let data = data_of(world, item, "item");
    expect!(data.is_object(), "the row holds {}", show(&data));
    Ok(text(&data[key]))
}

/// Touches the control `name`, which a finger must be able to: 44 high.
pub(super) fn finger(world: &mut World, name: &str) -> crate::harness::Outcome {
    let Some(item) = world.find(name) else {
        crate::fail!("no {name}: {}", screen(world));
    };
    world.let_popups_settle()?;
    let height = world.read(item, "height").to_number();
    crate::expect!(height >= 44.0, "{name} is {height} high");
    world.touch_item(item)
}
