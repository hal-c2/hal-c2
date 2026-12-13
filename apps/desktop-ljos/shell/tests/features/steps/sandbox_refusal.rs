//! A host the agent sandbox refused, in the turn it was refused in
//! (features/settings/agent-sandbox.feature, #1997): the notice offers Allow
//! until the MC marks it allowed, and Allow asks the thread's MC to allow
//! the host. The notice is the item HalC2.AgentSandbox.Refusals writes; the
//! rows are the timeline's and the Timeline brick's.

use ljos::prelude::Value as Js;
use serde_json::{Value, json};

use super::stream::{THREAD, add_item, describe, role, row_count, set, timeline_object};
use super::turn::start_working_turn;
use crate::brick::{self, Brick};
use crate::harness::{Failure, Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

/// The refusal notice's item id.
#[derive(Default)]
struct Refusal(String);

/// The refusal's entry, wherever the timeline shows it (a folded group is
/// opened).
fn refusal(world: &mut World, host: &str) -> Outcome<Value> {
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
    world.sync()?;
    for row in 0..row_count(world)? {
        let entries = role(world, row, "entries");
        if let Some(entry) = entries
            .as_array()
            .into_iter()
            .flatten()
            .find(|entry| text(&entry["label"]).contains(host))
        {
            return Ok(entry.clone());
        }
    }
    fail!(
        "the timeline shows no refusal of {host}; {}",
        describe(world)
    )
}

fn timeline_brick(world: &mut World) -> Outcome<Brick> {
    if world.part::<brick::Shown>().0.is_none() {
        let brick = Brick::new(
            world,
            "import QtQuick\nimport HalC2.Bricks\nTimeline {}\n",
            820.0,
            1400.0,
        )?;
        world.part::<brick::Shown>().0 = Some(brick);
        let timeline = timeline_object(world)?;
        let Some(root) = brick.root(world) else {
            fail!("the timeline brick has no root");
        };
        brick.write(world, root, "model", Js::Object(timeline))?;
    }
    brick::shown(world)
}

fn allowed(world: &mut World) -> Outcome<Vec<Value>> {
    world.sync()?;
    Ok(world
        .mc
        .commands
        .iter()
        .filter(|command| command["type"] == json!("sandbox-host.allow"))
        .cloned()
        .collect())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the sandbox refused the agent {Q} in a turn that is working"),
        |world, caps, _| {
            let host = caps[0].to_owned();
            start_working_turn(world)?;
            let id = add_item(
                world,
                "system_notice",
                json!({"message": format!("The agent sandbox refused {host}"),
                       "sandboxHost": host, "actions": ["allowHost"]}),
            )?;
            world.part::<Refusal>().0 = id;
            Ok(())
        },
    );
    steps.step(
        &format!("the turn shows that the sandbox refused {Q}, offering to allow it"),
        |world, caps, _| {
            let host = caps[0].to_owned();
            let entry = refusal(world, &host)?;
            expect!(
                text(&entry["allowHost"]) == host,
                "the notice does not offer to allow {host}: {}",
                show(&entry)
            );
            let brick = timeline_brick(world)?;
            let label = format!("Allow {host}");
            world.wait_for("the timeline to draw Allow", |w| {
                brick
                    .find_visible_nth(w, "noticeAllowHost", 0)
                    .ok()
                    .flatten()
                    .is_some()
            })?;
            expect!(
                brick.shows(world, &label)?,
                "the timeline does not draw {label}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user allows {Q} from the thread"),
        |world, _, _| {
            let brick = timeline_brick(world)?;
            let Some(link) = brick.find_visible_nth(world, "noticeAllowHost", 0)? else {
                fail!("the timeline draws no Allow");
            };
            let (x, y) = brick.at(world, link, 0.5, 0.5)?;
            world.click_at(x, y)?;
            world.sync()
        },
    );
    steps.step(
        "the thread's MC is asked to allow the refused host",
        |world, _, _| {
            let item = world.part::<Refusal>().0.clone();
            let asked = allowed(world)?;
            expect!(
                asked.len() == 1
                    && text(&asked[0]["threadId"]) == THREAD
                    && text(&asked[0]["itemId"]) == item,
                "Allow did not ask the MC to allow the notice {item}; it has {}",
                world.describe_commands()
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the MC allows {Q}"),
        |world, caps, _| {
            let host = caps[0].to_owned();
            let item = world.part::<Refusal>().0.clone();
            let whole = json!({"allowed": true,
                "message": format!("Allowed {host} for this project, from the thread's next turn")});
            set(world, "turn-item", &item, whole)?;
            world.sync()
        },
    );
    steps.step(
        &format!(
            "the notice says {Q} is allowed from the thread's next turn, offering nothing more"
        ),
        |world, caps, _| {
            let host = caps[0].to_owned();
            let entry = refusal(world, &host)?;
            expect!(
                text(&entry["label"]).contains("from the thread's next turn")
                    && text(&entry["allowHost"]).is_empty(),
                "the notice is {}",
                show(&entry)
            );
            let brick = timeline_brick(world)?;
            world.wait_for("the timeline to stop drawing Allow", |w| {
                brick
                    .find_visible_nth(w, "noticeAllowHost", 0)
                    .ok()
                    .flatten()
                    .is_none()
            })
        },
    );
}
