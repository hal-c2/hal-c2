//! Signing in, and the runtime the environment installs (Antigravity), on a
//! provider's card of the Providers settings page: the "Antigravity" and
//! "Signing in" scenarios of features/settings/providers-panel.feature that
//! say what the card shows. The MC's side is `provider_settings`'.

use serde_json::{Map, Value, json};

use super::composer_model_control::tap;
use super::provider_models::{click_on, on_card, open_card, page, reveal, type_in};
use super::provider_settings::{
    SIGN_IN_URL, act, answer, fake, gemini, install_state, offer, open_panel, provider, recorded,
    seed_instance, send_auth, send_install, sign_in_method, wait_for_entry,
};
use crate::brick::Shown;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const ANTIGRAVITY: &str = "antigravity";
const GEMINI: &str = "gemini";
const CODE: &str = "ABCD-1234";
const RETURNED: &str = "http://localhost:1455/callback?code=abc";
const PROBLEM: &str = "Google could not be reached.";
/// How much of a paste the login terminal takes at once.
const PIECE: usize = 4096;

#[derive(Default)]
struct Account {
    /// The page's subscription to the sign-in state before the step.
    followed: Vec<i64>,
    /// What the user pasted into the login terminal.
    pasted: String,
}

/// The settings page showing `name`'s card, open.
fn show_card(world: &mut World, id: &str) -> Outcome {
    world.sync()?;
    // The settings page, not what an earlier step left on screen.
    world.part::<Shown>().0 = None;
    open_card(world, id)
}

/// The environment's managed runtime, `patch` over one that is not installed.
fn runtime(world: &mut World, patch: Value) {
    let mut state = Map::from_iter([
        ("driver".to_owned(), json!("antigravity")),
        ("operationId".to_owned(), Value::Null),
        ("phase".to_owned(), json!("idle")),
        ("downloadedBytes".to_owned(), json!(0)),
        ("totalBytes".to_owned(), json!(140_000_000)),
        ("version".to_owned(), json!("1.2.0")),
        ("installedVersion".to_owned(), Value::Null),
        ("canRemove".to_owned(), json!(false)),
        ("message".to_owned(), Value::Null),
    ]);
    state.extend(patch.as_object().cloned().unwrap_or_default());
    fake(world).install = state;
}

/// Antigravity as its environment lists it.
fn antigravity(installed: bool, enabled: bool, auth_status: &str) -> Value {
    provider(
        ANTIGRAVITY,
        ANTIGRAVITY,
        "Antigravity",
        json!({
            "installed": installed,
            "enabled": enabled,
            "auth": {"status": auth_status},
            "setup": {"canAuthenticate": true, "canInstall": true},
        }),
    )
}

fn list_antigravity(world: &mut World, listed: Value) -> Outcome {
    open_panel(world)?;
    offer(world, listed);
    wait_for_entry(
        world,
        "Antigravity",
        |_, found| !found["runtime"].is_null() && !found["account"].is_null(),
        "to show its runtime and account",
    )?;
    Ok(())
}

/// Antigravity running the executable its settings name, which does not work.
fn custom_antigravity(world: &mut World, enabled: bool) -> Outcome {
    seed_instance(
        world,
        ANTIGRAVITY,
        json!({
            "driver": ANTIGRAVITY,
            "enabled": enabled,
            "config": {"binaryPath": "/opt/antigravity/agy"},
        }),
        antigravity(false, enabled, "unknown"),
    )
}

/// "Gemini" on the environment `label`, its card open.
fn show_gemini(world: &mut World, label: &str, auth_status: &str) -> Outcome {
    if !label.is_empty() {
        world.mc.label = label.to_owned();
        world.mc.announce_environment();
    }
    open_panel(world)?;
    offer(world, gemini(auth_status));
    wait_for_entry(
        world,
        "Gemini",
        |_, found| !found["account"].is_null(),
        "to show its account",
    )?;
    show_card(world, GEMINI)
}

