//! The native Storage settings section and the settings scope it follows:
//! the @desktop and @shared scenarios of features/settings/storage.feature
//! and the scope ones of features/settings/scopes-and-inheritance.feature it
//! delivers. Other machines are members of the cluster, each with its own
//! settings document. desktop-qt's StorageSettingsSteps.cpp.

use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::settings_scope::SettingsScope;
use serde_json::{Map, Value, json};

use crate::expect;
use crate::fake_mc::{FakeMc, Rpc};
use crate::harness::{Outcome, Q, Steps, at, show};
use crate::steps::settings::{document_of, fake_config, send_config};
use crate::steps::settings_rows::expect_row_locked;
use crate::steps::settings_scoped_rows::with_capabilities;
use crate::world::World;

fn supported() -> Value {
    json!({"storageCleanup": true, "projectWorktreeCleanup": true})
}

fn storage(world: &World) -> Value {
    world.state("storageSettings")
}

fn scope(world: &World) -> Value {
    world.state("settingsScope")
}

fn is_empty(value: &Value) -> bool {
    value.is_null() || value.as_object().is_some_and(Map::is_empty)
}

/// This machine, supporting storage cleanup unless told otherwise.
fn support_here(world: &mut World, capabilities: Value) {
    let fake = fake_config(&mut world.mc);
    fake.config = with_capabilities(fake.config.clone(), capabilities);
}

/// Another machine of the cluster, named `name`, with its own settings.
pub(crate) fn join_machine(world: &mut World, name: &str) {
    let fake = fake_config(&mut world.mc);
    let config = fake.elsewhere.remove(name).unwrap_or_default();
    fake.elsewhere
        .insert(name.to_owned(), with_capabilities(config, supported()));
    document_of(&mut world.mc, name);
    world.mc.join_named(name);
}

fn set_cleanup(world: &mut World, environment: &str, key: &str, value: Value) {
    let document = document_of(&mut world.mc, environment);
    let mut cleanup = document
        .settings
        .get("storageCleanup")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    cleanup.insert(key.to_owned(), value);
    document
        .settings
        .insert("storageCleanup".into(), Value::Object(cleanup));
}

fn cleanup_of(world: &mut World, environment: &str, key: &str) -> Value {
    let settings = if environment == world.mc.environment_id {
        fake_config(&mut world.mc).settings.clone()
    } else {
        document_of(&mut world.mc, environment).settings.clone()
    };
    settings
        .get("storageCleanup")
        .map_or(Value::Null, |c| c[key].clone())
}

pub(crate) fn open_storage(world: &mut World) -> Outcome {
    if world.shell_subscriptions() == 0 {
        world.connect()?;
        world.sync()?;
    }
    // Another scoped section that is open stays: the scope is shared.
    if at(&world.state("route"), "kind") != "settings" {
        let _ = hal_c2_shell::controller::with::<Navigation, _>(world.engine(), |n, engine| {
            n.open(engine, Route::Settings("/settings/storage".into()))
        });
    }
    world.sync_until_with(
        |w| !is_empty(&scope(w)) && !is_empty(&storage(w)),
        |w| format!("storage settings to show; they are {}", show(&storage(w))),
    )
}

/// The scope's rows of `list` whose `field` is `value`: their `pick`.
fn offered(world: &World, list: &str, field: &str, value: &str, pick: &str) -> Option<String> {
    scope(world)[list]
        .as_array()?
        .iter()
        .find(|row| row[field] == value)
        .and_then(|row| row[pick].as_str().map(str::to_owned))
}

/// The scope's environment named `label`, "" for all.
fn choose_environment(world: &mut World, label: &str) -> Outcome {
    let mut id = String::new();
    if !label.is_empty() {
        world.sync_until_with(
            |w| offered(w, "environments", "label", label, "id").is_some(),
            |w| format!("{label} to be offered; the scope is {}", show(&scope(w))),
        )?;
        id = offered(world, "environments", "label", label, "id").unwrap_or_default();
    }
    world.dispatch("settingsScope.environment", json!({"id": id}))
}

fn choose_project(world: &mut World, title: &str) -> Outcome {
    let mut key = String::new();
    if !title.is_empty() {
        world.sync_until_with(
            |w| offered(w, "projects", "title", title, "key").is_some(),
            |w| format!("{title} to be offered; the scope is {}", show(&scope(w))),
        )?;
        key = offered(world, "projects", "title", title, "key").unwrap_or_default();
    }
    world.dispatch("settingsScope.project", json!({"key": key}))
}

fn rule(world: &World, key: &str) -> Value {
    for group in ["worktrees", "artifacts"] {
        if let Some(row) = storage(world)[group]
            .as_array()
            .and_then(|rows| rows.iter().find(|row| row["key"] == key))
        {
            return row.clone();
        }
    }
    Value::Null
}

/// Until the section is ready on `targets` environments and each of them has
/// sent its settings: "ready" needs only one, and a change counts a target
/// that has not answered as one that could not save ("Not connected.").
fn wait_ready(world: &mut World, targets: usize) -> Outcome {
    world.sync_until_with(
        |w| {
            let scope_of = SettingsScope::of(w.engine());
            storage(w)["status"] == "ready"
                && scope(w)["editable"] == json!(true)
                && scope_of.targets().len() == targets
                && scope_of.read(|_, _| None).known == targets
        },
        |w| {
            format!(
                "storage settings to be ready on {targets} environments; they are {}, the scope {}",
                show(&storage(w)),
                show(&scope(w))
            )
        },
    )
}

fn project_row(name: &str) -> Value {
    json!({"id": name, "title": name, "workspaceRoot": format!("/work/{name}"),
           "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z",
           "scripts": []})
}

fn change(world: &mut World) -> Outcome {
    world.dispatch(
        "storageSettings.set",
        json!({"key": "worktreeOnMerge", "value": true}),
    )
}

/// What the storage steps keep on the fake MC: the worktree an outline
/// gives the next Delete now, the Delete now calls held unanswered, how many
/// came, and the writes seen when a step started watching them.
#[derive(Default)]
struct FakeStorage {
    changes: String,
    /// The worktree each machine kept, for the results that name their machine.
    named: String,
    held: Vec<Rpc>,
    calls: usize,
    writes_before: usize,
}

