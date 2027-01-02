//! Settings → Providers (`providerSettings`, ProviderSettingsController.cpp,
//! features/settings/providers-panel.feature and
//! features/providers/provider-setup.feature): one environment's providers in
//! a cluster, their sign-in, versions and instances, the add-provider wizard
//! and the ACP Registry.

use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::{McError, SubId};
use hal_c2_shell::provider::{drivers, instances};
use hal_c2_shell::session::Session;
use ljos::prelude::{Platform, RecordedUrls};
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{
    READ, WRITE, accept_write, answer, count, failure, last, open, reject_write, send_config,
    settle, toasts, writes, written,
};

const SECTION: &str = "/settings/providers";

pub(crate) fn page(hub: &Hub) -> Json {
    hub.published("providerSettings")
}

pub(crate) fn card(hub: &Hub, instance_id: &str) -> Json {
    page(hub)["providers"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|p| p["instanceId"] == instance_id)
        .cloned()
        .unwrap_or_else(|| panic!("no card for {instance_id}"))
}

/// A provider as the environment's `config` lists it: installed, enabled
/// and signed out, signing in from HAL-C2.
pub(crate) fn provider(instance_id: &str, driver: &str) -> Json {
    json!({
        "instanceId": instance_id,
        "driver": driver,
        "enabled": true,
        "installed": true,
        "status": "ready",
        "version": "1.2.3",
        "auth": {"status": "unauthenticated"},
        "setup": {"canAuthenticate": true},
        "models": [
            {"slug": "fast-one", "name": "Fast one"},
            {"slug": "big-one", "name": "Big one"},
        ],
    })
}

/// "Laptop" (this MC's env-1) and "Desk" (env-2, online or not) in a
/// cluster, the Providers section open on Laptop with `providers` listed
/// over `settings`.
pub(crate) fn opened(
    settings: Json,
    providers: Vec<Json>,
    desk_online: bool,
) -> (Hub, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let hub = Hub::with(Launch {
        mc_origin: Some("http://127.0.0.1:3773".into()),
        cache_dir: Some(dir.path().join("cache")),
        config_dir: Some(dir.path().join("config")),
        ..Launch::default()
    });
    hub.mc.set_ready(&hub.engine, true);
    send_config(
        &hub,
        json!({"settings": settings, "providers": providers}),
        1,
    );
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell",
               "mcs": [{"mc": "mc-1",
                        "environment": {"environmentId": "env-1", "label": "Laptop", "capabilities": {}},
                        "online": true, "epoch": "e1", "rev": 1},
                       {"mc": "mc-2",
                        "environment": {"environmentId": "env-2", "label": "Desk", "capabilities": {}},
                        "online": desk_online, "epoch": "e2", "rev": 1}],
               "rows": [["mc-1", "p1", "project",
                         {"id": "p1", "title": "Ljos", "workspaceRoot": "/w/ljos"}]]}),
    );
    open(&hub, SECTION);
    (hub, dir)
}

fn codex_and_claude() -> (Hub, tempfile::TempDir) {
    opened(
        json!({}),
        vec![
            provider("codex", "codex"),
            provider("claudeAgent", "claudeAgent"),
        ],
        true,
    )
}

/// The user agrees to the question asked under `title`.
fn agree(hub: &Hub, title: &str) {
    let question = hub.published("confirmation");
    assert_eq!(question["title"], title);
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    );
}

/// The shape followed for `kind` (`providerAuth`, `providerInstall`) of an
/// instance.
fn shape(hub: &Hub, kind: &str, instance_id: &str) -> Option<(SubId, Json)> {
    hub.mc
        .subscriptions()
        .into_iter()
        .find(|(_, s)| s["type"] == kind && s["instanceId"] == instance_id)
}

/// The environment says where an instance's sign-in stands.
fn auth(hub: &Hub, instance_id: &str, state: Json) {
    let (id, _) = shape(hub, "providerAuth", instance_id).expect("its sign-in is followed");
    hub.mc.frame_to(
        &hub.engine,
        id,
        json!({"t": "providerAuth", "state": state}),
    );
}

fn install(hub: &Hub, instance_id: &str, state: Json) {
    let (id, _) = shape(hub, "providerInstall", instance_id).expect("its runtime is followed");
    hub.mc.frame_to(
        &hub.engine,
        id,
        json!({"t": "providerInstall", "state": state}),
    );
}

fn signed_out(instance_id: &str) -> Json {
    json!({"instanceId": instance_id, "phase": "idle", "methods": [{"id": "browser"}]})
}

fn browser_flow(instance_id: &str) -> Json {
    json!({"instanceId": instance_id, "phase": "waiting", "flowId": "flow-1",
           "methods": [{"id": "browser"}],
           "interaction": {"id": "browser-1", "type": "browser",
                           "url": "https://auth.example/codex", "acceptsCallback": true}})
}

fn terminal_flow(instance_id: &str) -> Json {
    json!({"instanceId": instance_id, "phase": "waiting", "flowId": "flow-1",
           "interaction": {"id": "term-1", "type": "terminal", "output": "Paste the code: "}})
}

/// Answers the confirmation showing.
fn confirm(hub: &Hub, title: &str, accepted: bool) {
    let question = hub.published("confirmation");
    assert_eq!(question["title"], title);
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": accepted}),
    );
}

fn pending_respond(hub: &Hub) -> usize {
    let calls = hub.mc.calls.borrow().len();
    (0..calls)
        .filter(|&i| hub.mc.calls.borrow()[i].1 == "provider.auth.respond" && hub.mc.is_pending(i))
        .count()
}

// ---- The CLI that runs -----------------------------------------------------

#[test]
fn a_provider_names_the_cli_it_runs() {
    let mut codex = provider("codex", "codex");
    codex["binary"] =
        json!({"path": "/usr/bin/codex", "skipped": "/opt/codex: gone. Using /usr/bin/codex."});
    let (hub, _dir) = opened(
        json!({}),
        vec![codex, provider("claudeAgent", "claudeAgent")],
        true,
    );
    assert_eq!(
        card(&hub, "codex")["binary"],
        "Runs /usr/bin/codex\n/opt/codex: gone. Using /usr/bin/codex."
    );
    // An older MC names none.
    assert_eq!(card(&hub, "claudeAgent")["binary"], "");
}

// ---- Environments ----------------------------------------------------------

#[test]
fn the_environments_providers_are_listed_this_machine_first() {
    let (hub, _dir) = codex_and_claude();
    let state = page(&hub);
    assert_eq!(state["open"], true);
    assert_eq!(state["status"], "ready");
    assert_eq!(state["environmentId"], "env-1");
    let environments: Vec<_> = state["environments"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| (e["label"].clone(), e["local"].clone()))
        .collect();
    assert_eq!(
        environments,
        [
            (json!("Laptop"), json!(true)),
            (json!("Desk"), json!(false))
        ]
    );
    let codex = card(&hub, "codex");
    assert_eq!(codex["name"], "Codex");
    assert_eq!(codex["version"], "v1.2.3");
    assert_eq!(codex["headline"], "Not authenticated");
    assert_eq!(codex["modelSummary"], "2 models");
    assert_eq!(codex["custom"], false);
    assert_eq!(card(&hub, "claudeAgent")["name"], "Claude");
    // Each provider that signs in from HAL-C2 has its sign-in followed on the
    // MC serving the environment.
    let (_, followed) = shape(&hub, "providerAuth", "codex").unwrap();
    assert_eq!(followed["mc"], "mc-1");
}

#[test]
fn a_disconnected_environment_asks_to_reconnect_and_lists_once_back() {
    let (hub, _dir) = opened(json!({}), vec![provider("codex", "codex")], false);
    hub.dispatch("providerSettings.environment", json!({"id": "env-2"}));
    let state = page(&hub);
    assert_eq!(state["status"], "offline");
    assert_eq!(
        state["description"],
        "Reconnect this device to set up its provider, or select another device."
    );
    assert_eq!(state["providers"], json!([]));

    hub.dispatch("providerSettings.environment", json!({"id": "env-1"}));
    assert_eq!(page(&hub)["status"], "loading");
    // Followed again, the environment says its config again.
    send_config(
        &hub,
        json!({"settings": {}, "providers": [provider("codex", "codex")]}),
        1,
    );
    assert_eq!(page(&hub)["status"], "ready");
    assert_eq!(page(&hub)["providers"].as_array().unwrap().len(), 1);
}

#[test]
fn nothing_is_followed_once_the_section_is_left() {
    let (hub, _dir) = codex_and_claude();
    assert!(shape(&hub, "providerAuth", "codex").is_some());
    hub.dispatch("settings.navigate", json!({"to": "/settings/cluster"}));
    assert_eq!(page(&hub)["open"], false);
    assert!(shape(&hub, "providerAuth", "codex").is_none());
    assert!(shape(&hub, "providerAuth", "claudeAgent").is_none());
    assert_eq!(page(&hub)["providers"], json!([]));
}

#[test]
fn the_panel_says_when_providers_were_last_checked() {
    let mut codex = provider("codex", "codex");
    codex["checkedAt"] = json!("2026-10-17T10:00:00.000Z");
    let mut claude = provider("claudeAgent", "claudeAgent");
    claude["checkedAt"] = json!("2026-10-17T10:05:00Z");
    let (hub, _dir) = opened(json!({}), vec![codex, claude], true);
    assert_eq!(page(&hub)["checkedAt"], "2026-10-17T10:05:00.000Z");

    hub.dispatch("providerSettings.refresh", json!({}));
    assert_eq!(page(&hub)["refreshing"], true);
    assert_eq!(
        last(&hub, "env-1", "server.refreshProviders"),
        json!({"refreshModels": true, "reloadSecrets": true})
    );
    answer(
        &hub,
        "env-1",
        "server.refreshProviders",
        Err(failure("Timed out")),
    );
    assert_eq!(page(&hub)["refreshing"], false);
    assert!(toasts(&hub).contains(&("Could not refresh providers".into(), "Timed out".into())));
}

// ---- Enabling --------------------------------------------------------------

#[test]
fn turning_a_built_in_off_and_on_saves_its_providers_entry() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch(
        "providerSettings.enable",
        json!({"instanceId": "codex", "enabled": false}),
    );
    assert_eq!(
        written(&hub)["providers"]["codex"],
        json!({"enabled": false})
    );
    accept_write(&hub, 2);

    hub.dispatch(
        "providerSettings.enable",
        json!({"instanceId": "codex", "enabled": true}),
    );
    assert_eq!(
        written(&hub)["providers"]["codex"],
        json!({"enabled": true})
    );
}

#[test]
fn a_failed_save_says_the_provider_settings_could_not_be_saved() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch(
        "providerSettings.enable",
        json!({"instanceId": "codex", "enabled": false}),
    );
    reject_write(&hub, "Disk full");
    assert!(toasts(&hub).contains(&(
        "Could not save provider settings".into(),
        "Disk full".into()
    )));
    assert_eq!(card(&hub, "codex")["enabled"], true);
}

// ---- The wizard ------------------------------------------------------------

#[test]
fn the_wizard_adds_an_instance_named_after_its_label() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    // It lists the registry's agents as it opens.
    assert_eq!(
        last(&hub, "env-1", "server.searchAcpRegistry"),
        json!({"query": ""})
    );
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["steps"], json!(["Provider", "Identity", "Config"]));
    assert_eq!(wizard["driver"], "codex");
    assert!(
        !wizard["drivers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|d| d["id"] == "acpRegistry")
    );

    hub.dispatch(
        "providerSettings.wizardDriver",
        json!({"driver": "claudeAgent"}),
    );
    hub.dispatch("providerSettings.wizardLabel", json!({"label": "Work"}));
    hub.dispatch("providerSettings.wizardStep", json!({"step": 2}));
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["step"], 2);
    assert_eq!(wizard["instanceId"], "claudeAgent_work");
    hub.dispatch(
        "providerSettings.wizardField",
        json!({"key": "homePath", "value": " ~/.claude-work "}),
    );
    hub.dispatch("providerSettings.wizardAccent", json!({"color": "#22AA44"}));
    hub.dispatch("providerSettings.wizardSubmit", json!({}));
    assert_eq!(page(&hub)["wizard"]["saving"], true);
    assert_eq!(
        written(&hub)["providerInstances"]["claudeAgent_work"],
        json!({"driver": "claudeAgent", "enabled": true, "displayName": "Work",
               "accentColor": "#22aa44", "config": {"homePath": "~/.claude-work"}})
    );
    accept_write(&hub, 2);
    assert_eq!(page(&hub)["wizard"], Json::Null);
    assert!(toasts(&hub).contains(&(
        "Provider instance added".into(),
        "Claude instance 'claudeAgent_work' was added.".into()
    )));
    // Until the environment lists it, it shows as being checked.
    let added = card(&hub, "claudeAgent_work");
    assert_eq!(added["pending"], true);
    assert_eq!(added["headline"], "Checking provider status");
    assert_eq!(added["custom"], true);
    assert_eq!(added["accentColor"], "#22aa44");
}

#[test]
fn the_wizard_keeps_a_cleared_persist_field_as_an_empty_value() {
    let mut codex = provider("codex", "codex");
    codex["instanceSettings"] = json!([
        {"key": "homePath", "label": "Home", "type": "text", "clearWhenEmpty": "persist"},
    ]);
    let (hub, _dir) = opened(json!({}), vec![codex], true);

    hub.dispatch("providerSettings.wizardOpen", json!({}));
    hub.dispatch("providerSettings.wizardLabel", json!({"label": "Work"}));
    hub.dispatch("providerSettings.wizardStep", json!({"step": 2}));
    hub.dispatch(
        "providerSettings.wizardField",
        json!({"key": "homePath", "value": "/work"}),
    );
    hub.dispatch(
        "providerSettings.wizardField",
        json!({"key": "homePath", "value": ""}),
    );
    hub.dispatch("providerSettings.wizardSubmit", json!({}));

    assert_eq!(
        written(&hub)["providerInstances"]["codex_work"]["config"],
        json!({"homePath": ""}),
        "a cleared persist field keeps its key, as when editing an instance"
    );
    accept_write(&hub, 2);
}

#[test]
fn a_taken_instance_id_keeps_the_wizard_on_identity() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    hub.dispatch(
        "providerSettings.wizardStep",
        json!({"step": 2, "instanceId": "claudeAgent"}),
    );
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["step"], 1);
    assert_eq!(
        wizard["instanceIdError"],
        "An instance named 'claudeAgent' already exists."
    );
    hub.dispatch("providerSettings.wizardSubmit", json!({}));
    assert_eq!(page(&hub)["wizard"]["step"], 1);
    assert_eq!(writes(&hub), 0);
    // Going back always works, and keeps what was chosen.
    hub.dispatch("providerSettings.wizardStep", json!({"step": 0}));
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["step"], 0);
    assert_eq!(wizard["instanceId"], "claudeAgent");
}

