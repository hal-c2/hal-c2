//! The desktop's side of "Rule: Secret providers" in
//! features/settings/connections.feature: Settings → Connections → Secrets
//! (SecretSettings, SecretsSettings.qml), the secret-source picker on a
//! sensitive provider setting (ProviderSettings, ProvidersSettings.qml) and
//! the "Reading secrets…" an instance shows while its secrets are read.
//!
//! The MC's side (HalC2.SecretProviders, HalC2.SecretResolver) is
//! [`FakeVault`]: one 1Password account, locked or unlocked, whose values
//! the instances with references run with. [`resolve`] plays the MC reading
//! them, as it does when it starts an instance or the user refreshes.

use std::collections::BTreeMap;

use ljos::prelude::Value as QmlValue;
use serde_json::{Map, Value, json};

use super::files_identity::set_scopes;
use super::provider_settings::{
    act, config_providers, entry, open_panel, pane, panel, provider, saved_instance, seed_instance,
    wait_for_entry,
};
use super::settings::{fake_config, save_elsewhere};
use crate::brick::{Brick, Shown};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const ACCOUNT: &str = "team.1password.com";
const REFERENCE: &str = "op://vault/item/field";
const READING: &str = "Reading secrets…";
const CLAUDE: &str = "claudeAgent_work";

/// One 1Password account as the MC reads it.
#[derive(Default)]
struct FakeVault {
    locked: bool,
    /// What each reference holds.
    values: BTreeMap<String, String>,
    /// The values each instance runs with, by instance and then by where
    /// the reference sits (a variable's name or a setting's key).
    running: BTreeMap<String, BTreeMap<String, String>>,
    /// The instances the last read started again.
    restarted: Vec<String>,
    /// What the scenario last pointed at a reference: (instance, variable
    /// name or setting key, whether it is a setting).
    pointed: Option<(String, String, bool)>,
    /// The settings writes and calls made before the scenario's refresh.
    writes_before: usize,
    calls_before: usize,
}

fn vault(world: &mut World) -> &mut FakeVault {
    world.mc.part::<FakeVault>()
}

/// The references an instance's saved settings hold, by where they sit.
fn references(instance: &Value) -> BTreeMap<String, Value> {
    let mut found = BTreeMap::new();
    for variable in instance["environment"].as_array().into_iter().flatten() {
        if variable["secret"].is_object() {
            found.insert(text(&variable["name"]), variable["secret"].clone());
        }
    }
    for (key, value) in instance["config"].as_object().into_iter().flatten() {
        if value.is_object() && value.get("reference").is_some() {
            found.insert(key.clone(), value.clone());
        }
    }
    found
}

/// The MC reads every instance's references: while the vault is locked an
/// instance with one is listed as unavailable; once read, each runs with the
/// values, and the ones whose values changed start again.
fn resolve(world: &mut World) {
    let instances = fake_config(&mut world.mc)
        .settings
        .get("providerInstances")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let mut listed = config_providers(world);
    let fake = vault(world);
    fake.restarted.clear();
    let mut changed = false;
    for entry in listed.iter_mut() {
        let id = text(&entry["instanceId"]);
        let wanted = references(instances.get(&id).unwrap_or(&Value::Null));
        if wanted.is_empty() {
            continue;
        }
        let Some(entry) = entry.as_object_mut() else {
            continue;
        };
        if fake.locked {
            changed |= entry.insert("availability".into(), json!("unavailable"))
                != Some(json!("unavailable"));
            entry.insert("unavailableReason".into(), json!(READING));
            continue;
        }
        changed |= entry.remove("availability").is_some();
        entry.remove("unavailableReason");
        let values: BTreeMap<String, String> = wanted
            .iter()
            .map(|(at, secret)| {
                let value = fake
                    .values
                    .get(&text(&secret["reference"]))
                    .cloned()
                    .unwrap_or_default();
                (at.clone(), value)
            })
            .collect();
        if fake.running.get(&id) != Some(&values) {
            fake.restarted.push(id.clone());
            fake.running.insert(id, values);
        }
    }
    if changed {
        super::settings::publish_providers(&mut world.mc, listed);
    }
}

