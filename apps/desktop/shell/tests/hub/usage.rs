//! `usage`: the usage page's reads and limits, merged across environments
//! (UsageController.cpp, features/usage/), against a fake MC and a clock the
//! test moves.

use std::cell::Cell;
use std::path::PathBuf;
use std::rc::Rc;

use chrono::{DateTime, Utc};
use hal_c2_shell::Launch;
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::usage::{Usage, Zone};
use hal_c2_shell::controllers::usage_prices::{Environment, set_environments};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use serde_json::json;

use crate::Hub;

fn at(text: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(text)
        .unwrap()
        .with_timezone(&Utc)
}

fn environments(hub: &Hub, list: &[(&str, &str, bool)]) {
    set_environments(
        &hub.engine,
        list.iter()
            .map(|(id, label, online)| Environment {
                id: id.to_string(),
                label: label.to_string(),
                online: *online,
            })
            .collect(),
    );
}

/// A hub at 2026-03-10 12:00 UTC, in UTC, over `list`, and the clock the test
/// moves.
pub fn rig(list: &[(&str, &str, bool)]) -> (Hub, Rc<Cell<i64>>) {
    let hub = Hub::new();
    environments(&hub, list);
    let now = Rc::new(Cell::new(at("2026-03-10T12:00:00Z").timestamp()));
    let clock = now.clone();
    hub.with_controller::<Usage, _>(|u, _| {
        u.set_clock(move || DateTime::from_timestamp(clock.get(), 0).unwrap());
        u.set_zone(Zone::fixed("UTC", 0));
    });
    (hub, now)
}

pub fn usage(hub: &Hub) -> Json {
    hub.published("usage")
}

pub fn open(hub: &Hub, metric: &str) {
    hub.dispatch("usage.metric", json!({"metric": metric}));
    hub.dispatch("usage.open", json!({}));
}

pub fn leave(hub: &Hub) {
    hub.with_controller::<Navigation, _>(|n, engine| n.open(engine, Route::Home));
}

pub fn count(hub: &Hub, method: &str) -> usize {
    hub.mc.methods().iter().filter(|m| *m == method).count()
}

fn bucket(provider: &str, model: &str, day: &str, tokens: u64, cost: f64) -> Json {
    json!({
        "provider": provider, "model": model, "day": day, "costUsd": cost,
        "records": 1, "unpricedRecords": 0,
        "totals": {"uncachedInputTokens": tokens, "cachedInputTokens": 0, "outputTokens": 0, "cacheCreationTokens": 0},
    })
}

fn source(provider: &str, home: &str, sessions: u64) -> Json {
    json!({
        "status": "ok", "distinctSessions": sessions,
        "fingerprint": {"hostId": "h", "provider": provider, "resolvedHomePath": home, "volumeId": "v"},
    })
}

fn summary(read_at: &str, sources: Vec<Json>, buckets: Vec<Json>) -> Json {
    json!({"contractVersion": 6, "readAt": read_at, "sources": sources, "buckets": buckets})
}

fn provider(driver: &str, email: &str, used: f64, checked: &str) -> Json {
    json!({
        "driver": driver, "instanceId": driver, "auth": {"email": email},
        "usageLimits": {"checkedAt": checked, "windows": [
            {"kind": "session", "id": "5h", "label": "Session", "usedPercent": used, "resetsAt": "2026-03-10T15:00:00Z"},
        ]},
    })
}

#[test]
fn the_page_reads_nothing_until_it_is_opened_and_asks_over_the_window() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    hub.dispatch("usage.metric", json!({"metric": "cost"}));
    assert_eq!(count(&hub, "server.getUsageSummary"), 0);
    assert_eq!(usage(&hub)["open"], false);

    hub.dispatch("usage.open", json!({}));
    let index = hub.mc.pending("server.getUsageSummary").unwrap();
    let window = hub.mc.calls.borrow()[index].2.clone();
    assert_eq!(window["resolution"], "day");
    assert_eq!(window["sinceDay"], "2026-02-09");
    assert_eq!(window["untilDay"], "2026-03-10");
    assert_eq!(window["timeZone"], "UTC");
    assert_eq!(usage(&hub)["message"], "Reading session history…");
    assert_eq!(usage(&hub)["environments"][0]["status"], "scanning");
}

#[test]
fn a_one_day_window_is_the_past_twenty_four_hours_by_the_hour() {
    let (hub, now) = rig(&[("env-1", "", true)]);
    now.set(at("2026-03-10T12:00:42Z").timestamp());
    hub.dispatch("usage.window", json!({"days": 1}));
    open(&hub, "cost");
    let index = hub.mc.pending("server.getUsageSummary").unwrap();
    let window = hub.mc.calls.borrow()[index].2.clone();
    assert_eq!(window["resolution"], "hour");
    assert_eq!(window["sinceTime"], "2026-03-09T12:00:00.000Z");
    assert_eq!(window["untilTime"], "2026-03-10T12:00:00.000Z");
}

