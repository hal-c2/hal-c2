//! CLIProxyAPI's page (features/plugins/cliproxyapi.feature): its real
//! package from plugins/cliproxyapi, drawn by the desktop against a fake of
//! its MC part that answers the page's calls as the MC part does and
//! publishes `status`, `accounts`, `usage`, `keys` and `logs`. The proxy
//! itself is the MC's scenarios'
//! (apps/server-ex/test/steps/plugins/cliproxyapi_steps.exs), so the steps
//! the two share say here what the page shows and asks, and there what the
//! proxy was told.

use std::rc::Rc;

use ljos::prelude::{ObjectId, Value};
use serde_json::{Map, Value as Json, json};

use super::mc_plugin::{
    FakePluginPart, entry_of, fake_plugin_part, manifest, named, package, publish_topic,
    run_fake_plugin, shown_named, switch_to_tab,
};
use super::plugin::{click_item, shell};
use crate::brick::Brick;
use crate::expect;
use crate::fake_mc::{FakeMc, Rpc};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;

const ID: &str = "cliproxyapi";
const SIGN_IN_URL: &str = "https://claude.ai/oauth/authorize?code=true&state=st-1";
/// The address the browser ends on, as the MC's scenarios paste it.
const CALLBACK: &str = "http://localhost:54545/callback?code=abc&state=st-1";
/// Whom a sign-in signs in, as the MC's fake proxy has it.
const SIGNED_IN: &str = "user@example.com";

/// The OAuth providers the MC part offers of its own (plugins/cliproxyapi/mc/oauth.ex).
const OAUTH: [(&str, &str, &str); 8] = [
    ("claude", "Claude", "redirect"),
    ("codex", "Codex", "redirect"),
    ("antigravity", "Antigravity", "redirect"),
    ("devin", "Devin", "redirect"),
    ("kimi", "Kimi", "device"),
    ("kimi-ai", "Kimi AI", "device"),
    ("xai", "xAI", "device"),
    ("meta", "Meta / Muse", "device"),
];

/// The MC part's state: the proxy's, its accounts and the sign-in under way.
struct FakeCliProxyApi {
    mode: String,
    state: String,
    message: String,
    address: String,
    /// Why the proxy gives no usage, when it gives none.
    usage_note: String,
    /// Why the host did not add Codex via CLIProxyAPI, when it did not.
    codex_taken: String,
    email: String,
    sign_in: Json,
    pasted: String,
    /// Accounts beyond the seeded "claude" one, as the MC part lists them.
    accounts: Vec<Json>,
    /// OAuth providers the proxy's own plugins offer.
    plugin_oauth: Vec<Json>,
    /// Whether the provider approved the device sign-in under way.
    approved: bool,
}

impl Default for FakeCliProxyApi {
    fn default() -> Self {
        Self {
            mode: "run".into(),
            state: "running".into(),
            message: String::new(),
            address: "http://127.0.0.1:8317".into(),
            usage_note: String::new(),
            codex_taken: String::new(),
            email: String::new(),
            sign_in: Json::Null,
            pasted: String::new(),
            accounts: Vec::new(),
            plugin_oauth: Vec::new(),
            approved: false,
        }
    }
}

fn state(mc: &mut FakeMc) -> &mut FakeCliProxyApi {
    mc.part::<FakeCliProxyApi>()
}

fn instance(name: &str, label: &str) -> Json {
    json!({"name": name, "instanceId": format!("plugin_cliproxyapi_{name}"),
           "label": label, "state": "added"})
}

fn status(mc: &mut FakeMc) -> Json {
    let fake = state(mc);
    let mut codex = instance("codex", "Codex via CLIProxyAPI");
    if !fake.codex_taken.is_empty() {
        codex["state"] = json!("taken");
        codex["message"] = json!(fake.codex_taken);
    }
    json!({"mode": fake.mode, "state": fake.state, "message": fake.message,
           "pid": 4242, "restarts": 0, "output": [], "version": "8.1.29",
           "pinned": "8.1.29", "latest": null,
           "binary": "/data/cliproxyapi/bin/cli-proxy-api", "source": "download",
           "address": fake.address, "error": null,
           "oauthProviders": oauth_providers(fake),
           "instances": [instance("claude", "Claude via CLIProxyAPI"), codex]})
}

