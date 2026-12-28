//! composer/model-and-mode.feature's actions by touch. The shared steps
//! drive the composer's controller; these use the model control, its stars
//! and permissions, the effort chip, the send button and the phone's own
//! way into a thread or a new one.

use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::composer::{
    composer, menu_row, pick_in_sheet, screen_texts, set_option, type_message,
};
use crate::phone::thread::{editor, open_thread};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::composer_defaults::set_second_default;
use crate::steps::composer_picker::offer_named;
use crate::steps::composer_selection_revision::{expect_on, instance_for, shows_off_account};
use crate::steps::model;
use crate::steps::stream::PROJECT;
use crate::world::World;
use crate::{expect, fail};

const FEATURE: &str = "composer/model-and-mode.feature";

/// The model the user starred (a World part).
#[derive(Default)]
struct Starred(String);

fn ours(world: &mut World) -> bool {
    world.part::<Scenario>().file == FEATURE
}

fn listed(world: &World, slug: &str) -> Outcome<String> {
    let instances = world.state("modelPicker")["instances"].clone();
    for instance in instances.as_array().into_iter().flatten() {
        if instance["models"]
            .as_array()
            .is_some_and(|models| models.iter().any(|m| m["slug"] == slug))
        {
            return Ok(text(&instance["instanceId"]));
        }
    }
    fail!("no provider offers {slug}")
}

/// The model button and the access chip read what the composer holds, which
/// is what the scenario's `Then` reads.
fn chips_follow(world: &mut World) -> Outcome {
    editor(world)?;
    world.wait_until(
        |w| {
            let shown = composer(w);
            let Some(picker) = w.find("modelPicker") else {
                return false;
            };
            let chosen = w.state("modelPicker")["instances"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|i| i["instanceId"] == shown["selectedInstanceId"])
                .flat_map(|i| i["models"].as_array().cloned().unwrap_or_default())
                .find(|m| m["slug"] == shown["selectedModel"]);
            let model_shown = chosen
                .as_ref()
                .is_none_or(|m| w.text_of(picker, "triggerFullTitle") == text(&m["name"]));
            let access = shown["runtimeModes"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|mode| mode["value"] == shown["runtimeMode"])
                .map(|mode| text(&mode["label"]));
            let access_shown = match (w.find("runtimeModePicker"), access) {
                (Some(chip), Some(label)) => w.text_of(chip, "displayText") == label,
                _ => true,
            };
            model_shown && access_shown
        },
        |w| {
            format!(
                "the composer's chips to follow it; the screen says: {}",
                screen_texts(w)
            )
        },
    )
}

/// The model button names `slug`, as the phone draws it.
pub(crate) fn button_reads(world: &mut World, slug: &str) -> Outcome {
    editor(world)?;
    let slug = slug.to_owned();
    let wanted = slug.clone();
    world.wait_until(
        move |w| {
            let name = w.state("modelPicker")["instances"]
                .as_array()
                .into_iter()
                .flatten()
                .flat_map(|i| i["models"].as_array().cloned().unwrap_or_default())
                .find(|m| m["slug"] == wanted.as_str())
                .map_or_else(|| wanted.clone(), |m| text(&m["name"]));
            w.find("modelPicker")
                .is_some_and(|picker| w.text_of(picker, "triggerFullTitle") == name)
        },
        move |w| {
            format!(
                "the model button to name {slug}; the screen says: {}",
                screen_texts(w)
            )
        },
    )
}

/// The phone's own back, until the home screen shows.
fn back_home(world: &mut World) -> Outcome {
    for _ in 0..4 {
        if world.state("route")["kind"] == "home" {
            break;
        }
        world.back()?;
        world.sync()?;
    }
    world.wait_until(
        |w| w.state("route")["kind"] == "home",
        |w| format!("the home screen; the screen says: {}", screen_texts(w)),
    )
}

/// The home screen's new thread button.
fn new_thread(world: &mut World) -> Outcome {
    back_home(world)?;
    world.wait_until(
        |w| w.find("newThread").is_some(),
        |w| format!("the new thread button; {}", screen_texts(w)),
    )?;
    world.touch("newThread")?;
    world.wait_until(
        |w| w.state("route")["kind"] == "draft",
        |w| format!("a draft; the route is {}", w.state("route")),
    )?;
    world.draft_id = text(&world.state("route")["draftId"]);
    world.wait_until(
        |w| composer(w)["target"] == json!(w.draft_id),
        |w| format!("the composer on the draft; it is {}", composer(w)),
    )?;
    chips_follow(world)
}

