//! The user's own snooze options (features/threads/snooze.feature, upstream
//! #26208): Settings → Snooze options (the `snoozeOptions` controller) writes
//! them to the MC, and the snooze menu offers them, named for when they wake;
//! the last one is kept.

use chrono::{DateTime, NaiveTime, TimeZone, Utc};
use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::sidebar::snooze_presets;
use hal_c2_shell::controllers::snooze_options::{LAST, full};
use hal_c2_shell::sidebar_model::snooze_options::{self, SnoozeOption};
use serde_json::{Value, json};

use super::settings::{fake_config, save_elsewhere};
use super::thread_menu::key_of;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

#[derive(Default)]
struct OptionsScene {
    /// The thread whose snooze choices the scenario opened.
    thread: String,
    /// The options the scenario set, in the order it named them.
    set: Vec<SnoozeOption>,
    /// The option the scenario added to the defaults ("the choice").
    choice: Option<SnoozeOption>,
    /// The MC's settings writes before the scenario's change.
    writes_before: usize,
}

fn scene(world: &mut World) -> &mut OptionsScene {
    world.part::<OptionsScene>()
}

fn page(world: &World) -> Value {
    world.state("snoozeOptions")
}

fn labels(world: &World) -> Vec<String> {
    page(world)["options"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|row| text(&row["label"]))
        .collect()
}

fn labels_of(options: &[SnoozeOption]) -> Vec<String> {
    options.iter().map(snooze_options::label).collect()
}

/// What the MC holds as the environment's snooze options, if it holds any.
fn held_by_mc(world: &mut World) -> Option<Value> {
    fake_config(&mut world.mc)
        .settings
        .get("snoozeOptions")
        .cloned()
}

fn wait_settings(world: &mut World) -> Outcome {
    world.sync()?;
    world.wait_for("the shell to read the settings", |w| {
        Settings::of(w.engine()).ready() && page(w)["ready"] == json!(true)
    })
}

/// Does `action` on the settings page and waits until the page lists `after`
/// with nothing left to save.
fn change(world: &mut World, action: &str, payload: Value, after: &[SnoozeOption]) -> Outcome {
    world.dispatch(action, payload)?;
    let expected = labels_of(after);
    let waited = world.wait_for("the snooze options to be saved", |w| {
        page(w)["busy"] == json!(false) && labels(w) == expected
    });
    if waited.is_err() {
        fail!(
            "after {action} the page is {}, not {}",
            show(&page(world)),
            expected.join(", ")
        );
    }
    expect!(
        page(world)["error"] == json!(false),
        "after {action} the page is {}",
        show(&page(world))
    );
    Ok(())
}

fn open_choices(world: &mut World, key: &str) -> Outcome {
    world.sync()?;
    world.dispatch("thread.snoozeMenu", json!({"key": key, "x": 200, "y": 120}))?;
    expect!(world.state("menu").is_object(), "no snooze menu opened");
    Ok(())
}

/// The snooze menu's choices, less "Custom…": (id, label).
fn offered(world: &World) -> Vec<(String, String)> {
    world.state("menu")["items"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|item| (text(&item["id"]), text(&item["label"])))
        .filter(|(id, _)| id != "snooze:custom")
        .collect()
}

fn menu_ids(world: &World) -> Vec<String> {
    offered(world).into_iter().map(|(id, _)| id).collect()
}

fn ids_of(options: &[&str]) -> Vec<String> {
    options.iter().map(|id| format!("snooze:{id}")).collect()
}

pub fn the_choice(world: &mut World) -> Outcome<SnoozeOption> {
    match scene(world).choice.clone() {
        Some(choice) => Ok(choice),
        None => fail!("the scenario added no snooze option"),
    }
}

/// `hour`:`minute` today, in the scenarios' zone (UTC, as World pins it).
fn today_at(world: &World, hour: u32, minute: u32) -> DateTime<Utc> {
    let time = NaiveTime::from_hms_opt(hour, minute, 0).unwrap_or_default();
    Utc.from_utc_datetime(&world.now().date_naive().and_time(time))
}

