//! Cases from mobile-qt's tst_ComposerRegression.cpp that no Rust test
//! covered: the @ menu's search lost, refused or without a workspace; a
//! prompt cut off by a quit coming back (or not) as the draft; a thread that
//! moves while one of its queued messages is being edited.

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::composer;
use hal_c2_shell::mc::McError;
use serde_json::json;

use crate::Hub;
use crate::composer::{
    DISPATCH, commands, draft, launch_in, on_threads, on_threads_with, send, thread_row,
};
use crate::composer_queue::Streams;
use crate::page::toasts;
use crate::workspace::{project, shell};

const SEARCH: &str = "projects.searchEntries";
const LAUNCH: &str = "orchestration.launchThread";
const NOTHING: &str = "No matching files or folders.";
const UNAVAILABLE: &str = "Can't search files right now.";

fn type_text(hub: &Hub, target: &str, text: &str) {
    hub.dispatch(
        "composer.text.set",
        json!({"target": target, "text": text, "cursor": text.encode_utf16().count()}),
    );
}

fn empty_text(hub: &Hub) -> serde_json::Value {
    hub.published("composer")["suggestionsEmptyText"].clone()
}

fn searches(hub: &Hub) -> usize {
    hub.mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, method, _)| method == SEARCH)
        .count()
}

fn rows(hub: &Hub, online: bool, rows: Vec<serde_json::Value>) {
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell",
            "mcs": [{"mc": "a", "online": online, "epoch": "e", "rev": 1,
                     "environment": {"environmentId": "env-1", "label": "env-1"}}],
            "rows": rows}),
    );
}

// A search the MC refuses says so rather than that nothing matched, though
// the connection and the environment stayed up.
#[test]
fn a_refused_search_says_it_cannot_search() {
    let hub = on_threads(&["t1"]);
    type_text(&hub, "env-1:t1", "@src");
    let asked = hub.mc.pending(SEARCH).expect("the word is searched");
    hub.mc
        .reply(&hub.engine, asked, Err(McError::new("no such folder")));
    assert_eq!(empty_text(&hub), json!(UNAVAILABLE));
}

// A route with no workspace says it cannot search, and answers once the
// project's folder is known.
#[test]
fn a_route_with_no_workspace_says_it_cannot_search_and_answers_once_it_has_one() {
    let hub = on_threads(&["t1"]);
    rows(
        &hub,
        true,
        vec![project(json!({"workspaceRoot": null})), thread_row("t1")],
    );
    type_text(&hub, "env-1:t1", "@src");
    assert_eq!(empty_text(&hub), json!(UNAVAILABLE));
    assert_eq!(searches(&hub), 0);

    rows(&hub, true, vec![project(json!({})), thread_row("t1")]);
    assert_eq!(searches(&hub), 1, "the project's folder is known: asked");
    let asked = hub.mc.pending(SEARCH).expect("a held search");
    hub.mc.reply(&hub.engine, asked, Ok(json!({"entries": []})));
    assert_eq!(empty_text(&hub), json!(NOTHING));
}

// A search lost with the connection is asked again when it is back.
#[test]
fn a_search_lost_with_the_connection_is_asked_again() {
    let hub = on_threads(&["t1"]);
    type_text(&hub, "env-1:t1", "@src");
    assert_eq!(searches(&hub), 1);
    let asked = hub.mc.pending(SEARCH).expect("a held search");
    // The connection goes under the search; the environment and the shell
    // come back whole.
    hub.mc.set_ready(&hub.engine, false);
    hub.mc
        .reply(&hub.engine, asked, Err(McError::new("disconnected")));
    rows(&hub, false, vec![project(json!({})), thread_row("t1")]);
    assert_eq!(empty_text(&hub), json!(UNAVAILABLE));
    hub.mc.set_ready(&hub.engine, true);
    rows(&hub, true, vec![project(json!({})), thread_row("t1")]);
    assert_eq!(searches(&hub), 2, "the same word is asked again");
    let asked = hub.mc.pending(SEARCH).expect("the second search");
    hub.mc.reply(&hub.engine, asked, Ok(json!({"entries": []})));
    assert_eq!(empty_text(&hub), json!(NOTHING));
}

// --- A prompt a quit cut off ---

/// The same files again: a new hub over the first one's home.
fn relaunch(launch: &Launch) -> Launch {
    Launch {
        config_dir: launch.config_dir.clone(),
        data_dir: launch.data_dir.clone(),
        ..Launch::default()
    }
}