/// The thread the composer is on, left by the phone's back and opened from
/// the list again.
fn reopen(world: &mut World, title: &str) -> Outcome {
    back_home(world)?;
    open_thread(world, title)?;
    editor(world).map(drop)
}

fn title_of(world: &World, key: &str) -> Outcome<String> {
    let id = key.rsplit(':').next().unwrap_or(key);
    match world.mc.threads.get(id) {
        Some(row) => Ok(text(&row["title"])),
        None => fail!("no thread {id}"),
    }
}

/// Types `words` and touches the send button.
pub(crate) fn send(world: &mut World, words: &str) -> Outcome {
    type_message(world, words)?;
    world.touch("primaryAction")?;
    world.sync()
}

pub(crate) fn open_control(world: &mut World) -> Outcome {
    editor(world)?;
    world.touch("modelPicker")?;
    world.wait_until(
        |w| w.find("modelPickerPermissions").is_some(),
        |w| format!("the model control; the screen says: {}", screen_texts(w)),
    )
}

pub(crate) fn close_control(world: &mut World) -> Outcome {
    world.back()?;
    world.wait_until(
        |w| w.find("modelPickerPermissions").is_none(),
        |_| "the model control to close".into(),
    )
}

/// The rows of the model control under `instance`'s rail button.
fn show_rail(world: &mut World, instance: &str) -> Outcome {
    let rail = format!("modelPickerProvider:{instance}");
    world.wait_until(
        |w| w.find(&rail).is_some(),
        |w| format!("{rail}; the screen says: {}", screen_texts(w)),
    )?;
    world.touch(&rail)?;
    world.sync()
}

/// The user touches the star of `slug` in the model control.
fn touch_star(world: &mut World, slug: &str) -> Outcome {
    let instance = listed(world, slug)?;
    open_control(world)?;
    show_rail(world, &instance)?;
    let star = format!("modelPickerFavorite:{instance}:{slug}");
    world.wait_until(
        |w| w.find(&star).is_some(),
        |w| format!("{star}; the screen says: {}", screen_texts(w)),
    )?;
    world.touch(&star)?;
    world.sync()?;
    close_control(world)
}

/// Whether the control's favourites list has `slug`, once it says `wanted`.
fn among_favourites(world: &mut World, slug: &str, wanted: bool) -> Outcome {
    let instance = listed(world, slug)?;
    open_control(world)?;
    show_rail(world, "favorites")?;
    let row = format!("modelPickerRow:{instance}:{slug}");
    world.wait_until(
        |w| w.find(&row).is_some() == wanted,
        |w| {
            format!(
                "{slug} listed among the favourites to be {wanted}; the screen says: {}",
                screen_texts(w)
            )
        },
    )?;
    close_control(world)
}

