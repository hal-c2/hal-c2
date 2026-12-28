//! The subagents of the turn on the phone's thread (timeline/
//! plans-and-subagents.feature's @mobile scenarios), mobile-qt's
//! SubagentSteps: the status above the composer ("2 of 3 agents working"),
//! and the list it opens, each subagent with its state and time.

use std::collections::HashMap;

use chrono::Duration;
use serde_json::{Value, json};

use crate::expect;
use crate::fail;
use crate::harness::{Outcome, Q, Steps};
use crate::phone::PhoneWorld;
use crate::steps::stream::{FakeStreams, add_item, iso, now, set, settle_run, start_run};
use crate::world::World;

/// When each subagent of the scenario started, in seconds before now.
#[derive(Default)]
struct Started(HashMap<String, i64>);

fn id_of(title: &str) -> String {
    format!("task-{}", title.to_lowercase().replace(' ', "-"))
}

/// A subagent of the running turn named `title`, with a thread of its own
/// unless `more` says otherwise (a null field is one it does not have);
/// started `since` seconds ago.
pub(super) fn start_subagent(world: &mut World, title: &str, more: Value, since: i64) -> Outcome {
    let (thread, run) = {
        let fake = world.mc.part::<FakeStreams>();
        (fake.thread.clone(), fake.run.clone())
    };
    let slug = title.to_lowercase().replace(' ', "-");
    let id = id_of(title);
    let started = iso(now() - Duration::seconds(since));
    let mut entity = json!({"id": id, "threadId": thread, "runId": run,
                            "childThreadId": format!("thread-{slug}"), "title": title,
                            "prompt": format!("work on {}", title.to_lowercase()),
                            "status": "running", "startedAt": started, "updatedAt": started});
    let mut item = json!({"id": format!("turn-item:subagent:{id}"), "subagentId": id,
                          "origin": "app_owned", "childThreadId": format!("thread-{slug}"),
                          "title": title, "prompt": entity["prompt"].clone(),
                          "status": "running", "startedAt": started});
    for (k, v) in more.as_object().into_iter().flatten() {
        for target in [&mut entity, &mut item] {
            if let Some(target) = target.as_object_mut() {
                if v.is_null() {
                    target.remove(k);
                } else {
                    target.insert(k.clone(), v.clone());
                }
            }
        }
    }
    world.part::<Started>().0.insert(title.to_owned(), since);
    set(world, "subagent", &id, entity)?;
    add_item(world, "subagent", item)?;
    world.sync()
}

/// The subagent named `title` moves on: its entity, and the item showing it.
fn move_subagent(world: &mut World, title: &str, fields: Value) -> Outcome {
    let id = id_of(title);
    set(world, "subagent", &id, fields.clone())?;
    set(
        world,
        "turn-item",
        &format!("turn-item:subagent:{id}"),
        json!({"status": fields["status"]}),
    )?;
    world.sync()
}

pub(super) fn finish(world: &mut World, title: &str) -> Outcome {
    move_subagent(
        world,
        title,
        json!({"status": "completed", "completedAt": iso(now())}),
    )
}

const THREE: [&str; 3] = ["Tax tests", "Docs", "Lint"];

/// The phone's thread screen, open on the thread the stream is about.
fn thread_screen(world: &mut World) -> Outcome {
    world.open()?;
    world.wait_until(
        |w| w.find("threadScreen").is_some(),
        |w| {
            format!(
                "the thread screen; the route is {}, the screen says: {}",
                w.state("route"),
                w.texts().join(" | ")
            )
        },
    )
}

/// What the thread's status says, "" while it is not shown.
pub(super) fn status(world: &World) -> String {
    world
        .find("agentsStatus")
        .filter(|item| world.flag(*item, "visible"))
        .map(|item| world.text_of(item, "text"))
        .unwrap_or_default()
}

fn name_of(world: &World, item: ljos::prelude::ObjectId) -> String {
    world.text_of(item, "objectName")
}

/// The rows of the open list: (title, row).
pub(super) fn listed(world: &World) -> Vec<(String, ljos::prelude::ObjectId)> {
    let Some(list) = world.find("agentsList") else {
        return Vec::new();
    };
    fn walk(
        world: &World,
        item: ljos::prelude::ObjectId,
        rows: &mut Vec<(String, ljos::prelude::ObjectId)>,
        depth: usize,
    ) {
        if depth > 8 || !world.flag(item, "visible") {
            return;
        }
        match name_of(world, item).strip_prefix("agent:") {
            Some(title) => rows.push((title.to_owned(), item)),
            None => {
                for child in world.engine().children(item) {
                    walk(world, child, rows, depth + 1);
                }
            }
        }
    }
    let mut rows = Vec::new();
    walk(world, list, &mut rows, 0);
    rows.sort_by(|a, b| a.0.cmp(&b.0));
    rows
}