/// What sign-in waits on, reported by the environment for `flow`.
fn waits_on(world: &mut World, flow: &str, interaction: Value) -> Outcome {
    send_auth(
        &mut world.mc,
        GEMINI,
        json!({"phase": "waiting", "flowId": flow, "interaction": interaction}),
    );
    world.sync()?;
    world.pump()
}

fn browser(accepts_callback: bool) -> Value {
    json!({
        "id": "browser-1",
        "type": "browser",
        "url": SIGN_IN_URL,
        "requiresConsent": false,
        "acceptsCallback": accepts_callback,
    })
}

/// The text `name` shows on the card, "" when it does not show.
fn said(world: &mut World, id: &str, name: &str) -> Outcome<String> {
    let brick = page(world)?;
    Ok(match on_card(world, &brick, id, name)? {
        Some(item) => brick.text_of(world, item, "text"),
        None => String::new(),
    })
}

/// Whether the card has the button `name` and it can be pressed.
fn offers(world: &mut World, id: &str, name: &str) -> Outcome<bool> {
    let brick = page(world)?;
    Ok(match on_card(world, &brick, id, name)? {
        Some(button) => brick.flag(world, button, "enabled"),
        None => false,
    })
}

/// Which of the two cards the scenario opened.
fn subject(world: &mut World) -> Outcome<&'static str> {
    let brick = page(world)?;
    for id in [ANTIGRAVITY, GEMINI] {
        if brick.find(world, &format!("provider_{id}"))?.is_some() {
            return Ok(id);
        }
    }
    fail!("neither card is on the page")
}

fn card_shows(world: &mut World, line: &str) -> Outcome<bool> {
    let id = subject(world)?;
    let brick = page(world)?;
    let card = brick.item(world, &format!("provider_{id}"))?;
    brick.shows_under(world, card, line)
}

/// The account's error, once the sign-in said one.
fn told(world: &mut World, want: &str) -> Outcome {
    world.sync()?;
    world.pump()?;
    let error = said(world, GEMINI, "accountError")?;
    expect!(error == want, "the card says \"{error}\"");
    Ok(())
}

/// Whether the sign-in link the user copied is on the clipboard, for "the link
/// is on the clipboard"; None when no sign-in link was copied.
pub(super) fn link_copied(world: &mut World) -> Option<bool> {
    let shown = world.part::<Shown>().0.is_some();
    let waiting = fake(world).auth.contains_key(GEMINI);
    (shown && waiting).then(|| world.clipboard() == SIGN_IN_URL)
}

/// The input the login terminal got; its size alone, sent as it opens, is none.
fn received(world: &World) -> Vec<String> {
    recorded(world)
        .responses
        .iter()
        .map(|response| text(&response["response"]["data"]))
        .filter(|data| !data.is_empty())
        .collect()
}

fn paste_long(world: &mut World) -> Outcome {
    // Every part differs, so a piece out of order shows.
    let pasted: String = (0..2000).map(|n| format!("{n:05}")).collect();
    world.part::<Account>().pasted = pasted.clone();
    act(
        world,
        "signInTerminal",
        json!({"instanceId": GEMINI, "data": pasted}),
    )
}

fn login_terminal(world: &mut World) -> Outcome {
    show_gemini(world, "", "unauthenticated")?;
    waits_on(
        world,
        "flow-1",
        json!({"id": "terminal", "type": "terminal", "output": "Code: ", "outputOffset": 6}),
    )?;
    wait_for_entry(
        world,
        "Gemini",
        |_, found| !found["account"]["terminal"].is_null(),
        "to show the login terminal",
    )?;
    Ok(())
}

/// Picks `name` in the sign-in method choice, `from` the row it is on.
fn choose_method(world: &mut World, steps: usize) -> Outcome {
    click_on(world, GEMINI, "signInMethod")?;
    world.pump()?;
    for _ in 0..steps {
        tap(world, "arrowdown")?;
    }
    tap(world, "enter")?;
    world.pump()
}

pub fn register(steps: &mut Steps) {
    register_runtime(steps);
    register_account(steps);
    register_sign_in(steps);
}

