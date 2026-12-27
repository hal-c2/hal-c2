//! Adding a provider and what its card says of the installed version, driven
//! on the Providers settings page itself (ProvidersSettings.qml): the wizard
//! and version scenarios of features/settings/providers-panel.feature that
//! are about what the page shows. The MC's side is `provider_settings`'.

use serde_json::{Value, json};

use super::provider_models::{click_on, instances, on_card, open_card, page, type_in};
use super::provider_settings::{
    act, amend, config_providers, entry, fake, offer, open_panel, open_wizard, panel, provider,
    recorded, saved_instance_peek, start_adding, wait_for_entry, wizard, wizard_closed,
};
use super::settings::{FakeConfig, fake_config, release_writes, save_elsewhere};
use crate::brick::Brick;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

/// What the scenario seeded, for the steps after it.
#[derive(Default)]
struct Adding {
    /// The provider the scenario is about, as its card names it.
    name: String,
    /// The wizard while its save was on the way.
    saving: String,
}

const GREEN: &str = "#22c55e";

fn long_label() -> String {
    "A label that says far too much ".repeat(4)[..100].to_owned()
}

/// The wizard on the page, opened if it is not.
fn wizard_page(world: &mut World) -> Outcome<Brick> {
    if wizard_closed(world) {
        open_wizard(world)?;
    }
    world.wait_for("the registry's first answer", |w| {
        wizard(w)["registry"]["agents"].is_array()
    })?;
    page(world)
}

fn at_step(world: &mut World, step: i64) -> Outcome {
    world.wait_for_with(
        |w| wizard(w)["step"] == json!(step),
        |w| format!("step {step}; the wizard is {}", show(&wizard(w))),
    )?;
    world.pump()
}

fn driver_id(world: &World, label: &str) -> String {
    wizard(world)["drivers"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|driver| driver["label"] == json!(label))
        .map(|driver| text(&driver["id"]))
        .unwrap_or_default()
}

/// The user picks `label` on the wizard's first step.
fn choose(world: &mut World, label: &str) -> Outcome {
    let brick = wizard_page(world)?;
    let id = driver_id(world, label);
    brick.click(world, &format!("driver_{id}"))?;
    world.wait_for_with(
        |w| wizard(w)["driver"] == json!(id),
        |w| format!("{label} to be chosen; the wizard is {}", show(&wizard(w))),
    )?;
    world.pump()
}

/// The user types `typed` over what the wizard's field `name` holds.
fn type_over(world: &mut World, name: &str, typed: &str) -> Outcome {
    let brick = page(world)?;
    brick.click(world, name)?;
    brick.press(world, "mod+a")?;
    brick.press(world, "backspace")?;
    world.type_text(typed)?;
    world.pump()
}

/// The visible text of `name` on the page, "" when it does not show.
fn said(world: &mut World, name: &str) -> Outcome<String> {
    let brick = page(world)?;
    Ok(brick
        .find_visible(world, name)?
        .map(|item| brick.text_of(world, item, "text"))
        .unwrap_or_default())
}

/// Opens the version details on the card of the provider named `name`.
fn open_details(world: &mut World, name: &str) -> Outcome {
    if !said(world, "advisoryDetail")?.is_empty() {
        return Ok(());
    }
    let id = text(&wait_for_entry(world, name, |_, _| true, "to be listed")?["instanceId"]);
    click_on(world, &id, "advisoryButton")?;
    world.pump()?;
    expect!(
        !said(world, "advisoryDetail")?.is_empty(),
        "{name}'s version details do not open"
    );
    Ok(())
}

fn no_update(world: &mut World) -> Outcome {
    let codex = entry(world, "Codex");
    expect!(
        codex["canUpdate"] == json!(false) && text(&codex["installLabel"]).is_empty(),
        "Codex is {}",
        show(&codex)
    );
    let brick = page(world)?;
    // With nothing to say there are no details to open either.
    if on_card(world, &brick, "codex", "advisoryButton")?.is_some() {
        open_details(world, "Codex")?;
    }
    for offered in ["update", "copyUpdateCommand"] {
        expect!(
            brick.find_visible(world, offered)?.is_none(),
            "the version details offer {offered}"
        );
    }
    Ok(())
}

