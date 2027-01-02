//! composer/drafting-and-sending.feature's steps on the phone's thread
//! screen. The shared steps drive the composer's controller; with a thread
//! on screen these type in its field, touch its send control and read what
//! the screen shows. Without one they do as the shared steps do.

use ljos::item::{KeyEvent, key};
use serde_json::{Value, json};

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::composer::{composer, input_text, screen_texts};
use crate::phone::composer_permissions::open_codex_thread;
use crate::phone::composer_phone::visible_text_item;
use crate::phone::thread::{editor, have_thread, open_thread};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::context_references::{choose_offered, name_of};
use crate::steps::turn::switch_away_and_back;
use crate::world::World;
use crate::{expect, fail};

/// The feature files whose Background opens the thread on the phone.
const ON_THE_PHONE: &[&str] = &[
    "composer/drafting-and-sending.feature",
    "composer/context-references.feature",
    "composer/attachments.feature",
];

/// What thread B's field read while it was on screen (a World part).
#[derive(Default)]
struct OtherDraft(String);

/// The skill the menu's row was found to show (a World part).
#[derive(Default)]
pub(crate) struct OfferedRow(pub(crate) String);

/// Whether the phone draws the suggestion menu over the composer.
pub(crate) fn menu_drawn(world: &World) -> bool {
    world
        .find("suggestionsPopover")
        .is_some_and(|menu| world.flag(menu, "visible"))
}

