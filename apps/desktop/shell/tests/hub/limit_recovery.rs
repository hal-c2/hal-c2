//! `limitRecovery`: continuing or snoozing a thread whose agent stopped on
//! a usage limit (LimitRecoveryController.cpp, ThreadLimitSteps.cpp,
//! features/threads/usage-limits.feature).

use hal_c2_shell::json::Json;
use serde_json::json;

use crate::Hub;
use crate::page::failure;

/// The wall clock: 2026-09-21T14:13:20Z.
pub(crate) const NOW_MS: f64 = 1_790_000_000_000.0;
const STOPPED: &str = "2026-09-21T13:13:20Z";
pub(crate) const RESET: &str = "2026-09-21T15:13:20Z";
const MOVED_ON: &str = "Not set: the thread has moved past that usage limit.";

/// Thread `t1`, stopped on a usage limit that resets at `reset` (none: the
/// agent did not say), with `extra` fields; `t2` beside it, ready.
pub(crate) fn hub(reset: Option<&str>, extra: Json) -> Hub {
    let hub = Hub::clustered();
    hub.engine.set_wall_clock_origin(Some(NOW_MS));
    hub.mc.set_ready(&hub.engine, true);
    list(&hub, reset, extra, 1);
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    hub
}

pub(crate) fn list(hub: &Hub, reset: Option<&str>, extra: Json, rev: i64) {
    let mut limited = json!({"id": "t1", "projectId": "p1", "title": "T1", "latestRunId": "run-1",
        "status": "failed", "lastErrorClass": "usage_limit", "latestRunCompletedAt": STOPPED,
        "updatedAt": STOPPED});
    if let Some(reset) = reset {
        limited["usageLimitResetAt"] = json!(reset);
    }
    for (k, v) in extra.as_object().cloned().unwrap_or_default() {
        limited[k] = v;
    }
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": rev,
        "environment": {"environmentId": "env-1", "label": "Here"}}],
        "rows": [
            ["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}],
            ["a", "t1", "thread", limited],
            ["a", "t2", "thread", {"id": "t2", "projectId": "p1", "title": "T2"}],
        ]}),
    );
}

pub(crate) fn banner(hub: &Hub) -> Json {
    hub.published("limitRecovery")
}

/// A click on the resume control as the banner shows it now.
fn resume(hub: &Hub) {
    hub.dispatch("limitRecovery.resume", banner(hub)["resume"].clone());
}

/// A click on the snooze control as the banner shows it now.
fn snooze(hub: &Hub) {
    hub.dispatch("limitRecovery.snooze", banner(hub)["snooze"].clone());
}

/// The `limitRecovery` the last `thread.metadata.update` asked for, and its
/// index in the MC's calls.
pub(crate) fn last_update(hub: &Hub) -> Option<(usize, Json)> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .enumerate()
        .rev()
        .find(|(_, (_, m, p))| {
            m == "orchestration.dispatchCommand" && p["type"] == "thread.metadata.update"
        })
        .map(|(i, (e, _, p))| {
            assert_eq!(e, "env-1");
            assert_eq!(p["threadId"], "t1");
            (i, p["limitRecovery"].clone())
        })
}

#[test]
fn a_limited_thread_offers_to_continue_or_snooze_until_the_reset() {
    let hub = hub(Some(RESET), json!({}));
    let shown = banner(&hub);
    assert_eq!(shown["threadKey"], "env-1:t1");
    assert_eq!(shown["title"], "Usage limit reached");
    assert!(
        shown["description"]
            .as_str()
            .unwrap()
            .starts_with("Resets "),
        "{shown}"
    );
    assert_eq!(shown["canSchedule"], true);
    assert_eq!(shown["canSnooze"], true);
    assert_eq!(shown["scheduled"], false);
    assert_eq!(shown["snoozed"], false);
    assert_eq!(shown["error"], "");
    assert_eq!(
        shown["resume"],
        json!({"threadKey": "env-1:t1", "runId": "run-1", "resetAt": RESET, "autoResume": true})
    );

    // Another thread has no banner.
    hub.dispatch("thread.open", json!({"key": "env-1:t2"}));
    assert_eq!(banner(&hub), Json::Null);
}