#[test]
fn environments_merge_and_a_shared_transcript_directory_counts_once() {
    let (hub, _) = rig(&[("env-1", "Laptop", true), ("env-2", "Server", true)]);
    open(&hub, "cost");
    let shared = source("codex", "/home/a/.codex", 3);
    let first = summary(
        "2026-03-10T11:00:00Z",
        vec![shared.clone(), source("claude", "/home/a/.claude", 2)],
        vec![
            bucket("codex", "gpt", "2026-03-09", 1000, 1.5),
            bucket("claude", "opus", "2026-03-10", 500, 2.0),
        ],
    );
    // Read later, of the same directory: it owns the directory, so the older
    // read's codex numbers are left out.
    let second = summary(
        "2026-03-10T11:30:00Z",
        vec![shared],
        vec![bucket("codex", "gpt", "2026-03-09", 4000, 6.0)],
    );
    hub.mc
        .answer_on(&hub.engine, "env-1", "server.getUsageSummary", Ok(first));
    assert_eq!(usage(&hub)["environments"][1]["status"], "scanning");
    // The one still scanning does not hold the other back.
    assert_eq!(usage(&hub)["summary"]["costUsd"], 3.5);
    hub.mc
        .answer_on(&hub.engine, "env-2", "server.getUsageSummary", Ok(second));

    let page = usage(&hub);
    let summary = &page["summary"];
    assert_eq!(summary["costUsd"], 8.0);
    assert_eq!(summary["totalTokens"], 4500.0);
    assert_eq!(summary["sessions"], 5.0);
    let providers: Vec<&str> = summary["providers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["id"].as_str().unwrap())
        .collect();
    assert_eq!(providers, ["codex", "claude"]);
    assert_eq!(summary["periods"][0]["key"], "2026-03-10");
    assert_eq!(summary["periods"][0]["label"], "Mar 10");
    // Every day of the window is charted, the quiet ones too.
    assert_eq!(summary["chart"].as_array().unwrap().len(), 30);
    assert_eq!(
        page["notices"][0],
        "Counted once across environments sharing a transcript directory: Laptop: /home/a/.codex"
    );
    assert_eq!(page["scanning"], false);
}

#[test]
fn a_proxy_source_shows_beside_the_totals_and_never_in_them() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    let mut proxy = source("cliproxyapi", "/data/plugins/cliproxyapi", 0);
    proxy["label"] = json!("CLIProxyAPI");
    proxy["countsInTotals"] = json!(false);
    // The accounts it pools, the costlier with fewer tokens.
    proxy["accounts"] = json!([
        {"account": "b@example.com", "requests": 3, "totalTokens": 2000, "costUsd": 0.25},
        {"account": "a@example.com", "requests": 1, "totalTokens": 1000, "costUsd": 0.5},
    ]);
    let mut requests = bucket("cliproxyapi", "gpt-5", "2026-03-10", 3000, 0.75);
    requests["records"] = json!(4);
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        "server.getUsageSummary",
        Ok(summary(
            "2026-03-10T11:00:00Z",
            vec![source("codex", "/home/a/.codex", 1), proxy],
            vec![bucket("codex", "gpt-5", "2026-03-10", 1000, 1.0), requests],
        )),
    );

    let summary = &usage(&hub)["summary"];
    assert_eq!(summary["costUsd"], 1.0);
    assert_eq!(summary["totalTokens"], 1000.0);
    assert_eq!(summary["providers"].as_array().unwrap().len(), 1);
    assert_eq!(summary["models"].as_array().unwrap().len(), 1);
    assert_eq!(summary["chart"][29]["costUsd"], json!([1.0]));
    assert_eq!(
        summary["beside"],
        json!([{
            "id": "cliproxyapi", "label": "CLIProxyAPI", "costUsd": 0.75, "totalTokens": 3000.0, "requests": 4.0,
            "accounts": [
                {"label": "a@example.com", "costUsd": 0.5, "totalTokens": 1000.0, "requests": 1.0},
                {"label": "b@example.com", "costUsd": 0.25, "totalTokens": 2000.0, "requests": 3.0},
            ],
        }])
    );

    // Tokens list the accounts by their tokens.
    hub.dispatch("usage.metric", json!({"metric": "tokens"}));
    let accounts: Vec<String> = usage(&hub)["summary"]["beside"][0]["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|account| account["label"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(accounts, ["b@example.com", "a@example.com"]);
}

#[test]
fn a_plugin_source_that_counts_joins_the_totals_after_the_agents() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    let mut gateway = source("gateway", "/data/plugins/gateway", 0);
    gateway["label"] = json!("Gateway");
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        "server.getUsageSummary",
        Ok(summary(
            "2026-03-10T11:00:00Z",
            vec![gateway, source("codex", "/home/a/.codex", 1)],
            vec![
                bucket("gateway", "gpt-5", "2026-03-10", 3000, 0.75),
                bucket("codex", "gpt-5", "2026-03-10", 1000, 1.0),
            ],
        )),
    );

    let summary = &usage(&hub)["summary"];
    assert_eq!(summary["costUsd"], 1.75);
    assert_eq!(summary["totalTokens"], 4000.0);
    let providers: Vec<(&str, &str)> = summary["providers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| (p["id"].as_str().unwrap(), p["label"].as_str().unwrap()))
        .collect();
    assert_eq!(providers, [("codex", "Codex"), ("gateway", "Gateway")]);
    assert_eq!(summary["beside"], json!([]));
}

#[test]
fn an_environment_on_an_older_contract_or_failing_is_left_out_and_named() {
    let (hub, _) = rig(&[
        ("a", "Old", true),
        ("b", "Broken", true),
        ("c", "Fine", true),
    ]);
    open(&hub, "tokens");
    let mut old = summary(
        "2026-03-10T11:00:00Z",
        vec![source("codex", "/o", 1)],
        vec![bucket("codex", "g", "2026-03-10", 9, 9.0)],
    );
    old["contractVersion"] = json!(3);
    hub.mc
        .answer_on(&hub.engine, "a", "server.getUsageSummary", Ok(old));
    hub.mc.answer_on(
        &hub.engine,
        "b",
        "server.getUsageSummary",
        Err(McError::new("boom")),
    );
    let fine = summary(
        "2026-03-10T11:00:00Z",
        vec![source("codex", "/f", 1)],
        vec![bucket("codex", "g", "2026-03-10", 7, 1.0)],
    );
    hub.mc
        .answer_on(&hub.engine, "c", "server.getUsageSummary", Ok(fine));

    let page = usage(&hub);
    assert_eq!(page["summary"]["totalTokens"], 7.0);
    let notices: Vec<&str> = page["notices"]
        .as_array()
        .unwrap()
        .iter()
        .map(|n| n.as_str().unwrap())
        .collect();
    assert!(
        notices.contains(&"Old runs an older server version and is excluded from totals."),
        "{notices:?}"
    );
    assert!(
        notices.contains(&"Broken could not report usage."),
        "{notices:?}"
    );
    let statuses: Vec<&str> = page["environments"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["status"].as_str().unwrap())
        .collect();
    assert_eq!(statuses, ["outdated", "failed", "ready"]);
}

