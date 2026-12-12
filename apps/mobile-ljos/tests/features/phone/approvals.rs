//! The agent's requests on the phone, from timeline/approvals-and-questions.feature
//! (mobile-qt's ApprovalSteps): news that arrives out of order, and a
//! question nothing could answer.

use serde_json::{Value, json};

use crate::expect;
use crate::harness::{Outcome, Steps, show};
use crate::phone::PhoneWorld;
use crate::steps::stream::{self, FakeStreams};
use crate::world::World;

fn listed(world: &World, field: &str) -> Vec<Value> {
    world.state("turn")[field]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

/// Whether an item named `object_name` is on the phone's screen.
fn on_screen(world: &World, object_name: &str) -> bool {
    world
        .find(object_name)
        .is_some_and(|item| world.flag(item, "visible"))
}

/// A request item of `kind` waiting on the runtime-request `id`, `status`.
fn request(world: &mut World, kind: &str, status: &str, fields: Value) -> Outcome {
    let id = format!("request-{}", world.mc.part::<FakeStreams>().ordinal + 1);
    stream::set(
        world,
        "runtime-request",
        &id,
        json!({"id": id, "status": status, "responseCapability": {"type": "live"}}),
    )?;
    world.sync()?;
    let mut item = fields;
    item["requestId"] = json!(id);
    item["status"] = json!("waiting");
    stream::add_item(world, kind, item)?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "the client hears that an approval was resolved before it hears that it was asked",
        |world, _, _| {
            request(
                world,
                "approval_request",
                "resolved",
                json!({"requestKind": "command", "prompt": "npm test"}),
            )
        },
    );
    steps.step("the approval is not offered to the user", |world, _, _| {
        expect!(
            listed(world, "approvals").is_empty(),
            "the turn is {}",
            show(&world.state("turn"))
        );
        expect!(
            !on_screen(world, "approvalOption-accept"),
            "the approval is on screen; the screen says: {:?}",
            world.texts()
        );
        Ok(())
    });
    steps.surface_step("the user is not asked it", |world, _, _| {
        expect!(
            listed(world, "questions").is_empty(),
            "the turn is {}",
            show(&world.state("turn"))
        );
        expect!(
            !on_screen(world, "questionTitle")
                && !world.texts().iter().any(|t| t.contains("Which database?")),
            "the question is on screen; the screen says: {:?}",
            world.texts()
        );
        Ok(())
    });
}
