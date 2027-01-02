//! `workspace`: the route thread's checkout, git status and editors
//! (WorkspaceController.cpp, features/source-control/, features/threads/).

use std::path::PathBuf;
use std::rc::Rc;

use hal_c2_shell::Launch;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::sidebar::Sidebar;
use hal_c2_shell::controllers::thread_menu::COPY_REFERENCE;
use hal_c2_shell::controllers::workspace::{self, Checkout};
use hal_c2_shell::json::Json;
use ljos::prelude::{Platform, RecordedUrls};
use serde_json::json;

use crate::Hub;
use crate::page::{failure, last, toasts};

pub const AT: &str = "2026-03-01T00:00:00Z";

/// Member `a` serving env-1 with `rows` ([mc, id, kind, row]).
pub fn shell(hub: &Hub, rows: Vec<Json>) {
    hub.mc.frame(&hub.engine, "shell", "", shell_frame(rows));
}

/// The `shell` frame of [`shell`].
pub fn shell_frame(rows: Vec<Json>) -> Json {
    json!({"t": "shell",
        "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
                 "environment": {"environmentId": "env-1", "label": "env-1"}}],
        "rows": rows})
}

/// Project p1 at /w/p, with `extra` fields.
pub fn project(extra: Json) -> Json {
    let mut row = json!({"id": "p1", "title": "Project", "workspaceRoot": "/w/p",
        "createdAt": AT, "updatedAt": AT});
    if let Json::Object(extra) = extra {
        row.as_object_mut().unwrap().extend(extra);
    }
    json!(["a", "p1", "project", row])
}

/// Thread `id` of p1 on `branch`, in `worktree` when given.
pub fn thread(id: &str, branch: &str, worktree: Option<&str>) -> Json {
    json!(["a", id, "thread", {"id": id, "projectId": "p1", "title": format!("Thread {id}"),
        "branch": branch, "worktreePath": worktree, "createdAt": AT, "updatedAt": AT}])
}

/// The cluster's member `a` serving env-1 with project p1 at /w/p and its
/// thread t1 (on `branch`, in `worktree` when given).
pub fn seed(hub: &Hub, branch: &str, worktree: Option<&str>) {
    shell(
        hub,
        vec![project(json!({})), thread("t1", branch, worktree)],
    );
}