pub(crate) fn suggestions(world: &World) -> Vec<Value> {
    composer(world)["suggestions"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

pub(crate) fn menu_said(world: &World) -> String {
    format!(
        "the menu is drawn: {}; the screen says: {}",
        menu_drawn(world),
        screen_texts(world)
    )
}

fn on_screen(world: &World) -> bool {
    world.is_open() && world.find("threadScreen").is_some()
}

/// The user writes `typed` over whatever the field holds.
fn write(world: &mut World, typed: &str) -> Outcome {
    let input = editor(world)?;
    world.touch_item(input)?;
    // A very long prompt arrives whole, as a paste does.
    if typed.len() > 500 {
        let engine = world.engine().clone();
        engine
            .write_by_name(input, "text", typed.into())
            .map_err(|e| crate::harness::Failure(format!("the field: {e:?}")))?;
    } else {
        expect!(
            input_text(world).is_empty(),
            "the composer already reads \"{}\"",
            input_text(world)
        );
        world.type_text(typed)?;
    }
    world.sync()
}

fn touch_send(world: &mut World) -> Outcome {
    world.touch("primaryAction")?;
    world.sync()
}

fn says(world: &mut World, wanted: &[&str]) -> Outcome {
    let wanted: Vec<String> = wanted.iter().map(|w| (*w).to_owned()).collect();
    let said = wanted.clone();
    world.wait_until(
        move |w| {
            let texts = w.texts();
            wanted
                .iter()
                .all(|wanted| texts.iter().any(|t| t == wanted))
        },
        move |w| format!("{said:?}; the screen says: {}", screen_texts(w)),
    )
}

fn open_named(world: &mut World, title: &str) -> Outcome {
    have_thread(world, title);
    // The phone's way out of a thread is its own back.
    world.back()?;
    open_thread(world, title)?;
    editor(world).map(drop)
}

/// The suggestion menu, read from what the phone draws. These files open the
/// thread on the phone, so there is no other composer to read.
fn register_menu(steps: &mut Steps) {
    steps.surface_step(&format!("the suggestion list says {Q}"), |world, c, _| {
        let wanted = c[0].clone();
        if !on_screen(world) {
            return world.wait_until(
                move |w| composer(w)["suggestionsEmptyText"] == json!(wanted),
                menu_said,
            );
        }
        world.wait_until(
            move |w| {
                menu_drawn(w)
                    && w.find("suggestionsEmpty").is_some_and(|row| {
                        w.flag(row, "visible") && w.text_of(row, "text") == wanted
                    })
            },
            menu_said,
        )
    });
    steps.surface_step("the skill menu opens", |world, _, _| {
        world.sync()?;
        world.wait_until(
            |w| {
                composer(w)["triggerKind"] == json!("skill")
                    && menu_drawn(w)
                    && suggestions(w)
                        .first()
                        .is_some_and(|first| visible_text_item(w, &text(&first["label"])).is_some())
            },
            menu_said,
        )
    });
    steps.surface_step("no skill menu opens", |world, _, _| {
        world.sync()?;
        expect!(!menu_drawn(world), "{}", menu_said(world));
        Ok(())
    });
    steps.surface_step(
        "no slash command or skill suggestions are offered",
        |world, _, _| {
            world.sync()?;
            expect!(!menu_drawn(world), "{}", menu_said(world));
            Ok(())
        },
    );
    steps.surface_step(&format!("the skill {Q} is offered"), |world, c, _| {
        let wanted = c[0].clone();
        let row = move |w: &World| {
            suggestions(w)
                .iter()
                .find(|item| text(&item["kind"]) == "skill" && name_of(item) == wanted)
                .map(|item| text(&item["label"]))
        };
        let found = row.clone();
        world.wait_until(
            move |w| menu_drawn(w) && found(w).is_some_and(|l| visible_text_item(w, &l).is_some()),
            menu_said,
        )?;
        world.part::<OfferedRow>().0 = row(world).unwrap_or_default();
        Ok(())
    });
    steps.surface_step("the user chooses it", |world, _, _| {
        let label = world.part::<OfferedRow>().0.clone();
        if label.is_empty() {
            return choose_offered(world);
        }
        let Some(row) = visible_text_item(world, &label) else {
            fail!("no row shows \"{label}\": {}", menu_said(world));
        };
        world.touch_item(row)?;
        world.sync()
    });
}

pub fn register(steps: &mut Steps) {
    register_menu(steps);
    // Enter is a hardware keyboard's, pressed in the phone's own field.
    steps.surface_step(
        &format!("pressing Enter sends the draft with {Q} as typed"),
        |world, c, _| {
            let field = editor(world)?;
            world.touch_item(field)?;
            world.key(&KeyEvent::press(key::RETURN))?;
            world.key(&KeyEvent::release(key::RETURN))?;
            world.wait_until(
                |w| {
                    w.mc.commands
                        .iter()
                        .any(|command| command["type"] == "message.dispatch")
                },
                |w| format!("a message to be sent; the MC has {}", w.describe_commands()),
            )?;
            let sent: Vec<String> = world
                .mc
                .commands
                .iter()
                .filter(|command| command["type"] == "message.dispatch")
                .map(|command| text(&command["text"]))
                .collect();
            expect!(sent == [c[0].clone()], "the agent received {sent:?}");
            Ok(())
        },
    );
    steps.surface_step("a project with an open thread", |world, _, _| {
        if ON_THE_PHONE.contains(&world.part::<Scenario>().file.as_str()) {
            // Some scenarios say it again after their Background did.
            if on_screen(world) {
                return Ok(());
            }
            open_codex_thread(world)?;
            // The paired shop brings a thread of its own, which "@" would
            // offer; these scenarios have the one thread.
            if world.part::<Scenario>().file == "composer/context-references.feature" {
                world.mc.threads.remove("tax-line");
                let gone = json!({"id": "tax-line", "deletedAt": "2026-09-23T10:00:00Z"});
                world.mc.send_row_of("tax-line", &gone, "thread");
                world.sync()?;
            }
            return Ok(());
        }
        crate::steps::turn::open_turn_thread(world)
    });
    steps.surface_step(&format!("the user has typed {Q}"), |world, c, _| {
        if on_screen(world) {
            return write(world, &c[0]);
        }
        crate::steps::turn::type_into(world, &c[0])
    });
    steps.surface_step("the user tries to send it", |world, _, _| {
        if on_screen(world) {
            return touch_send(world);
        }
        crate::steps::turn::submit_draft(world)
    });
    steps.surface_step(
        &format!("the user has typed {Q} in thread A"),
        |world, c, _| write(world, &c[0]),
    );
    steps.surface_step(
        "the user switch(?:es|ed) to thread B and back to thread A",
        |world, _, _| {
            // A queued edit's switch is the shared one (queue-and-steer).
            if !ON_THE_PHONE.contains(&world.part::<Scenario>().file.as_str()) {
                return switch_away_and_back(world);
            }
            open_named(world, "Other")?;
            let other = input_text(world);
            world.part::<OtherDraft>().0 = other;
            open_named(world, "Bug fix")
        },
    );
    steps.surface_step(&format!("thread A's draft reads {Q}"), |world, c, _| {
        let reads = input_text(world);
        expect!(reads == c[0], "the composer reads \"{reads}\"");
        Ok(())
    });
    steps.surface_step("thread B's draft is empty", |world, _, _| {
        let then = world.part::<OtherDraft>().0.clone();
        open_named(world, "Other")?;
        let now = input_text(world);
        expect!(
            then.is_empty() && now.is_empty(),
            "thread B's field read \"{then}\" and reads \"{now}\""
        );
        Ok(())
    });
    steps.surface_step("the user sends it before the MC answers", |world, _, _| {
        if on_screen(world) {
            world.mc.hold("answers");
            return touch_send(world);
        }
        crate::steps::turn::send_before_answers(world)
    });
    steps.surface_step(
        "the thread (no longer )?says the message is sending",
        |world, c, _| {
            let sending = c[0].is_empty();
            if !on_screen(world) {
                return crate::steps::turn::expect_send_busy(world, sending);
            }
            world.wait_until(
                move |w| w.texts().iter().any(|t| t == "Sending…") == sending,
                move |w| {
                    format!(
                        "Sending… to be {}on screen; it says: {}; the composer is {}",
                        if sending { "" } else { "not " },
                        screen_texts(w),
                        composer(w)
                    )
                },
            )
        },
    );
    steps.surface_step(
        "the user sends it and the MC rejects the message",
        |world, _, _| {
            world
                .mc
                .refusals
                .insert("message.dispatch".into(), "Provider unavailable".into());
            if on_screen(world) {
                return touch_send(world);
            }
            crate::steps::turn::submit_draft(world)?;
            world.sync()
        },
    );
    steps.surface_step(
        "the user is told the message was not sent because they are not connected",
        |world, _, _| {
            says(world, &["Not connected: message not sent"])?;
            expect!(
                world.mc.commands.is_empty(),
                "the MC has {}",
                world.describe_commands()
            );
            Ok(())
        },
    );
    steps.surface_step("the user sees why the send failed", |world, _, _| {
        says(world, &["Failed to send message", "Provider unavailable"])
    });
    steps.surface_step(&format!("the draft reads {Q} again"), |world, c, _| {
        let wanted = c[0].clone();
        world.wait_until(
            move |w| input_text(w) == wanted,
            |w| format!("the draft back; the composer reads \"{}\"", input_text(w)),
        )
    });
}
