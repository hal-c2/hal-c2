//! `projectActions`: adding, editing and deleting a project's actions, their
//! shortcuts and hal-c2.json, and the same list as Settings → Project keeps
//! it (ProjectActionsController.cpp, features/projects/scripts.feature).

use hal_c2_shell::controllers::{drafts, sidebar, workspace};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use serde_json::json;

use crate::Hub;
use crate::page::toasts;
use crate::workspace::thread;

const AT: &str = "2026-03-01T00:00:00Z";
const MUTATE: &str = "projects.mutate";
const READ: &str = "hal-c2.readSettings";
const WRITE: &str = "hal-c2.writeSettings";
const UPSERT: &str = "hal-c2.upsertKeybinding";
const REMOVE: &str = "hal-c2.removeKeybinding";

fn test_script() -> Json {
    json!({"id": "test", "name": "Test", "command": "bun test", "icon": "test",
        "runOnWorktreeCreate": false})
}

fn setup_script() -> Json {
    json!({"id": "setup", "name": "Setup", "command": "bun i", "icon": "configure",
        "runOnWorktreeCreate": true})
}

/// The environment's config frame, and the reads it sets off answered with
/// the same settings.
fn config(hub: &Hub, settings: Json) {
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config", "config": {"settings": settings,
            "environment": {"capabilities": {"projectSettingsOverrides": true}}}}),
    );
    while let Some(index) = hub.mc.pending_on("env-1", READ) {
        hub.mc.reply(
            &hub.engine,
            index,
            Ok(json!({"settings": settings, "version": 1})),
        );
    }
}

/// `env-1` with project `p1` (rows carrying `scripts`), the route on its
/// thread, hal-c2.json read as `file`, and the environment's `settings`.
fn hub(scripts: Vec<Json>, file: Option<&str>, settings: Json) -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    rows(&hub, &scripts);
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    hub.advance(0);
    config(&hub, settings);
    read_file(&hub, file);
    hub
}

/// Answers the reads of hal-c2.json that wait: the landing draft's first, which
/// the route to the thread left behind, then the thread's own.
fn read_file(hub: &Hub, file: Option<&str>) {
    while let Some(index) = hub.mc.pending("projects.readFile") {
        let result = match file {
            Some(contents) => Ok(json!({"contents": contents})),
            None => Err(McError::new("no such file")),
        };
        hub.mc.reply(&hub.engine, index, result);
    }
}

/// The shell's rows: `p1` with `scripts`, and `p2` with one of its own.
fn rows(hub: &Hub, scripts: &[Json]) {
    let project = |id: &str, scripts: &[Json]| {
        json!(["a", id, "project", {"id": id, "title": id, "workspaceRoot": format!("/w/{id}"),
            "scripts": scripts, "createdAt": AT, "updatedAt": AT}])
    };
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Laptop",
                "capabilities": {"projectSettingsOverrides": true}}}],
            "rows": [project("p1", scripts), thread("t1", "main", None),
                project("p2", &[json!({"id": "deploy", "name": "Deploy", "command": "make",
                    "icon": "play", "runOnWorktreeCreate": false})])]}),
    );
}

fn state(hub: &Hub) -> Json {
    hub.published("projectActions")
}

fn editor(hub: &Hub) -> Json {
    state(hub)["editor"].clone()
}

fn set(hub: &Hub, fields: Json) {
    hub.dispatch("projectActions.set", fields);
}

fn mutation(hub: &Hub) -> Json {
    let index = hub.mc.pending(MUTATE).expect("a project update was sent");
    hub.mc.calls.borrow()[index].2.clone()
}

fn bindings(hub: &Hub, rules: Json) {
    hub.mc.frame(
        &hub.engine,
        "config",
        "env-1",
        json!({"t": "config.keybindings", "rules": rules}),
    );
}

fn ids(scripts: &Json) -> Vec<String> {
    scripts
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["id"].as_str().unwrap().to_owned())
        .collect()
}

#[test]
fn away_from_a_project_there_are_no_actions_and_the_palette_command_waits() {
    let hub = Hub::clustered();
    assert_eq!(state(&hub), Json::Null);
    hub.dispatch("projectActions.add", json!({}));
    assert_eq!(state(&hub), Json::Null);
}