#[test]
fn a_wizard_that_cannot_save_stays_open() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    hub.dispatch("providerSettings.wizardLabel", json!({"label": "Personal"}));
    hub.dispatch("providerSettings.wizardSubmit", json!({}));
    // While it saves nothing in it changes.
    hub.dispatch("providerSettings.wizardLabel", json!({"label": "Other"}));
    reject_write(&hub, "Refused");
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["saving"], false);
    assert_eq!(wizard["label"], "Personal");
    assert!(toasts(&hub).contains(&("Could not add provider instance".into(), "Refused".into())));
}

pub(crate) fn stale() -> McError {
    McError {
        message: "settings changed".into(),
        detail: json!({"_tag": "StaleSettings"}),
    }
}

#[test]
fn another_client_adding_the_same_id_first_is_told_the_name_is_taken() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    hub.dispatch(
        "providerSettings.wizardDriver",
        json!({"driver": "claudeAgent"}),
    );
    hub.dispatch("providerSettings.wizardLabel", json!({"label": "Work"}));
    hub.dispatch("providerSettings.wizardStep", json!({"step": 2}));
    hub.dispatch(
        "providerSettings.wizardField",
        json!({"key": "homePath", "value": "~/.claude-work"}),
    );
    hub.dispatch("providerSettings.wizardSubmit", json!({}));
    assert_eq!(writes(&hub), 1);
    // The phone added claudeAgent_work while this write was on its way.
    let theirs = json!({"driver": "claudeAgent", "enabled": true, "displayName": "Phone"});
    send_config(
        &hub,
        json!({"settings": {"providerInstances": {"claudeAgent_work": theirs}},
               "providers": [provider("codex", "codex"), provider("claudeAgent", "claudeAgent")]}),
        2,
    );
    answer(&hub, "env-1", WRITE, Err(stale()));
    // The add reads again, finds the id taken and writes nothing over it.
    assert_eq!(writes(&hub), 1);
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["saving"], false);
    assert_eq!(wizard["step"], 1);
    assert_eq!(wizard["label"], "Work");
    assert_eq!(wizard["instanceId"], "claudeAgent_work");
    assert_eq!(
        wizard["instanceIdError"],
        "An instance named 'claudeAgent_work' already exists."
    );
    assert_eq!(
        wizard["fields"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["key"] == "homePath")
            .map(|f| f["value"].clone()),
        Some(json!("~/.claude-work"))
    );
    assert!(toasts(&hub).contains(&(
        "Could not add provider instance".into(),
        "An instance named 'claudeAgent_work' already exists. Choose another ID.".into()
    )));
    assert!(
        !toasts(&hub)
            .iter()
            .any(|(title, _)| title == "Provider instance added")
    );
    // Another name goes through.
    hub.dispatch(
        "providerSettings.wizardSubmit",
        json!({"instanceId": "claudeAgent_work2"}),
    );
    let document = written(&hub);
    assert_eq!(document["providerInstances"]["claudeAgent_work"], theirs);
    assert_eq!(
        document["providerInstances"]["claudeAgent_work2"]["config"],
        json!({"homePath": "~/.claude-work"})
    );
    accept_write(&hub, 3);
    assert_eq!(page(&hub)["wizard"], Json::Null);
}

#[test]
fn opening_the_wizard_again_while_it_saves_keeps_that_save() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    hub.dispatch("providerSettings.wizardLabel", json!({"label": "Personal"}));
    hub.dispatch("providerSettings.wizardSubmit", json!({}));
    let saving = page(&hub)["wizard"].clone();
    assert_eq!(saving["saving"], true);
    let reads = count(&hub, READ);
    // The wizard in flight stays: no second one to add the same id again.
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    assert_eq!(page(&hub)["wizard"], saving);
    assert_eq!(count(&hub, READ), reads);
    accept_write(&hub, 2);
    assert_eq!(page(&hub)["wizard"], Json::Null);
    assert!(toasts(&hub).contains(&(
        "Provider instance added".into(),
        "Codex instance 'codex_personal' was added.".into()
    )));
    // Once it is done the wizard opens afresh.
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    assert_eq!(page(&hub)["wizard"]["saving"], false);
    assert_eq!(page(&hub)["wizard"]["step"], 0);
}

// ---- The ACP Registry ------------------------------------------------------

fn registry_agents() -> Json {
    json!({"agents": [
        {"id": "gemini-cli", "name": "Gemini CLI", "description": "Google's Gemini agent",
         "distribution": "npx", "website": "https://geminicli.com",
         "icon": "https://cdn.agentclientprotocol.com/gemini-cli.svg"},
        {"id": "goose", "name": "Goose", "distribution": "binary",
         "repository": "https://github.com/block/goose", "icon": "https://evil.example/goose.svg"},
    ]})
}

#[test]
fn an_agent_from_the_registry_is_prepared_then_named() {
    let (hub, _dir) = codex_and_claude();
    let opened_urls = RecordedUrls::default();
    Platform::of(&hub.engine).set_open_url(Rc::new(opened_urls.clone()));
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    assert_eq!(page(&hub)["wizard"]["registry"]["searching"], true);
    answer(
        &hub,
        "env-1",
        "server.searchAcpRegistry",
        Ok(registry_agents()),
    );
    let registry = &page(&hub)["wizard"]["registry"];
    assert_eq!(registry["searching"], false);
    let agents = registry["agents"].as_array().unwrap();
    assert_eq!(
        agents[0]["iconUrl"],
        "https://cdn.agentclientprotocol.com/gemini-cli.svg"
    );
    assert_eq!(agents[1]["iconUrl"], "");
    assert_eq!(agents[1]["website"], "https://github.com/block/goose");
    assert_eq!(agents[1]["progress"], "Downloading");

    hub.dispatch(
        "providerSettings.registryAbout",
        json!({"agentId": "goose"}),
    );
    assert_eq!(opened_urls.urls(), ["https://github.com/block/goose"]);

    hub.dispatch(
        "providerSettings.registryAdd",
        json!({"agentId": "gemini-cli"}),
    );
    assert_eq!(page(&hub)["wizard"]["registry"]["busy"], true);
    // A search while it prepares waits.
    hub.dispatch("providerSettings.registrySearch", json!({"query": "x"}));
    assert_eq!(count(&hub, "server.searchAcpRegistry"), 1);
    answer(
        &hub,
        "env-1",
        "server.prepareAcpRegistryAgent",
        Ok(json!({"agentId": "gemini-cli", "version": "1.2.3"})),
    );
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["driver"], "acpRegistry");
    assert_eq!(wizard["step"], 1);
    assert_eq!(wizard["steps"], json!(["Provider", "Identity"]));
    assert_eq!(wizard["instanceId"], "acpRegistry_gemini_cli");
    assert_eq!(
        wizard["registry"]["selected"],
        json!({"id": "gemini-cli", "name": "Gemini CLI", "version": "1.2.3"})
    );
    hub.dispatch("providerSettings.wizardSubmit", json!({}));
    assert_eq!(
        written(&hub)["providerInstances"]["acpRegistry_gemini_cli"],
        json!({"driver": "acpRegistry", "enabled": true, "displayName": "Gemini CLI",
               "config": {"agentId": "gemini-cli", "distribution": "auto",
                          "registryIconUrl": "https://cdn.agentclientprotocol.com/gemini-cli.svg"}})
    );
}

#[test]
fn moving_on_from_the_registry_needs_an_agent() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    hub.dispatch("providerSettings.registryManual", json!({"manual": true}));
    assert_eq!(page(&hub)["wizard"]["driver"], "acpRegistry");
    assert_eq!(
        page(&hub)["wizard"]["steps"],
        json!(["Provider", "Identity", "Config"])
    );
    hub.dispatch("providerSettings.registryManual", json!({"manual": false}));
    hub.dispatch("providerSettings.wizardStep", json!({"step": 1}));
    let wizard = &page(&hub)["wizard"];
    assert_eq!(wizard["step"], 0);
    assert_eq!(
        wizard["registry"]["selectionError"],
        "Select an ACP or configure one manually."
    );
}

#[test]
fn deleting_a_registry_instance_cleans_up_its_managed_binary() {
    let settings = json!({"providerInstances": {"acpRegistry_goose": {
        "driver": "acpRegistry", "enabled": true, "displayName": "Goose",
        "config": {"agentId": "goose"}}}});
    let (hub, _dir) = opened(
        settings,
        vec![
            provider("codex", "codex"),
            provider("acpRegistry_goose", "acpRegistry"),
        ],
        true,
    );
    assert_eq!(card(&hub, "acpRegistry_goose")["custom"], true);
    // A built-in's own slot cannot be deleted.
    hub.dispatch("providerSettings.delete", json!({"instanceId": "codex"}));
    assert_eq!(writes(&hub), 0);
    assert_eq!(hub.published("confirmation"), Json::Null);

    hub.dispatch(
        "providerSettings.delete",
        json!({"instanceId": "acpRegistry_goose"}),
    );
    // Its saved settings go only once the user agrees.
    assert_eq!(writes(&hub), 0);
    agree(&hub, "Delete Goose?");
    assert_eq!(written(&hub)["providerInstances"], json!({}));
    accept_write(&hub, 2);
    assert_eq!(
        last(&hub, "env-1", "server.uninstallAcpRegistryManagedBinary"),
        json!({"agentId": "goose"})
    );
    answer(
        &hub,
        "env-1",
        "server.uninstallAcpRegistryManagedBinary",
        Err(failure("Busy")),
    );
    assert!(toasts(&hub).contains(&(
        "Provider deleted, but managed files remain".into(),
        "Busy".into()
    )));
}

// ---- Instances -------------------------------------------------------------

#[test]
fn manifest_fields_build_the_form_and_save() {
    // Grok's entry carries the fields its plugin manifest declares, in an
    // order and wording the static table does not have, plus a hidden one.
    let mut grok = provider("grok", "grok");
    grok["instanceSettings"] = json!([
        {"key": "apiKey", "label": "xAI API key", "type": "secret", "placeholder": "Optional", "clearWhenEmpty": "omit", "order": 1},
        {"key": "binaryPath", "label": "Grok binary", "type": "text", "description": "From the manifest.", "placeholder": "grok", "clearWhenEmpty": "omit", "order": 0},
        {"key": "enabled", "label": "enabled", "type": "boolean", "hidden": true},
    ]);
    let (hub, _dir) = opened(json!({}), vec![grok], true);

    let fields = card(&hub, "grok")["fields"].clone();
    assert_eq!(
        fields.as_array().map(Vec::len),
        Some(2),
        "hidden fields are not shown: {fields}"
    );
    assert_eq!(
        fields[0]["key"], "binaryPath",
        "manifest order wins: {fields}"
    );
    assert_eq!(fields[0]["label"], "Grok binary");
    assert_eq!(fields[0]["description"], "From the manifest.");
    assert_eq!(fields[1]["key"], "apiKey");
    assert_eq!(
        fields[1]["control"], "password",
        "a secret edits as a password"
    );

    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "grok", "key": "binaryPath", "value": "/opt/grok"}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["grok"]["config"]["binaryPath"],
        "/opt/grok"
    );
    accept_write(&hub, 2);
}

#[test]
fn disabled_manifest_options_are_not_offered_or_started_on() {
    let mut grok = provider("grok", "grok");
    grok["instanceSettings"] = json!([
        {"key": "authMethod", "label": "Sign-in method", "type": "choice", "options": [
            {"value": "legacy", "label": "Legacy", "disabled": true},
            {"value": "oauth", "label": "OAuth"},
        ]},
    ]);
    let (hub, _dir) = opened(json!({}), vec![grok], true);

    let fields = card(&hub, "grok")["fields"].clone();
    assert_eq!(
        fields[0]["options"],
        json!([{"value": "oauth", "label": "OAuth"}]),
        "the disabled option is not offered: {fields}"
    );
    assert_eq!(fields[0]["value"], "oauth", "nor started on: {fields}");
}

#[test]
fn a_hidden_only_declaration_shows_no_static_form() {
    // Cursor's bundled declaration hides every field; the static table's
    // Cursor API key field must not reappear in its place.
    let mut cursor = provider("cursor", "cursor");
    cursor["instanceSettings"] = json!([
        {"key": "apiKey", "label": "API key", "type": "secret", "hidden": true},
        {"key": "enabled", "label": "enabled", "type": "boolean", "hidden": true},
    ]);
    let (hub, _dir) = opened(json!({}), vec![cursor], true);

    assert_eq!(card(&hub, "cursor")["fields"], json!([]));
}

/// An instance of `driver` whose entry carries the fields its plugin package
/// declares (`plugins/<id>/plugin.json`), as the MC lists them; the card's
/// fields as (key, control) pairs, and the card. The phone
/// shares this crate, so both show the same fields in the same order.
fn package_form(manifest: &str, driver: &str) -> (Vec<(String, String)>, Json) {
    let manifest: Json = serde_json::from_str(manifest).unwrap();
    assert_eq!(manifest["provider"]["driver"], driver);
    let mut entry = provider(driver, driver);
    entry["instanceSettings"] = manifest["provider"]["instanceSettings"].clone();
    let (hub, _dir) = opened(json!({}), vec![entry], true);
    let card = card(&hub, driver);
    let pairs = card["fields"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|f| (str_of(&f["key"]), str_of(&f["control"])))
        .collect();
    (pairs, card)
}

fn str_of(value: &Json) -> String {
    value.as_str().unwrap_or_default().to_owned()
}

fn pairs(expected: &[(&str, &str)]) -> Vec<(String, String)> {
    expected
        .iter()
        .map(|(key, control)| ((*key).to_owned(), (*control).to_owned()))
        .collect()
}

#[test]
fn antigravitys_package_builds_a_sign_in_choice_and_a_secret_key() {
    let (form, card) = package_form(
        include_str!("../../../../../plugins/antigravity/plugin.json"),
        "antigravity",
    );
    assert_eq!(
        form,
        pairs(&[
            ("authMethod", "select"),
            ("apiKey", "password"),
            ("gcpProject", "text"),
            ("gcpLocation", "text"),
            ("binaryPath", "text"),
        ])
    );
    let choices: Vec<&str> = card["fields"][0]["options"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|o| o["value"].as_str())
        .collect();
    assert_eq!(
        choices,
        [
            "oauth-personal",
            "oauth-business",
            "gemini-api-key",
            "agent-platform"
        ]
    );
    assert_eq!(card["fields"][0]["value"], "oauth-personal");
}

