//! Maintaining an environment from the phone
//! (features/settings/updates.feature), as mobile-qt's UpdateSteps:
//! Settings → Maintenance, its server updates, release checks and provider
//! updates. The desktop's fake MC holds `server.updateServer` and
//! `server.updateProvider` calls (server_update.rs, provider_settings.rs);
//! these steps answer them from `world.mc.calls`.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use hal_c2_mc::Phase;
use hal_c2_mobile::maintenance;
use ljos::prelude::Engine;
use serde_json::{Value, json};

use crate::expect;
use crate::harness::{Outcome, Q, Steps, show};
use crate::phone::PhoneWorld;
use crate::phone::notifications::open_settings_page;
use crate::phone::pairing::{another, pair_beside, pair_with_environment};
use crate::steps::files_identity::set_scopes;
use crate::steps::settings::{publish_providers, send_config};
use crate::world::World;

/// A retry later than any scenario lasts.
const LATER: Duration = Duration::from_secs(600);
/// The install token the MC answers a desktop app's update with.
const TOKEN: &str = "install-1";

/// What the scenario says of the app and the release index, read when the
/// app starts (`install`).
struct Maintained {
    app_version: Option<String>,
    reconnect_deadline_ms: Option<u64>,
    /// The release index, newest first.
    releases: Arc<Mutex<Value>>,
}

impl Default for Maintained {
    fn default() -> Maintained {
        Maintained {
            app_version: None,
            reconnect_deadline_ms: None,
            releases: Arc::new(Mutex::new(json!([]))),
        }
    }
}

/// The maintenance seams, once a scenario of this file says what they are:
/// its app version, its reconnect deadline, and a release index that is the
/// scenario's, never GitHub's.
pub fn install(world: &mut World, engine: &Engine) {
    let Some(said) = world.peek_part::<Maintained>() else {
        return;
    };
    if let Some(version) = &said.app_version {
        maintenance::set_app_version(engine, version);
    }
    if let Some(ms) = said.reconnect_deadline_ms {
        maintenance::set_reconnect_deadline(engine, ms);
    }
    let releases = said.releases.clone();
    maintenance::set_release_index(engine, "https://releases.invalid/?page=");
    maintenance::set_release_fetch(
        engine,
        Arc::new(move |url: &str| {
            let page = if url.ends_with("=1") {
                releases.lock().unwrap_or_else(|e| e.into_inner()).clone()
            } else {
                json!([])
            };
            Ok(page.to_string().into_bytes())
        }),
    );
}

fn said(world: &mut World) -> &mut Maintained {
    world.part::<Maintained>()
}

fn own(world: &World) -> String {
    world.mc.environment_id.clone()
}

fn screen(world: &World) -> String {
    world.texts().join(" | ")
}

fn shown(world: &World, object_name: &str) -> bool {
    world
        .find(object_name)
        .is_some_and(|item| world.flag(item, "visible"))
}

fn text(world: &World, object_name: &str) -> String {
    world
        .find(object_name)
        .filter(|item| world.flag(*item, "visible"))
        .map(|item| world.text_of(item, "text"))
        .unwrap_or_default()
}

/// Waits for `object_name` to show `wanted`.
fn await_text(world: &mut World, object_name: &str, wanted: &str) -> Outcome {
    let (name, said) = (object_name.to_owned(), wanted.to_owned());
    let (name_said, wanted_said) = (name.clone(), said.clone());
    world.wait_until(
        move |world| text(world, &name) == said,
        move |world| {
            format!(
                "{name_said} to say \"{wanted_said}\"; it says \"{}\" and the screen says: {}",
                text(world, &name_said),
                screen(world)
            )
        },
    )
}

/// The paired environment is called `label`, before the phone pairs with it.
fn call_environment(world: &mut World, label: &str) -> Outcome {
    expect!(
        !world.is_open() || world.state("pairing")["phase"] != "paired",
        "the phone is already paired with {}",
        world.mc.label
    );
    world.mc.label = label.to_owned();
    Ok(())
}

/// The paired environment runs `version`, updated as `self_update` says.
fn describe(world: &mut World, version: &str, self_update: Value) {
    let id = own(world);
    world.mc.descriptor_fields.insert(
        id,
        json!({"serverVersion": version, "capabilities": self_update}),
    );
}

