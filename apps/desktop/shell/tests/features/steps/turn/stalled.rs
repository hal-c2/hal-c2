//! A run stopped while it waits on the user and whose provider never says it
//! ended (timeline/approvals-and-questions.feature): the MC closes its
//! requests itself (apps/server-ex orchestration.ex, run.interrupt with
//! stopDelegated), and no client keeps offering an answer to them.

use ljos::prelude::Value as Js;
use serde_json::{Value, json};

use super::{approval, last_command, listed, question, requests_brick, turn, update_row};
use crate::expect;
use crate::harness::{Failure, Outcome, Steps, show, text};
use crate::steps::stream::{self, FakeStreams, describe, role, row_count, timeline_object};
use crate::world::World;

/// The run's open requests, as (request id, item id, item kind).
#[derive(Default)]
struct Stalled(Vec<(String, String, &'static str)>);

/// What each request card of the run says, as (item type, status label):
/// rows of their own and entries of a work group alike.
fn request_cards(world: &World) -> Vec<(String, String)> {
    let is_request = |kind: &Value| *kind == "approval_request" || *kind == "user_input_request";
    let mut cards = Vec::new();
    for row in 0..row_count(world).unwrap_or(0) {
        if is_request(&role(world, row, "kind")) {
            cards.push((
                text(&role(world, row, "kind")),
                text(&role(world, row, "statusLabel")),
            ));
        }
        for entry in role(world, row, "entries").as_array().into_iter().flatten() {
            if is_request(&entry["type"]) {
                cards.push((text(&entry["type"]), text(&entry["statusLabel"])));
            }
        }
    }
    cards
}

fn waiting_cards(world: &World) -> usize {
    request_cards(world)
        .iter()
        .filter(|(_, label)| label.starts_with("Waiting"))
        .count()
}

/// Opens every folded group, so each request's card is drawn.
fn open_groups(world: &mut World) -> Outcome {
    world.sync()?;
    for row in 0..row_count(world)? {
        if role(world, row, "hiddenCount").as_i64().unwrap_or(0) > 0
            && role(world, row, "expanded") != json!(true)
        {
            let timeline = timeline_object(world)?;
            let row_id = text(&role(world, row, "rowId"));
            world
                .engine()
                .invoke_by_name(timeline, "toggle", &[Js::from(row_id.as_str())])
                .map_err(|e| Failure(format!("toggle: {e:?}")))?;
        }
    }
    world.sync()
}

fn offered(world: &World) -> usize {
    listed(world, "approvals").len() + listed(world, "questions").len()
}

/// The answer controls the requests card draws.
fn answer_controls(world: &mut World) -> Outcome<Vec<String>> {
    let brick = requests_brick(world)?;
    let mut shown = Vec::new();
    for name in [
        "approvalOption-accept",
        "approvalOption-decline",
        "questionCard",
        "questionSubmit",
    ] {
        if brick.find_visible(world, name)?.is_some() {
            shown.push(name.to_owned());
        }
    }
    Ok(shown)
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "a stalled run is waiting for approval or an answer",
        |world, _, _| {
            let mut open = Vec::new();
            let id = approval(world, "command", "npm test", vec![], "live")?;
            open.push((id, last_item(world, "approval_request"), "approval_request"));
            let id = question(
                world,
                "Which database?",
                &["Postgres".to_owned(), "SQLite".to_owned()],
                false,
                "live",
            )?;
            open.push((
                id,
                last_item(world, "user_input_request"),
                "user_input_request",
            ));
            world.part::<Stalled>().0 = open;
            world.wait_for("the approval and the question", |w| offered(w) == 2)?;
            open_groups(world)?;
            world.wait_for_with(
                |w| offered(w) == 2 && waiting_cards(w) == 2,
                |w| {
                    format!(
                        "the approval and the question; the turn is {}, {}",
                        show(&turn(w)),
                        describe(w)
                    )
                },
            )?;
            let controls = answer_controls(world)?;
            expect!(
                controls.iter().any(|c| c == "approvalOption-accept"),
                "the requests card draws {controls:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the user stops it and the provider never reports completion",
        |world, _, _| {
            world.dispatch("composer.interrupt", json!({}))?;
            world.sync()?;
            let run = world.mc.part::<FakeStreams>().run.clone();
            let command = last_command(world, "run.interrupt")?;
            expect!(
                text(&command["runId"]) == run,
                "the MC was told {}",
                show(&command)
            );
            // The provider never says the run ended: the MC closes what it
            // left open and ends the run itself.
            let open = std::mem::take(&mut world.part::<Stalled>().0);
            for (request, item, kind) in &open {
                stream::set(
                    world,
                    "runtime-request",
                    request,
                    json!({"status": "cancelled"}),
                )?;
                let mut closed = json!({"status": "cancelled"});
                if *kind == "user_input_request" {
                    closed["questions"] = json!([]);
                }
                stream::set(world, "turn-item", item, closed)?;
            }
            world.part::<Stalled>().0 = open;
            stream::settle_run(world, "interrupted", 30)?;
            update_row(
                world,
                json!({"activeRunId": null, "pendingRuntimeRequest": null}),
            )
        },
    );
    steps.step(
        "the interrupted request no longer offers a response on any client",
        |world, _, _| {
            world.wait_for("no request to answer", |w| offered(w) == 0)?;
            open_groups(world)?;
            // No card in the timeline still waits on the user.
            world.wait_for_with(
                |w| offered(w) == 0 && waiting_cards(w) == 0,
                |w| {
                    format!(
                        "no request to answer; the turn is {}, the cards say {:?}",
                        show(&turn(w)),
                        request_cards(w)
                    )
                },
            )?;
            let controls = answer_controls(world)?;
            expect!(
                controls.is_empty(),
                "the requests card still draws {controls:?}"
            );
            Ok(())
        },
    );
}

/// The id of the newest item of `kind`, as stream.rs's add_item names it.
fn last_item(world: &mut World, kind: &str) -> String {
    format!("{kind}:{}", world.mc.part::<FakeStreams>().ordinal)
}
