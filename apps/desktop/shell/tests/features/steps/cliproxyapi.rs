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
    run_fake_plugin, save_plugin_setting, shown_named, switch_to_tab,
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

/// The upstream key families the MC part takes, with its labels (cliproxyapi.ex).
const KEY_FAMILIES: [(&str, &str); 8] = [
    ("claude", "Claude"),
    ("codex", "Codex"),
    ("gemini", "Gemini"),
    ("vertex", "Vertex"),
    ("xai", "xAI"),
    ("meta", "Meta / Muse"),
    ("interactions", "Interactions"),
    ("openai-compatibility", "OpenAI-compatible"),
];

/// The local providers the plugin adds standalone or takes over, with the
/// names of their instances (plugins/cliproxyapi/mc/instances.ex).
const LOCAL: [(&str, &str); 7] = [
    ("claude", "Claude"),
    ("codex", "Codex"),
    ("gemini", "Gemini"),
    ("opencode", "OpenCode"),
    ("pi", "Pi"),
    ("kimi", "Kimi"),
    ("qwen", "Qwen"),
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
    /// Upstream keys added from the page, masked as the MC part lists them.
    keys: Vec<Json>,
    /// Standalone providers added beyond Claude and Codex.
    extras: Vec<String>,
    /// The local providers installed on the machine: (name, instance).
    local: Vec<(String, String)>,
    takeover: bool,
    /// The providers takeover routes, when the user chose some.
    takeover_providers: Option<Vec<String>>,
    /// Requests the proxy handed out, as the MC part lists them sanitized.
    requests: Vec<Json>,
    in_flight: u64,
    routing: String,
    /// The release the proxy runs, as the MC part downloaded it.
    version: String,
    /// The newest release out, which the page offers while it is newer.
    released: Option<String>,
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
            keys: Vec::new(),
            extras: Vec::new(),
            local: Vec::new(),
            takeover: false,
            takeover_providers: None,
            requests: Vec::new(),
            in_flight: 0,
            routing: "round-robin".into(),
            version: TESTED.into(),
            released: None,
        }
    }
}

/// The release the plugin was tested with (`plugins/cliproxyapi/mc/release.ex`).
const TESTED: &str = "8.1.35";

/// Whether release `a` is newer than `b`, both plain `x.y.z`.
fn newer(a: &str, b: &str) -> bool {
    let parts = |v: &str| -> Vec<u64> { v.split('.').map(|n| n.parse().unwrap_or(0)).collect() };
    parts(a) > parts(b)
}

fn state(mc: &mut FakeMc) -> &mut FakeCliProxyApi {
    mc.part::<FakeCliProxyApi>()
}

fn instance(name: &str, label: &str) -> Json {
    json!({"name": name, "instanceId": format!("plugin_cliproxyapi_{name}"),
           "label": label, "state": "added"})
}

fn local_label(name: &str) -> String {
    let named = LOCAL
        .iter()
        .find(|(id, _)| *id == name)
        .map_or(name, |(_, label)| label);
    format!("{named} via CLIProxyAPI")
}

fn takeover_selection(fake: &FakeCliProxyApi) -> Vec<String> {
    fake.takeover_providers
        .clone()
        .unwrap_or_else(|| LOCAL.iter().map(|(name, _)| name.to_string()).collect())
}

/// The page's provider rows, as the MC part's `instance_rows` gives them:
/// standalone instances, and under takeover a route for each chosen provider
/// in place of its standalone one.
fn instance_rows(fake: &FakeCliProxyApi) -> Vec<Json> {
    let mut names = vec!["claude".to_owned(), "codex".to_owned()];
    for extra in &fake.extras {
        if !names.contains(extra) {
            names.push(extra.clone());
        }
    }
    let standalone = names.iter().map(|name| {
        let mut row = instance(name, &local_label(name));
        if name == "codex" && !fake.codex_taken.is_empty() {
            row["state"] = json!("taken");
            row["message"] = json!(fake.codex_taken);
        }
        row
    });
    if !fake.takeover {
        return standalone.collect();
    }
    let selected = takeover_selection(fake);
    let routes =
        selected.iter().map(
            |name| match fake.local.iter().find(|(local, _)| local == name) {
                Some((_, id)) => json!({"name": name, "instanceId": id, "localInstanceId": id,
                                    "label": local_label(name).replace(" via CLIProxyAPI", ""),
                                    "state": "routed", "status": "routed", "message": null}),
                None => json!({"name": name, "instanceId": name, "localInstanceId": name,
                           "label": local_label(name), "state": "not_installed",
                           "status": "not_installed", "message": null}),
            },
        );
    standalone
        .filter(|row| !selected.contains(&text(&row["name"])))
        .chain(routes)
        .collect()
}

