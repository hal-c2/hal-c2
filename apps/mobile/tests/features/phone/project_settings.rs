//! The phone's Settings, Projects: opened from home's More, the project
//! picked and worked by touch, and read back from what the page and its
//! confirmation show and what the MC was sent.

use ljos::item::{KeyEvent, Modifiers, key};
use ljos::prelude::{ObjectId, Value as Js};
use serde_json::{Value, json};

use crate::harness::{Failure, Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::phone::notifications::open_settings_page;
use crate::phone::source_control::scroll_to;
use crate::phone::terminal::press;
use crate::steps::project::FakeProjects;
use crate::steps::project_settings::{HISTORY_CLEARED, override_of, sandbox_on_row};
use crate::world::World;
use crate::{expect, fail};

const PAGE: &str = "projectSettings";

/// The words of the tier a project's sandbox choice shows.
fn tier_label(tier: &str) -> &'static str {
    match tier {
        "os" | "on" => "OS sandbox",
        "microvm" => "MicroVM",
        _ => "Off",
    }
}

fn shows_tier(world: &mut World, project: &str, tier: &str) -> Outcome {
    let (project, label) = (project.to_owned(), tier_label(tier));
    let saved = if tier == "on" { "os" } else { tier }.to_owned();
    world.wait_until(
        |w| {
            control(w, "sandbox", "control")
                .is_some_and(|item| w.text_of(item, "displayText") == label)
                && override_of(w, &project, "agentSandbox") == saved.as_str()
        },
        |w| format!("the sandbox {label}; the screen says: {}", said(w)),
    )
}

fn hosts_offered(world: &World) -> bool {
    control(world, "allowedHosts", "control").is_some_and(|field| world.flag(field, "visible"))
}

/// What the composer's sandbox chip says, and why it cannot; None with no chip.
fn chip(world: &World) -> Option<(String, String)> {
    world
        .find("sandboxed")
        .map(|chip| (world.text_of(chip, "label"), world.text_of(chip, "reason")))
}

fn composer_shows(world: &mut World, wanted: Option<&str>) -> Outcome {
    world.open()?;
    world.wait_until(
        |w| w.find("composer").is_some() && chip(w).map(|(label, _)| label).as_deref() == wanted,
        |w| {
            format!(
                "the composer's sandbox chip to be {wanted:?}; it is {:?}, the screen says: {}",
                chip(w),
                said(w)
            )
        },
    )
}

fn said(world: &World) -> String {
    world.texts().join(" | ")
}

fn says(world: &World, words: &str) -> bool {
    world.texts().iter().any(|line| line.contains(words))
}

fn named(world: &World, item: ObjectId, name: &str) -> Option<ObjectId> {
    world.find_under(item, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "objectName")) == name
    })
}

/// The control `name` of the page's row `row`; the page's own for "".
fn control(world: &World, row: &str, name: &str) -> Option<ObjectId> {
    let mut item = world.find(PAGE)?;
    if !row.is_empty() {
        item = named(world, item, row)?;
    }
    named(world, item, name)
}

fn shown(world: &World, row: &str, name: &str) -> Option<String> {
    control(world, row, name).map(|item| world.text_of(item, "text"))
}

/// A tap on `name` in `row`, once the page offers it.
fn tap(world: &mut World, row: &str, name: &str) -> Outcome {
    world.wait_until(
        |w| {
            control(w, row, name)
                .is_some_and(|item| w.flag(item, "visible") && w.flag(item, "enabled"))
        },
        |w| format!("{row}'s {name} to be offered; the screen says: {}", said(w)),
    )?;
    let Some(item) = control(world, row, name) else {
        fail!("no {name} in {row}");
    };
    scroll_to(world, PAGE, item)?;
    world.touch_item(item)?;
    world.sync()
}

