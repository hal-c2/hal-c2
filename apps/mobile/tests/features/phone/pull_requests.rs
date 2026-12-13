//! The phone's Pull requests screen (source-control/pull-request-threads.
//! feature), mobile-qt's PullRequestSteps: the thread's linked reviews and
//! the stacks they are layers of.

use crate::expect;
use crate::harness::{Q, Steps};
use crate::phone::PhoneWorld;
use crate::steps::pull_request::{FakePullRequests, describe, look_at, sync_links, wait_for_row};
use crate::steps::stream::THREAD;
use crate::world::World;

fn panel_open(world: &World) -> bool {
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
            world.touch("openPullRequests")?;
            world.wait_until(panel_open, |w| {
                format!(
                    "the Pull requests screen; the screen says: {}",
                    w.texts().join(" | ")
                )
            })
        },
    );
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
