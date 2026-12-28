//! What the open thread says above its composer about itself: how the
//! connection stands, that its messages are on their way, that the agent
//! compacts it (`threadStatus`), and what its notice offers: Stop for work
//! left running, and the way back from settled, snoozed and woke
//! (features/mobile/offline-and-lifecycle.feature).

use std::net::TcpStream;
use std::time::Duration;

use hal_c2_mc::{PROTOCOL, Phase};
use serde_json::{Value, json};

use super::agents;
use super::connection::drop_connection;
use super::offline::{
    be_in, come_back, connected, go_down, leave_thread, offline, past_grace, screen, seed, shows,
    the_main, type_into,
};
use super::thread::{be_in_thread, editor, shown_thread, thread_row};
use crate::expect;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::steps::connection_health::{answer, set_protocol};
use crate::steps::stream::{FakeStreams, add_item, set, settle_run, start_run};
use crate::steps::thread_menu::{id_in, key_of, project_thread_commands, update_row};
use crate::steps::thread_settle::NoticeAction;
use crate::world::World;

/// Sockets the MC took and does not answer.
#[derive(Default)]
struct Unanswered(Vec<TcpStream>);

const SUBAGENT: &str = "Tax tests";
const DRAFT: &str = "and the docs";
const REFUSED_STOP: &str = "The provider session has already exited.";

/// What the item named `name` says while it is on screen, "" otherwise.
fn said(world: &World, name: &str) -> String {
    world
        .find(name)
        .filter(|item| world.flag(*item, "visible"))
        .map(|item| world.text_of(item, "text"))
        .unwrap_or_default()
}

fn status(world: &World) -> String {
    said(world, "threadStatus")
}

fn status_reads(world: &mut World, wanted: &str) -> Outcome {
    world.wait_until(
        |w| status(w) == wanted,
        |w| {
            format!(
                "the status to read \"{wanted}\"; it reads \"{}\", the connection is {}, the screen says: {}",
                status(w),
                show(&w.state("connection")),
                screen(w)
            )
        },
    )
}

fn notice_reads(world: &mut World, title: &str, action: &str) -> Outcome {
    world.wait_until(
        |w| {
            said(w, "threadNoticeTitle") == title
                && said(w, "threadNoticeAction") == action
                && w.find("threadNoticeAction")
                    .is_some_and(|item| w.flag(item, "enabled"))
        },
        |w| {
            format!(
                "\"{title}\" and \"{action}\"; the notice is {}, the screen says: {}",
                show(&w.state("threadNotice")),
                screen(w)
            )
        },
    )
}

fn tap_notice(world: &mut World) -> Outcome {
    world.touch("threadNoticeAction")
}

fn interrupts(world: &World) -> Vec<Value> {
    world
        .mc
        .commands
        .iter()
        .filter(|command| command["type"] == "run.interrupt")
        .cloned()
        .collect()
}

/// The connection is lost and every new one ends as the MC now answers.
fn lose_connection(world: &mut World) {
    world
        .client()
        .set_retry_delays(vec![Duration::from_millis(20)]);
    world.mc.drop_connection();
}

fn wait_for_phase(world: &mut World, phase: Phase) -> Outcome {
    world.wait_for_with(
        |w| w.client().phase() == phase,
        |w| format!("{phase:?}; the connection is {}", show(&w.state("connection"))),
    )
}

/// The turn is over and its subagent works on.
fn leave_subagent_running(world: &mut World, title: &str) -> Outcome {
    be_in_thread(world, title)?;
    type_into(world, title, DRAFT)?;
    start_run(world, 60, "running")?;
    agents::start_subagent(world, SUBAGENT, json!({}), 50)?;
    settle_run(world, "completed", 40)?;
    let run = world.mc.part::<FakeStreams>().run.clone();
    let key = key_of(world, title)?;
    update_row(world, id_in(&key), |row| {
        row.insert("latestRunId".into(), json!(run));
        row.insert("activeRunId".into(), Value::Null);
        row.insert("status".into(), json!("completed"));
        row.insert(
            "pendingBackgroundTasks".into(),
            json!([{"taskId": "task-1", "description": SUBAGENT}]),
        );
    })
}

/// The app, closed at home, opens again with the threads' streams held back.
fn reopen_without_messages(world: &mut World) -> Outcome {
    leave_thread(world)?;
    world.close()?;
    world.mc.part::<FakeStreams>().slow = true;
    world.open()?;
    world.wait_until(connected, |w| {
        format!("to connect; it is {}", show(&w.state("connection")))
    })
}

pub fn register(steps: &mut Steps) {
    register_connection(steps);
    register_conversation(steps);
    register_notice(steps);
}

