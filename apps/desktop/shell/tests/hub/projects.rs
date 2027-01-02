//! `projects`: opening a folder as a project, Add project's choices, and
//! removing projects after asking (ProjectController.cpp,
//! features/projects/).

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::projects::{self, ADD};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use hal_c2_shell::this_machine;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const AT: &str = "2026-03-01T00:00:00Z";
const MUTATE: &str = "projects.mutate";

/// A hub on the same machine as its MC, `env-1` online, a place to keep
/// drafts, and the folder-open actions allowed.
fn hub() -> (Hub, tempfile::TempDir) {
    let dir = tempfile::tempdir().expect("a cache directory");
    let hub = Hub::with(Launch {
        mc_origin: Some("http://127.0.0.1:1".into()),
        cache_dir: Some(dir.path().to_owned()),
        ..Launch::default()
    });
    Bridge::of(&hub.engine).set_local_folder_import_enabled(&hub.engine, true);
    hub.mc.set_ready(&hub.engine, true);
    shell(&hub, &[]);
    (hub, dir)
}

/// `env-1` and its projects `(id, workspaceRoot)`, plus `threads`
/// `(id, project)`.
fn shell(hub: &Hub, projects: &[(&str, &str)]) {
    shell_with(hub, projects, &[]);
}

fn shell_with(hub: &Hub, projects: &[(&str, &str)], threads: &[(&str, &str)]) {
    let mut rows: Vec<Json> = projects
        .iter()
        .map(|(id, root)| {
            json!(["a", id, "project", {"id": id, "title": id, "workspaceRoot": root,
                "createdAt": AT, "updatedAt": AT}])
        })
        .collect();
    rows.extend(threads.iter().map(|(id, project)| {
        json!(["a", id, "thread", {"id": id, "projectId": project, "title": id,
            "createdAt": AT, "updatedAt": AT, "modelSelection": {"instanceId": "claude", "model": "m"}}])
    }));
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Laptop"}}],
            "rows": rows}),
    );
}

fn titles(hub: &Hub) -> Vec<String> {
    hub.published("toasts")["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["title"].as_str().unwrap().to_owned())
        .collect()
}

fn folder() -> (tempfile::TempDir, String) {
    let dir = tempfile::tempdir().expect("a folder to open");
    let path = std::fs::canonicalize(dir.path()).unwrap();
    (dir, path.to_string_lossy().into_owned())
}

#[test]
fn a_folder_that_is_not_one_opens_nothing() {
    let (hub, _dir) = hub();
    hub.dispatch("project.folder.open", json!({"path": "/no/such/folder"}));
    assert_eq!(titles(&hub), ["Could not open folder"]);
    assert!(hub.mc.pending(MUTATE).is_none());
}

#[test]
fn a_new_folder_becomes_a_project_and_opens_its_draft_once_its_row_arrives() {
    let (hub, _dir) = hub();
    let (_keep, path) = folder();
    hub.dispatch("project.folder.open", json!({"path": path}));
    let index = hub.mc.pending(MUTATE).expect("the project is created");
    let call = hub.mc.calls.borrow()[index].clone();
    assert_eq!(call.0, "env-1");
    assert_eq!(call.2["type"], "project.create");
    assert_eq!(call.2["workspaceRoot"], path);
    let id = call.2["projectId"].as_str().unwrap().to_owned();
    hub.mc.reply(&hub.engine, index, Ok(json!({})));
    // The answer came before the row: no draft for a row that is not there.
    assert_ne!(hub.published("route")["kind"], "draft");
    shell(&hub, &[(&id, &path)]);
    assert_eq!(hub.published("route")["kind"], "draft");
}

#[test]
fn a_folder_already_a_project_opens_it_and_a_launch_folder_always_starts_a_thread() {
    let (hub, _dir) = hub();
    let (_keep, path) = folder();
    shell_with(&hub, &[("p1", &path)], &[("t1", "p1")]);
    hub.dispatch("project.folder.open", json!({"path": path}));
    assert!(hub.mc.pending(MUTATE).is_none());
    assert_eq!(hub.published("route")["kind"], "thread");
    hub.dispatch("project.launch", json!({"path": path}));
    assert_eq!(hub.published("route")["kind"], "draft");
}

#[test]
fn a_refused_project_says_so_and_a_disconnected_environment_is_not_asked() {
    let (hub, _dir) = hub();
    let (_keep, path) = folder();
    hub.dispatch("project.folder.open", json!({"path": path}));
    hub.mc
        .answer(&hub.engine, MUTATE, Err(McError::new("read-only")));
    assert_eq!(titles(&hub), ["Could not open folder"]);

    let (hub, _dir) = self::hub();
    hub.mc.set_ready(&hub.engine, false);
    hub.dispatch("project.folder.open", json!({"path": path}));
    assert!(hub.mc.pending(MUTATE).is_none());
    assert_eq!(titles(&hub), ["Could not open folder"]);
}

#[test]
fn a_folder_is_not_opened_where_the_mc_is_elsewhere() {
    let dir = tempfile::tempdir().unwrap();
    let hub = Hub::with(Launch {
        mc_origin: Some("http://build-box:1".into()),
        cache_dir: Some(dir.path().to_owned()),
        ..Launch::default()
    });
    Bridge::of(&hub.engine).set_local_folder_import_enabled(&hub.engine, true);
    hub.mc.set_ready(&hub.engine, true);
    shell(&hub, &[]);
    let (_keep, path) = folder();
    hub.dispatch("project.folder.open", json!({"path": path}));
    assert!(hub.mc.pending(MUTATE).is_none());
    assert!(titles(&hub).is_empty());
}

/// Unpins this machine's id when the test ends, also on a failure.
struct Pinned;

impl Drop for Pinned {
    fn drop(&mut self) {
        this_machine::set_id_for_testing(None);
    }
}

/// env-1 described as running on `machine`.
fn on_machine(hub: &Hub, machine: &str) {
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Laptop",
                "platform": {"machineId": machine}}}],
            "rows": []}),
    );
}

