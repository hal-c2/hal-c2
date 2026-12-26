//! The phone's Settings, Source Control: opened from home's More, worked by
//! touch, and read back from what it shows and what the MC saved.

use std::cell::RefCell;

use ljos::item::{KeyEvent, Modifiers, key};
use ljos::prelude::{ObjectId, Value as Js};
use serde_json::json;

use crate::fail;
use crate::harness::{Outcome, Q, Steps, show};
use crate::phone::PhoneWorld;
use crate::phone::notifications::open_settings_page;
use crate::phone::terminal::press;
use crate::steps::settings::{fake_config, save_elsewhere};
use crate::steps::source_control_settings::{
    INSTRUCTIONS, await_open, picked_mode, saved, writer_key, writer_providers,
};
use crate::world::World;

const PAGE: &str = "sourceControlSettings";

fn said(world: &World) -> String {
    world.texts().join(" | ")
}

fn open(world: &mut World) -> Outcome {
    writer_providers(world);
    world.connect()?;
    world.sync()?;
    world.open()?;
    open_settings_page(world, "/settings/source-control", PAGE)?;
    await_open(world)?;
    world.let_popups_settle()
}

/// The control named `name` of the page's row `row`; the row itself for "".
fn control(world: &World, row: &str, name: &str) -> Option<ObjectId> {
    let row = world.find(row)?;
    if name.is_empty() {
        return Some(row);
    }
    world.find_under(row, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "objectName")) == name
    })
}

/// Scrolls the page until `item` is in its middle, as a finger does.
pub(crate) fn scroll_to(world: &mut World, page: &str, item: ObjectId) -> Outcome {
    let page = world.item(page)?;
    let Some(flick) = world.find_under(page, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "objectName")) == "scroll"
    }) else {
        fail!("the page does not scroll");
    };
    let engine = world.engine().clone();
    let content = world.read(flick, "contentItem");
    let y = engine
        .invoke_by_name(item, "mapToItem", &[content, Js::from(0.0), Js::from(0.0)])
        .map_err(|e| crate::harness::Failure(format!("mapToItem: {e:?}")))?
        .member("y")
        .map_or(0.0, |y| y.to_number());
    let height = world.read(flick, "height").to_number();
    let end = (world.read(flick, "contentHeight").to_number() - height).max(0.0);
    engine
        .write_by_name(
            flick,
            "contentY",
            Js::Real((y - height / 2.0).clamp(0.0, end)),
        )
        .map_err(|e| crate::harness::Failure(format!("contentY: {e:?}")))?;
    world.pump()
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

/// Opens the choice `name` of `row` and returns its list's popup and the
/// entry whose words `wanted` accepts.
fn entry(
    world: &mut World,
    row: &str,
    name: &str,
    wanted: &str,
) -> Outcome<(ObjectId, ObjectId, String)> {
    tap(world, row, name)?;
    let Some(picker) = control(world, row, name) else {
        fail!("no {name} in {row}");
    };
    let Js::Object(popup) = world.read(picker, "popup") else {
        fail!("{row}'s choice has no list");
    };
    let found = |w: &World| match w.read(popup, "contentItem") {
        Js::Object(list) => w.find_under(list, |engine, item| {
            engine
                .to_js_string(&engine.read_by_name(item, "text"))
                .to_string()
                .contains(wanted)
        }),
        _ => None,
    };
    world.wait_until(
        |w| w.flag(popup, "opened") && found(w).is_some(),
        |w| format!("{wanted} among the choices; the screen says: {}", said(w)),
    )?;
    let Some(item) = found(world) else {
        fail!("no {wanted} to choose");
    };
    let words = world.text_of(item, "text");
    Ok((popup, item, words))
}

fn choose(world: &mut World, row: &str, name: &str, wanted: &str) -> Outcome {
    let (popup, item, _) = entry(world, row, name, wanted)?;
    world.touch_item(item)?;
    world.sync()?;
    world.wait_until(
        |w| !w.flag(popup, "visible"),
        |w| format!("the list to close; the screen says: {}", said(w)),
    )
}

/// What the switch or choice of `row` shows.
fn shows(world: &World, row: &str, name: &str, property: &str) -> String {
    control(world, row, name)
        .map(|item| world.text_of(item, property))
        .unwrap_or_default()
}

fn switch_writer(world: &mut World) -> Outcome {
    tap(world, "writerModel", "control")?;
    crate::steps::source_control_settings::wait_saved(world, "a writer model", |s| {
        !writer_key(s).is_empty()
    })
}