#[test]
fn an_offline_environment_is_not_asked_and_asked_when_it_comes_back() {
    let (hub, _) = rig(&[("a", "A", true), ("b", "B", false)]);
    open(&hub, "cost");
    assert!(hub.mc.pending_on("a", "server.getUsageSummary").is_some());
    assert!(hub.mc.pending_on("b", "server.getUsageSummary").is_none());
    assert_eq!(usage(&hub)["environments"][1]["status"], "offline");

    environments(&hub, &[("a", "A", true), ("b", "B", true)]);
    hub.mc.set_ready(&hub.engine, true);
    assert!(hub.mc.pending_on("b", "server.getUsageSummary").is_some());
    assert_eq!(usage(&hub)["environments"][1]["status"], "scanning");
}

#[test]
fn an_answer_to_an_older_window_is_dropped() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    let stale = hub.mc.pending("server.getUsageSummary").unwrap();
    hub.dispatch("usage.window", json!({"days": 7}));
    let late = summary(
        "2026-03-10T11:00:00Z",
        vec![source("codex", "/c", 1)],
        vec![bucket("codex", "g", "2026-03-10", 1, 1.0)],
    );
    hub.mc.reply(&hub.engine, stale, Ok(late));
    assert_eq!(usage(&hub)["summary"], Json::Null);
    assert_eq!(usage(&hub)["windowDays"], 7);
    let fresh = hub.mc.pending("server.getUsageSummary").unwrap();
    assert_ne!(fresh, stale);
    assert_eq!(hub.mc.calls.borrow()[fresh].2["sinceDay"], "2026-03-04");
}

#[test]
fn the_refresh_fetches_prices_first_and_reads_again() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    hub.mc
        .answer(&hub.engine, "server.getUsageSummary", Ok(json!({})));
    assert_eq!(usage(&hub)["refreshing"], false);
    hub.dispatch("usage.refresh", json!({}));
    assert_eq!(usage(&hub)["refreshing"], true);
    assert_eq!(count(&hub, "server.getUsageSummary"), 1);
    hub.mc
        .answer(&hub.engine, "server.refreshUsageRates", Ok(json!({})));
    assert_eq!(count(&hub, "server.getUsageSummary"), 2);
    // Pressing it again while it works asks nothing more.
    hub.dispatch("usage.refresh", json!({}));
    assert_eq!(count(&hub, "server.refreshUsageRates"), 1);
    hub.mc
        .answer(&hub.engine, "server.getUsageSummary", Ok(json!({})));
    assert_eq!(usage(&hub)["refreshing"], false);
}

#[test]
fn limits_pool_the_accounts_of_a_driver_and_follow_the_config() {
    let (hub, _) = rig(&[("a", "Laptop", true), ("b", "Server", true)]);
    open(&hub, "limits");
    let followed: Vec<Json> = hub
        .mc
        .subscriptions()
        .into_iter()
        .map(|(_, s)| s)
        .filter(|s| s["type"] == "config" && s.get("usageLimitsCommand").is_none())
        .collect();
    assert_eq!(followed.len(), 2);
    hub.mc.frame(&hub.engine, "config", "a", json!({"t": "config.providers", "providers": [provider("codex", "me@x.io", 30.0, "2026-03-10T11:00:00Z")]}));
    // The same account seen from the other environment, read later, wins.
    hub.mc.frame(&hub.engine, "config", "b", json!({"t": "config.providers", "providers": [provider("codex", "ME@x.io", 50.0, "2026-03-10T11:30:00Z"), provider("claudeAgent", "", 10.0, "2026-03-10T11:30:00Z")]}));
    let limits = usage(&hub)["limits"].clone();
    let pools = limits["pools"].as_array().unwrap();
    assert_eq!(pools.len(), 2);
    assert_eq!(pools[0]["driver"], "codex");
    assert_eq!(pools[0]["label"], "Codex");
    assert_eq!(pools[0]["windows"][0]["remainingPercent"], 50);
    assert_eq!(
        pools[0]["windows"][0]["accounts"].as_array().unwrap().len(),
        1
    );
    assert_eq!(pools[1]["driver"], "claudeAgent");
}

#[test]
fn limits_are_asked_again_only_after_five_minutes_unless_the_user_asks() {
    let (hub, now) = rig(&[("env-1", "", true)]);
    open(&hub, "limits");
    assert_eq!(count(&hub, "server.refreshProviders"), 1);
    hub.mc.answer(
        &hub.engine,
        "server.refreshProviders",
        Ok(json!({"providers": []})),
    );
    // Showing again, within five minutes, asks nothing.
    hub.dispatch("usage.metric", json!({"metric": "cost"}));
    hub.dispatch("usage.metric", json!({"metric": "limits"}));
    assert_eq!(count(&hub, "server.refreshProviders"), 1);
    now.set(now.get() + 301);
    hub.dispatch("usage.metric", json!({"metric": "cost"}));
    hub.dispatch("usage.metric", json!({"metric": "limits"}));
    assert_eq!(count(&hub, "server.refreshProviders"), 2);
    hub.mc.answer(
        &hub.engine,
        "server.refreshProviders",
        Ok(json!({"providers": []})),
    );
    // The user's own refresh is never throttled.
    hub.dispatch("usage.refresh", json!({}));
    assert_eq!(count(&hub, "server.refreshProviders"), 3);
}