/// What the environment says it can do, as the MC says when it changes.
fn turn_on(world: &mut World) -> Outcome {
    for capability in ["secretProviderSettings", "secretReferences"] {
        world.mc.capabilities[capability] = json!(true);
    }
    world.mc.announce_environment();
    world.sync()
}

/// "Work", for the 1Password account, in the settings document.
fn set_up_work(world: &mut World) -> Outcome {
    turn_on(world)?;
    save_elsewhere(
        &mut world.mc,
        "secretProviders",
        json!({"work": {"kind": "one_password", "label": "Work",
                        "config": {"account": ACCOUNT}}}),
        false,
    );
    vault(world)
        .values
        .insert(REFERENCE.into(), "sk-from-1password".into());
    world.sync()
}

fn secrets(world: &World) -> Value {
    world.state("secretSettings")
}

fn page(world: &World) -> Outcome<Brick> {
    match world.peek_part::<Shown>().and_then(|s| s.0) {
        Some(brick) => Ok(brick),
        None => fail!("the Secrets settings are not shown"),
    }
}

/// Settings opened at Secrets, its page shown once the settings are read.
fn open_secrets(world: &mut World) -> Outcome {
    world.dispatch("settings.open", json!({}))?;
    world.dispatch("settings.navigate", json!({"to": "/settings/secrets"}))?;
    world.wait_for_with(
        |w| secrets(w)["open"] == json!(true) && secrets(w)["ready"] == json!(true),
        |w| {
            format!(
                "the Secrets settings to open; they are {}",
                show(&secrets(w))
            )
        },
    )?;
    world.part::<Shown>().0 = None;
    Brick::show(
        world,
        "import QtQuick\nimport HalC2.Bricks\nSecretsSettings {}\n",
        900.0,
        700.0,
    )
}

/// The listed provider labelled `label`.
fn listed(world: &World, label: &str) -> Value {
    secrets(world)["providers"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|p| p["label"] == json!(label))
        .cloned()
        .unwrap_or(Value::Null)
}

/// Waits for the last save's answer: until then the page's edit and remove
/// buttons are off.
fn saved_all(world: &mut World) -> Outcome {
    world.wait_for_with(
        |w| secrets(w)["busy"] == json!(false),
        |w| {
            format!(
                "the last save to be answered; the page is {}",
                show(&secrets(w))
            )
        },
    )
}

fn saved_providers(world: &mut World) -> Map<String, Value> {
    fake_config(&mut world.mc)
        .settings
        .get("secretProviders")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default()
}

fn saved_provider<'a>(providers: &'a Map<String, Value>, label: &str) -> Option<&'a Value> {
    providers.values().find(|p| p["label"] == json!(label))
}

fn shown_text(world: &World, brick: &Brick, object_name: &str) -> Outcome<String> {
    let item = brick.item(world, object_name)?;
    Ok(brick.text_of(world, item, "text"))
}

fn visible(world: &World, brick: &Brick, object_name: &str) -> Outcome<bool> {
    Ok(brick
        .find(world, object_name)?
        .is_some_and(|item| brick.flag(world, item, "visible")))
}

/// Writes `value` into the text field named `object_name`, as typing does.
fn type_into(world: &mut World, brick: &Brick, object_name: &str, value: &str) -> Outcome {
    let item = brick.item(world, object_name)?;
    brick.write(world, item, "text", QmlValue::from(value))
}

/// Clicks a provider's button once it can be clicked: Edit and Remove are
/// disabled while a change is saved, which lasts until the MC's reply
/// reaches the page, later than the MC holds the change.
fn click_when_enabled(world: &mut World, brick: &Brick, object_name: &str) -> Outcome {
    world.wait_for_with(
        |w| {
            brick
                .find(w, object_name)
                .is_ok_and(|item| item.is_some_and(|item| brick.flag(w, item, "enabled")))
        },
        |w| {
            format!(
                "{object_name} to be enabled; the page is {}",
                show(&secrets(w))
            )
        },
    )?;
    brick.click(world, object_name)
}