fn fake_storage(mc: &mut FakeMc) -> &mut FakeStorage {
    mc.part::<FakeStorage>()
}

/// What the MC keeps a worktree with `changes` for under `choice`. The
/// MC's own run of the outline proves the rule; this answer only lets the
/// clients show the outcome of the choice they saved.
fn kept_for(choice: &str, changes: &str) -> bool {
    let unpushed = changes.contains("unpushed commits");
    match choice {
        "tracked-changes" => unpushed || changes == "an edited tracked file",
        "uncommitted-changes" => {
            unpushed || changes == "an untracked file" || changes == "an edited tracked file"
        }
        _ => changes != "only \"node_modules\"",
    }
}

/// `hal-c2.deleteStorageNow`: held until a step answers it.
fn delete_now(mc: &mut FakeMc, rpc: &Rpc) -> Outcome {
    let storage = fake_storage(mc);
    storage.calls += 1;
    storage.held.push(rpc.clone());
    Ok(())
}

/// Until the client's Delete now has reached the fake MC.
fn wait_asked(world: &mut World) -> Outcome {
    world.sync_until_with(
        |w| {
            w.mc.peek::<FakeStorage>()
                .is_some_and(|f| !f.held.is_empty())
        },
        |w| format!("Delete now to be sent; storage is {}", show(&storage(w))),
    )
}

fn answer_delete_now(world: &mut World) -> Outcome {
    wait_asked(world)?;
    let choice = fake_config(&mut world.mc)
        .settings
        .get("storageCleanup")
        .map_or(Value::Null, |c| c["worktreeKeepWhen"].clone());
    let fake = fake_storage(&mut world.mc);
    let held = std::mem::take(&mut fake.held);
    let changes = fake.changes.clone();
    let named = fake.named.clone();
    if !named.is_empty() {
        for rpc in held {
            let here = rpc.environment.is_empty() || rpc.environment == world.mc.environment_id;
            let machine = if here {
                "laptop".to_owned()
            } else {
                rpc.environment.clone()
            };
            let checkout = format!("/home/user/{machine}/shop");
            let entry = json!({"kind": "worktree", "outcome": "kept", "reason": "Has local changes",
                "machine": machine, "environmentId": if here { world.mc.environment_id.clone() } else { rpc.environment.clone() },
                "projectPath": checkout, "path": format!("{checkout}/.worktrees/{named}"),
                "threadId": format!("th-{machine}"), "threadTitle": format!("cart on {machine}"), "bytes": null});
            world
                .mc
                .reply(&rpc, json!({"entries": [entry], "bytesRecovered": 0}));
        }
        return world.sync_until_with(
            |w| storage(w)["lastRun"]["running"] == json!(false),
            |w| format!("Delete now to finish; storage is {}", show(&storage(w))),
        );
    }
    let report = if changes.is_empty() {
        json!({"entries": [
            {"kind": "worktree", "outcome": "removed", "reason": "Inactive for 9 days", "path": "/work/.worktrees/removed", "threadTitle": "removed work", "bytes": 1_572_864},
            {"kind": "worktree", "outcome": "kept", "reason": "Has local changes", "path": "/work/.worktrees/kept", "threadTitle": "kept work", "bytes": null},
            {"kind": "worktree", "outcome": "failed", "reason": "the disk said no", "path": "/work/.worktrees/failing", "threadTitle": "failing work", "bytes": null},
        ], "bytesRecovered": 1_572_864})
    } else {
        let kept = kept_for(choice.as_str().unwrap_or(""), &changes);
        json!({"entries": [{"kind": "worktree", "outcome": if kept { "kept" } else { "removed" },
                             "path": "/work/.worktrees/idle", "threadTitle": "idle work", "bytes": if kept { 0 } else { 4096 }}],
               "bytesRecovered": if kept { 0 } else { 4096 }})
    };
    for rpc in held {
        world.mc.reply(&rpc, report.clone());
    }
    world.sync_until_with(
        |w| storage(w)["lastRun"]["running"] == json!(false),
        |w| format!("Delete now to finish; storage is {}", show(&storage(w))),
    )
}

fn saved_cleanup(world: &World, key: &str) -> Value {
    world
        .mc
        .peek::<crate::steps::settings::FakeConfig>()
        .and_then(|fake| fake.settings.get("storageCleanup").map(|c| c[key].clone()))
        .unwrap_or(Value::Null)
}

fn wait_saved(world: &mut World, key: &str, value: Value) -> Outcome {
    let key = key.to_owned();
    world.sync_until_with(
        |w| saved_cleanup(w, &key) == value,
        |w| {
            format!(
                "{key} to be saved as {value}; it is {}",
                saved_cleanup(w, &key)
            )
        },
    )
}

/// The writes of `key` this machine's MC has had since a step began watching.
fn writes_of(world: &mut World, key: &str) -> Vec<Value> {
    let before = fake_storage(&mut world.mc).writes_before;
    fake_config(&mut world.mc).writes[before..]
        .iter()
        .map(|w| w["settings"]["storageCleanup"][key].clone())
        .collect()
}

fn watch_writes(world: &mut World) {
    let writes = fake_config(&mut world.mc).writes.len();
    fake_storage(&mut world.mc).writes_before = writes;
}

/// This machine's own storage settings, ready to change.
fn open_here(world: &mut World) -> Outcome {
    open_storage(world)?;
    wait_ready(world, 1)
}

fn retention_key(rule: &str) -> &'static str {
    match rule {
        "old browser artifacts" | "browser artifacts" => "browserArtifactsAfterDays",
        "old rotated logs" | "rotated logs" => "logsAfterDays",
        "inactive worktrees" => "worktreeAfterDays",
        _ => "worktreeSettledAfterDays",
    }
}

/// Switches a retention rule on and keeps the age it shows (Enter).
fn turn_on(world: &mut World, key: &str) -> Outcome {
    world.dispatch("storageSettings.draft", json!({"key": key, "on": true}))?;
    world.dispatch("storageSettings.commit", json!({"key": key}))
}

fn seed_cleanup(world: &mut World, key: &str, value: Value) {
    let fake = fake_config(&mut world.mc);
    let mut cleanup = fake
        .settings
        .get("storageCleanup")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    cleanup.insert(key.to_owned(), value);
    fake.settings
        .insert("storageCleanup".into(), Value::Object(cleanup));
}