#[test]
fn continuing_and_snoozing_are_armed_by_the_mc_and_disarmed_again() {
    let hub = hub(Some(RESET), json!({}));
    resume(&hub);
    let (index, update) = last_update(&hub).expect("the MC was asked");
    assert_eq!(
        update,
        json!({"runId": "run-1", "resetAt": RESET, "autoResume": true})
    );
    hub.mc.reply(&hub.engine, index, Ok(json!({})));
    // The row says what is armed.
    list(
        &hub,
        Some(RESET),
        json!({"limitRecovery": {"runId": "run-1", "resetAt": RESET, "autoResume": true}}),
        2,
    );
    assert_eq!(banner(&hub)["scheduled"], true);
    resume(&hub);
    assert_eq!(last_update(&hub).unwrap().1["autoResume"], false);

    snooze(&hub);
    assert_eq!(
        last_update(&hub).unwrap().1,
        json!({"runId": "run-1", "resetAt": RESET, "snooze": true, "autoResume": true})
    );
    list(
        &hub,
        Some(RESET),
        json!({"snoozedUntil": RESET,
               "limitRecovery": {"runId": "run-1", "resetAt": RESET, "snooze": true}}),
        3,
    );
    assert_eq!(banner(&hub)["snoozed"], true);
    snooze(&hub);
    assert_eq!(last_update(&hub).unwrap().1["snooze"], false);
}

#[test]
fn what_another_run_armed_is_not_this_ones() {
    let hub = hub(
        Some(RESET),
        json!({"limitRecovery": {"runId": "run-0", "resetAt": RESET, "autoResume": true}}),
    );
    assert_eq!(banner(&hub)["scheduled"], false);
}

#[test]
fn a_refused_change_is_shown_until_the_next_one() {
    let hub = hub(Some(RESET), json!({}));
    resume(&hub);
    let (index, _) = last_update(&hub).unwrap();
    hub.mc
        .reply(&hub.engine, index, Err(failure("The thread is gone")));
    assert_eq!(banner(&hub)["error"], "The thread is gone");
    resume(&hub);
    assert_eq!(banner(&hub)["error"], "");
}

#[test]
fn without_a_reset_time_nothing_can_be_armed() {
    let hub = hub(None, json!({}));
    let shown = banner(&hub);
    assert_eq!(
        shown["description"],
        "Reset time unavailable; retry manually"
    );
    assert_eq!(shown["canSchedule"], false);
    assert_eq!(shown["canSnooze"], false);
    resume(&hub);
    snooze(&hub);
    assert!(last_update(&hub).is_none());
}

#[test]
fn once_the_reset_has_passed_the_thread_is_not_snoozed() {
    // The limit reset ten minutes ago.
    let hub = hub(Some("2026-09-21T14:03:20Z"), json!({}));
    assert_eq!(banner(&hub)["canSnooze"], false);
    snooze(&hub);
    assert!(last_update(&hub).is_none());
    assert_eq!(
        banner(&hub)["error"],
        "The reset time has passed. Retry the thread manually."
    );
    // Continuing at the reset is still asked for.
    resume(&hub);
    assert_eq!(last_update(&hub).unwrap().1["autoResume"], true);
}

#[test]
fn a_click_sends_the_choice_shown_even_after_another_client_changed_it() {
    let armed = json!({"runId": "run-1", "resetAt": RESET, "autoResume": true});
    let hub = hub(Some(RESET), json!({"limitRecovery": armed}));
    // The banner offers to cancel the resume.
    let shown = banner(&hub)["resume"].clone();
    assert_eq!(shown["autoResume"], false);
    // Another client cancels it before the click is handled.
    list(
        &hub,
        Some(RESET),
        json!({"limitRecovery": {"runId": "run-1", "resetAt": RESET, "autoResume": false}}),
        2,
    );
    hub.dispatch("limitRecovery.resume", shown);
    assert_eq!(
        last_update(&hub).expect("the MC was asked").1,
        json!({"runId": "run-1", "resetAt": RESET, "autoResume": false})
    );
}