fn part_of(world: &World, row: ljos::prelude::ObjectId, part: &str) -> String {
    world
        .find_under(row, |engine, item| {
            engine.to_js_string(&engine.read_by_name(item, "objectName")) == part
        })
        .map(|item| world.text_of(item, "text"))
        .unwrap_or_default()
}

pub(super) fn agent_text(world: &World, title: &str, part: &str) -> String {
    listed(world)
        .into_iter()
        .find(|(t, _)| t == title)
        .map(|(_, row)| part_of(world, row, part))
        .unwrap_or_default()
}

pub(super) fn describe_agents(world: &World) -> String {
    let rows: Vec<String> = listed(world)
        .into_iter()
        .map(|(title, row)| {
            format!(
                "{title} ({}, {})",
                part_of(world, row, "agentStatus"),
                part_of(world, row, "agentElapsed")
            )
        })
        .collect();
    if rows.is_empty() {
        "(none)".into()
    } else {
        rows.join("; ")
    }
}

/// The user taps the thread's status, and the list opens.
pub(super) fn open_agents(world: &mut World) -> Outcome {
    thread_screen(world)?;
    world.wait_until(
        |w| !status(w).is_empty(),
        |w| {
            format!(
                "the thread's status; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )?;
    world.touch("agentsStatus")?;
    world.wait_until(
        |w| {
            w.find("agentsSheet")
                .is_some_and(|sheet| w.flag(sheet, "opened") || w.flag(sheet, "visible"))
        },
        |w| {
            format!(
                "the subagents' list; the screen says: {}",
                w.texts().join(" | ")
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    // The thread's status.
    steps.step(
        "the agent started three subagents in this turn",
        |world, _, _| {
            start_run(world, 30, "running")?;
            for title in THREE {
                start_subagent(world, title, json!({}), 0)?;
            }
            Ok(())
        },
    );
    steps.step("two of them are still working", |world, _, _| {
        finish(world, "Lint")
    });
    // As the MC marks it: the item waits, the entity goes on as it was.
    steps.step("one of them waits on the user", |world, _, _| {
        set(
            world,
            "turn-item",
            &format!("turn-item:subagent:{}", id_of("Lint")),
            json!({"status": "waiting", "waitingOn": "question"}),
        )?;
        world.sync()
    });
    steps.step("all three have finished", |world, _, _| {
        for title in THREE {
            finish(world, title)?;
        }
        Ok(())
    });
    steps.step(
        "the turn settles and every subagent has finished",
        |world, _, _| {
            for title in THREE {
                finish(world, title)?;
            }
            settle_run(world, "completed", 0)?;
            world.sync()
        },
    );
    steps.step(&format!("the thread's status says {Q}"), |world, c, _| {
        thread_screen(world)?;
        let wanted = c[0].clone();
        world.wait_until(
            |w| status(w) == wanted,
            |w| format!("the status to say \"{}\"; it says \"{}\"", c[0], status(w)),
        )
    });
    // The conversation's own count, which the desktop shows (agentsBanner).
    steps.step(
        "the conversation does not count them again",
        |world, _, _| {
            world.wait_until(
                |w| w.find("agentsBanner").is_none(),
                |w| {
                    format!(
                        "the count to be there once; the screen says: {}",
                        w.texts().join(" | ")
                    )
                },
            )
        },
    );
    steps.step(
        &format!("the agent started the subagent {Q} in an earlier turn and it still works"),
        |world, c, _| {
            start_run(world, 300, "running")?;
            start_subagent(world, &c[0], json!({}), 290)?;
            settle_run(world, "completed", 200)
        },
    );
    steps.step(
        "the agent starts a turn without subagents",
        |world, _, _| {
            start_run(world, 30, "running")?;
            world.sync()
        },
    );
    steps.step(&format!("the conversation counts {Q}"), |world, c, _| {
        thread_screen(world)?;
        world.wait_until(
            |w| {
                w.find("agentsBannerTitle")
                    .is_some_and(|title| w.text_of(title, "text") == c[0])
            },
            |w| format!("\"{}\"; the screen says: {}", c[0], w.texts().join(" | ")),
        )
    });
    steps.step("it offers no Agents tab", |world, _, _| {
        expect!(
            world.find("agentsBannerView").is_none(),
            "the phone has no Agents tab, yet \"View\" offers it"
        );
        Ok(())
    });
    steps.step(
        "the thread's status does not mention subagents",
        |world, _, _| {
            thread_screen(world)?;
            world.wait_until(
                |w| status(w).is_empty(),
                |w| format!("the status to go; it says \"{}\"", status(w)),
            )?;
            // The timeline's own group still reads "3 subagents"; the status's
            // counts are gone.
            let texts = world.texts();
            expect!(
                !texts.iter().any(|t| {
                    t.contains("agents working")
                        || t.contains("agents need")
                        || t.contains("agents done")
                        || t.contains("agent done")
                }),
                "the screen says: {}",
                texts.join(" | ")
            );
            Ok(())
        },
    );

    // Their list.
    steps.step(
        &format!("the agent started the subagents {Q} and {Q} in this turn"),
        |world, c, _| {
            start_run(world, 120, "running")?;
            start_subagent(world, &c[0], json!({}), 100)?;
            start_subagent(world, &c[1], json!({}), 90)
        },
    );
    // The desktop's finishes a subagent of its Agents tab's own.
    steps.surface_step(
        &format!("{Q} finished (\\d+) seconds after it started"),
        |world, c, _| {
            let since = world.part::<Started>().0.get(&c[0]).copied().unwrap_or(0);
            let took: i64 = c[1].parse().unwrap_or(0);
            let done = iso(now() - Duration::seconds(since - took));
            move_subagent(
                world,
                &c[0],
                json!({"status": "completed", "completedAt": done, "updatedAt": done}),
            )
        },
    );
    steps.step(
        "the user opens the subagents from the thread's status",
        |world, _, _| open_agents(world),
    );
    steps.step(
        "the user opens the subagents of the thread",
        |world, _, _| open_agents(world),
    );
    steps.step(
        &format!("{Q} is listed as working and {Q} as completed"),
        |world, c, _| {
            world.wait_until(
                |w| {
                    agent_text(w, &c[0], "agentStatus") == "Working"
                        && agent_text(w, &c[1], "agentStatus") == "Completed"
                },
                |w| format!("the list to read so; it reads {}", describe_agents(w)),
            )
        },
    );
    // The desktop's reads its Agents tab.
    steps.surface_step(&format!("{Q} is shown to have taken {Q}"), |world, c, _| {
        world.wait_until(
            |w| agent_text(w, &c[0], "agentElapsed") == c[1],
            |w| format!("\"{}\"; the list reads {}", c[1], describe_agents(w)),
        )
    });
    steps.step(
        &format!("the agent started the subagent {Q} in the first turn"),
        |world, c, _| {
            start_run(world, 300, "running")?;
            start_subagent(
                world,
                &c[0],
                json!({"status": "completed", "completedAt": iso(now() - Duration::seconds(200))}),
                290,
            )?;
            settle_run(world, "completed", 200)
        },
    );
    steps.step(
        &format!("the agent started the subagent {Q} in the second turn"),
        |world, c, _| {
            start_run(world, 60, "running")?;
            start_subagent(world, &c[0], json!({}), 50)
        },
    );
    steps.step(
        &format!("only {Q} is listed among the subagents"),
        |world, c, _| {
            world.wait_until(
                |w| {
                    let titles: Vec<String> = listed(w).into_iter().map(|(t, _)| t).collect();
                    titles == [c[0].clone()]
                },
                |w| format!("only {}; the list reads {}", c[0], describe_agents(w)),
            )
        },
    );
    steps.step(
        "the agent has a subagent that the provider manages and that has no thread",
        |world, _, _| {
            start_run(world, 30, "running")?;
            start_subagent(
                world,
                "Explore",
                json!({"origin": "provider_native", "childThreadId": null}),
                20,
            )
        },
    );
    steps.step("the subagent is listed with its status", |world, _, _| {
        world.wait_until(
            |w| {
                let titles: Vec<String> = listed(w).into_iter().map(|(t, _)| t).collect();
                titles == ["Explore"]
                    && agent_text(w, "Explore", "agentStatus").starts_with("Working")
            },
            |w| {
                format!(
                    "the subagent and its status; the list reads {}",
                    describe_agents(w)
                )
            },
        )
    });
    steps.step(
        "it says its work appears in the conversation",
        |world, _, _| {
            let status = agent_text(world, "Explore", "agentStatus");
            expect!(
                status.contains("Its work appears in the conversation"),
                "the subagent reads \"{status}\""
            );
            Ok(())
        },
    );
    // The desktop's is a message's attribution.
    steps.surface_step("it cannot be opened", |world, _, _| {
        let row = listed(world)
            .into_iter()
            .find(|(t, _)| t == "Explore")
            .map(|(_, row)| row);
        let Some(row) = row else {
            fail!("Explore is not listed: {}", describe_agents(world));
        };
        // A disabled row takes no tap: nothing leads to a thread.
        expect!(
            !world.flag(row, "enabled") && world.text_of(row, "thread").is_empty(),
            "the subagent can be opened"
        );
        let open = world
            .find("agentsSheet")
            .is_some_and(|sheet| world.flag(sheet, "opened") || world.flag(sheet, "visible"));
        expect!(open, "the subagents' list closed");
        Ok(())
    });
}
