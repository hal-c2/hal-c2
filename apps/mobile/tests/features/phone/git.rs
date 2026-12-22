//! The header's git actions as the phone has them
//! (source-control/push-pull-and-default-branch.feature): the thread bar's
//! git pill over the desktop's GitController, against desktop's fake
//! checkout (steps/git.rs). What the phone adds to it: a checkout that
//! pushes to another remote than it tracks, which the fake's `gitAction`
//! runs as the MC does.
//!
//! The push-remote steps are the phone's (`surface_step`): the desktop
//! words them alike for its own fake.

use serde_json::json;

use crate::brick::Brick;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::steps::git::{FakeCheckout, send_status, upstream_reads};
use crate::world::World;
use crate::{expect, fail};

type Json = serde_json::Value;

/// The remote the checkout pushes to, when it is not the one it tracks.
#[derive(Default)]
struct PushRemote {
    name: String,
}

fn checkout(world: &mut World) -> &mut FakeCheckout {
    world.mc.part::<FakeCheckout>()
}

fn git(world: &World) -> Json {
    world.state("git")
}

fn toasts(world: &World) -> Vec<Json> {
    world.state("toasts")["items"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn toast_titled(world: &World, title: &str) -> bool {
    toasts(world).iter().any(|t| t["title"] == title)
}

fn dispatch(world: &mut World, action: &str, payload: Json) -> Outcome {
    world.dispatch(action, payload)?;
    world.sync()
}

fn await_idle(world: &mut World) -> Outcome {
    world.wait_for_with(
        |w| git(w)["busy"].as_bool() != Some(true),
        |w| format!("the git actions to finish; they are {}", show(&git(w))),
    )?;
    world.sync()
}

fn settle(world: &mut World) -> Outcome {
    send_status(&mut world.mc);
    world.sync()
}

/// The fake's `gitAction` pushes to [`PushRemote`] and leaves the branch
/// tracking the remote it tracked, as the MC does for a configured push
/// remote.
fn push_to(world: &mut World, remote: &str) {
    world.mc.part::<PushRemote>().name = remote.to_owned();
    let Some(run) = world.mc.shape_handler("gitAction") else {
        return;
    };
    world.mc.on_shape("gitAction", move |mc, id, shape| {
        let push = mc.part::<PushRemote>().name.clone();
        let tracked = std::mem::replace(&mut mc.part::<FakeCheckout>().remote_name, push);
        let ran = run(mc, id, shape);
        mc.part::<FakeCheckout>().remote_name = tracked;
        send_status(mc);
        ran
    });
}

/// `branch`, level with its upstream on "origin", on the thread's checkout.
fn level(world: &mut World, branch: &str) -> Outcome {
    {
        let git = checkout(world);
        git.branch = Some(branch.to_owned());
        git.upstream = true;
        git.has_remote = true;
        git.ahead.clear();
        git.behind = 0;
        git.changed.clear();
        git.pr = false;
        git.ahead_of_default = Some(1);
    }
    settle(world)
}

/// The thread bar shows the checkout's git pill: the way to the actions.
fn pill_shown(world: &mut World) -> Outcome {
    world.open()?;
    world.wait_until(
        |w| {
            w.find("gitActions")
                .is_some_and(|pill| w.flag(pill, "visible"))
        },
        |w| {
            format!(
                "the git actions on the thread's bar; they are {}, the screen says: {}",
                show(&git(w)),
                w.texts().join(" | ")
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    // The default-branch confirmation, from the thread bar's git pill.
    steps.surface_step(
        &format!("the user is asked to confirm before anything reaches {Q}"),
        |world, c, _| {
            pill_shown(world)?;
            let pending = git(world)["pendingDefaultBranch"].clone();
            let ran = world.mc.part::<FakeCheckout>().inputs.len();
            expect!(
                text(&pending["description"]).contains(&format!("\"{}\"", c[0])) && ran == 0,
                "the git actions are {}, and the MC ran {ran}",
                show(&git(world))
            );
            Ok(())
        },
    );

    // Upstream #35766, read in the pill's own menu, in the phone's window.
    steps.surface_step("the user checks sync status", |world, _, _| {
        pill_shown(world)?;
        let pill = Brick::over(PhoneWorld::item(world, "gitActions")?);
        let menu = pill.item(world, "menu")?;
        world.touch_item(menu)
    });
    steps.surface_step(
        &format!("the upstream is {Q} with its ahead and behind counts"),
        |world, c, _| {
            let shown = |w: &World| {
                PhoneWorld::find(w, "gitUpstream").filter(|row| w.flag(*row, "visible"))
            };
            world.wait_until(
                |w| shown(w).is_some(),
                |w| {
                    format!(
                        "the upstream in the git menu; the git actions are {}, the screen says: {}",
                        show(&git(w)),
                        w.texts().join(" | ")
                    )
                },
            )?;
            let Some(row) = shown(world) else {
                fail!("the git menu closed");
            };
            upstream_reads(world, Brick::over(row), row, &c[0])
        },
    );

    // A push address apart from the fetch one (Upstream #36695, #24047).
    steps.surface_step(
        "the branch is level with its upstream in the fetch repository but absent from the push repository",
        |world, _, _| {
            push_to(world, "fork");
            level(world, "feature/tax")
        },
    );
    steps.surface_step(
        &format!("{Q} tracks {Q} but Git is configured to push to {Q}"),
        |world, c, _| {
            let (branch, upstream, push) = (c[0].clone(), c[1].clone(), c[2].clone());
            let tracked = upstream
                .split_once('/')
                .map_or("origin", |(r, _)| r)
                .to_owned();
            checkout(world).remote_name = tracked;
            push_to(world, &push);
            level(world, &branch)?;
            checkout(world).ahead = vec!["Tidy the cart".into()];
            settle(world)
        },
    );
    steps.surface_step(
        &format!("{Q} matches its upstream but the configured push remote lacks the branch"),
        |world, c, _| {
            push_to(world, "fork");
            level(world, &c[0])
        },
    );
    steps.surface_step(&format!("the user pushes {Q}"), |world, c, _| {
        let on = checkout(world).branch.clone().unwrap_or_default();
        expect!(on == c[0], "the checkout is on {on}");
        pill_shown(world)?;
        dispatch(world, "git.menu", json!({"id": "push"}))?;
        await_idle(world)
    });
    steps.surface_step(
        "the user (?:creates a pull request|pushes and creates a pull request)",
        |world, _, _| {
            pill_shown(world)?;
            dispatch(world, "git.menu", json!({"id": "pr"}))?;
            await_idle(world)
        },
    );
    steps.surface_step(
        "the branch is published to the push repository before the pull request opens",
        |world, _, _| published_then_opened(world),
    );
    steps.surface_step(
        "the new pull request uses the newly published branch on the push remote as its head",
        |world, _, _| published_then_opened(world),
    );
    steps.surface_step(
        &format!("the commits go to {Q} and the branch still tracks {Q}"),
        |world, c, _| {
            let (pushed, tracked) = (c[0].clone(), c[1].clone());
            let title = format!("Pushed to {pushed}");
            world.wait_for_with(
                |w| toast_titled(w, &title),
                |w| format!("{title:?}; the toasts are {}", show(&json!(toasts(w)))),
            )?;
            let git = checkout(world);
            let held = git.remote.get(&pushed).cloned().unwrap_or_default();
            let tracks = format!(
                "{}/{}",
                git.remote_name,
                git.branch.clone().unwrap_or_default()
            );
            expect!(
                held.len() == 1 && !git.remote.contains_key(&tracked) && tracks == tracked,
                "{pushed} holds {}, and the branch tracks {tracks}",
                held.join(", ")
            );
            Ok(())
        },
    );
}

/// The push remote holds the branch, and the phone says the pull request
/// was created and offers to open it.
fn published_then_opened(world: &mut World) -> Outcome {
    world.wait_for_with(
        |w| toasts(w).iter().any(|t| t["title"] == "Created PR #42"),
        |w| {
            format!(
                "the pull request to be created; the toasts are {}",
                show(&json!(toasts(w)))
            )
        },
    )?;
    let push = world.mc.part::<PushRemote>().name.clone();
    let git = checkout(world);
    let published = format!("{push}/{}", git.branch.clone().unwrap_or_default());
    let tracked = format!(
        "{}/{}",
        git.remote_name,
        git.branch.clone().unwrap_or_default()
    );
    expect!(
        git.remote.contains_key(&published) && !git.remote.contains_key(&tracked),
        "the remotes hold {}",
        git.remote.keys().cloned().collect::<Vec<_>>().join(", ")
    );
    Ok(())
}
