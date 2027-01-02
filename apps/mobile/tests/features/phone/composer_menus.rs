//! The composer's suggestion menu by touch (mobile/composer.feature): what a
//! trigger typed in the phone's field offers, read from the rows it draws,
//! and what a touch on one does.

use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::controllers::workspace as shell_workspace;
use ljos::prelude::ObjectId;
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::composer::{
    commands_of, composer, input_text, last_dispatch, screen_texts, select_all, update_row,
};
use crate::phone::composer_drafts::{OfferedRow, menu_drawn, menu_said, suggestions};
use crate::phone::composer_phone::send_touched;
use crate::phone::question::{ask, offering, wait_title};
use crate::phone::thread::{editor, have_thread};
use crate::phone::worktree::{pick_base, popup_up};
use crate::phone::{PhoneWorld, Scenario};
use crate::steps::composer_picker::model_picker_shown_open;
use crate::steps::context_references::{
    add_command, add_skill, ensure_provider, name_of, provider_published, publish,
};
use crate::steps::fake_files::fake_files;
use crate::steps::settings::publish_providers;
use crate::steps::workspace::seed_branches;
use crate::steps::{move_, provider_models, review_diff, theme, usage_limits_command};
use crate::world::World;
use crate::{expect, fail};

/// The thread an agent started, by an id as the MC makes them.
const AGENTS_THREAD: &str = "thread:mcp:thread-1:launch:review/é (1)";
/// The worktree the draft is switched to, and its branch.
const OTHER_BRANCH: &str = "feat-cart";
const OTHER_WORKTREE: &str = "/work/shop-worktrees/feat-cart";

/// Whether a Given gave the thread its provider (a World part).
#[derive(Default)]
struct ProviderGiven(bool);

fn ours(world: &mut World) -> bool {
    world.part::<Scenario>().file == "mobile/composer.feature"
}

/// The user types `typed` in the composer over what it held.
fn type_over(world: &mut World, typed: &str) -> Outcome {
    let input = editor(world)?;
    world.touch_item(input)?;
    if !input_text(world).is_empty() {
        select_all(world)?;
    }
    world.type_text(typed)?;
    world.sync()?;
    let reads = input_text(world);
    expect!(reads == typed, "the composer reads \"{reads}\"");
    Ok(())
}

/// The menu's row reading `label`, as drawn.
fn row_of(world: &World, label: &str) -> Option<ObjectId> {
    if !menu_drawn(world) {
        return None;
    }
    world.find_under(world.find("suggestionList")?, |engine, item| {
        engine.to_js_string(&engine.read_by_name(item, "text")) == label
    })
}

/// The labels of the suggestions named `name`: "review", "/model" or
/// "skill:review".
fn labels_named(world: &World, name: &str) -> Vec<String> {
    suggestions(world)
        .iter()
        .filter(|item| {
            let label = text(&item["label"]);
            label == name || label.strip_prefix('/') == Some(name) || name_of(item) == name
        })
        .map(|item| text(&item["label"]))
        .collect()
}

/// Waits for a drawn row named `name`, which "the user chooses it" touches.
fn wait_offered(world: &mut World, name: &str) -> Outcome {
    let drawn = |w: &World| {
        labels_named(w, name)
            .into_iter()
            .find(|label| row_of(w, label).is_some())
    };
    world.wait_until(
        |w| drawn(w).is_some(),
        |w| format!("{name} to be offered; {}", menu_said(w)),
    )?;
    world.part::<OfferedRow>().0 = drawn(world).unwrap_or_default();
    Ok(())
}

fn touch_row(world: &mut World, label: &str) -> Outcome {
    world.wait_until(
        |w| row_of(w, label).is_some(),
        |w| format!("the row {label}; {}", menu_said(w)),
    )?;
    let Some(row) = row_of(world, label) else {
        fail!("the row {label} went away");
    };
    world.touch_item(row)?;
    world.sync()
}

/// The thread runs on Codex, one of `providers`.
fn on_codex(world: &mut World, providers: Vec<Json>) -> Outcome {
    world.part::<ProviderGiven>().0 = true;
    publish_providers(&mut world.mc, providers);
    update_row(
        world,
        json!({"modelSelection": {"instanceId": "codex", "model": "gpt-5"}}),
    )
}