/// Picks `wanted` in the choice `name` of `row`.
fn choose(world: &mut World, row: &str, name: &str, wanted: &str) -> Outcome {
    tap(world, row, name)?;
    let Some(picker) = control(world, row, name) else {
        fail!("no {name} in {row}");
    };
    let Js::Object(popup) = world.read(picker, "popup") else {
        fail!("{row}'s choice has no list");
    };
    let found = |w: &World| match w.read(popup, "contentItem") {
        Js::Object(list) => w.find_under(list, |engine, item| {
            engine.to_js_string(&engine.read_by_name(item, "text")) == wanted
        }),
        _ => None,
    };
    world.wait_until(
        |w| w.flag(popup, "opened") && found(w).is_some(),
        |w| format!("{wanted} among the choices; the screen says: {}", said(w)),
    )?;
    let item = found(world).ok_or_else(|| Failure(format!("no {wanted}")))?;
    world.touch_item(item)?;
    world.sync()?;
    world.wait_until(
        |w| !w.flag(popup, "visible"),
        |w| format!("the list to close; the screen says: {}", said(w)),
    )
}

/// Settings, Projects, on `project` across its environments.
fn manage(world: &mut World, project: &str) -> Outcome {
    // A machine that went down says so first.
    if world.shell_subscriptions() == 0 {
        world.connect()?;
    }
    world.sync()?;
    world.open()?;
    open_settings_page(world, "/settings/projects", PAGE)?;
    world.let_popups_settle()?;
    if shown(world, "name", "control").as_deref() != Some(project) {
        choose(world, "", "scopeProject", project)?;
    }
    world.wait_until(
        |w| shown(w, "name", "control").as_deref() == Some(project),
        |w| format!("{project} to be managed; the screen says: {}", said(w)),
    )?;
    Ok(())
}

/// Types `words` over the field and presses the keyboard's Return.
fn enter(world: &mut World, row: &str, name: &str, words: &str) -> Outcome {
    tap(world, row, name)?;
    press(
        world,
        KeyEvent::press('A' as i32).with_modifiers(Modifiers::CONTROL),
    )?;
    if words.trim().is_empty() {
        press(world, KeyEvent::press(key::BACKSPACE))?;
    }
    world.type_text(words)?;
    press(world, KeyEvent::press(key::RETURN))?;
    world.sync()
}

fn told(world: &mut World, title: &str, description: &str) -> Outcome {
    world.wait_until(
        |w| w.texts().iter().any(|line| line == title) && says(w, description),
        |w| {
            format!(
                "to be told {title}: {description}; the screen says: {}",
                said(w)
            )
        },
    )
}

fn mutations(world: &mut World) -> Vec<Value> {
    world.mc.part::<FakeProjects>().mutations.clone()
}

/// The projects the MC was asked to delete.
fn deleted(world: &mut World) -> Vec<String> {
    let mut ids: Vec<String> = mutations(world)
        .iter()
        .filter(|mutation| mutation["type"] == "project.delete")
        .map(|mutation| text(&mutation["projectId"]))
        .collect();
    ids.sort();
    ids
}

/// The row of `environment`'s checkout.
fn checkout(world: &World, environment: &str) -> Option<ObjectId> {
    let list = control(world, "", "checkouts")?;
    let label = world.find_under(list, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "text")) == environment
    })?;
    match world.read(label, "parent") {
        Js::Object(row) => Some(row),
        _ => None,
    }
}

/// A tap on the Remove of `environment`'s checkout, which only asks.
fn ask_to_remove_checkout(world: &mut World, environment: &str) -> Outcome {
    world.wait_until(
        |w| checkout(w, environment).is_some(),
        |w| format!("{environment}'s checkout; the screen says: {}", said(w)),
    )?;
    let row = checkout(world, environment).ok_or_else(|| Failure("no checkout".into()))?;
    let button = named(world, row, "remove").ok_or_else(|| Failure("no Remove".into()))?;
    scroll_to(world, PAGE, button)?;
    world.touch_item(button)?;
    asked(world)
}

/// The confirmation is up and nothing has been removed.
fn asked(world: &mut World) -> Outcome {
    world.wait_until(
        |w| w.find("projectRemovalConfirm").is_some(),
        |w| format!("to be asked first; the screen says: {}", said(w)),
    )?;
    world.let_popups_settle()?;
    world.sync()?;
    let sent = deleted(world);
    expect!(sent.is_empty(), "removed {sent:?} without being asked");
    Ok(())
}