// Whether the MC runs here is this_machine's answer, not its origin's: an SSH
// port forward is loopback too (tst_ShellRuntime, tst_ThisMachine).
#[test]
fn local_folders_are_the_mcs_only_when_it_runs_on_this_machine() {
    const HERE: &str = "5e1f00000000000000000000000000000000000000000000000000000000c0de";
    let _pinned = Pinned;
    this_machine::set_id_for_testing(Some(HERE.into()));
    let (hub, _dir) = hub();
    let (_keep, path) = folder();
    // Unsaid, the MC on loopback is here.
    assert_eq!(hub.published("sidebar")["localFolders"], true);

    on_machine(&hub, &"a1".repeat(32));
    assert_eq!(hub.published("sidebar")["localFolders"], false);
    hub.dispatch("project.folder.open", json!({"path": path}));
    assert!(hub.mc.pending(MUTATE).is_none());

    on_machine(&hub, HERE);
    assert_eq!(hub.published("sidebar")["localFolders"], true);
    hub.dispatch("project.folder.open", json!({"path": path}));
    assert!(hub.mc.pending(MUTATE).is_some());
}

#[test]
fn add_project_offers_the_one_online_environments_sources() {
    let (hub, _dir) = hub();
    let commands = Commands::of(&hub.engine);
    assert!(commands.is_menu(ADD));
    let choices = commands.choices(&hub.engine, ADD);
    let ids: Vec<_> = choices.iter().map(|c| c.id.as_str()).collect();
    assert_eq!(ids[0], "from-template");
    assert_eq!(ids[1], "local-folder");
    assert!(ids.contains(&"clone-url"), "{ids:?}");
    assert_eq!(projects::browse_start(&hub.engine, "env-1"), "~/");
}

#[test]
fn add_project_with_several_environments_asks_which_first() {
    let (hub, _dir) = hub();
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [
            {"mc": "a", "online": true, "epoch": "e", "rev": 1,
                "environment": {"environmentId": "env-1", "label": "Laptop"}},
            {"mc": "b", "online": false, "epoch": "e", "rev": 1,
                "environment": {"environmentId": "env-2", "label": "Build box"}}],
            "rows": []}),
    );
    // One online: straight to its sources.
    let ids: Vec<_> = Commands::of(&hub.engine)
        .choices(&hub.engine, ADD)
        .into_iter()
        .map(|c| c.id)
        .collect();
    assert_eq!(ids[0], "from-template");
    assert_eq!(ids[1], "local-folder");
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [
            {"mc": "a", "online": true, "epoch": "e", "rev": 2,
                "environment": {"environmentId": "env-1", "label": "Laptop"}},
            {"mc": "b", "online": true, "epoch": "e", "rev": 1,
                "environment": {"environmentId": "env-2", "label": "Build box"}}],
            "rows": []}),
    );
    let choices = Commands::of(&hub.engine).choices(&hub.engine, ADD);
    let shown: Vec<_> = choices
        .iter()
        .map(|c| (c.title.as_str(), c.enabled))
        .collect();
    assert_eq!(shown, [("Laptop", true), ("Build box", true)]);
    assert_eq!(choices[0].description, "This device");
    assert!(choices.iter().all(|c| c.submenu.is_some()));
}