fn register_connection(steps: &mut Steps) {
    steps.step(
        &format!("an agent is working in {Q}"),
        |world, c, _| {
            be_in_thread(world, &c[0])?;
            start_run(world, 30, "running")?;
            world.sync()
        },
    );
    steps.step(&format!("the connection to {Q} is lost"), |world, c, _| {
        the_main(world, &c[0])?;
        drop_connection(world)
    });
    steps.step(
        "the working status shows the connection is lost",
        |world, _, _| {
            let label = world.mc.label.clone();
            status_reads(world, &format!("Reconnecting to {label}..."))
        },
    );
    // The next automatic try is ten minutes off, so what connects is the tap.
    steps.step("the user taps the working status", |world, _, _| {
        offline(world).connections = world.mc.connections.len();
        world.mc.start_accepting();
        world.touch("threadStatus")
    });
    steps.step(&format!("the status reads {Q}"), |world, c, _| {
        status_reads(world, &c[0])
    });

    steps.step(&format!("the phone is connecting to {Q}"), |world, c, _| {
        the_main(world, &c[0])?;
        seed(world)?;
        world.mc.on_raw("/ws", |mc, stream, _| {
            mc.part::<Unanswered>().0.push(stream);
            Ok(())
        });
        lose_connection(world);
        world.wait_for_with(
            |w| w.client().phase() == Phase::Connecting,
            |w| format!("an attempt; it is {}", show(&w.state("connection"))),
        )?;
        past_grace(world)
    });
    steps.step(
        "the phone retries after a failed attempt",
        |world, _, _| {
            be_in(world, "Fix checkout")?;
            go_down(world)?;
            past_grace(world)?;
            let label = world.mc.label.clone();
            status_reads(world, &format!("Reconnecting to {label}..."))?;
            world.advance(5_000)
        },
    );
    steps.step("the phone has no network", |world, _, _| {
        seed(world)?;
        world.client().set_online(false);
        world.mc.stop_accepting();
        world.mc.drop_connection();
        wait_for_phase(world, Phase::Offline)
    });
    steps.step(
        &format!("{Q} runs a version this app cannot use"),
        |world, c, _| {
            the_main(world, &c[0])?;
            seed(world)?;
            leave_thread(world)?;
            world.close()?;
            set_protocol(&mut world.mc, PROTOCOL + 1);
            world.open()?;
            wait_for_phase(world, Phase::Blocked)
        },
    );
    steps.step(&format!("{Q} refused the connection"), |world, c, _| {
        the_main(world, &c[0])?;
        seed(world)?;
        for path in ["/ws", "/api/auth/websocket-ticket"] {
            world.mc.on_raw(path, |_, stream, _| {
                answer(
                    stream,
                    401,
                    r#"{"_tag":"EnvironmentAuthInvalidError","reason":"invalid_credential"}"#,
                    "application/json",
                );
                Ok(())
            });
        }
        lose_connection(world);
        wait_for_phase(world, Phase::Refused)
    });

    steps.step(
        &format!("the phone's last attempt to reach {Q} failed and it is reconnecting"),
        |world, c, _| {
            the_main(world, &c[0])?;
            seed(world)?;
            leave_thread(world)?;
            go_down(world)?;
            past_grace(world)?;
            // Long enough for the thread to call it a failure, had it been
            // open.
            world.advance(6_000)
        },
    );
    steps.step(
        &format!("it reads {Q} only if the reconnect still fails 5 seconds later"),
        |world, c, _| {
            world.advance(4_000)?;
            let label = world.mc.label.clone();
            let early = status(world);
            expect!(
                early == format!("Reconnecting to {label}..."),
                "after 4 seconds it reads \"{early}\""
            );
            world.advance(1_000)?;
            status_reads(world, &c[0])?;
            come_back(world)?;
            status_reads(world, "")
        },
    );
}

fn register_conversation(steps: &mut Steps) {
    steps.step(&format!("the phone is connected to {Q}"), |world, c, _| {
        the_main(world, &c[0])?;
        world.wait_until(connected, |w| {
            format!("to connect; it is {}", show(&w.state("connection")))
        })
    });
    steps.step(
        &format!("the phone has no messages of {Q} yet"),
        |world, c, _| {
            leave_thread(world)?;
            let key = key_of(world, &c[0])?;
            if let Some(cache) = hal_c2_shell::store::cache(world.engine()) {
                cache.forget_thread(&key);
            }
            reopen_without_messages(world)
        },
    );
    steps.step(
        "the phone shows cached messages while it catches up",
        |world, _, _| {
            seed(world)?;
            reopen_without_messages(world)
        },
    );
    steps.step(
        &format!("the agent is compacting the conversation of {Q}"),
        |world, c, _| {
            be_in_thread(world, &c[0])?;
            let run = start_run(world, 30, "running")?;
            set(
                world,
                "message",
                "message-compact",
                json!({"id": "message-compact", "role": "user", "text": "/compact"}),
            )?;
            set(
                world,
                "run",
                &run,
                json!({"userMessageId": "message-compact"}),
            )?;
            add_item(world, "compaction", json!({"status": "running"}))?;
            world.sync()
        },
    );
}

