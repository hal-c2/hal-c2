//! An ACP Registry agent's own sessions, model providers and sign-out, driven
//! on its card of the Providers settings page (ProviderAcpSessions.qml): the
//! "Native ACP sessions and model providers" scenarios of
//! features/settings/providers-panel.feature. The MC's side is
//! `provider_settings`'.

use std::rc::Rc;

use ljos::prelude::ObjectId;
use serde_json::{Value, json};

use super::composer_model_control::tap;
use super::provider_models::{click_on, on_card, open_card, page, reveal};
use super::provider_settings::{
    acp_agent, acp_project, acp_section, answer, answer_import, expect_toast, fake, offer,
    open_panel, recorded,
};
use super::stream::{iso, now};
use crate::brick::Shown;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const AGENT: &str = "gemini";
const API_TYPES: [&str; 2] = ["openai-chat", "openai-responses"];
const GATEWAY: &str = "https://gateway.example.com/v1";

/// What the scenario seeded, for the steps after it.
#[derive(Default)]
struct Native {
    /// Whether the scenario chooses among the agent's projects.
    projects: bool,
    /// The session or model provider the scenario is about.
    id: String,
}

/// The agent as its environment lists it, with `fields` over the defaults.
fn agent(fields: &Value) -> Value {
    let mut agent = acp_agent("authenticated");
    for (key, value) in fields.as_object().into_iter().flatten() {
        match agent[key].as_object_mut() {
            Some(kept) => kept.extend(value.as_object().cloned().unwrap_or_default()),
            None => agent[key] = value.clone(),
        }
    }
    agent
}

/// A session of the project's folder, in the agent's own list.
fn session(project: &str, id: &str, title: Value) -> Value {
    json!({
        "sessionId": id,
        "cwd": format!("/work/{project}"),
        "title": title,
        "updatedAt": iso(now()),
        "importedThreadId": null,
    })
}

fn model_provider(id: &str, supported: &[&str], current: Value) -> Value {
    json!({"providerId": id, "supported": supported, "required": false, "current": current})
}

/// Shows the agent's card, open, in an environment with `projects`.
fn show_agent(world: &mut World, projects: &[&str], fields: Value) -> Outcome {
    open_panel(world)?;
    for project in projects {
        acp_project(world, project);
    }
    offer(world, agent(&fields));
    world.wait_for_with(
        |w| {
            acp_section(w)["projects"]
                .as_array()
                .is_some_and(|p| p.len() == projects.len())
        },
        |w| format!("the agent; its section is {}", show(&acp_section(w))),
    )?;
    // The settings page, not what an earlier step left on screen.
    world.part::<Shown>().0 = None;
    open_card(world, AGENT)
}

/// Waits until the agent has answered what it was asked.
fn answered(world: &mut World) -> Outcome {
    world.sync()?;
    world.wait_for_with(
        |w| acp_section(w)["busy"] == json!(""),
        |w| {
            format!(
                "the agent to answer; its section is {}",
                show(&acp_section(w))
            )
        },
    )?;
    world.pump()
}

fn list(world: &mut World) -> Outcome {
    click_on(world, AGENT, "acpListSessions")?;
    answered(world)
}

fn list_model_providers(world: &mut World) -> Outcome {
    click_on(world, AGENT, "acpListProviders")?;
    answered(world)
}

/// The agent with these sessions in the project "hal-c2", listed.
fn show_sessions(world: &mut World, sessions: Vec<Value>, fields: Value) -> Outcome {
    fake(world).acp_sessions = sessions;
    show_agent(world, &["hal-c2"], fields)?;
    list(world)
}

/// The agent with these model providers, listed.
fn show_model_providers(world: &mut World, providers: Vec<Value>) -> Outcome {
    fake(world).acp_providers = providers;
    show_agent(world, &["hal-c2"], json!({}))?;
    list_model_providers(world)
}

/// What `name` shows in the visible row `row` of the card, if it shows there.
fn in_row(world: &mut World, row: &str, name: &str) -> Outcome<Option<ObjectId>> {
    let brick = page(world)?;
    match on_card(world, &brick, AGENT, row)? {
        Some(row) => brick.visible_in(world, row, name),
        None => fail!("the card has no {row}"),
    }
}

