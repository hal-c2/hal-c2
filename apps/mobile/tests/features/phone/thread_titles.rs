//! Renaming on the phone (features/threads/titles.feature): Rename in the
//! thread menu's sheet, the dialog it opens, the toasts that refuse one, and
//! how the sheet offers a new title.

use crate::harness::{Q, Steps};
use crate::phone::thread::shown_thread;
use crate::phone::thread_menu_touch::{
    entry, open_menu, pick, ready, retype, row, screen, sent, toast,
};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::thread_menu::route_thread;
use crate::world::World;
use crate::{expect, fail};

/// Renames `title` to `typed` as the user does: Rename in the thread's menu,
/// then the dialog's field and button.
fn rename(world: &mut World, title: &str, typed: &str) -> crate::harness::Outcome {
    open_menu(world, title)?;
    pick(world, "rename")?;
    world.wait_until(
        |world| world.find("renameThreadTitle").is_some(),
        |world| format!("the rename dialog: {}", screen(world)),
    )?;
    world.let_popups_settle()?;
    retype(world, "renameThreadTitle", typed)?;
    let Some(save) = world.find("renameThreadSave") else {
        fail!("no Rename button: {}", screen(world));
    };
    expect!(
        world.flag(save, "enabled"),
        "Rename cannot be touched: {}",
        screen(world)
    );
    world.touch_item(save)?;
    world.sync()
}

/// Waits until the thread is shown under `title`, on the open thread's bar
/// or on its row.
fn listed_as(world: &mut World, title: &str) -> crate::harness::Outcome {
    ready(world)?;
    if world.find("threadScreen").is_some() {
        return world.wait_until(
            |world| shown_thread(world) == title,
            |world| format!("{title} over the thread: {}", screen(world)),
        );
    }
    row(world, title).map(|_| ())
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        &format!("the user renames \"(Fix login)\" to {Q}"),
        |world, c, _| rename(world, &c[0], &c[1]),
    );
    steps.surface_step(
        "the user renames \"(Fix login)\" to an empty title",
        |world, c, _| {
            open_menu(world, &c[0])?;
            pick(world, "rename")?;
            world.wait_until(
                |world| world.find("renameThreadTitle").is_some(),
                |world| format!("the rename dialog: {}", screen(world)),
            )?;
            world.let_popups_settle()?;
            // Emptied: everything selected, then a space typed over it.
            retype(world, "renameThreadTitle", " ")?;
            world.touch("renameThreadSave")?;
            world.sync()
        },
    );
    steps.surface_step(
        "the thread is listed as \"(Fix OAuth login)\"",
        |world, c, _| {
            sent(world, "thread.metadata.update", |_| true)?;
            listed_as(world, &c[0])
        },
    );
    steps.surface_step("the title stays \"(Fix login)\"", |world, c, _| {
        world.sync()?;
        listed_as(world, &c[0])?;
        // Once the dialog, whose field holds the refused title, is gone.
        world.wait_until(
            |world| {
                world.find("renameThreadDialog").is_none()
                    && !screen(world).contains("Fix OAuth login")
            },
            |world| format!("only {}; the screen says: {}", c[0], screen(world)),
        )
    });
    steps.surface_step(
        "the user is told \"(Thread title cannot be empty|Failed to rename thread)\"",
        |world, c, _| toast(world, &c[0]),
    );

    // The sheet of the scenario's one thread. Elsewhere the step keeps its
    // shared meaning: the menu of the thread the window shows.
    steps.surface_step("the user opens the thread menu", |world, _, _| {
        let title = match world.part::<Scenario>().file.as_str() {
            "threads/titles.feature" => "Fix login",
            "threads/archive-delete.feature" => "Old spike",
            _ => {
                let key = route_thread(world);
                return crate::steps::thread_menu::open_menu(world, &key);
            }
        };
        open_menu(world, title)
    });
    steps.surface_step(
        "regenerating the title is unavailable( and shows it is in progress)?",
        |world, c, _| {
            // The entries it stands between are both drawn, so one that is
            // missing is not offered rather than out of sight.
            expect!(
                entry(world, "rename").is_some() && entry(world, "mark-unread").is_some(),
                "no thread menu: {}",
                screen(world)
            );
            let offered = entry(world, "regenerate-title");
            if c.first().is_none_or(|said| said.is_empty()) {
                expect!(
                    offered.is_none_or(|item| !world.flag(item, "enabled")),
                    "a new title is offered: {}",
                    screen(world)
                );
                return Ok(());
            }
            let Some(item) = offered else {
                fail!("no sign of the new title: {}", screen(world));
            };
            expect!(
                !world.flag(item, "enabled") && screen(world).contains("Regenerating…"),
                "the menu says: {}",
                screen(world)
            );
            Ok(())
        },
    );
}