fn choose_access(world: &mut World, label: &str) -> Outcome {
    open_control(world)?;
    world.touch("modelPickerPermissions")?;
    world.wait_until(
        |w| menu_row(w, label).is_some(),
        |w| format!("{label}; the screen says: {}", screen_texts(w)),
    )?;
    let Some(row) = menu_row(world, label) else {
        fail!("{label} is not offered");
    };
    let before = world.mc.commands.len();
    world.touch_item(row)?;
    let label = label.to_owned();
    world.wait_until(
        |w| {
            w.mc.commands[before.min(w.mc.commands.len())..]
                .iter()
                .any(|c| c["type"] == "thread.runtime-mode.set")
        },
        |w| format!("{label} to be sent; the MC has {}", w.describe_commands()),
    )?;
    world.sync()?;
    close_control(world)?;
    chips_follow(world)
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(&format!("the draft is on {Q}"), |world, c, _| {
        expect_on(world, "claudeAgent", &c[0])?;
        if ours(world) {
            button_reads(world, &c[0])?;
        }
        Ok(())
    });
    steps.surface_step(&format!("the composer still shows {Q}"), |world, c, _| {
        world.sync()?;
        expect_on(world, instance_for(&c[0]), &c[0])?;
        button_reads(world, &c[0])
    });
    steps.surface_step(
        &format!("the composer shows {Q} on {Q}, which cannot run a turn now"),
        |world, c, _| {
            shows_off_account(world, &c[0], &c[1])?;
            button_reads(world, &c[0])
        },
    );
    steps.surface_step(&format!("the user chooses the model {Q}"), |world, c, _| {
        let instance = listed(world, &c[0])?;
        pick_in_sheet(world, &instance, &c[0])
    });
    steps.surface_step(
        &format!("the user chooses the (\\w+) model {Q}"),
        |world, c, _| {
            let (instance, slug) = offer_named(world, &c[0], &c[1])?;
            editor(world)?;
            pick_in_sheet(world, &instance, &slug)
        },
    );
    steps.surface_step(
        &format!("the user marks {Q} as a favourite"),
        |world, c, _| {
            world.part::<Starred>().0 = c[0].clone();
            touch_star(world, &c[0])
        },
    );
    steps.surface_step("the user removes it from the favourites", |world, _, _| {
        let slug = world.part::<Starred>().0.clone();
        touch_star(world, &slug)
    });
    steps.surface_step(
        &format!("{Q} is listed among the favourites"),
        |world, c, _| among_favourites(world, &c[0], true),
    );
    steps.surface_step(
        "it is no longer listed among the favourites",
        |world, _, _| {
            let slug = world.part::<Starred>().0.clone();
            among_favourites(world, &slug, false)
        },
    );
    steps.surface_step(
        "the user changes the thread's access to (.+)",
        |world, c, _| choose_access(world, &c[0]),
    );
    steps.surface_step(&format!("the user sends {Q}"), |world, c, _| {
        if ours(world) || world.part::<Scenario>().file == "mobile/composer.feature" {
            return send(world, &c[0]);
        }
        crate::steps::composer::submit_composed(world, &c[0])
    });
    steps.surface_step(
        &format!("the user sends {Q} without picking a model"),
        |world, c, _| {
            send(world, &c[0])?;
            world.wait_until(
                |w| {
                    w.mc.commands
                        .iter()
                        .any(|c| c["type"] == "message.dispatch")
                },
                |w| format!("the message; the MC has {}", w.describe_commands()),
            )
        },
    );
    steps.surface_step("the user returns to the thread here", |world, _, _| {
        let here = title_of(world, crate::steps::stream::THREAD)?;
        let other = model::other_thread(world)?;
        let other = title_of(world, &other)?;
        reopen(world, &other)?;
        reopen(world, &here)
    });
    steps.surface_step(
        &format!("the user reopens {Q} and sends a follow-up without touching the picker"),
        |world, _, _| {
            let title = title_of(world, crate::steps::stream::THREAD)?;
            reopen(world, &title)?;
            // Every model here defaults to medium.
            world.wait_until(
                |w| model::effort_value(w) == "medium",
                |w| format!("medium effort; the composer shows {}", composer(w)),
            )?;
            let before = world.mc.commands.len();
            send(world, "next turn")?;
            world.wait_until(
                |w| {
                    w.mc.commands[before.min(w.mc.commands.len())..]
                        .iter()
                        .any(|c| c["type"] == "message.dispatch")
                },
                |w| format!("the message; the MC has {}", w.describe_commands()),
            )?;
            let commands = world.mc.commands[before..].to_vec();
            model::note_sent(world, &commands);
            Ok(())
        },
    );
    steps.surface_step("the user opens the thread", |world, _, _| {
        if !ours(world) {
            let key = format!(
                "{}:{}",
                world.mc.environment_id,
                crate::steps::stream::THREAD
            );
            return crate::steps::stream::look(world, &key, false);
        }
        let title = title_of(world, crate::steps::stream::THREAD)?;
        reopen(world, &title)?;
        chips_follow(world)
    });
    // Other files say the first two too, with what their scenarios set up:
    // theirs stay the shared steps.
    steps.surface_step("the user starts a new thread", |world, _, _| {
        if ours(world) {
            return new_thread(world);
        }
        world.start_new_thread(json!({}))
    });
    steps.surface_step(
        "the user starts a new thread in the project",
        |world, _, _| {
            if ours(world) {
                return new_thread(world);
            }
            let key = world.project_key(PROJECT);
            world.start_new_thread(json!({"projectKey": key}))
        },
    );
    steps.surface_step("the user starts a new thread on Codex", |world, _, _| {
        new_thread(world)
    });
    steps.surface_step(
        &format!(
            "the user switches the draft to a second OpenCode instance {Q} without picking a model"
        ),
        |world, c, _| {
            set_second_default(world, &c[0]);
            new_thread(world)
        },
    );
    steps.surface_step(
        &format!("the user picks {Q} on {Q} at high effort and sends a message"),
        |world, c, _| {
            let (slug, instance): (String, Json) = (c[0].clone(), json!("codex_proxy"));
            let instance = text(&instance);
            expect!(
                listed(world, &slug)? == instance,
                "{slug} is not listed on {}",
                c[1]
            );
            editor(world)?;
            pick_in_sheet(world, &instance, &slug)?;
            set_option(
                world,
                "effortPicker",
                Some("High"),
                "reasoningEffort",
                json!("high"),
            )?;
            send(world, "through the proxy")
        },
    );
}