fn click_in(world: &mut World, row: &str, name: &str) -> Outcome {
    let Some(item) = in_row(world, row, name)? else {
        fail!("{row} has no {name}");
    };
    let brick = page(world)?;
    expect!(
        brick.flag(world, item, "enabled"),
        "{row}'s {name} cannot be clicked"
    );
    reveal(world, &brick, item)?;
    let (x, y) = brick.at(world, item, 0.5, 0.5)?;
    world.click_at(x, y)?;
    world.sync()?;
    world.pump()
}

/// The user types `typed` in the row's field, over what it held.
fn type_in_row(world: &mut World, row: &str, name: &str, typed: &str) -> Outcome {
    click_in(world, row, name)?;
    let brick = page(world)?;
    brick.press(world, "mod+a")?;
    brick.press(world, "backspace")?;
    if !typed.is_empty() {
        world.type_text(typed)?;
    }
    world.pump()
}

fn row_text(world: &mut World, row: &str, name: &str, property: &str) -> Outcome<String> {
    let Some(item) = in_row(world, row, name)? else {
        fail!("{row} has no {name}");
    };
    Ok(page(world)?.text_of(world, item, property))
}

/// Whether the card shows a row for the session.
fn shows_session(world: &mut World, id: &str) -> Outcome<bool> {
    let brick = page(world)?;
    Ok(on_card(world, &brick, AGENT, &format!("acpSession_{id}"))?.is_some())
}

fn can_save(world: &mut World, row: &str) -> Outcome<bool> {
    let Some(save) = in_row(world, row, "acpSaveProvider")? else {
        fail!("{row} has no Save");
    };
    Ok(page(world)?.flag(world, save, "enabled"))
}

/// Whether the agent's section shows `line`.
fn says(world: &mut World, line: &str) -> Outcome<bool> {
    let brick = page(world)?;
    match on_card(world, &brick, AGENT, "acpSessions")? {
        Some(section) => brick.shows_under(world, section, line),
        None => fail!("the card has no native sessions section"),
    }
}

/// The question asked, for "the user cancels" to answer.
fn asked(world: &mut World, title: &str, about: &str) -> Outcome {
    world.wait_for("the user to be asked", |w| {
        w.state("confirmation").is_object()
    })?;
    let question = world.state("confirmation");
    expect!(
        question["title"] == json!(title) && text(&question["description"]) == about,
        "the question is {}",
        show(&question)
    );
    world.answer_question = Some(Rc::new(|world, accepted| {
        answer(world, accepted)?;
        world.sync()?;
        world.pump()
    }));
    Ok(())
}

/// "the user chooses {Q}" (theme.rs) among the projects the agent is asked
/// from: the select is opened and the project taken with the keyboard.
pub fn acp_project_chosen(world: &mut World, title: &str) -> Outcome<bool> {
    if !world.part::<Native>().projects {
        return Ok(false);
    }
    let section = acp_section(world);
    let projects = section["projects"].as_array().cloned().unwrap_or_default();
    let place = |key: &str, value: &Value| projects.iter().position(|p| p[key] == *value);
    let (Some(from), Some(to)) = (
        place("id", &section["projectId"]),
        place("title", &json!(title)),
    ) else {
        fail!("the projects are {}", show(&section["projects"]));
    };
    click_on(world, AGENT, "acpProject")?;
    world.pump()?;
    for _ in from.min(to)..from.max(to) {
        tap(world, if from < to { "arrowdown" } else { "arrowup" })?;
    }
    tap(world, "enter")?;
    answered(world)?;
    Ok(true)
}