/// Points the row `row` of the instance `instance` at `reference` in the
/// provider `provider` through the row's secret source picker, as the user
/// does: the provider chosen, then the reference typed.
fn pick_secret(
    world: &mut World,
    instance: &str,
    row: &str,
    provider: &str,
    reference: &str,
) -> Outcome {
    open_panel(world)?;
    world.part::<Shown>().0 = None;
    let brick = pane(world, 1600.0)?;
    let card = brick.item(world, &format!("provider_{instance}"))?;
    brick.write(world, card, "configuring", QmlValue::from(true))?;
    world.pump()?;
    let Some(item) = brick.find_in(world, card, row)? else {
        fail!("the {instance} card has no {row}");
    };
    let Some(source) = brick.find_in(world, item, "secretSource")? else {
        fail!("{row} has no secret source picker");
    };
    expect!(
        brick.flag(world, source, "visible"),
        "{row}'s secret source picker is hidden"
    );
    brick.write(world, source, "picked", QmlValue::from(provider))?;
    if let Err(error) = world
        .engine()
        .invoke_by_name(source, "send", &[QmlValue::from(reference)])
    {
        fail!("{row}'s picker cannot take the reference: {error}");
    }
    world.pump()
}

/// The id the picker offers for the provider labelled `label`.
fn offered_id(world: &mut World, label: &str) -> Outcome<String> {
    world.wait_for_with(
        |w| {
            panel(w)["secretProviders"]
                .as_array()
                .is_some_and(|all| all.iter().any(|p| p["label"] == json!(label)))
        },
        |w| {
            format!(
                "{label} to be offered as a secret source; the panel offers {}",
                show(&panel(w)["secretProviders"])
            )
        },
    )?;
    let offered = panel(world)["secretProviders"].clone();
    Ok(offered
        .as_array()
        .into_iter()
        .flatten()
        .find(|p| p["label"] == json!(label))
        .map(|p| text(&p["id"]))
        .unwrap_or_default())
}

/// The Claude instance, `environment` its variables, listed as `fields` add.
fn seed_claude(world: &mut World, environment: Value, fields: Value) -> Outcome {
    seed_instance(
        world,
        CLAUDE,
        json!({"driver": "claudeAgent", "displayName": "Claude", "enabled": true,
               "environment": environment}),
        provider(CLAUDE, "claudeAgent", "Claude", fields),
    )
}

/// The plugin instance whose credential setting `field` names: its id,
/// display name and setting key, as its plugin.json declares the setting.
fn credential(field: &str) -> (&'static str, &'static str, &'static str, Value) {
    if field.starts_with("Antigravity") {
        let setting = json!({"key": "apiKey", "label": "API key", "type": "secret",
                             "placeholder": "Optional", "clearWhenEmpty": "omit", "order": 1});
        ("antigravity", "antigravity", "apiKey", setting)
    } else {
        let setting = json!({"key": "serverPassword", "label": "Server password",
                             "type": "secret", "placeholder": "Optional",
                             "clearWhenEmpty": "omit", "order": 2});
        ("opencode", "opencode", "serverPassword", setting)
    }
}

fn credential_name(field: &str) -> &'static str {
    if field.starts_with("Antigravity") {
        "Antigravity"
    } else {
        "OpenCode"
    }
}