fn oauth_providers(fake: &FakeCliProxyApi) -> Json {
    let own = OAUTH
        .iter()
        .map(|(id, label, flow)| json!({"id": id, "label": label, "flow": flow}));
    Json::Array(own.chain(fake.plugin_oauth.iter().cloned()).collect())
}

/// The OAuth provider `id` the MC part offers: its label and flow.
fn oauth_provider(fake: &FakeCliProxyApi, id: &str) -> Json {
    match oauth_providers(fake) {
        Json::Array(list) => list.into_iter().find(|each| each["id"] == json!(id)),
        _ => None,
    }
    .unwrap_or_else(|| json!({"id": id, "label": id, "flow": "redirect"}))
}

/// The sign-in the MC part starts for `provider`: an address to open and
/// paste back, or a code to enter.
fn sign_in_for(fake: &FakeCliProxyApi, provider: &str) -> Json {
    let offered = oauth_provider(fake, provider);
    if offered["flow"] == json!("device") {
        return json!({"provider": provider, "label": offered["label"], "flow": "device",
                      "url": format!("https://auth.example.com/device/{provider}"),
                      "state": "st-1", "userCode": "ABCD-1234", "expiresIn": 900,
                      "status": "wait", "error": null});
    }
    let url = if provider == "claude" {
        SIGN_IN_URL.to_owned()
    } else {
        format!("https://auth.example.com/oauth/{provider}?state=st-1")
    };
    json!({"provider": provider, "label": offered["label"], "flow": "redirect",
           "url": url, "state": "st-1", "status": "wait", "error": null})
}

/// The sign-in under way finishes: its provider's account is listed.
fn signed_in(fake: &mut FakeCliProxyApi) {
    let provider = text(&fake.sign_in["provider"]);
    let name = format!("{provider}-{SIGNED_IN}.json");
    if !fake.accounts.iter().any(|each| each["name"] == json!(name)) {
        fake.accounts
            .push(json!({"id": name, "name": name, "provider": provider,
                                  "email": SIGNED_IN, "status": "active", "message": "",
                                  "disabled": false, "unavailable": false}));
    }
    fake.sign_in = Json::Null;
    fake.approved = false;
}

/// Changes the account the page named by `name` or `authIndex`, as the
/// proxy's credential calls do.
fn change_account(
    fake: &mut FakeCliProxyApi,
    input: &Json,
    change: impl Fn(&mut Map<String, Json>),
) -> bool {
    let found = fake.accounts.iter_mut().find(|each| {
        (input["name"].is_string() && each["name"] == input["name"])
            || (!input["authIndex"].is_null() && each["authIndex"] == input["authIndex"])
    });
    match found.and_then(Json::as_object_mut) {
        Some(account) => {
            change(account);
            true
        }
        None => false,
    }
}

fn account_name(email: &str) -> String {
    format!("claude-{email}.json")
}

fn accounts(mc: &mut FakeMc) -> Json {
    let fake = state(mc);
    let mut listed = Vec::new();
    if !fake.email.is_empty() {
        let email = fake.email.clone();
        listed.push(
            json!({"id": account_name(&email), "name": account_name(&email),
                           "provider": "claude", "email": email, "status": "active",
                           "message": "", "disabled": false, "unavailable": false}),
        );
    }
    listed.extend(fake.accounts.iter().cloned());
    Json::Array(listed)
}

fn usage(mc: &mut FakeMc) -> Json {
    let email = state(mc).email.clone();
    if email.is_empty() {
        return json!([]);
    }
    json!([{"day": "2026-11-19", "account": email, "model": "claude-sonnet-4",
            "requests": 2, "failed": 1, "inputTokens": 150, "outputTokens": 25,
            "cachedTokens": 0, "reasoningTokens": 0, "totalTokens": 175}])
}