#[test]
fn a_banked_reset_credit_is_spent_where_it_was_read_and_says_what_came_of_it() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "limits");
    hub.mc
        .answer(&hub.engine, "server.refreshProviders", Ok(json!({})));
    let mut codex = provider("codex", "me@x.io", 80.0, "2026-03-10T11:00:00Z");
    codex["usageLimits"]["resetCredits"] =
        json!({"availableCount": 2, "nextExpiresAt": "2026-04-01T00:00:00Z"});
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.providers", "providers": [codex]}),
    );
    let credit = usage(&hub)["limits"]["pools"][0]["credits"][0].clone();
    assert_eq!(credit["available"], 2);
    hub.dispatch("usage.resetCredit", json!({"key": credit["key"]}));
    assert_eq!(
        usage(&hub)["limits"]["pools"][0]["credits"][0]["busy"],
        true
    );
    // Twice is once.
    hub.dispatch("usage.resetCredit", json!({"key": credit["key"]}));
    assert_eq!(count(&hub, "provider.consumeResetCredit"), 1);
    let index = hub.mc.pending("provider.consumeResetCredit").unwrap();
    assert_eq!(
        hub.mc.calls.borrow()[index].2,
        json!({"instanceId": "codex"})
    );
    hub.mc
        .reply(&hub.engine, index, Ok(json!({"outcome": "reset"})));
    let credit = usage(&hub)["limits"]["pools"][0]["credits"][0].clone();
    assert_eq!(credit["busy"], false);
    assert_eq!(
        credit["status"],
        "Reset applied. Your windows have cleared."
    );
    // The windows are read again.
    assert_eq!(count(&hub, "server.refreshProviders"), 2);
}

/// Claude's credits as the MC sends them when they come in kinds.
fn claude_with(checked: &str, options: Json) -> Json {
    let mut claude = provider("claudeAgent", "me@x.io", 80.0, checked);
    claude["usageLimits"]["resetCredits"] = json!({"availableCount": 3, "options": options});
    claude
}

fn weekly(id: &str, available: i64) -> Json {
    json!({"creditId": id, "label": "Weekly reset", "description": "Refills your weekly limit.",
        "availableCount": available, "expiresAt": "2026-03-13T15:00:00Z"})
}

fn fable(id: &str) -> Json {
    json!({"creditId": id, "label": "Fable reset", "description": "Refills your Fable allowance.",
        "availableCount": 1})
}

fn providers(hub: &Hub, environment: &str, providers: Json) {
    hub.mc.frame(
        &hub.engine,
        "config",
        environment,
        json!({"t": "config.providers", "providers": providers}),
    );
}

/// A hub's report of the same Claude account, with one credit of its own.
fn hub_report(hub: &Hub, environment: &str, checked: &str, credits: Json) {
    hub.mc.frame(
        &hub.engine,
        "config",
        environment,
        json!({"t": "config.usageLimitSources", "sources": [{
            "id": "team", "label": "Team", "checkedAt": checked, "accounts": [{
                "id": "claude.json", "driver": "claudeAgent", "email": "me@x.io",
                "usageLimits": {"checkedAt": checked, "resetCredits": credits, "windows": [
                    {"kind": "session", "id": "5h", "label": "Session", "usedPercent": 10.0,
                     "resetsAt": "2026-03-10T15:00:00Z"},
                ]},
            }],
        }]}),
    );
}

fn credits(hub: &Hub) -> Vec<Json> {
    usage(hub)["limits"]["pools"][0]["credits"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

/// Uses the reset `row` offers, as its dialog confirms it.
fn use_row(hub: &Hub, row: &Json) {
    hub.dispatch(
        "usage.resetCredit",
        json!({"key": row["key"], "creditId": row["creditId"]}),
    );
}

/// The last reset asked for: which environment, and with what.
fn asked(hub: &Hub) -> (String, Json) {
    let index = hub.mc.pending("provider.consumeResetCredit").unwrap();
    let call = hub.mc.calls.borrow()[index].clone();
    (call.0, call.2)
}

fn answer_reset(hub: &Hub, outcome: &str) {
    let index = hub.mc.pending("provider.consumeResetCredit").unwrap();
    hub.mc
        .reply(&hub.engine, index, Ok(json!({"outcome": outcome})));
}

#[test]
fn each_kind_of_reset_has_a_row_and_is_used_by_its_own_credit() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "limits");
    let read = "2026-03-10T11:00:00Z";
    providers(
        &hub,
        "env-1",
        json!([claude_with(read, json!([weekly("w1", 2), fable("f1")]))]),
    );
    let rows = credits(&hub);
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0]["label"], "Weekly reset");
    assert_eq!(rows[0]["available"], 2);
    assert_eq!(rows[0]["nextExpiresAt"], "2026-03-13T15:00:00Z");
    assert_eq!(rows[1]["label"], "Fable reset");
    assert_eq!(rows[1]["description"], "Refills your Fable allowance.");
    assert_eq!(rows[1]["available"], 1);
    assert_eq!(rows[1]["nextExpiresAt"], "");

    use_row(&hub, &rows[1]);
    assert_eq!(
        asked(&hub),
        (
            "env-1".to_owned(),
            json!({"instanceId": "claudeAgent", "creditId": "f1"})
        )
    );
    // It says so on its own row, and the account's other kinds wait.
    let using = credits(&hub);
    assert_eq!(
        (&using[0]["busy"], &using[0]["waiting"]),
        (&json!(false), &json!(true))
    );
    assert_eq!(
        (&using[1]["busy"], &using[1]["waiting"]),
        (&json!(true), &json!(false))
    );
    use_row(&hub, &rows[0]);
    assert_eq!(count(&hub, "provider.consumeResetCredit"), 1);

    answer_reset(&hub, "reset");
    let rows = credits(&hub);
    assert_eq!(rows[0]["status"], "");
    assert_eq!(rows[1]["status"], "Reset applied.");

    // Used up, the kind is no longer offered; what came of it stays until
    // the page closes.
    providers(
        &hub,
        "env-1",
        json!([claude_with(read, json!([weekly("w1", 2)]))]),
    );
    let rows = credits(&hub);
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[1]["label"], "Fable reset");
    assert_eq!(rows[1]["available"], 0);
    assert_eq!(rows[1]["status"], "Reset applied.");
    // Signed out, the account has no pool to say it in.
    providers(&hub, "env-1", json!([]));
    assert_eq!(
        usage(&hub)["limits"]["notices"],
        json!(["Claude Code · Fable reset: Reset applied."])
    );

    leave(&hub);
    assert_eq!(usage(&hub)["open"], false);
    hub.dispatch("usage.open", json!({}));
    providers(
        &hub,
        "env-1",
        json!([claude_with(read, json!([weekly("w1", 2)]))]),
    );
    assert_eq!(credits(&hub).len(), 1);
}

