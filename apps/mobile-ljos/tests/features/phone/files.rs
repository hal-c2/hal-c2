//! The phone's files of a thread (files/file-viewer-and-editing.feature),
//! mobile-qt's FilesSteps: the viewer over the thread, left by Back.

use crate::expect;
use crate::harness::Steps;
use crate::phone::PhoneWorld;
use crate::world::World;

/// The thread the viewer was over, by its route key.
#[derive(Default)]
struct Over(serde_json::Value);

fn panel_shown(world: &World) -> bool {
    world
        .find("filesPanel")
        .is_some_and(|panel| world.flag(panel, "visible"))
}

pub fn register(steps: &mut Steps) {
    steps.step("the user steps back from the file", |world, _, _| {
        world.open()?;
        world.wait_until(panel_shown, |w| {
            format!(
                "the file over the thread; the screen says: {}",
                w.texts().join(" | ")
            )
        })?;
        let thread = world.state("route")["threadKey"].clone();
        world.part::<Over>().0 = thread;
        world.back()
    });
    steps.step(
        "the thread is on screen again, and its files can be opened again",
        |world, _, _| {
            let thread = world.part::<Over>().0.clone();
            world.wait_until(
                |w| {
                    !panel_shown(w)
                        && w.find("threadScreen").is_some_and(|s| w.flag(s, "visible"))
                        && !super::thread::shown_thread(w).is_empty()
                },
                |w| format!("the thread; the screen says: {}", w.texts().join(" | ")),
            )?;
            let now = world.state("route")["threadKey"].clone();
            expect!(
                !thread.is_null() && now == thread,
                "the route went from {thread} to {now}"
            );
            world.touch("openFiles")?;
            world.wait_until(panel_shown, |w| {
                format!(
                    "the thread's files; the screen says: {}",
                    w.texts().join(" | ")
                )
            })
        },
    );
}