fn sessions(steps: &mut Steps) {
    steps.step(
        &format!("the environment has the projects {Q} and {Q}"),
        |world, c, _| {
            world.part::<Native>().projects = true;
            fake(world).acp_sessions = c
                .iter()
                .map(|project| {
                    session(
                        project,
                        &format!("in-{project}"),
                        json!(format!("Work on {project}")),
                    )
                })
                .collect();
            let projects: Vec<&str> = c.iter().map(String::as_str).collect();
            show_agent(world, &projects, json!({}))
        },
    );
    steps.step(
        "the user lists the native sessions(?: of the agent)?",
        |world, _, _| list(world),
    );
    steps.step(
        "the sessions of the first project are listed",
        |world, _, _| {
            let first = text(&acp_section(world)["projects"][0]["title"]);
            only_sessions_of(world, &first)
        },
    );
    steps.step(&format!("the sessions of {Q} are listed"), |world, c, _| {
        only_sessions_of(world, &c[0])
    });

    steps.step(
        "the user opens an agent that lists native sessions",
        |world, _, _| show_agent(world, &[], json!({})),
    );
    steps.step(
        "the user is told to add a project before importing sessions",
        |world, _, _| {
            expect!(
                says(world, "Add a project before importing sessions.")?,
                "the card does not say to add a project first"
            );
            let brick = page(world)?;
            let Some(button) = on_card(world, &brick, AGENT, "acpListSessions")? else {
                fail!("the card has no List sessions");
            };
            expect!(
                !brick.flag(world, button, "enabled"),
                "sessions can be listed without a project"
            );
            Ok(())
        },
    );

    steps.step(
        "the agent has more native sessions than it returns at once",
        |world, _, _| {
            let fake = fake(world);
            fake.acp_page = 2;
            fake.acp_sessions = ["s-1", "s-2", "s-3"]
                .iter()
                .map(|id| session("hal-c2", id, json!(format!("Session {id}"))))
                .collect();
            show_agent(world, &["hal-c2"], json!({}))
        },
    );
    steps.step(
        "the first page is listed with an option to load more",
        |world, _, _| {
            expect!(
                shows_session(world, "s-1")?
                    && shows_session(world, "s-2")?
                    && !shows_session(world, "s-3")?,
                "the first page is {}",
                show(&acp_section(world))
            );
            let brick = page(world)?;
            expect!(
                on_card(world, &brick, AGENT, "acpMoreSessions")?.is_some(),
                "there is no option to load more"
            );
            Ok(())
        },
    );
    steps.step("the user loads more", |world, _, _| {
        click_on(world, AGENT, "acpMoreSessions")?;
        answered(world)
    });
    steps.step("the next page is added below the first", |world, _, _| {
        let brick = page(world)?;
        let mut above = 0.0;
        for id in ["s-1", "s-2", "s-3"] {
            let Some(row) = on_card(world, &brick, AGENT, &format!("acpSession_{id}"))? else {
                fail!("{id} is not listed");
            };
            let (_, y) = brick.at(world, row, 0.5, 0.5)?;
            expect!(y > above, "{id} is not below the one before it");
            above = y;
        }
        expect!(
            on_card(world, &brick, AGENT, "acpMoreSessions")?.is_none(),
            "the last page still offers more"
        );
        Ok(())
    });

    steps.step(
        "a native session was already imported as a thread",
        |world, _, _| {
            // Another client imported it after this one listed it.
            show_sessions(
                world,
                vec![session("hal-c2", "s-1", json!("Fix login"))],
                json!({}),
            )?;
            fake(world).acp_sessions[0]["importedThreadId"] = json!("thread-theirs");
            Ok(())
        },
    );
    steps.step("the user imports that session again", |world, _, _| {
        click_in(world, "acpSession_s-1", "acpImport")?;
        answered(world)
    });
    steps.step("the user is told it was already imported", |world, _, _| {
        expect_toast(world, "ACP session already imported", "")
    });
    steps.step("no second thread is created", |world, _, _| {
        expect!(
            fake(world).acp_imports.len() == 1 && fake(world).acp_created.is_empty(),
            "a second thread was made of the session"
        );
        let label = row_text(world, "acpSession_s-1", "acpImport", "text")?;
        expect!(label == "Imported", "the session offers \"{label}\"");
        Ok(())
    });

    for (ability, lists, fields) in [
        (
            "the agent cannot list sessions",
            false,
            json!({"nativeSessions": {"canList": false}}),
        ),
        (
            "the agent can list but not resume or load",
            true,
            json!({"nativeSessions": {"canLoad": false, "canResume": false}}),
        ),
        (
            "the agent can list but not delete",
            true,
            json!({"nativeSessions": {"canDelete": false}}),
        ),
    ] {
        steps.step(ability, move |world, _, _| {
            fake(world).acp_sessions = vec![session("hal-c2", "s-1", json!("Fix login"))];
            show_agent(world, &["hal-c2"], fields.clone())?;
            expect!(
                acp_section(world)["canList"] == json!(lists),
                "the agent is {}",
                show(&acp_section(world))
            );
            Ok(())
        });
    }
    steps.step("the user opens its native sessions", |world, _, _| {
        let brick = page(world)?;
        expect!(
            on_card(world, &brick, AGENT, "acpSessions")?.is_some(),
            "the card has no section for the agent"
        );
        if on_card(world, &brick, AGENT, "acpListSessions")?.is_some() {
            list(world)?;
        }
        Ok(())
    });
    steps.step("no session list is offered", |world, _, _| {
        let brick = page(world)?;
        expect!(
            on_card(world, &brick, AGENT, "acpListSessions")?.is_none()
                && !shows_session(world, "s-1")?,
            "sessions the agent cannot list are offered"
        );
        Ok(())
    });
    steps.step(
        "sessions are listed (but cannot be imported|without delete)",
        |world, c, _| {
            let import = in_row(world, "acpSession_s-1", "acpImport")?.is_some();
            let delete = in_row(world, "acpSession_s-1", "acpDelete")?.is_some();
            expect!(
                (import, delete) == (c[0] == "without delete", c[0] != "without delete"),
                "the session offers import: {import}, delete: {delete}"
            );
            Ok(())
        },
    );

    steps.step(
        &format!("the agent has a native session titled {Q}"),
        |world, c, _| {
            world.part::<Native>().id = "s-1".into();
            show_sessions(
                world,
                vec![session("hal-c2", "s-1", json!(c[0]))],
                json!({}),
            )
        },
    );
    steps.step(
        &format!("the agent has a native session with no title and the id {Q}"),
        |world, c, _| {
            world.part::<Native>().id = c[0].clone();
            show_sessions(
                world,
                vec![session("hal-c2", &c[0], Value::Null)],
                json!({}),
            )
        },
    );
    steps.step("the user deletes that session", |world, _, _| {
        let row = format!("acpSession_{}", world.part::<Native>().id);
        click_in(world, &row, "acpDelete")
    });
    steps.step(
        &format!("the user is asked to confirm permanently deleting {Q}"),
        |world, c, _| {
            asked(
                world,
                "Delete native session?",
                &format!("Permanently delete native ACP session \"{}\"?", c[0]),
            )?;
            expect!(
                fake(world).acp_deletes.is_empty(),
                "the session is deleted before the user answers"
            );
            Ok(())
        },
    );
    steps.step("the session is still listed", |world, _, _| {
        let id = world.part::<Native>().id.clone();
        expect!(
            world.state("confirmation").is_null() && fake(world).acp_deletes.is_empty(),
            "the session is deleted though the user cancelled"
        );
        expect!(shows_session(world, &id)?, "{id} is not listed");
        Ok(())
    });

    steps.step("the user is importing a native session", |world, _, _| {
        let fake = fake(world);
        fake.hold_imports = true;
        fake.acp_sessions = vec![
            session("hal-c2", "s-1", json!("Fix login")),
            session("hal-c2", "s-2", json!("Fix logout")),
        ];
        show_agent(world, &["hal-c2", "shop"], json!({}))?;
        list(world)?;
        expect!(operations(world)? == [true; 4], "nothing runs yet");
        click_in(world, "acpSession_s-1", "acpImport")?;
        world.wait_for("the import to be asked for", |w| {
            recorded(w).held_imports.len() == 1
        })
    });
    steps.step(
        "listing, importing, deleting and changing project are unavailable until it finishes",
        |world, _, _| {
            let during = operations(world)?;
            expect!(
                during == [false; 4],
                "while importing, list, project, import and delete are {during:?}"
            );
            let held = fake(world).held_imports.remove(0);
            answer_import(&mut world.mc, &held);
            answered(world)?;
            let after = operations(world)?;
            expect!(
                after == [true; 4],
                "once imported, list, project, import and delete are {after:?}"
            );
            Ok(())
        },
    );

    steps.step(
        &format!("the agent refuses to list its sessions with {Q}"),
        |world, c, _| {
            fake(world).acp_refusal = c[0].clone();
            show_agent(world, &["hal-c2"], json!({}))
        },
    );
    steps.step(
        "the user is told the sessions could not be listed and why",
        |world, _, _| {
            let reason = fake(world).acp_refusal.clone();
            expect_toast(world, "Could not list ACP sessions", &reason)
        },
    );
}