#[test]
fn the_project_shows_its_actions_and_what_its_file_offers_beyond_them() {
    let file = r#"{"scripts": [
        {"name": "Test", "command": "bun test"},
        {"name": "Lint", "command": "bun lint", "icon": "lint"},
        {"name": "deploy", "command": "make deploy"}]}"#;
    let hub = hub(vec![test_script()], Some(file), json!({}));
    let shown = state(&hub);
    assert_eq!(shown["projectKey"], "env-1:p1");
    assert_eq!(shown["file"], "valid");
    assert_eq!(ids(&shown["scripts"]), ["test"]);
    assert_eq!(shown["scripts"][0]["shortcut"], "");
    // Test is listed already (by command); the others are offered.
    assert_eq!(
        shown["imports"],
        json!([
            {"name": "Lint", "command": "bun lint", "icon": "lint"},
            {"name": "deploy", "command": "make deploy", "icon": "play"},
        ])
    );
}

#[test]
fn a_file_that_is_missing_or_does_not_parse_says_so() {
    let hub = hub(vec![], None, json!({}));
    assert_eq!(state(&hub)["file"], "missing");
    let hub = self::hub(vec![], Some("{\"scripts\": 3}"), json!({}));
    assert_eq!(state(&hub)["file"], "invalid");
    assert_eq!(state(&hub)["imports"], json!([]));
}

#[test]
fn a_new_action_needs_a_name_and_a_command_and_gets_an_id_from_its_name() {
    let hub = hub(vec![test_script()], None, json!({}));
    hub.dispatch("projectActions.add", json!({}));
    assert_eq!(editor(&hub)["icon"], "play");
    assert_eq!(editor(&hub)["scriptId"], "");
    hub.dispatch("projectActions.save", json!({}));
    assert_eq!(editor(&hub)["error"], "Name is required.");
    set(&hub, json!({"name": " Test "}));
    assert_eq!(editor(&hub)["error"], "");
    hub.dispatch("projectActions.save", json!({}));
    assert_eq!(editor(&hub)["error"], "Command is required.");
    set(
        &hub,
        json!({"command": " bun test --watch ", "keybinding": "not a key +"}),
    );
    hub.dispatch("projectActions.save", json!({}));
    assert_eq!(editor(&hub)["error"], "Invalid keybinding.");
    assert!(hub.mc.pending(MUTATE).is_none());

    set(&hub, json!({"keybinding": "", "icon": "party"}));
    // Not one of the icons: unchanged.
    assert_eq!(editor(&hub)["icon"], "play");
    set(&hub, json!({"icon": "debug"}));
    hub.dispatch("projectActions.save", json!({}));
    assert_eq!(editor(&hub)["saving"], true);
    let sent = mutation(&hub);
    assert_eq!(sent["type"], "project.update");
    assert_eq!(sent["projectId"], "p1");
    // "test" is taken in this environment.
    assert_eq!(ids(&sent["scripts"]), ["test", "test-2"]);
    assert_eq!(sent["scripts"][1]["command"], "bun test --watch");
    assert_eq!(sent["scripts"][1]["icon"], "debug");
    // Not edited while it saves.
    set(&hub, json!({"name": "other"}));
    assert_eq!(editor(&hub)["name"], " Test ");
    hub.mc.answer(&hub.engine, MUTATE, Ok(json!({})));
    assert_eq!(editor(&hub), Json::Null);
}

#[test]
fn a_save_the_mc_refuses_keeps_the_editor_with_the_reason() {
    let hub = hub(vec![], None, json!({}));
    hub.dispatch("projectActions.add", json!({}));
    set(&hub, json!({"name": "Build", "command": "make"}));
    hub.dispatch("projectActions.save", json!({}));
    hub.mc.answer(&hub.engine, MUTATE, Err(McError::new("")));
    assert_eq!(editor(&hub)["error"], "Failed to save action.");
    assert_eq!(editor(&hub)["saving"], false);
    // The reason stays until a field changes.
    hub.dispatch("projectActions.save", json!({}));
    assert!(hub.mc.pending(MUTATE).is_none());
    set(&hub, json!({"command": "make all"}));
    assert_eq!(editor(&hub)["error"], "");
    hub.dispatch("projectActions.save", json!({}));
    hub.mc
        .answer(&hub.engine, MUTATE, Err(McError::new("read-only")));
    assert_eq!(editor(&hub)["error"], "read-only");
    hub.dispatch("projectActions.cancel", json!({}));
    assert_eq!(editor(&hub), Json::Null);
}

