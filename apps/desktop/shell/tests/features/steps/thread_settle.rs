//! What a settled, snoozed or just woken thread says when it is open
//! (threads/snooze.feature for the last two), un-settling it from there,
//! settling dismissing the agent's background questions, and turning a
//! thread's auto-settle off and on from its menu
//! (features/threads/settle.feature). The fake MC's rows follow the
//! commands (thread_menu's projection). desktop-qt's ThreadSettleSteps.cpp.

use std::rc::Rc;

use chrono::{Duration, SecondsFormat};
use serde_json::{Value, json};

use super::thread_list::{snooze_until_tomorrow, weekday_at, woke_unseen};
use super::thread_menu::{id_in, key_of, project_thread_commands, section_of, update_row};
use crate::expect;
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::world::World;

fn notice(world: &World) -> Value {
    world.state("threadNotice")
}

fn row_of(world: &World, key: &str) -> Option<Value> {
    let state = world.state("sidebar");
    for section in ["pinned", "active", "working", "snoozed", "settled"] {
        for row in at(&state, section).as_array().into_iter().flatten() {
            if text(&row["key"]) == key {
                return Some(row.clone());
            }
        }
    }
    None
}

fn open(world: &mut World, key: &str) -> Outcome {
    world.dispatch("thread.open", json!({"key": key}))?;
    world.sync()
}

fn settle(world: &mut World, key: &str) -> Outcome {
    update_row(world, id_in(key), |row| {
        row.insert("settledOverride".into(), json!("settled"));
        row.insert("settledAt".into(), json!("2026-09-23T09:40:00Z"));
    })
}

fn wait_for_notice(world: &mut World, key: &str) -> Outcome {
    world.wait_for_with(
        |w| text(&notice(w)["threadKey"]) == key,
        |w| {
            format!(
                "the open thread to say it is settled; it says {}",
                show(&notice(w))
            )
        },
    )
}

/// The open thread says `title`, and under it `description`.
fn expect_notice(world: &mut World, title: &str, description: &str, action: &str) -> Outcome {
    world.wait_for_with(
        |w| {
            let now = notice(w);
            text(&now["threadKey"]) == text(&w.state("route")["threadKey"])
                && text(&now["title"]) == title
                && text(&now["description"]) == description
                && text(&now["actionLabel"]) == action
        },
        |w| {
            format!(
                "the open thread to say \"{title}\"; it says {}",
                show(&notice(w))
            )
        },
    )
}

/// The thread menu's auto-settle choice for `key`: "enabled" or "disabled".
fn auto_settle_checked(world: &mut World, key: &str) -> Outcome<String> {
    world.sync()?;
    world.dispatch("thread.menu", json!({"key": key, "x": 40, "y": 120}))?;
    let menu = world.state("menu");
    let mut checked = String::new();
    for item in at(&menu, "items").as_array().into_iter().flatten() {
        if text(&item["id"]) != "auto-settle" {
            continue;
        }
        for child in item["children"].as_array().into_iter().flatten() {
            if child["checked"] == json!(true) {
                checked = text(&child["id"])[12..].to_owned();
            }
        }
    }
    world.dispatch(
        "menu.select",
        json!({"requestId": menu["requestId"], "id": Value::Null}),
    )?;
    expect!(
        !checked.is_empty(),
        "the thread menu has no auto-settle choice: {}",
        show(&menu)
    );
    Ok(checked)
}

fn turn_auto_settle(world: &mut World, key: &str, on: bool) -> Outcome {
    world.sync()?;
    world.dispatch("thread.menu", json!({"key": key, "x": 40, "y": 120}))?;
    let menu = world.state("menu");
    expect!(menu.is_object(), "no menu is open");
    world.dispatch(
        "menu.select",
        json!({
            "requestId": menu["requestId"],
            "id": if on { "auto-settle:enabled" } else { "auto-settle:disabled" },
        }),
    )?;
    world.sync()
}