fn register_notice(steps: &mut Steps) {
    steps.step(
        &format!("the turn in {Q} ended with a subagent still running"),
        |world, c, _| leave_subagent_running(world, &c[0]),
    );
    steps.step(
        &format!("{Q} has a subagent running after its turn"),
        |world, c, _| leave_subagent_running(world, &c[0]),
    );
    steps.step(
        "the thread's status says one piece of background work is running and offers Stop",
        |world, _, _| notice_reads(world, "Waiting on background task", "Stop"),
    );
    steps.step("the user opens the background work", |world, _, _| {
        agents::open_agents(world)
    });
    steps.step(
        "the running subagent is listed and leads to its thread",
        |world, _, _| {
            world.wait_until(
                |w| agents::agent_text(w, SUBAGENT, "agentStatus").starts_with("Working"),
                |w| {
                    format!(
                        "{SUBAGENT} at work; the list reads {}",
                        agents::describe_agents(w)
                    )
                },
            )?;
            let row = agents::listed(world)
                .into_iter()
                .find(|(title, _)| title == SUBAGENT)
                .map(|(_, row)| row);
            expect!(row.is_some(), "{}", agents::describe_agents(world));
            if let Some(row) = row {
                world.touch_item(row)?;
            }
            world.wait_until(
                |w| text(&w.state("route")["threadKey"]).ends_with(":thread-tax-tests"),
                |w| format!("its thread; the route is {}", w.state("route")),
            )?;
            // And back to the thread it works for.
            world.back()?;
            world.wait_until(
                |w| shown_thread(w) == "Fix checkout",
                |w| format!("the thread; the screen says: {}", screen(w)),
            )
        },
    );
    steps.step("the user chooses Stop", |world, _, _| {
        notice_reads(world, "Waiting on background task", "Stop")?;
        let before = interrupts(world).len();
        tap_notice(world)?;
        world.wait_until(
            |w| interrupts(w).len() == before + 1,
            |w| format!("one stop to be asked; {}", w.describe_commands()),
        )
    });
    steps.step("the subagent is stopped", |world, _, _| {
        let asked = interrupts(world);
        let thread = world.phone().thread.clone();
        // Without a run: the MC stops what the finished turn left.
        expect!(
            asked.len() == 1 && asked[0]["threadId"] == thread && asked[0].get("runId").is_none(),
            "{}",
            world.describe_commands()
        );
        agents::finish(world, SUBAGENT)?;
        update_row(world, &thread, |row| {
            row.insert("pendingBackgroundTasks".into(), json!([]));
        })?;
        world.wait_until(
            |w| said(w, "threadNoticeTitle").is_empty(),
            |w| format!("the notice to go; the screen says: {}", screen(w)),
        )
    });
    steps.step(&format!("the draft in {Q} is kept"), |world, c, _| {
        let input = editor(world)?;
        expect!(
            shown_thread(world) == c[0] && world.text_of(input, "text") == DRAFT,
            "{} reads \"{}\"",
            shown_thread(world),
            world.text_of(input, "text")
        );
        Ok(())
    });
    steps.step("the environment refuses the stop", |world, _, _| {
        world
            .mc
            .refusals
            .insert("run.interrupt".into(), REFUSED_STOP.into());
        Ok(())
    });
    steps.step(
        "the user is told the work could not be stopped",
        |world, _, _| {
            world.wait_until(
                |w| shows(w, REFUSED_STOP),
                |w| format!("the reason; the screen says: {}", screen(w)),
            )
        },
    );
    steps.step("Stop is offered again", |world, _, _| {
        // The error stands in front of it until the user has read it.
        if world.find("threadErrorDismiss").is_some() {
            world.touch("threadErrorDismiss")?;
        }
        notice_reads(world, "Waiting on background task", "Stop")
    });

    steps.step(
        &format!("the thread's status says {Q} and offers {Q}"),
        |world, c, _| {
            project_thread_commands(world);
            world.part::<NoticeAction>().0 = Some(tap_notice);
            notice_reads(world, &c[0], &c[1])
        },
    );
    steps.step(&format!("{Q} is no longer marked woke"), |world, c, _| {
        world.wait_until(
            |w| said(w, "threadNoticeTitle").is_empty(),
            |w| format!("the notice to go; the screen says: {}", screen(w)),
        )?;
        leave_thread(world)?;
        thread_row(world, &c[0])?;
        expect!(
            world.find("wokeDismiss").is_none(),
            "the list still marks it: {}",
            screen(world)
        );
        Ok(())
    });
}