#[test]
fn one_action_is_the_setup_script_and_waiting_for_it_needs_setup() {
    let mut settles = test_script();
    settles["runOnSettle"] = true.into();
    settles["stopOnSettle"] = true.into();
    let hub = hub(vec![setup_script(), settles], None, json!({}));
    hub.dispatch("projectActions.edit", json!({"scriptId": "test"}));
    set(&hub, json!({"waitForSetup": true}));
    // Waiting is for setup scripts.
    assert_eq!(editor(&hub)["waitForSetup"], false);
    set(
        &hub,
        json!({"runOnWorktreeCreate": true, "waitForSetup": true}),
    );
    assert_eq!(editor(&hub)["waitForSetup"], true);
    set(
        &hub,
        json!({"previewUrl": "http://localhost:3000", "autoOpenPreview": true}),
    );
    assert_eq!(editor(&hub)["canAutoOpenPreview"], true);
    set(&hub, json!({"previewUrl": " "}));
    assert_eq!(editor(&hub)["autoOpenPreview"], false);
    set(
        &hub,
        json!({"previewUrl": "http://localhost:3000", "autoOpenPreview": true}),
    );
    hub.dispatch("projectActions.save", json!({}));
    let sent = mutation(&hub);
    assert_eq!(ids(&sent["scripts"]), ["setup", "test"]);
    assert_eq!(sent["scripts"][0]["runOnWorktreeCreate"], false);
    assert_eq!(sent["scripts"][1]["runOnWorktreeCreate"], true);
    assert_eq!(sent["scripts"][1]["async"], false);
    assert_eq!(sent["scripts"][1]["previewUrl"], "http://localhost:3000");
    assert_eq!(sent["scripts"][1]["autoOpenPreview"], true);
    // What the editor does not show stays.
    assert_eq!(sent["scripts"][1]["runOnSettle"], true);
    assert_eq!(sent["scripts"][1]["stopOnSettle"], true);
}

#[test]
fn an_action_edit_loads_what_it_has_and_a_shortcut_moves_with_it() {
    let hub = hub(vec![test_script()], None, json!({}));
    bindings(
        &hub,
        json!([{"key": "mod+j", "command": "script.test.run"}]),
    );
    assert_ne!(state(&hub)["scripts"][0]["shortcut"], "");
    hub.dispatch("projectActions.edit", json!({"scriptId": "nope"}));
    assert_eq!(editor(&hub), Json::Null);
    hub.dispatch("projectActions.edit", json!({"scriptId": "test"}));
    let loaded = editor(&hub);
    assert_eq!(loaded["name"], "Test");
    assert_eq!(loaded["scriptId"], "test");
    assert_eq!(loaded["keybinding"], "mod+j");
    set(&hub, json!({"keybinding": "mod+k"}));
    hub.dispatch("projectActions.save", json!({}));
    hub.mc.answer(&hub.engine, MUTATE, Ok(json!({})));
    let index = hub.mc.pending(UPSERT).expect("the shortcut moves");
    assert_eq!(
        hub.mc.calls.borrow()[index].2,
        json!({"key": "mod+k", "command": "script.test.run",
            "replace": {"key": "mod+j", "command": "script.test.run"}})
    );
}

#[test]
fn deleting_asks_first_and_takes_the_shortcut_unless_another_project_uses_the_id() {
    let hub = hub(vec![test_script()], None, json!({}));
    bindings(
        &hub,
        json!([{"key": "mod+j", "command": "script.test.run"}]),
    );
    hub.dispatch("projectActions.delete", json!({"scriptId": "test"}));
    let question = hub.published("confirmation");
    assert_eq!(question["title"], "Delete action \"Test\"?");
    assert_eq!(question["description"], "This action cannot be undone.");
    assert_eq!(question["confirmLabel"], "Delete action");
    assert_eq!(question["destructive"], true);
    assert!(hub.mc.pending(MUTATE).is_none());
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    );
    assert_eq!(mutation(&hub)["scripts"], json!([]));
    hub.mc.answer(&hub.engine, MUTATE, Ok(json!({})));
    let index = hub.mc.pending(REMOVE).expect("the shortcut goes");
    assert_eq!(
        hub.mc.calls.borrow()[index].2,
        json!({"key": "mod+j", "command": "script.test.run"})
    );
}