fn register_runtime(steps: &mut Steps) {
    // Where the runtime stands.
    steps.step(
        "the runtime is not installed and its size is not known",
        |world, _, _| {
            runtime(world, json!({"totalBytes": null}));
            list_antigravity(world, antigravity(false, true, "unknown"))
        },
    );
    steps.step(
        r"the runtime is not installed and the download is (\d+) MB",
        |world, c, _| {
            let megabytes: u64 = c[0].parse().unwrap_or_default();
            runtime(world, json!({"totalBytes": megabytes * 1_000_000}));
            list_antigravity(world, antigravity(false, true, "unknown"))
        },
    );
    steps.step(
        r"([\d.]+) MB of a (\d+) MB download have arrived",
        |world, c, _| {
            let bytes = |n: &str| (n.parse::<f64>().unwrap_or_default() * 1e6) as u64;
            runtime(
                world,
                json!({
                    "phase": "downloading",
                    "operationId": "op-1",
                    "downloadedBytes": bytes(&c[0]),
                    "totalBytes": bytes(&c[1]),
                }),
            );
            list_antigravity(world, antigravity(false, true, "unknown"))
        },
    );
    steps.step("the download is being (unpacked|checked)", |world, c, _| {
        let phase = if c[0] == "unpacked" {
            "extracting"
        } else {
            "verifying"
        };
        runtime(world, json!({"phase": phase, "operationId": "op-1"}));
        list_antigravity(world, antigravity(false, true, "unknown"))
    });
    steps.step("the runtime is installed", |world, _, _| {
        runtime(
            world,
            json!({"installedVersion": "1.2.0", "canRemove": true}),
        );
        list_antigravity(world, antigravity(true, true, "unknown"))
    });
    steps.step(
        "a custom binary path is set and (nothing runs there|the instance is off)",
        |world, c, _| {
            // A managed copy is there too: it says nothing of the custom one.
            runtime(
                world,
                json!({"installedVersion": "1.2.0", "canRemove": true}),
            );
            custom_antigravity(world, c[0] == "nothing runs there")
        },
    );
    steps.step("the user opens the Antigravity instance", |world, _, _| {
        show_card(world, ANTIGRAVITY)
    });
    steps.step(&format!("the card says {Q}"), |world, c, _| {
        expect!(
            card_shows(world, &c[0])?,
            "the card does not say \"{}\"; the runtime is {}",
            c[0],
            show(&install_state(&mut world.mc))
        );
        Ok(())
    });

    // What the install action is called.
    steps.step("nothing is installed", |world, _, _| {
        runtime(world, json!({}));
        list_antigravity(world, antigravity(false, true, "unknown"))
    });
    steps.step("a managed runtime is not installed yet", |world, _, _| {
        // Antigravity runs from the machine's own copy.
        runtime(world, json!({}));
        list_antigravity(world, antigravity(true, true, "unknown"))
    });
    steps.step("a newer runtime is available", |world, _, _| {
        runtime(world, json!({"installedVersion": "1.1.0"}));
        list_antigravity(world, antigravity(true, true, "unknown"))
    });
    steps.step("the runtime is installed and current", |world, _, _| {
        runtime(world, json!({"installedVersion": "1.2.0"}));
        list_antigravity(world, antigravity(true, true, "unknown"))
    });
    steps.step("the last installation failed", |world, _, _| {
        runtime(world, json!({"phase": "failed", "message": PROBLEM}));
        list_antigravity(world, antigravity(false, true, "unknown"))
    });
    steps.step(&format!("the install action reads {Q}"), |world, c, _| {
        let label = said(world, ANTIGRAVITY, "runtimeInstall")?;
        expect!(label == c[0], "the install action reads \"{label}\"");
        Ok(())
    });

    // Removing it.
    steps.step(
        &format!("the Antigravity runtime is installed on {Q}"),
        |world, c, _| {
            world.mc.label = c[0].clone();
            world.mc.announce_environment();
            runtime(
                world,
                json!({"installedVersion": "1.2.0", "canRemove": true}),
            );
            list_antigravity(world, antigravity(true, true, "unknown"))
        },
    );
    steps.step("the user removes the downloaded runtime", |world, _, _| {
        show_card(world, ANTIGRAVITY)?;
        click_on(world, ANTIGRAVITY, "runtimeRemove")
    });
    steps.step(
        &format!("the user is asked to confirm removing it from {Q}"),
        |world, c, _| {
            asked(
                world,
                "Remove runtime?",
                &format!("Remove the downloaded Antigravity runtime from {}?", c[0]),
            )
        },
    );
    steps.step(
        "the question says the Google sign-in and thread history are kept",
        |world, _, _| {
            asked(
                world,
                "Remove runtime?",
                "Google sign-in and thread history are kept.",
            )?;
            expect!(
                fake(world).install_calls.is_empty(),
                "the runtime was removed before the answer"
            );
            answer(world, false)
        },
    );

    // The instance's own executable.
    steps.step("a managed runtime is installed", |world, _, _| {
        runtime(
            world,
            json!({"installedVersion": "1.2.0", "canRemove": true}),
        );
        Ok(())
    });
    steps.step(
        "the instance's binary path points at a runtime that does not work",
        |world, _, _| custom_antigravity(world, true),
    );
    steps.step("Antigravity is shown as unavailable", |world, _, _| {
        let status = said(world, ANTIGRAVITY, "runtimeStatus")?;
        expect!(
            status == "The configured Antigravity runtime is unavailable.",
            "the runtime says \"{status}\""
        );
        Ok(())
    });
    steps.step("signing in is not offered", |world, _, _| {
        expect!(
            !offers(world, ANTIGRAVITY, "signIn")?,
            "signing in is offered"
        );
        Ok(())
    });
}