/// The toast a refused save raises, and the choice it leaves standing.
fn told(world: &mut World, title: &str) -> Outcome {
    let wanted = title.to_owned();
    world.wait_until(
        |w| w.texts().contains(&wanted),
        |w| format!("to be told {wanted}; the screen says: {}", said(w)),
    )?;
    // A refused writer model has to leave the choice showing the one that holds.
    if title != "Source control writer model not saved" {
        return Ok(());
    }
    world.wait_until(
        |w| shows(w, "writerModel", "picker", "displayText").contains("codex-model"),
        |w| {
            format!(
                "the writer model that holds; the choice shows \"{}\", saved {}",
                shows(w, "writerModel", "picker", "displayText"),
                show(&saved(w))
            )
        },
    )
}

/// Instructions typed into the field, which the system's Back then leaves.
fn write_instructions(world: &mut World, text: &str) -> Outcome {
    tap(world, "instructions", "")?;
    world.type_text(text)?;
    world.back()?;
    world.sync()
}

/// What the card of the tool `kind` says, nothing while it is not listed.
fn card(world: &World, kind: &str) -> Vec<String> {
    let Some(card) = world.find(&format!("sourceControlTool:{kind}")) else {
        return Vec::new();
    };
    let found = RefCell::new(Vec::new());
    world.find_under(card, |engine, item| {
        let value = engine.read_by_name(item, "text");
        if !matches!(value, Js::Undefined | Js::Null) {
            let words = engine.to_js_string(&value).to_string();
            if !words.is_empty() {
                found.borrow_mut().push(words);
            }
        }
        false
    });
    found.into_inner()
}

fn card_says(world: &mut World, kind: &str, wanted: &[&str]) -> Outcome {
    let holds = |w: &World| {
        let lines = card(w, kind).join(" | ");
        wanted.iter().all(|words| lines.contains(words))
    };
    world.wait_until(holds, |w| {
        format!("{kind} to say {wanted:?}; it says {:?}", card(w, kind))
    })
}

fn account(world: &World) -> String {
    control(world, "sourceControlTool:github", "account")
        .map(|item| world.text_of(item, "text"))
        .unwrap_or_default()
}

fn await_account(world: &mut World, wanted: &str) -> Outcome {
    world.wait_until(
        |w| account(w) == wanted,
        |w| format!("the account to read {wanted}; it reads {}", account(w)),
    )
}

/// The fetch interval's row, behind Git's details.
fn open_git_details(world: &mut World) -> Outcome {
    if world.find("fetchInterval").is_none() {
        tap(world, "sourceControlTool:git", "details")?;
    }
    Ok(())
}

