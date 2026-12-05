//! The agent's requests on the phone that the desktop has not taken up yet
//! (`@backlog-desktop` in timeline/approvals-and-questions.feature),
//! mobile-qt's ApprovalSteps: news that arrives out of order, a question
//! nothing could answer, and approvals an older version recorded.

use serde_json::{Value, json};

use crate::expect;
use crate::harness::{Outcome, Q, Steps, show, text};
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

fn shown_as(kind: &str) -> &'static str {
    match kind {
        "run a command" => "Command approval",
        "change files" => "File change approval",
        "read a file" => "File read approval",
        _ => "App access approval",
    }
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
    steps.step(
        "the agent asked a question that has no options and allows no custom answer",
        |world, _, _| {
            request(
                world,
                "user_input_request",
                "pending",
                json!({"questions": [{"id": "database", "header": "Database",
                    "question": "Which database?", "options": [], "multiSelect": false,
                    "allowCustomAnswer": false}]}),
            )
        },
    );
    steps.step("the user is not asked it", |world, _, _| {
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
    steps.step(
        &format!("a thread recorded an approval of the native type {Q}"),
        |world, c, _| {
            request(
                world,
                "approval_request",
                "pending",
                json!({"requestType": c[0], "prompt": "npm test"}),
            )
        },
    );
    steps.step(
        "the approval is shown as a request to (run a command|change files|read a file|answer an MCP request)",
        |world, c, _| {
            let wanted = shown_as(&c[0]);
            let title = listed(world, "approvals")
                .first()
                .map(|a| text(&a["title"]))
                .unwrap_or_default();
            expect!(title == wanted, "the approval is titled \"{title}\"");
            world.wait_until(
                |w| w.texts().iter().any(|t| t == wanted),
                |w| format!("\"{wanted}\" on the approval card; the screen says: {:?}", w.texts()),
            )
        },
    );
}