fn confirm(world: &mut World) -> Outcome {
    let button = world.item("projectRemovalConfirm")?;
    let height = world.read(button, "height").to_number();
    expect!(height >= 44.0, "the confirm button is {height} tall");
    world.touch_item(button)?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    // agent-sandbox.feature
    steps.surface_step(
        &format!("the user turns (on|off) the agent sandbox in the project settings of {Q}"),
        |world, c, _| {
            manage(world, &c[1])?;
            choose(world, "sandbox", "control", tier_label(&c[0]))
        },
    );
    steps.surface_step(
        &format!("the project settings of {Q} show the agent sandbox (on|off)"),
        |world, c, _| shows_tier(world, &c[0], &c[1]),
    );
    steps.surface_step(
        &format!("the user picks the {Q} agent sandbox tier in the project settings of {Q}"),
        |world, c, _| {
            let (tier, project) = (c[0].clone(), c[1].clone());
            manage(world, &project)?;
            choose(world, "sandbox", "control", tier_label(&tier))?;
            // The MC says so on the project's row.
            let state = if tier == "off" {
                json!({"on": false, "tier": "off"})
            } else {
                json!({"on": true, "tier": tier, "driver": tier})
            };
            sandbox_on_row(world, &project, state)
        },
    );
    steps.surface_step(
        &format!("the project settings of {Q} show the {Q} agent sandbox tier"),
        |world, c, _| shows_tier(world, &c[0], &c[1]),
    );
    steps.surface_step(
        &format!("the user can list more hosts the agents of {Q} may reach"),
        |world, _, _| {
            world.wait_until(hosts_offered, |w| {
                format!("the allowed hosts; the screen says: {}", said(w))
            })
        },
    );
    steps.surface_step(
        &format!("the allowed hosts of {Q} are not offered"),
        |world, _, _| {
            world.wait_until(
                |w| !hosts_offered(w),
                |w| format!("no allowed hosts; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        &format!("the user allows {Q} in the project settings of {Q}"),
        |world, c, _| {
            manage(world, &c[1])?;
            enter(world, "allowedHosts", "control", &c[0])
        },
    );
    steps.surface_step(
        &format!("{Q} lets its agents reach {Q}, {Q} and {Q}"),
        |world, c, _| {
            let project = c[0].clone();
            let hosts = [c[1].clone(), c[2].clone(), c[3].clone()];
            world.wait_until(
                |w| {
                    override_of(w, &project, "agentSandboxAllowedHosts") == json!(hosts)
                        && shown(w, "allowedHosts", "control") == Some(hosts.join(", "))
                },
                |w| format!("the hosts saved; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        "the composer (says|no longer says) the thread is sandboxed",
        |world, c, _| composer_shows(world, (c[0] == "says").then_some("OS sandbox")),
    );
    steps.surface_step(
        &format!("the composer says the thread uses the {Q} tier"),
        |world, c, _| composer_shows(world, Some(tier_label(&c[0]))),
    );
    steps.surface_step(
        "the composer says the thread cannot be sandboxed because it needs socat",
        |world, _, _| {
            world.open()?;
            world.wait_until(
                |w| {
                    chip(w).is_some_and(|(_, reason)| reason.contains("needs socat"))
                        && says(w, "Can't sandbox")
                },
                |w| format!("Can't sandbox; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        &format!("the turn shows that the sandbox refused {Q}, offering to allow it"),
        |world, c, _| {
            let label = format!("Allow {}", c[0]);
            world.open()?;
            world.wait_until(
                |w| w.find("noticeAllowHost").is_some() && says(w, &label),
                |w| format!("{label}; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        &format!("the user allows {Q} from the thread"),
        |world, _, _| {
            world.let_popups_settle()?;
            world.touch("noticeAllowHost")?;
            world.sync()
        },
    );
    steps.surface_step(
        &format!(
            "the notice says {Q} is allowed from the thread's next turn, offering nothing more"
        ),
        |world, c, _| {
            let words = format!(
                "Allowed {} for this project, from the thread's next turn",
                c[0]
            );
            world.wait_until(
                |w| says(w, &words) && w.find("noticeAllowHost").is_none(),
                |w| format!("\"{words}\" and no Allow; the screen says: {}", said(w)),
            )
        },
    );

    // projects.feature
    steps.surface_step(
        &format!("the user (?:is managing|manages) {Q} in settings"),
        |world, c, _| manage(world, &c[0]),
    );
    steps.surface_step(
        &format!("the user renames {Q} to {Q} in settings"),
        |world, c, _| {
            manage(world, &c[0])?;
            enter(world, "name", "control", &c[1])
        },
    );
    steps.surface_step(
        &format!("{Q} is shown for the checkouts on {Q} and {Q}"),
        |world, c, _| {
            let name = c[0].clone();
            world.wait_until(
                |w| shown(w, "name", "control").as_deref() == Some(name.as_str()),
                |w| {
                    let sent = w.mc.peer_rows.values().flat_map(|rows| rows.values());
                    let titles: Vec<_> = sent.map(|row| row[2]["title"].clone()).collect();
                    format!(
                        "the name {name}; the checkouts are titled {titles:?}; the screen says: {}",
                        said(w)
                    )
                },
            )?;
            let renamed: Vec<Value> = mutations(world)
                .into_iter()
                .filter(|mutation| mutation["title"] == c[0].as_str())
                .collect();
            for environment in [&c[1], &c[2]] {
                expect!(
                    renamed
                        .iter()
                        .any(|m| text(&m["projectId"]) == format!("shop-{environment}")),
                    "{environment}'s checkout was not renamed; the MC was sent {renamed:?}"
                );
            }
            Ok(())
        },
    );
    steps.surface_step(
        &format!("the user clears the name of {Q} in settings"),
        |world, c, _| {
            manage(world, &c[0])?;
            enter(world, "name", "control", "")
        },
    );
    steps.surface_step(
        "the user is told the project title cannot be empty",
        |world, _, _| told(world, "Project title cannot be empty", ""),
    );
    steps.surface_step(&format!("the name stays {Q}"), |world, c, _| {
        world.sync()?;
        let sent = mutations(world);
        let field = shown(world, "name", "control");
        expect!(
            sent.is_empty() && field.as_deref() == Some(c[0].as_str()),
            "the name field shows {field:?}; the MC was sent {sent:?}"
        );
        Ok(())
    });
    steps.surface_step(
        &format!("the user is told to connect {Q} and try again"),
        |world, c, _| {
            told(
                world,
                "Failed to rename project",
                &format!("Connect {} and try again.", c[0]),
            )?;
            let sent = mutations(world);
            let field = shown(world, "name", "control");
            expect!(
                sent.is_empty() && field.as_deref() == Some("shop"),
                "the name field shows {field:?}; the MC was sent {sent:?}"
            );
            Ok(())
        },
    );
    steps.surface_step(
        &format!("the user is told the rename failed on {Q}"),
        |world, c, _| {
            told(
                world,
                &format!("Failed to rename project on {}", c[0]),
                "disk full",
            )
        },
    );
    steps.surface_step(
        &format!("the user chooses the emoji {Q} as the icon of {Q} in settings"),
        |world, c, _| {
            manage(world, &c[1])?;
            enter(world, "icon", "emoji", &c[0])
        },
    );
    steps.surface_step(
        &format!("{Q} shows {Q} on every checkout"),
        |world, c, _| {
            let (project, emoji) = (c[0].clone(), c[1].clone());
            world.wait_until(
                |w| {
                    shown(w, "icon", "emoji").as_deref() == Some(emoji.as_str())
                        && says(w, &format!("Current: {emoji}"))
                        && w.mc.members.iter().all(|environment| {
                            // A row is (id, kind, fields).
                            w.mc.peer_rows
                                .get(environment)
                                .and_then(|rows| rows.get(&format!("{project}-{environment}")))
                                .is_some_and(|row| row[2]["projectIcon"]["emoji"] == emoji.as_str())
                        })
                },
                |w| format!("{emoji} on every checkout; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        &format!("the user sets the icon of {Q} back to automatic"),
        |world, _, _| tap(world, "icon", "automatic"),
    );
    steps.surface_step(&format!("{Q} shows its automatic icon"), |world, _, _| {
        world.wait_until(
            |w| says(w, "Automatic, from the project's favicon"),
            |w| format!("the automatic icon; the screen says: {}", said(w)),
        )
    });
    steps.surface_step(
        &format!("the checkouts on {Q} and {Q} are listed with their folders"),
        |world, c, _| {
            for environment in [&c[0], &c[1]] {
                let folder = format!("/home/{environment}/shop");
                let listed = checkout(world, environment).is_some_and(|row| {
                    world
                        .find_under(row, |engine, item| {
                            engine
                                .to_js_string(&engine.read_by_name(item, "text"))
                                .to_string()
                                == folder
                        })
                        .is_some()
                });
                expect!(
                    listed,
                    "{environment} with {folder}; the screen says: {}",
                    said(world)
                );
            }
            Ok(())
        },
    );
    steps.surface_step(
        &format!("the user removes the {Q} checkout of {Q} and confirms"),
        |world, c, _| {
            manage(world, &c[1])?;
            ask_to_remove_checkout(world, &c[0])?;
            confirm(world)
        },
    );
    steps.surface_step(&format!("{Q} is listed only on {Q}"), |world, c, _| {
        world.wait_until(
            // With one checkout left there is no list of them.
            |w| {
                control(w, "", "checkouts").is_none_or(|list| !w.flag(list, "visible"))
                    && shown(w, "name", "control").as_deref() == Some(c[0].as_str())
            },
            |w| format!("one checkout of {}; the screen says: {}", c[0], said(w)),
        )?;
        let other = if c[1] == "laptop" { "server" } else { "laptop" };
        let sent = deleted(world);
        expect!(
            sent == [format!("{}-{other}", c[0])],
            "the MC was asked to delete {sent:?}"
        );
        Ok(())
    });
    steps.surface_step(
        &format!("the user removes {Q} everywhere and confirms"),
        |world, c, _| {
            manage(world, &c[0])?;
            tap(world, "removal", "control")?;
            asked(world)?;
            confirm(world)
        },
    );
    steps.surface_step(
        &format!("the user asks to remove {Q} everywhere and presses Back"),
        |world, c, _| {
            manage(world, &c[0])?;
            tap(world, "removal", "control")?;
            asked(world)?;
            world.back()?;
            world.sync()?;
            world.let_popups_settle()
        },
    );
    steps.surface_step(
        &format!("the question closes and the Projects settings still manage {Q}"),
        |world, c, _| {
            world.wait_until(
                |w| w.find("projectRemovalConfirm").is_none(),
                |w| format!("Back to close the question; the screen says: {}", said(w)),
            )?;
            expect!(
                shown(world, "name", "control").as_deref() == Some(c[0].as_str()),
                "Back to stay on {}; the screen says: {}",
                c[0],
                said(world)
            );
            let sent = deleted(world);
            expect!(sent.is_empty(), "the MC was asked to delete {sent:?}");
            Ok(())
        },
    );
    steps.surface_step(
        &format!("{Q} is no longer listed on {Q} or {Q}"),
        |world, c, _| {
            let wanted = [format!("{}-{}", c[0], c[1]), format!("{}-{}", c[0], c[2])];
            let sent = deleted(world);
            expect!(
                wanted.iter().all(|id| sent.contains(id)),
                "the MC was asked to delete {sent:?}"
            );
            world.wait_until(
                |w| shown(w, "name", "control").is_none(),
                |w| format!("{} to be gone; the screen says: {}", c[0], said(w)),
            )
        },
    );
    steps.surface_step(
        &format!("the user asks to remove the {Q} checkout of {Q}"),
        |world, c, _| {
            manage(world, &c[1])?;
            ask_to_remove_checkout(world, &c[0])
        },
    );
    steps.surface_step(
        "the confirmation says conversation history is cleared permanently",
        |world, _, _| {
            let label = world.item("projectRemovalThreads")?;
            let warning = world.text_of(label, "text");
            expect!(
                world.flag(label, "visible") && warning.contains(HISTORY_CLEARED),
                "the confirmation says {warning:?}"
            );
            Ok(())
        },
    );
    steps.surface_step(
        &format!("the confirmation names (\\d+) threads, the folder and {Q}"),
        |world, c, _| {
            for words in [
                format!("{} threads", c[0]),
                format!("Environment: {}", c[1]),
                format!("/home/{}/shop", c[1]),
            ] {
                expect!(
                    says(world, &words),
                    "\"{words}\"; the screen says: {}",
                    said(world)
                );
            }
            Ok(())
        },
    );
}