/// A provider with a command and a skill, where the scenario names none.
fn some_provider(world: &mut World) -> Outcome {
    if world.part::<ProviderGiven>().0 || provider_published(world) {
        return Ok(());
    }
    add_command(world, "compact");
    add_skill(world, "review", json!({}));
    ensure_provider(world)
}

/// The ids of the thread records the draft's text links to.
fn linked(world: &World) -> Vec<String> {
    text(&composer(world)["text"])
        .split("](hal-c2-context://v1/thread/")
        .skip(1)
        .filter_map(|rest| rest.split_once(')').map(|(id, _)| id.to_owned()))
        .collect()
}

fn files_offered(world: &World) -> Vec<String> {
    suggestions(world)
        .iter()
        .map(|item| text(&item["label"]))
        .collect()
}

fn register_offers(steps: &mut Steps) {
    steps.step(
        &format!("the user types {Q} in the composer"),
        |world, c, _| {
            some_provider(world)?;
            type_over(world, &c[0])
        },
    );
    steps.step(
        "the user is offered matching (commands|skills)",
        |world, c, _| {
            if c[0] == "commands" {
                wait_offered(world, "/model")?;
                return wait_offered(world, "/compact");
            }
            wait_offered(world, "review")?;
            let kinds: Vec<String> = suggestions(world)
                .iter()
                .map(|item| text(&item["kind"]))
                .collect();
            expect!(
                kinds.iter().all(|kind| kind == "skill"),
                "the menu offers {kinds:?}"
            );
            Ok(())
        },
    );
    // A skill, by its name.
    steps.surface_step("\"([a-z][a-z:-]*)\" is offered", |world, c, _| {
        if ours(world) {
            return wait_offered(world, &c[0]);
        }
        move_::expect_offered(world, &c[0])
    });
    steps.surface_step(&format!("{Q} is still offered"), |world, c, _| {
        if !ours(world) {
            return provider_models::expect_only_offered(world, &c[0]);
        }
        wait_offered(world, &c[0])
    });
    steps.surface_step(&format!("{Q} is offered once"), |world, c, _| {
        if !ours(world) {
            return review_diff::expect_base_offered_once(world, &c[0]);
        }
        wait_offered(world, &c[0])?;
        let labels = labels_named(world, &c[0]);
        expect!(labels.len() == 1, "the menu offers {labels:?}");
        Ok(())
    });
    steps.step(&format!("{Q} is offered first"), |world, c, _| {
        wait_offered(world, &c[0])?;
        let first = suggestions(world).first().map(name_of).unwrap_or_default();
        expect!(first == c[0], "{first} is first; {}", menu_said(world));
        Ok(())
    });
    steps.surface_step(
        "\"(/plan|old-review)\" and \"(/default|internal)\" are not offered",
        |world, c, _| {
            // The menu has answered: it draws what it does offer.
            world.wait_until(
                |w| menu_drawn(w) && !suggestions(w).is_empty(),
                |w| format!("the menu to answer; {}", menu_said(w)),
            )?;
            for name in [&c[0], &c[1]] {
                let labels = labels_named(world, name);
                expect!(labels.is_empty(), "the menu offers {labels:?}");
            }
            Ok(())
        },
    );

    steps.step(
        "the selected agent has no separate plan mode",
        |world, _, _| {
            // The setting is on, so only the agent decides.
            let engine = world.engine().clone();
            Settings::of(&engine).write_device(&engine, "planModeEnabled", json!(true));
            on_codex(
                world,
                vec![json!({
                    "instanceId": "codex", "driver": "codex", "displayName": "Codex",
                    "enabled": true, "installed": true, "status": "ready",
                    "showInteractionModeToggle": false,
                    "models": [{"slug": "gpt-5", "name": "GPT-5"}],
                })],
            )
        },
    );
    steps.step(
        &format!("the provider reports the skill {Q} from two places"),
        |world, c, _| {
            for (scope, home) in [("repo", "/work/shop"), ("user", "/home/sam")] {
                let path = format!("{home}/.codex/skills/{}", c[0]);
                add_skill(world, &c[0], json!({"scope": scope, "path": path}));
            }
            publish(world)
        },
    );
    steps.step(
        &format!("the provider reports a disabled skill {Q} and a skill {Q} the user may not run"),
        |world, c, _| {
            add_skill(world, &c[0], json!({"enabled": false}));
            add_skill(world, &c[1], json!({"userInvocable": false}));
            publish(world)
        },
    );
}

