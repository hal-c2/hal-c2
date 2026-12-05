//! Adding a project from the phone (files/adding-projects.feature),
//! mobile-qt's ProjectSteps: the phone has no folders of its own to pick,
//! so the user types the folder's path on the environment's machine in the
//! home screen's Add project dialog.

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::steps::project::local_path;
use crate::world::World;

fn dialog_open(world: &World) -> bool {
    world
        .find("addProjectDialog")
        .is_some_and(|dialog| world.flag(dialog, "opened") || world.flag(dialog, "visible"))
}

/// The user adds the folder `path` (as the environment's machine names it)
/// from home's Add project button.
fn add_folder(world: &mut World, path: &str) -> Outcome {
    world.open()?;
    world.wait_until(
        |w| {
            w.find("addProject")
                .is_some_and(|button| w.flag(button, "visible") && w.flag(button, "enabled"))
        },
        |w| {
            format!(
                "home's Add project; the route is {}, the screen says: {}",
                w.state("route"),
                w.texts().join(" | ")
            )
        },
    )?;
    world.touch("addProject")?;
    world.wait_until(dialog_open, |_| "the Add project dialog".into())?;
    world.type_text(path)?;
    world.touch("addProjectAdd")?;
    world.wait_until(
        |w| !dialog_open(w),
        |_| "the Add project dialog to close".into(),
    )?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    // The desktop's hands over what its folder picker picked.
    steps.surface_step(
        &format!("the user adds the local folder {Q}"),
        |world, c, _| {
            let path = local_path(world, &c[0]);
            add_folder(world, &path)
        },
    );
    steps.surface_step(
        &format!("the user adds the local folder of {Q} again"),
        |world, c, _| {
            let root =
                text(&world.mc.projects.get(&c[0]).cloned().unwrap_or_default()["workspaceRoot"]);
            add_folder(world, &root)
        },
    );
}
