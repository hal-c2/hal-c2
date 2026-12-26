//! Archiving and deleting on the phone (features/threads/archive-delete
//! .feature): the thread menu's sheet, the confirm dialog, the archive page
//! under Settings and the toasts that say why something did not happen. The
//! menu's own verbs are thread_pin.rs'.

use crate::harness::{Q, Steps};
use crate::phone::home::{back_home, open_archive};
use crate::phone::thread::{data_of, shown_thread};
use crate::phone::thread_menu_touch::{
    entry, finger, open_menu, pick, row, row_now, screen, sent, toast,
};
use crate::phone::PhoneWorld;
use crate::steps::archived_threads::HOLD;
use crate::world::World;
use crate::{expect, fail};

/// The archive page's row for the thread titled `title`.
fn archived_row(world: &World, title: &str) -> Option<ljos::prelude::ObjectId> {
    world.find_where(|engine, item| {
        engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .starts_with("thread_")
            && data_of(world, item, "modelData")["title"] == title
    })
}

/// Touches `button` on the archive page's row for `title`.
fn archive_act(world: &mut World, title: &str, button: &str) -> crate::harness::Outcome {
    world.wait_until(
        |world| archived_row(world, title).is_some(),
        |world| format!("{title} in the archive: {}", screen(world)),
    )?;
    let Some(row) = archived_row(world, title) else {
        fail!("no archived row for {title}");
    };
    let found = world.find_under(row, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "objectName")) == button
    });
    let Some(found) = found else {
        fail!("the row of {title} has no {button}: {}", screen(world));
    };
    let height = world.read(found, "height").to_number();
    expect!(height >= 44.0, "{button} is {height} high");
    world.touch_item(found)?;
    world.sync()
}

/// Touches the dialog's confirm button, once the dialog asks.
fn accept(world: &mut World) -> crate::harness::Outcome {
    world.wait_until(
        |world| world.find("confirmAccept").is_some(),
        |world| format!("a question to answer: {}", screen(world)),
    )?;
    finger(world, "confirmAccept")?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        &format!("the user restores {Q} from the archived threads"),
        |world, c, _| {
            open_archive(world)?;
            archive_act(world, &c[0], "unarchive")
        },
    );
    steps.surface_step(
        &format!("the user restores {Q} before the environment lists the archived threads again"),
        |world, c, _| {
            open_archive(world)?;
            world.wait_until(
                |world| archived_row(world, &c[0]).is_some(),
                |world| format!("{} in the archive: {}", c[0], screen(world)),
            )?;
            world.mc.hold(HOLD);
            archive_act(world, &c[0], "unarchive")
        },
    );
    steps.surface_step(
        &format!("{Q} is not listed in the archived threads"),
        |world, c, _| {
            sent(world, "thread.unarchive", |_| true)?;
            world.wait_until(
                |world| {
                    world.find("archivedThreads").is_some()
                        && archived_row(world, &c[0]).is_none()
                },
                |world| format!("{} off the archive: {}", c[0], screen(world)),
            )
        },
    );
    steps.surface_step(&format!("{Q} is back in the thread list"), |world, c, _| {
        sent(world, "thread.unarchive", |_| true)?;
        back_home(world)?;
        row(world, &c[0]).map(|_| ())
    });

    steps.surface_step("archiving is unavailable", |world, _, _| {
        // The sheet is up, with other things to do on it.
        expect!(
            entry(world, "rename").is_some(),
            "no thread menu: {}",
            screen(world)
        );
        let offered = entry(world, "archive").is_some_and(|item| world.flag(item, "enabled"));
        expect!(!offered, "archive is offered: {}", screen(world));
        Ok(())
    });
    steps.surface_step("the user tries to archive the thread", |world, _, _| {
        open_menu(world, "Old spike")?;
        pick(world, "archive")
    });
    steps.surface_step(
        "the MC refuses and leaves the thread available to receive the result",
        |world, _, _| {
            sent(world, "thread.archive", |_| true)?;
            toast(world, "Failed to archive thread")?;
            expect!(
                row_now(world, "Old spike").is_some()
                    || shown_thread(world) == "Old spike",
                "the thread is gone: {}",
                screen(world)
            );
            Ok(())
        },
    );

    steps.surface_step(
        "the user is warned that deleting clears the conversation history",
        |world, _, _| {
            world.wait_until(
                |world| {
                    world.find("confirmAccept").is_some()
                        && screen(world).contains("clears conversation history")
                },
                |world| format!("the warning: {}", screen(world)),
            )?;
            expect!(
                world.mc.commands.is_empty(),
                "the MC has {}",
                world.describe_commands()
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the user is asked whether to delete the worktree too",
        |world, _, _| {
            world.wait_until(
                |world| {
                    world.find("confirmAccept").is_some()
                        && screen(world).contains("Delete the worktree too?")
                        && screen(world).contains("old-spike")
                },
                |world| format!("the worktree question: {}", screen(world)),
            )?;
            expect!(
                world.mc.commands.is_empty(),
                "the MC has {}",
                world.describe_commands()
            );
            Ok(())
        },
    );
    steps.surface_step(
        &format!("the user deletes {Q} and its worktree"),
        |world, c, _| {
            open_menu(world, &c[0])?;
            pick(world, "delete")?;
            accept(world)?; // delete the thread
            accept(world) // and its worktree
        },
    );
    steps.surface_step("the user is told \"(Failed to delete worktree)\"", |world, c, _| {
        toast(world, &c[0])
    });
    steps.surface_step("\"(Newer work|Old spike)\" opens", |world, c, _| {
        world.wait_until(
            |world| shown_thread(world) == c[0],
            |world| format!("{} to open: {}", c[0], screen(world)),
        )
    });
    steps.surface_step("a draft thread opens in \"(shop)\"", |world, c, _| {
        world.wait_until(
            |world| {
                world.find("threadScreen").is_some()
                    && world.state("route")["kind"] == "draft"
                    && screen(world).contains(c[0].as_str())
            },
            |world| {
                format!(
                    "a draft in {}, the route is {}: {}",
                    c[0],
                    world.state("route"),
                    screen(world)
                )
            },
        )
    });
}
