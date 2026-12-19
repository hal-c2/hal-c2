//! Settings → Scheduled Tasks (`scheduledTasks`).

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::scheduled_tasks::{relative_label, schedule_label};
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::{answer, count, failure, last, open, send_config, toasts};

const SECTION: &str = "/settings/scheduled-tasks";
const UPSERT: &str = "scheduledTasks.upsert";

fn state(hub: &Hub) -> serde_json::Value {
    hub.published("scheduledTasks")
}

/// A hub in a cluster of one MC with a project, so the editor has somewhere
/// to put a task.
fn clustered() -> (Hub, tempfile::TempDir) {
    let dir = tempfile::tempdir().unwrap();
    let hub = Hub::with(Launch {
        mc_origin: Some("http://127.0.0.1:3773".into()),
        cache_dir: Some(dir.path().to_owned()),
        ..Launch::default()
    });
    hub.mc.set_ready(&hub.engine, true);
    send_config(&hub, json!({"settings": {}, "providers": []}), 1);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell",
               "mcs": [{"mc": "mc-1",
                        "environment": {"environmentId": "env-1", "label": "Laptop", "capabilities": {}},
                        "online": true, "epoch": "e1", "rev": 1}],
               "rows": [["mc-1", "p1", "project",
                         {"id": "p1", "title": "Ljos", "workspaceRoot": "/w/ljos"}]]}),
    );
    (hub, dir)
}

fn task(id: &str, enabled: bool) -> serde_json::Value {
    json!({"id": id, "title": format!("Task {id}"), "prompt": "do it", "enabled": enabled,
           "schedule": {"type": "fixed_time", "timeOfDay": "09:00", "weekdays": [1, 2, 3, 4, 5]},
           "projectId": "p1", "workspaceStrategy": {"type": "root"},
           "modelSelection": {"instanceId": "codex", "model": "gpt-x"},
           "lastRunStatus": ""})
}

fn listed(hub: &Hub, tasks: &[serde_json::Value]) {
    hub.mc.frame(
        &hub.engine,
        "scheduledTasks",
        "",
        json!({"t": "scheduledTasks", "tasks": tasks}),
    );
}

fn ready(tasks: &[serde_json::Value]) -> (Hub, tempfile::TempDir) {
    let (hub, dir) = clustered();
    open(&hub, SECTION);
    listed(&hub, tasks);
    (hub, dir)
}

fn draft(editor_state: &serde_json::Value) -> serde_json::Value {
    let mut draft = editor_state["draft"].clone();
    draft["title"] = json!("Nightly");
    draft["prompt"] = json!("Run the tests");
    draft["modelKey"] = json!("codex:gpt-x");
    draft
}

#[test]
fn schedules_and_times_read_as_the_page_shows_them() {
    assert_eq!(
        schedule_label(&json!({"type": "interval", "everyMs": 900_000})),
        "Every 15 min"
    );
    assert_eq!(
        schedule_label(&json!({"type": "interval", "everyMs": 30_000})),
        "Every 30 sec"
    );
    assert_eq!(
        schedule_label(
            &json!({"type": "fixed_time", "timeOfDay": "09:00", "weekdays": [1, 2, 3, 4, 5]})
        ),
        "Weekdays at 09:00"
    );
    assert_eq!(
        schedule_label(&json!({"type": "fixed_time", "timeOfDay": "07:30"})),
        "Daily at 07:30"
    );
    assert_eq!(
        schedule_label(&json!({"type": "fixed_time", "timeOfDay": "07:30", "weekdays": [0, 6]})),
        "Sun, Sat at 07:30"
    );
    let now = 1_700_000_000_000;
    let at = |ms: i64| {
        chrono::DateTime::from_timestamp_millis(now + ms)
            .unwrap()
            .to_rfc3339()
    };
    assert_eq!(relative_label(&at(5 * 60_000), now), "in 5m");
    assert_eq!(relative_label(&at(10_000), now), "in under a minute");
    assert_eq!(relative_label(&at(3 * 3_600_000), now), "in 3h");
    assert_eq!(relative_label(&at(-2 * 3_600_000), now), "2h ago");
    assert_eq!(relative_label(&at(-1000), now), "just now");
    assert_eq!(relative_label("", now), "Not scheduled");
}