/// A fresh folder for `test`'s files, under the target's.
pub fn scratch(test: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join("hub-workspace")
        .join(test);
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// A hub started with `launch` that follows the cluster.
pub fn clustered(launch: Launch) -> Hub {
    Hub::with(Launch {
        mc_origin: Some("http://127.0.0.1:1".into()),
        ..launch
    })
}

/// A hub showing env-1:t1.
pub fn on_thread(branch: &str, worktree: Option<&str>) -> Hub {
    on_thread_with(Launch::default(), branch, worktree)
}

/// A hub started with `launch` (following the cluster) showing env-1:t1.
pub fn on_thread_with(launch: Launch, branch: &str, worktree: Option<&str>) -> Hub {
    let hub = clustered(launch);
    seed(&hub, branch, worktree);
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    hub
}

fn vcs(hub: &Hub) -> Vec<Json> {
    hub.mc
        .subscriptions()
        .into_iter()
        .map(|(_, shape)| shape)
        .filter(|shape| shape["type"] == "vcs")
        .collect()
}

pub fn snapshot(hub: &Hub, branch: &str, pr: Json) {
    hub.mc.frame(
        &hub.engine,
        "vcs",
        "env-1",
        json!({"t": "vcs", "event": {"_tag": "snapshot",
            "local": {"isRepo": true, "refName": branch, "hasWorkingTreeChanges": true,
                      "workingTree": {"files": [
                          {"path": "a.rs", "insertions": 1, "deletions": 0},
                          {"path": "b.rs", "insertions": 2, "deletions": 1},
                          {"path": "c.rs", "insertions": 0, "deletions": 4}],
                          "insertions": 3, "deletions": 5}},
            "remote": {"hasUpstream": true, "aheadCount": 2, "behindCount": 1, "pr": pr}}}),
    );
}

pub fn editors(hub: &Hub, available: &[&str]) {
    hub.mc.frame(
        &hub.engine,
        "config",
        "",
        json!({"t": "config", "config": {"availableEditors": available, "keybindingRules": []}}),
    );
}

#[test]
fn the_route_thread_publishes_its_project_and_follows_its_checkout() {
    let hub = on_thread("main", None);
    let state = hub.published("workspace");
    assert_eq!(state["threadKey"], "env-1:t1");
    assert_eq!(state["projectTitle"], "Project");
    assert_eq!(state["projectRoot"], "/w/p");
    assert_eq!(state["threadTitle"], "Thread t1");
    assert_eq!(state["isDraft"], false);
    assert_eq!(state["branch"], "main");
    assert_eq!(state["git"], Json::Null);
    let place = workspace::place(&hub.engine).expect("a place");
    assert_eq!(place.cwd(), "/w/p");
    assert_eq!(
        vcs(&hub),
        [json!({"type": "vcs", "environment": "env-1", "cwd": "/w/p"})]
    );

    // Leaving the thread stops following it.
    hub.dispatch("usage.open", json!({}));
    assert_eq!(hub.published("workspace"), Json::Null);
    assert!(workspace::place(&hub.engine).is_none());
    assert!(vcs(&hub).is_empty());
}

#[test]
fn a_worktree_thread_follows_its_worktree() {
    let hub = on_thread("feature", Some("/w/p-feature"));
    assert_eq!(
        vcs(&hub),
        [json!({"type": "vcs", "environment": "env-1", "cwd": "/w/p-feature"})]
    );
    assert_eq!(hub.published("workspace")["worktreePath"], "/w/p-feature");
    assert_eq!(hub.published("workspace")["envModeLabel"], "Worktree");
}

#[test]
fn the_checkout_status_fills_git_and_its_pull_request_opens_in_the_browser() {
    let hub = on_thread("main", None);
    let opened = RecordedUrls::default();
    Platform::of(&hub.engine).set_open_url(Rc::new(opened.clone()));
    snapshot(
        &hub,
        "feature",
        json!({"number": 7, "title": "Add it", "url": "https://github.com/a/b/pull/7", "state": "open"}),
    );
    let state = hub.published("workspace");
    assert_eq!(state["branch"], "feature");
    assert_eq!(
        state["git"],
        json!({"isRepo": true, "hasWorkingTreeChanges": true, "changedFiles": 3,
               "aheadCount": 2, "behindCount": 1,
               "hasUpstream": true,
               "pullRequest": {"number": 7, "title": "Add it", "url": "https://github.com/a/b/pull/7", "state": "open"}})
    );
    assert_eq!(state["canOpenPullRequest"], true);
    hub.dispatch("workspace.openPullRequest", json!({}));
    assert_eq!(opened.urls(), ["https://github.com/a/b/pull/7"]);

    // The upstream's name comes and goes with its counts.
    let remote = |remote: Json| {
        let event = json!({"_tag": "remoteUpdated", "remote": remote});
        hub.mc.frame(
            &hub.engine,
            "vcs",
            "env-1",
            json!({"t": "vcs", "event": event}),
        );
    };
    remote(json!({"hasUpstream": true, "aheadCount": 2, "upstreamRef": "main"}));
    assert_eq!(hub.published("workspace")["git"]["upstreamRef"], "main");

    // A remote update keeps the local half.
    remote(json!({"hasUpstream": false}));
    let state = hub.published("workspace");
    assert!(
        state["git"].get("upstreamRef").is_none(),
        "{}",
        state["git"]
    );
    assert_eq!(state["branch"], "feature");
    assert_eq!(state["git"]["pullRequest"], Json::Null);
    assert_eq!(state["canOpenPullRequest"], false);

    // An unreachable member ends the watch with its reason.
    hub.mc.frame(
        &hub.engine,
        "vcs",
        "env-1",
        json!({"t": "error", "reason": "member a is offline"}),
    );
    assert_eq!(workspace::git_error(&hub.engine), "member a is offline");
    assert_eq!(hub.published("workspace")["git"], Json::Null);
}

#[test]
fn copy_reference_offers_the_branch_pull_request_of_the_route_thread() {
    let hub = on_thread("main", None);
    let title = |hub: &Hub| {
        Commands::of(&hub.engine)
            .rows()
            .into_iter()
            .find(|r| r.command == COPY_REFERENCE)
            .map(|r| (r.title, r.description))
            .unwrap()
    };
    assert_eq!(title(&hub), ("Copy thread ID".into(), "Thread t1".into()));
    snapshot(
        &hub,
        "main",
        json!({"number": 7, "title": "Add it", "url": "https://github.com/a/b/pull/7", "state": "open"}),
    );
    assert_eq!(
        title(&hub),
        (
            "Copy PR link".into(),
            "https://github.com/a/b/pull/7".into()
        )
    );
}

#[test]
fn open_in_editor_uses_the_environments_editors_and_remembers_the_choice() {
    let launch = Launch {
        config_dir: Some(scratch("editors")),
        ..Launch::default()
    };
    let hub = on_thread_with(launch, "main", None);
    hub.mc.set_ready(&hub.engine, true);
    editors(&hub, &["zed", "cursor", "file-manager"]);
    let state = hub.published("workspace");
    assert_eq!(
        state["editors"],
        json!([{"id": "cursor", "label": "Cursor"}, {"id": "zed", "label": "Zed"},
               {"id": "file-manager", "label": "File Manager"}])
    );
    assert_eq!(state["preferredEditorId"], "cursor");

    hub.dispatch("workspace.openInEditor", json!({"editorId": "zed"}));
    assert_eq!(
        last(&hub, "env-1", "shell.openInEditor"),
        json!({"cwd": "/w/p", "editor": "zed"})
    );
    assert_eq!(hub.published("workspace")["preferredEditorId"], "zed");

    // A file of the checkout opens in the preferred editor.
    hub.dispatch("workspace.openFile", json!({"path": "src/a.rs"}));
    assert_eq!(
        last(&hub, "env-1", "shell.openInEditor"),
        json!({"cwd": "/w/p/src/a.rs", "editor": "zed"})
    );

    // One the machine lacks is not asked for.
    let before = hub.mc.methods().len();
    hub.dispatch("workspace.openInEditor", json!({"editorId": "vscode"}));
    assert_eq!(hub.mc.methods().len(), before);

    hub.mc
        .answer(&hub.engine, "shell.openInEditor", Err(failure("no zed")));
    assert!(toasts(&hub).contains(&("Failed to open in editor.".into(), "no zed".into())));
}

#[test]
fn a_changed_file_of_a_nested_project_opens_from_the_repository_top() {
    let hub = on_thread("main", None);
    hub.mc.set_ready(&hub.engine, true);
    editors(&hub, &["zed"]);
    hub.mc.frame(
        &hub.engine,
        "vcs",
        "env-1",
        json!({"t": "vcs", "event": {"_tag": "snapshot",
            "local": {"isRepo": true, "refName": "main",
                      "workingTree": {"rootPath": "/w", "files": [
                          {"path": "p/src/a.rs", "insertions": 1, "deletions": 0}],
                          "insertions": 1, "deletions": 0}},
            "remote": {}}}),
    );
    hub.dispatch("workspace.openFile", json!({"path": "p/src/a.rs"}));
    assert_eq!(
        last(&hub, "env-1", "shell.openInEditor"),
        json!({"cwd": "/w/p/src/a.rs", "editor": "zed"})
    );
}

#[test]
fn a_file_with_no_editor_to_open_it_says_so() {
    let hub = on_thread("main", None);
    editors(&hub, &[]);
    hub.dispatch("workspace.openFile", json!({"path": "src/a.rs"}));
    assert!(!hub.mc.methods().iter().any(|m| m == "shell.openInEditor"));
    assert!(toasts(&hub).contains(&(
        "Editor opening is unavailable.".into(),
        "An error occurred.".into()
    )));
}

#[test]
fn the_title_menu_is_the_threads_and_a_drafts_own() {
    let hub = on_thread("main", None);
    hub.dispatch("workspace.titleMenu", json!({"x": 4, "y": 8}));
    let menu = hub.published("menu");
    assert!(
        menu["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|i| i["id"] == "new-thread-on-branch")
    );

    // "New thread on this branch" starts a draft there, on the thread's
    // branch.
    hub.dispatch(
        "menu.select",
        json!({"requestId": menu["requestId"], "id": "new-thread-on-branch"}),
    );
    let state = hub.published("workspace");
    assert_eq!(state["isDraft"], true);
    assert_eq!(state["branch"], "main");
    assert_eq!(state["envMode"], "local");
    let draft = workspace::place(&hub.engine).unwrap().draft_id;
    assert_eq!(
        workspace::checkout(&hub.engine, &draft),
        Checkout {
            branch: Some("main".into()),
            ..Checkout::default()
        }
    );

    // A draft's is the drafts' menu.
    hub.dispatch("workspace.titleMenu", json!({"x": 4, "y": 8}));
    let menu = hub.published("menu");
    assert_eq!(menu["items"][0]["label"], "Delete draft");
    assert_eq!(menu["items"].as_array().unwrap().len(), 1);
}

/// The phone's bar names the panels it has no room for: the thread's menu
/// opens those, and only those.
#[test]
fn the_title_menu_opens_the_panels_the_bar_has_no_room_for() {
    let ids = |menu: &Json| -> Vec<String> {
        menu["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|i| i["id"].as_str().unwrap().to_owned())
            .filter(|id| id.starts_with("panel-"))
            .collect()
    };
    let hub = on_thread("main", None);
    hub.dispatch("workspace.titleMenu", json!({"x": 4, "y": 8}));
    let menu = hub.published("menu");
    assert_eq!(ids(&menu), Vec::<String>::new());
    hub.dispatch(
        "menu.select",
        json!({"requestId": menu["requestId"], "id": null}),
    );

    hub.dispatch(
        "workspace.titleMenu",
        json!({"x": 4, "y": 8, "panels": ["files", "pull-requests"]}),
    );
    let menu = hub.published("menu");
    assert_eq!(ids(&menu), ["panel-files", "panel-pull-requests"]);
    assert_eq!(menu["items"][0]["id"], "panel-files");
    hub.dispatch(
        "menu.select",
        json!({"requestId": menu["requestId"], "id": "panel-files"}),
    );
    let panel = hub.published("panel");
    assert_eq!(panel["tabs"][0]["kind"], "files", "{panel}");
}

#[test]
fn a_worktree_threads_branch_starts_a_draft_in_that_worktree() {
    let hub = on_thread("feature", Some("/w/p-feature"));
    hub.dispatch("workspace.titleMenu", json!({"x": 0, "y": 0}));
    let menu = hub.published("menu");
    hub.dispatch(
        "menu.select",
        json!({"requestId": menu["requestId"], "id": "new-thread-on-branch"}),
    );
    let place = workspace::place(&hub.engine).unwrap();
    assert_eq!(place.worktree_path, "/w/p-feature");
    let launch = workspace::launch(&hub.engine, &place.draft_id);
    assert_eq!(
        Json::Object(launch.strategy),
        json!({"type": "existing_worktree", "worktreePath": "/w/p-feature", "branch": "feature"})
    );
}

#[test]
fn a_new_worktree_draft_needs_a_base_branch() {
    let hub = Hub::clustered();
    seed(&hub, "main", None);
    hub.dispatch("thread.new", json!(null));
    let draft = workspace::place(&hub.engine).expect("a draft").draft_id;
    assert!(!draft.is_empty());
    hub.dispatch("workspace.envMode.set", json!({"mode": "worktree"}));
    assert_eq!(hub.published("workspace")["envModeLabel"], "New worktree");
    assert_eq!(
        workspace::launch(&hub.engine, &draft).problem,
        "Select a base branch before sending in New worktree mode."
    );
    snapshot(&hub, "main", json!(null));
    hub.dispatch("workspace.startFromOrigin.set", json!({"enabled": true}));
    assert_eq!(
        Json::Object(workspace::launch(&hub.engine, &draft).strategy),
        json!({"type": "worktree", "baseRef": "main", "startFromOrigin": true})
    );
    workspace::forget_draft(&hub.engine, &draft);
    assert_eq!(
        workspace::checkout(&hub.engine, &draft),
        Checkout::default()
    );
}

#[test]
fn picking_a_branch_switches_the_checkout_and_names_it_on_the_thread() {
    let hub = on_thread("main", None);
    snapshot(&hub, "main", json!(null));
    hub.dispatch("workspace.branch.search", json!({"query": "fea"}));
    assert_eq!(
        last(&hub, "env-1", "vcs.listRefs"),
        json!({"cwd": "/w/p", "limit": 100, "query": "fea"})
    );
    assert_eq!(hub.published("workspace")["branchesLoading"], true);
    hub.mc.answer(
        &hub.engine,
        "vcs.listRefs",
        Ok(
            json!({"refs": [{"name": "feature"}, {"name": "origin/fix", "isRemote": true}],
                  "totalCount": 2}),
        ),
    );
    let state = hub.published("workspace");
    assert_eq!(state["branchesLoading"], false);
    assert_eq!(state["branches"][1]["name"], "origin/fix");

    hub.dispatch("workspace.branch.select", json!({"name": "origin/fix"}));
    assert_eq!(
        last(&hub, "env-1", "vcs.switchRef"),
        json!({"cwd": "/w/p", "refName": "origin/fix"})
    );
    let state = hub.published("workspace");
    assert_eq!(state["branchSwitchPending"], true);
    assert_eq!(state["branch"], "fix");
    // One switch at a time.
    hub.dispatch("workspace.branch.select", json!({"name": "feature"}));
    assert_eq!(
        hub.mc
            .methods()
            .iter()
            .filter(|m| *m == "vcs.switchRef")
            .count(),
        1
    );

    hub.mc
        .answer(&hub.engine, "vcs.switchRef", Ok(json!({"refName": "fix"})));
    let mut command = last(&hub, "env-1", "orchestration.dispatchCommand");
    command.as_object_mut().unwrap().remove("commandId");
    assert_eq!(
        command,
        json!({"type": "thread.metadata.update", "threadId": "t1", "branch": "fix", "worktreePath": null})
    );
    assert_eq!(hub.published("workspace")["branchSwitchPending"], false);
    assert_eq!(hub.published("workspace")["branch"], "fix");
}

#[test]
fn a_refused_switch_goes_back_to_the_branch_before() {
    let hub = on_thread("main", None);
    snapshot(&hub, "main", json!(null));
    hub.dispatch("workspace.branch.search", json!({"query": ""}));
    hub.mc.answer(
        &hub.engine,
        "vcs.listRefs",
        Ok(json!({"refs": [{"name": "feature"}]})),
    );
    hub.dispatch("workspace.branch.select", json!({"name": "feature"}));
    assert_eq!(hub.published("workspace")["branch"], "feature");
    hub.mc
        .answer(&hub.engine, "vcs.switchRef", Err(failure("dirty tree")));
    assert_eq!(hub.published("workspace")["branch"], "main");
    assert!(toasts(&hub).contains(&("Failed to switch ref.".into(), "dirty tree".into())));
}

/// The folder of project p1 in the repository at /w/shop: git names the
/// checkout by the repository's top folder, never by this one.
const PACKAGE: &str = "/w/shop/packages/app";

/// A hub showing env-1:t1, whose agent has a session, of the project in a
/// folder of its repository; its branch list read, holding `refs`.
fn in_a_package(branch: &str, worktree: Option<&str>, refs: Json) -> Hub {
    let hub = clustered(Launch::default());
    let mut row = thread("t1", branch, worktree);
    row[3]["activeProviderThreadId"] = json!("session-1");
    shell(&hub, vec![project(json!({"workspaceRoot": PACKAGE})), row]);
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    snapshot(&hub, branch, json!(null));
    hub.dispatch("workspace.branch.search", json!({"query": ""}));
    hub.mc
        .answer(&hub.engine, "vcs.listRefs", Ok(json!({"refs": refs})));
    hub
}

/// The commands sent, without their ids.
fn commands(hub: &Hub) -> Vec<Json> {
    let calls = hub.mc.calls.borrow();
    calls
        .iter()
        .filter(|(_, method, _)| method == "orchestration.dispatchCommand")
        .map(|(_, _, command)| {
            let mut command = command.clone();
            command.as_object_mut().unwrap().remove("commandId");
            command
        })
        .collect()
}

fn moved(branch: &str, worktree: Option<&str>) -> Json {
    json!({"type": "thread.metadata.update", "threadId": "t1", "branch": branch,
           "worktreePath": worktree})
}

fn detached() -> Json {
    json!({"type": "provider-session.detach", "threadId": "t1", "reason": "client-requested"})
}

/// #4345: it became a worktree thread at the repository's top folder, and its
/// agent was detached.
#[test]
fn a_package_threads_own_branch_keeps_it_in_the_project_folder() {
    let refs = json!([
        {"name": "main", "current": true, "isDefault": true, "worktreePath": "/w/shop"},
        {"name": "fix", "current": false, "worktreePath": "/w/shop-fix"},
    ]);
    let hub = in_a_package("main", None, refs.clone());
    hub.dispatch("workspace.branch.select", json!({"name": "main"}));
    assert_eq!(commands(&hub), [moved("main", None)]);

    // Another checkout's branch still moves it there.
    let hub = in_a_package("main", None, refs);
    hub.dispatch("workspace.branch.select", json!({"name": "fix"}));
    assert_eq!(
        commands(&hub),
        [detached(), moved("fix", Some("/w/shop-fix"))]
    );
}

/// A worktree thread's list marks the worktree's own branch as current, so
/// the project's folder is asked which one it is on.
#[test]
fn a_worktree_thread_goes_back_to_the_folder_of_its_package() {
    let refs = json!([
        {"name": "fix", "current": true, "worktreePath": "/w/shop-fix"},
        {"name": "main", "current": false, "isDefault": true, "worktreePath": "/w/shop"},
        {"name": "old", "current": false, "worktreePath": "/w/shop-old"},
    ]);
    let ask = |hub: &Hub, name: &str| {
        hub.dispatch("workspace.branch.select", json!({"name": name}));
        assert_eq!(
            last(hub, "env-1", "vcs.listRefs"),
            json!({"cwd": PACKAGE, "limit": 100, "query": name})
        );
        assert_eq!(hub.published("workspace")["branchSwitchPending"], true);
        assert_eq!(commands(hub), Vec::<Json>::new());
    };
    let answer = |hub: &Hub, name: &str, current: bool| {
        let refs = json!([{"name": name, "current": current, "worktreePath": "/w/any"}]);
        hub.mc
            .answer(&hub.engine, "vcs.listRefs", Ok(json!({"refs": refs})));
        assert_eq!(hub.published("workspace")["branchSwitchPending"], false);
    };

    let hub = in_a_package("fix", Some("/w/shop-fix"), refs.clone());
    ask(&hub, "main");
    answer(&hub, "main", true);
    assert_eq!(commands(&hub), [detached(), moved("main", None)]);

    // A third checkout's branch is not the project folder's.
    let hub = in_a_package("fix", Some("/w/shop-fix"), refs.clone());
    ask(&hub, "old");
    answer(&hub, "old", false);
    assert_eq!(
        commands(&hub),
        [detached(), moved("old", Some("/w/shop-old"))]
    );

    // Not known, not moved.
    let hub = in_a_package("fix", Some("/w/shop-fix"), refs.clone());
    ask(&hub, "main");
    hub.mc
        .answer(&hub.engine, "vcs.listRefs", Err(failure("no answer")));
    assert_eq!(commands(&hub), Vec::<Json>::new());
    let state = hub.published("workspace");
    assert_eq!(state["branch"], "fix");
    assert_eq!(state["branchSwitchPending"], false);
    assert!(toasts(&hub).contains(&("Failed to switch ref.".into(), "no answer".into())));

    // The user left the thread meanwhile: what is shown now does not move.
    let hub = in_a_package("fix", Some("/w/shop-fix"), refs);
    ask(&hub, "main");
    hub.dispatch("thread.new", json!(null));
    answer(&hub, "main", true);
    assert_eq!(commands(&hub), Vec::<Json>::new());
}

/// A thread #4345 moved to the repository's top folder can come back.
#[test]
fn a_thread_at_the_top_of_its_repository_goes_back_to_its_package() {
    let hub = in_a_package(
        "main",
        Some("/w/shop"),
        json!([{"name": "main", "current": true, "worktreePath": "/w/shop"}]),
    );
    hub.dispatch("workspace.branch.select", json!({"name": "main"}));
    hub.mc.answer(
        &hub.engine,
        "vcs.listRefs",
        Ok(json!({"refs": [{"name": "main", "current": true, "worktreePath": "/w/shop"}]})),
    );
    assert_eq!(commands(&hub), [detached(), moved("main", None)]);
}

/// Two members: `a` serving env-1 (the shell's own MC) and `b` serving env-2
/// with project p2 at /w/q and its thread t2.
fn two_members(hub: &Hub) {
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [
            {"mc": "a", "online": true, "epoch": "e", "rev": 1,
             "environment": {"environmentId": "env-1", "label": "env-1"}},
            {"mc": "b", "online": true, "epoch": "e", "rev": 1,
             "environment": {"environmentId": "env-2", "label": "env-2"}},
        ], "rows": [
            ["b", "p2", "project", {"id": "p2", "title": "Q", "workspaceRoot": "/w/q",
                "createdAt": AT, "updatedAt": AT}],
            ["b", "t2", "thread", {"id": "t2", "projectId": "p2", "title": "Thread t2",
                "createdAt": AT, "updatedAt": AT}],
        ]}),
    );
}