fn keys(mc: &mut FakeMc) -> Json {
    if state(mc).email.is_empty() {
        return json!([]);
    }
    json!([{"provider": "claude", "id": "k1", "name": "", "baseUrl": "",
            "keys": ["sk-a…mnop"]}])
}

fn logs(mc: &mut FakeMc) -> Json {
    if state(mc).email.is_empty() {
        return json!([]);
    }
    json!(["POST /v1/messages 200"])
}

/// What `status`, `refresh` and `retry` answer: everything the page shows.
fn view(mc: &mut FakeMc) -> Json {
    json!({"status": status(mc), "accounts": accounts(mc),
           "signIn": state(mc).sign_in.clone(), "usage": usage(mc),
           "usageNote": state(mc).usage_note.clone(),
           "logs": logs(mc), "keys": keys(mc), "hubs": []})
}

fn publish(mc: &mut FakeMc) -> Outcome {
    let topics: [(&str, Json); 6] = [
        ("status", status(mc)),
        (
            "accounts",
            json!({"accounts": accounts(mc), "signIn": state(mc).sign_in.clone()}),
        ),
        (
            "usage",
            json!({"rows": usage(mc), "days": 7, "note": state(mc).usage_note.clone()}),
        ),
        ("keys", json!({"keys": keys(mc)})),
        ("hubs", json!({"hubs": []})),
        ("logs", json!({"lines": logs(mc)})),
    ];
    let names: Vec<String> = topics.iter().map(|(name, _)| name.to_string()).collect();
    {
        let part = fake_plugin_part(mc, ID)?;
        for (name, value) in topics {
            part.topics.insert(name.into(), value);
        }
    }
    for name in &names {
        publish_topic(mc, ID, name)?;
    }
    Ok(())
}

/// The calls the page makes, answered as the MC part answers them.
fn answer(mc: &mut FakeMc, rpc: &Rpc) -> Outcome {
    let method = text(&rpc.payload["method"]);
    let input = rpc.payload["input"].clone();
    if method == "status" {
        let answer = view(mc);
        mc.reply(rpc, answer);
        return Ok(());
    }
    if method == "refresh" {
        // The MC part asks the proxy after a device sign-in on each refresh.
        let fake = state(mc);
        if fake.approved && fake.sign_in["flow"] == json!("device") {
            signed_in(fake);
        }
        let answer = view(mc);
        mc.reply(rpc, answer);
        return publish(mc);
    }
    if method == "retry" {
        let fake = state(mc);
        fake.state = "running".into();
        fake.message.clear();
        let answer = view(mc);
        mc.reply(rpc, answer);
        return publish(mc);
    }
    if state(mc).state != "running" {
        mc.refuse(rpc, "CLIProxyAPI is not running.");
        return Ok(());
    }
    if method == "signIn" {
        let fake = state(mc);
        let sign_in = sign_in_for(fake, &text(&input["provider"]));
        fake.sign_in = sign_in.clone();
        fake.approved = false;
        mc.reply(rpc, sign_in);
        return publish(mc);
    }
    if method == "finishSignIn" {
        let fake = state(mc);
        if fake.sign_in["status"] != json!("wait") {
            mc.refuse(rpc, "No sign-in is waiting.");
            return Ok(());
        }
        signed_in(fake);
        mc.reply(rpc, json!({"signIn": null}));
        return publish(mc);
    }
    if let Some(change) = credential_change(&method) {
        if !change_account(state(mc), &input, change) {
            mc.refuse(rpc, "No such credential.");
            return Ok(());
        }
        let listed = accounts(mc);
        mc.reply(rpc, json!({"accounts": listed}));
        return publish(mc);
    }
    mc.refuse(rpc, &format!("Unknown method {method}."));
    Ok(())
}