#[test]
fn opencodes_package_keeps_its_server_password_secret() {
    let (form, _card) = package_form(
        include_str!("../../../../../plugins/opencode/plugin.json"),
        "opencode",
    );
    assert_eq!(
        form,
        pairs(&[
            ("binaryPath", "text"),
            ("serverUrl", "text"),
            ("serverPassword", "password"),
        ])
    );
}

#[test]
fn the_acp_registrys_package_keeps_its_distribution_choice_hidden() {
    let (form, _card) = package_form(
        include_str!("../../../../../plugins/acp-registry/plugin.json"),
        "acpRegistry",
    );
    assert_eq!(
        form,
        pairs(&[
            ("agentId", "text"),
            ("commandPath", "text"),
            ("authMethodId", "text"),
        ])
    );
}

#[test]
fn a_visible_boolean_manifest_field_saves_as_a_json_boolean() {
    let mut grok = provider("grok", "grok");
    grok["instanceSettings"] = json!([
        {"key": "telemetry", "label": "Telemetry", "type": "boolean"},
    ]);
    let (hub, _dir) = opened(json!({}), vec![grok], true);

    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "grok", "key": "telemetry", "value": " False "}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["grok"]["config"]["telemetry"],
        json!(false),
        "a boolean field saves as a JSON boolean, the only kind the MC takes"
    );
    accept_write(&hub, 2);
}

#[test]
fn a_visible_number_manifest_field_saves_as_a_json_number() {
    let mut grok = provider("grok", "grok");
    grok["instanceSettings"] = json!([
        {"key": "retries", "label": "Retries", "type": "number"},
        {"key": "binaryPath", "label": "Grok binary", "type": "text"},
    ]);
    let (hub, _dir) = opened(json!({}), vec![grok], true);

    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "grok", "key": "retries", "value": " 3 "}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["grok"]["config"]["retries"],
        json!(3),
        "a number field saves as a JSON number, the only kind the MC takes"
    );
    accept_write(&hub, 2);

    // Words a number cannot take are refused where they were typed, and a
    // text field's "3" stays text.
    let sent = writes(&hub);
    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "grok", "key": "retries", "value": "many"}),
    );
    settle(&hub);
    assert_eq!(writes(&hub), sent);
    let retries = card(&hub, "grok")["fields"][0].clone();
    assert_eq!(retries["value"], "many");
    assert_eq!(retries["error"], "Retries cannot be \"many\".");
    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "grok", "key": "binaryPath", "value": "3"}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["grok"]["config"]["binaryPath"],
        json!("3")
    );
    accept_write(&hub, 3);
    // Clearing the refused one leaves nothing refused.
    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "grok", "key": "retries", "value": ""}),
    );
    assert_eq!(card(&hub, "grok")["fields"][0]["error"], "");
}

#[test]
fn a_value_the_manifest_refuses_is_not_saved_and_says_so() {
    let mut claude = provider("claudeAgent", "claudeAgent");
    claude["instanceSettings"] = json!([{
        "key": "autoCompactWindow", "label": "Auto-compact after", "type": "text",
        "pattern": "^(?:|[1-9][0-9]{5}|1000000)$",
    }]);
    let settings = json!({"providerInstances": {"claudeAgent": {
        "driver": "claudeAgent", "config": {"autoCompactWindow": "300000"},
    }}});
    let (hub, _dir) = opened(settings, vec![claude], true);
    let typed = |value: &str| {
        hub.dispatch(
            "providerSettings.field",
            json!({"instanceId": "claudeAgent", "key": "autoCompactWindow", "value": value}),
        );
        settle(&hub);
        card(&hub, "claudeAgent")["fields"][0].clone()
    };

    let field = typed("300k");
    assert_eq!(field["value"], "300k", "what was typed stays: {field}");
    assert_eq!(field["error"], "Auto-compact after cannot be \"300k\".");
    assert_eq!(writes(&hub), 0);

    let field = typed("400000");
    assert_eq!(field["error"], "", "{field}");
    assert_eq!(
        written(&hub)["providerInstances"]["claudeAgent"]["config"]["autoCompactWindow"],
        "400000"
    );
}

/// What corrects a refused value shows from the edit until the environment's
/// settings hold it, whether the save is answered before those or after, and
/// stays with the reason when it is not saved.
#[test]
fn a_corrected_value_stays_shown_while_it_is_saved() {
    let mut claude = provider("claudeAgent", "claudeAgent");
    claude["instanceSettings"] = json!([{
        "key": "autoCompactWindow", "label": "Auto-compact after", "type": "text",
        "pattern": "^(?:|[1-9][0-9]{5}|1000000)$",
    }]);
    let holds = |value: &str| {
        json!({"providerInstances": {"claudeAgent": {
            "driver": "claudeAgent", "config": {"autoCompactWindow": value},
        }}})
    };
    for pushed_first in [true, false] {
        let (hub, _dir) = opened(holds("300000"), vec![claude.clone()], true);
        let shown = || {
            let field = card(&hub, "claudeAgent")["fields"][0].clone();
            (field["value"].clone(), field["error"].clone())
        };
        let typed = |value: &str| {
            hub.dispatch(
                "providerSettings.field",
                json!({"instanceId": "claudeAgent", "key": "autoCompactWindow", "value": value}),
            )
        };
        let push = |value: &str, version: i64| {
            let config = json!({"settings": holds(value), "providers": [claude.clone()]});
            send_config(&hub, config, version);
        };
        typed("300k");
        typed("400000");
        assert_eq!(shown(), (json!("400000"), json!("")), "before it is saved");
        settle(&hub);
        assert_eq!(shown(), (json!("400000"), json!("")), "while it is saved");
        answer(&hub, "env-1", WRITE, Err(failure("Refused")));
        assert_eq!(
            shown(),
            (json!("400000"), json!("Auto-compact after was not saved."))
        );

        typed("500000");
        settle(&hub);
        if pushed_first {
            push("500000", 2);
        }
        answer(&hub, "env-1", WRITE, Ok(json!({"version": 2})));
        assert_eq!(shown(), (json!("500000"), json!("")), "once it is saved");
        if !pushed_first {
            push("500000", 2);
        }
        // From here the field is the environment's.
        push("600000", 3);
        assert_eq!(shown(), (json!("600000"), json!("")));
    }
}

/// A correction back to what is stored changes nothing, so no settings come.
#[test]
fn a_value_corrected_to_the_stored_one_leaves_the_field_to_the_environment() {
    let mut claude = provider("claudeAgent", "claudeAgent");
    claude["instanceSettings"] = json!([{
        "key": "autoCompactWindow", "label": "Auto-compact after", "type": "text",
        "pattern": "^(?:|[1-9][0-9]{5}|1000000)$",
    }]);
    let holds = |value: &str| {
        json!({"providerInstances": {"claudeAgent": {
            "driver": "claudeAgent", "config": {"autoCompactWindow": value},
        }}})
    };
    let (hub, _dir) = opened(holds("300000"), vec![claude.clone()], true);
    for value in ["300k", "300000"] {
        hub.dispatch(
            "providerSettings.field",
            json!({"instanceId": "claudeAgent", "key": "autoCompactWindow", "value": value}),
        );
    }
    settle(&hub);
    if hub.mc.pending_on("env-1", WRITE).is_some() {
        answer(&hub, "env-1", WRITE, Ok(json!({"version": 1})));
    }
    let config = json!({"settings": holds("600000"), "providers": [claude]});
    send_config(&hub, config, 2);
    assert_eq!(card(&hub, "claudeAgent")["fields"][0]["value"], "600000");
}

#[test]
fn a_switch_put_at_its_default_is_stored_no_longer() {
    let mut grok = provider("grok", "grok");
    grok["instanceSettings"] = json!([
        {"key": "telemetry", "label": "Telemetry", "type": "boolean", "default": true},
    ]);
    let settings = json!({"providerInstances": {"grok": {
        "driver": "grok", "config": {"telemetry": false, "binaryPath": "/opt/grok"},
    }}});
    let (hub, _dir) = opened(settings, vec![grok], true);
    let field = card(&hub, "grok")["fields"][0].clone();
    assert_eq!(
        (&field["control"], &field["value"]),
        (&json!("switch"), &json!("false"))
    );

    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "grok", "key": "telemetry", "value": "true"}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["grok"]["config"],
        json!({"binaryPath": "/opt/grok"})
    );
    accept_write(&hub, 2);
    assert_eq!(card(&hub, "grok")["fields"][0]["value"], "true");
}

/// A provider's manifest may say what form its secret takes; what was typed
/// is masked, so the reason must not show it either.
#[test]
fn a_refused_secret_is_not_shown_in_its_error() {
    let mut opencode = provider("opencode", "opencode");
    opencode["instanceSettings"] = json!([
        {"key": "apiKey", "label": "API key", "type": "secret", "pattern": "^sk-[a-z]+$"},
    ]);
    let (hub, _dir) = opened(json!({}), vec![opencode], true);
    let refused = |field: &Json| {
        assert_eq!(field["control"], "password", "{field}");
        assert_eq!(
            field["error"], "API key is not in the form this provider takes.",
            "the reason must not hold what was typed"
        );
    };
    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "opencode", "key": "apiKey", "value": "ghp-mistyped"}),
    );
    refused(&card(&hub, "opencode")["fields"][0]);
    assert_eq!(writes(&hub), 0);

    hub.dispatch("providerSettings.wizardOpen", json!({}));
    hub.dispatch(
        "providerSettings.wizardDriver",
        json!({"driver": "opencode"}),
    );
    hub.dispatch("providerSettings.wizardLabel", json!({"label": "Work"}));
    hub.dispatch("providerSettings.wizardStep", json!({"step": 2}));
    hub.dispatch(
        "providerSettings.wizardField",
        json!({"key": "apiKey", "value": "ghp-mistyped"}),
    );
    refused(&page(&hub)["wizard"]["fields"][0]);
    hub.dispatch("providerSettings.wizardSubmit", json!({}));
    assert_eq!(writes(&hub), 0);
}

#[test]
fn a_stored_secret_setting_shows_as_stored_and_can_be_cleared() {
    let mut opencode = provider("opencode", "opencode");
    opencode["instanceSettings"] = json!([
        {"key": "serverPassword", "label": "Server password", "type": "secret"},
    ]);
    let settings = json!({"providerInstances": {"opencode": {
        "driver": "opencode",
        "config": {"serverPassword": "••••••", "serverUrl": "http://desk:4096"},
    }}});
    let (hub, _dir) = opened(settings, vec![opencode], true);
    let field = card(&hub, "opencode")["fields"][0].clone();
    assert_eq!(field["stored"], true);
    assert_eq!(field["value"], "", "the seal is no value: {field}");

    hub.dispatch(
        "providerSettings.field",
        json!({"instanceId": "opencode", "key": "serverPassword", "value": ""}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["opencode"]["config"],
        json!({"serverUrl": "http://desk:4096"})
    );
    accept_write(&hub, 2);
    assert_eq!(card(&hub, "opencode")["fields"][0]["stored"], false);
}

#[test]
fn a_saved_number_shows_its_digits_unrounded() {
    let mut grok = provider("grok", "grok");
    grok["instanceSettings"] = json!([
        {"key": "seed", "label": "Seed", "type": "number"},
        {"key": "ratio", "label": "Ratio", "type": "number"},
    ]);
    let settings = json!({"providerInstances": {"grok": {
        "driver": "grok",
        "config": {"seed": 9_007_199_254_740_993_i64, "ratio": 0.25},
    }}});
    let (hub, _dir) = opened(settings, vec![grok], true);

    let fields = card(&hub, "grok")["fields"].clone();
    assert_eq!(
        fields[0]["value"], "9007199254740993",
        "past 2^53: {fields}"
    );
    assert_eq!(fields[1]["value"], "0.25", "{fields}");
}

#[test]
fn renaming_and_an_accent_edit_the_instance() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch(
        "providerSettings.rename",
        json!({"instanceId": "codex", "name": " Personal "}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["codex"],
        json!({"driver": "codex", "displayName": "Personal"})
    );
    accept_write(&hub, 2);
    assert_eq!(card(&hub, "codex")["label"], "Personal");
    assert_eq!(card(&hub, "codex")["resettable"], true);

    hub.dispatch(
        "providerSettings.accent",
        json!({"instanceId": "codex", "color": "#00FF00"}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["codex"]["accentColor"],
        "#00ff00"
    );
    accept_write(&hub, 3);
    // Clearing the accent drops it.
    hub.dispatch(
        "providerSettings.accent",
        json!({"instanceId": "codex", "color": ""}),
    );
    assert!(
        written(&hub)["providerInstances"]["codex"]
            .get("accentColor")
            .is_none()
    );
    accept_write(&hub, 4);

    hub.dispatch("providerSettings.reset", json!({"instanceId": "codex"}));
    agree(&hub, "Reset Personal to its defaults?");
    let reset = written(&hub);
    assert_eq!(reset["providerInstances"], json!({}));
    assert_eq!(reset["providers"], json!({}));
}

#[test]
fn a_variable_is_saved_once_complete_and_kept_as_a_secret() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch(
        "providerSettings.addVariable",
        json!({"instanceId": "codex"}),
    );
    assert_eq!(
        card(&hub, "codex")["variables"].as_array().unwrap().len(),
        1
    );
    // A name the environment cannot use is not saved.
    hub.dispatch(
        "providerSettings.variable",
        json!({"instanceId": "codex", "index": 0, "name": "1BAD"}),
    );
    assert_eq!(card(&hub, "codex")["variables"][0]["invalid"], true);
    assert_eq!(writes(&hub), 0);

    hub.dispatch(
        "providerSettings.variable",
        json!({"instanceId": "codex", "index": 0, "name": "API_TOKEN"}),
    );
    hub.dispatch(
        "providerSettings.variable",
        json!({"instanceId": "codex", "index": 0, "value": "s3cret"}),
    );
    // Each complete edit is saved, one after the other; the last one carries
    // the value.
    accept_write(&hub, 2);
    assert_eq!(
        written(&hub)["providerInstances"]["codex"]["environment"],
        json!([{"name": "API_TOKEN", "value": "s3cret", "sensitive": true}])
    );
    // The environment keeps it as a secret.
    let mut settings = written(&hub);
    settings["providerInstances"]["codex"]["environment"] =
        json!([{"name": "API_TOKEN", "value": "", "sensitive": true, "valueRedacted": true}]);
    while hub.mc.pending_on("env-1", WRITE).is_some() {
        answer(&hub, "env-1", WRITE, Ok(json!({"version": 9})));
    }
    send_config(
        &hub,
        json!({"settings": settings, "providers": [provider("codex", "codex"), provider("claudeAgent", "claudeAgent")]}),
        9,
    );
    let row = &card(&hub, "codex")["variables"][0];
    assert_eq!(row["redacted"], true);
    assert_eq!(row["value"], "");
    assert_eq!(
        row["placeholder"],
        "Stored secret, enter a new value to replace"
    );

    // Renamed, it asks for its value again and is not saved until it has it.
    let sent = writes(&hub);
    hub.dispatch(
        "providerSettings.variable",
        json!({"instanceId": "codex", "index": 0, "name": "OTHER_TOKEN"}),
    );
    settle(&hub);
    let row = card(&hub, "codex")["variables"][0].clone();
    assert_eq!(row["redacted"], false);
    assert_eq!(
        row["notice"],
        "Enter a new value to rename it or make it plain text."
    );
    if writes(&hub) > sent {
        assert_eq!(
            written(&hub)["providerInstances"]["codex"]["environment"],
            json!([{"name": "API_TOKEN", "value": "", "sensitive": true, "valueRedacted": true}])
        );
        accept_write(&hub, 10);
    }

    hub.dispatch(
        "providerSettings.removeVariable",
        json!({"instanceId": "codex", "index": 0}),
    );
    assert!(
        written(&hub)["providerInstances"]["codex"]
            .get("environment")
            .is_none()
    );
}

/// Codex holding the stored secret API_KEY.
fn codex_with_a_secret() -> (Hub, tempfile::TempDir) {
    opened(
        json!({"providerInstances": {"codex": {
            "driver": "codex",
            "environment": [{"name": "API_KEY", "value": "", "sensitive": true, "valueRedacted": true}],
        }}}),
        vec![provider("codex", "codex")],
        true,
    )
}

/// The names in Codex's variable rows.
fn variable_names(hub: &Hub) -> Vec<String> {
    card(hub, "codex")["variables"]
        .as_array()
        .unwrap()
        .iter()
        .map(|row| row["name"].as_str().unwrap_or_default().to_owned())
        .collect()
}

fn row(hub: &Hub, index: usize, edit: Json) {
    let mut payload = json!({"instanceId": "codex", "index": index});
    for (key, value) in edit.as_object().unwrap() {
        payload[key] = value.clone();
    }
    hub.dispatch("providerSettings.variable", payload);
    settle(hub);
}

#[test]
fn a_stored_secret_changes_name_only_with_a_new_value() {
    let (hub, _dir) = codex_with_a_secret();
    row(&hub, 0, json!({"name": "OPENAI_KEY"}));
    for (_, method, payload) in hub.mc.calls.borrow().iter() {
        if method == WRITE {
            assert_eq!(
                payload["settings"]["providerInstances"]["codex"]["environment"][0]["name"],
                "API_KEY"
            );
        }
    }
    // Its old name back, it is the stored secret again.
    row(&hub, 0, json!({"name": "API_KEY"}));
    let shown = card(&hub, "codex")["variables"][0].clone();
    assert_eq!(
        (&shown["redacted"], &shown["notice"]),
        (&json!(true), &json!(""))
    );

    row(&hub, 0, json!({"name": "OPENAI_KEY", "value": "sk-new"}));
    assert_eq!(
        written(&hub)["providerInstances"]["codex"]["environment"],
        json!([{"name": "OPENAI_KEY", "value": "sk-new", "sensitive": true}])
    );
}

#[test]
fn another_clients_variable_joins_the_rows_being_edited() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch(
        "providerSettings.addVariable",
        json!({"instanceId": "codex"}),
    );
    row(&hub, 0, json!({"name": "1BAD"}));
    let listed = || json!([provider("codex", "codex")]);
    let theirs = json!({"providerInstances": {"codex": {
        "driver": "codex",
        "environment": [{"name": "THEIRS", "value": "1", "sensitive": false}],
    }}});
    send_config(&hub, json!({"settings": theirs, "providers": listed()}), 2);
    let names = || variable_names(&hub);
    assert_eq!(names(), ["1BAD", "THEIRS"], "the half-typed row stays");

    // Once it is complete both are saved.
    row(&hub, 0, json!({"name": "MINE", "value": "2"}));
    let saved = written(&hub)["providerInstances"]["codex"]["environment"].clone();
    let saved: Vec<&Json> = saved
        .as_array()
        .unwrap()
        .iter()
        .map(|v| &v["name"])
        .collect();
    assert_eq!(saved, ["MINE", "THEIRS"]);

    // One removed here is not taken for another client's.
    hub.dispatch(
        "providerSettings.removeVariable",
        json!({"instanceId": "codex", "index": 1}),
    );
    assert_eq!(names(), ["MINE"]);
}