#[test]
fn removal_asks_first_and_deletes_with_the_threads_once_confirmed() {
    let (hub, _dir) = hub();
    shell_with(
        &hub,
        &[("p1", "/w/p1"), ("p2", "/w/p2")],
        &[("t1", "p1"), ("t2", "p1"), ("t3", "p2")],
    );
    hub.dispatch("project.remove", json!({"projectKey": "env-1:p1"}));
    let asked = hub.published("projectRemoval");
    assert_eq!(asked["title"], "p1");
    assert_eq!(asked["kind"], "project");
    assert_eq!(asked["count"], 1);
    assert_eq!(asked["threadCount"], 2);
    assert_eq!(asked["workspaceRoot"], "/w/p1");
    assert_eq!(asked["environment"], "Laptop");
    assert!(hub.mc.pending(MUTATE).is_none());

    hub.dispatch("project.remove.cancel", json!({}));
    assert_eq!(hub.published("projectRemoval"), Json::Null);
    assert!(hub.mc.pending(MUTATE).is_none());

    hub.dispatch("project.remove", json!({"projectKey": "env-1:p1"}));
    hub.dispatch("project.remove.confirm", json!({}));
    assert_eq!(hub.published("projectRemoval"), Json::Null);
    let index = hub.mc.pending(MUTATE).expect("the delete is sent");
    assert_eq!(
        hub.mc.calls.borrow()[index].2,
        json!({"type": "project.delete", "projectId": "p1", "force": true})
    );
    hub.mc.reply(&hub.engine, index, Err(McError::new("busy")));
    assert_eq!(titles(&hub), ["Failed to remove project"]);

    // Nothing asked, nothing to confirm; an unknown project asks nothing.
    hub.dispatch("project.remove.confirm", json!({}));
    hub.dispatch("project.remove", json!({"projectKey": "env-1:gone"}));
    assert_eq!(hub.published("projectRemoval"), Json::Null);
}

#[test]
fn a_question_about_a_project_that_goes_away_meanwhile_is_withdrawn() {
    let (hub, _dir) = hub();
    shell(&hub, &[("p1", "/w/p1")]);
    hub.dispatch("project.remove", json!({"projectKey": "env-1:p1"}));
    assert_ne!(hub.published("projectRemoval"), Json::Null);
    shell(&hub, &[]);
    assert_eq!(hub.published("projectRemoval"), Json::Null);
}

#[test]
fn a_removal_from_the_folder_explorer_is_confirmed_in_settings_on_that_project() {
    let (hub, _dir) = hub();
    shell(&hub, &[("p1", "/w/p1")]);
    hub.dispatch(
        "project.remove",
        json!({"projectKey": "env-1:p1", "inSettings": true}),
    );
    assert_eq!(hub.published("route")["section"], "/settings/projects");
    assert_eq!(hub.published("projectSettings")["status"], "ready");
    assert_ne!(hub.published("projectRemoval"), Json::Null);
}