fn service() -> Value {
    json!({"serverSelfUpdate": "hot-upgrade"})
}

fn desktop_host() -> Value {
    json!({"serverSelfUpdate": "desktop-managed", "desktopAppUpdate": true})
}

/// "server", behind this app at 1.3.0 against 1.4.0, updated as
/// `self_update` says, and paired.
fn server_behind(world: &mut World, self_update: Value) -> Outcome {
    call_environment(world, "server")?;
    describe(world, "1.3.0", self_update);
    said(world).app_version = Some("1.4.0".into());
    pair_with_environment(world, false)
}

fn open_maintenance(world: &mut World) -> Outcome {
    open_settings_page(world, "/settings/maintenance", "maintenanceSettings")
}

/// The maintenance page, the session's permissions read: what it may start
/// is on screen.
fn open_operable(world: &mut World) -> Outcome {
    open_maintenance(world)?;
    let check = format!("maintenanceCheck-{}", own(world));
    world.wait_until(
        move |world| shown(world, &check),
        |world| {
            format!(
                "the checks to be offered; the screen says: {}",
                screen(world)
            )
        },
    )
}

fn touch_when_shown(world: &mut World, object_name: &str) -> Outcome {
    let name = object_name.to_owned();
    let what = name.clone();
    world.wait_until(
        move |world| shown(world, &name),
        move |world| format!("{what}; the screen says: {}", screen(world)),
    )?;
    world.touch(object_name)
}

fn calls(world: &World, method: &str) -> Vec<crate::fake_mc::Rpc> {
    world
        .mc
        .calls
        .iter()
        .filter(|rpc| rpc.method == method)
        .cloned()
        .collect()
}

/// The `count`th call of `method`, once the phone made it.
fn await_call(world: &mut World, method: &str, count: usize) -> Outcome<crate::fake_mc::Rpc> {
    let (wanted, said) = (method.to_owned(), method.to_owned());
    world.wait_until(
        move |world| calls(world, &wanted).len() >= count,
        move |world| {
            format!(
                "{count} call(s) of {said}; there were {}",
                calls(world, &said).len()
            )
        },
    )?;
    Ok(calls(world, method).swap_remove(count - 1))
}

/// Taps the update of the paired environment, and confirms it when a
/// desktop app runs it.
fn start_update(world: &mut World) -> Outcome {
    let env = own(world);
    touch_when_shown(world, &format!("maintenanceUpdate-{env}"))?;
    let desktop = world
        .mc
        .descriptor_fields
        .get(&env)
        .is_some_and(|fields| fields["capabilities"]["desktopAppUpdate"] == true);
    if desktop {
        touch_when_shown(world, "maintenanceConfirmUpdate")?;
    }
    Ok(())
}

/// The MC answers the update and the machine stays where it is: a desktop
/// app's update is ready to install, its outcome told later by the token.
fn answer_staying_behind(world: &mut World) -> Outcome {
    let rpc = await_call(world, "server.updateServer", 1)?;
    world.mc.reply(
        &rpc,
        json!({"targetVersion": rpc.payload["targetVersion"], "method": "desktop-app",
               "desktopUpdateToken": TOKEN}),
    );
    Ok(())
}

fn provider(driver: &str, enabled: bool, update_state: Option<Value>) -> Value {
    let mut provider = json!({
        "instanceId": driver,
        "driver": driver,
        "enabled": enabled,
        "installed": true,
        "availability": "available",
        "versionAdvisory": {"status": "behind_latest", "canUpdate": true,
                            "currentVersion": "0.50.0", "latestVersion": "0.51.0"},
    });
    if let Some(state) = update_state {
        provider["updateState"] = state;
    }
    provider
}

pub fn register(steps: &mut Steps) {
    register_server_updates(steps);
    register_releases(steps);
    register_providers(steps);
    register_blocked(steps);
}