/// The MC may answer a save before it sends the settings saved: the rows stay
/// as edited until those come, and follow them after.
#[test]
fn a_saved_variable_stays_until_the_settings_with_it_come() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch(
        "providerSettings.addVariable",
        json!({"instanceId": "codex"}),
    );
    row(&hub, 0, json!({"name": "MINE"}));
    let settings = written(&hub);
    answer(&hub, "env-1", WRITE, Ok(json!({"version": 2})));
    assert_eq!(variable_names(&hub), ["MINE"]);

    let sent = |settings: &Json, version| {
        send_config(
            &hub,
            json!({"settings": settings, "providers": [provider("codex", "codex")]}),
            version,
        );
    };
    sent(&settings, 2);
    assert_eq!(variable_names(&hub), ["MINE"]);
    // Another client's change to it shows: the row is the environment's again.
    let mut theirs = settings.clone();
    theirs["providerInstances"]["codex"]["environment"] = json!([]);
    sent(&theirs, 3);
    assert_eq!(variable_names(&hub), Vec::<String>::new());

    // One removed does not come back meanwhile either.
    sent(&settings, 4);
    hub.dispatch(
        "providerSettings.removeVariable",
        json!({"instanceId": "codex", "index": 0}),
    );
    settle(&hub);
    answer(&hub, "env-1", WRITE, Ok(json!({"version": 5})));
    assert_eq!(variable_names(&hub), Vec::<String>::new());
}

/// Codex's variables as another client left them, or as a save did.
fn hear_variables(hub: &Hub, environment: Json, version: i64) {
    let settings = json!({"providerInstances": {"codex": {
        "driver": "codex", "environment": environment,
    }}});
    send_config(
        hub,
        json!({"settings": settings, "providers": [provider("codex", "codex")]}),
        version,
    );
}

fn stored_secret() -> Json {
    json!({"name": "API_KEY", "value": "", "sensitive": true, "valueRedacted": true})
}

/// The variables the last write sent.
fn sent_variables(hub: &Hub) -> Json {
    written(hub)["providerInstances"]["codex"]["environment"].clone()
}

/// A save refused as stale reads the settings and writes again. A newer one
/// made meanwhile waits for it, so the older rows do not end over it.
#[test]
fn a_save_tried_again_is_followed_by_the_newer_one() {
    let (hub, _dir) = opened(json!({}), vec![provider("codex", "codex")], true);
    hub.dispatch(
        "providerSettings.addVariable",
        json!({"instanceId": "codex"}),
    );
    row(&hub, 0, json!({"name": "MINE", "value": "old"}));
    let sent = writes(&hub);
    // Another client saves, so the write is stale.
    let theirs = json!([{"name": "THEIRS", "value": "1", "sensitive": false}]);
    hear_variables(&hub, theirs.clone(), 2);
    row(&hub, 0, json!({"value": "new"}));
    assert_eq!(writes(&hub), sent, "the newer save waits");

    answer(&hub, "env-1", WRITE, Err(stale()));
    let again = sent_variables(&hub);
    assert_eq!((&again[0]["value"], &again[1]), (&json!("old"), &theirs[0]));
    accept_write(&hub, 3);
    let newer = sent_variables(&hub);
    assert_eq!((&newer[0]["value"], &newer[1]), (&json!("new"), &theirs[0]));
    accept_write(&hub, 4);
    assert_eq!(sent_variables(&hub), newer, "the older rows do not follow");
    assert_eq!(hub.mc.pending_on("env-1", WRITE), None);
}

/// A stored secret looks the same under a new value, so no settings come to
/// say it is saved: the page lets go of what was typed all the same.
#[test]
fn a_stored_secrets_new_value_leaves_the_page_once_saved() {
    let (hub, _dir) = codex_with_a_secret();
    row(&hub, 0, json!({"value": "sk-new"}));
    assert_eq!(sent_variables(&hub)[0]["value"], "sk-new");
    answer(&hub, "env-1", WRITE, Ok(json!({"version": 2})));
    hear_variables(&hub, json!([stored_secret()]), 2);
    let shown = card(&hub, "codex")["variables"][0].clone();
    assert_eq!(
        (&shown["value"], &shown["redacted"]),
        (&json!(""), &json!(true))
    );
}

/// A variable another client removes and adds again is not one removed here.
#[test]
fn a_variable_another_client_adds_again_stays() {
    let theirs = json!([{"name": "THEIRS", "value": "1", "sensitive": false}]);
    let settings = json!({"providerInstances": {"codex": {
        "driver": "codex", "environment": theirs,
    }}});
    let (hub, _dir) = opened(settings, vec![provider("codex", "codex")], true);
    let add = || {
        hub.dispatch(
            "providerSettings.addVariable",
            json!({"instanceId": "codex"}),
        )
    };
    add();
    hear_variables(&hub, json!([]), 2);
    add();
    hear_variables(&hub, theirs.clone(), 3);
    assert_eq!(variable_names(&hub), ["", "", "THEIRS"]);
    row(&hub, 0, json!({"name": "MINE", "value": "2"}));
    assert_eq!(sent_variables(&hub)[1], theirs[0]);
}

/// A renamed secret that waits for its value is not saved, so a variable
/// another client gives that name is not replaced by it.
#[test]
fn a_secret_waiting_for_a_value_does_not_hide_another_clients_variable() {
    let (hub, _dir) = codex_with_a_secret();
    row(&hub, 0, json!({"name": "NEW_KEY"}));
    let theirs = json!({"name": "NEW_KEY", "value": "1", "sensitive": false});
    hear_variables(&hub, json!([stored_secret(), theirs]), 2);
    assert_eq!(variable_names(&hub), ["NEW_KEY", "NEW_KEY"]);
    hub.dispatch(
        "providerSettings.addVariable",
        json!({"instanceId": "codex"}),
    );
    row(&hub, 2, json!({"name": "MINE", "value": "2"}));
    let sent = sent_variables(&hub);
    assert_eq!((&sent[0], &sent[1]), (&stored_secret(), &theirs));

    // With its value the row is the variable of that name, and the only one.
    row(&hub, 0, json!({"value": "sk-new"}));
    assert_eq!(variable_names(&hub), ["NEW_KEY", "MINE"]);
    answer(&hub, "env-1", WRITE, Ok(json!({"version": 3})));
    hear_variables(&hub, sent, 3);
    assert_eq!(
        sent_variables(&hub),
        json!([
            {"name": "NEW_KEY", "value": "sk-new", "sensitive": true},
            {"name": "MINE", "value": "2", "sensitive": true},
        ])
    );
}

/// A renamed secret waits for its value while the user enters a variable of
/// its old name: that one takes the secret's place, and one is saved.
#[test]
fn a_variable_of_a_waiting_secrets_name_takes_its_place() {
    let (hub, _dir) = codex_with_a_secret();
    row(&hub, 0, json!({"name": "NEW_KEY"}));
    hub.dispatch(
        "providerSettings.addVariable",
        json!({"instanceId": "codex"}),
    );
    row(&hub, 1, json!({"name": "API_KEY", "value": "sk-new"}));
    assert_eq!(variable_names(&hub), ["NEW_KEY", "API_KEY"]);
    assert_eq!(
        sent_variables(&hub),
        json!([{"name": "API_KEY", "value": "sk-new", "sensitive": true}])
    );
}

/// The secret a renamed row waits to replace is gone, or a plain variable or
/// a reference by now: one of that name is another client's, and stays.
#[test]
fn a_waiting_row_lets_go_of_a_secret_another_client_replaced() {
    let plain = json!({"name": "API_KEY", "value": "theirs", "sensitive": false});
    let vault = json!({"name": "API_KEY", "value": "", "sensitive": true,
                       "secret": {"provider": "vault", "reference": "theirs"}});
    for heard in [
        vec![json!([]), json!([stored_secret()])],
        vec![json!([plain])],
        vec![json!([vault])],
    ] {
        let (hub, _dir) = codex_with_a_secret();
        row(&hub, 0, json!({"name": "NEW_KEY"}));
        let mut version = 1;
        for environment in &heard {
            version += 1;
            hear_variables(&hub, environment.clone(), version);
        }
        assert_eq!(variable_names(&hub), ["NEW_KEY", "API_KEY"], "{heard:?}");
        assert_ne!(card(&hub, "codex")["variables"][0]["notice"], "");
        row(&hub, 0, json!({"value": "sk-new"}));
        assert_eq!(
            sent_variables(&hub),
            json!([
                {"name": "NEW_KEY", "value": "sk-new", "sensitive": true},
                heard.last().unwrap()[0],
            ])
        );
    }
}

/// The page tells the rows apart by id: a row keeps its own as it is renamed
/// and saved, and no other variable gets it.
#[test]
fn a_variables_row_keeps_its_id_whatever_it_is_called() {
    let theirs = |name: &str| json!({"name": name, "value": "1", "sensitive": false});
    let settings = json!({"providerInstances": {"codex": {
        "driver": "codex", "environment": [theirs("ONE"), theirs("TWO")],
    }}});
    let (hub, _dir) = opened(settings, vec![provider("codex", "codex")], true);
    let ids = || -> Vec<(String, u64)> {
        let card = card(&hub, "codex");
        let rows = card["variables"].as_array().unwrap();
        rows.iter()
            .map(|r| {
                (
                    r["name"].as_str().unwrap().into(),
                    r["id"].as_u64().unwrap(),
                )
            })
            .collect()
    };
    let before = ids();
    assert_ne!(before[0].1, before[1].1);

    row(&hub, 0, json!({"name": "RENAMED"}));
    assert_eq!(ids()[0], ("RENAMED".to_owned(), before[0].1));
    let saved = sent_variables(&hub);
    assert_eq!(saved[0], theirs("RENAMED"), "the id is the page's own");
    accept_write(&hub, 2);
    assert_eq!(
        ids(),
        [("RENAMED".to_owned(), before[0].1), before[1].clone()]
    );

    // Another client puts one of the old name first.
    hear_variables(
        &hub,
        json!([theirs("ONE"), theirs("TWO"), theirs("RENAMED")]),
        3,
    );
    let after = ids();
    assert!(!before.iter().any(|(_, id)| *id == after[0].1), "{after:?}");
    assert_eq!(after[1], before[1]);
    assert_eq!(after[2], ("RENAMED".to_owned(), before[0].1));
}