/// Another member's files open in an editor of this machine through the
/// folder the shell's MC on this machine mounts for them (files.localPath);
/// one it cannot mount says why (features/files/files-on-another-machine.feature).
#[test]
fn another_members_files_open_here_through_the_folder_the_mc_mounts() {
    let hub = clustered(Launch::default());
    hub.mc.set_ready(&hub.engine, true);
    two_members(&hub);
    hub.dispatch("thread.open", json!({"key": "env-2:t2"}));
    editors(&hub, &["zed"]);

    hub.dispatch("workspace.openInEditor", json!({"editorId": "zed"}));
    assert_eq!(
        last(&hub, "env-1", "files.localPath"),
        json!({"environmentId": "env-2", "path": "/w/q"})
    );
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        "files.localPath",
        Ok(json!({"path": "/m/env-2/w/q"})),
    );
    assert_eq!(
        last(&hub, "env-1", "shell.openInEditor"),
        json!({"cwd": "/m/env-2/w/q", "editor": "zed"})
    );
    assert!(hub.mc.pending_on("env-2", "shell.openInEditor").is_none());

    // The MC says why it mounts nothing.
    hub.dispatch("workspace.openInEditor", json!({"editorId": "zed"}));
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        "files.localPath",
        Ok(json!({"path": "", "message": "sshfs is not installed."})),
    );
    assert!(toasts(&hub).contains(&("sshfs is not installed.".into(), String::new())));

    // An MC from before files.localPath.
    hub.dispatch("workspace.openInEditor", json!({"editorId": "zed"}));
    hub.mc.answer_on(
        &hub.engine,
        "env-1",
        "files.localPath",
        Err(failure("unknown method")),
    );
    assert!(toasts(&hub).contains(&(workspace::FILES_ELSEWHERE.into(), String::new())));
}