/// The question the user is asked has `title` and says `line`.
fn asked(world: &mut World, title: &str, line: &str) -> Outcome {
    world.wait_for("the user to be asked", |w| {
        w.state("confirmation").is_object()
    })?;
    let question = world.state("confirmation");
    expect!(
        question["title"] == json!(title) && text(&question["description"]).contains(line),
        "the question is {}",
        show(&question)
    );
    Ok(())
}

fn register_account(steps: &mut Steps) {
    steps.step("Antigravity is signed out", |world, _, _| {
        runtime(world, json!({"installedVersion": "1.2.0"}));
        list_antigravity(world, antigravity(true, true, "unauthenticated"))
    });
    steps.step(
        "the user presses sign in twice before the first start has answered",
        |world, _, _| {
            fake(world).hold_starts = true;
            show_card(world, ANTIGRAVITY)?;
            let brick = page(world)?;
            let Some(button) = on_card(world, &brick, ANTIGRAVITY, "signIn")? else {
                fail!("the card has no signIn");
            };
            reveal(world, &brick, button)?;
            let (x, y) = brick.at(world, button, 0.5, 0.5)?;
            world.click_at(x, y)?;
            world.click_at(x, y)?;
            world.wait_for("a sign-in to be started", |w| {
                !recorded(w).starts.is_empty()
            })
        },
    );
    steps.step("one sign-in is started", |world, _, _| {
        world.sync()?;
        let starts = fake(world).starts.clone();
        expect!(starts == [ANTIGRAVITY], "started {}", starts.join(", "));
        Ok(())
    });
    steps.step(
        "the account is (signed out|unknown|signed in, with the runtime unable to name the account|signed in earlier but its credentials expired)",
        |world, c, _| {
            let (status, phase) = match c[0].as_str() {
                "signed out" => ("unauthenticated", "idle"),
                "unknown" => ("unknown", "idle"),
                "signed in earlier but its credentials expired" => ("unauthenticated", "succeeded"),
                _ => ("unknown", "succeeded"),
            };
            runtime(world, json!({"installedVersion": "1.2.0"}));
            list_antigravity(world, antigravity(true, true, status))?;
            send_auth(&mut world.mc, ANTIGRAVITY, json!({"phase": phase}));
            world.sync()
        },
    );
    steps.step(
        "the instance offers (sign in only|change account and sign out|sign in again)",
        |world, c, _| {
            let changes = c[0] == "change account and sign out";
            let label = said(world, ANTIGRAVITY, "signIn")?;
            let (sign_in, sign_out) = (
                offers(world, ANTIGRAVITY, "signIn")?,
                offers(world, ANTIGRAVITY, "signOut")?,
            );
            let want = if changes { "Change account" } else { "Sign in" };
            expect!(
                sign_in && label == want && sign_out == changes,
                "it offers \"{label}\" ({sign_in}) and signing out ({sign_out})"
            );
            Ok(())
        },
    );
    steps.step(
        "the runtime and the sign-in report the same problem",
        |world, _, _| {
            runtime(world, json!({}));
            list_antigravity(world, antigravity(true, true, "unauthenticated"))?;
            send_install(
                &mut world.mc,
                json!({"phase": "failed", "message": PROBLEM}),
            );
            send_auth(
                &mut world.mc,
                ANTIGRAVITY,
                json!({"phase": "failed", "message": PROBLEM}),
            );
            world.sync()
        },
    );
    steps.step("the problem is shown once", |world, _, _| {
        let brick = page(world)?;
        let mut shown = Vec::new();
        for section in ["runtime", "account"] {
            let Some(item) = on_card(world, &brick, ANTIGRAVITY, section)? else {
                fail!("the card has no {section}");
            };
            if brick.shows_under(world, item, PROBLEM)? {
                shown.push(section);
            }
        }
        expect!(shown.len() == 1, "it is shown in [{}]", shown.join(", "));
        Ok(())
    });
}

