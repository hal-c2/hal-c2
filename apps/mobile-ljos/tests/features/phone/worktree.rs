//! A thread started in a new worktree from the phone
//! (source-control/worktrees-and-setup-scripts.feature), mobile-qt's
//! WorktreeSteps: the launch it asks the MC for.

use serde_json::json;

use crate::harness::{Q, Steps, show};
use crate::steps::launch::{describe, last_launch, strategy};
use crate::steps::workspace::start_in_new_worktree;
use crate::{expect, fail};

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
            start_in_new_worktree(world, &project, "main")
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