/// A way the limits are read again, and what it is called.
type ReadAgain<'a> = (&'a str, &'a dyn Fn(&Hub));

/// The page goes on offering the credit just used until the limits are read
/// again: a press in that time would use another, or say that nothing was
/// used where the reset had just been applied.
#[test]
fn a_reset_is_not_used_again_before_its_limits_are_read() {
    let read = "2026-03-10T11:00:00Z";
    let left = json!([claude_with(read, json!([weekly("w1", 2)]))]);
    let refresh = "server.refreshProviders";
    let reads: [ReadAgain<'_>; 3] = [
        ("the MC's own read", &|hub| {
            providers(hub, "env-1", left.clone())
        }),
        ("the read asked for", &|hub| {
            hub.mc
                .answer(&hub.engine, refresh, Ok(json!({"providers": left})))
        }),
        ("a read that failed", &|hub| {
            hub.mc
                .answer(&hub.engine, refresh, Err(McError::new("Offline")))
        }),
    ];
    for (what, read_again) in reads {
        let (hub, _) = rig(&[("env-1", "", true)]);
        open(&hub, "limits");
        hub.mc.answer(&hub.engine, refresh, Ok(json!({})));
        providers(
            &hub,
            "env-1",
            json!([claude_with(read, json!([weekly("w1", 2), fable("f1")]))]),
        );
        let rows = credits(&hub);
        use_row(&hub, &rows[1]);
        answer_reset(&hub, "reset");

        let settling = credits(&hub);
        assert_eq!(settling[1]["available"], 1, "{what}");
        assert_eq!(settling[1]["busy"], false, "{what}");
        for row in &settling {
            assert_eq!(row["waiting"], true, "{what}");
            use_row(&hub, row);
        }
        assert_eq!(count(&hub, "provider.consumeResetCredit"), 1, "{what}");
        assert_eq!(credits(&hub)[1]["status"], "Reset applied.", "{what}");

        read_again(&hub);
        let rows = credits(&hub);
        assert_eq!(rows[0]["waiting"], false, "{what}");
        assert_eq!(rows[1]["status"], "Reset applied.", "{what}");
        use_row(&hub, &rows[0]);
        assert_eq!(asked(&hub).1["creditId"], "w1", "{what}");
    }
}

/// Found by `usage_reset_prop`: the row stayed on "Using…".
#[test]
fn a_reset_answered_after_the_page_was_opened_again_frees_its_row() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "limits");
    let banked = json!([claude_with(
        "2026-03-10T11:00:00Z",
        json!([weekly("w1", 2), fable("f1")])
    )]);
    providers(&hub, "env-1", banked.clone());
    use_row(&hub, &credits(&hub)[0]);
    leave(&hub);
    hub.dispatch("usage.open", json!({}));
    providers(&hub, "env-1", banked);
    assert_eq!(credits(&hub)[0]["busy"], true);

    answer_reset(&hub, "reset");
    let rows = credits(&hub);
    assert_eq!(rows[0]["busy"], false);
    assert_eq!(rows[0]["status"], "");
    assert_eq!(rows[1]["waiting"], false);
}

#[test]
fn a_reset_that_changed_while_it_was_asked_about_is_not_used() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "limits");
    let read = "2026-03-10T11:00:00Z";
    providers(
        &hub,
        "env-1",
        json!([claude_with(read, json!([weekly("w1", 1), fable("f1")]))]),
    );
    let asked_about = credits(&hub);
    // Another device used the first weekly one and the only Fable one.
    providers(
        &hub,
        "env-1",
        json!([claude_with(read, json!([weekly("w2", 1)]))]),
    );
    use_row(&hub, &asked_about[0]);
    use_row(&hub, &asked_about[1]);
    assert_eq!(count(&hub, "provider.consumeResetCredit"), 0);
    let gone = "This reset is no longer offered, so nothing was used.";
    let rows = credits(&hub);
    assert_eq!(rows[0]["status"], gone);
    assert_eq!(rows[1]["status"], gone);
    // The one offered now can be used.
    use_row(&hub, &rows[0]);
    assert_eq!(asked(&hub).1["creditId"], "w2");
}