/// Given its own name back, a stored secret is the environment's again: one
/// another client removed meanwhile is not saved as an empty variable.
#[test]
fn a_stored_secret_another_client_removed_is_not_saved_empty() {
    let (hub, _dir) = codex_with_a_secret();
    row(&hub, 0, json!({"name": "NEW_KEY"}));
    row(&hub, 0, json!({"name": "API_KEY"}));
    hear_variables(&hub, json!([]), 2);
    assert_eq!(variable_names(&hub), Vec::<String>::new());
    hub.dispatch(
        "providerSettings.addVariable",
        json!({"instanceId": "codex"}),
    );
    row(&hub, 0, json!({"name": "MINE", "value": "2"}));
    assert_eq!(
        sent_variables(&hub),
        json!([{"name": "MINE", "value": "2", "sensitive": true}])
    );
}

/// Asking for a value again is for a row that points at a secret provider;
/// a stored secret keeps its own.
#[test]
fn a_stored_secret_is_not_emptied_by_asking_for_a_value() {
    let (hub, _dir) = codex_with_a_secret();
    row(&hub, 0, json!({"secret": null}));
    assert_eq!(writes(&hub), 0);
    assert_eq!(card(&hub, "codex")["variables"][0]["redacted"], true);
}

/// A desktop paired with nothing has nothing to wait for; one whose
/// connection has yet to say what it has does.
#[test]
fn no_environment_reads_as_loading_only_while_one_may_come() {
    let hub = Hub::new();
    open(&hub, SECTION);
    assert_eq!(page(&hub)["status"], "none");
    // Paired since, its MC's snapshot on its way.
    hal_c2_shell::open(
        &hub.engine,
        &Session {
            origin: "http://127.0.0.1:1".into(),
            token: "session".into(),
            ..Session::default()
        },
    )
    .expect("the MC opens");
    hub.advance(0);
    hub.mc.set_ready(&hub.engine, true);
    // The scripted MC tells no status of its own: the panel reads it as it opens.
    open(&hub, "/settings/general");
    open(&hub, SECTION);
    assert_eq!(page(&hub)["status"], "loading");
}

#[test]
fn the_providers_of_another_environment_show_when_the_chosen_ones_go() {
    let (hub, _dir) = codex_and_claude();
    hub.dispatch("providerSettings.environment", json!({"id": "env-2"}));
    assert_eq!(page(&hub)["environmentId"], "env-2");
    let gone = |mc: &str| {
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell.mc", "mc": mc, "online": false, "removed": true}),
        );
    };
    gone("mc-2");
    assert_eq!(page(&hub)["environmentId"], "env-1");
}

#[test]
fn cursors_api_key_takes_the_place_of_browser_sign_in() {
    let (hub, _dir) = opened(json!({}), vec![provider("cursor", "cursor")], true);
    auth(&hub, "cursor", signed_out("cursor"));
    assert_eq!(card(&hub, "cursor")["account"]["canSignIn"], true);
    assert_eq!(card(&hub, "cursor")["secrets"][0]["stored"], false);

    hub.dispatch(
        "providerSettings.secret",
        json!({"instanceId": "cursor", "name": "CURSOR_API_KEY", "value": " key-1 "}),
    );
    assert_eq!(
        written(&hub)["providerInstances"]["cursor"]["environment"],
        json!([{"name": "CURSOR_API_KEY", "value": "key-1", "sensitive": true}])
    );
    accept_write(&hub, 2);
    let account = &card(&hub, "cursor")["account"];
    assert_eq!(
        account["description"],
        "Using CURSOR_API_KEY. Remove it from this provider's environment to use browser sign-in."
    );
    assert_eq!(account["canSignIn"], false);

    hub.dispatch(
        "providerSettings.secret",
        json!({"instanceId": "cursor", "name": "CURSOR_API_KEY", "value": ""}),
    );
    accept_write(&hub, 3);
    assert_eq!(card(&hub, "cursor")["account"]["canSignIn"], true);
}

#[test]
fn custom_models_are_added_and_antigravity_takes_none() {
    let (hub, _dir) = opened(
        json!({}),
        vec![
            provider("codex", "codex"),
            provider("antigravity", "antigravity"),
        ],
        true,
    );
    assert_eq!(card(&hub, "antigravity")["takesModels"], false);
    assert_eq!(card(&hub, "codex")["takesModels"], true);
    hub.dispatch(
        "providerSettings.addModel",
        json!({"instanceId": "codex", "slug": "my-model"}),
    );
    let models = &written(&hub)["providerInstances"]["codex"]["config"]["customModels"];
    // A model added by its slug alone is stored as that slug.
    assert_eq!(models, &json!(["my-model"]));
    accept_write(&hub, 2);
    assert_eq!(card(&hub, "codex")["customModels"][0]["slug"], "my-model");
    // One already offered is refused.
    hub.dispatch(
        "providerSettings.addModel",
        json!({"instanceId": "codex", "slug": "fast-one"}),
    );
    assert_ne!(card(&hub, "codex")["modelError"], "");
    assert_eq!(writes(&hub), 1);
}

// ---- This device's models --------------------------------------------------

#[test]
fn hiding_and_moving_models_is_this_devices_own() {
    let (hub, _dir) = codex_and_claude();
    let slugs = || -> Vec<String> {
        card(&hub, "codex")["models"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["slug"].as_str().unwrap().to_owned())
            .collect()
    };
    let before = slugs();
    let last = before.last().unwrap().clone();
    hub.dispatch(
        "providerSettings.modelMove",
        json!({"instanceId": "codex", "slug": last, "by": -1}),
    );
    let moved = slugs();
    assert_eq!(moved, [last.clone(), before[0].clone()]);

    // A hidden model goes below the offered ones, and neither passes the other.
    hub.dispatch(
        "providerSettings.modelHidden",
        json!({"instanceId": "codex", "slug": last, "hidden": true}),
    );
    assert_eq!(card(&hub, "codex")["modelSummary"], "2 models · 1 hidden");
    assert_eq!(slugs(), before);
    hub.dispatch(
        "providerSettings.modelMove",
        json!({"instanceId": "codex", "slug": last, "by": -1}),
    );
    assert_eq!(slugs(), before);
    hub.dispatch(
        "providerSettings.modelsHidden",
        json!({"instanceId": "codex", "hidden": false}),
    );
    assert_eq!(card(&hub, "codex")["modelSummary"], "2 models");
    assert_eq!(slugs(), moved);
    assert_eq!(writes(&hub), 0);

    hub.dispatch(
        "providerSettings.filterModels",
        json!({"instanceId": "codex", "query": "fast"}),
    );
    let codex = card(&hub, "codex");
    assert_eq!(codex["modelFilter"], "fast");
    assert_eq!(slugs(), ["fast-one"]);
}

// ---- Health and hubs -------------------------------------------------------

#[test]
fn the_health_interval_saves_and_resets() {
    let (hub, _dir) = codex_and_claude();
    let health = &page(&hub)["health"];
    assert_eq!(health["step"], 30);
    let preset = health["defaultSeconds"].clone();
    assert_eq!(health["seconds"], preset);
    hub.dispatch("providerSettings.healthInterval", json!({"seconds": 120}));
    let saved = written(&hub);
    accept_write(&hub, 2);
    assert_eq!(page(&hub)["health"]["seconds"], 120, "{saved}");
    hub.dispatch("providerSettings.resetHealthInterval", json!({}));
    accept_write(&hub, 3);
    assert_eq!(page(&hub)["health"]["seconds"], preset);
}

// ---- Sign-in ---------------------------------------------------------------

#[test]
fn signing_in_from_the_browser_and_cancelling() {
    let (hub, _dir) = codex_and_claude();
    // Unknown until the environment says.
    assert_eq!(card(&hub, "codex")["account"]["canSignIn"], false);
    auth(&hub, "codex", signed_out("codex"));
    let account = &card(&hub, "codex")["account"];
    assert_eq!(account["canSignIn"], true);
    assert_eq!(account["description"], "Sign in on Laptop.");

    hub.dispatch(
        "providerSettings.signIn",
        json!({"instanceId": "codex", "methodId": "nope"}),
    );
    // A method the environment does not offer is the default.
    assert_eq!(
        last(&hub, "env-1", "provider.auth.start"),
        json!({"instanceId": "codex"})
    );
    assert_eq!(card(&hub, "codex")["account"]["canSignIn"], false);
    // One sign-in call at a time.
    hub.dispatch("providerSettings.signIn", json!({"instanceId": "codex"}));
    assert_eq!(count(&hub, "provider.auth.start"), 1);
    answer(&hub, "env-1", "provider.auth.start", Ok(json!({})));
    auth(&hub, "codex", browser_flow("codex"));
    let account = &card(&hub, "codex")["account"];
    assert_eq!(account["description"], "Finish signing in in your browser.");
    assert_eq!(account["url"], "https://auth.example/codex");
    assert_eq!(account["canCancel"], true);
    assert_eq!(account["acceptsCallback"], true);

    hub.dispatch(
        "providerSettings.signInCallback",
        json!({"instanceId": "codex", "url": " http://localhost:1455/cb?code=1 "}),
    );
    assert_eq!(
        last(&hub, "env-1", "provider.auth.complete"),
        json!({"instanceId": "codex", "flowId": "flow-1",
               "callbackUrl": "http://localhost:1455/cb?code=1"})
    );
    answer(
        &hub,
        "env-1",
        "provider.auth.complete",
        Err(failure("Bad code")),
    );
    assert_eq!(card(&hub, "codex")["account"]["error"], "Bad code");

    hub.dispatch(
        "providerSettings.cancelSignIn",
        json!({"instanceId": "codex"}),
    );
    assert_eq!(
        last(&hub, "env-1", "provider.auth.cancel"),
        json!({"instanceId": "codex", "flowId": "flow-1"})
    );
}

#[test]
fn a_sign_in_answered_after_the_user_moved_on_is_ignored() {
    let (hub, _dir) = codex_and_claude();
    auth(&hub, "codex", signed_out("codex"));
    hub.dispatch("providerSettings.signIn", json!({"instanceId": "codex"}));
    hub.dispatch("providerSettings.environment", json!({"id": "env-2"}));
    hub.dispatch("providerSettings.environment", json!({"id": "env-1"}));
    send_config(
        &hub,
        json!({"settings": {}, "providers": [provider("codex", "codex"), provider("claudeAgent", "claudeAgent")]}),
        1,
    );
    auth(&hub, "codex", signed_out("codex"));
    hub.dispatch("providerSettings.signIn", json!({"instanceId": "codex"}));
    assert_eq!(count(&hub, "provider.auth.start"), 2);
    answer(&hub, "env-1", "provider.auth.start", Err(failure("Stale")));
    // The first answer belongs to the earlier visit: the second still waits.
    let account = &card(&hub, "codex")["account"];
    assert_eq!(account["error"], "");
    assert_eq!(account["canSignIn"], false);
}

#[test]
fn terminal_keystrokes_go_one_request_at_a_time_in_order() {
    let (hub, _dir) = codex_and_claude();
    auth(&hub, "codex", terminal_flow("codex"));
    let terminal = &card(&hub, "codex")["account"]["terminal"];
    assert_eq!(terminal["key"], "flow-1:term-1");
    assert_eq!(terminal["output"], "Paste the code: ");
    assert_eq!(terminal["offset"], 16.0);

    let long: String = "x".repeat(5000);
    hub.dispatch(
        "providerSettings.signInTerminal",
        json!({"instanceId": "codex", "data": long, "columns": 80, "rows": 24}),
    );
    hub.dispatch(
        "providerSettings.signInTerminal",
        json!({"instanceId": "codex", "data": "\r"}),
    );
    assert_eq!(pending_respond(&hub), 1);
    let first = last(&hub, "env-1", "provider.auth.respond");
    assert_eq!(first["flowId"], "flow-1");
    assert_eq!(first["interactionId"], "term-1");
    assert_eq!(first["response"]["size"], json!({"cols": 80, "rows": 24}));
    assert_eq!(first["response"]["data"].as_str().unwrap().len(), 4096);
    answer(&hub, "env-1", "provider.auth.respond", Ok(json!({})));
    assert_eq!(
        last(&hub, "env-1", "provider.auth.respond")["response"]["data"]
            .as_str()
            .unwrap()
            .len(),
        904
    );
    answer(&hub, "env-1", "provider.auth.respond", Ok(json!({})));
    assert_eq!(
        last(&hub, "env-1", "provider.auth.respond")["response"],
        json!({"type": "terminal", "data": "\r"})
    );
    // A terminal gone drops what was still queued.
    hub.dispatch(
        "providerSettings.signInTerminal",
        json!({"instanceId": "codex", "data": "a"}),
    );
    answer(&hub, "env-1", "provider.auth.respond", Ok(json!({})));
    answer(&hub, "env-1", "provider.auth.respond", Err(failure("gone")));
    assert_eq!(
        card(&hub, "codex")["account"]["error"],
        "The provider sign-in terminal is no longer available."
    );
    assert_eq!(pending_respond(&hub), 0);
}

/// Opens nothing, as where no browser is set up.
struct NoBrowser;

impl ljos::prelude::OpenUrlService for NoBrowser {
    fn open(&self, _url: &str) -> bool {
        false
    }
}

struct ABrowser;

impl ljos::prelude::OpenUrlService for ABrowser {
    fn open(&self, _url: &str) -> bool {
        true
    }
}

#[test]
fn a_callback_from_an_earlier_sign_in_is_not_sent() {
    let (hub, _dir) = codex_and_claude();
    auth(&hub, "codex", browser_flow("codex"));
    assert_eq!(card(&hub, "codex")["account"]["flowId"], "flow-1");
    let (followed, _) = shape(&hub, "providerAuth", "codex").unwrap();
    let paste = |flow_id: &str| {
        hub.dispatch(
            "providerSettings.signInCallback",
            json!({"instanceId": "codex", "url": "http://localhost:1455/cb", "flowId": flow_id}),
        );
    };
    paste("flow-0");
    assert_eq!(count(&hub, "provider.auth.complete"), 0);
    assert_eq!(
        card(&hub, "codex")["account"]["error"],
        "That address belongs to an earlier sign-in. Finish the current one."
    );
    // The environment is asked where the sign-in stands, once.
    let (again, _) = shape(&hub, "providerAuth", "codex").unwrap();
    assert_ne!(again, followed);
    auth(&hub, "codex", browser_flow("codex"));
    paste("flow-1");
    assert_eq!(
        last(&hub, "env-1", "provider.auth.complete")["flowId"],
        "flow-1"
    );
}