#[test]
fn importing_keeps_what_an_action_does_as_its_thread_settles() {
    let file = r#"{"scripts": [
        {"name": "Dev", "command": "bun dev", "stopOnSettle": true},
        {"name": "Tidy", "command": "bun tidy", "runOnSettle": true},
        {"name": "Sweep", "command": "bun sweep", "runOnSettle": true}]}"#;
    let hub = hub(vec![], Some(file), json!({}));
    hub.dispatch("projectActions.import", json!({}));
    let sent = mutation(&hub);
    assert_eq!(ids(&sent["scripts"]), ["dev", "tidy", "sweep"]);
    assert_eq!(sent["scripts"][0]["stopOnSettle"], true);
    assert_eq!(sent["scripts"][1]["runOnSettle"], true);
    // One action runs then, as one is the setup script.
    assert!(sent["scripts"][2].get("runOnSettle").is_none());
}

#[test]
fn a_shortcut_stays_while_another_project_still_has_an_action_of_that_id() {
    let twin = json!({"id": "deploy", "name": "Deploy", "command": "make", "icon": "play",
        "runOnWorktreeCreate": false});
    let hub = hub(vec![twin], None, json!({}));
    bindings(
        &hub,
        json!([{"key": "mod+j", "command": "script.deploy.run"}]),
    );
    hub.dispatch("projectActions.delete", json!({"scriptId": "deploy"}));
    let question = hub.published("confirmation");
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    );
    hub.mc.answer(&hub.engine, MUTATE, Ok(json!({})));
    assert!(hub.mc.pending(REMOVE).is_none());
}

#[test]
fn importing_adds_the_files_actions_keeping_the_one_setup_script() {
    let file = r#"{"scripts": [
        {"name": "Install", "command": "bun install", "runOnWorktreeCreate": true, "async": false},
        {"name": "Lint", "command": "bun lint", "icon": "lint", "previewUrl": "http://x", "autoOpenPreview": true}]}"#;
    let hub = hub(vec![setup_script()], Some(file), json!({}));
    hub.dispatch("projectActions.import", json!({"name": "Nope"}));
    assert!(hub.mc.pending(MUTATE).is_none());
    hub.dispatch("projectActions.import", json!({}));
    let sent = mutation(&hub);
    assert_eq!(ids(&sent["scripts"]), ["setup", "install", "lint"]);
    // The project has a setup script already.
    assert_eq!(sent["scripts"][1]["runOnWorktreeCreate"], false);
    assert!(sent["scripts"][1].get("async").is_none());
    assert_eq!(sent["scripts"][2]["previewUrl"], "http://x");
    hub.mc
        .answer(&hub.engine, MUTATE, Err(McError::new("read-only")));
    assert_eq!(
        hub.published("toasts")["items"][0]["title"],
        "Failed to import action."
    );
}

#[test]
fn a_project_with_its_own_list_in_settings_keeps_changes_there() {
    let settings = json!({"projectSettingsOverrides": {"p1": {"defaultProjectScripts": []}}});
    let hub = hub(vec![], None, settings);
    hub.dispatch("projectActions.add", json!({}));
    set(&hub, json!({"name": "Build", "command": "make"}));
    hub.dispatch("projectActions.save", json!({}));
    assert!(hub.mc.pending(MUTATE).is_none());
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        READ,
        Ok(json!({"settings": {"projectSettingsOverrides": {"p1": {"defaultProjectScripts": []}}}, "version": 1})),
    );
    let index = hub.mc.pending(WRITE).expect("the override is written");
    let written = hub.mc.calls.borrow()[index].2.clone();
    assert_eq!(
        written["settings"]["projectSettingsOverrides"]["p1"]["defaultProjectScripts"][0]["id"],
        "build"
    );
    hub.mc.reply(&hub.engine, index, Ok(json!({"version": 2})));
    assert_eq!(editor(&hub), Json::Null);
}