#[derive(Clone, Debug)]
enum Op {
    Ask(usize),
    Cancel,
    Confirm,
    Vanish(usize),
    Return(usize),
    AnswerDelete(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        4 => (0usize..2).prop_map(Op::Ask),
        2 => Just(Op::Cancel),
        3 => Just(Op::Confirm),
        2 => (0usize..2).prop_map(Op::Vanish),
        2 => (0usize..2).prop_map(Op::Return),
        2 => any::<bool>().prop_map(Op::AnswerDelete),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    /// The question stands for the project asked about until it is answered,
    /// withdrawn or the project goes; only a confirmed one is deleted, once.
    #[test]
    fn a_removal_is_asked_once_and_only_a_confirmed_one_is_sent(
        ops in proptest::collection::vec(op(), 1..40),
    ) {
        let (hub, _dir) = self::hub();
        let ids = ["p0", "p1"];
        let mut present = [true, true];
        let mut asked: Option<usize> = None;
        let mut deletes: Vec<usize> = Vec::new();
        let mut unanswered = 0usize;
        let rows = |present: &[bool; 2]| -> Vec<(&str, String)> {
            ids.iter()
                .zip(present)
                .filter(|(_, here)| **here)
                .map(|(id, _)| (*id, format!("/w/{id}")))
                .collect()
        };
        let send = |present: &[bool; 2]| {
            let rows = rows(present);
            let rows: Vec<(&str, &str)> = rows.iter().map(|(i, r)| (*i, r.as_str())).collect();
            shell(&hub, &rows);
        };
        send(&present);
        for op in ops {
            match op {
                Op::Ask(i) => {
                    hub.dispatch("project.remove", json!({"projectKey": format!("env-1:{}", ids[i])}));
                    if present[i] {
                        asked = Some(i);
                    }
                }
                Op::Cancel => {
                    hub.dispatch("project.remove.cancel", json!({}));
                    asked = None;
                }
                Op::Confirm => {
                    hub.dispatch("project.remove.confirm", json!({}));
                    if let Some(i) = asked.take() {
                        deletes.push(i);
                        unanswered += 1;
                    }
                }
                Op::Vanish(i) => {
                    present[i] = false;
                    send(&present);
                    if asked == Some(i) {
                        asked = None;
                    }
                }
                Op::Return(i) => {
                    present[i] = true;
                    send(&present);
                }
                Op::AnswerDelete(ok) => {
                    if unanswered == 0 {
                        continue;
                    }
                    let index = hub.mc.pending(MUTATE).expect("a delete is waiting");
                    let result = if ok { Ok(json!({})) } else { Err(McError::new("busy")) };
                    hub.mc.reply(&hub.engine, index, result);
                    unanswered -= 1;
                }
            }
            let shown = hub.published("projectRemoval");
            match asked {
                Some(i) => prop_assert_eq!(&shown["projectKey"], &json!(format!("env-1:{}", ids[i]))),
                None => prop_assert_eq!(shown, Json::Null),
            }
            let sent: Vec<String> = hub
                .mc
                .calls
                .borrow()
                .iter()
                .filter(|(_, m, p)| m == MUTATE && p["type"] == "project.delete")
                .map(|(_, _, p)| p["projectId"].as_str().unwrap().to_owned())
                .collect();
            let expected: Vec<String> = deletes.iter().map(|i| ids[*i].to_owned()).collect();
            prop_assert_eq!(sent, expected);
        }
    }
}

/// A phone-like hub: local folder import is off, MC is elsewhere, and `env-1`
/// starts connected and online.
fn phone_hub() -> (Hub, tempfile::TempDir) {
    let dir = tempfile::tempdir().expect("a cache directory");
    let hub = Hub::with(Launch {
        mc_origin: Some("http://build-box:1".into()),
        cache_dir: Some(dir.path().to_owned()),
        allow_local_folder_import: false,
        ..Launch::default()
    });
    Bridge::of(&hub.engine).set_local_folder_import_enabled(&hub.engine, false);
    hal_c2_shell::controller::with::<hal_c2_shell::controllers::drafts::DraftController, _>(
        &hub.engine,
        |d, _| d.set_lands_on_draft(false),
    );
    hub.mc.set_ready(&hub.engine, true);
    shell(&hub, &[]);
    (hub, dir)
}

#[test]
fn phone_adds_folder_on_environment_without_local_folders_and_opens_draft() {
    let (hub, _dir) = phone_hub();
    assert_eq!(hub.published("sidebar")["localFolders"], false);
    // A path that lives only on the environment's machine, not on the phone.
    let path = "/remote/only/shop";
    hub.dispatch("project.add", json!({"path": path, "onEnvironment": true}));
    let index = hub.mc.pending(MUTATE).expect("the project is created");
    let call = hub.mc.calls.borrow()[index].clone();
    assert_eq!(call.0, "env-1");
    assert_eq!(call.2["type"], "project.create");
    assert_eq!(call.2["workspaceRoot"], path);
    let id = call.2["projectId"].as_str().unwrap().to_owned();
    hub.mc.reply(&hub.engine, index, Ok(json!({})));
    assert_ne!(hub.published("route")["kind"], "draft");
    shell(&hub, &[(&id, path)]);
    assert_eq!(hub.published("route")["kind"], "draft");
    assert!(titles(&hub).is_empty());
}

#[test]
fn phone_refusal_and_disconnected_mc_toast_and_keep_no_drafts() {
    let (hub, _dir) = phone_hub();
    hub.dispatch(
        "project.add",
        json!({"path": "/remote/only/shop", "onEnvironment": true}),
    );
    hub.mc
        .answer(&hub.engine, MUTATE, Err(McError::new("Disk is read-only")));
    assert_eq!(titles(&hub), ["Could not open folder"]);
    assert_eq!(
        hub.published("toasts")["items"][0]["description"],
        "Disk is read-only"
    );
    assert_ne!(hub.published("route")["kind"], "draft");
    assert!(hal_c2_shell::controllers::drafts::all(&hub.engine).is_empty());

    let (hub, _dir) = phone_hub();
    hub.mc.set_ready(&hub.engine, false);
    hub.dispatch(
        "project.add",
        json!({"path": "/remote/only/shop", "onEnvironment": true}),
    );
    assert!(hub.mc.pending(MUTATE).is_none());
    assert_eq!(titles(&hub), ["Could not open folder"]);
    assert_eq!(
        hub.published("toasts")["items"][0]["description"],
        "The environment is not connected."
    );
}

#[test]
fn phone_adding_existing_project_opens_latest_thread_and_owner_refusal_opens_it() {
    let (hub, _dir) = phone_hub();
    shell_with(&hub, &[("p1", "/remote/shop")], &[("t1", "p1")]);
    hub.dispatch(
        "project.add",
        json!({"path": "/remote/shop", "onEnvironment": true}),
    );
    assert!(hub.mc.pending(MUTATE).is_none());
    assert_eq!(hub.published("route")["kind"], "thread");
    assert_eq!(hub.published("route")["threadKey"], "env-1:t1");

    // Typed another way (detour/tilde): the MC refuses naming `projectId`,
    // and the shell opens that project instead of toasting.
    let (hub, _dir) = phone_hub();
    shell_with(&hub, &[("p1", "/remote/shop")], &[("t1", "p1")]);
    hub.dispatch(
        "project.add",
        json!({"path": "/remote/old/../shop", "onEnvironment": true}),
    );
    let index = hub.mc.pending(MUTATE).expect("sent to MC");
    hub.mc.reply(
        &hub.engine,
        index,
        Err(McError {
            message: "Project already exists".into(),
            detail: json!({"projectId": "p1"}),
        }),
    );
    assert!(titles(&hub).is_empty());
    assert_eq!(hub.published("route")["kind"], "thread");
    assert_eq!(hub.published("route")["threadKey"], "env-1:t1");
}

#[test]
fn on_environment_targets_named_environment_and_plain_add_stays_disabled_on_phone() {
    let (hub, _dir) = phone_hub();
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({
            "t": "shell",
            "mcs": [
                {"mc": "a", "online": true, "epoch": "e", "rev": 1,
                    "environment": {"environmentId": "env-1", "label": "Laptop"}},
                {"mc": "b", "online": true, "epoch": "e", "rev": 1,
                    "environment": {"environmentId": "env-2", "label": "Server"}},
            ],
            "rows": [],
        }),
    );
    // Without `onEnvironment`, local_folders is false so nothing happens.
    hub.dispatch("project.add", json!({"path": "/remote/ignored"}));
    hub.dispatch("project.folder.open", json!({"path": "/remote/ignored"}));
    assert!(hub.mc.pending(MUTATE).is_none());
    assert!(titles(&hub).is_empty());