#[test]
fn the_section_follows_the_tasks_while_it_shows() {
    let (hub, _dir) = clustered();
    assert!(
        hub.mc
            .subscriptions()
            .iter()
            .all(|(_, s)| s["type"] != "scheduledTasks")
    );
    open(&hub, SECTION);
    assert_eq!(state(&hub)["environments"][0]["status"], "loading");
    listed(&hub, &[task("a", false)]);
    let shown = state(&hub)["environments"][0].clone();
    assert_eq!(shown["status"], "ready");
    assert_eq!(shown["tasks"][0]["schedule"], "Weekdays at 09:00");
    assert_eq!(shown["tasks"][0]["when"], "Paused");
    assert_eq!(shown["tasks"][0]["lastRunStatus"], "never");

    hub.dispatch("settings.navigate", json!({"to": "/settings/general"}));
    assert!(
        hub.mc
            .subscriptions()
            .iter()
            .all(|(_, s)| s["type"] != "scheduledTasks")
    );
    assert_eq!(state(&hub)["open"], false);
}

#[test]
fn a_task_that_is_on_says_why_its_flow_could_not_start_until_it_starts() {
    let why = "The flow could not start: its stream is not there";
    let mut armed_not = task("a", true);
    armed_not["triggerError"] = json!(why);
    // A paused task's reason, should one be left, is not shown.
    let mut paused = task("b", false);
    paused["triggerError"] = json!(why);
    let (hub, _dir) = ready(&[armed_not, paused]);
    let rows = state(&hub)["environments"][0]["tasks"].clone();
    assert_eq!(rows[0]["triggerError"], why);
    assert_eq!(rows[1]["triggerError"], "");

    // The flow starts: the MC's next listing has no reason.
    listed(&hub, &[task("a", true), task("b", false)]);
    assert_eq!(
        state(&hub)["environments"][0]["tasks"][0]["triggerError"],
        ""
    );
}

#[test]
fn the_next_run_reads_against_the_shells_clock() {
    let (hub, _dir) = clustered();
    hub.engine.set_wall_clock_origin(Some(1_700_000_000_000.0));
    open(&hub, SECTION);
    let mut due = task("a", true);
    due["nextRunAt"] = json!(
        chrono::DateTime::from_timestamp_millis(1_700_000_000_000 + 3 * 3_600_000)
            .unwrap()
            .to_rfc3339()
    );
    listed(&hub, &[due]);
    assert_eq!(
        state(&hub)["environments"][0]["tasks"][0]["when"],
        "Next run in 3h"
    );
}