/// Whether the MC's row says auto-settle is off, once the shell has it.
fn auto_settle_is(world: &mut World, key: &str, on: bool) -> Outcome {
    world.wait_for_with(
        |w| {
            w.mc.threads
                .get(id_in(key))
                .is_some_and(|row| row.get("autoSettleDisabledAt").is_some())
                != on
        },
        |w| {
            format!(
                "the MC's row to have auto-settle {}: {}",
                if on { "on" } else { "off" },
                show(w.mc.threads.get(id_in(key)).unwrap_or(&Value::Null))
            )
        },
    )?;
    let checked = auto_settle_checked(world, key)?;
    expect!(
        checked == if on { "enabled" } else { "disabled" },
        "the thread menu has auto-settle {checked}"
    );
    Ok(())
}

/// How the user reaches the notice's action where the scenario has it on
/// screen (the phone's tap); dispatched as the brick does otherwise.
#[derive(Default)]
pub struct NoticeAction(pub Option<fn(&mut World) -> Outcome>);

/// theme.rs's "the user chooses …", when the choice is the open thread's
/// notice action (Un-settle, Wake now, Dismiss).
pub fn thread_notice_chooses(world: &mut World, choice: &str) -> Outcome<bool> {
    let now = notice(world);
    if now.is_null() || text(&now["actionLabel"]) != choice {
        return Ok(false);
    }
    if let Some(tap) = world.part::<NoticeAction>().0 {
        tap(world)?;
    } else {
        let action = match text(&now["kind"]).as_str() {
            "stop" => "forceStop",
            "background" => "stop",
            "snoozed" => "wake",
            "woke" => "dismissWoke",
            _ => "unsettle",
        };
        world.dispatch(&format!("threadNotice.{action}"), json!({}))?;
    }
    world.sync()?;
    Ok(true)
}

