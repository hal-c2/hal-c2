//! A thread started in a new worktree from the phone
//! (source-control/worktrees-and-setup-scripts.feature), mobile-qt's
//! WorktreeSteps: the launch it asks the MC for.

use serde_json::json;

use ljos::item::{KeyEvent, key};
use ljos::prelude::Value as Js;

use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::composer::type_message;
use crate::phone::terminal::press;
use crate::steps::launch::{describe, last_launch, strategy};
use crate::world::World;
use crate::{expect, fail};

fn workspace(world: &World) -> serde_json::Value {
    world.state("workspace")
}

/// Whether the popup of the picker named `name` is up.
pub(crate) fn popup_up(world: &World, name: &str) -> bool {
    world
        .find(name)
        .and_then(|picker| match world.read(picker, "popup") {
            Js::Object(popup) => Some(world.flag(popup, "opened")),
            _ => None,
        })
        .unwrap_or(false)
}

fn key_press(world: &mut World, code: i32) -> Outcome {
    let event = KeyEvent::press(code);
    press(
        world,
        if code == key::RETURN {
            event.with_text("\r")
        } else {
            event
        },
    )
}

/// The workspace choice's second entry, a new worktree, picked by touch
/// and the keys its list takes.
pub(crate) fn pick_new_worktree(world: &mut World) -> Outcome {
    world.wait_until(
        |w| w.find("envModePicker").is_some(),
        |w| {
            format!(
                "the workspace choice under the composer; the workspace is {}, the composer {}, the screen says: {}",
                show(&workspace(w)),
                show(&w.state("composer")),
                w.texts().join(" | ")
            )
        },
    )?;
    world.touch("envModePicker")?;
    world.wait_until(
        |w| popup_up(w, "envModePicker"),
        |w| {
            format!(
                "the workspace choice to open; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    let picker = world.item("envModePicker")?;
    for _ in 0..8 {
        let at = world.read(picker, "highlightedIndex").to_number() as i64;
        if at == 1 {
            break;
        }
        key_press(world, if at < 1 { key::DOWN } else { key::UP })?;
    }
    let at = world.read(picker, "highlightedIndex").to_number() as i64;
    expect!(at == 1, "the workspace choice offers no second entry");
    key_press(world, key::RETURN)?;
    world.wait_until(
        |w| workspace(w)["envMode"] == "worktree",
        |w| format!("a new worktree; the workspace is {}", show(&workspace(w))),
    )
}

/// The base `name`, typed in the branch picker and taken once the refs
/// answered.
pub(crate) fn pick_base(world: &mut World, name: &str) -> Outcome {
    world.touch("branchButton")?;
    world.wait_until(
        |w| w.find("branchPicker").is_some_and(|p| w.flag(p, "opened")),
        |w| {
            format!(
                "the branch picker to open; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    world.type_text(name)?;
    let wanted = name.to_owned();
    world.wait_until(
        |w| {
            let state = workspace(w);
            text(&state["branchQuery"]) == wanted && state["branchesLoading"] != true
        },
        |w| {
            format!(
                "the refs for the base; the workspace is {}",
                show(&workspace(w))
            )
        },
    )?;
    world.sync()?;
    key_press(world, key::RETURN)?;
    world.wait_until(
        |w| w.find("branchPicker").is_none_or(|p| !w.flag(p, "visible")),
        |_| "the branch picker to close".into(),
    )
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the user starts a thread in a new worktree of {Q}"),
        |world, c, _| {
            let project = world
                .mc
                .projects
                .iter()
                .find(|(id, p)| {
                    *id == &c[0]
                        || p["title"] == json!(c[0])
                        || p["workspaceRoot"]
                            .as_str()
                            .is_some_and(|r| r.ends_with(&format!("/{}", c[0])))
                })
                .map(|(id, _)| id.clone());
            let Some(project) = project else {
                let known: Vec<String> = world.mc.projects.values().map(show).collect();
                fail!("no project {}; the MC has {}", c[0], known.join("; "));
            };
            // A new thread of the project, its workspace and base picked
            // and its first message sent as the user does on the phone.
            world.open()?;
            world.open_draft(&project)?;
            world.wait_until(
                |w| w.state("route")["kind"] == "draft",
                |w| format!("a draft; the route is {}", show(&w.state("route"))),
            )?;
            pick_new_worktree(world)?;
            pick_base(world, "main")?;
            type_message(world, "Add caching")?;
            world.touch("primaryAction")?;
            world.sync()
        },
    );
    steps.step(
        "the thread starts in a worktree of its own",
        |world, _, _| {
            let launch = last_launch(world)?;
            expect!(
                strategy(&launch)["type"] == json!("worktree"),
                "the launch is {}",
                describe(&launch)
            );
            Ok(())
        },
    );
}