#[test]
fn kinds_are_used_where_they_were_read_whatever_a_hub_reports() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "limits");
    let kinds = json!([weekly("w1", 1), fable("f1")]);
    let total = json!({"availableCount": 1, "nextCreditId": "h1"});

    // This MC read the account last: its kinds, at its instance.
    providers(
        &hub,
        "env-1",
        json!([claude_with("2026-03-10T11:00:00Z", kinds)]),
    );
    hub_report(&hub, "env-1", "2026-03-10T10:00:00Z", total.clone());
    let rows = credits(&hub);
    assert_eq!(rows.len(), 2);
    use_row(&hub, &rows[1]);
    assert_eq!(
        asked(&hub).1,
        json!({"instanceId": "claudeAgent", "creditId": "f1"})
    );
    answer_reset(&hub, "nothingToReset");

    // The hub read it last: its one credit, at the hub, and no kinds.
    hub_report(&hub, "env-1", "2026-03-10T11:30:00Z", total);
    let offered: Vec<Json> = credits(&hub)
        .into_iter()
        .filter(|row| row["available"] != 0)
        .collect();
    assert_eq!(offered.len(), 1);
    assert_eq!(offered[0].get("label"), None);
    hub.dispatch("usage.resetCredit", json!({"key": offered[0]["key"]}));
    assert_eq!(
        asked(&hub).1,
        json!({"sourceId": "team", "accountId": "claude.json", "creditId": "h1"})
    );
}

#[test]
fn an_account_on_two_environments_uses_the_kinds_of_the_latest_read() {
    let (hub, _) = rig(&[("env-1", "", true), ("env-2", "Studio", true)]);
    open(&hub, "limits");
    providers(
        &hub,
        "env-2",
        json!([claude_with(
            "2026-03-10T11:00:00Z",
            json!([fable("theirs")])
        )]),
    );
    providers(
        &hub,
        "env-1",
        json!([claude_with("2026-03-10T10:00:00Z", json!([fable("ours")]))]),
    );
    let rows = credits(&hub);
    assert_eq!(rows.len(), 1);
    use_row(&hub, &rows[0]);
    assert_eq!(
        asked(&hub),
        (
            "env-2".to_owned(),
            json!({"instanceId": "claudeAgent", "creditId": "theirs"})
        )
    );
}

#[test]
fn credits_without_usable_kinds_are_one_total() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "limits");
    let mut nameless = fable("f1");
    nameless["label"] = json!("");
    let mut uncounted = fable("f1");
    uncounted["availableCount"] = json!("one");
    for options in [
        json!([]),
        json!("weekly"),
        json!([null, {}, nameless, uncounted, fable("")]),
    ] {
        providers(
            &hub,
            "env-1",
            json!([claude_with("2026-03-10T11:00:00Z", options)]),
        );
        let rows = credits(&hub);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].get("label"), None);
        assert_eq!(rows[0]["available"], 3);
    }
    hub.dispatch("usage.resetCredit", json!({"key": credits(&hub)[0]["key"]}));
    assert_eq!(asked(&hub).1, json!({"instanceId": "claudeAgent"}));
    answer_reset(&hub, "reset");
    assert_eq!(
        credits(&hub)[0]["status"],
        "Reset applied. Your windows have cleared."
    );
}

#[test]
fn the_metric_and_window_are_kept_on_this_device() {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("hub-usage-kept");
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let launch = || Launch {
        config_dir: Some(dir.clone()),
        ..Launch::default()
    };
    let first = Hub::with(launch());
    first.dispatch("usage.metric", json!({"metric": "tokens"}));
    first.dispatch("usage.window", json!({"days": 90}));
    first.dispatch("usage.metric", json!({"metric": "nonsense"}));
    first.dispatch("usage.window", json!({"days": 5}));
    assert_eq!(usage(&first)["metric"], "tokens");
    assert_eq!(usage(&first)["windowDays"], 90);

    let second = Hub::with(launch());
    assert_eq!(usage(&second)["metric"], "tokens");
    assert_eq!(usage(&second)["windowDays"], 90);
}

#[test]
fn an_environment_that_is_not_there_cannot_be_chosen() {
    let (hub, _) = rig(&[("a", "A", true), ("b", "B", true)]);
    open(&hub, "cost");
    hub.dispatch("usage.environment", json!({"id": "nope"}));
    assert_eq!(usage(&hub)["environmentId"], "");
    hub.dispatch("usage.environment", json!({"id": "b"}));
    assert_eq!(usage(&hub)["environmentId"], "b");
    // Only b is read now; a is no longer chosen.
    assert_eq!(count(&hub, "server.getUsageSummary"), 3);
    assert_eq!(hub.mc.calls.borrow().last().unwrap().0, "b");
}

#[test]
fn nothing_connected_says_so() {
    let (hub, _) = rig(&[]);
    open(&hub, "cost");
    assert_eq!(
        usage(&hub)["message"],
        "Connect an environment to see usage."
    );
    hub.dispatch("usage.metric", json!({"metric": "limits"}));
    assert_eq!(
        usage(&hub)["message"],
        "Connect an environment to see limits."
    );
}

/// Answers `environment` with `buckets`, each provider's from one directory.
fn answer(hub: &Hub, environment: &str, refreshing: &[&str], buckets: Vec<Json>) {
    let mut sources: Vec<Json> = Vec::new();
    for bucket in &buckets {
        let provider = bucket["provider"].as_str().unwrap();
        let mut from = source(provider, &format!("/{environment}/{provider}"), 1);
        if refreshing.contains(&provider) {
            from["refreshing"] = json!(true);
        }
        if !sources.contains(&from) {
            sources.push(from);
        }
    }
    hub.mc.answer_on(
        &hub.engine,
        environment,
        "server.getUsageSummary",
        Ok(summary("2026-03-10T11:00:00Z", sources, buckets)),
    );
}

/// The `field` of each of the rows.
fn each(rows: &Json, field: &str) -> Vec<Json> {
    rows.as_array()
        .unwrap()
        .iter()
        .map(|row| row[field].clone())
        .collect()
}