/// "nothing changes" in a wizard whose save is on the way; false when none is.
pub(super) fn wizard_is_held(world: &mut World) -> Outcome<bool> {
    let held = world.part::<Adding>().saving.clone();
    if held.is_empty() {
        return Ok(false);
    }
    let now = show(&wizard(world));
    expect!(now == held, "the wizard was {held} and is {now}");
    Ok(true)
}

/// Clicks the `update` of the version details that are open.
fn press_update(world: &mut World) -> Outcome {
    let brick = page(world)?;
    let Some(button) = brick.find_visible(world, "update")? else {
        fail!("the version details offer no update");
    };
    let (x, y) = brick.at(world, button, 0.5, 0.5)?;
    world.click_at(x, y)
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the user enters an instance id of ([0-9]+) letters and continues"),
        |world, c, _| {
            choose(world, "Codex")?;
            page(world)?.click(world, "next")?;
            at_step(world, 1)?;
            let letters = "a".repeat(c[0].parse().unwrap_or_default());
            type_over(world, "instanceId", &letters)?;
            page(world)?.click(world, "next")
        },
    );
    steps.step(
        "an instance with the id suggested for a 100 character label exists",
        |world, _, _| {
            start_adding(world, "Claude", Some(&long_label()))?;
            let id = fake(world).suggested_id.clone();
            act(world, "wizardClose", Value::Null)?;
            let mut saved = instances(world);
            saved.insert(
                id.clone(),
                json!({"driver": "claudeAgent", "enabled": true}),
            );
            save_elsewhere(
                &mut world.mc,
                "providerInstances",
                Value::Object(saved),
                false,
            );
            world.wait_for_with(
                |w| show(&panel(w)["providers"]).contains(&id) && wizard_closed(w),
                |w| format!("{id} to be listed; the panel is {}", show(&panel(w))),
            )
        },
    );
    steps.step(
        &format!("the user adds a {Q} provider with that label"),
        |world, c, _| {
            choose(world, &c[0])?;
            page(world)?.click(world, "next")?;
            at_step(world, 1)?;
            type_over(world, "label", &long_label())?;
            page(world)?.click(world, "next")?;
            at_step(world, 2)?;
            fake(world).suggested_id = text(&wizard(world)["instanceId"]);
            page(world)?.click(world, "submit")
        },
    );
    steps.step(
        "the suggested instance id is a number-suffixed id of at most 64 characters",
        |world, _, _| {
            let id = fake(world).suggested_id.clone();
            expect!(
                id.starts_with("claudeAgent_a_label") && id.ends_with("_2") && id.len() <= 64,
                "the wizard suggested {id}"
            );
            world.wait_for_with(
                |w| {
                    saved_instance_peek(w, &id)
                        .is_some_and(|saved| saved["displayName"] == json!(long_label()))
                },
                |w| format!("{id} to be saved; the wizard is {}", show(&wizard(w))),
            )
        },
    );
    steps.step("the instance id is invalid", |world, _, _| {
        choose(world, "Codex")?;
        page(world)?.click(world, "next")?;
        at_step(world, 1)?;
        type_over(world, "instanceId", "9lives")?;
        // Going back is always allowed, whatever the id is.
        page(world)?.click(world, "back")?;
        at_step(world, 0)
    });
    steps.step(
        "the user jumps straight to the configuration step",
        |world, _, _| page(world)?.click(world, "step_2"),
    );
    steps.step("the user lands on the identity step", |world, _, _| {
        at_step(world, 1)?;
        let brick = page(world)?;
        expect!(
            brick.find_visible(world, "instanceId")?.is_some(),
            "the identity step does not show"
        );
        Ok(())
    });
    steps.step("the problem with the id is shown", |world, _, _| {
        let told = said(world, "instanceIdError")?;
        expect!(
            told.starts_with("Instance ID must start with a letter"),
            "the identity step says \"{told}\""
        );
        Ok(())
    });
    steps.step(
        &format!("the user typed the label {Q} for {Q} and picked a green accent"),
        |world, c, _| {
            choose(world, &c[1])?;
            page(world)?.click(world, "next")?;
            at_step(world, 1)?;
            type_over(world, "label", &c[0])?;
            act(world, "wizardAccent", json!({"color": GREEN}))?;
            page(world)?.click(world, "back")?;
            at_step(world, 0)
        },
    );
    steps.step(
        &format!("the user chooses {Q} and then {Q} again"),
        |world, c, _| {
            choose(world, &c[0])?;
            let other = wizard(world);
            expect!(
                other["label"] == json!(c[0]) && text(&other["accentColor"]).is_empty(),
                "{} starts as {}",
                c[0],
                show(&other)
            );
            choose(world, &c[1])
        },
    );
    steps.step(
        &format!("{Q} still has the label {Q} and the green accent"),
        |world, c, _| {
            page(world)?.click(world, "next")?;
            at_step(world, 1)?;
            let label = said(world, "label")?;
            let shown = wizard(world);
            expect!(
                shown["driverLabel"] == json!(c[0])
                    && label == c[1]
                    && shown["accentColor"] == json!(GREEN),
                "the label field holds \"{label}\" and the wizard is {}",
                show(&shown)
            );
            Ok(())
        },
    );
    steps.step(
        "the user is adding a provider instance and saving has started",
        |world, _, _| {
            choose(world, "Claude")?;
            page(world)?.click(world, "next")?;
            at_step(world, 1)?;
            type_over(world, "label", "Work")?;
            fake_config(&mut world.mc).hold_writes = true;
            page(world)?.click(world, "submit")?;
            world.wait_for("the save to be on its way", |w| {
                w.mc.peek::<FakeConfig>()
                    .is_some_and(|fake| fake.held_writes.len() == 1)
            })?;
            let shown = show(&wizard(world));
            world.part::<Adding>().saving = shown;
            Ok(())
        },
    );
    steps.step(
        "the user tries to move to another step or add it again",
        |world, _, _| {
            let brick = page(world)?;
            for button in ["next", "back", "step_0", "submit"] {
                let item = brick.item(world, button)?;
                expect!(
                    !brick.flag(world, item, "enabled"),
                    "{button} can be pressed while the instance is saved"
                );
                let (x, y) = brick.at(world, item, 0.5, 0.5)?;
                world.click_at(x, y)?;
            }
            // A key or a second window reaches the same actions.
            act(world, "wizardStep", json!({"step": 2}))?;
            act(world, "wizardSubmit", Value::Null)?;
            world.sync()
        },
    );
    steps.step("only one instance is created", |world, _, _| {
        release_writes(&mut world.mc)?;
        world.wait_for_with(wizard_closed, |w| {
            format!("the wizard to close; it is {}", show(&wizard(w)))
        })?;
        world.sync()?;
        let saved = instances(world);
        let writes = fake_config(&mut world.mc).writes.len();
        expect!(
            saved.len() == 1 && saved.contains_key("claudeAgent_work") && writes == 1,
            "{writes} writes saved {}",
            show(&Value::Object(saved))
        );
        Ok(())
    });

    // What the first step offers.
    steps.step(
        "the user opens the choice of providers to add",
        |world, _, _| {
            wizard_page(world)?;
            Ok(())
        },
    );
    steps.step(&format!("{Q} is marked {Q}"), |world, c, _| {
        let shown = if c[0] == "ACP Registry" {
            said(world, "registryHeading")?
        } else {
            let id = driver_id(world, &c[0]);
            said(world, &format!("driver_{id}"))?
        };
        expect!(
            shown.ends_with(&format!("{} ({})", c[0], c[1])),
            "the wizard says \"{shown}\""
        );
        Ok(())
    });
    steps.step(
        &format!("every {Q} instance in the list carries the same mark"),
        |world, c, _| {
            let driver = if c[0] == "Pi" { "pi" } else { "acpRegistry" };
            let ids = [format!("{driver}_one"), format!("{driver}_two")];
            for id in &ids {
                offer(world, provider(id, driver, id, Value::Null));
            }
            offer(world, provider("codex", "codex", "Codex", Value::Null));
            for id in &ids {
                wait_for_entry(world, id, |_, _| true, "to be listed")?;
            }
            wait_for_entry(world, "Codex", |_, _| true, "to be listed")?;
            let brick = page(world)?;
            for id in &ids {
                let badge = on_card(world, &brick, id, "badge")?
                    .map(|badge| brick.text_of(world, badge, "text"))
                    .unwrap_or_default();
                expect!(badge == "Early Access", "{id}'s card is marked \"{badge}\"");
            }
            expect!(
                on_card(world, &brick, "codex", "badge")?.is_none(),
                "Codex is marked too"
            );
            Ok(())
        },
    );
    steps.step(
        "Codex, Claude and HAL-C2's other own providers are offered first",
        |world, _, _| {
            let labels: Vec<String> = wizard(world)["drivers"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|driver| text(&driver["label"]))
                .collect();
            expect!(
                labels.starts_with(&["Codex".into(), "Claude".into()])
                    && labels.len() > 6
                    && !labels.iter().any(|label| label.contains("ACP")),
                "the wizard offers {}",
                labels.join(", ")
            );
            let brick = page(world)?;
            let heading = brick.item(world, "registryHeading")?;
            let (_, below) = brick.at(world, heading, 0.0, 0.0)?;
            for driver in wizard(world)["drivers"].as_array().into_iter().flatten() {
                let name = format!("driver_{}", text(&driver["id"]));
                let button = brick.item(world, &name)?;
                let (_, bottom) = brick.at(world, button, 0.0, 1.0)?;
                expect!(bottom <= below, "{name} is under the ACP Registry");
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the ACP Registry search is folded under {Q}"),
        |world, c, _| {
            let brick = page(world)?;
            let more = said(world, "registryMore")?;
            expect!(more == c[0], "the registry's button says \"{more}\"");
            for folded in ["registryQuery", "registryManual", "registryAgent_goose"] {
                expect!(
                    brick.find_visible(world, folded)?.is_none(),
                    "{folded} shows before it is asked for"
                );
            }
            Ok(())
        },
    );
    steps.step(
        &format!("opening {Q} shows registry results without waiting for a new search"),
        |world, _, _| {
            let brick = page(world)?;
            let before = recorded(world).searches.len();
            brick.click(world, "registryMore")?;
            world.pump()?;
            expect!(
                brick.find_visible(world, "registryAgent_goose")?.is_some()
                    && brick.find_visible(world, "registryQuery")?.is_some(),
                "the registry's agents do not show at once"
            );
            world.sync()?;
            let after = recorded(world).searches.len();
            expect!(after == before, "{} new searches ran", after - before);
            Ok(())
        },
    );

    // A second account.
    steps.step(
        &format!("{Q} already has a signed-in (Claude|Codex) account"),
        |world, c, _| {
            let id = if c[1] == "Claude" {
                "claudeAgent"
            } else {
                "codex"
            };
            open_panel(world)?;
            offer(
                world,
                provider(id, id, &c[1], json!({"auth": {"status": "authenticated"}})),
            );
            wait_for_entry(world, &c[1], |_, _| true, "to be listed")?;
            Ok(())
        },
    );
    steps.step(
        &format!("the user adds another {Q} provider on {Q}"),
        |world, c, _| {
            // Only the provider signed in is warned about.
            choose(world, "Cursor")?;
            let note = said(world, "accountNote")?;
            expect!(note.is_empty(), "adding Cursor says \"{note}\"");
            choose(world, &c[0])
        },
    );
    steps.step(
        &format!("the user is told {Q} already has a (Claude|Codex) account signed in"),
        |world, c, _| {
            let shown = panel(world);
            let label = shown["environments"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|row| row["id"] == shown["environmentId"])
                .map(|row| text(&row["label"]))
                .unwrap_or_default();
            let note = said(world, "accountNote")?;
            expect!(
                !label.is_empty()
                    && note.starts_with(&format!(
                        "{label} already has a {} account signed in.",
                        c[1]
                    )),
                "on {label} the wizard says \"{note}\""
            );
            Ok(())
        },
    );
    steps.step("the user can still add it", |world, _, _| {
        let driver = text(&wizard(world)["driver"]);
        page(world)?.click(world, "submit")?;
        world.wait_for_with(
            |w| {
                wizard_closed(w)
                    && saved_instance_peek(w, &format!("{driver}_2"))
                        .is_some_and(|saved| saved["driver"] == json!(driver))
            },
            |w| format!("a second {driver}; the panel is {}", show(&panel(w))),
        )
    });
    steps.step("no ACP Registry agent has been added", |world, _, _| {
        open_panel(world)?;
        offer(world, provider("codex", "codex", "Codex", Value::Null));
        Ok(())
    });
    steps.step("the user opens the provider settings", |world, _, _| {
        open_panel(world)?;
        world.sync()
    });
    steps.step("no ACP Registry instance is listed", |world, _, _| {
        wait_for_entry(world, "Codex", |_, _| true, "to be listed")?;
        let listed = panel(world)["providers"].clone();
        expect!(
            listed
                .as_array()
                .into_iter()
                .flatten()
                .all(|found| found["driver"] != json!("acpRegistry")),
            "the page lists {}",
            show(&listed)
        );
        let brick = page(world)?;
        expect!(
            !brick.shows(world, "ACP Registry")?,
            "the page names the ACP Registry"
        );
        Ok(())
    });
    steps.step(
        "ACP Registry is offered only when adding an instance",
        |world, _, _| {
            wizard_page(world)?;
            let heading = said(world, "registryHeading")?;
            expect!(
                heading.contains("ACP Registry"),
                "the wizard says \"{heading}\""
            );
            Ok(())
        },
    );

    // The installed version.
    steps.step(
        &format!("the user updates {Q} from its version details"),
        |world, c, _| {
            open_panel(world)?;
            offer(
                world,
                provider(
                    "claudeAgent",
                    "claudeAgent",
                    &c[0],
                    json!({
                        "version": "2.0.0",
                        "versionAdvisory": {
                            "status": "behind_latest",
                            "latestVersion": "2.1.0",
                            "updateCommand": "npm install -g @anthropic-ai/claude-code@latest",
                            "canUpdate": true,
                        },
                    }),
                ),
            );
            wait_for_entry(
                world,
                &c[0],
                |_, found| found["canUpdate"] == json!(true),
                "to offer an update",
            )?;
            open_details(world, &c[0])?;
            press_update(world)?;
            world.wait_for("the update to be asked for", |w| {
                recorded(w).updates.len() == 1
            })
        },
    );
    steps.step(&format!("the version details say {Q}"), |world, c, _| {
        world.wait_for_with(
            |w| entry(w, "Claude")["updating"] == json!(false),
            |w| format!("the update to end; Claude is {}", show(&entry(w, "Claude"))),
        )?;
        world.pump()?;
        let told = said(world, "updateError")?;
        expect!(told == c[0], "the version details say \"{told}\"");
        Ok(())
    });
    steps.step(
        &format!("a provider reports the version {Q}"),
        |world, c, _| {
            open_panel(world)?;
            let (id, name) = if c[0].starts_with("agy_") {
                ("antigravity", "Antigravity")
            } else {
                ("codex", "Codex")
            };
            world.part::<Adding>().name = name.into();
            offer(world, provider(id, id, name, json!({"version": c[0]})));
            Ok(())
        },
    );
    steps.step("the user looks at the provider", |world, _, _| {
        let name = world.part::<Adding>().name.clone();
        wait_for_entry(world, &name, |_, _| true, "to be listed")?;
        Ok(())
    });
    steps.step(&format!("its version reads {Q}"), |world, c, _| {
        let name = world.part::<Adding>().name.clone();
        let id = text(&entry(world, &name)["instanceId"]);
        let brick = page(world)?;
        let shown = on_card(world, &brick, &id, "version")?
            .map(|version| brick.text_of(world, version, "text"))
            .unwrap_or_default();
        expect!(shown == c[0], "{name}'s card says \"{shown}\"");
        Ok(())
    });
    steps.step(
        &format!("the installed {Q} is of limited support and the MC gave no message"),
        |world, c, _| {
            open_panel(world)?;
            offer(
                world,
                provider(
                    "opencode",
                    "opencode",
                    &c[0],
                    json!({
                        "version": "1.15.0",
                        "compatibilityAdvisory": {"status": "graceful"},
                    }),
                ),
            );
            Ok(())
        },
    );
    steps.step(&format!("the supported range is {Q}"), |world, c, _| {
        amend(
            world,
            "opencode",
            json!({"compatibilityAdvisory": {"status": "graceful", "recommendedRange": c[0]}}),
        )
    });
    steps.step("no version or range is recommended", |world, _, _| {
        let advisory = config_providers(world)[0]["compatibilityAdvisory"].clone();
        expect!(
            advisory == json!({"status": "graceful"}),
            "the MC recommends {}",
            show(&advisory)
        );
        Ok(())
    });
    steps.step(&format!("the details say {Q}"), |world, c, _| {
        open_details(world, "OpenCode")?;
        let told = said(world, "advisoryDetail")?;
        expect!(told == c[0], "the version details say \"{told}\"");
        Ok(())
    });
    steps.step(&format!("{Q} is on its latest release"), |world, c, _| {
        open_panel(world)?;
        offer(
            world,
            provider(
                "codex",
                "codex",
                &c[0],
                json!({
                    "version": "0.51.0",
                    "versionAdvisory": {
                        "status": "current",
                        "currentVersion": "0.51.0",
                        "latestVersion": "0.51.0",
                        "updateCommand": "npm install -g @openai/codex@latest",
                        "canUpdate": true,
                    },
                }),
            ),
        );
        Ok(())
    });
    steps.step(
        "the latest release is (known to be broken|unsupported) for this HAL-C2 release",
        |world, c, _| {
            let status = match c[0].as_str() {
                "unsupported" => "unsupported",
                _ => "broken",
            };
            amend(
                world,
                "codex",
                json!({"compatibilityAdvisory": {
                    "status": "supported", "latestVersionStatus": status,
                }}),
            )
        },
    );
    steps.step(&format!("the user is warned {Q}"), |world, c, _| {
        open_details(world, "Codex")?;
        let title = said(world, "advisoryTitle")?;
        expect!(title == c[0], "the version details are titled \"{title}\"");
        Ok(())
    });
    steps.step("no update is offered", |world, _, _| no_update(world));
    steps.step("no update or warning is shown", |world, _, _| {
        no_update(world)?;
        let brick = page(world)?;
        expect!(
            on_card(world, &brick, "codex", "version")?.is_some()
                && on_card(world, &brick, "codex", "advisoryButton")?.is_none(),
            "Codex is {}",
            show(&entry(world, "Codex"))
        );
        Ok(())
    });
    steps.step(
        &format!("{Q} is currently running a provider update"),
        |world, c, _| {
            open_panel(world)?;
            offer(
                world,
                provider(
                    "claudeAgent",
                    "claudeAgent",
                    "Claude",
                    json!({"version": "2.0.0"}),
                ),
            );
            offer(
                world,
                provider(
                    "codex",
                    "codex",
                    &c[0],
                    json!({
                        "version": "0.50.0",
                        "versionAdvisory": {
                            "status": "behind_latest",
                            "latestVersion": "0.51.0",
                            "updateCommand": "npm install -g @openai/codex@latest",
                            "canUpdate": true,
                        },
                    }),
                ),
            );
            wait_for_entry(
                world,
                &c[0],
                |_, found| found["canUpdate"] == json!(true),
                "to offer an update",
            )?;
            open_details(world, &c[0])?;
            press_update(world)?;
            wait_for_entry(
                world,
                &c[0],
                |w, found| found["updating"] == json!(true) && recorded(w).updates.len() == 1,
                "to be updating",
            )?;
            page(world)?.press(world, "escape")?;
            world.pump()
        },
    );
    steps.step(
        &format!("the user disables {Q} or saves a setting on {Q}"),
        |world, _, _| {
            open_card(world, "claudeAgent")?;
            type_in(world, "claudeAgent", "field_homePath", "~/.claude-work")?;
            page(world)?.press(world, "return")?;
            click_on(world, "claudeAgent", "enabled")
        },
    );
    steps.step(
        &format!("the change saves immediately without waiting for the {Q} update to finish"),
        |world, c, _| {
            world.wait_for_with(
                |w| {
                    saved_instance_peek(w, "claudeAgent").is_some_and(|saved| {
                        saved["enabled"] == json!(false)
                            && saved["config"]["homePath"] == json!("~/.claude-work")
                    })
                },
                |w| {
                    format!(
                        "Claude's changes to be saved; it is {}",
                        show(&saved_instance_peek(w, "claudeAgent").unwrap_or(Value::Null))
                    )
                },
            )?;
            expect!(
                entry(world, &c[0])["updating"] == json!(true),
                "{} is no longer updating",
                c[0]
            );
            Ok(())
        },
    );
}