/// Whether listing, changing project, and importing and deleting the second
/// session can be done.
fn operations(world: &mut World) -> Outcome<[bool; 4]> {
    let brick = page(world)?;
    let mut can = [false; 4];
    for (at, name) in ["acpListSessions", "acpProject"].iter().enumerate() {
        let Some(item) = on_card(world, &brick, AGENT, name)? else {
            fail!("the card has no {name}");
        };
        can[at] = brick.flag(world, item, "enabled");
    }
    for (at, name) in ["acpImport", "acpDelete"].iter().enumerate() {
        let Some(item) = in_row(world, "acpSession_s-2", name)? else {
            fail!("the second session has no {name}");
        };
        can[at + 2] = brick.flag(world, item, "enabled");
    }
    Ok(can)
}

fn only_sessions_of(world: &mut World, project: &str) -> Outcome {
    for title in ["hal-c2", "shop"] {
        let shown = shows_session(world, &format!("in-{title}"))?;
        expect!(
            shown == (title == project),
            "for {project}, the session of {title} is listed: {shown}; the section is {}",
            show(&acp_section(world))
        );
    }
    Ok(())
}

fn model_providers(steps: &mut Steps) {
    steps.step(
        "the agent offers a configurable model provider",
        |world, _, _| {
            show_model_providers(
                world,
                vec![model_provider("openai", &API_TYPES, Value::Null)],
            )
        },
    );
    steps.step(
        "the user leaves the (API type|base URL) empty",
        |world, c, _| {
            if c[0] == "API type" {
                // An agent that names none leaves nothing to choose.
                fake(world).acp_providers = vec![model_provider("openai", &[], Value::Null)];
                list_model_providers(world)?;
            }
            type_in_row(world, "acpProvider_openai", "acpBaseUrl", GATEWAY)?;
            if c[0] == "base URL" {
                expect!(
                    can_save(world, "acpProvider_openai")?,
                    "an API type and a base URL cannot be saved"
                );
                type_in_row(world, "acpProvider_openai", "acpBaseUrl", "  ")?;
            }
            Ok(())
        },
    );
    steps.step("saving is not possible", |world, _, _| {
        expect!(
            !can_save(world, "acpProvider_openai")?,
            "the model provider can be saved"
        );
        Ok(())
    });

    steps.step(
        "the agent's model provider supports two API types",
        |world, _, _| {
            let set = json!({"apiType": API_TYPES[1], "baseUrl": GATEWAY});
            fake(world).acp_providers = vec![
                model_provider("openai", &API_TYPES, Value::Null),
                model_provider("gateway", &API_TYPES, set),
            ];
            show_agent(world, &["hal-c2"], json!({}))
        },
    );
    steps.step(
        "the user opens the model provider|the user lists the agent's model providers(?: again)?",
        |world, _, _| list_model_providers(world),
    );
    steps.step("only those two API types are offered", |world, _, _| {
        let brick = page(world)?;
        let Some(select) = in_row(world, "acpProvider_openai", "acpApiType")? else {
            fail!("the model provider has no API type");
        };
        let offered =
            hal_c2_shell::json::from_value(world.engine(), &brick.read(world, select, "model"));
        expect!(
            offered == json!(API_TYPES),
            "the API types offered are {}",
            show(&offered)
        );
        Ok(())
    });
    steps.step(
        "a model provider already set shows its current API type and base URL",
        |world, _, _| {
            let row = "acpProvider_gateway";
            let shown = (
                row_text(world, row, "acpApiType", "displayText")?,
                row_text(world, row, "acpBaseUrl", "text")?,
            );
            expect!(
                shown == (API_TYPES[1].to_owned(), GATEWAY.to_owned()),
                "the model provider shows {shown:?}"
            );
            Ok(())
        },
    );

    steps.step(
        "the agent has one model provider configured and one that is not",
        |world, _, _| {
            let set = json!({"apiType": API_TYPES[0], "baseUrl": GATEWAY});
            fake(world).acp_providers = vec![
                model_provider("openai", &API_TYPES, set),
                model_provider("gateway", &API_TYPES, Value::Null),
            ];
            show_agent(world, &["hal-c2"], json!({}))
        },
    );
    steps.step(
        &format!("the configured one is marked {Q} and the other {Q}"),
        |world, c, _| {
            for (id, mark) in [("openai", &c[0]), ("gateway", &c[1])] {
                let line = format!("{id} · {mark}");
                expect!(says(world, &line)?, "the card does not say \"{line}\"");
            }
            Ok(())
        },
    );

    steps.step(
        "the user disables a configured model provider",
        |world, _, _| {
            let set = json!({"apiType": API_TYPES[0], "baseUrl": GATEWAY});
            show_model_providers(world, vec![model_provider("openai", &API_TYPES, set)])?;
            click_in(world, "acpProvider_openai", "acpDisableProvider")
        },
    );
    steps.step(
        "the user is asked to confirm disabling it by name",
        |world, _, _| {
            asked(
                world,
                "Disable ACP provider?",
                "Disable ACP provider \"openai\"?",
            )
        },
    );
    steps.step("the model provider stays configured", |world, _, _| {
        expect!(
            world.state("confirmation").is_null() && fake(world).acp_disables.is_empty(),
            "the model provider is disabled though the user cancelled"
        );
        expect!(
            says(world, "openai · Configured")?,
            "the model provider is no longer shown as configured"
        );
        Ok(())
    });

    steps.step(
        "a model provider was saved with an authorization header",
        |world, _, _| {
            let row = "acpProvider_openai";
            show_model_providers(
                world,
                vec![model_provider("openai", &API_TYPES, Value::Null)],
            )?;
            type_in_row(world, row, "acpBaseUrl", GATEWAY)?;
            type_in_row(
                world,
                row,
                "acpHeaders",
                r#"{"Authorization": "Bearer token"}"#,
            )?;
            click_in(world, row, "acpSaveProvider")?;
            answered(world)?;
            let sent = fake(world).acp_sets.first().cloned().unwrap_or(Value::Null);
            expect!(
                sent["headers"]["Authorization"] == json!("Bearer token"),
                "the agent was sent {}",
                show(&sent)
            );
            Ok(())
        },
    );
    steps.step(
        "the headers field is empty and says headers are write-only",
        |world, _, _| {
            let row = "acpProvider_openai";
            let held = row_text(world, row, "acpHeaders", "text")?;
            let hint = row_text(world, row, "acpHeaders", "placeholderText")?;
            expect!(
                held.is_empty() && hint.contains("write-only"),
                "the headers field holds \"{held}\" and says \"{hint}\""
            );
            Ok(())
        },
    );
}

fn signing_out(steps: &mut Steps) {
    steps.step(
        "the agent can sign out and signs in from (its own terminal|HAL-C2)",
        |world, c, _| {
            let here = c[0] == "HAL-C2";
            show_agent(
                world,
                &["hal-c2"],
                json!({"setup": {"canAuthenticate": here}}),
            )
        },
    );
    steps.step(
        "the user opens the agent's native sessions",
        |world, _, _| list(world),
    );
    steps.step("logging out is (not )?offered", |world, c, _| {
        let brick = page(world)?;
        let offered = on_card(world, &brick, AGENT, "acpLogout")?.is_some();
        expect!(
            offered == c[0].is_empty(),
            "logging out is offered: {offered}"
        );
        Ok(())
    });
}

pub fn register(steps: &mut Steps) {
    sessions(steps);
    model_providers(steps);
    signing_out(steps);
}