fn expect_unavailable(world: &mut World, name: &str) -> Outcome {
    wait_for_entry(
        world,
        name,
        |_, found| found["headline"] == json!("Unavailable") && found["detail"] == json!(READING),
        "to show it is reading its secrets",
    )?;
    // The card says why, where it says any instance's state.
    world.part::<Shown>().0 = None;
    let brick = pane(world, 900.0)?;
    expect!(
        brick.shows(world, READING)?,
        "the Providers settings do not say \"{READING}\""
    );
    Ok(())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "secret providers are turned on in this build",
        |world, _, _| turn_on(world),
    );
    steps.step(
        &format!("the user adds a 1Password secret provider named {Q} for the account {Q}"),
        |world, c, _| {
            open_secrets(world)?;
            let brick = page(world)?;
            brick.click(world, "addSecretProvider")?;
            type_into(world, &brick, "secretProviderName", &c[0])?;
            type_into(world, &brick, "secretProviderAccount", &c[1])?;
            brick.click(world, "saveSecretProvider")?;
            let (label, account) = (c[0].clone(), c[1].clone());
            world.wait_for_with(
                |w| {
                    w.mc.peek::<super::settings::FakeConfig>()
                        .and_then(|config| config.settings.get("secretProviders"))
                        .and_then(Value::as_object)
                        .is_some_and(|all| {
                            all.values().any(|p| {
                                p["label"] == json!(label)
                                    && p["kind"] == json!("one_password")
                                    && p["config"]["account"] == json!(account)
                            })
                        })
                },
                |w| {
                    format!(
                        "the provider to be saved; the page is {}",
                        show(&secrets(w))
                    )
                },
            )
        },
    );
    steps.step(
        &format!(
            "Settings > Connections > Secrets lists {Q} with its account hidden until clicked"
        ),
        |world, c, _| {
            // Connections leads to Secrets.
            world.dispatch("settings.navigate", json!({"to": "/settings/connections"}))?;
            world.part::<Shown>().0 = None;
            Brick::show(
                world,
                "import QtQuick\nimport HalC2.Bricks\nConnectionsSettings {}\n",
                900.0,
                1400.0,
            )?;
            let connections = page(world)?;
            expect!(
                visible(world, &connections, "connectionsSecrets")?,
                "Connections has no way to the Secrets settings"
            );
            open_secrets(world)?;
            let label = c[0].clone();
            world.wait_for_with(
                |w| !listed(w, &label).is_null(),
                |w| format!("{label} to be listed; the page is {}", show(&secrets(w))),
            )?;
            let provider = listed(world, &c[0]);
            let id = text(&provider["id"]);
            let brick = page(world)?;
            let shown = shown_text(world, &brick, &format!("secretProviderLabel_{id}"))?;
            expect!(shown == c[0], "the provider shows as \"{shown}\"");
            let account = shown_text(world, &brick, &format!("secretAccount_{id}"))?;
            expect!(
                !account.contains(ACCOUNT),
                "the account shows before it is clicked: \"{account}\""
            );
            brick.click(world, &format!("secretAccount_{id}"))?;
            world.wait_for_with(
                |w| {
                    page(w)
                        .and_then(|b| shown_text(w, &b, &format!("secretAccount_{id}")))
                        .is_ok_and(|t| t == ACCOUNT)
                },
                |w| format!("the account to show; the page is {}", show(&secrets(w))),
            )
        },
    );
    steps.step(
        &format!("the user can edit or remove {Q}"),
        |world, c, _| {
            let id = text(&listed(world, &c[0])["id"]);
            saved_all(world)?;
            let brick = page(world)?;
            // Editing keeps the id and changes the account.
            click_when_enabled(world, &brick, &format!("editSecretProvider_{id}"))?;
            let name = shown_text(world, &brick, "secretProviderName")?;
            expect!(name == c[0], "the form holds \"{name}\", not \"{}\"", c[0]);
            type_into(
                world,
                &brick,
                "secretProviderAccount",
                "other.1password.com",
            )?;
            brick.click(world, "saveSecretProvider")?;
            let edited = id.clone();
            world.wait_for_with(
                move |w| {
                    w.mc.peek::<super::settings::FakeConfig>()
                        .and_then(|config| config.settings.get("secretProviders"))
                        .is_some_and(|all| {
                            all[&edited]["config"]["account"] == json!("other.1password.com")
                        })
                },
                |w| format!("the edit to be saved; the page is {}", show(&secrets(w))),
            )?;
            saved_all(world)?;
            let brick = page(world)?;
            click_when_enabled(world, &brick, &format!("removeSecretProvider_{id}"))?;
            let label = c[0].clone();
            world.wait_for_with(
                move |w| {
                    let saved =
                        w.mc.peek::<super::settings::FakeConfig>()
                            .and_then(|config| config.settings.get("secretProviders"))
                            .and_then(Value::as_object)
                            .cloned()
                            .unwrap_or_default();
                    saved_provider(&saved, &label).is_none() && listed(w, &label).is_null()
                },
                |w| {
                    format!(
                        "the provider to be removed; the page is {}",
                        show(&secrets(w))
                    )
                },
            )
        },
    );

    steps.step(
        &format!("the user's session on {Q} may not change its provider settings"),
        |world, _, _| {
            set_up_work(world)?;
            // An exact grant without settings:write (HalC2.Auth.Scopes).
            set_scopes(
                &mut world.mc,
                vec![
                    "orchestration:read".into(),
                    "orchestration:operate".into(),
                    "providers:manage".into(),
                ],
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user opens the Secrets settings for {Q}"),
        |world, _, _| open_secrets(world),
    );
    steps.step(
        "the secret providers are listed without a way to add, edit or remove them",
        |world, _, _| {
            world.wait_for_with(
                |w| secrets(w)["canManage"] == json!(false) && !listed(w, "Work").is_null(),
                |w| format!("a read-only list; the page is {}", show(&secrets(w))),
            )?;
            let brick = page(world)?;
            expect!(
                visible(world, &brick, "secretProvider_work")?,
                "Work is not listed"
            );
            for control in [
                "addSecretProvider",
                "editSecretProvider_work",
                "removeSecretProvider_work",
            ] {
                expect!(!visible(world, &brick, control)?, "{control} is offered");
            }
            expect!(
                visible(world, &brick, "secretsReadOnly")?,
                "the page does not say why it is read only"
            );
            // Nor does the page save what the session may not.
            let before = fake_config(&mut world.mc).writes.len();
            world.dispatch("secretSettings.remove", json!({"id": "work"}))?;
            world.sync()?;
            let after = fake_config(&mut world.mc).writes.len();
            expect!(after == before, "a read-only session saved the settings");
            Ok(())
        },
    );

    steps.step(
        &format!("the 1Password secret provider {Q} is set up"),
        |world, _, _| set_up_work(world),
    );
    steps.step(
        &format!("the user points the Claude instance's {Q} at {Q} in {Q}"),
        |world, c, _| {
            let key = format!("{CLAUDE}/{}", c[0]);
            fake_config(&mut world.mc)
                .secrets
                .insert(key, "sk-stored-earlier".into());
            seed_claude(
                world,
                json!([{"name": c[0], "value": "", "sensitive": true, "valueRedacted": true}]),
                Value::Null,
            )?;
            wait_for_entry(
                world,
                "Claude",
                |_, found| found["variables"].as_array().map(Vec::len) == Some(1),
                "to list its variable",
            )?;
            let provider = offered_id(world, &c[2])?;
            pick_secret(world, CLAUDE, "variable_0", &provider, &c[1])?;
            vault(world).pointed = Some((CLAUDE.into(), c[0].clone(), false));
            world.sync()
        },
    );
    steps.step(
        &format!("settings keep only {Q} and the reference"),
        |world, c, _| {
            let Some((instance, at, setting)) = vault(world).pointed.clone() else {
                fail!("nothing was pointed at a secret provider");
            };
            let providers = saved_providers(world);
            expect!(
                saved_provider(&providers, &c[0]).is_some(),
                "{} is not in the settings",
                c[0]
            );
            let provider = offered_id(world, &c[0])?;
            let want = json!({"provider": provider, "reference": REFERENCE});
            world.wait_for_with(
                |w| {
                    let saved =
                        w.mc.peek::<super::settings::FakeConfig>()
                            .and_then(|config| config.settings.get("providerInstances"))
                            .and_then(|all| all.get(&instance))
                            .cloned()
                            .unwrap_or(Value::Null);
                    if setting {
                        saved["config"][&at] == want
                    } else {
                        saved["environment"].as_array().is_some_and(|rows| {
                            rows.len() == 1
                                && rows[0]["name"] == json!(at)
                                && rows[0]["secret"] == want
                                && text(&rows[0]["value"]).is_empty()
                        })
                    }
                },
                |w| {
                    format!(
                        "only the reference to be saved; the settings are {}",
                        show(&Value::Object(
                            w.mc.peek::<super::settings::FakeConfig>()
                                .map(|config| config.settings.clone())
                                .unwrap_or_default()
                        ))
                    )
                },
            )
        },
    );
    steps.step(
        &format!("a value stored earlier for {Q} is removed"),
        |world, c, _| {
            let key = format!("{CLAUDE}/{}", c[0]);
            world.wait_for_with(
                |w| {
                    w.mc.peek::<super::settings::FakeConfig>()
                        .is_some_and(|config| !config.secrets.contains_key(&key))
                },
                |_| "the value stored earlier to be removed".into(),
            )
        },
    );
    steps.step(
        "Claude runs with the value 1Password holds",
        |world, _, _| {
            resolve(world);
            let running = vault(world)
                .running
                .get(CLAUDE)
                .cloned()
                .unwrap_or_default();
            expect!(
                running.get("ANTHROPIC_API_KEY").map(String::as_str) == Some("sk-from-1password"),
                "Claude runs with {running:?}"
            );
            Ok(())
        },
    );

    steps.step(
        &format!("the reference behind {Q} now holds a new value"),
        |world, c, _| {
            set_up_work(world)?;
            seed_claude(
                world,
                json!([{"name": c[0], "value": "", "sensitive": true,
                        "secret": {"provider": "work", "reference": REFERENCE}}]),
                Value::Null,
            )?;
            resolve(world);
            vault(world)
                .values
                .insert(REFERENCE.into(), "sk-rotated".into());
            Ok(())
        },
    );
    steps.step(
        "the user refreshes the Claude provider in Settings",
        |world, _, _| {
            open_panel(world)?;
            let before = fake_config(&mut world.mc).writes.len();
            vault(world).writes_before = before;
            let calls = world.mc.calls.len();
            vault(world).calls_before = calls;
            world.dispatch("providerSettings.refresh", Value::Null)?;
            world.wait_for_with(
                move |w| {
                    w.mc.calls[calls..]
                        .iter()
                        .any(|c| c.method == "server.refreshProviders")
                },
                |w| {
                    format!(
                        "the providers to be refreshed; the panel is {}",
                        show(&panel(w))
                    )
                },
            )
        },
    );
    steps.step("the MC reads the references again", |world, _, _| {
        let calls = vault(world).calls_before;
        let asked: Vec<Value> = world.mc.calls[calls..]
            .iter()
            .filter(|c| c.method == "server.refreshProviders")
            .map(|c| c.payload.clone())
            .collect();
        expect!(
            asked.iter().any(|p| p["reloadSecrets"] == json!(true)),
            "the refresh did not ask to read the secrets again: {}",
            show(&Value::Array(asked))
        );
        Ok(())
    });
    steps.step(
        "only the instances whose values changed start again",
        |world, _, _| {
            // The refresh reads the secrets; no settings save restarts
            // every instance.
            let before = vault(world).writes_before;
            let after = fake_config(&mut world.mc).writes.len();
            expect!(after == before, "the refresh saved the settings");
            resolve(world);
            let restarted = vault(world).restarted.clone();
            expect!(
                restarted == vec![CLAUDE.to_owned()],
                "the instances started again are {restarted:?}"
            );
            Ok(())
        },
    );

    steps.step("1Password is locked when the MC starts", |world, _, _| {
        set_up_work(world)?;
        vault(world).locked = true;
        seed_claude(
            world,
            json!([{"name": "ANTHROPIC_API_KEY", "value": "", "sensitive": true,
                    "secret": {"provider": "work", "reference": REFERENCE}}]),
            Value::Null,
        )?;
        resolve(world);
        Ok(())
    });
    steps.step("the MC starts without waiting on it", |world, _, _| {
        world.wait_for_with(
            |w| panel(w)["status"] == json!("ready") && !entry(w, "Claude").is_null(),
            |w| {
                format!(
                    "the providers to be listed; the panel is {}",
                    show(&panel(w))
                )
            },
        )
    });
    steps.step(
        &format!(
            "the instances with references show as unavailable with {Q} until the read finishes"
        ),
        |world, c, _| {
            expect!(
                c[0] == READING,
                "the reason is \"{READING}\", not \"{}\"",
                c[0]
            );
            expect_unavailable(world, "Claude")?;
            vault(world).locked = false;
            resolve(world);
            wait_for_entry(
                world,
                "Claude",
                |_, found| found["headline"] != json!("Unavailable"),
                "to be available once its secrets are read",
            )?;
            Ok(())
        },
    );

    steps.step(
        &format!("the settings file holds {Q} as a reference to {Q} with (.+)"),
        |world, c, _| {
            set_up_work(world)?;
            let mut row = json!({"name": c[0], "value": "",
                                 "secret": {"provider": "work", "reference": REFERENCE}});
            if c[2].contains("set to false") {
                row["sensitive"] = json!(false);
            }
            seed_claude(world, json!([row]), Value::Null)
        },
    );
    steps.step(
        "the user opens the Claude instance in Settings",
        |world, _, _| {
            open_panel(world)?;
            world.part::<Shown>().0 = None;
            let brick = pane(world, 1600.0)?;
            let card = brick.item(world, &format!("provider_{CLAUDE}"))?;
            brick.write(world, card, "configuring", QmlValue::from(true))
        },
    );
    steps.step(
        &format!("{Q} shows its reference in the secret source picker"),
        |world, c, _| {
            let name = c[0].clone();
            wait_for_entry(
                world,
                "Claude",
                |_, found| {
                    found["variables"].as_array().is_some_and(|rows| {
                        rows.iter().any(|row| {
                            row["name"] == json!(name)
                                && row["sensitive"] == json!(true)
                                && row["secret"]["reference"] == json!(REFERENCE)
                        })
                    })
                },
                "to show the variable's reference",
            )?;
            let brick = pane(world, 1600.0)?;
            let row = brick.item(world, "variable_0")?;
            let Some(reference) = brick.find_in(world, row, "secretReference")? else {
                fail!("the row has no secret source picker");
            };
            let shown = brick.text_of(world, reference, "text");
            expect!(
                brick.flag(world, reference, "visible") && shown == REFERENCE,
                "the picker shows \"{shown}\""
            );
            let Some(source) = brick.find_in(world, row, "secretProvider")? else {
                fail!("the row has no secret provider choice");
            };
            let picked = brick.text_of(world, source, "currentText");
            expect!(picked == "Work", "the picker reads from \"{picked}\"");
            if let Some(value) = brick.find_in(world, row, "variableValue")? {
                expect!(
                    !brick.flag(world, value, "visible"),
                    "the row also asks for a value"
                );
            }
            Ok(())
        },
    );
    steps.step("saving that row keeps the reference", |world, _, _| {
        let before = fake_config(&mut world.mc).writes.len();
        act(
            world,
            "variable",
            json!({"instanceId": CLAUDE, "index": 0, "name": "ANTHROPIC_API_KEY "}),
        )?;
        world.wait_for_with(
            |w| {
                w.mc.peek::<super::settings::FakeConfig>()
                    .is_some_and(|config| config.writes.len() > before)
            },
            |_| "the row to be saved".into(),
        )?;
        world.sync()?;
        let saved = saved_instance(world, CLAUDE);
        let rows = saved["environment"].as_array().cloned().unwrap_or_default();
        expect!(
            rows.len() == 1
                && rows[0]["secret"] == json!({"provider": "work", "reference": REFERENCE})
                && rows[0]["sensitive"] == json!(true),
            "the saved row is {}",
            show(&Value::Array(rows))
        );
        Ok(())
    });

    steps.step(
        &format!(
            "the user points the (Antigravity API key|OpenCode server password) at {Q} in {Q}"
        ),
        |world, c, _| {
            let (id, driver, key, setting) = credential(&c[0]);
            let name = credential_name(&c[0]);
            seed_instance(
                world,
                id,
                json!({"driver": driver, "displayName": name, "enabled": true,
                       "config": {key: "typed-earlier"}}),
                provider(id, driver, name, json!({"instanceSettings": [setting]})),
            )?;
            wait_for_entry(
                world,
                name,
                |_, found| {
                    found["fields"]
                        .as_array()
                        .is_some_and(|all| all.iter().any(|f| f["key"] == json!(key)))
                },
                "to offer its credential",
            )?;
            let provider = offered_id(world, &c[2])?;
            pick_secret(world, id, &format!("field_{key}"), &provider, &c[1])?;
            vault(world).pointed = Some((id.into(), key.into(), true));
            world.sync()
        },
    );
    steps.step(
        "the MC reads the value from 1Password when it needs it",
        |world, _, _| {
            let Some((instance, key, _)) = vault(world).pointed.clone() else {
                fail!("nothing was pointed at a secret provider");
            };
            resolve(world);
            let running = vault(world)
                .running
                .get(&instance)
                .cloned()
                .unwrap_or_default();
            expect!(
                running.get(&key).map(String::as_str) == Some("sk-from-1password"),
                "{instance} runs with {running:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "while the reference cannot be read the (Antigravity|OpenCode) instance shows as unavailable with the reason",
        |world, c, _| {
            vault(world).locked = true;
            resolve(world);
            expect_unavailable(world, &c[0])
        },
    );
}