#[test]
fn a_callback_after_the_sign_in_ended_says_to_start_a_new_one() {
    let mut ended = browser_flow("codex");
    ended["phase"] = json!("failed");
    for state in [signed_out("codex"), ended] {
        let (hub, _dir) = codex_and_claude();
        auth(&hub, "codex", browser_flow("codex"));
        auth(&hub, "codex", state);
        hub.dispatch(
            "providerSettings.signInCallback",
            json!({"instanceId": "codex", "url": "http://localhost:1455/cb", "flowId": "flow-1"}),
        );
        assert_eq!(count(&hub, "provider.auth.complete"), 0);
        assert_eq!(
            card(&hub, "codex")["account"]["error"],
            "That sign-in is over. Start a new one."
        );
    }
}

#[test]
fn a_sign_in_page_that_does_not_open_says_how_to_reach_it() {
    let (hub, _dir) = codex_and_claude();
    Platform::of(&hub.engine).set_open_url(Rc::new(NoBrowser));
    auth(&hub, "codex", browser_flow("codex"));
    hub.dispatch(
        "providerSettings.openSignIn",
        json!({"instanceId": "codex"}),
    );
    assert_eq!(
        card(&hub, "codex")["account"]["error"],
        "Could not open the sign-in page. Copy the sign-in link and open it in a browser."
    );
    hub.dispatch(
        "providerSettings.copySignInLink",
        json!({"instanceId": "codex"}),
    );
    assert_eq!(card(&hub, "codex")["account"]["error"], "");
}

/// The reason the last try failed goes with the next one, for a page the MC
/// opens once the user agrees too.
#[test]
fn a_sign_in_page_opened_at_last_says_nothing_of_the_failure() {
    let (hub, _dir) = codex_and_claude();
    let mut flow = browser_flow("codex");
    flow["interaction"]["requiresConsent"] = json!(true);
    auth(&hub, "codex", flow);
    let open = || {
        hub.dispatch(
            "providerSettings.openSignIn",
            json!({"instanceId": "codex"}),
        )
    };
    Platform::of(&hub.engine).set_open_url(Rc::new(NoBrowser));
    open();
    answer(&hub, "env-1", "provider.auth.respond", Ok(json!({})));
    assert_ne!(card(&hub, "codex")["account"]["error"], "");
    Platform::of(&hub.engine).set_open_url(Rc::new(ABrowser));
    open();
    assert_eq!(card(&hub, "codex")["account"]["error"], "");
}

#[test]
fn a_sign_in_terminal_gone_says_when_input_was_lost() {
    let (hub, _dir) = codex_and_claude();
    auth(&hub, "codex", terminal_flow("codex"));
    for data in ["a", "b"] {
        hub.dispatch(
            "providerSettings.signInTerminal",
            json!({"instanceId": "codex", "data": data}),
        );
    }
    answer(&hub, "env-1", "provider.auth.respond", Err(failure("gone")));
    assert_eq!(
        card(&hub, "codex")["account"]["error"],
        "Some of your input was not sent. The provider sign-in terminal is no longer available."
    );
    assert_eq!(count(&hub, "provider.auth.respond"), 1);
}

#[test]
fn signing_out_asks_first() {
    let mut codex = provider("codex", "codex");
    codex["auth"] =
        json!({"status": "authenticated", "email": "me@example.com", "canLogout": true});
    let (hub, _dir) = opened(json!({}), vec![codex], true);
    auth(&hub, "codex", signed_out("codex"));
    let codex = card(&hub, "codex");
    assert_eq!(codex["headline"], "Authenticated");
    assert_eq!(codex["email"], "me@example.com");
    assert_eq!(codex["account"]["canSignOut"], true);
    assert_eq!(codex["account"]["signInLabel"], "Change account");

    hub.dispatch("providerSettings.signOut", json!({"instanceId": "codex"}));
    confirm(&hub, "Sign out?", false);
    assert_eq!(count(&hub, "provider.auth.logout"), 0);
    hub.dispatch("providerSettings.signOut", json!({"instanceId": "codex"}));
    confirm(&hub, "Sign out?", true);
    assert_eq!(
        last(&hub, "env-1", "provider.auth.logout"),
        json!({"instanceId": "codex"})
    );
}

#[test]
fn credentials_are_sent_for_the_fields_asked() {
    let (hub, _dir) = codex_and_claude();
    auth(
        &hub,
        "claudeAgent",
        json!({"phase": "waiting", "flowId": "flow-2",
               "interaction": {"id": "c-1", "type": "credentials",
                               "fields": [{"name": "token", "label": "Token", "secret": true}]}}),
    );
    let account = &card(&hub, "claudeAgent")["account"];
    assert_eq!(account["description"], "Enter your credentials below.");
    assert_eq!(
        account["credentials"],
        json!([{"name": "token", "label": "Token", "secret": true}])
    );
    hub.dispatch(
        "providerSettings.signInCredentials",
        json!({"instanceId": "claudeAgent", "values": {"token": "t-1", "extra": "no"}}),
    );
    assert_eq!(
        last(&hub, "env-1", "provider.auth.respond"),
        json!({"instanceId": "claudeAgent", "flowId": "flow-2", "interactionId": "c-1",
               "response": {"type": "credentials", "values": {"token": "t-1"}}})
    );
}

// ---- Versions --------------------------------------------------------------

#[test]
fn an_update_runs_on_the_environment() {
    let mut codex = provider("codex", "codex");
    codex["versionAdvisory"] = json!({"status": "behind_latest", "canUpdate": true,
        "latestVersion": "1.3.0", "updateCommand": "npm install -g @openai/codex@latest"});
    let (hub, _dir) = opened(json!({}), vec![codex], true);
    let codex = card(&hub, "codex");
    assert_eq!(
        codex["advisory"],
        json!({"title": "Update available", "detail": "Install v1.3.0.",
               "updateCommand": "npm install -g @openai/codex@latest",
               "targetVersion": null, "strong": false})
    );
    assert_eq!(codex["canUpdate"], true);

    hub.dispatch("providerSettings.update", json!({"instanceId": "codex"}));
    assert_eq!(
        last(&hub, "env-1", "server.updateProvider"),
        json!({"provider": "codex", "instanceId": "codex"})
    );
    assert_eq!(card(&hub, "codex")["updating"], true);
    hub.dispatch("providerSettings.update", json!({"instanceId": "codex"}));
    assert_eq!(count(&hub, "server.updateProvider"), 1);
    answer(
        &hub,
        "env-1",
        "server.updateProvider",
        Err(failure("npm missing")),
    );
    assert_eq!(card(&hub, "codex")["updating"], false);
    assert!(toasts(&hub).contains(&("Could not update codex".into(), "npm missing".into())));
    // It stays where the user started the update, until the next one starts.
    assert_eq!(card(&hub, "codex")["updateError"], "npm missing");
    hub.dispatch("providerSettings.update", json!({"instanceId": "codex"}));
    assert_eq!(card(&hub, "codex")["updateError"], "");
}

#[test]
fn a_provider_says_why_the_environments_own_update_failed() {
    let mut codex = provider("codex", "codex");
    codex["updateState"] = json!({"status": "failed", "message": "npm exited with status 1"});
    let (hub, _dir) = opened(json!({}), vec![codex], true);
    assert_eq!(
        card(&hub, "codex")["updateError"],
        "npm exited with status 1"
    );
}

/// Codex and Claude, each with an update to take.
fn behind() -> Vec<Json> {
    ["codex", "claudeAgent"]
        .map(|id| {
            let mut entry = provider(id, id);
            entry["versionAdvisory"] = json!({"status": "behind_latest", "canUpdate": true,
                "latestVersion": "1.3.0", "updateCommand": "npm install"});
            entry
        })
        .into()
}

/// The user shows another environment and comes back.
fn away_and_back(hub: &Hub) {
    hub.dispatch("providerSettings.environment", json!({"id": "env-2"}));
    hub.dispatch("providerSettings.environment", json!({"id": "env-1"}));
    send_config(hub, json!({"settings": {}, "providers": behind()}), 1);
}

#[test]
fn an_update_refused_after_the_user_moved_on_is_not_shown_on_the_next_one() {
    let (hub, _dir) = opened(json!({}), behind(), true);
    hub.dispatch("providerSettings.update", json!({"instanceId": "codex"}));
    away_and_back(&hub);
    hub.dispatch("providerSettings.update", json!({"instanceId": "codex"}));
    answer(
        &hub,
        "env-1",
        "server.updateProvider",
        Err(failure("npm missing")),
    );
    // The first answer belongs to the earlier visit: the second still runs.
    let codex = card(&hub, "codex");
    assert_eq!(codex["updating"], true);
    assert_eq!(codex["updateError"], "");
}

#[test]
fn a_second_account_is_noted_only_for_a_provider_signed_in_here() {
    let mut claude = provider("claudeAgent", "claudeAgent");
    claude["auth"] = json!({"status": "authenticated"});
    let mut cursor = provider("cursor", "cursor");
    cursor["auth"] = json!({"status": "authenticated"});
    let (hub, _dir) = opened(
        json!({}),
        vec![provider("codex", "codex"), claude, cursor],
        true,
    );
    hub.dispatch("providerSettings.wizardOpen", json!({}));
    for (driver, note) in [
        ("codex", ""),
        (
            "claudeAgent",
            "Laptop already has a Claude account signed in. You can still add another.",
        ),
        ("cursor", ""),
    ] {
        hub.dispatch("providerSettings.wizardDriver", json!({"driver": driver}));
        assert_eq!(page(&hub)["wizard"]["accountNote"], note, "{driver}");
    }
}

#[derive(Clone, Debug)]
enum UpdateStep {
    Update(usize),
    /// The oldest update sent is answered: done, or refused.
    Answer(bool),
    AwayAndBack,
}