fn status(mc: &mut FakeMc) -> Json {
    let fake = state(mc);
    let families: Vec<Json> = KEY_FAMILIES
        .iter()
        .map(|(id, label)| json!({"id": id, "label": label}))
        .collect();
    let latest = fake
        .released
        .clone()
        .filter(|released| newer(released, &fake.version));
    json!({"mode": fake.mode, "state": fake.state, "message": fake.message,
           "pid": 4242, "restarts": 0, "output": [], "version": fake.version,
           "pinned": TESTED, "latest": latest, "update": null,
           "binary": format!("/data/cliproxyapi/bin/{}/cli-proxy-api", fake.version),
           "source": "download",
           "address": fake.address, "error": null,
           "oauthProviders": oauth_providers(fake),
           "keyProviders": families,
           "takeOverLocalProviders": fake.takeover,
           "takeOverProviders": takeover_selection(fake),
           "routingStrategy": fake.routing,
           "instances": instance_rows(fake)})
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
    let fake = state(mc);
    let mut listed = Vec::new();
    if !fake.email.is_empty() {
        listed.push(
            json!({"provider": "claude", "id": "k1", "name": "", "baseUrl": "",
                           "keys": ["sk-a…mnop"]}),
        );
    }
    listed.extend(fake.keys.iter().cloned());
    Json::Array(listed)
}

/// A key as the MC part shows it: its first and last four characters.
fn mask(key: &str) -> String {
    let chars: Vec<char> = key.chars().collect();
    if chars.len() <= 10 {
        return "…".into();
    }
    let head: String = chars[..4].iter().collect();
    let tail: String = chars[chars.len() - 4..].iter().collect();
    format!("{head}…{tail}")
}

/// `addKey`, as the MC part checks and lists it: the key masked, its group
/// named by an id that says nothing of it.
fn add_key(fake: &mut FakeCliProxyApi, input: &Json) -> Result<(), String> {
    let provider = text(&input["provider"]);
    if !KEY_FAMILIES.iter().any(|(id, _)| *id == provider) {
        return Err(format!("Unknown key provider {provider}."));
    }
    let priority = &input["priority"];
    if !priority.is_null() && !priority.is_i64() {
        return Err("Priority is a whole number.".into());
    }
    let masked = mask(&text(&input["apiKey"]));
    let group = input["groupName"].as_str().filter(|name| !name.is_empty());
    let models: Vec<Json> = input["models"]
        .as_array()
        .into_iter()
        .flatten()
        .cloned()
        .collect();
    let id = format!("key-{}", fake.keys.len() + 1);
    fake.keys.push(
        json!({"provider": provider, "id": id, "name": group, "groupName": group,
                          "baseUrl": input["baseUrl"].as_str().filter(|url| !url.is_empty()),
                          "priority": priority, "disabled": false, "models": models,
                          "keys": [masked], "masked": masked}),
    );
    Ok(())
}

/// A failed request as the MC part lists it once it has stripped the
/// proxy's diagnostics: its headers, query, body and upstream answer gone,
/// its error's credentials redacted (plugins/cliproxyapi/mc/requests.ex).
fn sanitized_failed_request() -> Json {
    json!({"id": "req-secret", "provider": "claude", "model": "claude-sonnet-4",
           "account": SIGNED_IN, "failed": true, "statusCode": 429,
           "latencyMs": 300, "ttftMs": 40, "inputTokens": 50, "outputTokens": 10,
           "cachedTokens": 5, "tokens": 65, "estimatedCostUsd": 0.25,
           "errorCode": "rate_limited", "error": "Bearer [redacted] api_key=[redacted]"})
}

/// The `requests` topic: the sanitized items and their summary, as
/// `Requests.summary` adds them up.
fn requests(mc: &mut FakeMc) -> Json {
    let fake = state(mc);
    let items = &fake.requests;
    let count = items.len() as u64;
    let failed = items
        .iter()
        .filter(|each| each["failed"] == json!(true))
        .count() as u64;
    let sum = |key: &str| -> f64 { items.iter().filter_map(|each| each[key].as_f64()).sum() };
    let average = |key: &str| (count > 0).then(|| sum(key) / count as f64);
    let latency_max = items
        .iter()
        .filter_map(|each| each["latencyMs"].as_f64())
        .fold(None, |max: Option<f64>, each| {
            Some(max.map_or(each, |m| m.max(each)))
        });
    let success = (count > 0).then(|| (count - failed) as f64 * 100.0 / count as f64);
    json!({"summary": {"requests": count, "failed": failed, "successRate": success,
                       "tokens": sum("tokens"), "inputTokens": sum("inputTokens"),
                       "outputTokens": sum("outputTokens"), "cachedTokens": sum("cachedTokens"),
                       "reasoningTokens": 0, "avgLatencyMs": average("latencyMs"),
                       "p95LatencyMs": latency_max, "avgTtftMs": average("ttftMs"),
                       "estimatedCostUsd": sum("estimatedCostUsd"), "inFlight": fake.in_flight},
           "items": items})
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
           "logs": logs(mc), "keys": keys(mc), "hubs": [], "requests": requests(mc)})
}

