//! Snoozing on the phone (features/threads/snooze.feature): the choices are
//! the thread menu's sheet, a time of the user's own the custom snooze
//! dialog, and what a row says of its wake time what the list draws.

use chrono::{DateTime, Datelike, Duration, NaiveTime, SecondsFormat, TimeZone, Utc};
use hal_c2_shell::controllers::sidebar::{set_time_zone, snooze_presets};
use hal_c2_shell::sidebar_model::snooze_options;
use hal_c2_shell::time_zone::Zone;
use serde_json::json;

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::phone::thread::{data_of, shown_thread};
use crate::phone::thread_menu_touch::{
    entry, finger, open_menu, pick, retype, row, row_says, screen, sent, toast, toast_action,
};
use crate::steps::snooze_options::the_choice;
use crate::steps::thread_menu::{key_of, route_thread, update_row};
use crate::world::World;
use crate::{expect, fail};

/// The thread the scenario's last step was about, by title.
#[derive(Default)]
struct Snoozed(String);

fn subject(world: &mut World) -> String {
    let title = world.part::<Snoozed>().0.clone();
    if !title.is_empty() {
        return title;
    }
    // The scenario's first thread.
    world
        .mc
        .threads
        .values()
        .next()
        .map(|row| text(&row["title"]))
        .unwrap_or_default()
}

/// The next time it is `hour:minute` on the day named `day`, in UTC, the
/// scenarios' zone.
fn next_on(world: &World, day: &str, hour: &str, minute: &str) -> Outcome<DateTime<Utc>> {
    let now = world.now();
    let Some(time) =
        NaiveTime::from_hms_opt(hour.parse().unwrap_or(99), minute.parse().unwrap_or(99), 0)
    else {
        fail!("{hour}:{minute} is not a time of day");
    };
    let mut date = now.date_naive();
    for _ in 0..8 {
        let at = Utc.from_utc_datetime(&date.and_time(time));
        if date.weekday().to_string() == day[..3] && at > now {
            return Ok(at);
        }
        date = date.succ_opt().unwrap_or(date);
    }
    fail!("\"{day}\" is not a day of the week")
}

/// The MC was asked to snooze until `wake`, and the list shelves the row
/// with a wake time.
fn snoozed_until(world: &mut World, title: &str, wake: DateTime<Utc>) -> Outcome {
    let wanted = wake.timestamp_millis();
    sent(world, "thread.snooze", |command| {
        command["snoozedUntil"]
            .as_str()
            .and_then(|at| DateTime::parse_from_rfc3339(at).ok())
            .is_some_and(|at| at.timestamp_millis() == wanted)
    })?;
    let label = row_says(world, title, "wakeLabel")?;
    expect!(
        !label.is_empty(),
        "the row of {title} says no wake time; the screen says: {}",
        screen(world)
    );
    Ok(())
}

/// A touch on "Custom…" in the thread's menu, and the dialog it asks with.
fn ask_custom(world: &mut World, title: &str) -> Outcome {
    open_menu(world, title)?;
    pick(world, "snooze:custom")?;
    world.wait_until(
        |world| world.find("customSnoozeAccept").is_some(),
        |world| {
            format!(
                "the custom snooze dialog; the screen says: {}",
                screen(world)
            )
        },
    )
}

fn choose_date(world: &mut World, date: &str, time: &str) -> Outcome {
    retype(world, "customSnoozeDate", date)?;
    retype(world, "customSnoozeTime", time)
}

fn choose_duration(world: &mut World, amount: &str, unit: &str) -> Outcome {
    world.touch("customSnoozeDurationMode")?;
    retype(world, "customSnoozeAmount", amount)?;
    world.touch("customSnoozeUnit")?;
    let wanted = format!("{}{}", unit[..1].to_uppercase(), &unit[1..]);
    let option = |world: &World| {
        let rows = world.find("comboRows")?;
        world.find_under(rows, |engine, item| {
            let text = engine.read_by_name(item, "text");
            engine.to_js_string(&text).to_string() == wanted
        })
    };
    world.wait_until(
        |world| option(world).is_some(),
        |world| format!("{wanted} to choose; the screen says: {}", screen(world)),
    )?;
    let Some(item) = option(world) else {
        fail!("no unit {wanted}");
    };
    world.touch_item(item)
}