/// What the proxy's credential calls change, as the MC's fake proxy has it.
fn credential_change(method: &str) -> Option<fn(&mut Map<String, Json>)> {
    match method {
        "verifyAccount" => Some(|account| {
            account.insert("inferenceVerified".into(), json!(true));
            account.insert("statusMessage".into(), json!("Inference verified"));
            account.insert("message".into(), json!("Inference verified"));
        }),
        "refreshAccount" => Some(|account| {
            account.insert("requiresSignIn".into(), json!(false));
            account.insert("status".into(), json!("active"));
        }),
        "resetCooldown" => Some(|account| {
            account.insert("unavailable".into(), json!(false));
            account.insert("nextRetryAfter".into(), json!(0));
        }),
        _ => None,
    }
}

/// The account `email` of the fake's own list.
fn account_named(mc: &mut FakeMc, email: &str) -> Outcome<Json> {
    let found = state(mc)
        .accounts
        .iter()
        .find(|each| each["email"] == json!(email))
        .cloned();
    expect!(found.is_some(), "no account {email} on the fake proxy");
    Ok(found.unwrap_or_default())
}

/// The calls of `method` the page made, with their input.
fn asked(mc: &FakeMc, method: &str) -> Vec<Json> {
    mc.calls
        .iter()
        .filter(|rpc| rpc.method == "plugins.call" && text(&rpc.payload["method"]) == method)
        .map(|rpc| rpc.payload["input"].clone())
        .collect()
}

/// The first `method` call the page made, once it has reached the MC.
fn wait_asked(world: &mut World, method: &str) -> Outcome<Json> {
    world.wait_for_with(
        |w| !asked(&w.mc, method).is_empty(),
        |_| format!("the page to call {method}"),
    )?;
    Ok(asked(&world.mc, method).swap_remove(0))
}

fn text_of(w: &World, brick: Brick, object_name: &str) -> String {
    named(w, brick, object_name)
        .map(|found| brick.text_of(w, found, "text"))
        .unwrap_or_default()
}

/// Waits until `object_name`'s text holds `part`.
fn wait_says(world: &mut World, object_name: &str, part: &str) -> Outcome {
    let brick = shell(world)?;
    shown_named(world, object_name)?;
    world.wait_for_with(
        |w| text_of(w, brick, object_name).contains(part),
        |w| {
            format!(
                "{object_name} to say {part}, not {}",
                text_of(w, brick, object_name)
            )
        },
    )
}

/// Waits until the shown `object_name`, or a visible item under it, draws
/// `wanted`.
fn wait_draws(world: &mut World, object_name: &str, wanted: &str) -> Outcome {
    let brick = shell(world)?;
    shown_named(world, object_name)?;
    world.wait_for_with(
        |w| {
            named(w, brick, object_name)
                .is_some_and(|found| brick.shows_under(w, found, wanted).unwrap_or(false))
        },
        |_| format!("{object_name} to draw {wanted}"),
    )
}

fn click(world: &mut World, object_name: &str) -> Outcome {
    let brick = shell(world)?;
    let target: ObjectId = shown_named(world, object_name)?;
    world.wait_for_with(
        |w| brick.flag(w, target, "enabled"),
        |_| format!("{object_name} to be enabled"),
    )?;
    click_item(world, target)
}

fn open_page(world: &mut World) -> Outcome {
    let package = package(ID);
    let read = manifest(&package)?;
    let mut settings = Map::new();
    for each in read["settings"].as_array().into_iter().flatten() {
        settings.insert(text(&each["key"]), each["default"].clone());
    }
    let part = FakePluginPart {
        package,
        call: Some(Rc::new(answer)),
        ..FakePluginPart::default()
    };
    run_fake_plugin(world, entry_of(ID, &read, &Json::Object(settings)), part)?;
    publish(&mut world.mc)?;
    switch_to_tab(world, "CLIProxyAPI")?;
    shown_named(world, "cliproxyapiPage").map(|_| ())
}

