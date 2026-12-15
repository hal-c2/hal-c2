//! The phone's thread for Codex's service tier scenarios
//! (features/providers/codex.feature): opened on the phone's own screens,
//! on the model the shared steps (steps/codex_service_tier.rs) give Codex.
//! Its options sit in the toolbar, so the tiers are the chip's menu.

use serde_json::{Value, json};

use crate::harness::{Outcome, Q, Steps, show};
use crate::phone::pairing::pair_with_environment;
use crate::phone::thread::{have_thread, open_thread};
use crate::phone::{Phone, PhoneWorld};
use crate::steps::codex_service_tier::{configured_fast, listing};
use crate::steps::settings::publish_providers;
use crate::world::World;

fn on_codex(world: &mut World, providers: Vec<Value>, slug: &str) -> Outcome {
    pair_with_environment(world, true)?;
    publish_providers(&mut world.mc, providers);
    let id = have_thread(world, "Bug fix");
    world.part::<Phone>().thread = id.clone();
    open_thread(world, "Bug fix")?;
    let mut row = world.mc.threads.get(&id).cloned().unwrap_or(json!({}));
    if let Some(map) = row.as_object_mut() {
        map.insert(
            "modelSelection".into(),
            json!({"instanceId": "codex", "model": slug}),
        );
    }
    world.mc.threads.insert(id.clone(), row.clone());
    world.mc.send_row(&id, &row);
    world.sync()?;
    let slug = slug.to_owned();
    world.wait_until(
        |w| {
            let composer = w.state("composer");
            composer["selectedModel"] == json!(slug)
                && composer["options"]
                    .as_array()
                    .is_some_and(|o| !o.is_empty())
        },
        |w| {
            format!(
                "the composer on {slug}; it shows {}",
                show(&w.state("composer"))
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        &format!("the selected Codex model lists the {Q} service tier"),
        |world, c, _| on_codex(world, listing(&c[0]), "gpt-5.5"),
    );
    steps.surface_step(
        "Codex's global config sets the service tier to fast",
        |world, _, _| on_codex(world, configured_fast(), "gpt-5.5"),
    );
}
