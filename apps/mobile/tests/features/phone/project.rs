//! Adding a project from the phone (files/adding-projects.feature),
//! mobile-qt's ProjectSteps: the phone has no folders of its own to pick,
//! so the user types the folder's path on the environment's machine in the
//! home screen's Add project dialog.

use crate::expect;
use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::phone::composer::screen_texts;
use crate::phone::home::home_more;
use crate::phone::pairing::thread_list;
use crate::phone::tablet::on_screen;
use crate::steps::project::local_path;
use crate::world::World;

fn dialog_open(world: &World) -> bool {
    world
        .find("addProjectDialog")
        .is_some_and(|dialog| world.flag(dialog, "opened") || world.flag(dialog, "visible"))
}

/// The user adds the folder `path` (as the environment's machine names it)
/// from home's More, Add project.
fn add_folder(world: &mut World, path: &str) -> Outcome {
    world.open()?;
    home_more(world, "addProject")?;
    // Its field has the keyboard once the dialog is all the way in.
    world.wait_until(
        |w| {
            w.find("addProjectDialog")
                .is_some_and(|dialog| w.flag(dialog, "opened"))
        },
        |_| "the Add project dialog".into(),
    )?;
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

    // Home with nothing in it: the offer is the empty list's own button,
    // not the one behind the bar's More.
    steps.step("the user opens the app on a phone", |world, _, _| {
        world.open()?;
        thread_list(world).map(drop)
    });
    steps.surface_step("the user is offered to add a project", |world, _, _| {
        world.wait_until(
            |w| {
                w.find("noProjectsAdd")
                    .is_some_and(|offer| on_screen(w.engine(), offer))
            },
            |w| format!("the offer; the screen says: {}", screen_texts(w)),
        )?;
        let offer = world.item("noProjectsAdd")?;
        let words = world.text_of(offer, "text");
        expect!(words == "Add project", "home offers \"{words}\"");
        Ok(())
    });
    steps.step(
        "the user takes the offer to add a project",
        |world, _, _| world.touch("noProjectsAdd"),
    );
    steps.step(
        "the user is asked for the project's folder",
        |world, _, _| {
            world.wait_until(
                |w| {
                    dialog_open(w)
                        && w.find("addProjectPath")
                            .is_some_and(|path| on_screen(w.engine(), path))
                },
                |w| {
                    format!(
                        "the Add project dialog; the screen says: {}",
                        screen_texts(w)
                    )
                },
            )
        },
    );
}