pub fn register(steps: &mut Steps) {
    // The MC scenarios' fake proxy; here the MC part is faked whole.
    steps.step("a fake CLIProxyAPI", |_, _, _| Ok(()));

    steps.step(
        &format!("the CLIProxyAPI page with the proxy running(?: and the \"claude\" account {Q})?"),
        |world, c, _| {
            state(&mut world.mc).email = c[0].clone();
            open_page(world)
        },
    );
    steps.step(
        &format!("the CLIProxyAPI page with the proxy refusing the management key saying {Q}"),
        |world, c, _| {
            let fake = state(&mut world.mc);
            fake.state = "blocked".into();
            fake.message = c[0].clone();
            open_page(world)
        },
    );
    steps.step(
        &format!("the CLIProxyAPI page connected to the proxy at {Q}"),
        |world, c, _| {
            let fake = state(&mut world.mc);
            fake.mode = "connect".into();
            fake.state = "connected".into();
            fake.address = c[0].clone();
            open_page(world)
        },
    );
    steps.step(
        &format!("the CLIProxyAPI page with the proxy giving no usage, saying {Q}"),
        |world, c, _| {
            state(&mut world.mc).usage_note = c[0].clone();
            open_page(world)
        },
    );
    steps.step(
        &format!("the CLIProxyAPI page with \"Codex via CLIProxyAPI\" not added, saying {Q}"),
        |world, c, _| {
            state(&mut world.mc).codex_taken = c[0].clone();
            open_page(world)
        },
    );

    steps.step(
        &format!("the page says it is connected to the proxy at {Q}"),
        |world, c, _| {
            wait_says(
                world,
                "cliproxyapiState",
                &format!("Connected to CLIProxyAPI at {}", c[0]),
            )
        },
    );
    steps.step(
        &format!("the page says the proxy gives no usage, saying {Q}"),
        |world, c, _| {
            wait_says(
                world,
                "cliproxyapiUsageNote",
                &format!("The proxy gives no usage: {}", c[0]),
            )
        },
    );
    steps.step(
        &format!("the page shows {Q} as not added, saying {Q}"),
        |world, c, _| {
            let name = if c[0].starts_with("Claude") {
                "claude"
            } else {
                "codex"
            };
            let object_name = format!("cliproxyapiInstanceText:{name}");
            wait_says(world, &object_name, &format!("{} · not added: ", c[0]))?;
            wait_says(world, &object_name, &c[1])
        },
    );

    steps.step(
        "the page shows the proxy running CLIProxyAPI 8.1.29",
        |world, _, _| {
            wait_says(
                world,
                "cliproxyapiState",
                "Running CLIProxyAPI 8.1.29 at http://127.0.0.1:8317",
            )
        },
    );
    steps.step(&format!("the page lists the account {Q}"), |world, c, _| {
        wait_draws(
            world,
            &format!("cliproxyapiAccount:{}", account_name(&c[0])),
            &format!("Claude · {}", c[0]),
        )
    });
    steps.step(&format!("the page shows usage for {Q}"), |world, c, _| {
        wait_says(
            world,
            &format!("cliproxyapiUsage:{}", c[0]),
            &format!(
                "2026-11-19 · {} · claude-sonnet-4 · 2 request(s) · 175 tokens · 1 failed",
                c[0]
            ),
        )
    });
    steps.step(&format!("the page shows the {Q} key {Q}"), |world, c, _| {
        expect!(c[0] == "claude", "only a claude key is faked");
        wait_draws(
            world,
            "cliproxyapiKey:claude:0",
            &format!("Claude · {}", c[1]),
        )
    });
    steps.step(
        &format!("the page shows the log line {Q}"),
        |world, c, _| wait_says(world, "cliproxyapiLog", &c[0]),
    );

    steps.step("the user signs in to Claude on the page", |world, _, _| {
        click(world, "cliproxyapiSignIn:claude")?;
        let asking = wait_asked(world, "signIn")?;
        expect!(
            asking == json!({"provider": "claude"}),
            "the MC was asked {}",
            show(&asking)
        );
        Ok(())
    });
    steps.step(
        "the page shows the sign-in address and asks for the address the browser ended on",
        |world, _, _| {
            wait_says(world, "cliproxyapiSignInUrl", SIGN_IN_URL)?;
            wait_says(
                world,
                "cliproxyapiSignInHelp",
                "copy that page's whole address and paste it below",
            )?;
            shown_named(world, "cliproxyapiSignInAddress").map(|_| ())
        },
    );
    steps.step(
        &format!("the user pastes {Q} on the page"),
        |world, c, _| {
            state(&mut world.mc).pasted = c[0].clone();
            let brick = shell(world)?;
            let address = shown_named(world, "cliproxyapiSignInAddress")?;
            brick.write(world, address, "text", Value::from(c[0].as_str()))?;
            click(world, "cliproxyapiFinishSignIn")
        },
    );
    steps.step(
        "the page asked the MC to finish the sign-in with that address",
        |world, _, _| {
            let finishing = wait_asked(world, "finishSignIn")?;
            let pasted = state(&mut world.mc).pasted.clone();
            expect!(
                finishing == json!({"address": pasted}),
                "the MC was asked {}",
                show(&finishing)
            );
            Ok(())
        },
    );

    steps.step(
        &format!("the page says the proxy refused the management key {Q}"),
        |world, c, _| {
            wait_says(
                world,
                "cliproxyapiState",
                "CLIProxyAPI refused the management key",
            )?;
            wait_says(world, "cliproxyapiMessage", &c[0])
        },
    );
    steps.step("the user retries on the page", |world, _, _| {
        click(world, "cliproxyapiRetry")
    });
    steps.step("the page asked the MC to retry", |world, _, _| {
        wait_asked(world, "retry")?;
        wait_says(world, "cliproxyapiState", "Running CLIProxyAPI 8.1.29")
    });

    register_sign_in(steps);
    register_account_health(steps);
}