#[test]
fn a_new_threads_workspace_comes_from_the_setting_else_the_file() {
    let start = |hub: &Hub, project: &str| drafts::start(&hub.engine, "env-1", project).unwrap();
    // The saved setting.
    let hub = hub(
        vec![],
        Some(r#"{"defaultThreadEnvMode": "local"}"#),
        json!({"defaultThreadEnvMode": "worktree"}),
    );
    let d1 = start(&hub, "p1");
    hub.advance(0);
    assert_eq!(workspace::checkout(&hub.engine, &d1).env_mode, "worktree");
    // A draft already placed by the user stays.
    let d2 = start(&hub, "p2");
    workspace::set_checkout(
        &hub.engine,
        &d2,
        workspace::Checkout {
            branch: Some("main".into()),
            ..workspace::Checkout::default()
        },
    );
    hub.advance(0);
    assert_eq!(workspace::checkout(&hub.engine, &d2).env_mode, "local");

    // Without a setting, the file.
    let hub = self::hub(
        vec![],
        Some(r#"{"defaultThreadEnvMode": "worktree"}"#),
        json!({}),
    );
    let d3 = start(&hub, "p1");
    hub.advance(0);
    // Read for this draft first.
    read_file(&hub, Some(r#"{"defaultThreadEnvMode": "worktree"}"#));
    assert_eq!(workspace::checkout(&hub.engine, &d3).env_mode, "worktree");
}

// -- Settings → Project -----------------------------------------------------

fn open_settings(hub: &Hub) {
    hub.dispatch("settings.navigate", json!({"to": "/settings/projects"}));
}

fn settings_hub(settings: Json) -> Hub {
    let hub = Hub::clustered();
    hub.mc.set_ready(&hub.engine, true);
    rows(&hub, &[test_script()]);
    open_settings(&hub);
    config(&hub, settings);
    hub
}

#[test]
fn settings_without_a_project_list_the_environments_defaults_and_save_changes_there() {
    let hub = settings_hub(json!({"defaultProjectScripts": [setup_script()]}));
    let shown = state(&hub);
    assert_eq!(shown["settings"], true);
    assert_eq!(shown["project"], false);
    assert_eq!(shown["available"], true);
    assert_eq!(shown["mixed"], false);
    assert_eq!(ids(&shown["scripts"]), ["setup"]);
    assert_eq!(shown["scripts"][0]["setup"], true);
    assert_eq!(shown["scripts"][0]["preview"], false);

    hub.dispatch("projectActions.add", json!({"name": "  ", "command": "x"}));
    assert!(hub.mc.pending(READ).is_none());
    hub.dispatch(
        "projectActions.add",
        json!({"name": "Setup", "command": "bun run setup", "runOnWorktreeCreate": true}),
    );
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        READ,
        Ok(json!({"settings": {"defaultProjectScripts": [setup_script()]}, "version": 1})),
    );
    let index = hub.mc.pending(WRITE).expect("the defaults are written");
    let written = hub.mc.calls.borrow()[index].2.clone();
    let scripts = &written["settings"]["defaultProjectScripts"];
    // The id is not the taken "setup"; the new one is the only setup script.
    assert_eq!(ids(scripts), ["setup", "setup-2"]);
    assert_eq!(scripts[0]["runOnWorktreeCreate"], false);
    assert_eq!(scripts[1]["runOnWorktreeCreate"], true);

    hub.mc.reply(&hub.engine, index, Ok(json!({"version": 2})));
    hub.dispatch("projectActions.delete", json!({"scriptId": "setup"}));
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        READ,
        Ok(json!({"settings": {"defaultProjectScripts": [setup_script(), test_script()]}, "version": 2})),
    );
    let index = hub.mc.pending(WRITE).expect("the defaults are written");
    assert_eq!(
        ids(&hub.mc.calls.borrow()[index].2["settings"]["defaultProjectScripts"]),
        ["test"]
    );
}

#[test]
fn settings_for_one_project_show_its_own_list_else_the_defaults_and_reset_inherits_again() {
    let pick = |hub: &Hub| {
        let key = sidebar::groups(&hub.engine)
            .into_iter()
            .find(|g| g.members.iter().any(|m| m.id == "p1"))
            .expect("p1's group")
            .key;
        hub.dispatch("settingsScope.project", json!({"key": key}));
        key
    };
    // Folded into the defaults, the project has no list of its own: nothing
    // to reset.
    let hub = settings_hub(
        json!({"defaultProjectScripts": [setup_script()], "projectSettingsFolded": true}),
    );
    let key = pick(&hub);
    let shown = state(&hub);
    assert_eq!(shown["project"], true);
    assert_eq!(shown["projectKey"], key);
    assert_eq!(shown["own"], false);
    assert_eq!(ids(&shown["scripts"]), ["setup"]);
    hub.dispatch("projectActions.reset", json!({}));
    assert!(hub.mc.pending(WRITE).is_none());

    let overridden = json!({"defaultProjectScripts": [setup_script()],
        "projectSettingsOverrides": {"p1": {"defaultProjectScripts": [test_script()]}}});
    let hub = settings_hub(overridden.clone());
    pick(&hub);
    let shown = state(&hub);
    assert_eq!(shown["own"], true);
    assert_eq!(ids(&shown["scripts"]), ["test"]);
    hub.dispatch("projectActions.reset", json!({}));
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        READ,
        Ok(json!({"settings": overridden, "version": 1})),
    );
    let index = hub.mc.pending(WRITE).expect("the override goes");
    assert_eq!(
        hub.mc.calls.borrow()[index].2["settings"],
        json!({"defaultProjectScripts": [setup_script()], "projectSettingsOverrides": {}})
    );
}

/// A checkout of one project on the laptop, whose settings have arrived, and
/// on the build box, whose have not.
#[test]
fn an_action_added_before_a_machines_settings_arrive_joins_the_list_it_has_there() {
    let saved_there = |settings: Json| {
        let hub = Hub::clustered();
        hub.mc.set_ready(&hub.engine, true);
        let environment = |mc: &str, id: &str| {
            json!({"mc": mc, "online": true, "epoch": "e", "rev": 1, "environment":
                {"environmentId": id, "label": id,
                    "capabilities": {"projectSettingsOverrides": true}}})
        };
        let checkout = |mc: &str, id: &str, scripts: Json| {
            json!([mc, id, "project", {"id": id, "title": "Shop", "workspaceRoot": "/w/shop",
                "repositoryIdentity": {"canonicalKey": "github.com/o/shop", "rootPath": "/w/shop",
                    "displayName": "o/shop", "name": "shop"},
                "scripts": scripts, "createdAt": AT, "updatedAt": AT}])
        };
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": [environment("a", "env-1"), environment("b", "env-2")],
                "rows": [checkout("a", "p1", json!([])),
                    checkout("b", "p9", json!([test_script()]))]}),
        );
        open_settings(&hub);
        config(&hub, json!({}));
        let key = sidebar::groups(&hub.engine)
            .into_iter()
            .find(|g| g.members.iter().any(|m| m.id == "p9"))
            .expect("shop's group")
            .key;
        hub.dispatch("settingsScope.project", json!({"key": key}));

        hub.dispatch(
            "projectActions.add",
            json!({"name": "Test", "command": "make test"}),
        );
        let written = |environment: &str, project: &str, settings: Json| {
            hub.mc.answer_on(
                &hub.engine,
                environment,
                READ,
                Ok(json!({"settings": settings, "version": 1})),
            );
            let index = hub
                .mc
                .pending_on(environment, WRITE)
                .expect("the action is written");
            let overrides = hub.mc.calls.borrow()[index].2["settings"]["projectSettingsOverrides"]
                [project]["defaultProjectScripts"]
                .clone();
            hub.mc.reply(&hub.engine, index, Ok(json!({"version": 2})));
            overrides
        };
        assert_eq!(ids(&written("env-1", "p1", json!({}))), ["test"]);
        let there = written("env-2", "p9", settings);
        assert_eq!(toasts(&hub), []);
        there
    };

    // The project's own list there, which its row carries; the id the laptop
    // had free is taken in it.
    let scripts = saved_there(json!({}));
    assert_eq!(ids(&scripts), ["test", "test-2"]);
    assert_eq!(scripts[0], test_script());
    assert_eq!(scripts[1]["command"], "make test");

    // The list its settings hold wins over the row's.
    let scripts = saved_there(
        json!({"projectSettingsOverrides": {"p9": {"defaultProjectScripts": [setup_script()]}}}),
    );
    assert_eq!(ids(&scripts), ["setup", "test"]);
}

#[test]
fn nothing_is_saved_without_a_machine_to_save_to_and_an_import_without_a_file_adds_nothing() {
    let hub = settings_hub(json!({}));
    // No project, no file: nothing to import.
    hub.dispatch("projectActions.import", json!({}));
    assert!(hub.mc.pending(READ).is_none());
    assert!(hub.mc.pending(WRITE).is_none());

    // A machine that has not answered cannot be written.
    let hub = Hub::clustered();
    rows(&hub, &[]);
    open_settings(&hub);
    hub.dispatch("projectActions.add", json!({"name": "A", "command": "b"}));
    assert_eq!(
        hub.published("toasts")["items"][0]["title"],
        "Actions not saved"
    );
}