fn project_mode(world: &World) -> Value {
    storage(world)["mode"].clone()
}

/// The project scope for `title` on this machine, ready to change.
fn open_project(world: &mut World, title: &str) -> Outcome {
    open_storage(world)?;
    choose_project(world, title)?;
    world.sync_until_with(
        |w| storage(w)["projectScope"] == json!(true) && storage(w)["status"] != "loading",
        |w| format!("the project scope; storage is {}", show(&storage(w))),
    )
}

fn policy_of(world: &World, project: &str) -> Option<Value> {
    let fake = world.mc.peek::<crate::steps::settings::FakeConfig>()?;
    SettingsScope::override_of(&fake.settings, project, "worktreeCleanup")
}

fn worktree_rows(world: &World) -> usize {
    storage(world)["worktrees"].as_array().map_or(0, Vec::len)
}

pub fn register(steps: &mut Steps) {
    steps.extension(|mc| mc.on_rpc("hal-c2.deleteStorageNow", delete_now));

    // storage.feature
    steps.step(&format!("an MC with a project {Q}"), |world, c, _| {
        support_here(world, supported());
        world.mc.projects.insert(c[0].clone(), project_row(&c[0]));
        Ok(())
    });
    steps.step(
        &format!("{Q} deletes inactive worktrees and {Q} does not"),
        |world, c, _| {
            for name in [&c[0], &c[1]] {
                join_machine(world, name);
            }
            set_cleanup(world, &c[0], "worktreeAfterDays", json!(8));
            set_cleanup(world, &c[1], "worktreeAfterDays", Value::Null);
            Ok(())
        },
    );
    steps.step(
        "the user views storage settings for both machines",
        |world, _, _| {
            open_storage(world)?;
            world.sync_until_with(
                |w| scope(w)["environments"].as_array().map(Vec::len) == Some(3),
                |w| format!("three environments; the scope is {}", show(&scope(w))),
            )?;
            choose_environment(world, "")
        },
    );
    steps.step("that rule shows as mixed", |world, _, _| {
        world.sync_until_with(
            |w| rule(w, "worktreeAfterDays")["mixed"] == json!(true),
            |w| {
                format!(
                    "inactive worktrees to be mixed; storage is {}",
                    show(&storage(w))
                )
            },
        )?;
        expect!(
            rule(world, "worktreeOnMerge")["mixed"] != json!(true),
            "rules set alike to stay unmixed; storage is {}",
            show(&storage(world))
        );
        Ok(())
    });
    steps.step(
        "the selected machine does not support storage cleanup",
        |world, _, _| {
            support_here(world, json!({}));
            Ok(())
        },
    );
    steps.step("the user opens storage settings", |world, _, _| {
        open_storage(world)
    });
    steps.step("the user opens the storage settings", |world, _, _| {
        open_storage(world)
    });
    steps.step(
        "the worktree location is at the top of the worktrees section, empty for the default",
        |world, _, _| {
            world.sync_until_with(
                |w| storage(w)["status"] == "ready" && !storage(w)["worktreesDirectory"].is_null(),
                |w| {
                    format!(
                        "the worktree location to show; storage is {}",
                        show(&storage(w))
                    )
                },
            )?;
            expect!(
                storage(world)["worktreesDirectory"] == json!({"value": "", "mixed": false}),
                "an empty worktree location; storage is {}",
                show(&storage(world))
            );
            // Typing a folder saves it on this machine's own document.
            world.dispatch(
                "storageSettings.worktreesDirectory",
                json!({"folder": " /mnt/external/worktrees "}),
            )?;
            let saved = |w: &World| {
                w.mc.peek::<crate::steps::settings::FakeConfig>()
                    .and_then(|fake| fake.settings.get("worktreesDirectory").cloned())
                    .unwrap_or_default()
            };
            world.sync_until_with(
                |w| saved(w) == json!("/mnt/external/worktrees"),
                move |w| format!("the worktree location to be saved; it is {}", saved(w)),
            )
        },
    );
    steps.step("it is hidden at project scope", |world, _, _| {
        open_project(world, "api")?;
        expect!(
            storage(world)["worktreesDirectory"].is_null(),
            "no worktree location at project scope; storage is {}",
            show(&storage(world))
        );
        Ok(())
    });
    steps.step(
        "deleting idle threads' temporary files reads 7 days",
        |world, _, _| {
            world.sync_until_with(
                |w| rule(w, "threadTempAfterDays")["value"] == json!(7),
                |w| {
                    format!(
                        "idle threads' temporary files at 7 days; storage is {}",
                        show(&storage(w))
                    )
                },
            )
        },
    );
    steps.step(
        &format!("the machine's temporary files folder is set to {Q}"),
        |world, c, _| {
            // This machine's document is the fake's own settings.
            let fake = fake_config(&mut world.mc);
            let mut cleanup = fake
                .settings
                .get("storageCleanup")
                .and_then(Value::as_object)
                .cloned()
                .unwrap_or_default();
            cleanup.insert("temporaryFilesFolder".into(), json!(c[0]));
            fake.settings
                .insert("storageCleanup".into(), Value::Object(cleanup));
            Ok(())
        },
    );
    steps.step(
        &format!("the user sets the temporary files folder to {Q}"),
        |world, c, _| {
            // The page shows the field once the documents are read; a change
            // before that has nothing to edit.
            world.sync_until_with(
                |w| {
                    storage(w)["status"] == "ready" && !storage(w)["temporaryFilesFolder"].is_null()
                },
                |w| format!("the folder to be offered; storage is {}", show(&storage(w))),
            )?;
            world.dispatch(
                "storageSettings.temporaryFilesFolder",
                json!({"folder": c[0]}),
            )
        },
    );
    steps.step(
        &format!("the machine's temporary files folder is {Q}"),
        |world, c, _| {
            let folder = |w: &World| {
                w.mc.peek::<crate::steps::settings::FakeConfig>()
                    .and_then(|fake| {
                        fake.settings
                            .get("storageCleanup")
                            .and_then(|cleanup| cleanup["temporaryFilesFolder"].as_str())
                            .map(str::to_owned)
                    })
                    .unwrap_or_default()
            };
            world.sync_until_with(
                |w| folder(w) == c[0],
                move |w| format!("the folder to be saved; it is {}", folder(w)),
            )
        },
    );
    steps.step(
        "the user is asked to update that machine first",
        |world, _, _| {
            world.sync_until_with(
                |w| storage(w)["status"] == "unsupported",
                |w| {
                    format!(
                        "storage settings to ask for an update; they are {}",
                        show(&storage(w))
                    )
                },
            )?;
            expect!(
                storage(world)["notice"]
                    .as_str()
                    .is_some_and(|n| n.starts_with("Update the selected environments")),
                "the update notice; storage is {}",
                show(&storage(world))
            );
            Ok(())
        },
    );

    // scopes-and-inheritance.feature, through the Storage section.
    steps.step(
        &format!("the user has environments {Q} and {Q}"),
        |world, c, _| {
            support_here(world, supported());
            for name in [&c[0], &c[1]] {
                join_machine(world, name);
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the project {Q} has a checkout on each environment"),
        |world, c, _| {
            for environment in world.mc.members.clone() {
                let id = format!("{}-{environment}", c[0]);
                let mut row = project_row(&c[0]);
                row["id"] = json!(id);
                // One repository, so its checkouts are one project.
                row["repositoryIdentity"] = json!({
                    "canonicalKey": format!("github.com/hal-c2/{}", c[0]),
                    "rootPath": format!("/work/{}", c[0]),
                    "name": c[0],
                });
                world
                    .mc
                    .send_peer_row_of(&environment, &id, &row, "project");
            }
            // And another project, only here.
            world.mc.projects.insert("docs".into(), project_row("docs"));
            Ok(())
        },
    );
    steps.step(
        &format!("the user is editing settings for {Q} on {Q}"),
        |world, c, _| {
            open_storage(world)?;
            choose_project(world, &c[0])?;
            choose_environment(world, &c[1])?;
            world.sync_until_with(
                |w| scope(w)["kind"] == "project",
                |w| format!("the project scope; it is {}", show(&scope(w))),
            )
        },
    );
    steps.step(
        &format!("the user chooses the environment {Q}"),
        |world, c, _| choose_environment(world, &c[0]),
    );
    steps.step("the user chooses all environments", |world, _, _| {
        choose_environment(world, "")
    });
    steps.step("the user chooses all projects", |world, _, _| {
        choose_project(world, "")
    });
    steps.step(&format!("settings apply to {Q} on {Q}"), |world, c, _| {
        world.sync_until_with(
            |w| {
                let now = scope(w);
                now["projectLabel"] == c[0].as_str()
                    && now["environmentLabel"] == c[1].as_str()
                    && now["connective"] == "on"
                    && now["kind"] == "project"
            },
            |w| format!("{} on {}; the scope is {}", c[0], c[1], show(&scope(w))),
        )?;
        expect!(
            SettingsScope::of(world.engine()).targets() == [c[1].clone()],
            "only {} to be written to",
            c[1]
        );
        Ok(())
    });
    steps.step(
        &format!("settings apply to {Q} across all checkouts"),
        |world, c, _| {
            world.sync_until_with(
                |w| {
                    let now = scope(w);
                    now["projectLabel"] == c[0].as_str()
                        && now["environmentLabel"] == "All environments"
                        && now["connective"] == "across"
                },
                |w| {
                    format!(
                        "{} across all environments; the scope is {}",
                        c[0],
                        show(&scope(w))
                    )
                },
            )?;
            // Only the environments with a checkout of it.
            let mut targets = SettingsScope::of(world.engine()).targets();
            targets.sort();
            expect!(
                targets == ["Build box", "Laptop"],
                "the checkouts to be written to; they are {}",
                targets.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        &format!("settings apply to every project on {Q}"),
        |world, c, _| {
            world.sync_until_with(
                |w| {
                    let now = scope(w);
                    now["kind"] == "environment"
                        && now["projectLabel"] == "All projects"
                        && now["environmentLabel"] == c[0].as_str()
                },
                |w| {
                    format!(
                        "every project on {}; the scope is {}",
                        c[0],
                        show(&scope(w))
                    )
                },
            )
        },
    );
    steps.step(
        "the user chooses which environment settings apply to",
        |world, _, _| open_storage(world),
    );
    steps.step(&format!("{Q} is listed as offline"), |world, c, _| {
        world.sync_until_with(
            |w| {
                scope(w)["environments"]
                    .as_array()
                    .and_then(|rows| rows.iter().find(|row| row["label"] == c[0].as_str()))
                    .is_some_and(|row| row["online"] != json!(true))
            },
            |w| {
                format!(
                    "{} to be listed offline; the scope is {}",
                    c[0],
                    show(&scope(w))
                )
            },
        )
    });
    steps.step(
        "the user is editing settings across all environments",
        |world, _, _| {
            // The ledger's two other machines, when the feature has named none.
            if world.mc.members.is_empty() {
                support_here(world, supported());
                for name in ["Laptop", "Build box"] {
                    join_machine(world, name);
                }
            }
            open_storage(world)?;
            choose_environment(world, "")?;
            wait_ready(world, 3)
        },
    );
    steps.step(&format!("saving on {Q} fails"), |world, c, _| {
        document_of(&mut world.mc, &c[0]).refuse_writes = "disk full".into();
        Ok(())
    });
    steps.step(
        "the user changes an environment-wide setting",
        |world, _, _| change(world),
    );
    steps.step("the user changes a setting", |world, _, _| change(world));
    steps.step(
        &format!("the change is saved on {Q} and on {Q}"),
        |world, c, _| {
            // Saved once the MC has had each environment's write.
            world.sync_until_with(
                |w| {
                    let this = w.mc.environment_id.clone();
                    let saved = |environment: &str| {
                        let settings = if environment == this {
                            w.mc.peek::<crate::steps::settings::FakeConfig>()
                                .map(|f| f.settings.clone())
                        } else {
                            w.mc.peek::<crate::steps::settings::FakeConfig>()
                                .and_then(|f| f.documents.get(environment))
                                .map(|d| d.settings.clone())
                        };
                        settings.is_some_and(|s| {
                            s.get("storageCleanup")
                                .is_some_and(|c| c["worktreeOnMerge"] == json!(true))
                        })
                    };
                    saved(&c[0]) && saved(&c[1]) && saved(&this)
                },
                |_| "merged worktree cleanup to be saved on every environment".into(),
            )
        },
    );
    steps.step(
        &format!(
            "the user is told the setting saved on some environments and could not update {Q}"
        ),
        |world, c, _| {
            world.sync_until_with(
                |w| {
                    w.state("toasts")["items"].as_array().is_some_and(|items| {
                        items.iter().any(|toast| {
                            toast["title"] == "Setting saved on some environments"
                                && toast["description"]
                                    .as_str()
                                    .is_some_and(|d| d.contains(&c[0]))
                        })
                    })
                },
                |w| {
                    format!(
                        "a partial save to be reported; the shell shows {}",
                        show(&w.state("toasts"))
                    )
                },
            )?;
            expect!(
                cleanup_of(world, "Laptop", "worktreeOnMerge") == json!(true),
                "Laptop to have saved the change; the shell shows {}",
                show(&world.state("toasts"))
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user is editing settings for {Q}"),
        |world, c, _| {
            open_storage(world)?;
            choose_environment(world, &c[0])
        },
    );
    steps.step("the user looks at an environment setting", |world, _, _| {
        world.sync_until_with(
            |w| {
                scope(w)["disabledReason"]
                    .as_str()
                    .is_some_and(|r| !r.is_empty())
            },
            |w| format!("the scope to be disabled; it is {}", show(&scope(w))),
        )
    });
    steps.step("the setting cannot be changed", |world, _, _| {
        if !world.setting_row.is_empty() {
            // A row of Settings → General.
            let row = world.setting_row.clone();
            return expect_row_locked(world, &row);
        }
        expect!(
            scope(world)["editable"] != json!(true),
            "the setting to be locked"
        );
        let writes = fake_config(&mut world.mc).writes.len();
        change(world)?;
        world.sync()?;
        expect!(
            fake_config(&mut world.mc).writes.len() == writes,
            "nothing to be written"
        );
        Ok(())
    });
    steps.step(
        "the user is told to reconnect the selected environment to change it",
        |world, _, _| {
            expect!(
                scope(world)["disabledReason"]
                    == "Reconnect the selected environment to change this setting.",
                "the reconnect notice; the scope is {}",
                show(&scope(world))
            );
            Ok(())
        },
    );

    storage_rules(steps);
    project_rules(steps);
    retention(steps);
}

/// The client half of the worktree rules: the choice of local changes that
/// keep a worktree, and Delete now.
fn storage_rules(steps: &mut Steps) {
    steps.step(
        r"the user turned on deleting worktrees idle for (\d+) days",
        |world, c, _| {
            open_here(world)?;
            let days: i64 = c[0].parse().unwrap_or(8);
            world.dispatch(
                "storageSettings.set",
                json!({"key": "worktreeAfterDays", "value": days}),
            )?;
            wait_saved(world, "worktreeAfterDays", json!(days))
        },
    );
    steps.step(
        &format!(r#""Keep worktrees with local changes" is set to {Q}(, the default)?"#),
        |world, c, _| {
            let choice = match c[0].as_str() {
                "Any local files" => "any-local-files",
                "Uncommitted changes" => "uncommitted-changes",
                "Edited tracked files" => "tracked-changes",
                // A newer client's choice: written by it, not by this one,
                // which shows the default, as the MC keeps the most for it.
                _ => {
                    seed_cleanup(
                        world,
                        "worktreeKeepWhen",
                        json!("keep-when-a-newer-client-says"),
                    );
                    let settings = Value::Object(fake_config(&mut world.mc).settings.clone());
                    let environment = world.mc.environment_id.clone();
                    send_config(
                        &world.mc,
                        &environment,
                        json!({"t": "config.settings", "settings": settings}),
                    );
                    // Once the client holds the unknown choice, it shows the default.
                    return world.sync_until_with(
                        |w| {
                            let held = SettingsScope::of(w.engine()).read(|settings, _| {
                                settings
                                    .get("storageCleanup")
                                    .map(|c| c["worktreeKeepWhen"].clone())
                            });
                            held.value == Some(json!("keep-when-a-newer-client-says"))
                                && storage(w)["keepWhen"]["value"] == "any-local-files"
                        },
                        |w| {
                            format!(
                                "an unknown choice to read as the default; storage is {}",
                                show(&storage(w))
                            )
                        },
                    );
                }
            };
            if !c[1].is_empty() {
                // The default: shown, and nothing needs saving.
                return world.sync_until_with(
                    |w| storage(w)["keepWhen"] == json!({"value": choice, "mixed": false}),
                    |w| format!("{choice} as the default; storage is {}", show(&storage(w))),
                );
            }
            world.dispatch("storageSettings.keepWhen", json!({"choice": choice}))?;
            wait_saved(world, "worktreeKeepWhen", json!(choice))?;
            world.sync_until_with(
                |w| storage(w)["keepWhen"]["value"] == choice,
                |w| format!("{choice} to show; storage is {}", show(&storage(w))),
            )
        },
    );
    steps.step(r"an idle thread's worktree has (.+)", |world, c, _| {
        fake_storage(&mut world.mc).changes = c[0].clone();
        Ok(())
    });
    steps.step("the MC sweeps storage", |world, _, _| {
        world.dispatch("storageSettings.deleteNow", json!({}))?;
        answer_delete_now(world)
    });
    steps.step(r"the worktree is (kept|removed)", |world, c, _| {
        let outcome = storage(world)["lastRun"]["machines"][0]["entries"][0]["outcome"].clone();
        expect!(
            outcome == c[0].as_str(),
            "the worktree to be {}; storage is {}",
            c[0],
            show(&storage(world))
        );
        Ok(())
    });

    steps.step(
        "the user turned on worktree cleanup rules",
        |world, _, _| {
            open_here(world)?;
            world.dispatch(
                "storageSettings.set",
                json!({"key": "worktreeAfterDays", "value": 8}),
            )?;
            wait_saved(world, "worktreeAfterDays", json!(8))
        },
    );
    steps.step(
        "the user chooses Delete now in Storage settings",
        |world, _, _| {
            world.dispatch("storageSettings.deleteNow", json!({}))?;
            world.sync_until_with(
                |w| storage(w)["lastRun"]["running"] == json!(true),
                |w| format!("Delete now to run; storage is {}", show(&storage(w))),
            )?;
            wait_asked(world)?;
            // Chosen again while it runs: one run is under way already.
            world.dispatch("storageSettings.deleteNow", json!({}))?;
            world.sync()
        },
    );
    steps.step(
        "the rules run once, never alongside the automatic sweep",
        |world, _, _| {
            // The MC queues its own sweep behind the run (its @mc proof); the
            // client asks once.
            expect!(
                fake_storage(&mut world.mc).calls == 1,
                "one Delete now to be sent"
            );
            answer_delete_now(world)?;
            expect!(
                fake_storage(&mut world.mc).calls == 1,
                "one Delete now to be sent"
            );
            Ok(())
        },
    );
    steps.step(
        "the last run lists each worktree removed, kept or failed, with removed sizes, why each was kept, and each failure's reason",
        |world, _, _| {
            let entries = storage(world)["lastRun"]["machines"][0]["entries"].clone();
            let outcome = |o: &str| entries.as_array().and_then(|e| e.iter().find(|e| e["outcome"] == o)).cloned().unwrap_or(Value::Null);
            expect!(outcome("removed")["bytes"].as_u64().is_some_and(|b| b > 0), "the removed size; storage is {}", show(&storage(world)));
            expect!(outcome("kept")["reason"] == "Has local changes", "why it was kept; storage is {}", show(&storage(world)));
            expect!(outcome("failed")["reason"] == "the disk said no", "the failure's reason; storage is {}", show(&storage(world)));
            Ok(())
        },
    );
    steps.step(
        &format!("two machines each kept a worktree named {Q}"),
        |world, c, _| {
            support_here(world, supported());
            join_machine(world, "desktop");
            fake_storage(&mut world.mc).named = c[0].clone();
            open_storage(world)?;
            world.sync_until_with(
                |w| scope(w)["environments"].as_array().map(Vec::len) == Some(2),
                |w| format!("both environments; the scope is {}", show(&scope(w))),
            )?;
            choose_environment(world, "")
        },
    );
    steps.step(
        "each result names its machine, its checkout, its full folder and its thread",
        |world, _, _| {
            answer_delete_now(world)?;
            let named = fake_storage(&mut world.mc).named.clone();
            let run = storage(world)["lastRun"].clone();
            let machines = run["machines"].as_array().cloned().unwrap_or_default();
            expect!(
                machines.len() == 2,
                "a result from each machine; storage is {}",
                show(&storage(world))
            );
            let mut seen = Vec::new();
            for machine in machines {
                let entry = &machine["entries"][0];
                let name = entry["machine"].as_str().unwrap_or("");
                let checkout = entry["projectPath"].as_str().unwrap_or("");
                let folder = entry["path"].as_str().unwrap_or("");
                expect!(
                    !name.is_empty()
                        && checkout.starts_with('/')
                        && folder.starts_with(checkout)
                        && folder.ends_with(&format!("/{named}"))
                        && entry["threadTitle"].as_str().is_some_and(|t| !t.is_empty()),
                    "a result naming its machine, checkout, folder and thread; storage is {}",
                    show(&storage(world))
                );
                seen.push(name.to_owned());
            }
            seen.sort();
            expect!(
                seen == ["desktop", "laptop"],
                "results from laptop and desktop, got {seen:?}"
            );
            Ok(())
        },
    );
    steps.step("it shows how much space was recovered", |world, _, _| {
        let machine = storage(world)["lastRun"]["machines"][0].clone();
        expect!(
            machine["recovered"] == "1.5 MB"
                && machine["label"].as_str().is_some_and(|l| !l.is_empty()),
            "1.5 MB recovered on this machine; storage is {}",
            show(&storage(world))
        );
        Ok(())
    });
}

/// A project's own worktree cleanup.
fn project_rules(steps: &mut Steps) {
    steps.step(
        "the selected machine supports storage cleanup but not per-project worktree cleanup",
        |world, _, _| {
            support_here(world, json!({"storageCleanup": true}));
            Ok(())
        },
    );
    steps.step(
        &format!("the user opens storage settings for project {Q}"),
        |world, c, _| open_project(world, &c[0]),
    );
    steps.step(
        "the user is told to update the selected machines to configure project worktree cleanup",
        |world, _, _| {
            world.sync_until_with(
                |w| storage(w)["status"] == "unsupported",
                |w| format!("an update notice; storage is {}", show(&storage(w))),
            )?;
            expect!(
                storage(world)["notice"]
                    == "Update the selected machines to configure project worktree cleanup.",
                "the project notice; storage is {}",
                show(&storage(world))
            );
            Ok(())
        },
    );
    steps.step(
        &format!(
            "the user sets automatic worktree cleanup for project {Q} to (Inherit|Off|Custom)"
        ),
        |world, c, _| {
            if c[1] == "Inherit" {
                // Its own rules first, so inheriting has something to remove.
                let fake = fake_config(&mut world.mc);
                fake.settings = SettingsScope::with_override(
                    fake.settings.clone(),
                    &c[0],
                    "worktreeCleanup",
                    Some(json!({"mode": "custom", "rules": {"worktreeOnMerge": true}})),
                );
            }
            open_project(world, &c[0])?;
            wait_ready(world, 1)?;
            world.dispatch("storageSettings.mode", json!({"mode": c[1].to_lowercase()}))?;
            let mode = c[1].to_lowercase();
            world.sync_until_with(
                |w| project_mode(w)["value"] == mode.as_str(),
                |w| format!("{mode} to show; storage is {}", show(&storage(w))),
            )
        },
    );
    steps.step(
        "the project follows each machine's cleanup settings and its own rules are removed",
        |world, _, _| {
            world.sync_until_with(
                |w| policy_of(w, "api").is_none(),
                |w| format!("api's rules to go; they are {:?}", policy_of(w, "api")),
            )?;
            expect!(
                worktree_rows(world) == 0,
                "no project rules; storage is {}",
                show(&storage(world))
            );
            Ok(())
        },
    );
    steps.step(
        "the project's worktrees are kept until the user deletes them",
        |world, _, _| {
            world.sync_until_with(
                |w| policy_of(w, "api") == Some(json!({"mode": "off"})),
                |w| format!("api's cleanup to be off; it is {:?}", policy_of(w, "api")),
            )?;
            expect!(
                worktree_rows(world) == 0,
                "no project rules; storage is {}",
                show(&storage(world))
            );
            Ok(())
        },
    );
    steps.step(
        "the project gets its own rules, starting with none turned on",
        |world, _, _| {
            world.sync_until_with(
                |w| policy_of(w, "api").is_some_and(|p| p["mode"] == "custom"),
                |w| format!("api's own rules; they are {:?}", policy_of(w, "api")),
            )?;
            let rules = policy_of(world, "api").unwrap_or_default()["rules"].clone();
            let on = rules
                .as_object()
                .into_iter()
                .flatten()
                .filter(|(key, value)| {
                    key.as_str() != "worktreeKeepWhen"
                        && !value.is_null()
                        && **value != json!(false)
                })
                .count();
            expect!(on == 0, "no rule to be on; they are {rules}");
            world.sync_until_with(
                |w| worktree_rows(w) == 5,
                |w| {
                    format!(
                        "the project's rules to show; storage is {}",
                        show(&storage(w))
                    )
                },
            )
        },
    );
    steps.step(
        &format!("project {Q} inherits worktree cleanup"),
        |world, c, _| {
            expect!(policy_of(world, &c[0]).is_none(), "{} to inherit", c[0]);
            Ok(())
        },
    );
    steps.step("the worktree rules are not shown", |world, _, _| {
        world.sync_until_with(
            |w| storage(w)["status"] == "ready" && project_mode(w)["value"] == "inherit",
            |w| format!("the inherited mode; storage is {}", show(&storage(w))),
        )?;
        expect!(
            worktree_rows(world) == 0 && storage(world)["keepWhen"].is_null(),
            "no worktree rules; storage is {}",
            show(&storage(world))
        );
        Ok(())
    });
    steps.step("choosing custom rules shows them", |world, _, _| {
        wait_ready(world, 1)?;
        world.dispatch("storageSettings.mode", json!({"mode": "custom"}))?;
        world.sync_until_with(
            |w| worktree_rows(w) == 5 && !storage(w)["keepWhen"].is_null(),
            |w| {
                format!(
                    "the project's rules to show; storage is {}",
                    show(&storage(w))
                )
            },
        )
    });
    steps.step(
        &format!("project {Q} uses custom rules on {Q} and inherits on {Q}"),
        |world, c, _| {
            support_here(world, supported());
            let identity = json!({"canonicalKey": format!("github.com/hal-c2/{}", c[0]),
                                  "rootPath": format!("/work/{}", c[0]), "name": c[0]});
            if let Some(row) = world.mc.projects.get_mut(&c[0]) {
                row["repositoryIdentity"] = identity.clone();
            }
            for (machine, policy) in [
                (
                    &c[1],
                    Some(json!({"mode": "custom", "rules": {"worktreeOnMerge": true}})),
                ),
                (&c[2], None),
            ] {
                join_machine(world, machine);
                let id = format!("{}-{machine}", c[0]);
                let mut row = project_row(&c[0]);
                row["id"] = json!(id);
                row["repositoryIdentity"] = identity.clone();
                world.mc.send_peer_row_of(machine, &id, &row, "project");
                let document = document_of(&mut world.mc, machine);
                document.settings = SettingsScope::with_override(
                    document.settings.clone(),
                    &id,
                    "worktreeCleanup",
                    policy,
                );
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the user views storage settings for {Q} on both machines"),
        |world, c, _| {
            open_storage(world)?;
            choose_project(world, &c[0])?;
            choose_environment(world, "")?;
            world.sync_until_with(
                |w| storage(w)["projectScope"] == json!(true) && storage(w)["status"] == "ready",
                |w| {
                    format!(
                        "the project across machines; storage is {}",
                        show(&storage(w))
                    )
                },
            )
        },
    );
    steps.step(
        "automatic worktree cleanup shows as mixed",
        |world, _, _| {
            world.sync_until_with(
                |w| project_mode(w)["mixed"] == json!(true),
                |w| format!("the mode to be mixed; storage is {}", show(&storage(w))),
            )
        },
    );
    steps.step(
        "the project rules are not shown until one mode is chosen",
        |world, _, _| {
            expect!(
                worktree_rows(world) == 0,
                "no project rules while mixed; storage is {}",
                show(&storage(world))
            );
            world.dispatch("storageSettings.mode", json!({"mode": "custom"}))?;
            world.sync_until_with(
                |w| project_mode(w)["mixed"] == json!(false) && worktree_rows(w) == 5,
                |w| format!("custom rules everywhere; storage is {}", show(&storage(w))),
            )
        },
    );
    steps.step("only the worktree rules are shown", |world, _, _| {
        wait_ready(world, 1)?;
        world.dispatch("storageSettings.mode", json!({"mode": "custom"}))?;
        world.sync_until_with(
            |w| worktree_rows(w) == 5,
            |w| format!("the project's rules; storage is {}", show(&storage(w))),
        )?;
        expect!(
            storage(world)["artifacts"]
                .as_array()
                .is_some_and(Vec::is_empty)
                && storage(world)["temporaryFilesFolder"].is_null()
                && storage(world)["lastRun"].is_null(),
            "only worktree rules; storage is {}",
            show(&storage(world))
        );
        Ok(())
    });
    steps.step(
        "browser artifact and rotated log retention are left to the machine",
        |world, _, _| {
            let writes = fake_config(&mut world.mc).writes.len();
            world.dispatch(
                "storageSettings.set",
                json!({"key": "logsAfterDays", "value": 3}),
            )?;
            world.sync()?;
            expect!(
                fake_config(&mut world.mc).writes.len() == writes,
                "a project not to save log retention"
            );
            Ok(())
        },
    );
}

/// Retention periods: on at eight days, kept in range, saved once settled.
fn retention(steps: &mut Steps) {
    steps.step(
        r"deleting (old browser artifacts|old rotated logs) is off",
        |world, c, _| {
            expect!(
                saved_cleanup(world, retention_key(&c[0])).is_null(),
                "{} to be off",
                c[0]
            );
            Ok(())
        },
    );
    steps.step("the user turns the rule on", |world, _, _| {
        open_here(world)?;
        turn_on(world, "browserArtifactsAfterDays")
    });
    steps.step("it deletes artifacts older than 8 days", |world, _, _| {
        wait_saved(world, "browserArtifactsAfterDays", json!(8))
    });
    steps.step(
        "the same default applies to inactive worktrees and rotated logs",
        |world, _, _| {
            for key in ["worktreeAfterDays", "logsAfterDays"] {
                turn_on(world, key)?;
                wait_saved(world, key, json!(8))?;
            }
            Ok(())
        },
    );
    steps.step(
        r"deleting old rotated logs is on(?: at (\d+) days)?",
        |world, c, _| {
            let days: i64 = c[0].parse().unwrap_or(30);
            seed_cleanup(world, "logsAfterDays", json!(days));
            Ok(())
        },
    );
    steps.step(r"the user sets the period to (\d+)", |world, c, _| {
        open_here(world)?;
        let typed: i64 = c[0].parse().unwrap_or(0);
        world.dispatch(
            "storageSettings.draft",
            json!({"key": "logsAfterDays", "value": typed}),
        )?;
        world.dispatch("storageSettings.commit", json!({"key": "logsAfterDays"}))
    });
    steps.step(r"the period becomes (\d+) days", |world, c, _| {
        let kept: i64 = c[0].parse().unwrap_or(0);
        wait_saved(world, "logsAfterDays", json!(kept))
    });
    steps.step(
        "the user clears the period and leaves the field",
        |world, _, _| {
            open_here(world)?;
            watch_writes(world);
            world.dispatch(
                "storageSettings.draft",
                json!({"key": "logsAfterDays", "value": ""}),
            )?;
            world.dispatch("storageSettings.commit", json!({"key": "logsAfterDays"}))?;
            world.sync()
        },
    );
    steps.step("it is still 30 days", |world, _, _| {
        expect!(
            rule(world, "logsAfterDays")["value"] == json!(30)
                && saved_cleanup(world, "logsAfterDays") == json!(30),
            "30 days; storage is {}",
            show(&storage(world))
        );
        expect!(
            writes_of(world, "logsAfterDays").is_empty(),
            "nothing to be saved"
        );
        Ok(())
    });
    steps.step("the user turns the rule off", |world, _, _| {
        open_here(world)?;
        world.dispatch(
            "storageSettings.set",
            json!({"key": "logsAfterDays", "value": null}),
        )
    });
    steps.step("the rule shows as off", |world, _, _| {
        world.sync_until_with(
            |w| {
                rule(w, "logsAfterDays")["value"].is_null()
                    && rule(w, "logsAfterDays")["key"] == "logsAfterDays"
            },
            |w| format!("rotated logs off; storage is {}", show(&storage(w))),
        )
    });
    steps.step("no rotated log is deleted by age", |world, _, _| {
        wait_saved(world, "logsAfterDays", Value::Null)
    });

    steps.step(
        "the rule deleting worktrees of settled threads is off",
        |world, _, _| {
            open_here(world)?;
            expect!(
                rule(world, "worktreeSettledAfterDays")["value"].is_null(),
                "settled worktrees off; storage is {}",
                show(&storage(world))
            );
            Ok(())
        },
    );
    steps.step("the user switches it on", |world, _, _| {
        watch_writes(world);
        world.dispatch(
            "storageSettings.draft",
            json!({"key": "worktreeSettledAfterDays", "on": true}),
        )
    });
    steps.step("it shows 8 days and nothing is saved yet", |world, _, _| {
        world.sync()?;
        let row = rule(world, "worktreeSettledAfterDays");
        expect!(
            row["value"] == json!(8) && row["draft"] == json!(true),
            "8 days drafted; the rule is {row}"
        );
        expect!(
            writes_of(world, "worktreeSettledAfterDays").is_empty(),
            "nothing to be saved"
        );
        Ok(())
    });
    steps.step(
        r"the user steps the age up to (\d+) and leaves the rule",
        |world, c, _| {
            let to: i64 = c[0].parse().unwrap_or(14);
            for days in 9..=to {
                world.dispatch(
                    "storageSettings.draft",
                    json!({"key": "worktreeSettledAfterDays", "value": days}),
                )?;
            }
            world.sync()?;
            expect!(
                writes_of(world, "worktreeSettledAfterDays").is_empty(),
                "no age to be saved while stepping"
            );
            world.dispatch(
                "storageSettings.commit",
                json!({"key": "worktreeSettledAfterDays"}),
            )
        },
    );
    steps.step(
        r"(\d+) days is saved, and no shorter age was saved on the way",
        |world, c, _| {
            let days: i64 = c[0].parse().unwrap_or(14);
            wait_saved(world, "worktreeSettledAfterDays", json!(days))?;
            let writes: Vec<Value> = writes_of(world, "worktreeSettledAfterDays")
                .into_iter()
                .filter(|w| !w.is_null())
                .collect();
            expect!(
                writes == [json!(days)],
                "only {days} to be saved; the writes were {writes:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "switching the rule back off before leaving it saves nothing",
        |world, _, _| {
            // Off again (saved at once), then on and off again without leaving.
            world.dispatch(
                "storageSettings.set",
                json!({"key": "worktreeSettledAfterDays", "value": null}),
            )?;
            wait_saved(world, "worktreeSettledAfterDays", Value::Null)?;
            watch_writes(world);
            world.dispatch(
                "storageSettings.draft",
                json!({"key": "worktreeSettledAfterDays", "on": true}),
            )?;
            world.dispatch(
                "storageSettings.draft",
                json!({"key": "worktreeSettledAfterDays", "value": null}),
            )?;
            world.dispatch(
                "storageSettings.commit",
                json!({"key": "worktreeSettledAfterDays"}),
            )?;
            world.sync()?;
            expect!(
                writes_of(world, "worktreeSettledAfterDays").is_empty(),
                "nothing to be saved"
            );
            expect!(
                rule(world, "worktreeSettledAfterDays")["value"].is_null(),
                "the rule to show off"
            );
            Ok(())
        },
    );
}