/// The last `method` call the page made, once `count` of them have reached the MC.
fn wait_asked_nth(world: &mut World, method: &str, count: usize) -> Outcome<Json> {
    world.wait_for_with(
        |w| asked(&w.mc, method).len() >= count,
        |w| {
            format!(
                "the page to call {method} {count} time(s), not {}",
                asked(&w.mc, method).len()
            )
        },
    )?;
    Ok(asked(&world.mc, method).pop().unwrap_or_default())
}

/// Waits until no visible item is named `object_name`.
fn wait_gone(world: &mut World, object_name: &str) -> Outcome {
    let brick = shell(world)?;
    world.wait_for_with(
        |w| matches!(brick.find_visible(w, object_name), Ok(None)),
        |_| format!("{object_name} to be hidden"),
    )
}

fn label_of(world: &mut World, provider: &str) -> String {
    text(&oauth_provider(state(&mut world.mc), provider)["label"])
}

/// Sign-in from the page, by an address pasted back or a device code, to
/// every OAuth provider the MC part offers, and again for one credential.
fn register_sign_in(steps: &mut Steps) {
    steps.step(
        "the CLIProxyAPI plugin runs the fake binary",
        |world, _, _| open_page(world),
    );
    steps.step(
        &format!("the user signs in to {Q} from the page"),
        |world, c, _| {
            let before = asked(&world.mc, "signIn").len();
            click(world, &format!("cliproxyapiSignIn:{}", c[0]))?;
            let asking = wait_asked_nth(world, "signIn", before + 1)?;
            expect!(
                asking == json!({"provider": c[0]}),
                "the MC was asked {}",
                show(&asking)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the page gives the proxy's sign-in address for {Q}"),
        |world, c, _| {
            wait_says(
                world,
                "cliproxyapiSignInUrl",
                &format!("/oauth/{}?state=", c[0]),
            )?;
            let label = label_of(world, &c[0]);
            wait_says(
                world,
                "cliproxyapiSignInHelp",
                &format!("sign in to {label}"),
            )?;
            wait_says(world, "cliproxyapiSignInHelp", "paste it below")?;
            shown_named(world, "cliproxyapiSignInAddress").map(|_| ())
        },
    );
    steps.step(
        "the user pastes the address the browser ended on",
        |world, _, _| {
            state(&mut world.mc).pasted = CALLBACK.into();
            let brick = shell(world)?;
            let address = shown_named(world, "cliproxyapiSignInAddress")?;
            brick.write(world, address, "text", Value::from(CALLBACK))?;
            click(world, "cliproxyapiFinishSignIn")?;
            let finishing = wait_asked(world, "finishSignIn")?;
            expect!(
                finishing == json!({"address": CALLBACK}),
                "the MC was asked {}",
                show(&finishing)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the page lists the {Q} account {Q}"),
        |world, c, _| {
            let label = label_of(world, &c[0]);
            wait_draws(
                world,
                &format!("cliproxyapiAccount:{}-{}.json", c[0], c[1]),
                &format!("{label} · {}", c[1]),
            )
        },
    );
    steps.step("no sign-in is waiting", |world, _, _| {
        wait_gone(world, "cliproxyapiSignInPanel")
    });
    steps.step(
        &format!("the page gives a device sign-in for {Q} with the code {Q}"),
        |world, c, _| {
            wait_says(world, "cliproxyapiDeviceCode", &c[1])?;
            let label = label_of(world, &c[0]);
            wait_says(
                world,
                "cliproxyapiSignInHelp",
                &format!("enter the code to sign in to {label}"),
            )?;
            shown_named(world, "cliproxyapiCopyDeviceCode")?;
            wait_gone(world, "cliproxyapiSignInAddress")
        },
    );
    steps.step("the provider approves the device sign-in", |world, _, _| {
        state(&mut world.mc).approved = true;
        Ok(())
    });
    steps.step("the page refreshes", |world, _, _| {
        let before = asked(&world.mc, "refresh").len();
        click(world, "cliproxyapiRefresh")?;
        wait_asked_nth(world, "refresh", before + 1).map(|_| ())
    });
    steps.step(
        &format!("the fake CLIProxyAPI offers a {Q} OAuth provider {Q} named {Q}"),
        |world, c, _| {
            state(&mut world.mc)
                .plugin_oauth
                .push(json!({"id": c[1], "label": c[2], "flow": c[0]}));
            Ok(())
        },
    );
    steps.step(
        &format!("the page offers the OAuth provider {Q} named {Q} with a {Q} flow"),
        |world, c, _| {
            let wanted = if c[2] == "device" {
                format!("Sign in to {} with a code", c[1])
            } else {
                format!("Sign in to {}", c[1])
            };
            let object_name = format!("cliproxyapiSignIn:{}", c[0]);
            let brick = shell(world)?;
            shown_named(world, &object_name)?;
            world.wait_for_with(
                |w| text_of(w, brick, &object_name) == wanted,
                |w| {
                    format!(
                        "{object_name} to say {wanted}, not {}",
                        text_of(w, brick, &object_name)
                    )
                },
            )
        },
    );
    // The page signs a credential in again from its account; the MC's
    // scenario names it without listing it first, so it is listed here.
    steps.step(
        &format!("the user signs in to {Q} for credential {Q} at auth index (\\d+)"),
        |world, c, _| {
            let index: i64 = c[2].parse().unwrap_or(-1);
            let stem = c[1].trim_end_matches(".json").to_owned();
            state(&mut world.mc).accounts.push(json!({
                "id": c[1], "name": c[1], "provider": c[0],
                "email": format!("{stem}@example.com"), "status": "error",
                "message": "", "disabled": false, "unavailable": false,
                "authIndex": index, "requiresSignIn": true}));
            publish(&mut world.mc)?;
            click(world, &format!("cliproxyapiSignInAgain:{}", c[1]))
        },
    );
    steps.step(
        &format!("the proxy was asked to start sign-in for credential {Q} at auth index (\\d+)"),
        |world, c, _| {
            let index: i64 = c[1].parse().unwrap_or(-1);
            let asking = wait_asked(world, "signIn")?;
            expect!(
                asking["name"] == json!(c[0])
                    && asking["authIndex"] == json!(index)
                    && asking["provider"].is_string(),
                "the MC was asked {}",
                show(&asking)
            );
            Ok(())
        },
    );
}

/// An account's health, and its verify, refresh and cooldown reset.
fn register_account_health(steps: &mut Steps) {
    steps.step(
        &format!("the proxy has an unhealthy {Q} account {Q} at auth index (\\d+)"),
        |world, c, _| {
            let index: i64 = c[2].parse().unwrap_or(-1);
            let name = format!("{}-{}.json", c[0], c[1]);
            // As the MC part lists it: the quota's secret is not let through.
            state(&mut world.mc).accounts.push(json!({
                "id": name, "name": name, "provider": c[0], "email": c[1],
                "label": "Work account", "account": "team", "status": "error",
                "message": "Cooling down", "statusMessage": "Cooling down",
                "disabled": false, "unavailable": true, "authIndex": index,
                "priority": 3, "weight": 2, "note": "Secondary pool",
                "success": 9, "failed": 3, "recentRequests": 12,
                "nextRetryAfter": 60, "requiresSignIn": true,
                "inferenceVerified": false,
                "quota": {"label": "Team quota", "used": 12}}));
            publish(&mut world.mc)?;
            shown_named(world, &format!("cliproxyapiAccount:{name}")).map(|_| ())
        },
    );
    for (step, button, method) in [
        (
            "the user verifies the account {Q}",
            "cliproxyapiVerify",
            "verifyAccount",
        ),
        (
            "the user refreshes the account {Q}",
            "cliproxyapiRefreshAccount",
            "refreshAccount",
        ),
        (
            "the user resets the cooldown for the account {Q}",
            "cliproxyapiResetCooldown",
            "resetCooldown",
        ),
    ] {
        steps.step(&step.replace("{Q}", Q), move |world, c, _| {
            let account = account_named(&mut world.mc, &c[0])?;
            let name = text(&account["name"]);
            let before = asked(&world.mc, method).len();
            click(world, &format!("{button}:{name}"))?;
            let asking = wait_asked_nth(world, method, before + 1)?;
            // The proxy takes the credential by its auth index first.
            expect!(
                asking["authIndex"] == account["authIndex"],
                "the MC was asked {}",
                show(&asking)
            );
            Ok(())
        });
    }
    steps.step(&format!("the account {Q} is verified"), |world, c, _| {
        let name = text(&account_named(&mut world.mc, &c[0])?["name"]);
        wait_says(
            world,
            &format!("cliproxyapiAccountLine:{name}"),
            "Inference verified",
        )?;
        shown_named(world, &format!("cliproxyapiVerified:{name}")).map(|_| ())
    });
    steps.step(
        &format!("the account {Q} is healthy again"),
        |world, c, _| {
            let name = text(&account_named(&mut world.mc, &c[0])?["name"]);
            wait_gone(world, &format!("cliproxyapiResetCooldown:{name}"))?;
            wait_gone(world, &format!("cliproxyapiNeedsSignIn:{name}"))?;
            let object_name = format!("cliproxyapiAccountLine:{name}");
            let brick = shell(world)?;
            world.wait_for_with(
                |w| {
                    let line = text_of(w, brick, &object_name);
                    line.contains("· active ·") && !line.contains("resting")
                },
                |w| {
                    format!(
                        "{object_name} to say active, not {}",
                        text_of(w, brick, &object_name)
                    )
                },
            )
        },
    );
    steps.step(
        "the page shows rich account health without credentials",
        |world, _, _| {
            let name = format!("claude-{SIGNED_IN}.json");
            wait_says(
                world,
                &format!("cliproxyapiAccountLine:{name}"),
                "Work account · team",
            )?;
            wait_says(
                world,
                &format!("cliproxyapiAccountLine:{name}"),
                "Secondary pool",
            )?;
            for badge in [
                "P3",
                "W2",
                "9 ok / 3 err",
                "12 recent",
                "Team quota · 12 used",
            ] {
                wait_draws(world, &format!("cliproxyapiAccountHealth:{name}"), badge)?;
            }
            let brick = shell(world)?;
            let page = shown_named(world, "cliproxyapiPage")?;
            expect!(
                !brick
                    .shows_under(world, page, "quota-secret")
                    .unwrap_or(true),
                "the page shows the quota's secret"
            );
            Ok(())
        },
    );
}