    // Named environment as string value.
    hub.dispatch(
        "project.add",
        json!({"path": "/srv/app", "onEnvironment": "env-2"}),
    );
    let index = hub.mc.pending(MUTATE).expect("create sent to env-2");
    let call = hub.mc.calls.borrow()[index].clone();
    assert_eq!(call.0, "env-2");
    assert_eq!(call.2["workspaceRoot"], "/srv/app");

    // Offline peer environment toasts Environment unavailable and sends no RPC.
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({
            "t": "shell",
            "mcs": [
                {"mc": "a", "online": true, "epoch": "e", "rev": 2,
                    "environment": {"environmentId": "env-1", "label": "Laptop"}},
                {"mc": "b", "online": false, "epoch": "e", "rev": 2,
                    "environment": {"environmentId": "env-2", "label": "Server"}},
            ],
            "rows": [],
        }),
    );
    hub.dispatch(
        "project.add",
        json!({"path": "/srv/other", "onEnvironment": true, "environmentId": "env-2"}),
    );
    let creates = hub
        .mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, m, p)| m == MUTATE && p["type"] == "project.create")
        .count();
    assert_eq!(creates, 1);
    assert_eq!(titles(&hub), ["Environment unavailable"]);
}

#[derive(Clone, Debug)]
enum EnvTarget {
    Default,
    Named(usize),
    FlagWithId(usize),
}

#[derive(Clone, Debug)]
enum CreateOutcome {
    Ok,
    ErrPlain,
    ErrOwner,
    ErrUnknownOwner,
}