fn update_step() -> impl Strategy<Value = UpdateStep> {
    prop_oneof![
        3 => (0..2usize).prop_map(UpdateStep::Update),
        3 => any::<bool>().prop_map(UpdateStep::Answer),
        1 => Just(UpdateStep::AwayAndBack),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    /// Updates of two instances, answered in turn while the user moves
    /// between environments: an instance is updating from the user's press to
    /// its own answer, and says why the last one failed until the next.
    #[test]
    fn updates_answer_only_for_the_visit_they_started_in(
        steps in proptest::collection::vec(update_step(), 1..24)
    ) {
        const IDS: [&str; 2] = ["codex", "claudeAgent"];
        let (hub, _dir) = opened(json!({}), behind(), true);
        let mut visit = 0;
        let mut sent = std::collections::VecDeque::new();
        let mut updating = [false; 2];
        let mut errors = [String::new(), String::new()];
        for (at, step) in steps.iter().enumerate() {
            match step {
                UpdateStep::Update(i) => {
                    hub.dispatch("providerSettings.update", json!({"instanceId": IDS[*i]}));
                    if !updating[*i] {
                        updating[*i] = true;
                        errors[*i].clear();
                        sent.push_back((*i, visit));
                    }
                }
                UpdateStep::Answer(done) => {
                    let Some((i, started)) = sent.pop_front() else {
                        continue;
                    };
                    let index = hub.mc.pending_on("env-1", "server.updateProvider").unwrap();
                    let reason = format!("refused at {at}");
                    let answer = if *done { Ok(json!({})) } else { Err(failure(&reason)) };
                    hub.mc.reply(&hub.engine, index, answer);
                    if started == visit {
                        updating[i] = false;
                        if !done {
                            errors[i] = reason;
                        }
                    }
                }
                UpdateStep::AwayAndBack => {
                    away_and_back(&hub);
                    visit += 1;
                    updating = [false; 2];
                    errors = Default::default();
                }
            }
            prop_assert_eq!(count(&hub, "server.updateProvider") - sent.len(), {
                let calls = hub.mc.calls.borrow().len();
                (0..calls)
                    .filter(|&c| hub.mc.calls.borrow()[c].1 == "server.updateProvider" && !hub.mc.is_pending(c))
                    .count()
            });
            for (i, id) in IDS.iter().enumerate() {
                let card = card(&hub, id);
                prop_assert_eq!(&card["updating"], &json!(updating[i]), "{} after {:?}", id, step);
                prop_assert_eq!(&card["updateError"], &json!(errors[i]), "{} after {:?}", id, step);
            }
        }
    }
}

#[test]
fn a_recommended_version_is_installed_in_place_of_the_latest() {
    let mut claude = provider("claudeAgent", "claudeAgent");
    claude["compatibilityAdvisory"] = json!({"status": "broken", "recommendedVersion": "2.0.1",
        "message": "This version drops sessions."});
    claude["versionAdvisory"] = json!({"status": "behind_latest", "canInstallVersion": true});
    let (hub, _dir) = opened(json!({}), vec![claude], true);
    let claude = card(&hub, "claudeAgent");
    assert_eq!(claude["advisory"]["title"], "Known broken version");
    assert_eq!(claude["advisory"]["strong"], true);
    assert_eq!(claude["installLabel"], "Install v2.0.1");
    hub.dispatch(
        "providerSettings.install",
        json!({"instanceId": "claudeAgent"}),
    );
    assert_eq!(
        last(&hub, "env-1", "server.updateProvider"),
        json!({"provider": "claudeAgent", "instanceId": "claudeAgent", "targetVersion": "2.0.1"})
    );
}

// ---- The managed runtime ---------------------------------------------------

#[test]
fn the_antigravity_runtime_installs_cancels_and_is_removed() {
    let mut antigravity = provider("antigravity", "antigravity");
    antigravity["installed"] = json!(false);
    antigravity["setup"] = json!({"canAuthenticate": false, "canInstall": true});
    let (hub, _dir) = opened(
        json!({}),
        vec![provider("codex", "codex"), antigravity],
        true,
    );
    // Only the runtime the MC manages is followed.
    assert!(shape(&hub, "providerInstall", "codex").is_none());
    let (_, followed) = shape(&hub, "providerInstall", "antigravity").unwrap();
    assert_eq!(followed["mc"], "mc-1");
    assert_eq!(card(&hub, "antigravity")["runtime"], Json::Null);

    install(
        &hub,
        "antigravity",
        json!({"phase": "idle", "totalBytes": 120_500_000}),
    );
    let runtime = &card(&hub, "antigravity")["runtime"];
    assert_eq!(runtime["status"], "121 MB download.");
    assert_eq!(runtime["installLabel"], "Install Antigravity");
    hub.dispatch(
        "providerSettings.runtimeInstall",
        json!({"instanceId": "antigravity"}),
    );
    assert_eq!(
        last(&hub, "env-1", "provider.install.start"),
        json!({"instanceId": "antigravity"})
    );
    answer(&hub, "env-1", "provider.install.start", Ok(json!({})));
    install(
        &hub,
        "antigravity",
        json!({"phase": "downloading", "operationId": "op-1",
               "downloadedBytes": 30_000_000, "totalBytes": 120_000_000}),
    );
    let runtime = &card(&hub, "antigravity")["runtime"];
    assert_eq!(runtime["status"], "Downloading 30.0 MB of 120.0 MB.");
    assert_eq!(runtime["progress"], 0.25);
    assert_eq!(runtime["canCancel"], true);
    assert_eq!(runtime["installLabel"], "");
    hub.dispatch(
        "providerSettings.runtimeCancel",
        json!({"instanceId": "antigravity"}),
    );
    assert_eq!(
        last(&hub, "env-1", "provider.install.cancel"),
        json!({"instanceId": "antigravity", "operationId": "op-1"})
    );
    answer(&hub, "env-1", "provider.install.cancel", Ok(json!({})));
    install(
        &hub,
        "antigravity",
        json!({"phase": "cancelled", "message": "The previous runtime is unchanged.",
               "installedVersion": "1.0.0", "canRemove": true}),
    );
    let runtime = &card(&hub, "antigravity")["runtime"];
    assert_eq!(runtime["status"], "Installed.");
    assert_eq!(runtime["message"], "The previous runtime is unchanged.");
    assert_eq!(runtime["installLabel"], "Reinstall Antigravity");

    hub.dispatch(
        "providerSettings.runtimeRemove",
        json!({"instanceId": "antigravity"}),
    );
    confirm(&hub, "Remove runtime?", true);
    assert_eq!(
        last(&hub, "env-1", "provider.install.remove"),
        json!({"instanceId": "antigravity"})
    );
    answer(
        &hub,
        "env-1",
        "provider.install.remove",
        Err(failure("In use")),
    );
    assert_eq!(card(&hub, "antigravity")["runtime"]["error"], "In use");
}

#[test]
fn an_antigravity_of_the_users_own_is_not_called_installed_by_the_managed_one() {
    let mut antigravity = provider("antigravity", "antigravity");
    antigravity["installed"] = json!(false);
    antigravity["setup"] = json!({"canAuthenticate": true, "canInstall": true});
    let status = |enabled: bool, path: &str| {
        let mut listed = antigravity.clone();
        listed["enabled"] = json!(enabled);
        let (hub, _dir) = opened(
            json!({"providerInstances": {"antigravity": {
                "driver": "antigravity", "enabled": enabled, "config": {"binaryPath": path},
            }}}),
            vec![listed],
            true,
        );
        install(
            &hub,
            "antigravity",
            json!({"phase": "idle", "installedVersion": "1.0.0", "canRemove": true}),
        );
        card(&hub, "antigravity")["runtime"]["status"].clone()
    };
    assert_eq!(status(true, ""), "Installed.");
    assert_eq!(
        status(true, "/opt/agy"),
        "The configured Antigravity runtime is unavailable."
    );
    assert_eq!(
        status(false, "/opt/agy"),
        "The configured Antigravity runtime has not been checked."
    );
}

#[test]
fn a_problem_the_runtime_and_the_sign_in_share_shows_once() {
    let mut antigravity = provider("antigravity", "antigravity");
    antigravity["setup"] = json!({"canAuthenticate": true, "canInstall": true});
    let (hub, _dir) = opened(json!({}), vec![antigravity], true);
    install(
        &hub,
        "antigravity",
        json!({"phase": "failed", "message": "No network."}),
    );
    assert_eq!(
        card(&hub, "antigravity")["runtime"]["message"],
        "No network."
    );
    auth(
        &hub,
        "antigravity",
        json!({"instanceId": "antigravity", "phase": "failed", "message": "No network."}),
    );
    let card = card(&hub, "antigravity");
    assert_eq!(card["account"]["error"], "No network.");
    assert_eq!(card["runtime"]["message"], "");
}

// ---- A registry agent's sessions -------------------------------------------

#[test]
fn a_registry_agents_sessions_are_listed_imported_and_deleted() {
    let mut goose = provider("acpRegistry_goose", "acpRegistry");
    goose["setup"] = json!({});
    goose["nativeSessions"] = json!({"canList": true, "canLoad": true, "canDelete": true});
    let (hub, _dir) = opened(
        json!({"providerInstances": {"acpRegistry_goose": {"driver": "acpRegistry", "config": {"agentId": "goose"}}}}),
        vec![goose],
        true,
    );
    let acp = &card(&hub, "acpRegistry_goose")["acp"];
    assert_eq!(acp["projects"], json!([{"id": "p1", "title": "Ljos"}]));
    assert_eq!(acp["projectId"], "p1");
    assert_eq!(acp["sessions"], Json::Null);
    assert_eq!(acp["canImport"], true);

    hub.dispatch(
        "providerSettings.acpSessions",
        json!({"instanceId": "acpRegistry_goose"}),
    );
    assert_eq!(
        last(&hub, "env-1", "server.listAcpRegistrySessions"),
        json!({"instanceId": "acpRegistry_goose", "projectId": "p1"})
    );
    assert_eq!(card(&hub, "acpRegistry_goose")["acp"]["busy"], "sessions");
    // One request at a time.
    hub.dispatch(
        "providerSettings.acpProviders",
        json!({"instanceId": "acpRegistry_goose"}),
    );
    assert_eq!(count(&hub, "server.listAcpRegistryProviders"), 0);
    answer(
        &hub,
        "env-1",
        "server.listAcpRegistrySessions",
        Ok(
            json!({"sessions": [{"sessionId": "s-1", "title": "Fix it", "cwd": "/w/ljos"},
                               {"sessionId": "s-2", "importedThreadId": "t-9"}],
                  "nextCursor": "c-2"}),
        ),
    );
    let acp = &card(&hub, "acpRegistry_goose")["acp"];
    assert_eq!(acp["busy"], "");
    assert_eq!(acp["more"], true);
    assert_eq!(acp["sessions"][1]["title"], "s-2");
    assert_eq!(acp["sessions"][1]["imported"], true);

    hub.dispatch(
        "providerSettings.acpSessions",
        json!({"instanceId": "acpRegistry_goose", "more": true}),
    );
    assert_eq!(
        last(&hub, "env-1", "server.listAcpRegistrySessions")["cursor"],
        "c-2"
    );
    answer(
        &hub,
        "env-1",
        "server.listAcpRegistrySessions",
        Ok(json!({"sessions": [{"sessionId": "s-3"}]})),
    );
    let acp = &card(&hub, "acpRegistry_goose")["acp"];
    assert_eq!(acp["sessions"].as_array().unwrap().len(), 3);
    assert_eq!(acp["more"], false);

    hub.dispatch(
        "providerSettings.acpDelete",
        json!({"instanceId": "acpRegistry_goose", "sessionId": "s-1"}),
    );
    let question = hub.published("confirmation");
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    );
    assert_eq!(
        last(&hub, "env-1", "server.deleteAcpRegistrySession")["sessionId"],
        "s-1"
    );
}

const GOOSE: &str = "acpRegistry_goose";
const LIST: &str = "server.listAcpRegistrySessions";
const PROJECTS: [&str; 2] = ["p1", "p2"];

/// Goose, listing its own sessions, with the projects p1 and p2 to ask it from.
fn goose_with_two_projects() -> (Hub, tempfile::TempDir) {
    let mut goose = provider(GOOSE, "acpRegistry");
    goose["setup"] = json!({});
    goose["nativeSessions"] = json!({"canList": true, "canLoad": true, "canDelete": true});
    let (hub, dir) = opened(
        json!({"providerInstances": {GOOSE: {"driver": "acpRegistry", "config": {"agentId": "goose"}}}}),
        vec![goose],
        true,
    );
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell",
               "mcs": [{"mc": "mc-1",
                        "environment": {"environmentId": "env-1", "label": "Laptop", "capabilities": {}},
                        "online": true, "epoch": "e1", "rev": 2}],
               "rows": [["mc-1", "p1", "project", {"id": "p1", "title": "Ljos", "workspaceRoot": "/w/ljos"}],
                        ["mc-1", "p2", "project", {"id": "p2", "title": "Shop", "workspaceRoot": "/w/shop"}]]}),
    );
    (hub, dir)
}

#[test]
fn choosing_another_project_lists_its_sessions_once_some_were_listed() {
    let (hub, _dir) = goose_with_two_projects();
    let choose = |id: &str| {
        hub.dispatch(
            "providerSettings.acpProject",
            json!({"instanceId": GOOSE, "projectId": id}),
        );
    };
    // Nothing was listed yet, so nothing is asked.
    choose("p2");
    assert_eq!(count(&hub, LIST), 0);
    choose("p1");
    hub.dispatch("providerSettings.acpSessions", json!({"instanceId": GOOSE}));
    answer(
        &hub,
        "env-1",
        LIST,
        Ok(json!({"sessions": [{"sessionId": "p1-1"}], "nextCursor": "p1"})),
    );
    choose("p2");
    assert_eq!(
        last(&hub, "env-1", LIST),
        json!({"instanceId": GOOSE, "projectId": "p2"})
    );
    let acp = &card(&hub, GOOSE)["acp"];
    assert_eq!(acp["busy"], "sessions");
    assert_eq!(acp["sessions"], Json::Null);
}

#[derive(Clone, Debug)]
enum Ask {
    Project(usize),
    List,
    More,
    Import,
    Answer(bool),
}

fn ask() -> impl Strategy<Value = Ask> {
    prop_oneof![
        (0..2_usize).prop_map(Ask::Project),
        Just(Ask::List),
        Just(Ask::More),
        Just(Ask::Import),
        any::<bool>().prop_map(Ask::Answer),
        any::<bool>().prop_map(Ask::Answer),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    /// A registry agent asked for its sessions while the user changes project,
    /// pages and imports, its answers coming at any time: it is asked one thing
    /// at a time, the sessions shown are always the shown project's, and a
    /// page's cursor only ever goes back to the project it came from.
    #[test]
    fn a_registry_agents_sessions_are_the_shown_projects(
        steps in proptest::collection::vec(ask(), 1..32)
    ) {
        const IMPORT: &str = "server.importAcpRegistrySession";
        let (hub, _dir) = goose_with_two_projects();
        for step in &steps {
            let before = card(&hub, GOOSE)["acp"].clone();
            let asked = |action: &str, mut payload: Json| {
                payload["instanceId"] = json!(GOOSE);
                hub.dispatch(&format!("providerSettings.{action}"), payload);
            };
            match step {
                Ask::Project(i) => asked("acpProject", json!({"projectId": PROJECTS[*i]})),
                Ask::List => asked("acpSessions", json!({})),
                Ask::More => asked("acpSessions", json!({"more": true})),
                Ask::Import => asked("acpImport", json!({"sessionId": before["sessions"][0]["sessionId"]})),
                Ask::Answer(accepted) => {
                    for method in [LIST, IMPORT] {
                        let Some(index) = hub.mc.pending_on("env-1", method) else {
                            continue;
                        };
                        let project = hub.mc.calls.borrow()[index].2["projectId"]
                            .as_str()
                            .unwrap()
                            .to_owned();
                        let result = if !accepted {
                            Err(failure("Not signed in."))
                        } else if method == LIST {
                            Ok(json!({"sessions": [{"sessionId": format!("{project}-{index}")}],
                                      "nextCursor": project}))
                        } else {
                            Ok(json!({"threadId": "t-1", "imported": true}))
                        };
                        hub.mc.reply(&hub.engine, index, result);
                    }
                }
            }
            let after = card(&hub, GOOSE)["acp"].clone();
            let waiting = [LIST, IMPORT]
                .iter()
                .filter(|method| hub.mc.pending_on("env-1", method).is_some())
                .count();
            prop_assert_eq!(waiting, usize::from(after["busy"] != ""), "{:?}: {}", step, after);
            let shown = after["projectId"].as_str().unwrap();
            for session in after["sessions"].as_array().into_iter().flatten() {
                let id = session["sessionId"].as_str().unwrap();
                prop_assert!(id.starts_with(shown), "{} under {}", id, shown);
            }
            for (_, method, payload) in hub.mc.calls.borrow().iter() {
                if method == LIST && payload.get("cursor").is_some() {
                    prop_assert_eq!(&payload["cursor"], &payload["projectId"]);
                }
            }
            if let Ask::Project(i) = step
                && before["busy"] == ""
            {
                prop_assert_eq!(shown, PROJECTS[*i]);
                let listing = before["sessions"].is_array();
                prop_assert_eq!(after["busy"] == "sessions", listing, "{}", after);
            }
        }
    }
}

// ---- A sign-in's calls, answers and replacements ---------------------------

#[derive(Clone, Debug)]
enum Sign {
    /// The environment starts the next sign-in in place of the one showing.
    Replace,
    /// The user pastes an address meant for this many sign-ins ago.
    Paste(usize),
    Type(usize),
    /// The oldest call waiting is answered.
    Answer(bool),
}

fn sign() -> impl Strategy<Value = Sign> {
    prop_oneof![
        1 => Just(Sign::Replace),
        2 => (0..3usize).prop_map(Sign::Paste),
        3 => (0..KEYS.len()).prop_map(Sign::Type),
        3 => any::<bool>().prop_map(Sign::Answer),
    ]
}

const KEYS: [&str; 3] = ["a", "bc", "\r"];

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    /// Sign-ins replacing each other while the user pastes addresses and types,
    /// answers coming at any time: an address only ever finishes the sign-in it
    /// was pasted for, one the environment has replaced is refused and says so,
    /// and what is typed goes one request at a time.
    #[test]
    fn a_sign_in_is_finished_only_by_its_own_address(
        steps in proptest::collection::vec(sign(), 1..32)
    ) {
        const COMPLETE: &str = "provider.auth.complete";
        const RESPOND: &str = "provider.auth.respond";
        let (hub, _dir) = codex_and_claude();
        let mut flow = 3;
        let start = |flow: usize| {
            let mut state = terminal_flow("codex");
            state["flowId"] = json!(format!("flow-{flow}"));
            auth(&hub, "codex", state);
        };
        start(flow);
        for step in &steps {
            let sent = count(&hub, COMPLETE);
            match step {
                Sign::Replace => {
                    flow += 1;
                    start(flow);
                }
                Sign::Paste(ago) => {
                    let meant = format!("flow-{}", flow - ago);
                    let busy = hub.mc.pending_on("env-1", COMPLETE).is_some();
                    hub.dispatch(
                        "providerSettings.signInCallback",
                        json!({"instanceId": "codex", "url": format!("http://localhost/{meant}"),
                               "flowId": meant}),
                    );
                    if *ago > 0 {
                        prop_assert_eq!(count(&hub, COMPLETE), sent);
                        if !busy {
                            let error = card(&hub, "codex")["account"]["error"].clone();
                            prop_assert!(
                                error.as_str().unwrap().starts_with("That address belongs"),
                                "{}", error
                            );
                        }
                        // Asked again, the environment says where it stands.
                        start(flow);
                    }
                }
                Sign::Type(i) => hub.dispatch(
                    "providerSettings.signInTerminal",
                    json!({"instanceId": "codex", "data": KEYS[*i]}),
                ),
                Sign::Answer(accepted) => {
                    for method in [COMPLETE, RESPOND] {
                        if let Some(index) = hub.mc.pending_on("env-1", method) {
                            let result = if *accepted { Ok(json!({})) } else { Err(failure("gone")) };
                            hub.mc.reply(&hub.engine, index, result);
                        }
                    }
                }
            }
            prop_assert!(pending_respond(&hub) <= 1);
            for (_, method, payload) in hub.mc.calls.borrow().iter() {
                if method == COMPLETE {
                    let flow_id = payload["flowId"].as_str().unwrap();
                    prop_assert!(payload["callbackUrl"].as_str().unwrap().ends_with(flow_id), "{}", payload);
                }
            }
        }
    }
}