fn publish(mc: &mut FakeMc) -> Outcome {
    let topics: [(&str, Json); 7] = [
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
        ("requests", requests(mc)),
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
    if method == "useRelease" {
        // The MC part downloads and checks a release it has not got before it runs it.
        state(mc).version = text(&input["version"]);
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
    if method == "addKey" {
        if let Err(refusal) = add_key(state(mc), &input) {
            mc.refuse(rpc, &refusal);
            return Ok(());
        }
        let listed = keys(mc);
        mc.reply(rpc, json!({"keys": listed}));
        return publish(mc);
    }
    if method == "removeKey" {
        let fake = state(mc);
        let before = fake.keys.len();
        fake.keys
            .retain(|each| each["provider"] != input["provider"] || each["id"] != input["id"]);
        if fake.keys.len() == before {
            mc.refuse(rpc, "No such key.");
            return Ok(());
        }
        let listed = keys(mc);
        mc.reply(rpc, json!({"keys": listed}));
        return publish(mc);
    }
    if method == "addInstance" {
        let name = text(&input["name"]);
        if !LOCAL.iter().any(|(id, _)| *id == name) {
            mc.refuse(rpc, &format!("No standalone provider {name}."));
            return Ok(());
        }
        let fake = state(mc);
        if !fake.extras.contains(&name) {
            fake.extras.push(name);
        }
        let answer = view(mc);
        mc.reply(rpc, answer);
        return publish(mc);
    }
    if method == "setRouting" {
        let strategy = text(&input["strategy"]);
        if !["round-robin", "weighted-round-robin", "fill-first"].contains(&strategy.as_str()) {
            mc.refuse(rpc, &format!("Unknown routing strategy {strategy}."));
            return Ok(());
        }
        state(mc).routing = strategy;
        let answer = view(mc);
        mc.reply(rpc, answer);
        return publish(mc);
    }
    if method == "setTakeOver" {
        let fake = state(mc);
        if let Some(enabled) = input["enabled"].as_bool() {
            fake.takeover = enabled;
        }
        if let Some(chosen) = input["providers"].as_array() {
            fake.takeover_providers = Some(chosen.iter().map(text).collect());
        }
        let answer = view(mc);
        mc.reply(rpc, answer);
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

/// Waits until `inner` is drawn within `outer`'s left and right edges, as a
/// button among an alert's actions is.
fn wait_inside(world: &mut World, inner: &str, outer: &str) -> Outcome {
    let brick = shell(world)?;
    let edges = |w: &World, name: &str| {
        named(w, brick, name).and_then(|item| {
            let left = brick.at(w, item, 0.0, 0.0).ok()?.0;
            let right = brick.at(w, item, 1.0, 0.0).ok()?.0;
            Some((left, right))
        })
    };
    let inside = |w: &World| match (edges(w, inner), edges(w, outer)) {
        (Some((l, r)), Some((ol, or))) => l >= ol && r <= or,
        _ => false,
    };
    world.wait_for_with(inside, |w| {
        format!(
            "{inner} {:?} to lie within {outer} {:?}",
            edges(w, inner),
            edges(w, outer)
        )
    })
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
        "the page shows the proxy running CLIProxyAPI 8.1.35",
        |world, _, _| {
            wait_says(
                world,
                "cliproxyapiState",
                "Running CLIProxyAPI 8.1.35 at http://127.0.0.1:8317",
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
        wait_says(world, "cliproxyapiState", "Running CLIProxyAPI 8.1.35")
    });

    register_releases(steps);
    register_sign_in(steps);
    register_account_health(steps);
    register_keys(steps);
    register_providers(steps);
    register_activity(steps);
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

/// The page's update to a newer release and its way back to the tested one.
/// Downloading and checking the release is the MC part's; here the page shows
/// what it is given and asks for the switch.
fn register_releases(steps: &mut Steps) {
    steps.step(
        &format!("the CLIProxyAPI page with the proxy running and CLIProxyAPI {Q} released"),
        |world, c, _| {
            state(&mut world.mc).released = Some(c[0].clone());
            open_page(world)
        },
    );
    steps.step(
        &format!("the page says CLIProxyAPI {Q} is out and offers to update to it"),
        |world, c, _| {
            wait_says(
                world,
                "cliproxyapiUpdate",
                &format!(
                    "CLIProxyAPI {} is out. This plugin was tested with {TESTED}.",
                    c[0]
                ),
            )?;
            wait_says(
                world,
                "cliproxyapiUpdateButton",
                &format!("Update to {}", c[0]),
            )?;
            wait_inside(world, "cliproxyapiUpdateButton", "cliproxyapiUpdate")
        },
    );
    steps.step(
        "the user updates to the newer release on the page",
        |world, _, _| click(world, "cliproxyapiUpdateButton"),
    );
    steps.step(
        "the user goes back to the tested release on the page",
        |world, _, _| click(world, "cliproxyapiBackToTested"),
    );
    steps.step(
        &format!("the page asked the MC to run CLIProxyAPI {Q}"),
        |world, c, _| {
            let wanted = json!({"version": c[0]});
            world.wait_for_with(
                |w| asked(&w.mc, "useRelease").contains(&wanted),
                |w| {
                    format!(
                        "the page to ask for {wanted}, not {:?}",
                        asked(&w.mc, "useRelease")
                    )
                },
            )
        },
    );
    steps.step(
        &format!("the page shows the proxy running CLIProxyAPI {Q}, not the tested release"),
        |world, c, _| {
            wait_says(
                world,
                "cliproxyapiState",
                &format!("Running CLIProxyAPI {}", c[0]),
            )?;
            wait_says(
                world,
                "cliproxyapiUntested",
                &format!("newer than {TESTED}, the release this plugin was tested with"),
            )?;
            wait_says(
                world,
                "cliproxyapiBackToTested",
                &format!("Back to {TESTED} (tested)"),
            )?;
            wait_gone(world, "cliproxyapiUpdate")
        },
    );
    steps.step(
        &format!("the page shows the proxy running CLIProxyAPI {Q}"),
        |world, c, _| {
            wait_says(
                world,
                "cliproxyapiState",
                &format!("Running CLIProxyAPI {}", c[0]),
            )?;
            wait_gone(world, "cliproxyapiUntested")
        },
    );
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

/// The page's row for the key `masked` of `provider`, by its place in the list.
fn key_row(world: &mut World, provider: &str, masked: &str) -> Outcome<(String, Json)> {
    let listed = keys(&mut world.mc);
    let found = listed
        .as_array()
        .into_iter()
        .flatten()
        .enumerate()
        .find(|(_, each)| each["provider"] == json!(provider) && each["masked"] == json!(masked));
    match found {
        Some((index, key)) => Ok((format!("cliproxyapiKey:{provider}:{index}"), key.clone())),
        None => crate::fail!("no {provider} key {masked} is listed"),
    }
}

fn family_label(provider: &str) -> &'static str {
    KEY_FAMILIES
        .iter()
        .find(|(id, _)| *id == provider)
        .map_or("", |(_, label)| label)
}

/// The user picks the key family `provider` and types the key.
fn type_key(world: &mut World, provider: &str, key: &str) -> Outcome {
    let at = KEY_FAMILIES.iter().position(|(id, _)| *id == provider);
    expect!(at.is_some(), "no key family {provider}");
    let brick = shell(world)?;
    let select = shown_named(world, "cliproxyapiKeyProvider")?;
    brick.write(
        world,
        select,
        "currentIndex",
        Value::from(at.unwrap_or_default() as f64),
    )?;
    let value = shown_named(world, "cliproxyapiKeyValue")?;
    brick.write(world, value, "text", Value::from(key))
}

fn write_named(world: &mut World, object_name: &str, value: &str) -> Outcome {
    let brick = shell(world)?;
    let input = shown_named(world, object_name)?;
    brick.write(world, input, "text", Value::from(value))
}

/// Upstream keys of every family, added and removed from the page.
fn register_keys(steps: &mut Steps) {
    steps.step(
        &format!("the user adds the {Q} API key {Q} with the base URL {Q}"),
        |world, c, _| {
            type_key(world, &c[0], &c[1])?;
            write_named(world, "cliproxyapiKeyBase", &c[2])?;
            let before = asked(&world.mc, "addKey").len();
            click(world, "cliproxyapiAddKey")?;
            let adding = wait_asked_nth(world, "addKey", before + 1)?;
            expect!(
                adding["provider"] == json!(c[0])
                    && adding["apiKey"] == json!(c[1])
                    && adding["baseUrl"] == json!(c[2]),
                "the MC was asked {}",
                show(&adding)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the page shows the {Q} key {Q} with the base URL {Q}"),
        |world, c, _| {
            let (row, _) = key_row(world, &c[0], &c[1])?;
            let label = family_label(&c[0]);
            wait_draws(world, &row, &format!("{label} · {} · {}", c[1], c[2]))
        },
    );
    steps.step(
        &format!("the page never shows the key {Q}"),
        |world, c, _| {
            // The typed key is cleared once the MC took it.
            let brick = shell(world)?;
            world.wait_for_with(
                |w| text_of(w, brick, "cliproxyapiKeyValue").is_empty(),
                |_| "the key input to be cleared".into(),
            )?;
            let page = shown_named(world, "cliproxyapiPage")?;
            expect!(
                !brick.shows_under(world, page, &c[0]).unwrap_or(true),
                "the page shows the key {}",
                c[0]
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the user removes the {Q} key {Q}"),
        |world, c, _| {
            let (_, key) = key_row(world, &c[0], &c[1])?;
            let id = text(&key["id"]);
            click(world, &format!("cliproxyapiRemoveKey:{}:{id}", c[0]))?;
            let removing = wait_asked(world, "removeKey")?;
            expect!(
                removing == json!({"provider": c[0], "id": id}),
                "the MC was asked {}",
                show(&removing)
            );
            Ok(())
        },
    );
    steps.step("the page shows no upstream keys", |world, _, _| {
        for (provider, _) in KEY_FAMILIES {
            wait_gone(world, &format!("cliproxyapiKey:{provider}:0"))?;
        }
        Ok(())
    });
    steps.step(
        &format!(
            "the user adds an {Q} key {Q} in group {Q} with priority (\\d+) and model {Q} aliased {Q}"
        ),
        |world, c, _| {
            type_key(world, &c[0], &c[1])?;
            write_named(world, "cliproxyapiKeyGroup", &c[2])?;
            write_named(world, "cliproxyapiKeyPriority", &c[3])?;
            write_named(world, "cliproxyapiKeyModels", &format!("{}={}", c[4], c[5]))?;
            click(world, "cliproxyapiAddKey")?;
            let adding = wait_asked(world, "addKey")?;
            let priority: i64 = c[3].parse().unwrap_or_default();
            expect!(
                adding["groupName"] == json!(c[2])
                    && adding["priority"] == json!(priority)
                    && adding["models"] == json!([{"name": c[4], "alias": c[5]}]),
                "the MC was asked {}",
                show(&adding)
            );
            Ok(())
        },
    );
    steps.step(
        &format!(
            "the page shows the {Q} key group {Q} with priority (\\d+) and model {Q} aliased {Q}"
        ),
        |world, c, _| {
            let listed = keys(&mut world.mc);
            let found = listed
                .as_array()
                .into_iter()
                .flatten()
                .enumerate()
                .find(|(_, each)| {
                    each["provider"] == json!(c[0]) && each["groupName"] == json!(c[1])
                });
            let Some((at, group)) = found else {
                crate::fail!("no {} group {} is listed", c[0], c[1]);
            };
            let row = format!("cliproxyapiKey:{}:{at}", c[0]);
            // Headed by its family, masked key and name, as the page joins them.
            let headline = format!(
                "{} · {} · {}",
                family_label(&c[0]),
                text(&group["masked"]),
                c[1]
            );
            wait_draws(world, &row, &headline)?;
            wait_draws(world, &row, &c[1])?;
            wait_draws(world, &row, &format!("P{}", c[2]))?;
            wait_draws(world, &row, &format!("{} › {}", c[4], c[3]))
        },
    );
}

/// The badge text the page gives a provider row in `state`.
fn row_badge(state: &str) -> &'static str {
    match state {
        "routed" => "Routed",
        "added" => "Added",
        "not_installed" => "Not installed",
        "conflict" => "Conflict",
        "disabled" => "Disabled",
        "dismissed" => "Removed",
        _ => "Checking",
    }
}

fn badge_of(w: &World, brick: Brick, name: &str) -> String {
    text_of(w, brick, &format!("cliproxyapiInstanceBadge:{name}"))
}

/// Waits until the row of the local provider `name` says `state` on the
/// instance `on`.
fn wait_row(world: &mut World, name: &str, state: &str, on: &str) -> Outcome {
    let brick = shell(world)?;
    let badge = row_badge(state);
    let row = format!("cliproxyapiInstanceText:{name}");
    let instance = format!("({on})");
    world.wait_for_with(
        |w| badge_of(w, brick, name) == badge && text_of(w, brick, &row).contains(&instance),
        |w| {
            format!(
                "{name} to be {badge} on {on}, not {} {}",
                badge_of(w, brick, name),
                text_of(w, brick, &row)
            )
        },
    )
}

/// Clicks the takeover switch over to `on`, and checks what the MC was asked.
fn set_takeover(world: &mut World, on: bool) -> Outcome {
    let brick = shell(world)?;
    let switch = shown_named(world, "cliproxyapiTakeOverSwitch")?;
    expect!(
        brick.flag(world, switch, "checked") != on,
        "takeover is already {on}"
    );
    let before = asked(&world.mc, "setTakeOver").len();
    click(world, "cliproxyapiTakeOverSwitch")?;
    let asking = wait_asked_nth(world, "setTakeOver", before + 1)?;
    expect!(
        asking == json!({"enabled": on}),
        "the MC was asked {}",
        show(&asking)
    );
    Ok(())
}

/// Standalone providers and the takeover of local ones, from the page's
/// "Routing & providers" rows. Settings → Providers and the providers' own
/// configs are the MC's scenarios' to check: on the desktop, those steps
/// check the rows the page draws from what the MC part found there.
fn register_providers(steps: &mut Steps) {
    steps.step(
        &format!("the user adds standalone provider {Q}"),
        |world, c, _| {
            let fake = state(&mut world.mc);
            let listed: Vec<String> = instance_rows(fake)
                .iter()
                .map(|row| text(&row["name"]))
                .collect();
            let addable: Vec<&str> = LOCAL
                .iter()
                .map(|(name, _)| *name)
                .filter(|name| !listed.iter().any(|each| each == name))
                .collect();
            let at = addable.iter().position(|name| *name == c[0]);
            expect!(at.is_some(), "{} cannot be added", c[0]);
            let brick = shell(world)?;
            let select = shown_named(world, "cliproxyapiStandaloneProvider")?;
            brick.write(
                world,
                select,
                "currentIndex",
                Value::from(at.unwrap_or_default() as f64),
            )?;
            click(world, "cliproxyapiAddStandalone")?;
            let adding = wait_asked(world, "addInstance")?;
            expect!(
                adding == json!({"name": c[0]}),
                "the MC was asked {}",
                show(&adding)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("Settings › Providers has {Q} named {Q}"),
        |world, c, _| {
            let name = c[0].strip_prefix("plugin_cliproxyapi_");
            expect!(name.is_some(), "{} is not the plugin's", c[0]);
            let name = name.unwrap_or_default().to_owned();
            let brick = shell(world)?;
            let row = format!("cliproxyapiInstanceText:{name}");
            let wanted = format!("{} · in Settings › Providers", c[1]);
            world.wait_for_with(
                |w| badge_of(w, brick, &name) == "Added" && text_of(w, brick, &row) == wanted,
                |w| format!("{row} to say {wanted}, not {}", text_of(w, brick, &row)),
            )
        },
    );
    steps.step(
        &format!("Settings › Providers has no {Q}"),
        |world, c, _| {
            let name = c[0].strip_prefix("plugin_cliproxyapi_");
            expect!(name.is_some(), "{} is not the plugin's", c[0]);
            let name = name.unwrap_or_default().to_owned();
            let brick = shell(world)?;
            world.wait_for_with(
                |w| badge_of(w, brick, &name) != "Added",
                |_| format!("the page to list no standalone {name}"),
            )
        },
    );
    steps.step(
        "the standalone OpenCode provider uses the proxy with the plugin's client key",
        |world, _, _| {
            // Its config is the MC's to check; the page lists it added.
            wait_row_added(world, "opencode")
        },
    );
    steps.step(
        "the user turns the CLIProxyAPI plugin off and on again",
        |world, _, _| {
            // The MC part starts again from what it kept: its standalone
            // providers, takeover and keys stay; a sign-in under way does not.
            let fake = state(&mut world.mc);
            fake.sign_in = Json::Null;
            fake.approved = false;
            open_page(world)
        },
    );
    steps.step("the local providers are installed:", |world, _, table| {
        let header = table.first().cloned().unwrap_or_default();
        let column = |name: &str| header.iter().position(|each| each == name);
        let (Some(name), Some(instance)) = (column("name"), column("instance")) else {
            crate::fail!("the table names no name or instance");
        };
        state(&mut world.mc).local = table
            .iter()
            .skip(1)
            .map(|row| (row[name].clone(), row[instance].clone()))
            .collect();
        Ok(())
    });
    steps.step("the user enables local provider takeover", |world, _, _| {
        set_takeover(world, true)
    });
    steps.step(
        "the user disables local provider takeover",
        |world, _, _| set_takeover(world, false),
    );
    steps.step(
        &format!("the user enables local provider takeover only for {Q}"),
        |world, c, _| {
            let only = c[0].clone();
            let brick = shell(world)?;
            // Picks the one provider first, then lets go of the others.
            for (name, _) in std::iter::once((only.as_str(), "")).chain(LOCAL) {
                let selected = takeover_selection(state(&mut world.mc)).contains(&name.to_owned());
                if selected == (name == only) {
                    continue;
                }
                let chip = format!("cliproxyapiTakeOver:{name}");
                click(world, &chip)?;
                let variant = if name == only { "soft" } else { "ghost" };
                let target = shown_named(world, &chip)?;
                world.wait_for_with(
                    |w| brick.text_of(w, target, "variant") == variant,
                    |_| format!("{chip} to be {variant}"),
                )?;
            }
            let chosen = takeover_selection(state(&mut world.mc));
            expect!(
                chosen == vec![only.clone()],
                "takeover routes {}",
                chosen.join(", ")
            );
            set_takeover(world, true)
        },
    );
    steps.step(
        "the local provider routes point at the proxy without duplicates",
        |world, _, _| {
            // Each installed provider takeover routes is one row, on its own
            // instance; the providers' configs are the MC's to check.
            let fake = state(&mut world.mc);
            let selected = takeover_selection(fake);
            let routed: Vec<(String, String)> = fake
                .local
                .iter()
                .filter(|(name, _)| selected.contains(name))
                .cloned()
                .collect();
            for (name, instance) in routed {
                wait_row(world, &name, "routed", &instance)?;
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the page shows local provider {Q} as {Q} on {Q}"),
        |world, c, _| wait_row(world, &c[0], &c[1], &c[2]),
    );
    steps.step(
        "the local Claude account files stay where the user keeps them",
        |_, _, _| {
            // The MC's to check: the page never touches the account files.
            Ok(())
        },
    );
    steps.step(
        "no local providers are routed through the plugin",
        |world, _, _| {
            let brick = shell(world)?;
            world.wait_for_with(
                |w| {
                    LOCAL
                        .iter()
                        .all(|(name, _)| badge_of(w, brick, name) != "Routed")
                },
                |_| "no row to say routed".into(),
            )
        },
    );
    steps.step(
        &format!("the local provider {Q} has no plugin route"),
        |world, c, _| {
            let brick = shell(world)?;
            let instance = format!("({})", c[0]);
            world.wait_for_with(
                |w| {
                    LOCAL.iter().all(|(name, _)| {
                        !text_of(w, brick, &format!("cliproxyapiInstanceText:{name}"))
                            .contains(&instance)
                    })
                },
                |_| format!("no row to route {}", c[0]),
            )
        },
    );
}

fn wait_row_added(world: &mut World, name: &str) -> Outcome {
    let brick = shell(world)?;
    world.wait_for_with(
        |w| badge_of(w, brick, name) == "Added",
        |w| format!("{name} to be added, not {}", badge_of(w, brick, name)),
    )
}

/// What the proxy's diagnostics held, which the MC part strips before any
/// client sees a request (apps/server-ex/test/steps/plugins/cliproxyapi_steps.exs).
const DIAGNOSTIC_SECRETS: [&str; 6] = [
    "sk-upstream-secret",
    "header-secret",
    "request-secret",
    "sk-query-secret",
    "sk-body-secret",
    "raw upstream body",
];

const ROUTING: [(&str, &str); 3] = [
    ("round-robin", "Round robin"),
    ("weighted-round-robin", "Weighted round robin"),
    ("fill-first", "Fill first"),
];

fn routing_label(strategy: &str) -> Outcome<&'static str> {
    match ROUTING.iter().find(|(id, _)| *id == strategy) {
        Some((_, label)) => Ok(label),
        None => crate::fail!("no routing strategy {strategy}"),
    }
}

/// Recent requests and their KPIs, the routing strategy and the port, and why
/// the proxy is not running. Stripping the proxy's diagnostics and keeping the
/// user's own config sections are the MC part's; here the page shows what it
/// is given and asks for the change.
fn register_activity(steps: &mut Steps) {
    steps.step(
        "the proxy handed out a failed request with credentials in its diagnostics",
        |world, _, _| {
            state(&mut world.mc).requests = vec![sanitized_failed_request()];
            Ok(())
        },
    );
    steps.step(
        r"the proxy reports (\d+) requests in flight",
        |world, c, _| {
            state(&mut world.mc).in_flight = c[0].parse().unwrap_or_default();
            Ok(())
        },
    );
    steps.step(
        "the page shows sanitized recent requests and their summary",
        |world, _, _| {
            wait_draws(world, "cliproxyapiKpiRequests", "1 · 0%")?;
            wait_draws(world, "cliproxyapiKpiRequests", "1 failed")?;
            wait_draws(world, "cliproxyapiKpiTokens", "65")?;
            wait_draws(world, "cliproxyapiKpiLatency", "300 ms")?;
            wait_draws(world, "cliproxyapiKpiLatency", "p95 300 ms · 2 in flight")?;
            let row = "cliproxyapiRequest:req-secret";
            for drawn in [
                "429",
                "Claude · claude-sonnet-4 · user@example.com",
                "300 ms",
                "TTFT 40 ms",
                "Bearer [redacted] api_key=[redacted]",
            ] {
                wait_draws(world, row, drawn)?;
            }
            wait_says(world, "cliproxyapiRequestCode:req-secret", "rate_limited")
        },
    );
    steps.step(
        "the page never shows diagnostic credentials",
        |world, _, _| {
            let brick = shell(world)?;
            let page = shown_named(world, "cliproxyapiPage")?;
            for secret in DIAGNOSTIC_SECRETS {
                expect!(
                    !brick.shows_under(world, page, secret).unwrap_or(true),
                    "the page shows {secret}"
                );
            }
            Ok(())
        },
    );

    // The user's own sections of the proxy's config are the MC part's to keep.
    steps.step(
        "the fake CLIProxyAPI holds custom user config",
        |_, _, _| Ok(()),
    );
    steps.step(
        &format!("the user chooses the {Q} routing strategy"),
        |world, c, _| {
            let label = routing_label(&c[0])?;
            let index = ROUTING
                .iter()
                .position(|(id, _)| *id == c[0])
                .unwrap_or_default();
            let brick = shell(world)?;
            let select = shown_named(world, "cliproxyapiRoutingStrategy")?;
            let model =
                hal_c2_shell::json::from_value(world.engine(), &brick.read(world, select, "model"));
            expect!(
                model.as_array().and_then(|m| m.get(index)) == Some(&json!(label)),
                "the routing choices are {}",
                show(&model)
            );
            let before = asked(&world.mc, "setRouting").len();
            expect!(
                world
                    .engine()
                    .emit_by_name(select, "activated", &[Value::Int(index as i32)])
                    .is_ok(),
                "the routing strategy cannot be chosen"
            );
            world.sync()?;
            let asking = wait_asked_nth(world, "setRouting", before + 1)?;
            expect!(
                asking == json!({"strategy": c[0]}),
                "the MC was asked {}",
                show(&asking)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the page shows the routing strategy {Q}"),
        |world, c, _| {
            let label = routing_label(&c[0])?;
            wait_draws(world, "cliproxyapiRoutingStrategy", label)
        },
    );
    steps.step(
        r"the user sets the CLIProxyAPI port to (\d+)",
        |world, c, _| {
            let port: i32 = c[0].parse().unwrap_or_default();
            let saved = save_plugin_setting(world, ID, "port", Value::Int(port))?;
            expect!(
                saved["port"].as_f64() == Some(f64::from(port)),
                "the MC was sent {}",
                show(&saved)
            );
            // The MC part restarts the proxy on the port it was given.
            state(&mut world.mc).address = format!("http://127.0.0.1:{port}");
            publish(&mut world.mc)?;
            // Back from Settings, as the user leaves it, to the page's tab.
            world.dispatch("settings.back", json!({}))?;
            switch_to_tab(world, "CLIProxyAPI")
        },
    );
    steps.step(
        &format!("the proxy config preserves user sections and the routing strategy {Q}"),
        |world, c, _| {
            let label = routing_label(&c[0])?;
            let address = state(&mut world.mc).address.clone();
            wait_says(
                world,
                "cliproxyapiState",
                &format!("Running CLIProxyAPI 8.1.35 at {address}"),
            )?;
            wait_draws(world, "cliproxyapiRoutingStrategy", label)
        },
    );

    steps.step(
        &format!("the CLIProxyAPI page with the proxy {Q} saying {Q}"),
        |world, c, _| {
            let fake = state(&mut world.mc);
            fake.state = c[0].clone();
            fake.message = c[1].clone();
            open_page(world)
        },
    );
    steps.step(
        &format!("the page says the proxy did not start, saying {Q}"),
        |world, c, _| {
            wait_says(world, "cliproxyapiState", "CLIProxyAPI did not start")?;
            wait_says(world, "cliproxyapiMessage", &c[0])
        },
    );
}
