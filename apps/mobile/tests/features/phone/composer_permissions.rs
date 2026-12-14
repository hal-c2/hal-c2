//! Permissions in the phone's model control, toolbar and draft context strip
//! (features/composer/model-and-mode.feature). The composer itself is the
//! shared brick inside ThreadScreen (`optionsInModelControl: false`) at phone
//! dimensions; the shared `composer_permissions` steps drive it through
//! `surface::composer`. Here we open the thread on the phone's own screens and
//! handle the phone's system back.

use serde_json::json;

use crate::expect;
use crate::harness::{Steps, show};
use crate::phone::pairing::pair_with_environment;
use crate::phone::thread::{have_thread, open_thread};
use crate::phone::{Phone, PhoneWorld};
use crate::steps::composer_brick::composer_brick;
use crate::steps::composer_workspace::{click, part, popup_of};
use crate::steps::model::seed_codex_and_claude;
use crate::world::World;

fn composer(world: &World) -> serde_json::Value {
    world.state("composer")
}

pub fn register(steps: &mut Steps) {
    // Open the thread on the phone's own ThreadScreen (412x915,
    // `optionsInModelControl: false`) instead of a desktop-sized probe brick.
    steps.surface_step("a project with an open thread on Codex", |world, _, _| {
        pair_with_environment(world, true)?;
        seed_codex_and_claude(world);
        // `seed_shop` already placed `tax-line`; a second thread takes
        // `thread-1` (`stream::THREAD`), which the shared steps address.
        let id = have_thread(world, "Bug fix");
        world.part::<Phone>().thread = id.clone();
        open_thread(world, "Bug fix")?;
        let mut row = world.mc.threads.get(&id).cloned().unwrap_or(json!({}));
        if let Some(map) = row.as_object_mut() {
            map.insert(
                "modelSelection".into(),
                json!({"instanceId": "codex", "model": "gpt-5"}),
            );
            map.insert("runtimeMode".into(), json!("full-access"));
        }
        world.mc.threads.insert(id.clone(), row.clone());
        world.mc.send_row(&id, &row);
        world.sync()?;
        world.wait_until(
            |w| {
                composer(w)["selectedModel"] == json!("gpt-5")
                    && w.find("modelPicker").is_some_and(|p| w.flag(p, "enabled"))
            },
            |w| format!("the composer on gpt-5; it shows {}", show(&composer(w))),
        )
    });

    // The phone's back steps out of the permissions menu before the model
    // control.
    steps.step(
        "the user opens the permissions in the model control",
        |world, _, _| {
            let brick = composer_brick(world)?;
            let picker = part(world, "modelPicker")?;
            let picker_popup = popup_of(&brick, world, picker)?;
            click(world, picker)?;
            world.wait_for("the model control to open", move |w| {
                brick.flag(w, picker_popup, "opened")
            })?;
            let permissions = part(world, "modelPickerPermissions")?;
            let permissions_popup = popup_of(&brick, world, permissions)?;
            click(world, permissions)?;
            world.wait_for("the permissions menu to open", move |w| {
                brick.flag(w, permissions_popup, "opened")
            })
        },
    );
    steps.step("the user presses the system's back", |world, _, _| {
        world.back()?;
        world.sync()
    });
    steps.step(
        "the permissions menu closes and the model control stays open",
        |world, _, _| {
            let brick = composer_brick(world)?;
            let permissions = part(world, "modelPickerPermissions")?;
            let permissions_popup = popup_of(&brick, world, permissions)?;
            let picker = part(world, "modelPicker")?;
            let picker_popup = popup_of(&brick, world, picker)?;
            world.wait_for("the permissions menu to close", move |w| {
                !brick.flag(w, permissions_popup, "visible")
            })?;
            expect!(
                brick.flag(world, picker_popup, "visible"),
                "the model control closed too"
            );
            Ok(())
        },
    );
    steps.step("the model control closes", |world, _, _| {
        let brick = composer_brick(world)?;
        let picker = part(world, "modelPicker")?;
        let picker_popup = popup_of(&brick, world, picker)?;
        world.wait_for("the model control to close", move |w| {
            !brick.flag(w, picker_popup, "visible")
        })
    });
}