/// Types `seconds` over the interval and presses the keyboard's Return.
fn type_interval(world: &mut World, seconds: &str) -> Outcome {
    open_git_details(world)?;
    tap(world, "fetchInterval", "seconds")?;
    press(
        world,
        KeyEvent::press('A' as i32).with_modifiers(Modifiers::CONTROL),
    )?;
    world.type_text(seconds)?;
    press(world, KeyEvent::press(key::RETURN))?;
    world.sync()
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        "the user is told \"(Could not scan the server environment|Source control writer model not saved|No text generation providers available.)\"",
        |world, c, _| told(world, &c[0]),
    );
    steps.surface_step("the panel loads", |world, _, _| {
        // Another page's scenarios say this too.
        if world.find(PAGE).is_none() {
            return Ok(());
        }
        tap(world, "scanArea", "scan")
    });
    steps.surface_step(
        "the user rescans Git and hosting integrations",
        |world, _, _| tap(world, "scanArea", "scan"),
    );
    steps.surface_step(
        "each version control and hosting tool is listed as available, missing or status unknown",
        |world, _, _| {
            card_says(world, "git", &["Git"])?;
            card_says(world, "gitlab", &["GitLab", "Install GitLab"])?;
            card_says(world, "bitbucket", &["Bitbucket", "Status unknown"])?;
            card_says(world, "github", &["GitHub", "Authenticated"])
        },
    );
    steps.surface_step("each available tool shows its version", |world, _, _| {
        card_says(world, "git", &["2.45.0"])?;
        card_says(world, "github", &["2.45.0"])?;
        if card(world, "gitlab").iter().any(|line| line == "2.45.0") {
            fail!("a missing tool to show none");
        }
        Ok(())
    });
    steps.surface_step(
        &format!("GitHub reads {Q} without the account name"),
        |world, c, _| {
            card_says(world, "github", &[&c[0]])?;
            await_account(world, "••••••")?;
            if card(world, "github")
                .iter()
                .any(|line| line.contains("octocat"))
            {
                fail!("the account to be hidden");
            }
            Ok(())
        },
    );
    steps.surface_step("the user reveals the account", |world, _, _| {
        tap(world, "sourceControlTool:github", "account")
    });
    steps.surface_step("the user revealed the GitHub account", |world, _, _| {
        tap(world, "sourceControlTool:github", "account")?;
        await_account(world, "octocat")
    });
    steps.surface_step("the user hides it", |world, _, _| {
        tap(world, "sourceControlTool:github", "account")
    });
    steps.surface_step(&format!("the account {Q} is shown"), |world, c, _| {
        await_account(world, &c[0])
    });
    steps.surface_step("the account name is hidden again", |world, _, _| {
        await_account(world, "••••••")
    });
    steps.surface_step(
        &format!("GitHub reads {Q} with how to sign in"),
        |world, c, _| card_says(world, "github", &[&c[0], "Sign in", "gh"]),
    );
    steps.surface_step(&format!("GitHub reads {Q}"), |world, c, _| {
        card_says(world, "github", &[&c[0]])
    });
    steps.surface_step(
        "GitLab is shown as missing with its install instructions",
        |world, _, _| card_says(world, "gitlab", &["Install GitLab"]),
    );
    steps.surface_step(
        "the user is told nothing was detected yet and to install Git on the server and rescan",
        |world, _, _| {
            world.wait_until(
                |w| {
                    let lines = said(w);
                    lines.contains("Nothing detected yet")
                        && lines.contains("Install Git on the server")
                        && lines.contains("then rescan.")
                },
                |w| format!("to be told nothing was detected; it says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        "hosts HAL-C2 cannot use yet are marked \"Coming Soon\"",
        |world, _, _| {
            card_says(world, "jj", &["Coming Soon", "Jujutsu is coming soon"])?;
            if card(world, "git").iter().any(|line| line == "Coming Soon") {
                fail!("Git to be usable");
            }
            Ok(())
        },
    );
    steps.surface_step(
        "the user sets the automatic Git fetch interval to (\\d+) seconds",
        |world, c, _| type_interval(world, &c[0]),
    );
    steps.surface_step("the user resets the fetch interval", |world, _, _| {
        open_git_details(world)?;
        tap(world, "fetchInterval", "resetFetch")
    });
    steps.surface_step(
        "the user is connected to an environment and opens Settings, Source Control",
        |world, _, _| open(world),
    );
    steps.surface_step(
        &format!("the user picks the writing style {Q}"),
        |world, c, _| {
            picked_mode(world, &c[0]);
            choose(world, "writingStyle", "control", &c[0])
        },
    );
    steps.surface_step(&format!("the panel explains {Q}"), |world, c, _| {
        let said_so = c[0].clone();
        world.wait_until(
            |w| w.texts().contains(&said_so),
            |w| format!("{said_so}; the screen says: {}", said(w)),
        )
    });
    steps.surface_step(
        &format!("the user writes {Q} as the instructions"),
        |world, c, _| write_instructions(world, &c[0]),
    );
    steps.surface_step("the user writes custom instructions", |world, _, _| {
        // Environments that differ take one text for all, behind its own button.
        tap(world, "writeForAll", "")?;
        tap(world, "instructions", "")?;
        world.type_text(INSTRUCTIONS)?;
        tap(world, "applyForAll", "")
    });
    steps.surface_step(
        "following change request templates is shown on",
        |world, _, _| {
            world.wait_until(
                |w| control(w, "templates", "control").is_some_and(|item| w.flag(item, "checked")),
                |w| format!("templates shown followed; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        "the user turns off following change request templates",
        |world, _, _| tap(world, "templates", "control"),
    );
    steps.surface_step(
        "the user turns on a separate source control writer model and picks one",
        |world, _, _| {
            switch_writer(world)?;
            choose(world, "writerModel", "picker", "claude-model")
        },
    );
    steps.surface_step("the user turns it off", |world, _, _| {
        tap(world, "writerModel", "control")
    });
    steps.surface_step(
        "the user looks at the writer model choices",
        |world, _, _| switch_writer(world),
    );
    steps.surface_step(
        "that model cannot be picked and the reason is shown",
        |world, _, _| {
            let (popup, item, words) = entry(world, "writerModel", "picker", "claude-model")?;
            if !words.ends_with("Claude is turned off.") {
                fail!("Claude's model to say why; it reads \"{words}\"");
            }
            let writes = fake_config(&mut world.mc).writes.len();
            world.touch_item(item)?;
            world.sync()?;
            let sent = fake_config(&mut world.mc).writes.len();
            if sent != writes {
                fail!("picking it to save nothing");
            }
            world.wait_until(
                |w| !w.flag(popup, "visible"),
                |w| format!("the list to close; the screen says: {}", said(w)),
            )?;
            world.wait_until(
                |w| !shows(w, "writerModel", "picker", "displayText").contains("claude"),
                |w| {
                    format!(
                        "the model that writes to stay chosen; the choice shows \"{}\"",
                        shows(w, "writerModel", "picker", "displayText")
                    )
                },
            )
        },
    );
    steps.surface_step("the user picks a writer model", |world, _, _| {
        save_elsewhere(
            &mut world.mc,
            "sourceControlWriterModelSelection",
            json!({"instanceId": "codex", "model": "codex-model"}),
            false,
        );
        choose(world, "writerModel", "picker", "claude-model")
    });
}