fn register_choices(steps: &mut Steps) {
    steps.step(
        &format!("the user chooses the built-in command {Q} from the composer"),
        |world, c, _| {
            // Going back to building is a change only from planning.
            if c[0] == "/default" {
                type_over(world, "/plan")?;
                touch_row(world, "/plan")?;
                world.wait_until(
                    |w| composer(w)["interactionMode"] == "plan",
                    |w| format!("planning; the composer is {}", show(&composer(w))),
                )?;
            }
            type_over(world, &c[0])?;
            touch_row(world, &c[0])
        },
    );
    steps.surface_step("the user is asked to choose a model", |world, _, _| {
        if !ours(world) {
            let opened = model_picker_shown_open(world)?;
            expect!(opened, "the model picker to open");
            return Ok(());
        }
        world.wait_until(
            |w| popup_up(w, "modelPicker"),
            |w| format!("the model picker; the screen says: {}", screen_texts(w)),
        )
    });
    steps.step(
        "the selected agent has limits that HAL-C2 can show",
        |world, _, _| {
            let providers = usage_limits_command::providers(world);
            on_codex(world, providers)
        },
    );
    steps.surface_step("the user chooses \"(/[^\"]*)\"", |world, c, _| {
        if ours(world) {
            type_over(world, &c[0])?;
            return touch_row(world, &c[0]);
        }
        theme::choose_named(world, &c[0])
    });
    steps.step("the command is removed from the draft", |world, _, _| {
        world.wait_until(
            |w| input_text(w).is_empty() && text(&composer(w)["text"]).is_empty(),
            |w| format!("an empty composer; it reads \"{}\"", input_text(w)),
        )
    });
    steps.step("the thread's usage limits are shown", |world, _, _| {
        world.wait_until(
            |w| {
                w.find("composerUsageLimits").is_some_and(|panel| {
                    w.flag(panel, "visible")
                        && w.find_under(panel, |engine, item| {
                            engine
                                .to_js_string(&engine.read_by_name(item, "text"))
                                .to_string()
                                .contains("60% left")
                        })
                        .is_some()
                })
            },
            |w| {
                format!(
                    "60% of the limit left; the screen says: {}",
                    screen_texts(w)
                )
            },
        )?;
        let sent = commands_of(world, "message.dispatch")?;
        expect!(sent.is_empty(), "the MC was sent {}", show(&json!(sent)));
        Ok(())
    });

    steps.step(
        &format!("an agent started the thread {Q} whose id holds characters a reference cannot"),
        |world, c, _| {
            let row = json!({
                "id": AGENTS_THREAD, "title": c[0], "projectId": "shop",
                "createdAt": "2026-09-23T09:00:00Z", "updatedAt": "2026-09-23T09:00:00Z",
            });
            world.mc.threads.insert(AGENTS_THREAD.into(), row.clone());
            world.mc.send_row(AGENTS_THREAD, &row);
            world.sync()?;
            let id = have_thread(world, &c[0]);
            expect!(id == AGENTS_THREAD, "{} is the thread {id}", c[0]);
            Ok(())
        },
    );
    steps.step(
        "choosing it again reuses the same reference",
        |world, _, _| {
            // The step before sent its draft: a new one names it twice.
            let title = text(&world.mc.threads[AGENTS_THREAD]["title"]);
            let before = commands_of(world, "message.dispatch")?.len();
            let input = editor(world)?;
            world.touch_item(input)?;
            for times in 1..=2 {
                world.type_text("@")?;
                touch_row(world, &title)?;
                world.wait_until(
                    |w| linked(w).len() == times,
                    |w| format!("{times} links; the composer is {}", show(&composer(w))),
                )?;
            }
            let ids = linked(world);
            expect!(
                ids[0] == ids[1]
                    && ids[0]
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'),
                "the draft links {ids:?}"
            );
            send_touched(world)?;
            world.wait_until(
                |w| {
                    let sent = |c: &&Json| c["type"] == "message.dispatch";
                    w.mc.commands.iter().filter(sent).count() > before
                },
                |w| format!("the message; the MC has {}", w.describe_commands()),
            )?;
            let records = last_dispatch(world)?["context"]["records"].clone();
            expect!(
                records.as_array().is_some_and(|r| r.len() == 1)
                    && show(&records[0]).contains(AGENTS_THREAD),
                "the message carries {}",
                show(&records)
            );
            Ok(())
        },
    );
}