#[derive(Clone, Debug)]
enum AddOp {
    AddOnEnv { target: EnvTarget, path: usize },
    AddPlain { path: usize },
    FolderOpen { path: usize },
    SetLocalFolders(bool),
    SetReady(bool),
    SetEnvOnline(usize, bool),
    DeliverRow(usize),
    ReplyCreate { pick: usize, outcome: CreateOutcome },
}

fn env_target() -> impl Strategy<Value = EnvTarget> {
    prop_oneof![
        3 => Just(EnvTarget::Default),
        2 => (0usize..2).prop_map(EnvTarget::Named),
        2 => (0usize..2).prop_map(EnvTarget::FlagWithId),
    ]
}

fn create_outcome() -> impl Strategy<Value = CreateOutcome> {
    prop_oneof![
        4 => Just(CreateOutcome::Ok),
        2 => Just(CreateOutcome::ErrPlain),
        2 => Just(CreateOutcome::ErrOwner),
        1 => Just(CreateOutcome::ErrUnknownOwner),
    ]
}

fn add_op() -> impl Strategy<Value = AddOp> {
    prop_oneof![
        6 => (env_target(), 0usize..3).prop_map(|(target, path)| AddOp::AddOnEnv { target, path }),
        2 => (0usize..3).prop_map(|path| AddOp::AddPlain { path }),
        2 => (0usize..3).prop_map(|path| AddOp::FolderOpen { path }),
        2 => any::<bool>().prop_map(AddOp::SetLocalFolders),
        2 => any::<bool>().prop_map(AddOp::SetReady),
        2 => (0usize..2, any::<bool>()).prop_map(|(e, on)| AddOp::SetEnvOnline(e, on)),
        4 => (0usize..8).prop_map(AddOp::DeliverRow),
        5 => (0usize..8, create_outcome()).prop_map(|(pick, outcome)| AddOp::ReplyCreate { pick, outcome }),
    ]
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum ExpectedRoute {
    Home,
    Thread(String),
    Draft(String, String),
}

#[derive(Clone, Debug)]
struct PendingCreate {
    call_idx: usize,
    env: usize,
    path: usize,
    project_id: String,
    replied: bool,
    row_arrived: bool,
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    /// `project.add` with `onEnvironment` routes to the target environment's MC
    /// regardless of `local_folders`, opens existing projects without creating a
    /// duplicate, waits for the project row if the create reply arrives first
    /// (and opens immediately when the row arrived first), and leaves local
    /// folder actions ignored whenever `local_folders` is false.
    #[test]
    fn on_environment_add_respects_call_order_replies_and_local_folder_gating(
        ops in proptest::collection::vec(add_op(), 1..45),
    ) {
        let dir = tempfile::tempdir().expect("a cache directory");
        let hub = Hub::with(Launch {
            mc_origin: Some("http://127.0.0.1:1".into()),
            cache_dir: Some(dir.path().to_owned()),
            allow_local_folder_import: false,
            ..Launch::default()
        });
        Bridge::of(&hub.engine).set_local_folder_import_enabled(&hub.engine, false);
        hal_c2_shell::controller::with::<hal_c2_shell::controllers::drafts::DraftController, _>(
            &hub.engine,
            |d, _| d.set_lands_on_draft(false),
        );
        hub.mc.set_ready(&hub.engine, true);

        let envs = ["env-1", "env-2"];
        let mcs = ["a", "b"];
        let labels = ["Laptop", "Server"];
        let paths = ["/remote/existing", "/remote/alpha", "/remote/beta"];

        let mut local_folders = false;
        let mut ready = true;
        let mut env_online = [true, true];
        let mut rev = 0u64;
        // (env_idx, project_id, root)
        let mut store_projects: Vec<(usize, String, String)> = vec![
            (0, "p0".into(), paths[0].into()),
        ];
        // (env_idx, thread_id, project_id)
        let store_threads: Vec<(usize, String, String)> = vec![
            (0, "t0".into(), "p0".into()),
        ];
        let mut in_flight: Vec<PendingCreate> = Vec::new();
        let mut pending_created: Option<(String, String)> = None;
        let mut expected_calls: Vec<(String, String)> = Vec::new();
        let mut expected_toasts: Vec<String> = Vec::new();
        let mut expected_route = ExpectedRoute::Home;

        let send_shell = |hub: &Hub,
                          rev: &mut u64,
                          env_online: &[bool; 2],
                          projects: &[(usize, String, String)]| {
            *rev += 1;
            let mut rows: Vec<Json> = projects
                .iter()
                .map(|(e, id, root)| {
                    json!([mcs[*e], id, "project", {
                        "id": id,
                        "title": id,
                        "workspaceRoot": root,
                        "createdAt": AT,
                        "updatedAt": AT,
                    }])
                })
                .collect();
            for (e, tid, pid) in &store_threads {
                rows.push(json!([mcs[*e], tid, "thread", {
                    "id": tid,
                    "projectId": pid,
                    "title": tid,
                    "createdAt": AT,
                    "updatedAt": AT,
                    "modelSelection": {"instanceId": "claude", "model": "m"},
                }]));
            }
            hub.mc.frame(
                &hub.engine,
                "shell",
                "",
                json!({
                    "t": "shell",
                    "mcs": [
                        {"mc": mcs[0], "online": env_online[0], "epoch": "e", "rev": *rev,
                            "environment": {"environmentId": envs[0], "label": labels[0]}},
                        {"mc": mcs[1], "online": env_online[1], "epoch": "e", "rev": *rev,
                            "environment": {"environmentId": envs[1], "label": labels[1]}},
                    ],
                    "rows": rows,
                }),
            );
        };

        let open_existing = |env: usize,
                             pid: &str,
                             expected_route: &mut ExpectedRoute| {
            if let Some((_, tid, _)) = store_threads
                .iter()
                .find(|(e, _, p)| *e == env && p == pid)
            {
                *expected_route = ExpectedRoute::Thread(format!("{}:{tid}", envs[env]));
            } else {
                *expected_route = ExpectedRoute::Draft(envs[env].into(), pid.into());
            }
        };

        send_shell(&hub, &mut rev, &env_online, &store_projects);

        for op in ops {
            match op {
                AddOp::AddOnEnv { target, path } => {
                    let payload = match &target {
                        EnvTarget::Default => json!({"path": paths[path], "onEnvironment": true}),
                        EnvTarget::Named(e) => {
                            json!({"path": paths[path], "onEnvironment": envs[*e]})
                        }
                        EnvTarget::FlagWithId(e) => {
                            json!({"path": paths[path], "onEnvironment": true, "environmentId": envs[*e]})
                        }
                    };
                    hub.dispatch("project.add", payload);

                    let resolved = match target {
                        EnvTarget::Default => {
                            if !ready {
                                expected_toasts.insert(0, "Could not open folder".into());
                                None
                            } else {
                                Some(0)
                            }
                        }
                        EnvTarget::Named(e) | EnvTarget::FlagWithId(e) => {
                            if e == 0 && !ready {
                                expected_toasts.insert(0, "Could not open folder".into());
                                None
                            } else {
                                Some(e)
                            }
                        }
                    };
                    if let Some(e) = resolved {
                        if !env_online[e] {
                            expected_toasts.insert(0, "Environment unavailable".into());
                        } else if let Some((_, pid, _)) = store_projects
                            .iter()
                            .find(|(pe, _, root)| *pe == e && root == paths[path])
                            .cloned()
                        {
                            open_existing(e, &pid, &mut expected_route);
                        } else {
                            let call_idx = hub.mc.calls.borrow().len() - 1;
                            let pid = hub.mc.calls.borrow()[call_idx].2["projectId"]
                                .as_str()
                                .unwrap()
                                .to_owned();
                            expected_calls.push((envs[e].into(), paths[path].into()));
                            in_flight.push(PendingCreate {
                                call_idx,
                                env: e,
                                path,
                                project_id: pid,
                                replied: false,
                                row_arrived: false,
                            });
                        }
                    }
                }
                AddOp::AddPlain { path } => {
                    hub.dispatch("project.add", json!({"path": paths[path]}));
                    if local_folders {
                        expected_toasts.insert(0, "Could not open folder".into());
                    }
                }
                AddOp::FolderOpen { path } => {
                    hub.dispatch("project.folder.open", json!({"path": paths[path]}));
                    if local_folders {
                        expected_toasts.insert(0, "Could not open folder".into());
                    }
                }
                AddOp::SetLocalFolders(on) => {
                    Bridge::of(&hub.engine).set_local_folder_import_enabled(&hub.engine, on);
                    local_folders = on;
                }
                AddOp::SetReady(on) => {
                    hub.mc.set_ready(&hub.engine, on);
                    ready = on;
                }
                AddOp::SetEnvOnline(e, on) => {
                    env_online[e] = on;
                    send_shell(&hub, &mut rev, &env_online, &store_projects);
                }
                AddOp::DeliverRow(pick) => {
                    let candidates: Vec<usize> = in_flight
                        .iter()
                        .enumerate()
                        .filter(|(_, p)| {
                            !p.row_arrived
                                && !store_projects
                                    .iter()
                                    .any(|(pe, _, root)| *pe == p.env && root == paths[p.path])
                        })
                        .map(|(i, _)| i)
                        .collect();
                    if candidates.is_empty() {
                        continue;
                    }
                    let idx = candidates[pick % candidates.len()];
                    in_flight[idx].row_arrived = true;
                    let env = in_flight[idx].env;
                    let path = in_flight[idx].path;
                    let pid = in_flight[idx].project_id.clone();
                    store_projects.push((env, pid.clone(), paths[path].into()));
                    send_shell(&hub, &mut rev, &env_online, &store_projects);
                    if pending_created.as_ref() == Some(&(envs[env].into(), pid.clone())) {
                        pending_created = None;
                        expected_route = ExpectedRoute::Draft(envs[env].into(), pid);
                    }
                }
                AddOp::ReplyCreate { pick, outcome } => {
                    let unanswered: Vec<usize> = in_flight
                        .iter()
                        .enumerate()
                        .filter(|(_, p)| !p.replied)
                        .map(|(i, _)| i)
                        .collect();
                    if unanswered.is_empty() {
                        continue;
                    }
                    let idx = unanswered[pick % unanswered.len()];
                    in_flight[idx].replied = true;
                    let call_idx = in_flight[idx].call_idx;
                    let env = in_flight[idx].env;
                    let pid = in_flight[idx].project_id.clone();
                    let row_here = store_projects
                        .iter()
                        .any(|(e, id, _)| *e == env && id == &pid);
                    match outcome {
                        CreateOutcome::Ok => {
                            hub.mc.reply(&hub.engine, call_idx, Ok(json!({})));
                            if row_here {
                                expected_route = ExpectedRoute::Draft(envs[env].into(), pid);
                            } else {
                                pending_created = Some((envs[env].into(), pid));
                            }
                        }
                        CreateOutcome::ErrPlain => {
                            hub.mc.reply(
                                &hub.engine,
                                call_idx,
                                Err(McError::new("Disk is read-only")),
                            );
                            expected_toasts.insert(0, "Could not open folder".into());
                        }
                        CreateOutcome::ErrOwner => {
                            if let Some((_, owner_id, _)) = store_projects
                                .iter()
                                .find(|(e, _, _)| *e == env)
                                .cloned()
                            {
                                hub.mc.reply(
                                    &hub.engine,
                                    call_idx,
                                    Err(McError {
                                        message: "already exists".into(),
                                        detail: json!({"projectId": owner_id}),
                                    }),
                                );
                                open_existing(env, &owner_id, &mut expected_route);
                            } else {
                                hub.mc.reply(
                                    &hub.engine,
                                    call_idx,
                                    Err(McError::new("Disk is read-only")),
                                );
                                expected_toasts.insert(0, "Could not open folder".into());
                            }
                        }
                        CreateOutcome::ErrUnknownOwner => {
                            hub.mc.reply(
                                &hub.engine,
                                call_idx,
                                Err(McError {
                                    message: "already exists".into(),
                                    detail: json!({"projectId": "no-such-project"}),
                                }),
                            );
                            expected_toasts.insert(0, "Could not open folder".into());
                        }
                    }
                }
            }

            // 1. Every `project.create` call matches the model in exact order and target env.
            let sent: Vec<(String, String)> = hub
                .mc
                .calls
                .borrow()
                .iter()
                .filter(|(_, m, p)| m == MUTATE && p["type"] == "project.create")
                .map(|(e, _, p)| (e.clone(), p["workspaceRoot"].as_str().unwrap().to_owned()))
                .collect();
            prop_assert_eq!(sent, expected_calls.clone());

            // 2. Toasts match the model (newest first).
            prop_assert_eq!(titles(&hub), expected_toasts.clone());

            // 3. Active route matches the model.
            let route = hub.published("route");
            match &expected_route {
                ExpectedRoute::Home => prop_assert_eq!(&route["kind"], &json!("home")),
                ExpectedRoute::Thread(key) => {
                    prop_assert_eq!(&route["kind"], &json!("thread"));
                    prop_assert_eq!(&route["threadKey"], &json!(key));
                }
                ExpectedRoute::Draft(env, pid) => {
                    prop_assert_eq!(&route["kind"], &json!("draft"));
                    let draft_id = route["draftId"].as_str().unwrap();
                    let draft = hal_c2_shell::controllers::drafts::draft(&hub.engine, draft_id)
                        .expect("shown draft exists");
                    prop_assert_eq!(&draft.environment_id, env);
                    prop_assert_eq!(&draft.project_id, pid);
                }
            }
        }
    }
}