pub fn register(steps: &mut Steps) {
    // Opening the thread is touching its row, which still says it woke.
    steps.surface_step("the user opens \"(Refactor cart)\"", |world, c, _| {
        crate::phone::thread_menu_touch::ready(world)?;
        row(world, &c[0])?;
        world.wait_until(
            |world| world.find("wokeDismiss").is_some(),
            |world| format!("the woke marker; the screen says: {}", screen(world)),
        )?;
        crate::phone::thread::open_thread(world, &c[0])
    });
    steps.surface_step(
        &format!("the user snoozes {Q} (for 1 hour|for 3 hours|this evening|tomorrow|next week|until tomorrow)"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            world.part::<Snoozed>().0 = c[0].clone();
            // "The next thread in the list" needs one.
            if world.mc.threads.len() == 1 && route_thread(world) == key {
                let mut next = world.mc.threads.values().next().cloned().unwrap_or_default();
                next["id"] = json!("t-next");
                next["title"] = json!("Next up");
                next["createdAt"] = json!("2026-09-23T08:00:00Z");
                next["updatedAt"] = json!("2026-09-23T08:00:00Z");
                world.mc.threads.insert("t-next".into(), next.clone());
                world.mc.send_row("t-next", &next);
            }
            let preset = match c[1].as_str() {
                "for 1 hour" => "after:60",
                "for 3 hours" => "after:180",
                "this evening" => "at:today:18:00",
                "next week" => "at:monday:09:00",
                _ => "at:tomorrow:09:00",
            };
            open_menu(world, &c[0])?;
            pick(world, &format!("snooze:{preset}"))
        },
    );
    steps.surface_step(
        &format!("{Q} wakes (\\w+day) at (\\d+):(\\d+)(?: local time)?"),
        |world, c, _| {
            let wake = next_on(world, &c[1], &c[2], &c[3])?;
            snoozed_until(world, &c[0], wake)
        },
    );
    steps.surface_step(
        &format!("{Q} wakes 48 hours after confirming"),
        |world, c, _| {
            let wake = world.now() + Duration::hours(48);
            snoozed_until(world, &c[0], wake)
        },
    );

    // The choices themselves.
    steps.surface_step("the user opens the snooze choices", |world, _, _| {
        let title = subject(world);
        open_menu(world, &title)
    });
    steps.surface_step("\"(This evening)\" is not offered", |world, c, _| {
        let offered: Vec<String> = world
            .texts()
            .into_iter()
            .filter(|line| line.starts_with(c[0].as_str()))
            .collect();
        expect!(
            entry(world, "snooze:custom").is_some() && offered.is_empty(),
            "the menu says: {}",
            screen(world)
        );
        Ok(())
    });
    steps.surface_step(
        "only one choice wakes the thread on (\\w+day) at (\\d+):(\\d+)",
        |world, c, _| {
            let wake = next_on(world, &c[0], &c[1], &c[2])?.timestamp_millis();
            let presets = snooze_presets(world.engine());
            expect!(
                entry(world, "snooze:custom").is_some(),
                "no snooze choice is shown: {}",
                screen(world)
            );
            let waking = presets
                .iter()
                .filter(|preset| entry(world, &format!("snooze:{}", preset.id)).is_some())
                .filter(|preset| {
                    DateTime::parse_from_rfc3339(&preset.snoozed_until)
                        .is_ok_and(|at| at.timestamp_millis() == wake)
                })
                .count();
            expect!(waking == 1, "{waking} choices wake then: {}", screen(world));
            Ok(())
        },
    );

    // The user's own options, named in the sheet for when they wake.
    steps.surface_step(&format!("the choice reads {Q}"), |world, c, _| {
        let choice = snooze_options::id(&the_choice(world)?);
        let Some(item) = entry(world, &format!("snooze:{choice}")) else {
            fail!("{choice} is not offered: {}", screen(world));
        };
        let label = text(&data_of(world, item, "modelData")["label"]);
        expect!(
            label.starts_with(&format!("{} (", c[0])),
            "the sheet shows {choice} as \"{label}\""
        );
        Ok(())
    });
    steps.surface_step("the choice is not offered", |world, _, _| {
        let choice = snooze_options::id(&the_choice(world)?);
        expect!(
            entry(world, "snooze:custom").is_some()
                && entry(world, &format!("snooze:{choice}")).is_none(),
            "the sheet says: {}",
            screen(world)
        );
        Ok(())
    });
    steps.surface_step(
        "only one choice wakes the thread at (\\d+):(\\d+)",
        |world, c, _| {
            let time =
                NaiveTime::from_hms_opt(c[0].parse().unwrap_or(99), c[1].parse().unwrap_or(99), 0)
                    .unwrap_or_default();
            let wake = Utc
                .from_utc_datetime(&world.now().date_naive().and_time(time))
                .timestamp_millis();
            let presets = snooze_presets(world.engine());
            expect!(
                entry(world, "snooze:custom").is_some()
                    && presets
                        .iter()
                        .all(|preset| entry(world, &format!("snooze:{}", preset.id)).is_some()),
                "the sheet does not show every choice: {}",
                screen(world)
            );
            let waking = presets
                .iter()
                .filter(|preset| {
                    DateTime::parse_from_rfc3339(&preset.snoozed_until)
                        .is_ok_and(|at| at.timestamp_millis() == wake)
                })
                .count();
            expect!(waking == 1, "{waking} choices wake then: {}", screen(world));
            Ok(())
        },
    );

    // A time of the user's own.
    steps.surface_step(
        &format!("the user snoozes {Q} for a custom (45 minutes|2 days|date of Friday 08:30)"),
        |world, c, _| {
            world.part::<Snoozed>().0 = c[0].clone();
            ask_custom(world, &c[0])?;
            if c[1].starts_with("date of") {
                let friday = next_on(world, "Friday", "8", "30")?;
                choose_date(world, &friday.date_naive().to_string(), "08:30")?;
            } else {
                let (amount, unit) = c[1].split_once(' ').unwrap_or_default();
                choose_duration(world, amount, unit)?;
            }
            finger(world, "customSnoozeAccept")?;
            world.sync()?;
            world.wait_until(
                |world| world.find("customSnoozeAccept").is_none(),
                |world| format!("the dialog to close; it says: {}", screen(world)),
            )
        },
    );
    steps.surface_step(
        &format!("the user tries to snooze {Q} until (Tuesday 09:00|an unreadable date|a time skipped by a daylight saving change)"),
        |world, c, _| {
            world.part::<Snoozed>().0 = c[0].clone();
            let (date, time) = match c[1].as_str() {
                // The day before the scenario's Wednesday.
                "Tuesday 09:00" => {
                    let day = world.now().date_naive().pred_opt().unwrap_or_default();
                    (day.to_string(), "09:00")
                }
                "an unreadable date" => ("next friday".to_owned(), "09:00"),
                // New York's clocks go from 02:00 to 03:00 on 14 March 2027.
                _ => {
                    let Some(zone) = Zone::named("America/New_York") else {
                        fail!("the platform has no zone database");
                    };
                    set_time_zone(world.engine(), Some(zone));
                    ("2027-03-14".to_owned(), "02:30")
                }
            };
            ask_custom(world, &c[0])?;
            choose_date(world, &date, time)?;
            finger(world, "customSnoozeAccept")?;
            world.sync()
        },
    );
    steps.surface_step("the snooze is refused", |world, _, _| {
        world.sync()?;
        let said = world
            .find("customSnoozeError")
            .map(|label| world.text_of(label, "text"))
            .unwrap_or_default();
        expect!(
            said == "Choose a valid date and time in the future.",
            "the dialog says \"{said}\"; the screen says: {}",
            screen(world)
        );
        expect!(
            !world
                .mc
                .commands
                .iter()
                .any(|command| text(&command["type"]) == "thread.snooze"),
            "the MC has {}",
            world.describe_commands()
        );
        Ok(())
    });

    // A thread that waits on the user.
    steps.surface_step(&format!("the user tries to snooze {Q}"), |world, c, _| {
        world.part::<Snoozed>().0 = c[0].clone();
        open_menu(world, &c[0])
    });
    steps.surface_step("snoozing is unavailable", |world, _, _| {
        let choices: Vec<_> = snooze_presets(world.engine())
            .iter()
            .map(|preset| preset.id.clone())
            .chain(["custom".to_owned()])
            .filter_map(|id| Some((id.clone(), entry(world, &format!("snooze:{id}"))?)))
            .collect();
        let usable: Vec<&str> = choices
            .iter()
            .filter(|(_, item)| world.flag(*item, "enabled"))
            .map(|(id, _)| id.as_str())
            .collect();
        expect!(
            (entry(world, "snooze").is_some() || !choices.is_empty()) && usable.is_empty(),
            "the menu offers {usable:?}: {}",
            screen(world)
        );
        Ok(())
    });

    // What the list says afterwards.
    steps.surface_step(&format!("{Q} is snoozed"), |world, c, _| {
        if !world.checking {
            let key = key_of(world, &c[0])?;
            let now = world.now();
            let iso = |at: DateTime<Utc>| at.to_rfc3339_opts(SecondsFormat::Millis, true);
            let id = crate::steps::thread_menu::id_in(&key).to_owned();
            return update_row(world, &id, |row| {
                row.insert("snoozedUntil".into(), json!(iso(now + Duration::days(1))));
                row.insert("snoozedAt".into(), json!(iso(now - Duration::seconds(60))));
            });
        }
        let label = row_says(world, &c[0], "wakeLabel")?;
        expect!(!label.is_empty(), "no wake time: {}", screen(world));
        Ok(())
    });
    steps.surface_step("it is marked as woke", |world, _, _| {
        let title = subject(world);
        row(world, &title)?;
        world.wait_until(
            |world| {
                let Some(item) = crate::phone::thread_menu_touch::row_now(world, &title) else {
                    return false;
                };
                let row = crate::phone::thread::data_of(world, item, "item");
                // Waiting on the user, or a failed run, is said before the
                // wake: the row carries both and draws the more urgent one.
                row["wokeAt"].is_string()
                    && (world.find("wokeDismiss").is_some()
                        || ["approval", "input", "failed"]
                            .contains(&row["state"].as_str().unwrap_or_default()))
            },
            |world| format!("the woke marker; the screen says: {}", screen(world)),
        )
    });
    steps.surface_step(
        &format!("{Q} returns to the active threads"),
        |world, c, _| {
            world.sync()?;
            let title = c[0].clone();
            world.wait_until(
                |world| {
                    crate::phone::thread_menu_touch::row_now(world, &title).is_none_or(|item| {
                        let row = crate::phone::thread::data_of(world, item, "item");
                        text(&row["wakeLabel"]).is_empty()
                    })
                },
                |world| format!("{title} to wake; the screen says: {}", screen(world)),
            )?;
            // Its row is in the list without a shelf to unfold.
            row(world, &title)?;
            world.wait_until(
                |world| crate::phone::thread_menu_touch::row_now(world, &title).is_some(),
                |world| format!("{title} listed; the screen says: {}", screen(world)),
            )
        },
    );
    steps.surface_step(
        &format!("{Q} is no longer marked as woke"),
        |world, c, _| {
            row(world, &c[0])?;
            world.sync()?;
            world.wait_until(
                |world| world.find("wokeDismiss").is_none(),
                |world| format!("the woke marker to go: {}", screen(world)),
            )
        },
    );
    steps.surface_step(&format!("{Q} stays active"), |world, c, _| {
        world.sync()?;
        let label = row_says(world, &c[0], "wakeLabel")?;
        expect!(label.is_empty(), "the row says {label}");
        Ok(())
    });
    steps.surface_step(
        "the user is told \"(Failed to snooze thread)\"",
        |world, c, _| toast(world, &c[0]),
    );
    steps.surface_step("the next thread in the list opens", |world, _, _| {
        let snoozed = subject(world);
        world.wait_until(
            |world| {
                let open = shown_thread(world);
                !open.is_empty() && open != snoozed
            },
            |world| format!("another thread to open: {}", screen(world)),
        )
    });
    steps.surface_step("the user can undo the snooze", |world, _, _| {
        let snoozed = subject(world);
        toast_action(world, "Undo")?;
        sent(world, "thread.unsnooze", |_| true)?;
        let label = row_says(world, &snoozed, "wakeLabel")?;
        expect!(label.is_empty(), "the row still says {label}");
        Ok(())
    });
}