#[test]
fn a_task_is_enabled_run_and_deleted_one_call_at_a_time() {
    let (hub, _dir) = ready(&[task("a", false)]);
    hub.dispatch(
        "scheduledTasks.enable",
        json!({"environmentId": "env-1", "id": "a", "enabled": true}),
    );
    assert_eq!(
        last(&hub, "env-1", "scheduledTasks.setEnabled"),
        json!({"id": "a", "enabled": true})
    );
    assert_eq!(state(&hub)["environments"][0]["tasks"][0]["busy"], true);
    hub.dispatch(
        "scheduledTasks.run",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    assert_eq!(count(&hub, "scheduledTasks.runNow"), 0);
    answer(
        &hub,
        "env-1",
        "scheduledTasks.setEnabled",
        Err(failure("gone")),
    );
    assert!(
        toasts(&hub)
            .iter()
            .any(|(t, d)| t == "Could not update scheduled task" && d == "gone")
    );
    assert_eq!(state(&hub)["environments"][0]["tasks"][0]["busy"], false);

    hub.dispatch(
        "scheduledTasks.run",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    assert_eq!(count(&hub, "scheduledTasks.runNow"), 1);
    // A task not listed is not acted on.
    hub.dispatch(
        "scheduledTasks.delete",
        json!({"environmentId": "env-1", "id": "zz"}),
    );
    assert_eq!(count(&hub, "scheduledTasks.delete"), 0);
}

#[test]
fn a_new_task_is_checked_before_it_is_sent() {
    let (hub, _dir) = ready(&[]);
    hub.dispatch("scheduledTasks.new", json!({}));
    let editor = state(&hub)["editor"].clone();
    assert_eq!(editor["draft"]["projectId"], "p1");
    assert_eq!(editor["connected"], true);

    // No title, prompt or model yet.
    hub.dispatch("scheduledTasks.save", json!({"draft": editor["draft"]}));
    assert!(
        toasts(&hub)
            .iter()
            .any(|(t, _)| t == "Scheduled task is incomplete")
    );
    assert_eq!(count(&hub, UPSERT), 0);

    let mut bad = draft(&editor);
    bad["scheduleMode"] = json!("interval");
    bad["intervalMinutes"] = json!("0.5");
    hub.dispatch("scheduledTasks.save", json!({"draft": bad}));
    assert!(toasts(&hub).iter().any(|(t, _)| t == "Invalid interval"));

    let mut bad = draft(&editor);
    bad["workspaceMode"] = json!("existing_worktree");
    hub.dispatch("scheduledTasks.save", json!({"draft": bad}));
    assert!(
        toasts(&hub)
            .iter()
            .any(|(t, _)| t == "Checkout path is required")
    );
    assert_eq!(count(&hub, UPSERT), 0);
}

#[test]
fn saving_sends_the_task_once_and_closes_the_editor_when_saved() {
    let (hub, _dir) = ready(&[]);
    hub.dispatch("scheduledTasks.new", json!({}));
    let editor = state(&hub)["editor"].clone();
    hub.dispatch("scheduledTasks.save", json!({"draft": draft(&editor)}));
    let sent = last(&hub, "env-1", UPSERT);
    assert_eq!(sent["title"], "Nightly");
    assert_eq!(
        sent["schedule"],
        json!({"type": "fixed_time", "timeOfDay": "09:00", "weekdays": [1, 2, 3, 4, 5]})
    );
    assert_eq!(
        sent["modelSelection"],
        json!({"instanceId": "codex", "model": "gpt-x"})
    );
    assert_eq!(sent["workspaceStrategy"]["type"], "worktree");
    assert_eq!(state(&hub)["editor"]["saving"], true);

    // Saving, so neither a second save nor a close lands.
    hub.dispatch("scheduledTasks.save", json!({"draft": draft(&editor)}));
    hub.dispatch("scheduledTasks.close", json!({}));
    assert_eq!(count(&hub, UPSERT), 1);
    assert_eq!(state(&hub)["editor"]["saving"], true);

    answer(&hub, "env-1", UPSERT, Ok(json!({})));
    assert_eq!(state(&hub)["editor"], serde_json::Value::Null);
}

#[test]
fn a_failed_save_keeps_the_draft_and_an_old_reply_leaves_a_new_editor_alone() {
    let (hub, _dir) = ready(&[task("a", true)]);
    hub.dispatch("scheduledTasks.new", json!({}));
    let editor = state(&hub)["editor"].clone();
    hub.dispatch("scheduledTasks.save", json!({"draft": draft(&editor)}));
    answer(&hub, "env-1", UPSERT, Err(failure("db down")));
    assert!(
        toasts(&hub)
            .iter()
            .any(|(t, d)| t == "Could not save scheduled task" && d == "db down")
    );
    assert_eq!(state(&hub)["editor"]["saving"], false);
    assert_eq!(state(&hub)["editor"]["draft"]["title"], "Nightly");

    // Edit saves with the task's id; a reply after the editor moved on does
    // not close the one that replaced it.
    hub.dispatch(
        "scheduledTasks.edit",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    let editing = state(&hub)["editor"].clone();
    assert_eq!(editing["editing"], true);
    hub.dispatch("scheduledTasks.save", json!({"draft": draft(&editing)}));
    assert_eq!(last(&hub, "env-1", UPSERT)["id"], "a");
    assert_eq!(last(&hub, "env-1", UPSERT)["requireExisting"], true);
    hub.dispatch("scheduledTasks.editorEnvironment", json!({"id": "env-1"})); // ignored: not a new task
    answer(&hub, "env-1", UPSERT, Ok(json!({})));
    assert_eq!(state(&hub)["editor"], serde_json::Value::Null);
}

#[test]
fn editing_a_one_time_task_keeps_it_one_time() {
    let mut once = task("a", true);
    once["schedule"] = json!({"type": "once", "runAt": "2099-06-01T09:00:30.000Z"});
    let (hub, _dir) = ready(&[once]);
    assert!(
        state(&hub)["environments"][0]["tasks"][0]["schedule"]
            .as_str()
            .unwrap()
            .starts_with("Once, ")
    );
    hub.dispatch(
        "scheduledTasks.edit",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    let editing = state(&hub)["editor"].clone();
    assert_eq!(editing["draft"]["scheduleMode"], "once");

    // Only the prompt changed: the run time goes back to the MC as it was saved.
    hub.dispatch("scheduledTasks.save", json!({"draft": draft(&editing)}));
    assert_eq!(
        last(&hub, "env-1", UPSERT)["schedule"],
        json!({"type": "once", "runAt": "2099-06-01T09:00:30.000Z"})
    );
    answer(&hub, "env-1", UPSERT, Ok(json!({})));

    // A new time is sent as that minute, and an unreadable one is refused.
    hub.dispatch(
        "scheduledTasks.edit",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    let mut moved = draft(&state(&hub)["editor"]);
    moved["runAt"] = json!("2099-07-02 10:15");
    hub.dispatch("scheduledTasks.save", json!({"draft": moved}));
    let sent = last(&hub, "env-1", UPSERT)["schedule"].clone();
    assert_eq!(sent["type"], "once");
    let expected =
        hal_c2_shell::controllers::scheduled_tasks::parse_local_run_at("2099-07-02 10:15")
            .unwrap()
            .to_rfc3339_opts(chrono::SecondsFormat::Millis, true);
    assert_eq!(sent["runAt"], expected);
    answer(&hub, "env-1", UPSERT, Ok(json!({})));

    hub.dispatch(
        "scheduledTasks.edit",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    let mut bad = draft(&state(&hub)["editor"]);
    bad["runAt"] = json!("2099-02-30 10:15");
    hub.dispatch("scheduledTasks.save", json!({"draft": bad}));
    assert!(
        toasts(&hub)
            .iter()
            .any(|(t, _)| t == "Invalid date and time")
    );
}

// HAL-C2 #2637: the editor has no webhook form; a timed schedule in its place
// would drop the task's URL and secret, and the trigger as read when the editor
// opened would undo a signature or filter set since, so the save leaves it out.
#[test]
fn editing_a_webhook_task_keeps_its_trigger_and_workspace() {
    let hook = json!({"type": "webhook",
        "signature": {"header": "X-Hub-Signature-256", "encoding": "hex", "prefix": "sha256="},
        "filters": [{"path": "body.action", "op": "equals", "value": "opened"}]});
    let mut webhook = task("a", true);
    webhook["schedule"] = hook;
    webhook["workspaceStrategy"] =
        json!({"type": "worktree", "baseRef": "release", "startFromOrigin": true});
    let (hub, _dir) = ready(&[webhook]);
    assert_eq!(
        state(&hub)["environments"][0]["tasks"][0]["schedule"],
        "On a webhook"
    );
    hub.dispatch(
        "scheduledTasks.edit",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    let editing = state(&hub)["editor"].clone();
    assert_eq!(editing["draft"]["scheduleMode"], "kept");
    assert_eq!(editing["draft"]["workspaceMode"], "worktree");
    assert_eq!(editing["scheduleLabel"], "On a webhook");

    hub.dispatch("scheduledTasks.save", json!({"draft": draft(&editing)}));
    let sent = last(&hub, "env-1", UPSERT);
    assert_eq!(sent.get("schedule"), None, "sent {sent}");
    assert_eq!(sent["title"], "Nightly");
    assert_eq!(
        sent["workspaceStrategy"],
        json!({"type": "worktree", "baseRef": "release", "startFromOrigin": true})
    );
}

#[test]
fn a_link_opens_the_section_and_then_the_task() {
    let (hub, _dir) = clustered();
    hub.dispatch(
        "scheduledTasks.open",
        json!({"environmentId": "env-1", "taskId": "a"}),
    );
    assert_eq!(hub.published("route")["section"], SECTION);
    listed(&hub, &[task("a", true)]);
    assert_eq!(state(&hub)["editor"]["editing"], true);
    assert_eq!(state(&hub)["editor"]["draft"]["title"], "Task a");

    // One that is gone is said to be.
    let (hub, _dir) = clustered();
    hub.dispatch(
        "scheduledTasks.open",
        json!({"environmentId": "env-1", "taskId": "nope"}),
    );
    listed(&hub, &[task("a", true)]);
    assert_eq!(state(&hub)["environments"][0]["linkMissing"], true);
    assert_eq!(state(&hub)["editor"], serde_json::Value::Null);
}

#[test]
fn branches_are_listed_for_the_editors_project_and_the_latest_ask_wins() {
    let (hub, _dir) = ready(&[]);
    hub.dispatch("scheduledTasks.new", json!({}));
    hub.dispatch(
        "scheduledTasks.branches",
        json!({"projectId": "p1", "query": ""}),
    );
    hub.dispatch(
        "scheduledTasks.branches",
        json!({"projectId": "p1", "query": " fea "}),
    );
    assert_eq!(
        last(&hub, "env-1", "vcs.listRefs"),
        json!({"cwd": "/w/ljos", "limit": 20, "query": "fea"})
    );
    answer(
        &hub,
        "env-1",
        "vcs.listRefs",
        Ok(json!({"refs": [{"name": "old"}]})),
    );
    assert_eq!(state(&hub)["editor"]["branchesLoading"], true);
    answer(
        &hub,
        "env-1",
        "vcs.listRefs",
        Ok(json!({"refs": [{"name": "feature", "isDefault": false}], "totalCount": 9})),
    );
    let editor = state(&hub)["editor"].clone();
    assert_eq!(editor["branches"][0]["name"], "feature");
    assert_eq!(editor["branchesTotal"], 9);
    assert_eq!(editor["branchesLoading"], false);
    // A project the MC has no root for lists nothing.
    hub.dispatch(
        "scheduledTasks.branches",
        json!({"projectId": "none", "query": ""}),
    );
    assert_eq!(count(&hub, "vcs.listRefs"), 2);
    assert_eq!(state(&hub)["editor"]["branches"], json!([]));
}

#[derive(Clone, Debug)]
enum Step {
    New,
    Save,
    Close,
    Answer(usize, bool),
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        Just(Step::New),
        Just(Step::Save),
        Just(Step::Close),
        (0usize..30, any::<bool>()).prop_map(|(i, ok)| Step::Answer(i, ok)),
    ]
}

proptest! {
    /// Whatever the order of saves, closes and replies, the editor is saving
    /// only while it is open, and a save in flight is never closed under it.
    #[test]
    fn saving_only_while_open(steps in proptest::collection::vec(step(), 1..24)) {
        let (hub, _dir) = ready(&[]);
        for step in steps {
            match step {
                Step::New => hub.dispatch("scheduledTasks.new", json!({})),
                Step::Save => {
                    let editor = state(&hub)["editor"].clone();
                    if !editor.is_null() {
                        hub.dispatch("scheduledTasks.save", json!({"draft": draft(&editor)}));
                    }
                }
                Step::Close => hub.dispatch("scheduledTasks.close", json!({})),
                Step::Answer(i, ok) => {
                    let asked = hub.mc.calls.borrow().len();
                    let result = if ok { Ok(json!({})) } else { Err(failure("no")) };
                    hub.mc.reply(&hub.engine, i % asked, result);
                }
            }
            let editor = state(&hub)["editor"].clone();
            if editor.is_null() {
                continue;
            }
            if editor["saving"] == true {
                let in_flight = hub.mc.calls.borrow().iter().enumerate()
                    .any(|(i, (_, m, _))| m == UPSERT && hub.mc.is_pending(i));
                prop_assert!(in_flight);
            }
        }
    }
}

fn hook_task() -> serde_json::Value {
    let mut hook = task("hook", true);
    hook["schedule"] = json!({"type": "webhook"});
    hook
}

const WEBHOOK_URL: &str = "scheduledTasks.webhookUrl";
const ROTATE: &str = "scheduledTasks.rotateWebhookToken";

#[test]
fn a_webhook_tasks_editor_shows_its_url_and_rotates_it_once_confirmed() {
    let (hub, _dir) = ready(&[hook_task(), task("a", true)]);
    hub.dispatch(
        "scheduledTasks.edit",
        json!({"environmentId": "env-1", "id": "a"}),
    );
    assert_eq!(count(&hub, WEBHOOK_URL), 0, "a timed task has no URL");
    assert_eq!(state(&hub)["editor"]["webhook"], serde_json::Value::Null);

    hub.dispatch(
        "scheduledTasks.edit",
        json!({"environmentId": "env-1", "id": "hook"}),
    );
    assert_eq!(
        state(&hub)["editor"]["webhook"]["note"],
        "Loading the webhook URL…"
    );
    answer(
        &hub,
        "env-1",
        WEBHOOK_URL,
        Ok(json!({"path": "/hooks/scheduled-tasks/hook/t1"})),
    );
    // Not the connection's environment's origin: the path, and where to send it.
    let shown = state(&hub)["editor"]["webhook"].clone();
    assert_eq!(shown["url"], "/hooks/scheduled-tasks/hook/t1");
    assert_eq!(
        shown["note"],
        "Send requests to this path at Laptop's address."
    );

    hub.dispatch("scheduledTasks.rotateWebhookUrl", json!({}));
    assert_eq!(count(&hub, ROTATE), 0, "asked first");
    let question = hub.published("confirmation");
    assert_eq!(question["confirmLabel"], "Rotate URL");
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    );
    // The rotation names the URL shown, so the MC refuses one that changed.
    assert_eq!(
        last(&hub, "env-1", ROTATE),
        json!({"id": "hook", "path": "/hooks/scheduled-tasks/hook/t1"})
    );
    assert_eq!(state(&hub)["editor"]["webhook"]["rotating"], true);
    // While it waits, nothing else starts: not a read a list frame asks for,
    // not a second rotation.
    listed(&hub, &[hook_task(), task("a", true)]);
    hub.dispatch("scheduledTasks.rotateWebhookUrl", json!({}));
    let question = hub.published("confirmation");
    if question.is_object() {
        hub.dispatch(
            "confirmation.answer",
            json!({"requestId": question["requestId"], "accepted": true}),
        );
    }
    assert_eq!(count(&hub, ROTATE), 1);
    let reads = count(&hub, WEBHOOK_URL);
    // A failed rotation keeps the URL shown, and reads the one the task has.
    answer(&hub, "env-1", ROTATE, Err(failure("no")));
    assert_eq!(state(&hub)["editor"]["webhook"]["rotating"], false);
    assert_eq!(
        state(&hub)["editor"]["webhook"]["url"],
        "/hooks/scheduled-tasks/hook/t1"
    );
    assert!(
        toasts(&hub)
            .iter()
            .any(|(t, d)| t == "Could not rotate the webhook URL" && d == "no")
    );
    assert_eq!(count(&hub, WEBHOOK_URL), reads + 1);
    answer(
        &hub,
        "env-1",
        WEBHOOK_URL,
        Ok(json!({"path": "/hooks/scheduled-tasks/hook/t1"})),
    );

    hub.dispatch("scheduledTasks.rotateWebhookUrl", json!({}));
    let question = hub.published("confirmation");
    hub.dispatch(
        "confirmation.answer",
        json!({"requestId": question["requestId"], "accepted": true}),
    );
    answer(
        &hub,
        "env-1",
        ROTATE,
        Ok(json!({"path": "/hooks/scheduled-tasks/hook/t2"})),
    );
    assert_eq!(
        state(&hub)["editor"]["webhook"]["url"],
        "/hooks/scheduled-tasks/hook/t2"
    );
    assert_eq!(state(&hub)["editor"]["webhook"]["copyable"], true);

    // A failed refresh keeps the URL in sight but says it may no longer
    // work, and does not offer it to copy.
    listed(&hub, &[hook_task(), task("a", true)]);
    answer(&hub, "env-1", WEBHOOK_URL, Err(failure("offline")));
    let shown = state(&hub)["editor"]["webhook"].clone();
    assert_eq!(shown["url"], "/hooks/scheduled-tasks/hook/t2");
    assert_eq!(
        shown["note"],
        "Could not refresh the webhook URL: offline. This URL may no longer work."
    );
    assert_eq!(shown["copyable"], false);
}

#[derive(Clone, Debug)]
enum HookStep {
    Edit(bool),
    Rotate(bool),
    Listed,
    Close,
    /// A reply to the call at that index: answered or refused, and whether
    /// the MC advertises an address (an answer with `url`) or only a path.
    Answer(usize, bool, bool),
}

fn hook_step() -> impl Strategy<Value = HookStep> {
    prop_oneof![
        any::<bool>().prop_map(HookStep::Edit),
        any::<bool>().prop_map(HookStep::Rotate),
        Just(HookStep::Listed),
        Just(HookStep::Close),
        (0usize..40, any::<bool>(), any::<bool>())
            .prop_map(|(i, ok, hooked)| HookStep::Answer(i, ok, hooked)),
    ]
}

proptest! {
    /// Whatever the order of opens, rotations, list frames and replies, the
    /// editor shows only a URL answered for itself, and the one its latest
    /// read or rotation got once that is answered.
    #[test]
    fn the_editor_shows_its_latest_webhook_url(steps in proptest::collection::vec(hook_step(), 1..30)) {
        let (hub, _dir) = ready(&[hook_task(), task("a", true)]);
        // Each webhook call: the editor it was asked for, and the path it got.
        let mut asked: Vec<(usize, serde_json::Value, Option<String>)> = Vec::new();
        for step in steps {
            let seq = state(&hub)["editor"]["seq"].clone();
            match step {
                HookStep::Edit(hook) => hub.dispatch(
                    "scheduledTasks.edit",
                    json!({"environmentId": "env-1", "id": if hook { "hook" } else { "a" }}),
                ),
                HookStep::Rotate(yes) => {
                    hub.dispatch("scheduledTasks.rotateWebhookUrl", json!({}));
                    let question = hub.published("confirmation");
                    if question.is_object() {
                        hub.dispatch(
                            "confirmation.answer",
                            json!({"requestId": question["requestId"], "accepted": yes}),
                        );
                    }
                }
                HookStep::Listed => listed(&hub, &[hook_task(), task("a", true)]),
                HookStep::Close => hub.dispatch("scheduledTasks.close", json!({})),
                HookStep::Answer(i, ok, advertised) => {
                    let calls = hub.mc.calls.borrow().len();
                    let i = i % calls.max(1);
                    if calls > 0 && hub.mc.is_pending(i) {
                        let method = hub.mc.calls.borrow()[i].1.clone();
                        let path = format!("/hooks/scheduled-tasks/hook/t{i}");
                        // What the editor shows for this answer: the advertised
                        // URL when the reply carries one, else the path.
                        let shown = if advertised {
                            format!("https://hooks.example.com{path}")
                        } else {
                            path.clone()
                        };
                        let result = match (ok, method == WEBHOOK_URL || method == ROTATE) {
                            (false, _) => Err(failure("no")),
                            (true, true) if advertised => Ok(json!({"path": path, "url": shown})),
                            (true, true) => Ok(json!({"path": path})),
                            (true, false) => Ok(json!({})),
                        };
                        if let Some(entry) = asked.iter_mut().find(|(at, _, _)| *at == i) {
                            entry.2 = ok.then_some(shown);
                        }
                        hub.mc.reply(&hub.engine, i, result);
                    }
                }
            }
            // A call goes out within the step that asked for it, for the
            // editor that step left open.
            let editor = state(&hub)["editor"].clone();
            let known: Vec<usize> = asked.iter().map(|(at, _, _)| *at).collect();
            for (at, (_, method, _)) in hub.mc.calls.borrow().iter().enumerate() {
                if (method == WEBHOOK_URL || method == ROTATE) && !known.contains(&at) {
                    let owner = if editor.is_null() { seq.clone() } else { editor["seq"].clone() };
                    asked.push((at, owner, None));
                }
            }
            let url = editor["webhook"]["url"].as_str().unwrap_or_default().to_owned();
            if editor.is_null() || url.is_empty() {
                continue;
            }
            let mine: Vec<&(usize, serde_json::Value, Option<String>)> =
                asked.iter().filter(|(_, owner, _)| *owner == editor["seq"]).collect();
            prop_assert!(
                mine.iter().any(|(_, _, path)| path.as_deref() == Some(url.as_str())),
                "{url} was not answered for this editor"
            );
            if let Some((at, _, Some(path))) = mine.last()
                && !hub.mc.is_pending(*at)
            {
                prop_assert_eq!(&url, path);
            }
        }
    }
}