fn register_server_updates(steps: &mut Steps) {
    steps.surface_step(
        &format!("the user updated the desktop app on {Q} and is waiting for it to come back"),
        |world, _, _| {
            server_behind(world, desktop_host())?;
            open_operable(world)?;
            let before = world.mc.subscribers("config").len();
            start_update(world)?;
            answer_staying_behind(world)?;
            // The phone hears its MC's config for how the install went.
            world.wait_until(
                move |world| world.mc.subscribers("config").len() > before,
                |world| {
                    format!(
                        "the phone to wait on the install; the screen says: {}",
                        screen(world)
                    )
                },
            )?;
            world.sync()
        },
    );
    steps.surface_step(
        &format!("its MC says the install failed because {Q}"),
        |world, c, _| {
            let env = own(world);
            send_config(
                &world.mc,
                &env,
                json!({"t": "config.ready", "updateOutcome":
                       {"id": TOKEN, "status": "failed", "reason": c[0]}}),
            );
            Ok(())
        },
    );
    steps.surface_step(
        &format!("the user updated {Q} and it comes back on the same version"),
        |world, _, _| {
            said(world).reconnect_deadline_ms = Some(0);
            server_behind(world, service())?;
            open_operable(world)?;
            start_update(world)?;
            answer_staying_behind(world)
        },
    );
    steps.surface_step("the wait for it runs out", |world, _, _| {
        let env = own(world);
        await_text(
            world,
            &format!("maintenanceOutcome-{env}"),
            "server update failed: it did not come back on a new version. Try again.",
        )
    });
    steps.surface_step(&format!("{Q} comes back on {Q}"), |world, c, _| {
        let env = own(world);
        expect!(
            world.mc.label == c[0],
            "the paired environment is {}",
            world.mc.label
        );
        let fields = world
            .mc
            .descriptor_fields
            .entry(env)
            .or_insert_with(|| json!({}));
        fields["serverVersion"] = json!(c[1]);
        world.mc.announce_environment();
        Ok(())
    });
    // How an update the phone started went.
    steps.surface_step(
        "the user is told \"([^\"]* update failed: [^\"]*)\"",
        |world, c, _| {
            let env = own(world);
            await_text(world, &format!("maintenanceOutcome-{env}"), &c[0])
        },
    );
    steps.surface_step(
        &format!("the update of {Q} can be started again"),
        |world, _, _| {
            let before = calls(world, "server.updateServer").len();
            start_update(world)?;
            await_call(world, "server.updateServer", before + 1).map(drop)
        },
    );
    // The phone's maintenance says it; an update started from the
    // conversation's notice is told in a toast, as on the desktop.
    steps.surface_step(
        &format!("the user is told {Q} was updated and reconnected on {Q}"),
        |world, c, _| {
            let env = own(world);
            let outcome = format!("maintenanceOutcome-{env}");
            let (on_phone, title, description) = (
                format!("{} was updated and reconnected on {}.", c[0], c[1]),
                format!("{} updated", c[0]),
                format!("Reconnected on hal-c2@{}.", c[1]),
            );
            let toasted = move |world: &World| {
                world.state("toasts")["items"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .any(|toast| {
                        toast["title"] == title.as_str()
                            && toast["type"] == "success"
                            && toast["description"] == description.as_str()
                    })
            };
            let (watched, said) = (outcome.clone(), on_phone.clone());
            world.wait_until(
                move |world| text(world, &watched) == said || toasted(world),
                move |world| {
                    format!(
                        "\"{on_phone}\"; the screen says: {}; the toasts are {}",
                        screen(world),
                        show(&world.state("toasts"))
                    )
                },
            )?;
            if world.find(&outcome).is_some() {
                await_text(
                    world,
                    &format!("maintenanceVersion-{env}"),
                    &format!("Version {}", c[1]),
                )?;
            }
            Ok(())
        },
    );
}

fn register_releases(steps: &mut Steps) {
    steps.surface_step(&format!("{Q} is connected to the phone"), |world, c, _| {
        call_environment(world, &c[0])?;
        describe(world, "1.3.0", service());
        // Newest first: a nightly past it, which a stable server does not
        // follow, and a draft.
        *said(world)
            .releases
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = json!([
            {"tag_name": "v1.5.0-nightly.20261030.1"},
            {"tag_name": "v1.6.0", "draft": true},
            {"tag_name": "v1.4.0"},
            {"tag_name": "v1.3.0"},
        ]);
        pair_with_environment(world, false)
    });
    steps.surface_step(
        &format!("the user checks {Q} for updates"),
        |world, c, _| {
            expect!(
                world.mc.label == c[0],
                "the paired environment is {}",
                world.mc.label
            );
            open_operable(world)?;
            let env = own(world);
            world.touch(&format!("maintenanceCheck-{env}"))
        },
    );
    steps.surface_step(
        &format!("the phone says whether a newer HAL-C2 release is available on {Q}'s channel"),
        |world, _, _| {
            let env = own(world);
            await_text(
                world,
                &format!("maintenanceRelease-{env}"),
                "Version 1.4.0 is available.",
            )?;
            await_text(
                world,
                &format!("maintenanceUpdate-{env}"),
                "Update to 1.4.0",
            )
        },
    );
}

fn register_providers(steps: &mut Steps) {
    steps.surface_step(
        &format!("Codex is enabled on {Q} and Claude is not"),
        |world, c, _| {
            call_environment(world, &c[0])?;
            publish_providers(
                &mut world.mc,
                vec![
                    provider("codex", true, None),
                    provider("claudeAgent", false, None),
                ],
            );
            pair_with_environment(world, false)
        },
    );
    steps.surface_step(
        &format!("Codex is enabled on {Q} and behind its latest release"),
        |world, c, _| {
            call_environment(world, &c[0])?;
            publish_providers(&mut world.mc, vec![provider("codex", true, None)]);
            pair_with_environment(world, false)
        },
    );
    steps.surface_step(
        &format!("the user opens the maintenance of {Q} on the phone"),
        |world, c, _| {
            expect!(
                world.mc.label == c[0],
                "the paired environment is {}",
                world.mc.label
            );
            open_maintenance(world)
        },
    );
    steps.surface_step(
        &format!("only Codex is offered for update on {Q}"),
        |world, _, _| {
            let env = own(world);
            await_text(
                world,
                &format!("maintenanceUpdateProvider-{env}-codex"),
                "Update Codex",
            )?;
            expect!(
                !shown(world, &format!("maintenanceProvider-{env}-claudeAgent")),
                "Claude is offered, though it is turned off; the screen says: {}",
                screen(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        &format!("the user updates Codex on {Q} from the phone"),
        |world, _, _| {
            open_operable(world)?;
            let env = own(world);
            touch_when_shown(world, &format!("maintenanceUpdateProvider-{env}-codex"))
        },
    );
    steps.surface_step(
        "the phone shows the update's progress until it ends",
        |world, _, _| {
            let env = own(world);
            let (status, button) = (
                format!("maintenanceProviderStatus-{env}-codex"),
                format!("maintenanceUpdateProvider-{env}-codex"),
            );
            // The MC holds the update until the scenario ends it.
            let rpc = await_call(world, "server.updateProvider", 1)?;
            await_text(world, &status, "Updating…")?;
            expect!(
                !shown(world, &button),
                "Codex can be updated again while it updates; the screen says: {}",
                screen(world)
            );
            publish_providers(
                &mut world.mc,
                vec![provider(
                    "codex",
                    true,
                    Some(json!({"status": "running", "message": "Installing Codex 0.51.0"})),
                )],
            );
            await_text(world, &status, "Installing Codex 0.51.0")?;
            let ended = vec![provider(
                "codex",
                true,
                Some(json!({"status": "failed", "message": "npm is not installed"})),
            )];
            publish_providers(&mut world.mc, ended.clone());
            world.mc.reply(&rpc, json!({"providers": ended}));
            Ok(())
        },
    );
    steps.surface_step(
        "it says whether the update succeeded and, if it failed, why",
        |world, _, _| {
            let env = own(world);
            await_text(
                world,
                &format!("maintenanceProviderStatus-{env}-codex"),
                "Failed: npm is not installed",
            )?;
            // And it can be tried again.
            await_text(
                world,
                &format!("maintenanceUpdateProvider-{env}-codex"),
                "Update Codex",
            )
        },
    );
}

fn register_blocked(steps: &mut Steps) {
    steps.surface_step(
        // Only "server": other domains' environments are "not connected" their own way.
        "\"(server)\" (is not connected|is connected without the operate scope)",
        |world, c, _| {
            call_environment(world, &c[0])?;
            if c[1] == "is connected without the operate scope" {
                set_scopes(&mut world.mc, vec!["orchestration:read".into()]);
                return pair_with_environment(world, false);
            }
            pair_with_environment(world, false)?;
            world
                .client()
                .set_retry_delays(vec![Duration::from_millis(20), LATER]);
            world.mc.stop_accepting();
            world.mc.drop_connection();
            world.wait_for_with(
                |w| {
                    let status = w.client().status();
                    status.phase == Phase::Retrying && status.retry_delay == LATER
                },
                |w| {
                    format!(
                        "the phone to give up for now; the connection is {}",
                        show(&w.state("connection"))
                    )
                },
            )
        },
    );
    steps.surface_step(
        "its updates cannot be started and the user is told why",
        |world, _, _| {
            const UNCONNECTED: &str = "Connect this environment to manage it.";
            const UNPERMITTED: &str =
                "This connection does not have permission to manage the environment.";
            let env = own(world);
            let blocked = format!("maintenanceBlocked-{env}");
            let (watched, named) = (blocked.clone(), blocked.clone());
            world.wait_until(
                move |world| {
                    let why = text(world, &watched);
                    why == UNCONNECTED || why == UNPERMITTED
                },
                move |world| format!("{named} to say why; the screen says: {}", screen(world)),
            )?;
            let connected = world.state("connection")["phase"] == "connected";
            let why = text(world, &blocked);
            expect!(
                why == if connected { UNPERMITTED } else { UNCONNECTED },
                "the phone says \"{why}\" while its connection is {}",
                show(&world.state("connection"))
            );
            for control in [
                "maintenanceCheck-",
                "maintenanceUpdate-",
                "maintenanceRefresh-",
            ] {
                expect!(
                    !shown(world, &format!("{control}{env}")),
                    "{control}{env} can still be used"
                );
            }
            let state = world.state("maintenance");
            expect!(
                state["updatable"] == 0,
                "an update can still be started: {}",
                show(&state)
            );
            Ok(())
        },
    );
    // Scope-gated server updates (#2080): access:write + terminal:operate,
    // while orchestration:operate maintenance & provider actions stay enabled.
    steps.surface_step("\"(server)\" is behind the app", |world, c, _| {
        call_environment(world, &c[0])?;
        describe(world, "1.3.0", service());
        said(world).app_version = Some("1.4.0".into());
        Ok(())
    });
    steps.surface_step(
        "the user's session is missing (access:write|terminal:operate)",
        |world, c, _| {
            let missing = &c[0];
            let scopes: Vec<String> = [
                "orchestration:read",
                "orchestration:operate",
                "access:write",
                "terminal:operate",
            ]
            .into_iter()
            .filter(|scope| *scope != missing.as_str())
            .map(str::to_owned)
            .collect();
            set_scopes(&mut world.mc, scopes);
            Ok(())
        },
    );
    steps.surface_step(
        "the user looks at the update offer for \"(server)\"",
        |world, _, _| {
            pair_with_environment(world, false)?;
            open_operable(world)
        },
    );
    steps.surface_step(
        "the server update cannot be started and the user is told it needs (access:write|terminal:operate)",
        |world, c, _| {
            let missing = c[0].clone();
            let env = own(world);
            let reason_id = format!("maintenanceServerUpdateBlocked-{env}");
            let (watched, expected) = (reason_id.clone(), missing.clone());
            let (named, wanted) = (reason_id.clone(), missing.clone());
            world.wait_until(
                move |world| text(world, &watched).contains(&expected),
                move |world| {
                    format!(
                        "{named} to name {wanted}; the screen says: {}",
                        screen(world)
                    )
                },
            )?;
            let update_btn = format!("maintenanceUpdate-{env}");
            let update_item = world.find(&update_btn);
            expect!(
                update_item.is_some_and(|item| world.flag(item, "visible") && !world.flag(item, "enabled")),
                "{update_btn} should be visible and disabled; state={}",
                show(&world.state("maintenance"))
            );
            // Provider / check maintenance stays available because orchestration:operate is held.
            for control in ["maintenanceCheck-", "maintenanceRefresh-"] {
                let name = format!("{control}{env}");
                expect!(
                    world.find(&name).is_some_and(|item| world.flag(item, "visible") && world.flag(item, "enabled")),
                    "{name} should stay enabled"
                );
            }
            let state = world.state("maintenance");
            expect!(
                state["updatable"] == 0,
                "Update all should be hidden: {}",
                show(&state)
            );
            world.dispatch("maintenance.update", json!({"environment": env}))?;
            world.dispatch("maintenance.updateAll", json!({}))?;
            world.sync()?;
            expect!(
                calls(world, "server.updateServer").is_empty(),
                "server.updateServer must not be called without required scopes"
            );
            Ok(())
        },
    );
    // A machine the phone paired beside its own is called over its own
    // link, so that link's session decides what may update it.
    steps.surface_step(
        "another machine \"(workstation)\" is behind the app and its link's session is missing (access:write|terminal:operate)",
        |world, c, _| {
            let (name, missing) = (c[0].clone(), c[1].clone());
            let scopes: Vec<String> = [
                "orchestration:read",
                "orchestration:operate",
                "access:write",
                "terminal:operate",
            ]
            .into_iter()
            .filter(|scope| *scope != missing.as_str())
            .map(str::to_owned)
            .collect();
            let other = another(world, &name);
            let id = other.environment_id.clone();
            other.descriptor_fields.insert(
                id,
                json!({"serverVersion": "1.3.0", "capabilities": service()}),
            );
            set_scopes(other, scopes);
            Ok(())
        },
    );
    steps.surface_step(
        "the user looks at the update offer for \"workstation\"",
        |world, _, _| {
            pair_with_environment(world, false)?;
            pair_beside(world, "workstation")?;
            open_operable(world)
        },
    );
    steps.surface_step(
        "updating \"workstation\" is refused and the user is told it needs (access:write|terminal:operate)",
        |world, c, _| {
            let missing = c[0].clone();
            let remote = world
                .others
                .iter()
                .find(|mc| mc.name == "mc-b")
                .map(|mc| mc.environment_id.clone())
                .unwrap_or_default();
            let reason_id = format!("maintenanceServerUpdateBlocked-{remote}");
            let (watched, expected) = (reason_id.clone(), missing.clone());
            let (named, wanted) = (reason_id, missing);
            world.wait_until(
                move |world| text(world, &watched).contains(&expected),
                move |world| {
                    format!(
                        "{named} to name {wanted}; the screen says: {}",
                        screen(world)
                    )
                },
            )?;
            let update_btn = format!("maintenanceUpdate-{remote}");
            expect!(
                world
                    .find(&update_btn)
                    .is_some_and(|item| world.flag(item, "visible") && !world.flag(item, "enabled")),
                "{update_btn} should be visible and disabled; state={}",
                show(&world.state("maintenance"))
            );
            world.dispatch("maintenance.update", json!({"environment": remote}))?;
            world.sync()?;
            let asked = calls(world, "server.updateServer").len()
                + world
                    .others
                    .iter()
                    .map(|mc| mc.calls.iter().filter(|rpc| rpc.method == "server.updateServer").count())
                    .sum::<usize>();
            expect!(
                asked == 0,
                "server.updateServer must not be called over a link without the scope"
            );
            Ok(())
        },
    );
    steps.surface_step("\"(server)\" can still be updated", |world, _, _| {
        let env = own(world);
        let (button, reason) = (
            format!("maintenanceUpdate-{env}"),
            format!("maintenanceServerUpdateBlocked-{env}"),
        );
        let (watched, named) = (button.clone(), button.clone());
        world.wait_until(
            move |world| {
                world
                    .find(&watched)
                    .is_some_and(|item| world.flag(item, "visible") && world.flag(item, "enabled"))
            },
            move |world| format!("{named} to be enabled; the screen says: {}", screen(world)),
        )?;
        expect!(
            !shown(world, &reason),
            "{reason} says \"{}\"",
            text(world, &reason)
        );
        Ok(())
    });
}