#[test]
fn a_click_for_a_limit_the_thread_has_moved_past_sends_nothing_and_says_so() {
    let hub = hub(Some(RESET), json!({}));
    let shown = banner(&hub)["resume"].clone();
    // The agent reported a later reset before the click.
    list(&hub, Some("2026-09-21T16:13:20Z"), json!({}), 2);
    hub.dispatch("limitRecovery.resume", shown.clone());
    assert!(last_update(&hub).is_none());
    assert_eq!(banner(&hub)["error"], MOVED_ON);
    // So does a later run.
    let hub = self::hub(Some(RESET), json!({}));
    list(&hub, Some(RESET), json!({"latestRunId": "run-2"}), 2);
    hub.dispatch("limitRecovery.resume", shown);
    assert!(last_update(&hub).is_none());
    assert_eq!(banner(&hub)["error"], MOVED_ON);
}

#[test]
fn a_resume_saved_for_another_agent_is_offered_afresh() {
    let made_for = |instance: &str| {
        json!({"modelSelection": {"instanceId": "codex", "model": "gpt"},
               "limitRecovery": {"runId": "run-1", "resetAt": RESET, "autoResume": true,
                                 "instanceId": instance}})
    };
    // The user switched from Claude to Codex after choosing it: the MC will not resume.
    let hub = hub(Some(RESET), made_for("claude"));
    assert_eq!(banner(&hub)["scheduled"], false);
    resume(&hub);
    assert_eq!(
        last_update(&hub).unwrap().1,
        json!({"runId": "run-1", "resetAt": RESET, "autoResume": true})
    );
    // Chosen for the agent it is on, it is scheduled.
    let hub = self::hub(Some(RESET), made_for("codex"));
    assert_eq!(banner(&hub)["scheduled"], true);
    assert_eq!(banner(&hub)["resume"]["autoResume"], false);
}

#[test]
fn a_snooze_after_an_agent_switch_does_not_turn_the_declined_resume_back_on() {
    // Resume was chosen for Claude; the user then switched to Codex, so the
    // MC will not carry it out.
    let hub = hub(
        Some(RESET),
        json!({"modelSelection": {"instanceId": "codex", "model": "gpt"},
               "limitRecovery": {"runId": "run-1", "resetAt": RESET, "autoResume": true,
                                 "instanceId": "claude"}}),
    );
    assert_eq!(banner(&hub)["scheduled"], false);
    snooze(&hub);
    // Left out, the MC would keep `autoResume` and stamp it for Codex.
    assert_eq!(
        last_update(&hub).expect("the MC was asked").1,
        json!({"runId": "run-1", "resetAt": RESET, "snooze": true, "autoResume": false})
    );
}

#[test]
fn a_snooze_sends_what_it_showed_or_nothing_once_the_thread_moved_past_it() {
    let hub = hub(Some(RESET), json!({}));
    let shown = banner(&hub)["snooze"].clone();
    assert_eq!(
        shown,
        json!({"threadKey": "env-1:t1", "runId": "run-1", "resetAt": RESET,
               "snooze": true, "autoResume": false})
    );
    // Another client snoozes it before the click: the click still snoozes.
    list(
        &hub,
        Some(RESET),
        json!({"snoozedUntil": RESET,
               "limitRecovery": {"runId": "run-1", "resetAt": RESET, "snooze": true}}),
        2,
    );
    hub.dispatch("limitRecovery.snooze", shown.clone());
    assert_eq!(last_update(&hub).unwrap().1["snooze"], true);
    // A later reset before the click: nothing is sent, and the banner says so.
    let hub = self::hub(Some(RESET), json!({}));
    list(&hub, Some("2026-09-21T16:13:20Z"), json!({}), 2);
    hub.dispatch("limitRecovery.snooze", shown);
    assert!(last_update(&hub).is_none());
    assert_eq!(banner(&hub)["error"], MOVED_ON);
}