// ---- The wizard and instance edits, interleaved ----------------------------

#[derive(Clone, Debug)]
enum Step {
    Open,
    Close,
    Driver(usize),
    Label(usize),
    InstanceId(usize),
    Move(i64),
    Submit,
    Rename(usize),
    AddVariable,
    VariableName(usize, usize),
    VariableValue(usize),
    RemoveVariable(usize),
    Enable(bool),
    /// The settings reads in flight are answered with the document the MC
    /// holds.
    Read,
    /// The oldest settings write is accepted (true) or refused. One written
    /// at a version the MC has moved past is refused as stale either way.
    Write(bool),
    /// Another client adds an instance with this id, if it is free.
    TheyAdd(usize),
    /// Another client adds the variable THEIRS to Codex, if it has none.
    TheyAddVariable,
    /// Codex's number setting gets this text.
    Field(usize),
}

const DRIVERS: [&str; 5] = ["codex", "claudeAgent", "cursor", "opencode", "acpRegistry"];
const LABELS: [&str; 4] = ["", "Work", "Claude", "Two words"];
const IDS: [&str; 5] = ["codex", "codex_work", "1bad", "fresh", ""];
const NAMES: [&str; 4] = ["API_TOKEN", "1BAD", "", "OTHER"];
const TYPED: [&str; 4] = ["3", "many", "", " 0.5 "];
/// What another client adds: ids the wizard derives or is given.
const THEIRS: [&str; 4] = [
    "codex_work",
    "fresh",
    "claudeAgent_work",
    "claudeAgent_claude",
];

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        2 => Just(Step::Open),
        1 => Just(Step::Close),
        2 => (0..DRIVERS.len()).prop_map(Step::Driver),
        2 => (0..LABELS.len()).prop_map(Step::Label),
        2 => (0..IDS.len()).prop_map(Step::InstanceId),
        3 => (-1..4i64).prop_map(Step::Move),
        3 => Just(Step::Submit),
        1 => (0..LABELS.len()).prop_map(Step::Rename),
        2 => Just(Step::AddVariable),
        2 => (0..3usize, 0..NAMES.len()).prop_map(|(i, n)| Step::VariableName(i, n)),
        2 => (0..3usize).prop_map(Step::VariableValue),
        1 => (0..3usize).prop_map(Step::RemoveVariable),
        1 => any::<bool>().prop_map(Step::Enable),
        3 => Just(Step::Read),
        4 => any::<bool>().prop_map(Step::Write),
        2 => (0..THEIRS.len()).prop_map(Step::TheyAdd),
        1 => Just(Step::TheyAddVariable),
        2 => (0..TYPED.len()).prop_map(Step::Field),
    ]
}

/// Whether every variable a document sets has a name the environment can
/// use.
fn variables_valid(document: &Json) -> bool {
    document["providerInstances"]
        .as_object()
        .into_iter()
        .flat_map(|i| i.values())
        .flat_map(|i| i["environment"].as_array().cloned().unwrap_or_default())
        .all(|v| instances::valid_variable_name(v["name"].as_str().unwrap_or_default()))
}

/// Whether a document's Codex holds the variable `name`; a stored secret
/// counts only while it is still the stored one.
fn holds(document: &Json, name: &str) -> bool {
    document["providerInstances"]["codex"]["environment"]
        .as_array()
        .into_iter()
        .flatten()
        .any(|v| v["name"] == name && (name != "KEPT" || v["valueRedacted"] == true))
}

fn listed() -> Json {
    let mut codex = provider("codex", "codex");
    codex["instanceSettings"] = json!([{"key": "retries", "label": "Retries", "type": "number"}]);
    json!([codex, provider("claudeAgent", "claudeAgent")])
}

/// Answers the oldest write as the MC would: an accepted one becomes the
/// document everyone hears.
fn answer_write(hub: &Hub, accepted: bool, version: &mut i64, held: &mut Json) {
    let Some(index) = hub.mc.pending_on("env-1", WRITE) else {
        return;
    };
    if hub.mc.calls.borrow()[index].2["version"] != json!(*version) {
        hub.mc.reply(&hub.engine, index, Err(stale()));
    } else if accepted {
        let document = hub.mc.calls.borrow()[index].2["settings"].clone();
        *held = document.clone();
        *version += 1;
        let rows = variable_names(hub);
        hub.mc
            .reply(&hub.engine, index, Ok(json!({"version": *version})));
        // No row goes or comes back before the settings saved are heard.
        assert_eq!(variable_names(hub), rows);
        send_config(
            hub,
            json!({"settings": document, "providers": listed()}),
            *version,
        );
    } else {
        hub.mc.reply(&hub.engine, index, Err(failure("Refused")));
    }
}

/// Another client's add, which the MC saves at once: everyone following
/// hears the new document.
fn they_add(hub: &Hub, id: &str, version: &mut i64, held: &mut Json) -> Option<Json> {
    if held["providerInstances"].get(id).is_some() {
        return None;
    }
    let theirs = json!({"driver": "codex", "enabled": true, "displayName": "Theirs"});
    held["providerInstances"][id] = theirs.clone();
    *version += 1;
    send_config(
        hub,
        json!({"settings": held.clone(), "providers": listed()}),
        *version,
    );
    Some(theirs)
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    /// The add-provider wizard and an instance's edits, interleaved with the
    /// environment's settings reads and writes answered in any order: the
    /// wizard saves only a valid instance, closes only when the user closes it
    /// or its save went through, changes nothing while it saves, and every
    /// write keeps the variables valid. Another client adding instances
    /// meanwhile keeps them: an add of a taken id is refused and goes back to
    /// Identity saying so, never written over theirs. A variable another client
    /// adds, and a stored secret, stay until the user removes or changes them,
    /// a secret only with a value of its own; a setting that is refused says so
    /// and is never sent.
    #[test]
    fn the_wizard_and_instance_edits_keep_their_promises(
        steps in proptest::collection::vec(step(), 1..32)
    ) {
        let mut document = json!({"providerInstances": {"codex": {
            "driver": "codex",
            "environment": [{"name": "KEPT", "value": "", "sensitive": true, "valueRedacted": true}],
        }}});
        let (hub, _dir) = opened(document.clone(), listed().as_array().unwrap().clone(), true);
        let mut version = 1;
        let mut theirs = std::collections::BTreeMap::new();
        // The variables of Codex nobody here has touched.
        let mut untouched = std::collections::BTreeSet::from(["KEPT"]);
        for step in &steps {
            let before = page(&hub)["wizard"].clone();
            let reads = count(&hub, READ);
            let idle = [READ, WRITE].iter().all(|call| hub.mc.pending_on("env-1", call).is_none());
            let saving = before["saving"] == true;
            if let Step::VariableName(i, _) | Step::VariableValue(i) | Step::RemoveVariable(i) = step {
                let row = card(&hub, "codex")["variables"][*i].clone();
                let secret = row["redacted"] == true || row["notice"].as_str().is_some_and(|n| !n.is_empty());
                if secret && !matches!(step, Step::VariableName(..)) {
                    untouched.remove("KEPT");
                }
                if row["name"] == "THEIRS" && !matches!(step, Step::VariableValue(_)) {
                    untouched.remove("THEIRS");
                }
            }
            match step {
                Step::Open => hub.dispatch("providerSettings.wizardOpen", json!({})),
                Step::Close => hub.dispatch("providerSettings.wizardClose", json!({})),
                Step::Driver(i) => hub.dispatch("providerSettings.wizardDriver", json!({"driver": DRIVERS[*i]})),
                Step::Label(i) => hub.dispatch("providerSettings.wizardLabel", json!({"label": LABELS[*i]})),
                Step::InstanceId(i) => hub.dispatch("providerSettings.wizardInstanceId", json!({"instanceId": IDS[*i]})),
                Step::Move(to) => hub.dispatch("providerSettings.wizardStep", json!({"step": to})),
                Step::Submit => hub.dispatch("providerSettings.wizardSubmit", json!({})),
                Step::Rename(i) => hub.dispatch("providerSettings.rename", json!({"instanceId": "codex", "name": LABELS[*i]})),
                Step::AddVariable => hub.dispatch("providerSettings.addVariable", json!({"instanceId": "codex"})),
                Step::VariableName(i, n) => hub.dispatch("providerSettings.variable", json!({"instanceId": "codex", "index": i, "name": NAMES[*n]})),
                Step::VariableValue(i) => hub.dispatch("providerSettings.variable", json!({"instanceId": "codex", "index": i, "value": "v"})),
                Step::RemoveVariable(i) => hub.dispatch("providerSettings.removeVariable", json!({"instanceId": "codex", "index": i})),
                Step::Enable(on) => hub.dispatch("providerSettings.enable", json!({"instanceId": "claudeAgent", "enabled": on})),
                Step::Read => settle(&hub),
                Step::Write(accepted) => answer_write(&hub, *accepted, &mut version, &mut document),
                Step::TheyAdd(i) => {
                    if let Some(instance) = they_add(&hub, THEIRS[*i], &mut version, &mut document) {
                        theirs.insert(THEIRS[*i], instance);
                    }
                }
                Step::TheyAddVariable => {
                    if !holds(&document, "THEIRS") {
                        let codex = &mut document["providerInstances"]["codex"];
                        if !codex["environment"].is_array() {
                            codex["environment"] = json!([]);
                        }
                        codex["environment"].as_array_mut().unwrap()
                            .push(json!({"name": "THEIRS", "value": "1", "sensitive": false}));
                        version += 1;
                        send_config(&hub, json!({"settings": document.clone(), "providers": listed()}), version);
                        untouched.insert("THEIRS");
                    }
                }
                Step::Field(i) => {
                    hub.dispatch("providerSettings.field", json!({"instanceId": "codex", "key": "retries", "value": TYPED[*i]}));
                    let error = card(&hub, "codex")["fields"][0]["error"].clone();
                    prop_assert_eq!(error != "", TYPED[*i] == "many", "{}", error);
                }
            }
            for name in &untouched {
                prop_assert!(holds(&document, name), "{} was lost: {}", name, document);
            }
            // What another client added stays as it saved it.
            for (id, instance) in &theirs {
                prop_assert_eq!(&document["providerInstances"][*id], instance, "{} overwritten", id);
            }
            let after = page(&hub)["wizard"].clone();

            // Every write sent keeps the variables valid.
            for (_, method, payload) in hub.mc.calls.borrow().iter() {
                if method == WRITE {
                    prop_assert!(variables_valid(&payload["settings"]), "{}", payload);
                    let retries = &payload["settings"]["providerInstances"]["codex"]["config"]["retries"];
                    prop_assert!(retries.is_null() || retries.is_number(), "{}", retries);
                }
            }
            match (&before, &after) {
                (Json::Null, Json::Null) => {}
                (Json::Null, _) => prop_assert!(matches!(step, Step::Open), "{:?}", step),
                (_, Json::Null) => prop_assert!(
                    (matches!(step, Step::Close) && !saving)
                        || (matches!(step, Step::Write(true)) && saving),
                    "{:?} closed {}", step, before
                ),
                (_, _) => {
                    // A wizard that saves changes nothing until its write is answered.
                    // Its re-read after a stale write may find the id taken.
                    if saving && !matches!(step, Step::Write(_) | Step::Read | Step::TheyAdd(_)) {
                        prop_assert_eq!(&before, &after, "{:?}", step);
                    }
                    if saving && after["saving"] != true && matches!(step, Step::Read | Step::TheyAdd(_)) {
                        prop_assert_eq!(after["step"].as_i64(), Some(1), "{}", after);
                        prop_assert!(
                            after["instanceIdError"].as_str().unwrap_or_default().contains("already exists"),
                            "{}", after
                        );
                    }
                    let steps = after["steps"].as_array().unwrap().len() as i64;
                    let at = after["step"].as_i64().unwrap();
                    prop_assert!((0..steps).contains(&at), "{}", after);
                    // Moving on past Identity needs a valid id.
                    if matches!(step, Step::Move(_)) && before["step"].as_i64() <= Some(1) && at > 1 {
                        let taken = instances::taken(&document, listed().as_array().unwrap());
                        let id = after["instanceId"].as_str().unwrap_or_default();
                        prop_assert_eq!(drivers::validate_id(id, &taken), "", "{}", after);
                    }
                    // A submit that starts saving reads the document to write,
                    // once the saves before it have ended.
                    if matches!(step, Step::Submit) && !saving && after["saving"] == true {
                        let read = count(&hub, READ) - reads;
                        prop_assert!(read == 1 || read == 0 && !idle, "{} reads", read);
                        prop_assert_eq!(&after["instanceIdError"], &json!(""));
                    }
                    if matches!(step, Step::Submit) && !saving && after["saving"] != true {
                        prop_assert!(
                            after["instanceIdError"] != "" || after["registry"]["selectionError"] != "",
                            "{}", after
                        );
                    }
                }
            }
        }
        // Once every read and write is answered, nothing is left saving.
        for _ in 0..64 {
            settle(&hub);
            if hub.mc.pending_on("env-1", WRITE).is_none() {
                break;
            }
            answer_write(&hub, true, &mut version, &mut document);
        }
        prop_assert!(page(&hub)["wizard"]["saving"] != true);
    }
}