fn parse(text: &str) -> Outcome<SnoozeOption> {
    match snooze_options::parse(text) {
        Some(option) => Ok(option),
        None => fail!("\"{text}\" is not a snooze option"),
    }
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the user sets the snooze options to {Q}, {Q} and {Q}"),
        |world, c, _| {
            let wanted = c[..3]
                .iter()
                .map(|t| parse(t))
                .collect::<Outcome<Vec<_>>>()?;
            wait_settings(world)?;
            // Settings → Snooze options: each row changed to one of the
            // three, then the rest removed.
            let mut list = snooze_options::read(held_by_mc(world).as_ref());
            for (index, option) in wanted.iter().enumerate() {
                if index < list.len() {
                    world.dispatch("snoozeOptions.edit", json!({"index": index}))?;
                    expect!(
                        page(world)["editing"] == json!(index),
                        "the page is {}",
                        show(&page(world))
                    );
                    list[index] = option.clone();
                } else {
                    world.dispatch("snoozeOptions.add", json!({}))?;
                    list.push(option.clone());
                }
                let label = snooze_options::label(option);
                change(world, "snoozeOptions.submit", json!({"text": label}), &list)?;
            }
            while list.len() > wanted.len() {
                let last = list.len() - 1;
                list.pop();
                change(world, "snoozeOptions.remove", json!({"index": last}), &list)?;
            }
            let written: Vec<Value> = wanted.iter().map(snooze_options::to_json).collect();
            let held = held_by_mc(world);
            expect!(
                held == Some(Value::Array(written)),
                "the MC holds {}",
                show(&held.unwrap_or(Value::Null))
            );
            scene(world).set = wanted;
            Ok(())
        },
    );
    steps.step(
        &format!("the user opens the snooze choices for {Q} on any device"),
        |world, c, _| {
            let key = key_of(world, &c[0])?;
            scene(world).thread = key.clone();
            open_choices(world, &key)
        },
    );
    steps.step(
        "the choices offered are exactly those three, soonest first",
        |world, _, _| {
            // Wednesday 10:00: in 2 hours, tomorrow at 21:00, then Monday.
            let set = scene(world).set.clone();
            expect!(set.len() == 3, "the scenario set {} options", set.len());
            let ids = menu_ids(world);
            let expected = ids_of(&["after:120", "at:tomorrow:21:00", "at:monday:18:00"]);
            expect!(
                ids == expected,
                "the choices are {}",
                show(&json!(offered(world)))
            );
            let names: Vec<String> = offered(world).into_iter().map(|(_, label)| label).collect();
            let starts = ["In 2 hours (", "Tomorrow (", "Next week ("];
            expect!(
                names
                    .iter()
                    .zip(starts)
                    .all(|(name, start)| name.starts_with(start)),
                "the choices read {}",
                names.join(", ")
            );
            Ok(())
        },
    );
    steps.step("the user resets the snooze options", |world, _, _| {
        wait_settings(world)?;
        change(
            world,
            "snoozeOptions.reset",
            json!({}),
            &snooze_options::defaults(),
        )?;
        expect!(
            text(&page(world)["status"]) == "Snooze options reset to the defaults.",
            "the page is {}",
            show(&page(world))
        );
        let held = held_by_mc(world);
        expect!(
            held.is_none(),
            "the MC still holds {}",
            show(&held.unwrap_or(Value::Null))
        );
        Ok(())
    });
    steps.step(
        "the five default choices are offered again",
        |world, _, _| {
            let key = scene(world).thread.clone();
            open_choices(world, &key)?;
            let expected = ids_of(&[
                "after:60",
                "after:180",
                "at:today:18:00",
                "at:tomorrow:09:00",
                "at:monday:09:00",
            ]);
            expect!(
                menu_ids(world) == expected,
                "the choices are {}",
                show(&json!(offered(world)))
            );
            Ok(())
        },
    );

    steps.step("the user has 8 snooze options", |world, _, _| {
        wait_settings(world)?;
        let options: Vec<Value> = (1..=8)
            .map(|hours| {
                snooze_options::to_json(&SnoozeOption::After {
                    minutes: hours * 60,
                })
            })
            .collect();
        save_elsewhere(&mut world.mc, "snoozeOptions", Value::Array(options), false);
        world.wait_for("the page to list 8 snooze options", |w| {
            page(w)["count"] == json!(8)
        })?;
        Ok(())
    });
    steps.step(
        "the user tries to add another snooze option",
        |world, _, _| {
            let writes = fake_config(&mut world.mc).writes.len();
            scene(world).writes_before = writes;
            world.dispatch("snoozeOptions.add", json!({}))
        },
    );
    steps.step("the option is not added", |world, _, _| {
        world.sync()?;
        let page = page(world);
        // Refused before anything is asked.
        expect!(
            page["adding"] == json!(false) && page["editing"] == json!(-1),
            "the page asks for an option: {}",
            show(&page)
        );
        expect!(
            page["error"] == json!(true) && text(&page["status"]) == full(),
            "the page says {}",
            show(&page["status"])
        );
        expect!(page["count"] == json!(8), "the page is {}", show(&page));
        let before = scene(world).writes_before;
        let writes = fake_config(&mut world.mc).writes.len();
        expect!(
            writes == before,
            "{} settings writes went to the MC",
            writes - before
        );
        Ok(())
    });

    steps.step(&format!("the only snooze option is {Q}"), |world, c, _| {
        let option = parse(&c[0])?;
        wait_settings(world)?;
        let value = json!([snooze_options::to_json(&option)]);
        save_elsewhere(&mut world.mc, "snoozeOptions", value, false);
        let expected = labels_of(std::slice::from_ref(&option));
        world.wait_for("the page to list the one snooze option", |w| {
            labels(w) == expected
        })?;
        scene(world).set = vec![option];
        Ok(())
    });
    steps.step(
        &format!("the user removes the snooze option {Q}"),
        |world, c, _| {
            let Some(index) = labels(world).iter().position(|label| *label == c[0]) else {
                fail!("the page is {}", show(&page(world)));
            };
            let writes = fake_config(&mut world.mc).writes.len();
            scene(world).writes_before = writes;
            world.dispatch("snoozeOptions.remove", json!({"index": index}))
        },
    );
    steps.step(
        "the user is told at least one snooze option must be kept",
        |world, _, _| {
            world.sync()?;
            let page = page(world);
            expect!(
                page["error"] == json!(true) && text(&page["status"]) == LAST,
                "the page says {}",
                show(&page["status"])
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is still the only snooze option"),
        |world, c, _| {
            let option = parse(&c[0])?;
            world.sync()?;
            expect!(
                labels(world) == [c[0].clone()],
                "the page is {}",
                show(&page(world))
            );
            let before = scene(world).writes_before;
            let writes = fake_config(&mut world.mc).writes.len();
            expect!(
                writes == before,
                "{} settings writes went to the MC",
                writes - before
            );
            let held = held_by_mc(world);
            expect!(
                held == Some(json!([snooze_options::to_json(&option)])),
                "the MC holds {}",
                show(&held.unwrap_or(Value::Null))
            );
            Ok(())
        },
    );

    steps.step(&format!("the snooze options include {Q}"), |world, c, _| {
        let option = parse(&c[0])?;
        wait_settings(world)?;
        let mut options = snooze_options::defaults();
        options.push(option.clone());
        let value = Value::Array(options.iter().map(snooze_options::to_json).collect());
        save_elsewhere(&mut world.mc, "snoozeOptions", value, false);
        let expected = labels_of(&options);
        world.wait_for("the shell to read the snooze options", |w| {
            labels(w) == expected
        })?;
        scene(world).choice = Some(option);
        Ok(())
    });
    steps.step(&format!("the choice reads {Q}"), |world, c, _| {
        let id = snooze_options::id(&the_choice(world)?);
        let presets = snooze_presets(world.engine());
        let Some(preset) = presets.iter().find(|preset| preset.id == id) else {
            fail!("{id} is not offered: {}", show(&json!(offered(world))));
        };
        expect!(preset.label == c[0], "{id} reads \"{}\"", preset.label);
        let item = format!("snooze:{id}");
        let shown = offered(world)
            .into_iter()
            .find(|(offered, _)| *offered == item)
            .map(|(_, label)| label)
            .unwrap_or_default();
        expect!(
            shown.starts_with(&format!("{} (", c[0])),
            "the menu shows {id} as \"{shown}\""
        );
        Ok(())
    });
    steps.step("the choice is not offered", |world, _, _| {
        let item = format!("snooze:{}", snooze_options::id(&the_choice(world)?));
        expect!(
            !menu_ids(world).contains(&item),
            "{item} is offered: {}",
            show(&json!(offered(world)))
        );
        Ok(())
    });
    steps.step(
        "only one choice wakes the thread at (\\d+):(\\d+)",
        |world, c, _| {
            let wake = today_at(
                world,
                c[0].parse().unwrap_or(99),
                c[1].parse().unwrap_or(99),
            );
            let presets = snooze_presets(world.engine());
            let ids = menu_ids(world);
            let expected: Vec<String> = presets
                .iter()
                .map(|preset| format!("snooze:{}", preset.id))
                .collect();
            expect!(
                ids == expected,
                "the menu is {}",
                show(&json!(offered(world)))
            );
            let waking = presets
                .iter()
                .filter(|preset| {
                    DateTime::parse_from_rfc3339(&preset.snoozed_until)
                        .is_ok_and(|until| until.timestamp_millis() == wake.timestamp_millis())
                })
                .count();
            expect!(
                waking == 1,
                "{waking} choices wake the thread then: {}",
                show(&json!(offered(world)))
            );
            Ok(())
        },
    );
}