/// An MC on another machine (reached over the network, or behind an SSH
/// forward) starts nothing here and mounts nothing: the user is told.
#[test]
fn files_of_an_mc_on_another_machine_do_not_open_here() {
    let hub = Hub::with(Launch {
        mc_origin: Some("http://192.168.1.20:1".into()),
        ..Launch::default()
    });
    hub.mc.set_ready(&hub.engine, true);
    seed(&hub, "main", None);
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    editors(&hub, &["zed"]);
    hub.dispatch("workspace.openInEditor", json!({"editorId": "zed"}));
    let methods = hub.mc.methods();
    assert!(
        !methods
            .iter()
            .any(|m| m == "shell.openInEditor" || m == "files.localPath")
    );
    assert!(toasts(&hub).contains(&(
        workspace::FILES_ELSEWHERE.into(),
        "An error occurred.".into()
    )));
}

/// The thread's row with `title` alone, on member `mc`.
fn titled(mc: &str, id: &str, title: &str) -> Json {
    json!([mc, id, "thread", {"id": id, "projectId": "p1", "title": title,
        "createdAt": AT, "updatedAt": AT}])
}

/// The renames the MC was asked for: environment, thread and title.
fn renames(hub: &Hub) -> Vec<Json> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, _, p)| p["type"] == "thread.metadata.update")
        .map(|(environment, _, p)| json!([environment, p["threadId"], p["title"]]))
        .collect()
}