/// A hub on t1 with its messages known, `earlier` already in the thread.
fn thread_with(launch: Launch, earlier: &[serde_json::Value]) -> (Hub, Streams) {
    let hub = on_threads_with(launch, &["t1"]);
    let mut streams = Streams::default();
    for message in earlier {
        streams.land(&hub, "t1", message.clone());
    }
    streams.answer(&hub);
    (hub, streams)
}

fn user_message(id: &str, text: &str, at: &str) -> serde_json::Value {
    json!({"id": id, "role": "user", "createdBy": "user", "createdAt": at, "text": text})
}

/// Sends "first prompt" and quits with the MC yet to answer.
fn quit_with_a_prompt_on_its_way(
    test: &str,
    earlier: &[serde_json::Value],
    typing_after: Option<&str>,
) -> (Launch, String) {
    let launch = launch_in(test);
    let again = relaunch(&launch);
    let (hub, _streams) = thread_with(launch, earlier);
    send(&hub, "first prompt");
    assert_eq!(commands(&hub).len(), 1);
    assert_eq!(draft(&hub, "t1"), "");
    if let Some(newer) = typing_after {
        type_text(&hub, "env-1:t1", newer);
    }
    let id = commands(&hub)[0]["messageId"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    drop(hub);
    (again, id)
}

// A prompt still on its way when the app quit was lost: the draft was
// cleared on submit and the send was kept nowhere. It comes back as the
// draft once the thread's messages show the MC never got it.
#[test]
fn a_prompt_cut_off_by_a_quit_comes_back_as_the_draft() {
    let (launch, _) = quit_with_a_prompt_on_its_way("quit-back", &[], None);
    let (hub, _streams) = thread_with(launch, &[]);
    assert_eq!(draft(&hub, "t1"), "first prompt");
    assert!(toasts(&hub).is_empty());
    assert!(commands(&hub).is_empty(), "not sent again");
}

// One the MC did get is in the thread, and is not given back to send twice.
#[test]
fn a_prompt_the_mc_got_before_the_quit_is_not_restored() {
    let (launch, id) = quit_with_a_prompt_on_its_way("quit-got", &[], None);
    let got = [user_message(
        &id,
        "first prompt",
        "2026-09-23T10:00:01.000Z",
    )];
    let again = relaunch(&launch);
    let (hub, _streams) = thread_with(launch, &got);
    assert_eq!(draft(&hub, "t1"), "");
    assert!(toasts(&hub).is_empty());
    drop(hub);
    // Nor after the next restart: it is no longer kept.
    let (hub, _streams) = thread_with(again, &[]);
    assert_eq!(draft(&hub, "t1"), "");
}

// Newer typing in the draft stays; the cut-off prompt waits behind the toast.
#[test]
fn a_cut_off_prompt_behind_newer_typing_waits_behind_the_toast() {
    let (launch, _) = quit_with_a_prompt_on_its_way("quit-toast", &[], Some("newer"));
    let (hub, _streams) = thread_with(launch, &[]);
    assert_eq!(draft(&hub, "t1"), "newer");
    let shown = toasts(&hub);
    assert_eq!(shown.len(), 1, "{shown:?}");
    assert_eq!(shown[0].0, "A prompt was not sent");
    type_text(&hub, "env-1:t1", "");
    crate::composer::click(&hub, 0);
    assert_eq!(draft(&hub, "t1"), "first prompt");
}

// A newer user message in the thread (another device's) means the user
// moved on: the cut-off prompt is not brought back.
#[test]
fn a_cut_off_prompt_behind_a_newer_message_is_dropped() {
    let earlier = [user_message("m0", "earlier", "2026-09-23T09:00:00.000Z")];
    let (launch, _) = quit_with_a_prompt_on_its_way("quit-newer", &earlier, None);
    let known = [
        earlier[0].clone(),
        user_message("from-the-phone", "later", "2026-09-23T10:30:00.000Z"),
    ];
    let (hub, _streams) = thread_with(launch, &known);
    assert_eq!(draft(&hub, "t1"), "");
    assert!(toasts(&hub).is_empty());
}

// A new thread's first prompt, its launch unanswered when the app quit,
// comes back to the draft when the thread was never made.
#[test]
fn a_new_threads_cut_off_first_prompt_comes_back_to_its_draft() {
    let launch = launch_in("quit-launch");
    let again = relaunch(&launch);
    let hub = on_threads_with(launch, &["t1"]);
    hub.dispatch("thread.new", json!(null));
    let target = hub.published("composer")["target"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    assert!(
        !target.is_empty() && !target.contains(':'),
        "a draft: {target}"
    );
    type_text(&hub, &target, "start here");
    hub.dispatch("composer.submit", json!({}));
    assert!(hub.mc.pending(LAUNCH).is_some(), "the launch is on its way");
    assert_eq!(composer::draft(&hub.engine, &target), "");
    drop(hub);

    let hub = on_threads_with(again, &["t1"]);
    assert_eq!(composer::draft(&hub.engine, &target), "start here");
}

// --- A thread that moves while its queued message is edited ---

// Moving a thread while one of its queued messages was being edited carried
// the queued message's text to the other machine as the thread's draft, and
// the draft the user had set aside for the edit was lost. The edit now ends
// first, so the set-aside draft is what moves.
#[test]
fn a_moved_thread_takes_the_draft_set_aside_for_its_queued_edit() {
    let hub = on_threads(&["t1"]);
    let mut streams = Streams::default();
    streams.answer(&hub);
    streams.enqueue(&hub, "t1", false, false);
    type_text(&hub, "env-1:t1", "my own draft");
    hub.dispatch("composer.queue.edit", json!({"runId": "run-1"}));
    let shown = hub.published("composer");
    assert_eq!(shown["text"], "queued 1", "{shown}");
    assert_eq!(shown["editingQueuedRunId"], "run-1");

    let mut row = thread_row("t1");
    row[3]["movedTo"] = json!({"environmentId": "env-b", "mc": "mc-b"});
    shell(&hub, vec![project(json!({})), row]);
    assert_eq!(composer::draft(&hub.engine, "env-b:t1"), "my own draft");
    assert!(hub.published("composer")["editingQueuedRunId"].is_null());
}

// --- A send storing its image goes past own changes answered meanwhile ---

/// A 1x1 PNG.
const PNG: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";

// A send whose image was still being stored forgot the own changes answered
// meanwhile once the row showed them, so with another model picked since it
// went out on its old base and was refused as stale (CodeRabbit on #1590).
#[test]
fn a_send_storing_its_image_goes_past_own_changes_answered_meanwhile() {
    use crate::composer::providers;
    let hub = on_threads_with(launch_in("storing-image"), &["t1"]);
    providers(&hub);
    let mut rev = 1;
    let mut publish = |access: &str, slug: &str, revision: i64| {
        rev += 1;
        let mut thread = thread_row("t1")[3].clone();
        thread["runtimeMode"] = json!(access);
        thread["modelSelection"]["model"] = json!(slug);
        thread["selectionRevision"] = json!(revision);
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": rev,
                "rows": [["t1", "thread", thread]]}),
        );
    };
    publish("full-access", "gpt-a", 1);
    let model = |slug: &str| {
        hub.dispatch(
            "composer.model.select",
            json!({"instanceId": "codex", "model": slug}),
        );
        assert_eq!(hub.published("composer")["selectedModel"], slug);
    };
    model("gpt-b");
    // The pick is saved as it is made, and the MC takes it: revision 2.
    let save = hub
        .mc
        .pending_where(DISPATCH, |c| c["type"] == "thread.model-selection.set")
        .expect("the pick's save");
    hub.mc.reply(
        &hub.engine,
        save,
        Ok(json!({"sequence": save, "selectionRevision": 2})),
    );
    publish("full-access", "gpt-b", 2);
    hub.dispatch(
        "composer.attach",
        json!({"files": [{"name": "shot.png", "mimeType": "image/png", "base64": PNG}]}),
    );
    type_text(&hub, "env-1:t1", "go");
    hub.dispatch("composer.submit", json!({}));
    let storing = hub
        .mc
        .pending("assets.persistChatAttachments")
        .expect("the image is being stored");

    // Our access change moves the thread to 3, and the row shows it, while
    // the image is stored.
    hub.dispatch(
        "composer.runtimeMode.set",
        json!({"mode": "approval-required"}),
    );
    let change = hub
        .mc
        .pending_where(DISPATCH, |c| c["type"] == "thread.runtime-mode.set")
        .expect("the access change");
    hub.mc.reply(
        &hub.engine,
        change,
        Ok(json!({"sequence": change, "selectionRevision": 3})),
    );
    publish("approval-required", "gpt-b", 3);
    model("gpt-a");

    hub.mc.reply(
        &hub.engine,
        storing,
        Ok(
            json!({"attachments": [{"type": "image", "id": "image-1", "name": "shot.png",
            "mimeType": "image/png", "sizeBytes": 70}]}),
        ),
    );
    let sent: Vec<_> = commands(&hub)
        .into_iter()
        .filter(|c| c["type"] == "message.dispatch")
        .collect();
    assert_eq!(sent.len(), 1, "{:?}", commands(&hub));
    assert_eq!(
        sent[0]["modelSelection"]["model"], "gpt-b",
        "what it was sent with"
    );
    assert_eq!(sent[0]["selectionBase"], 3, "past the own changes");
}