/// What the last call, for a summary, was asked over.
fn last_ask(hub: &Hub) -> Json {
    let last = hub.mc.calls.borrow().last().cloned().unwrap();
    assert_eq!(last.1, "server.getUsageSummary");
    last.2
}

#[test]
fn the_metric_ranks_the_rows_and_the_chart_and_days_keep_their_places() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    answer(
        &hub,
        "env-1",
        &[],
        vec![
            bucket("codex", "gpt", "2026-03-09", 500, 4.0),
            bucket("codex", "gpt", "2026-03-10", 1500, 1.0),
            bucket("claude", "opus", "2026-03-10", 1000, 15.0),
        ],
    );
    let by_cost = usage(&hub)["summary"].clone();
    assert_eq!(each(&by_cost["providers"], "id"), ["claude", "codex"]);
    assert_eq!(each(&by_cost["models"], "model"), ["opus", "gpt"]);
    hub.dispatch("usage.metric", json!({"metric": "tokens"}));
    let by_tokens = usage(&hub)["summary"].clone();
    assert_eq!(each(&by_tokens["providers"], "id"), ["codex", "claude"]);
    assert_eq!(each(&by_tokens["models"], "model"), ["gpt", "opus"]);
    for shown in [&by_cost, &by_tokens] {
        assert_eq!(each(&shown["series"], "id"), ["codex", "claude"]);
        assert_eq!(shown["chart"][29]["costUsd"], json!([1.0, 15.0]));
        assert_eq!(
            shown["periods"][0]["parts"],
            json!({"costUsd": [1.0, 15.0], "totalTokens": [1500.0, 1000.0]})
        );
        assert_eq!(shown["periods"][1]["parts"]["costUsd"], json!([4.0, 0.0]));
    }
}

#[test]
fn an_opened_model_publishes_its_figures_by_itself() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    let mut turns = bucket("claude", "opus", "2026-03-10", 1000, 2.0);
    turns["totals"]["cachedInputTokens"] = json!(3000);
    turns["costParts"] = json!({"fast": {"uncachedInputUsd": 1.5, "cachedInputUsd": 0.5}});
    answer(
        &hub,
        "env-1",
        &[],
        // Another agent's use of a model of the same name is not this one's.
        vec![turns, bucket("codex", "opus", "2026-03-10", 7000, 7.0)],
    );
    assert_eq!(hub.published("usageModel"), Json::Null);
    let before = usage(&hub);
    let opus = json!({"provider": "claude", "model": "opus"});
    hub.dispatch("usage.model", opus.clone());
    assert_eq!(usage(&hub), before);
    let model = hub.published("usageModel");
    assert_eq!(model["costUsd"], 2.0);
    assert_eq!(model["totalTokens"], 4000.0);
    assert_eq!(model["perMillionUsd"], 500.0);
    assert_eq!(model["cacheHitRate"], 0.75);
    assert_eq!(model["chart"].as_array().unwrap().len(), 30);
    assert_eq!(model["chart"][29]["costUsd"], json!([2.0]));
    assert_eq!(
        each(&model["costs"]["bySpeed"], "text"),
        ["$2.00"],
        "{model}"
    );
    // The whole names what only the other's total says.
    assert_eq!(
        each(&before["summary"]["costs"]["byType"], "text"),
        ["$1.50", "$0.50", "$7.00"]
    );
    hub.dispatch("usage.model", opus);
    assert_eq!(hub.published("usageModel"), Json::Null);
}

#[test]
fn a_hidden_provider_counts_nowhere_and_stays_to_be_shown_again() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    let both = || {
        vec![
            bucket("codex", "gpt", "2026-03-10", 1000, 1.0),
            bucket("claude", "opus", "2026-03-10", 1000, 3.0),
        ]
    };
    answer(&hub, "env-1", &["codex"], both());
    assert_eq!(usage(&hub)["summary"]["refreshing"], true);
    hub.dispatch("usage.provider", json!({"id": "codex"}));
    let page = usage(&hub);
    assert_eq!(page["summary"]["costUsd"], 3.0);
    assert_eq!(page["summary"]["sessions"], 1.0);
    assert_eq!(each(&page["summary"]["models"], "model"), ["opus"]);
    assert_eq!(page["summary"]["chart"][29]["costUsd"], json!([3.0]));
    // Its figures are still being read, but none of what shows is its.
    assert_eq!(page["summary"]["refreshing"], false);
    assert_eq!(
        page["providers"],
        json!([
            {"id": "codex", "label": "Codex", "shown": false},
            {"id": "claude", "label": "Claude Code", "shown": true},
        ])
    );
    hub.dispatch("usage.provider", json!({"id": "claude"}));
    assert_eq!(
        usage(&hub)["message"],
        "Every provider with usage in this window is hidden."
    );
    hub.dispatch("usage.provider", json!({"id": "claude"}));
    // One that appears later is shown.
    let mut with_new = both();
    with_new.push(bucket("opencode", "big", "2026-03-10", 10, 0.5));
    answer(&hub, "env-1", &[], with_new);
    let page = usage(&hub);
    assert_eq!(each(&page["providers"], "shown"), [false, true, true]);
    assert_eq!(page["summary"]["costUsd"], 3.5);

    // The same providers count in limits.
    hub.dispatch("usage.metric", json!({"metric": "limits"}));
    let limits = |used| provider("codex", "me@x.io", used, "2026-03-10T11:00:00Z");
    let mut unread = limits(10.0);
    unread["instanceId"] = json!("codex-2");
    unread["usageLimits"] = json!({"unavailable": {"reason": "probeFailed"}});
    let claude = provider("claudeAgent", "me@x.io", 40.0, "2026-03-10T11:00:00Z");
    providers(&hub, "env-1", json!([limits(10.0), unread, claude]));
    let page = usage(&hub);
    assert_eq!(each(&page["limits"]["pools"], "driver"), ["claudeAgent"]);
    assert_eq!(page["limits"]["notices"], json!([]));
    assert_eq!(each(&page["providers"], "shown"), [false, true]);
    hub.dispatch("usage.provider", json!({"id": "codex"}));
    assert_eq!(usage(&hub)["limits"]["pools"].as_array().unwrap().len(), 2);
}