/// Snoozing the thread shown opens the next one, or a new thread when none is
/// left, once the MC answers. A rename begun before that still names the
/// thread its editor was opened on.
#[test]
fn a_rename_begun_before_a_snooze_lands_reaches_its_own_thread() {
    for next in [Some("t2"), None] {
        let hub = clustered(Launch::default());
        hub.mc.set_ready(&hub.engine, true);
        let mut rows = vec![project(json!({})), titled("a", "t1", "One")];
        rows.extend(next.map(|id| titled("a", id, "Two")));
        shell(&hub, rows);
        hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
        hub.with_controller::<Sidebar, _>(|sidebar, engine| {
            sidebar.snooze(engine, "env-1:t1", "2099-01-01T09:00:00.000Z")
        });
        hub.dispatch("workspace.rename.begin", json!({"threadKey": "env-1:t1"}));
        let edited = hub.published("workspace")["threadKey"].clone();
        assert_eq!(edited, "env-1:t1");

        hub.mc
            .answer(&hub.engine, "orchestration.dispatchCommand", Ok(json!({})));
        let shown = hub.published("workspace");
        match next {
            Some(id) => assert_eq!(shown["threadKey"], format!("env-1:{id}")),
            None => assert_eq!(shown["isDraft"], true),
        }
        // The title the next thread has is still a new one for this thread.
        hub.dispatch(
            "workspace.rename",
            json!({"threadKey": edited, "title": " Two "}),
        );
        assert_eq!(renames(&hub), [json!(["env-1", "t1", "Two"])]);
    }
}

/// A thread that moved to another machine while its title was edited is
/// renamed there.
#[test]
fn a_rename_follows_its_thread_to_another_machine() {
    let hub = on_thread("main", None);
    let mcs = [("a", "env-1"), ("b", "env-2")].map(|(mc, environment)| {
        json!({"mc": mc, "online": true, "epoch": "e", "rev": 2,
            "environment": {"environmentId": environment, "label": environment}})
    });
    let record = json!(["a", "t1", "thread",
        {"id": "t1", "movedTo": {"environmentId": "env-2"}}]);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": mcs,
            "rows": [project(json!({})), record, titled("b", "t1", "One")]}),
    );
    hub.dispatch(
        "workspace.rename",
        json!({"threadKey": "env-1:t1", "title": "Two"}),
    );
    assert_eq!(renames(&hub), [json!(["env-2", "t1", "Two"])]);
}

/// A shell's own editor that sends the title alone renames the thread shown.
#[test]
fn a_rename_without_a_thread_is_the_shown_ones() {
    let hub = on_thread("main", None);
    hub.dispatch("workspace.rename", json!({"title": "Two"}));
    assert_eq!(renames(&hub), [json!(["env-1", "t1", "Two"])]);
}