// The first of two queued sends forgot this client's own change answered
// while its image was stored once it went: the send behind it, made against
// the revision before that change, then went out on its old base and was
// refused as stale, though no other client changed the selection
// (CodeRabbit on #2122).
#[test]
fn a_send_queued_behind_a_storing_one_goes_past_own_changes_answered_meanwhile() {
    use crate::composer::providers;
    let hub = on_threads_with(launch_in("storing-image-queued"), &["t1"]);
    providers(&hub);
    let mut rev = 1;
    let mut publish = |access: &str, slug: &str, revision: i64| {
        rev += 1;
        let mut thread = thread_row("t1")[3].clone();
        thread["runtimeMode"] = json!(access);
        thread["modelSelection"]["model"] = json!(slug);
        thread["selectionRevision"] = json!(revision);
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": rev,
                "rows": [["t1", "thread", thread]]}),
        );
    };
    publish("full-access", "gpt-a", 1);
    let model = |slug: &str| {
        hub.dispatch(
            "composer.model.select",
            json!({"instanceId": "codex", "model": slug}),
        );
        assert_eq!(hub.published("composer")["selectedModel"], slug);
    };
    model("gpt-b");
    // The pick is saved as it is made, and the MC takes it: revision 2.
    let save = hub
        .mc
        .pending_where(DISPATCH, |c| c["type"] == "thread.model-selection.set")
        .expect("the pick's save");
    hub.mc.reply(
        &hub.engine,
        save,
        Ok(json!({"sequence": save, "selectionRevision": 2})),
    );
    publish("full-access", "gpt-b", 2);
    hub.dispatch(
        "composer.attach",
        json!({"files": [{"name": "shot.png", "mimeType": "image/png", "base64": PNG}]}),
    );
    type_text(&hub, "env-1:t1", "one");
    hub.dispatch("composer.submit", json!({}));
    let storing = hub
        .mc
        .pending("assets.persistChatAttachments")
        .expect("the image is being stored");
    type_text(&hub, "env-1:t1", "two");
    hub.dispatch("composer.submit", json!({}));

    // Our access change moves the thread to 3, and the row shows it, while
    // the image is stored; the draft picks another model since.
    hub.dispatch(
        "composer.runtimeMode.set",
        json!({"mode": "approval-required"}),
    );
    let change = hub
        .mc
        .pending_where(DISPATCH, |c| c["type"] == "thread.runtime-mode.set")
        .expect("the access change");
    hub.mc.reply(
        &hub.engine,
        change,
        Ok(json!({"sequence": change, "selectionRevision": 3})),
    );
    publish("approval-required", "gpt-b", 3);
    model("gpt-a");

    hub.mc.reply(
        &hub.engine,
        storing,
        Ok(
            json!({"attachments": [{"type": "image", "id": "image-1", "name": "shot.png",
            "mimeType": "image/png", "sizeBytes": 70}]}),
        ),
    );
    let first = hub
        .mc
        .pending_where(DISPATCH, |c| c["type"] == "message.dispatch")
        .expect("the first send");
    assert_eq!(hub.mc.calls.borrow()[first].2["selectionBase"], 3);
    // It moves the thread to revision 4.
    hub.mc.reply(
        &hub.engine,
        first,
        Ok(json!({"sequence": first, "selectionRevision": 4})),
    );
    let sent: Vec<_> = commands(&hub)
        .into_iter()
        .filter(|c| c["type"] == "message.dispatch")
        .collect();
    assert_eq!(sent.len(), 2, "{:?}", commands(&hub));
    assert_eq!(sent[1]["text"], "two");
    assert_eq!(sent[1]["modelSelection"]["model"], "gpt-b");
    assert_eq!(
        sent[1]["selectionBase"], 4,
        "past the own changes and the send ahead"
    );
}