fn register_sign_in(steps: &mut Steps) {
    // A pasted return address.
    steps.step(
        "the user pasted a return address for a sign-in that was since replaced",
        |world, _, _| {
            show_gemini(world, "", "unauthenticated")?;
            waits_on(world, "flow-1", browser(true))?;
            type_in(world, GEMINI, "callbackUrl", RETURNED)?;
            waits_on(world, "flow-2", browser(true))
        },
    );
    steps.step("the user submits it", |world, _, _| {
        let followed = world.mc.subscribers("providerAuth");
        world.part::<Account>().followed = followed;
        click_on(world, GEMINI, "callbackContinue")?;
        world.sync()
    });
    steps.step("nothing is sent to the environment", |world, _, _| {
        let sent = fake(world).completes.len();
        expect!(sent == 0, "the sign-in was finished {sent} times");
        Ok(())
    });
    steps.step("the sign-in state is read again", |world, _, _| {
        let before = world.part::<Account>().followed.clone();
        world.wait_for("the sign-in state to be asked for again", |w| {
            let now = w.mc.subscribers("providerAuth");
            !now.is_empty() && now.iter().all(|id| !before.contains(id))
        })?;
        told(
            world,
            "That address belongs to an earlier sign-in. Finish the current one.",
        )
    });
    steps.step("the user submitted a return address", |world, _, _| {
        show_gemini(world, "", "unauthenticated")?;
        waits_on(world, "flow-1", browser(true))?;
        type_in(world, GEMINI, "callbackUrl", RETURNED)?;
        click_on(world, GEMINI, "callbackContinue")?;
        world.wait_for("the address to be sent", |w| {
            recorded(w).completes.len() == 1
        })
    });
    steps.step(
        "the environment has not yet verified the sign-in",
        |world, _, _| {
            // Its answer to the address says nothing of the account.
            world.sync()?;
            expect!(
                !card_shows(world, "Signed in.")?,
                "the card says \"Signed in.\" on the answer alone"
            );
            send_auth(
                &mut world.mc,
                GEMINI,
                json!({"phase": "verifying", "flowId": "flow-1"}),
            );
            world.sync()?;
            world.pump()
        },
    );
    steps.step(&format!("the card does not say {Q}"), |world, c, _| {
        expect!(!card_shows(world, &c[0])?, "the card says \"{}\"", c[0]);
        Ok(())
    });
    steps.step("the environment confirms the sign-in", |world, _, _| {
        send_auth(&mut world.mc, GEMINI, json!({"phase": "succeeded"}));
        offer(world, gemini("authenticated"));
        world.sync()?;
        world.pump()
    });
    steps.step("the card says the user is signed in", |world, _, _| {
        expect!(
            card_shows(world, "Signed in.")?,
            "the account says \"{}\"",
            said(world, GEMINI, "accountStatus")?
        );
        Ok(())
    });

    // Signing out.
    steps.step(
        &format!("{Q} is signed in from HAL-C2 on {Q}"),
        |world, c, _| show_gemini(world, &c[1], "authenticated"),
    );
    steps.step(&format!("the user signs out of {Q}"), |world, _, _| {
        click_on(world, GEMINI, "signOut")
    });
    steps.step(
        &format!("the user is asked to confirm signing out of {Q} on {Q}"),
        |world, c, _| {
            asked(
                world,
                "Sign out?",
                &format!("Sign out of {} on {}?", c[0], c[1]),
            )
        },
    );
    steps.step(
        "the question says threads sharing the sign-in are stopped and thread history is kept",
        |world, _, _| {
            asked(
                world,
                "Sign out?",
                "This stops running threads that share this sign-in. Thread history is kept.",
            )?;
            expect!(
                fake(world).logouts.is_empty(),
                "Gemini was signed out before the answer"
            );
            answer(world, false)
        },
    );

    // The sign-in page.
    steps.step(
        &format!("the user signs in to {Q} and the agent asks for a device code"),
        |world, _, _| {
            show_card(world, GEMINI)?;
            click_on(world, GEMINI, "signIn")?;
            world.wait_for("the sign-in to be started", |w| {
                recorded(w).starts == [GEMINI]
            })?;
            waits_on(
                world,
                "flow-1",
                json!({"id": "device-1", "type": "deviceCode", "url": SIGN_IN_URL, "userCode": CODE}),
            )
        },
    );
    steps.step(
        "the code is shown with the instruction to enter it in the browser",
        |world, _, _| {
            let line = said(world, GEMINI, "userCode")?;
            expect!(
                line == format!("Enter code {CODE} in your browser."),
                "the card says \"{line}\""
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is waiting for the user to finish signing in in the browser"),
        |world, _, _| {
            show_gemini(world, "", "unauthenticated")?;
            waits_on(world, "flow-1", browser(false))
        },
    );
    steps.step("the user copies the sign-in link", |world, _, _| {
        world.set_clipboard("");
        click_on(world, GEMINI, "copySignInLink")?;
        world.sync()
    });
    steps.step(
        "the user is told the link could not be copied",
        |world, _, _| {
            // The clipboard has just stopped taking what it is given.
            click_on(world, GEMINI, "copySignInLink")?;
            told(world, "Could not copy the sign-in link.")
        },
    );
    steps.step(
        "the user opens the sign-in page and the computer cannot open it",
        |world, _, _| {
            world.set_browser_fails(true);
            click_on(world, GEMINI, "openSignIn")
        },
    );
    steps.step(
        "the user is told to copy the link and open it in a browser",
        |world, _, _| {
            told(
                world,
                "Could not open the sign-in page. Copy the sign-in link and open it in a browser.",
            )?;
            expect!(
                offers(world, GEMINI, "copySignInLink")?,
                "the card does not offer copying the link"
            );
            Ok(())
        },
    );

    // What sign-in is possible.
    steps.step(
        "the agent has not yet advertised its sign-in methods",
        |world, _, _| {
            fake(world).auth.insert(
                GEMINI.into(),
                json!({"instanceId": GEMINI, "phase": "idle"}),
            );
            show_gemini(world, "", "unknown")
        },
    );
    steps.step(
        "the agent advertises no sign-in the app can run",
        |world, _, _| {
            fake(world).auth.insert(
                GEMINI.into(),
                json!({"instanceId": GEMINI, "phase": "idle", "methods": []}),
            );
            show_gemini(world, "", "unauthenticated")
        },
    );
    steps.step(
        "the agent can sign in and the user is signed out",
        |world, _, _| show_gemini(world, "Laptop", "unauthenticated"),
    );
    steps.step("the user opens the instance", |world, _, _| {
        show_card(world, GEMINI)
    });
    steps.step(&format!("the account row says {Q}"), |world, c, _| {
        let line = said(world, GEMINI, "accountStatus")?;
        expect!(line == c[0], "the account row says \"{line}\"");
        Ok(())
    });

    // A method the agent withdraws.
    steps.step(
        &format!("the user chose the sign-in method {Q}"),
        |world, c, _| {
            let methods: Vec<Value> = ["Google", c[0].as_str(), "Device code"]
                .into_iter()
                .map(sign_in_method)
                .collect();
            show_gemini(world, "", "unauthenticated")?;
            send_auth(&mut world.mc, GEMINI, json!({"methods": methods}));
            world.sync()?;
            world.pump()?;
            // Below the provider's default and Google.
            choose_method(world, 2)?;
            let chosen = {
                let brick = page(world)?;
                let Some(choice) = on_card(world, &brick, GEMINI, "signInMethod")? else {
                    fail!("the card offers no choice of method");
                };
                brick.text_of(world, choice, "displayText")
            };
            expect!(chosen == c[0], "the method chosen is \"{chosen}\"");
            Ok(())
        },
    );
    steps.step(&format!("the agent stopped offering {Q}"), |world, _, _| {
        let methods: Vec<Value> = ["Google", "Device code"]
            .into_iter()
            .map(sign_in_method)
            .collect();
        send_auth(&mut world.mc, GEMINI, json!({"methods": methods}));
        world.sync()?;
        world.pump()
    });
    steps.step("the user signs in", |world, _, _| {
        click_on(world, GEMINI, "signIn")
    });
    steps.step(
        "the sign-in starts with the provider's default method",
        |world, _, _| {
            world.wait_for("the sign-in to be started", |w| {
                !recorded(w).starts.is_empty()
            })?;
            let methods = fake(world).methods.clone();
            expect!(
                methods == [""],
                "the sign-in started with [{}]",
                methods.join(", ")
            );
            Ok(())
        },
    );

    // The login terminal.
    steps.step(
        "the agent's login terminal waits for input",
        |world, _, _| login_terminal(world),
    );
    steps.step(
        "the user pastes 10,000 characters into the sign-in terminal",
        |world, _, _| paste_long(world),
    );
    steps.step(
        "the environment receives them in order, 4,096 characters at a time",
        |world, _, _| {
            let pasted = world.part::<Account>().pasted.clone();
            world.wait_for_with(
                |w| received(w).concat().len() >= pasted.len(),
                |w| format!("the whole paste; {} pieces came", received(w).len()),
            )?;
            let pieces = received(world);
            let sizes: Vec<usize> = pieces.iter().map(String::len).collect();
            expect!(
                pieces.concat() == pasted && sizes == [PIECE, PIECE, pasted.len() - 2 * PIECE],
                "the pieces hold {sizes:?}, in order: {}",
                pieces.concat() == pasted
            );
            Ok(())
        },
    );
    steps.step(
        "the user pasted a long answer into the sign-in terminal",
        |world, _, _| {
            login_terminal(world)?;
            world.wait_for("the terminal to say its size", |w| {
                !recorded(w).responses.is_empty()
            })?;
            fake(world).hold_responses = true;
            paste_long(world)?;
            world.wait_for("the first piece to be sent", |w| {
                recorded(w).held_responses.len() == 1
            })
        },
    );
    steps.step("the environment rejects one piece", |world, _, _| {
        fake(world).hold_responses = false;
        let first = fake(world).held_responses.remove(0);
        let data = text(&first.payload["response"]["data"]);
        expect!(data.len() == PIECE, "it was sent \"{data}\" first");
        world
            .mc
            .refuse(&first, "No sign-in is waiting for that input.");
        world.sync()
    });
    steps.step(
        "the pieces that had not been sent are discarded",
        |world, _, _| {
            let sent = received(world).len();
            expect!(sent == 0, "{sent} more pieces were sent");
            Ok(())
        },
    );
    steps.step(
        "the user is told the input could not be sent",
        |world, _, _| {
            told(
                world,
                "Some of your input was not sent. The provider sign-in terminal is no longer available.",
            )
        },
    );
}