/// What takes the menu away while its trigger is still in the draft.
fn register_endings(steps: &mut Steps) {
    steps.step("typing \"\\$\" offers skills", |world, _, _| {
        some_provider(world)?;
        type_over(world, "$")?;
        wait_offered(world, "review")
    });
    steps.step(
        "the agent asks a question and its card replaces the composer",
        |world, _, _| {
            let asked = offering("Which database?", &["Postgres", "SQLite"], false, false);
            ask(world, vec![asked], "live")?;
            wait_title(world, "Which database?")
        },
    );
    steps.step("the list of skills is no longer shown", |world, _, _| {
        world.sync()?;
        let skill = world.part::<OfferedRow>().0.clone();
        expect!(
            !skill.is_empty() && !menu_drawn(world) && !world.texts().contains(&skill),
            "{}",
            menu_said(world)
        );
        Ok(())
    });

    steps.step(
        "the user typed \"@src\" in a mobile draft and suggestions from the original worktree are shown",
        |world, _, _| {
            seed_branches(world, "shop", &["main", OTHER_BRANCH], "main");
            // The other branch is checked out in a worktree of its own.
            world.mc.on_rpc("vcs.listRefs", |mc, rpc| {
                let query = text(&rpc.payload["query"]);
                let refs: Vec<Json> = [("main", "/work/shop"), (OTHER_BRANCH, OTHER_WORKTREE)]
                    .iter()
                    .filter(|(name, _)| name.contains(&query))
                    .map(|(name, path)| {
                        json!({"name": name, "current": *name == "main",
                               "isDefault": *name == "main", "isRemote": false,
                               "worktreePath": path})
                    })
                    .collect();
                mc.reply(
                    rpc,
                    json!({"refs": refs, "isRepo": true, "hasPrimaryRemote": false,
                           "nextCursor": null, "totalCount": refs.len()}),
                );
                Ok(())
            });
            fake_files(&mut world.mc)
                .files
                .insert("src/cart.ts".into(), "export {}\n".into());
            world.open_draft("shop")?;
            world.wait_until(
                |w| w.state("route")["kind"] == "draft",
                |w| format!("a draft; the route is {}", show(&w.state("route"))),
            )?;
            type_over(world, "@src")?;
            world.wait_until(
                |w| {
                    files_offered(w)
                        .first()
                        .is_some_and(|label| row_of(w, label).is_some())
                },
                |w| format!("the files; {}", menu_said(w)),
            )
        },
    );
    steps.step(
        "the user switches the draft to a different worktree in the branch picker",
        |world, _, _| {
            // The new worktree's own answer stays out until the check.
            world.mc.hold("search");
            pick_base(world, OTHER_BRANCH)?;
            let draft = text(&world.state("route")["draftId"]);
            let checkout = shell_workspace::checkout(world.engine(), &draft);
            expect!(
                checkout.worktree_path.as_deref() == Some(OTHER_WORKTREE),
                "the draft is in {:?}",
                checkout.worktree_path
            );
            Ok(())
        },
    );
    steps.step(
        "the previous worktree's file suggestions disappear immediately instead of remaining selectable",
        |world, _, _| {
            let input = editor(world)?;
            world.touch_item(input)?;
            let offered = files_offered(world);
            expect!(offered.is_empty(), "the menu offers {offered:?}");
            // The draft still asks for them: the new worktree's come.
            expect!(input_text(world) == "@src", "\"{}\"", input_text(world));
            world.mc.answer_held();
            world.wait_until(
                |w| !files_offered(w).is_empty(),
                |w| format!("the new worktree's files; {}", menu_said(w)),
            )
        },
    );
}

pub fn register(steps: &mut Steps) {
    register_offers(steps);
    register_choices(steps);
    register_endings(steps);
}