pub fn register(steps: &mut Steps) {
    // The open thread's notice ("the user opens" is thread_list's).
    steps.step(
        &format!("the user has opened {Q}, which is settled"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            settle(world, &key)?;
            open(world, &key)?;
            wait_for_notice(world, &key)
        },
    );
    steps.step(
        &format!("the thread says {Q} and that sending a message un-settles it"),
        |world, c, _| {
            let key = text(&world.state("route")["threadKey"]);
            wait_for_notice(world, &key)?;
            let now = notice(world);
            expect!(
                text(&now["title"]) == c[0]
                    && text(&now["description"]) == "Send a message to unsettle"
                    && text(&now["actionLabel"]) == "Un-settle",
                "the thread says {}",
                show(&now)
            );
            Ok(())
        },
    );
    steps.step("the environment rejects the un-settle", |world, _, _| {
        world.mc.refusals.insert(
            "thread.unsettle".into(),
            "The thread cannot be un-settled".into(),
        );
        Ok(())
    });
    steps.step(&format!("{Q} stays settled"), |world, c, _| {
        world.sync()?;
        let key = key_of(world, &c[0])?;
        let section = section_of(world, &key);
        expect!(section == "settled", "{} is in \"{section}\"", c[0]);
        let now = notice(world);
        expect!(
            text(&now["threadKey"]) == key && text(&now["actionLabel"]) == "Un-settle",
            "the thread says {}",
            show(&now)
        );
        Ok(())
    });

    // A thread that woke, then was settled.
    steps.step(
        &format!("{Q} woke from a snooze and was then settled"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            // Another thread is open, so the woke one is not visited yet.
            let mut other = world
                .mc
                .threads
                .get(id_in(&key))
                .cloned()
                .unwrap_or(json!({}));
            other["id"] = json!("t-other");
            other["title"] = json!("Other work");
            world.mc.threads.insert("t-other".to_owned(), other.clone());
            world.mc.send_row("t-other", &other);
            world.sync()?;
            let other_key = format!("{}:t-other", world.mc.environment_id);
            open(world, &other_key)?;
            update_row(world, id_in(&key), |row| {
                row.insert("snoozedAt".into(), json!("2026-09-23T07:00:00Z"));
                row.insert("snoozedUntil".into(), json!("2026-09-23T09:00:00Z"));
                row.insert("lastVisitedAt".into(), json!("2026-09-23T06:00:00Z"));
                row.insert("settledOverride".into(), json!("settled"));
                row.insert("settledAt".into(), json!("2026-09-23T09:40:00Z"));
            })
        },
    );
    steps.step("the thread says it is settled", |world, _, _| {
        let key = text(&world.state("route")["threadKey"]);
        wait_for_notice(world, &key)?;
        let now = notice(world);
        expect!(
            text(&now["kind"]) == "settled" && text(&now["title"]) == "This thread is settled",
            "the thread says {}",
            show(&now)
        );
        Ok(())
    });
    steps.step("it does not say it woke from a snooze", |world, _, _| {
        let now = notice(world);
        for field in ["title", "description", "actionLabel"] {
            let said = text(&now[field]).to_lowercase();
            expect!(
                !said.contains("woke") && !said.contains("wake"),
                "the thread says {}",
                show(&now)
            );
        }
        Ok(())
    });

    // A snoozed thread, and one that woke (features/threads/snooze.feature).
    steps.step(
        &format!("the thread says {Q} and that sending a message wakes it"),
        |world, c, _| expect_notice(world, &c[0], "Send a message to wake it", "Wake now"),
    );
    steps.step(
        &format!("the user has opened {Q}, which is snoozed until tomorrow"),
        |world, c, _| {
            project_thread_commands(world);
            snooze_until_tomorrow(world, &c[0])?;
            let key = key_of(world, &c[0])?;
            open(world, &key)?;
            wait_for_notice(world, &key)
        },
    );
    steps.step(
        &format!("the user has opened {Q}, which is snoozed until (\\w+day) (\\d+):(\\d+)"),
        |world, c, _| {
            project_thread_commands(world);
            let key = key_of(world, &c[0])?;
            let until = weekday_at(&c[1], &c[2], &c[3]);
            let since = world.now() - Duration::hours(1);
            expect!(until > world.now(), "{until} has passed");
            update_row(world, id_in(&key), |row| {
                row.insert(
                    "snoozedUntil".into(),
                    json!(until.to_rfc3339_opts(SecondsFormat::Millis, true)),
                );
                row.insert(
                    "snoozedAt".into(),
                    json!(since.to_rfc3339_opts(SecondsFormat::Millis, true)),
                );
            })?;
            open(world, &key)?;
            wait_for_notice(world, &key)
        },
    );
    steps.step("it is (\\w+day) (\\d+):(\\d+)", |world, c, _| {
        world.set_time(weekday_at(&c[0], &c[1], &c[2]));
        world.sync()
    });
    steps.step(
        &format!("the thread says {Q} instead of {Q}"),
        |world, c, _| {
            expect_notice(world, &c[0], "Send a message to continue", "Dismiss")?;
            let said = show(&notice(world));
            expect!(!said.contains(&c[1]), "the thread says {said}");
            Ok(())
        },
    );
    steps.step("the environment rejects the wake", |world, _, _| {
        world.mc.refusals.insert(
            "thread.unsnooze".into(),
            "The thread cannot be woken".into(),
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} (?:stays snoozed|stays in Snoozed|is still snoozed)"),
        |world, c, _| {
            world.sync()?;
            // A rename leaves the thread under a new title while the scenario
            // still names it by the one it was given.
            let key = match key_of(world, &c[0]) {
                Ok(key) => key,
                Err(failure) => match super::thread_snooze::subject(world) {
                    subject if subject.is_empty() => return Err(failure),
                    subject => subject,
                },
            };
            world.wait_for_with(
                |w| section_of(w, &key) == "snoozed",
                |w| format!("{} in snoozed; it is in \"{}\"", c[0], section_of(w, &key)),
            )?;
            // Where it is the open thread, its own notice says so too.
            if text(&world.state("route")["threadKey"]) == key {
                let now = notice(world);
                expect!(
                    text(&now["threadKey"]) == key && text(&now["actionLabel"]) == "Wake now",
                    "the thread says {}",
                    show(&now)
                );
            }
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} woke from a snooze and the user has not seen it since"),
        |world, c, _| woke_unseen(world, &c[0]),
    );
    steps.step(&format!("the user is shown {Q}"), |world, c, _| {
        let key = key_of(world, &c[0])?;
        open(world, &key)
    });
    steps.step(
        &format!("the thread says {Q} and to send a message to continue"),
        |world, c, _| expect_notice(world, &c[0], "Send a message to continue", "Dismiss"),
    );
    steps.step("the user dismisses that notice", |world, _, _| {
        let chosen = thread_notice_chooses(world, "Dismiss")?;
        expect!(chosen, "the thread says {}", show(&notice(world)));
        Ok(())
    });
    steps.step(
        &format!("{Q} is no longer marked as woke in the thread list either"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            world.wait_for_with(
                |w| {
                    notice(w).is_null()
                        && row_of(w, &key).is_some_and(|row| !row["wokeAt"].is_string())
                },
                |w| {
                    format!(
                        "the wake to be seen; the thread says {} and the row is {}",
                        show(&notice(w)),
                        show(&row_of(w, &key).unwrap_or(Value::Null))
                    )
                },
            )
        },
    );
    steps.step(&format!("{Q} says it woke from a snooze"), |world, c, _| {
        woke_unseen(world, &c[0])?;
        let key = key_of(world, &c[0])?;
        open(world, &key)?;
        expect_notice(
            world,
            "Thread woke from snooze",
            "Send a message to continue",
            "Dismiss",
        )
    });
    steps.step(
        &format!("the user sends a message in {Q}"),
        |world, c, _| {
            // A message ends the thread's snooze, as the MC's does
            // (features/threads/snooze.feature, "@mc").
            let id = id_in(&key_of(world, &c[0])?).to_owned();
            world.mc.effects.push(Rc::new(move |mc, command| {
                if text(&command["type"]) != "message.dispatch" || text(&command["threadId"]) != id
                {
                    return;
                }
                let Some(row) = mc.threads.get_mut(&id).and_then(Value::as_object_mut) else {
                    return;
                };
                row.remove("snoozedUntil");
                row.remove("snoozedAt");
                let row = Value::Object(row.clone());
                mc.send_row(&id, &row);
            }));
            world.dispatch(
                "composer.submit",
                json!({"text": "Carry on", "intent": "foreground"}),
            )?;
            world.sync()
        },
    );
    steps.step("the woke notice is gone", |world, _, _| {
        world.wait_for_with(
            |w| notice(w).is_null(),
            |w| format!("the woke notice to go; it says {}", show(&notice(w))),
        )
    });

    // Questions the agent is waiting on.
    steps.step(
        &format!("the agent in {Q} asked a question in the background"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            update_row(world, id_in(&key), |row| {
                row.insert("latestRunId".into(), json!("r1"));
                row.insert("status".into(), json!("completed"));
                row.insert(
                    "pendingRuntimeRequest".into(),
                    json!({
                        "id": "q1", "kind": "user_input",
                        "createdAt": "2026-09-23T09:50:00Z",
                    }),
                );
            })?;
            let row = row_of(world, &key);
            expect!(
                row.as_ref().is_some_and(|r| text(&r["status"]) == "input"),
                "the row is {}",
                show(&row.unwrap_or(Value::Null))
            );
            Ok(())
        },
    );
    steps.step("the question is dismissed", |world, _, _| {
        let key = key_of(world, "Ship checkout")?;
        world.wait_for_with(
            |w| {
                row_of(w, &key).is_some_and(|row| {
                    section_of(w, &key) == "settled" && text(&row["status"]) != "input"
                })
            },
            |w| {
                format!(
                    "the question to go; the row is {}",
                    show(&row_of(w, &key).unwrap_or(Value::Null))
                )
            },
        )
    });

    // A thread's auto-settle.
    steps.step(
        &format!("the user turns auto-settle (off|on) for {Q}"),
        |world, c, _| {
            let key = key_of(world, &c[1])?;
            turn_auto_settle(world, &key, c[0] == "on")
        },
    );
    steps.step(&format!("{Q} has auto-settle turned off"), |world, c, _| {
        let key = key_of(world, &c[0])?;
        turn_auto_settle(world, &key, false)?;
        auto_settle_is(world, &key, false)
    });
    steps.step(
        &format!("{Q} stays out of automatic settling"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            auto_settle_is(world, &key, false)
        },
    );
    steps.step(
        &format!("{Q} settles automatically again after a quiet spell"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            auto_settle_is(world, &key, true)
        },
    );
}