#[test]
fn a_provider_this_app_cannot_name_is_left_out_and_said() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    answer(
        &hub,
        "env-1",
        &[],
        vec![
            bucket("futurebot", "x", "2026-03-10", 1000, 9.0),
            bucket("claude", "opus", "2026-03-10", 1000, 3.0),
        ],
    );
    let page = usage(&hub);
    assert_eq!(page["summary"]["costUsd"], 3.0);
    assert_eq!(page["summary"]["sessions"], 1.0);
    assert_eq!(each(&page["providers"], "id"), ["claude"]);
    assert_eq!(
        page["notices"],
        json!([
            "Usage of a provider this app does not know is left out. Update this app to show it."
        ])
    );
}

#[test]
fn saved_figures_show_at_once_and_the_exact_ones_are_asked_for() {
    let (hub, _) = rig(&[("env-1", "", true)]);
    open(&hub, "cost");
    assert_eq!(last_ask(&hub)["provisional"], true);
    let spent = |cost| vec![bucket("codex", "gpt", "2026-03-10", 1000, cost)];
    answer(&hub, "env-1", &["codex"], spent(1.0));
    let page = usage(&hub);
    assert_eq!(page["summary"]["costUsd"], 1.0);
    assert_eq!(page["summary"]["providers"][0]["refreshing"], true);
    assert_eq!(page["environments"][0]["status"], "scanning");
    assert_eq!(last_ask(&hub).get("provisional"), None);
    answer(&hub, "env-1", &[], spent(2.0));
    let page = usage(&hub);
    assert_eq!(page["summary"]["costUsd"], 2.0);
    assert_eq!(page["summary"]["refreshing"], false);
    assert_eq!(page["environments"][0]["status"], "ready");
    assert!(hub.mc.pending("server.getUsageSummary").is_none());
    // What is held is exact: a refresh asks for no less.
    hub.dispatch("usage.refresh", json!({}));
    hub.mc
        .answer(&hub.engine, "server.refreshUsageRates", Ok(json!({})));
    assert_eq!(last_ask(&hub).get("provisional"), None);
}

#[test]
fn a_window_chosen_keeps_the_one_before_until_it_has_figures() {
    let (hub, _) = rig(&[("a", "A", true), ("b", "B", true)]);
    open(&hub, "cost");
    let spent = |cost| vec![bucket("codex", "gpt", "2026-03-10", 1000, cost)];
    answer(&hub, "a", &[], spent(1.0));
    answer(&hub, "b", &[], spent(1.0));
    hub.dispatch("usage.window", json!({"days": 7}));
    let page = usage(&hub);
    assert_eq!(
        (&page["windowDays"], &page["shownDays"]),
        (&json!(7), &json!(30))
    );
    assert_eq!(page["summary"]["costUsd"], 2.0);
    assert_eq!(page["windowLabel"], "Feb 9 to Mar 10");
    assert_eq!(
        page["waiting"],
        "Reading the past 7 days… The past 30 days stay until then."
    );
    // Gone back to, the one before is the one still shown, read again.
    hub.dispatch("usage.window", json!({"days": 30}));
    let page = usage(&hub);
    assert_eq!(page["waiting"], "");
    assert_eq!(page["summary"]["costUsd"], 2.0);
    assert_eq!(last_ask(&hub)["sinceDay"], "2026-02-09");
    // The window left answers late, and counts no more.
    answer(&hub, "a", &[], spent(9.0));
    answer(&hub, "b", &[], spent(9.0));
    assert_eq!(usage(&hub)["summary"]["costUsd"], 2.0);
    answer(&hub, "a", &[], spent(1.0));
    answer(&hub, "b", &[], spent(1.0));

    // One that fails is waited past; the first with figures replaces it.
    hub.dispatch("usage.window", json!({"days": 7}));
    let refused = || Err(McError::new("boom"));
    hub.mc
        .answer_on(&hub.engine, "a", "server.getUsageSummary", refused());
    assert_eq!(usage(&hub)["shownDays"], 30);
    answer(&hub, "b", &[], spent(0.5));
    let page = usage(&hub);
    assert_eq!(page["shownDays"], 7);
    assert_eq!(page["summary"]["costUsd"], 0.5);
    assert_eq!(page["windowLabel"], "Mar 4 to Mar 10");

    // Nor does it stay when none is to come.
    hub.dispatch("usage.window", json!({"days": 90}));
    for environment in ["a", "b"] {
        hub.mc.answer_on(
            &hub.engine,
            environment,
            "server.getUsageSummary",
            refused(),
        );
    }
    let page = usage(&hub);
    assert_eq!(page["shownDays"], 90);
    assert_eq!(page["summary"], Json::Null);
}

#[test]
fn the_hidden_providers_are_kept_on_this_device() {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join("hub-usage-hidden");
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let launch = || Launch {
        config_dir: Some(dir.clone()),
        ..Launch::default()
    };
    let first = Hub::with(launch());
    first.dispatch("usage.provider", json!({"id": "codex"}));
    let second = Hub::with(launch());
    let hidden = json!([{"id": "codex", "label": "Codex", "shown": false}]);
    assert_eq!(usage(&second)["providers"], hidden);
}
