//! The sidebar's rules, as desktop-qt's tst_SidebarRegression and the web
//! sidebar's logic tests state them.

use super::*;

const AT: &str = "2026-09-23T09:00:00Z";

fn now() -> i64 {
    parse_iso(Some(AT)).unwrap()
}

fn row(id: &str) -> Map<String, Value> {
    json!({
        "id": id, "projectId": "p1", "title": id, "createdAt": AT, "updatedAt": AT,
    })
    .as_object()
    .cloned()
    .unwrap()
}

fn with(mut row: Map<String, Value>, extra: Value) -> Map<String, Value> {
    for (k, v) in extra.as_object().unwrap() {
        row.insert(k.clone(), v.clone());
    }
    row
}

fn all() -> Capabilities {
    Capabilities {
        settlement: true,
        snooze: true,
        visited_tracking: true,
        pinning: true,
        title_regeneration: true,
    }
}

fn build_all(threads: &[Thread]) -> View {
    build(threads, &Input::default(), &None, &|_| all(), now())
}

#[test]
fn snoozed_ties_read_the_same_every_time() {
    let snoozed = |env: &str, id: &str| {
        thread_from_row(
            env,
            &with(row(id), json!({"snoozedUntil": "2026-09-23T12:00:00Z"})),
        )
    };
    let own = snoozed("env-a", "t2");
    let peer = snoozed("b", "t1");
    let expected = vec!["b:t1".to_owned(), "env-a:t2".to_owned()];
    assert_eq!(
        build_all(&[own.clone(), peer.clone()]).ordered_keys,
        expected
    );
    assert_eq!(build_all(&[peer, own]).ordered_keys, expected);
}

#[test]
fn a_rows_age_is_not_its_last_tidy_up() {
    let message = "2026-09-23T06:00:00Z";
    let settled_at = "2026-09-23T07:00:00Z";
    let pinned = with(
        row("t1"),
        json!({"latestUserMessageAt": message, "pinnedAt": AT}),
    );
    let settled = with(
        row("t2"),
        json!({"latestUserMessageAt": message, "settledOverride": "settled", "settledAt": settled_at}),
    );
    let view = build_all(&[
        thread_from_row("env-a", &pinned),
        thread_from_row("env-a", &settled),
        thread_from_row("env-a", &row("t3")),
    ]);
    let time_at = |section: &str| {
        view.state[section][0]["timeAt"]
            .as_str()
            .unwrap()
            .to_owned()
    };
    assert_eq!(time_at("pinned"), message);
    assert_eq!(time_at("settled"), settled_at);
    // A thread nobody has written in yet has only its update time.
    assert_eq!(time_at("active"), AT);
}

#[test]
fn a_row_reads_its_run_and_pending_request() {
    let thread = thread_from_row(
        "env",
        &with(
            row("t"),
            json!({
                "status": "running", "latestRunId": "r1", "activeRunId": "r1",
                "latestRunStartedAt": "2026-09-23T08:55:00Z",
                "lineage": {"relationshipToParent": "subagent"},
                "pendingRuntimeRequest": {"kind": "approval"},
                "plugin": {"id": "slack", "kind": "dm", "listed": false},
            }),
        ),
    );
    assert_eq!(thread.interaction_mode, "default");
    assert!(thread.subagent);
    assert!(!thread.listed);
    assert_eq!(thread.plugin_id, "slack");
    assert!(thread.has_pending_approvals && !thread.has_pending_user_input);
    let run = thread.latest_run.as_ref().unwrap();
    assert_eq!(run.status, "running");
    assert_eq!(run.completed_at, None);
    assert_eq!(status(&thread), "approval");

    let working = Thread {
        has_pending_approvals: false,
        ..thread
    };
    assert_eq!(status(&working), "working");
    assert_eq!(state(&working, false, false, now()), "working");
    assert_eq!(working_label(&working, now()), "5m");
}

#[test]
fn an_idle_row_from_before_completion_stamps_closes_at_its_update() {
    let thread = thread_from_row("env", &with(row("t"), json!({"latestRunId": "r1"})));
    let run = thread.latest_run.unwrap();
    assert_eq!(run.status, "completed");
    assert_eq!(run.completed_at.as_deref(), Some(AT));
    assert_eq!(thread.runtime.unwrap().status, "idle");
}

#[test]
fn statuses_by_runtime() {
    let of = |extra: Value| status(&thread_from_row("e", &with(row("t"), extra)));
    assert_eq!(of(json!({})), "ready");
    assert_eq!(
        of(json!({"latestRunId": "r", "status": "queued"})),
        "working"
    );
    assert_eq!(of(json!({"latestRunId": "r", "status": "idle"})), "waiting");
    assert_eq!(
        of(json!({"latestRunId": "r", "status": "failed", "lastErrorClass": "usage_limit"})),
        "limited"
    );
    assert_eq!(
        of(json!({"latestRunId": "r", "status": "failed"})),
        "failed"
    );
    assert_eq!(
        of(json!({"pendingRuntimeRequest": {"kind": "user_input"}})),
        "input"
    );
    assert_eq!(
        of(json!({"pendingRuntimeRequest": {"kind": "auth_refresh"}})),
        "ready"
    );
    assert_eq!(most_urgent_status(&["failed", "working", "input"]), "input");
    assert_eq!(most_urgent_status(&[]), "ready");
}

#[test]
fn the_tally_counts_every_projects_threads_in_any_layout() {
    let thread = |env: &str, id: &str, extra: Value| thread_from_row(env, &with(row(id), extra));
    let running = json!({"latestRunId": "r", "activeRunId": "r", "status": "running"});
    let failed = json!({"latestRunId": "r", "status": "failed"});
    let threads = [
        thread("e", "t1", running.clone()),
        thread("e", "t2", running.clone()),
        thread(
            "e",
            "t3",
            json!({"projectId": "p2", "updatedAt": "2026-09-23T08:00:00Z",
                "pendingRuntimeRequest": {"kind": "user_input"}}),
        ),
        thread(
            "e",
            "t4",
            json!({"updatedAt": "2026-09-23T07:00:00Z",
                "pendingRuntimeRequest": {"kind": "command_approval"}}),
        ),
        thread("e", "t5", failed.clone()),
        // Put away, a failure is dealt with.
        thread(
            "e",
            "t6",
            json!({"latestRunId": "r", "status": "failed", "settledOverride": "settled"}),
        ),
        // A subagent's work is its parent's, and an archived thread shows nowhere.
        thread(
            "e",
            "t7",
            json!({"latestRunId": "r", "status": "running",
            "lineage": {"relationshipToParent": "subagent"}}),
        ),
        thread(
            "e",
            "t8",
            json!({"latestRunId": "r", "status": "running", "archivedAt": AT}),
        ),
        // Out of reach: what it last said may no longer hold.
        thread("away", "t9", running),
        thread("e", "t10", json!({})),
        // Its run ended, its background work goes on: in the Working section too.
        thread(
            "e",
            "t11",
            json!({"latestRunId": "r", "status": "idle", "latestRunCompletedAt": AT,
                "pendingBackgroundTasks": [{"id": "b1"}]}),
        ),
    ];
    let counted = json!({"working": 3, "needsYou": 2, "needsYouNext": "e:t4", "failed": 1, "failedNext": "e:t5"});
    let projects = ["p1", "p2"].map(|id| project("e", id, &format!("/w/{id}"), json!({})));
    let input = |tree: Option<Tree>| Input {
        projects: group_projects(&projects, &GroupingSettings::default(), "e", &threads),
        offline_environments: ["away".to_owned()].into(),
        tree,
        ..Input::default()
    };
    // As the inbox, as the tree, and with the list on one project.
    for tree in [None, Some(Tree::default())] {
        for scope in [None, Some("e:/w/p2".to_owned())] {
            let view = build(&threads, &input(tree.clone()), &scope, &|_| all(), now());
            assert_eq!(view.state["tally"], counted, "scoped to {scope:?}");
        }
    }
    // Going there from one of them visits the next, and round again; the only
    // one there is leads nowhere while it is open.
    for (open, needs_you, failed) in [
        ("e:t4", json!("e:t3"), json!("e:t5")),
        ("e:t3", json!("e:t4"), json!("e:t5")),
        ("e:t5", json!("e:t4"), Value::Null),
    ] {
        let at = Input {
            active_thread_key: Some(open.to_owned()),
            ..input(None)
        };
        let view = build(&threads, &at, &None, &|_| all(), now());
        assert_eq!(view.state["tally"]["needsYouNext"], needs_you, "at {open}");
        assert_eq!(view.state["tally"]["failedNext"], failed, "at {open}");
    }
    assert_eq!(
        build_all(&[]).state["tally"],
        json!({"working": 0, "needsYou": 0, "needsYouNext": null, "failed": 0, "failedNext": null})
    );
}

// The section keeps a thread for a moment after it stops; a count beside it
// that dropped the thread at once said another number.
#[test]
fn the_tally_counts_as_working_what_the_working_section_lists() {
    let thread = |id: &str, extra: Value| thread_from_row("e", &with(row(id), extra));
    let running = json!({"latestRunId": "r", "activeRunId": "r", "status": "running"});
    let stopped = json!({"latestRunId": "r", "status": "idle", "latestRunCompletedAt": AT});
    let before = [thread("t1", running.clone()), thread("t2", running.clone())];
    let after = [thread("t1", running), thread("t2", stopped)];
    let mut tracker = WorkingTracker::default();
    for (threads, at, count) in [
        (&before, now(), 2),
        (&after, now() + 1, 2),
        (&after, now() + 1 + WORKING_EXIT_GRACE_MS, 1),
    ] {
        tracker.observe(threads, at);
        let input = Input {
            working: Some(&tracker),
            ..Input::default()
        };
        let view = build(threads, &input, &None, &|_| all(), at);
        assert_eq!(view.state["working"].as_array().unwrap().len(), count);
        assert_eq!(view.state["tally"]["working"], count);
    }
}

// A run that ended while the app was closed held its thread in the section
// for the grace on launch. Background work that ends long after its run does
// keep the grace: the agent's next run follows it.
#[test]
fn a_run_that_ended_unseen_leaves_the_working_section_at_once() {
    let thread = |extra: Value| [thread_from_row("e", &with(row("t"), extra))];
    let ended = json!({"latestRunId": "r", "status": "idle",
                       "latestRunCompletedAt": "2026-09-23T08:58:50Z"});
    let running = json!({"latestRunId": "r", "activeRunId": "r", "status": "running"});
    let mut waiting = ended.clone();
    waiting["pendingBackgroundTasks"] = json!([{"id": "b"}]);
    for (before, still_working) in [(running, false), (waiting, true)] {
        let mut tracker = WorkingTracker::default();
        let (before, after) = (thread(before), thread(ended.clone()));
        tracker.observe(&before, now());
        assert!(tracker.is_working(&before[0]));
        tracker.observe(&after, now() + 1);
        assert_eq!(tracker.is_working(&after[0]), still_working);
    }
}

// A message an agent posts carries the user role; it moved its thread's
// project up as though the user had written. A provider's own subagent
// thread moved it too.
#[test]
fn only_what_the_user_wrote_moves_a_project_up() {
    let projects = [("p1", "One", "/one"), ("p2", "Two", "/two")].map(|(id, title, root)| {
        project_from_row(
            "e",
            json!({"id": id, "title": title, "workspaceRoot": root, "updatedAt": AT})
                .as_object()
                .unwrap(),
        )
    });
    let thread = |id: &str, project: &str, extra: Value| {
        thread_from_row(
            "e",
            &with(with(row(id), json!({"projectId": project})), extra),
        )
    };
    let first = thread(
        "t1",
        "p1",
        json!({"latestUserAuthoredMessageAt": "2026-09-23T08:30:00Z"}),
    );
    let early = json!({"createdAt": "2026-09-20T00:00:00Z", "updatedAt": "2026-09-23T08:59:00Z",
                       "latestUserMessageAt": "2026-09-23T08:59:00Z"});
    let order = |threads: &[Thread]| {
        let groups = group_projects(&projects, &GroupingSettings::default(), "", threads);
        assert_eq!(
            groups[0].key,
            format!(
                "e:{}",
                most_recent_project(&projects, threads)
                    .unwrap()
                    .workspace_root
            )
        );
        groups[0].key.clone()
    };
    for (extra, top) in [
        (
            json!({"latestUserAuthoredMessageAt": "2026-09-23T08:10:00Z"}),
            "e:/one",
        ),
        (json!({"latestUserAuthoredMessageAt": null}), "e:/one"),
        (
            json!({"latestUserAuthoredMessageAt": "2026-09-23T08:59:00Z"}),
            "e:/two",
        ),
        // An MC that does not say which messages the user typed.
        (json!({}), "e:/two"),
    ] {
        let second = thread(
            "t2",
            "p2",
            with(early.as_object().unwrap().clone(), extra).into(),
        );
        assert_eq!(order(&[first.clone(), second]), top);
    }
    let own = thread(
        "t2",
        "p2",
        json!({"latestUserAuthoredMessageAt": "2026-09-23T08:10:00Z"}),
    );
    let subagent = thread(
        "t3",
        "p2",
        json!({"latestUserMessageAt": AT, "lineage": {"relationshipToParent": "subagent"}}),
    );
    assert_eq!(order(&[first, own, subagent]), "e:/one");
}

#[test]
fn completed_is_unread_only_after_a_visit_before_it() {
    let base = json!({"latestRunId": "r", "latestRunCompletedAt": "2026-09-23T08:00:00Z"});
    let visited = |at: Value| {
        let mut extra = base.clone();
        extra["lastVisitedAt"] = at;
        thread_from_row("e", &with(row("t"), extra))
    };
    assert!(unread(&visited("2026-09-23T07:00:00Z".into())));
    assert!(!unread(&visited("2026-09-23T08:30:00Z".into())));
    // Never visited: nothing to compare against.
    assert!(!unread(&visited(Value::Null)));
    assert!(unread(&visited("garbage".into())));
    assert_eq!(
        state(&visited("2026-09-23T07:00:00Z".into()), false, false, now()),
        "done"
    );
}

#[test]
fn a_rows_state_splits_the_start_of_a_run_and_ranks_the_rest() {
    let thread = |extra: Value| thread_from_row("e", &with(row("t"), extra));
    let of = |extra: Value| state(&thread(extra), false, false, now());
    assert_eq!(of(json!({})), "");
    for (run, expected) in [
        ("preparing", "preparing"),
        ("queued", "queued"),
        ("starting", "starting"),
        ("running", "working"),
        ("idle", ""),
        ("failed", "failed"),
    ] {
        assert_eq!(
            of(json!({"latestRunId": "r", "status": run})),
            expected,
            "{run}"
        );
    }
    // Work still open after the run is what makes a thread wait.
    assert_eq!(
        of(json!({"latestRunId": "r", "status": "completed", "pendingBackgroundTasks": ["bg"]})),
        "waiting"
    );

    // What the user has not seen yet.
    let unseen = |status: &str| {
        json!({
            "latestRunId": "r", "status": status,
            "latestRunCompletedAt": "2026-09-23T08:00:00Z",
            "lastVisitedAt": "2026-09-23T07:00:00Z",
        })
    };
    assert_eq!(of(unseen("completed")), "done");
    assert_eq!(of(unseen("interrupted")), "stopped");
    assert_eq!(of(unseen("cancelled")), "stopped");
    assert_eq!(of(unseen("failed")), "failed");
    let mut seen = unseen("interrupted");
    seen["lastVisitedAt"] = AT.into();
    assert_eq!(of(seen), "");

    // A plan outranks the finish it came with, until the thread is parked.
    let mut plan = unseen("completed");
    plan["interactionMode"] = "plan".into();
    plan["hasActionableProposedPlan"] = true.into();
    let plan = thread(plan);
    assert_eq!(state(&plan, false, false, now()), "plan");
    assert_eq!(state(&plan, false, true, now()), "done");

    // Nothing else can be acted on while the thread moves or its MC is away.
    let moving = Thread {
        moving_to: Some("Server".into()),
        ..plan
    };
    assert_eq!(state(&moving, false, false, now()), "moving");
    assert_eq!(state(&moving, true, false, now()), "offline");
}

#[test]
fn a_woken_row_says_so_until_something_more_urgent_does() {
    let woken = json!({
        "snoozedUntil": "2026-09-23T08:30:00Z",
        "snoozedAt": "2026-09-23T06:00:00Z",
        "lastVisitedAt": "2026-09-23T07:00:00Z",
    });
    let of = |extra: Value| {
        let row = with(with(row("t"), woken.clone()), extra);
        state(&thread_from_row("e", &row), false, false, now())
    };
    assert_eq!(of(json!({})), "woke");
    assert_eq!(
        of(json!({"latestRunId": "r", "status": "failed"})),
        "failed"
    );
    assert_eq!(
        of(json!({"pendingRuntimeRequest": {"kind": "approval"}})),
        "approval"
    );
}

#[test]
fn sections_follow_capabilities_and_hide_what_is_not_listed() {
    let threads = [
        thread_from_row(
            "e",
            &with(
                row("snoozed"),
                json!({"snoozedUntil": "2026-09-23T10:00:00Z"}),
            ),
        ),
        thread_from_row(
            "e",
            &with(row("settled"), json!({"settledOverride": "settled"})),
        ),
        thread_from_row("e", &with(row("pinned"), json!({"pinnedAt": AT}))),
        thread_from_row("e", &row("active")),
        thread_from_row("e", &with(row("archived"), json!({"archivedAt": AT}))),
        thread_from_row(
            "e",
            &with(
                row("sub"),
                json!({"lineage": {"relationshipToParent": "subagent"}}),
            ),
        ),
        thread_from_row(
            "e",
            &with(
                row("unlisted"),
                json!({"plugin": {"id": "x", "listed": false}}),
            ),
        ),
        thread_from_row("other", &row("scoped-out")),
    ];
    let ids = |list: &[&Thread]| list.iter().map(|t| t.id.clone()).collect::<Vec<_>>();
    let scope: HashSet<String> = ["e:p1".to_owned()].into();
    let sections = partition(&threads, Some(&scope), &|_| all(), now());
    assert_eq!(ids(&sections.snoozed), ["snoozed"]);
    assert_eq!(ids(&sections.settled), ["settled"]);
    assert_eq!(ids(&sections.pinned), ["pinned"]);
    assert_eq!(ids(&sections.active), ["active"]);
    // An environment without the capabilities never shelves a thread.
    let none = partition(&threads, Some(&scope), &|_| Capabilities::default(), now());
    assert_eq!(ids(&none.active).len(), 3);
    assert!(none.snoozed.is_empty() && none.settled.is_empty());
}

/// What wakes a snoozed thread early, row by row. The client has to answer
/// what the MC's `HalC2.Orchestration.Settlement.snoozed?/2` answers for
/// the same row: where the two differ the thread reads active here while
/// the MC keeps it shelved. The same table runs over the TUI's copy of the
/// rule in packages/client-runtime/src/state/threadSnoozed.test.ts.
///
/// Upstream #22202: a run that finished is not news the snooze has to end
/// for. Upstream #30063: the row's `updatedAt` moves with every rename and
/// sync, so only the run's own times say when it failed.
#[test]
fn what_wakes_a_snoozed_thread_is_what_the_mc_says() {
    const SNOOZED_AT: &str = "2026-09-23T08:00:00Z";
    const BEFORE: &str = "2026-09-23T07:30:00Z";
    const BEGAN: &str = "2026-09-23T08:10:00Z";
    const AFTER: &str = "2026-09-23T08:30:00Z";
    let table: [(&str, Value, bool, Option<&str>); 15] = [
        ("a quiet snooze", json!({}), false, None),
        (
            "a run that finished after it",
            json!({"latestRunId": "r", "status": "idle",
                   "latestRunStartedAt": BEGAN, "latestRunCompletedAt": AFTER}),
            false,
            None,
        ),
        (
            "a run that finished before it",
            json!({"latestRunId": "r", "status": "idle",
                   "latestRunStartedAt": BEFORE, "latestRunCompletedAt": BEFORE}),
            false,
            None,
        ),
        (
            "a run that began after it and failed",
            json!({"latestRunId": "r", "status": "failed",
                   "latestRunStartedAt": BEGAN, "latestRunCompletedAt": AFTER}),
            true,
            Some(AFTER),
        ),
        (
            "a failure from a run that was already going",
            json!({"latestRunId": "r", "status": "failed",
                   "latestRunStartedAt": BEFORE, "latestRunCompletedAt": AFTER}),
            false,
            None,
        ),
        (
            "a failure the run never stamped an end on",
            json!({"latestRunId": "r", "status": "failed", "latestRunStartedAt": BEGAN}),
            false,
            None,
        ),
        (
            "a failure with no times of its own",
            json!({"latestRunId": "r", "status": "failed"}),
            false,
            None,
        ),
        (
            "a failure with nothing snoozed over it",
            json!({"snoozedAt": null, "latestRunId": "r", "status": "failed",
                   "latestRunStartedAt": BEGAN, "latestRunCompletedAt": AFTER}),
            true,
            Some(AFTER),
        ),
        (
            "an approval",
            json!({"latestRunId": "r", "status": "running",
                   "pendingRuntimeRequest": {"kind": "command_approval", "createdAt": AFTER}}),
            true,
            Some(AT),
        ),
        (
            "a question asked after it",
            json!({"latestRunId": "r", "status": "running",
                   "pendingRuntimeRequest": {"kind": "user_input", "createdAt": AFTER}}),
            true,
            Some(AFTER),
        ),
        (
            "a question the user snoozed over",
            json!({"latestRunId": "r", "status": "running",
                   "pendingRuntimeRequest": {"kind": "user_input", "createdAt": BEFORE}}),
            false,
            None,
        ),
        (
            "a question with no time",
            json!({"latestRunId": "r", "status": "running",
                   "pendingRuntimeRequest": {"kind": "user_input"}}),
            true,
            Some(AT),
        ),
        (
            "a refresh of the provider's credentials",
            json!({"latestRunId": "r", "status": "running",
                   "pendingRuntimeRequest": {"kind": "auth_refresh", "createdAt": AFTER}}),
            false,
            None,
        ),
        (
            "a failure under a question snoozed over",
            json!({"latestRunId": "r", "status": "failed",
                   "latestRunStartedAt": BEGAN, "latestRunCompletedAt": AFTER,
                   "pendingRuntimeRequest": {"kind": "user_input", "createdAt": BEFORE}}),
            true,
            Some(AFTER),
        ),
        (
            "a run still going",
            json!({"latestRunId": "r", "status": "running", "latestRunStartedAt": BEGAN}),
            false,
            None,
        ),
    ];
    let snoozed = json!({"snoozedUntil": "2026-09-23T12:00:00Z", "snoozedAt": SNOOZED_AT});
    for (name, extras, wakes, woke) in table {
        let thread = thread_from_row("e", &with(with(row("t"), snoozed.clone()), extras));
        assert_eq!(
            !effective_snoozed(&thread, now()),
            wakes,
            "{name} wakes: {wakes}"
        );
        assert_eq!(woke_at(&thread, now()).as_deref(), woke, "{name} woke at");
    }
}

#[test]
fn a_wake_shows_on_the_row_until_the_thread_is_visited() {
    assert_eq!(wake_label("2026-09-23T12:00:00Z", now()), "3h");
    assert_eq!(wake_label("2026-09-23T09:00:30Z", now()), "1m");
    assert_eq!(wake_label("garbage", now()), "now");

    // Malformed data never hides a thread; a past wake shows until visited.
    let past = with(row("t"), json!({"snoozedUntil": "2026-09-23T08:00:00Z"}));
    let past = thread_from_row("e", &past);
    assert!(!effective_snoozed(&past, now()));
    assert_eq!(
        visible_woke_at(&past, now()).as_deref(),
        Some("2026-09-23T08:00:00Z")
    );
    let seen = Thread {
        last_visited_at: Some("2026-09-23T08:30:00Z".into()),
        ..past.clone()
    };
    assert_eq!(visible_woke_at(&seen, now()), None);
    let settled = Thread {
        settled_override: Some("settled".into()),
        ..past
    };
    assert_eq!(visible_woke_at(&settled, now()), None);
}

#[test]
fn a_thread_with_a_queued_turn_cannot_snooze() {
    let fresh = thread_from_row(
        "e",
        &with(
            row("t"),
            json!({"latestUserMessageAt": "2026-09-23T08:59:00Z"}),
        ),
    );
    assert!(has_queued_turn_start(&fresh, now()));
    assert!(!can_snooze(&fresh, now()));
    let stale = thread_from_row(
        "e",
        &with(
            row("t"),
            json!({"latestUserMessageAt": "2026-09-23T08:00:00Z"}),
        ),
    );
    assert!(can_snooze(&stale, now()));
}

#[test]
fn pinned_and_active_order_by_their_keys_then_by_age() {
    let threads = [
        thread_from_row(
            "e",
            &with(row("old"), json!({"createdAt": "2026-09-20T00:00:00Z"})),
        ),
        thread_from_row("e", &with(row("keyed-b"), json!({"activeOrderKey": "n"}))),
        thread_from_row("e", &with(row("keyed-a"), json!({"activeOrderKey": "d"}))),
        thread_from_row("e", &row("new")),
        thread_from_row("e", &with(row("pin-new"), json!({"pinnedAt": AT}))),
        thread_from_row(
            "e",
            &with(
                row("pin-keyed"),
                json!({"pinnedAt": AT, "pinOrderKey": "m", "createdAt": "2026-09-01T00:00:00Z"}),
            ),
        ),
    ];
    assert_eq!(
        build_all(&threads).ordered_keys,
        [
            "e:pin-keyed",
            "e:pin-new",
            "e:new",
            "e:old",
            "e:keyed-a",
            "e:keyed-b"
        ]
    );
}

#[test]
fn the_settled_shelf_stops_at_its_limit_but_keeps_the_open_thread() {
    let threads: Vec<Thread> = (0..SETTLED_PAGE + 5)
        .map(|n| {
            let at = format!("2026-09-{:02}T00:00:00Z", 1 + n % 20);
            thread_from_row(
                "e",
                &with(
                    row(&format!("t{n:03}")),
                    json!({"settledOverride": "settled", "settledAt": at}),
                ),
            )
        })
        .collect();
    let last = build_all(&threads).ordered_keys.last().unwrap().clone();
    let input = Input {
        active_thread_key: Some(last.clone()),
        ..Input::default()
    };
    let view = build(&threads, &input, &None, &|_| all(), now());
    let shown = view.state["settled"].as_array().unwrap();
    assert_eq!(view.state["settledTotal"], SETTLED_PAGE + 5);
    assert_eq!(shown.len(), SETTLED_PAGE + 1);
    assert_eq!(shown.last().unwrap()["key"], last.as_str());
    assert_eq!(view.parked_keys.len(), SETTLED_PAGE + 5);
}

fn settled(id: &str, extra: Value) -> Thread {
    thread_from_row("e", &with(row(id), with_settled(extra)))
}

fn with_settled(extra: Value) -> Value {
    let mut base = json!({"settledOverride": "settled", "settledAt": AT});
    for (k, v) in extra.as_object().unwrap() {
        base[k] = v.clone();
    }
    base
}

fn reviews() -> Value {
    json!({"plugin": {"id": "code-review", "kind": "review", "listed": true}})
}

fn settled_titles(view: &View) -> Vec<String> {
    view.state["settled"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["key"].as_str().unwrap().to_owned())
        .collect()
}

#[test]
fn the_settled_shelf_lists_the_limit_it_is_given_and_says_its_page() {
    let threads: Vec<Thread> = (0..7)
        .map(|n| settled(&format!("t{n}"), json!({})))
        .collect();
    let input = Input {
        settled_limit: 5,
        settled_page: 3,
        ..Input::default()
    };
    let view = build(&threads, &input, &None, &|_| all(), now());
    assert_eq!(settled_titles(&view).len(), 5);
    assert_eq!(view.state["settledTotal"], 7);
    assert_eq!(view.state["settledPage"], 3);
    assert_eq!(build_all(&threads).state["settledPage"], SETTLED_PAGE);
}

#[test]
fn settled_plugin_threads_stay_out_of_the_shelf_and_its_count_unless_asked() {
    let threads = [
        settled("own", json!({})),
        settled("review-1", reviews()),
        settled("review-2", reviews()),
    ];
    let hidden = build_all(&threads);
    assert_eq!(settled_titles(&hidden), ["e:own"]);
    assert_eq!(hidden.state["settledTotal"], 1);
    // Nor are they rows to move through or to select.
    assert_eq!(hidden.ordered_keys, ["e:own"]);

    let shown = build(
        &threads,
        &Input {
            show_settled_plugin_threads: true,
            ..Input::default()
        },
        &None,
        &|_| all(),
        now(),
    );
    assert_eq!(shown.state["settledTotal"], 3);
    assert_eq!(settled_titles(&shown).len(), 3);
}

#[test]
fn the_open_settled_plugin_thread_stays_listed() {
    let threads = [settled("own", json!({})), settled("review-1", reviews())];
    let input = Input {
        active_thread_key: Some("e:review-1".into()),
        ..Input::default()
    };
    let view = build(&threads, &input, &None, &|_| all(), now());
    assert_eq!(settled_titles(&view).len(), 2);
    assert_eq!(view.state["settledTotal"], 2);
}

#[test]
fn plugin_threads_are_hidden_before_the_shelf_pages() {
    // Three of five are the plugin's: a page of two still fills with the user's.
    let threads = [
        settled("a", json!({"settledAt": "2026-09-23T08:05:00Z"})),
        settled("r1", with_settled(reviews())),
        settled("b", json!({"settledAt": "2026-09-23T08:04:00Z"})),
        settled("r2", with_settled(reviews())),
        settled("r3", with_settled(reviews())),
    ];
    let input = Input {
        settled_limit: 2,
        settled_page: 2,
        ..Input::default()
    };
    let view = build(&threads, &input, &None, &|_| all(), now());
    assert_eq!(settled_titles(&view), ["e:a", "e:b"]);
    assert_eq!(view.state["settledTotal"], 2);
}

// A time of day reads with plain spaces whatever the locale separates it
// with: the narrow no-break space (U+202F) of newer CLDR data, and the
// no-break space (U+00A0) some locales put inside "p. m.".
#[test]
fn a_time_of_day_has_plain_spaces() {
    assert_eq!(plain_spaces("6\u{202F}PM\u{00A0}x"), "6 PM x");
    assert_eq!(plain_spaces("6:05 PM"), "6:05 PM");
    let evening = Utc.with_ymd_and_hms(2026, 9, 23, 18, 5, 0).unwrap();
    for name in ["en_US", "es_ES", "de_DE"] {
        let locale = Locale::named(name);
        for format in ["locale", "12-hour", "24-hour"] {
            let time = time_of_day(&evening, format, &locale);
            assert!(
                !time.contains(['\u{202F}', '\u{00A0}']),
                "{name} {format}: {time}"
            );
        }
    }
    let en = Locale::named("en_US");
    assert_eq!(time_of_day(&evening, "12-hour", &en), "6:05 PM");
    assert_eq!(time_of_day(&evening, "24-hour", &en), "18:05");
}

#[test]
fn rows_carry_their_project_offline_state_and_selection() {
    let projects = [project_from_row(
        "e",
        &json!({"id": "p1", "title": "Shop", "workspaceRoot": "/w/shop", "updatedAt": AT})
            .as_object()
            .unwrap()
            .clone(),
    )];
    let threads = [
        thread_from_row("e", &with(row("t1"), json!({"branch": "main"}))),
        thread_from_row(
            "e",
            &with(row("t2"), json!({"latestRunId": "r", "status": "running"})),
        ),
    ];
    let groups = group_projects(&projects, &GroupingSettings::default(), "e", &threads);
    let input = Input {
        projects: groups,
        local_environment_id: Some("e".into()),
        offline_environments: ["e".to_owned()].into(),
        selected_keys: ["e:t2".to_owned(), "e:gone".to_owned()].into(),
        jump_labels: vec!["Ctrl+1".into()],
        show_jump_hints: true,
        describe_wake: Some(Box::new(|u: &str| format!("at {u}"))),
        ..Input::default()
    };
    let view = build(&threads, &input, &None, &|_| all(), now());
    let state = &view.state;
    assert_eq!(state["projects"][0]["displayName"], "Shop");
    assert_eq!(state["projects"][0]["threadCount"], 2);
    assert_eq!(state["projects"][0]["status"], "working");
    // Every machine's project in the group, as a page names the group by.
    assert_eq!(state["projects"][0]["memberKeys"], json!(["e:p1"]));
    assert_eq!(state["localProjects"][0]["key"], "e:p1");
    assert_eq!(state["selectedKeys"], json!(["e:t2"]));
    let first = &state["active"][0];
    assert_eq!(first["projectKey"], "e:/w/shop");
    assert_eq!(first["offline"], true);
    assert_eq!(first["canSettle"], false);
    assert_eq!(first["jumpLabel"], "Ctrl+1");
    assert_eq!(state["active"][1]["jumpLabel"], Value::Null);
    assert_eq!(first["preview"]["project"], "Shop");
}

fn project(env: &str, id: &str, root: &str, extra: Value) -> Project {
    let base =
        json!({"id": id, "title": id, "workspaceRoot": root, "createdAt": AT, "updatedAt": AT});
    project_from_row(env, &with(base.as_object().unwrap().clone(), extra))
}

#[test]
fn projects_group_by_repository_across_machines() {
    let identity = |root: &str| json!({"repositoryIdentity": {"canonicalKey": "github.com/me/shop", "rootPath": root, "name": "shop"}});
    let projects = [
        project("a", "p1", "/w/shop", identity("/w/shop")),
        project("b", "p2", "/home/b/shop/", identity("/home/b/shop")),
        project("b", "p3", "/home/b/shop/web", identity("/home/b/shop")),
        project("a", "p4", "/w/other", json!({})),
    ];
    let by = |mode: &str| {
        let settings = GroupingSettings {
            mode: mode.into(),
            sort_order: "manual".into(),
            ..GroupingSettings::default()
        };
        group_projects(&projects, &settings, "b", &[])
            .into_iter()
            .map(|g| (g.key, g.member_keys))
            .collect::<Vec<_>>()
    };
    assert_eq!(
        by("repository"),
        [
            (
                "github.com/me/shop".to_owned(),
                vec!["a:p1".to_owned(), "b:p2".into(), "b:p3".into()]
            ),
            ("a:/w/other".to_owned(), vec!["a:p4".to_owned()]),
        ]
    );
    let paths = by("repository_path");
    assert_eq!(paths[0].1, ["a:p1", "b:p2"]);
    assert_eq!(paths[1].0, "github.com/me/shop::web");
    assert_eq!(by("separate").len(), 4);

    let groups = group_projects(&projects, &GroupingSettings::default(), "b", &[]);
    let shop = groups
        .iter()
        .find(|g| g.key == "github.com/me/shop")
        .unwrap();
    // The preferred environment represents; differing titles fall back to the name.
    assert_eq!(shop.summary["environmentId"], "b");
    assert_eq!(shop.summary["displayName"], "shop");
}

#[test]
fn a_folder_override_beats_the_mode() {
    let projects = [project(
        "a",
        "p1",
        "/w/shop",
        json!({"repositoryIdentity": {"canonicalKey": "k", "rootPath": "/w/shop"}}),
    )];
    let settings = GroupingSettings {
        overrides: [("a:/w/shop".to_owned(), "separate".to_owned())].into(),
        ..GroupingSettings::default()
    };
    assert_eq!(
        group_projects(&projects, &settings, "", &[])[0].key,
        "a:/w/shop"
    );
}

#[test]
fn projects_sort_by_their_latest_thread() {
    let projects = [
        project(
            "e",
            "p1",
            "/one",
            json!({"updatedAt": "2026-09-01T00:00:00Z"}),
        ),
        project(
            "e",
            "p2",
            "/two",
            json!({"updatedAt": "2026-09-10T00:00:00Z"}),
        ),
    ];
    let threads = [thread_from_row(
        "e",
        &with(
            row("t"),
            json!({"projectId": "p1", "latestUserMessageAt": "2026-09-20T00:00:00Z"}),
        ),
    )];
    let order = |sort: &str| {
        let settings = GroupingSettings {
            sort_order: sort.into(),
            ..GroupingSettings::default()
        };
        group_projects(&projects, &settings, "", &threads)
            .into_iter()
            .map(|g| g.key)
            .collect::<Vec<_>>()
    };
    assert_eq!(order("updated_at"), ["e:/one", "e:/two"]);
    assert_eq!(order("manual"), ["e:/one", "e:/two"]);
    assert_eq!(most_recent_project(&projects, &threads).unwrap().id, "p1");
    assert_eq!(most_recent_project(&projects, &[]).unwrap().id, "p2");
}

#[test]
fn projects_of_one_age_go_by_the_system_locales_alphabet() {
    // The C locale has no alphabet: Qt's order there is by code unit.
    if ljos::locale::Locale::system().name() == "C" {
        return;
    }
    let projects: Vec<Project> = ["z", "b", "B", "\u{e4}", "a"]
        .iter()
        .map(|title| project("e", title, &format!("/{title}"), json!({})))
        .collect();
    let titles: Vec<String> = group_projects(&projects, &GroupingSettings::default(), "", &[])
        .into_iter()
        .map(|g| g.summary["displayName"].as_str().unwrap().to_owned())
        .collect();
    // Letters, then accents, then case: not code units (`B a b z ä`), nor
    // case folded (`a B b z ä`).
    assert_eq!(titles, ["a", "\u{e4}", "b", "B", "z"]);
}

#[test]
fn windows_paths_fold() {
    assert_eq!(normalize_path(" C:/Work/Shop/ "), "c:\\work\\shop");
    assert_eq!(normalize_path("C:\\"), "c:\\");
    assert_eq!(normalize_path("/work/shop//"), "/work/shop");
    assert_eq!(normalize_path("/"), "/");
}

#[test]
fn a_folder_ending_in_a_space_is_not_the_one_beside_it() {
    assert_eq!(normalize_path("/work/notes "), "/work/notes ");
    assert_eq!(normalize_path("/work/notes /"), "/work/notes ");
    assert_eq!(normalize_path(" /work/notes"), "/work/notes");
}

/// A thread put away and written in later than any other of these tests.
fn parked(id: &str, snoozed: bool) -> Map<String, Value> {
    let away = if snoozed {
        json!({"snoozedUntil": "2099-01-01T00:00:00Z", "snoozedAt": AT})
    } else {
        json!({"settledOverride": "settled", "settledAt": AT})
    };
    let written = with(
        row(id),
        json!({"latestUserMessageAt": "2026-09-23T08:59:00Z"}),
    );
    with(written, away)
}

/// One rule for every place that opens a project: its last written to main
/// thread that the user has not put away.
#[test]
fn a_project_opens_at_its_latest_thread_in_play() {
    let said = |id: &str, at: &str, extra: Value| {
        let row = with(
            row(id),
            json!({"latestUserMessageAt": at, "updatedAt": "2026-01-01T00:00:00Z"}),
        );
        thread_from_row("e", &with(row, extra))
    };
    let later = "2026-09-23T08:58:00Z";
    let threads = [
        said("old", "2026-09-20T00:00:00Z", json!({})),
        said("latest", "2026-09-22T00:00:00Z", json!({})),
        said("archived", later, json!({"archivedAt": AT})),
        said(
            "sub",
            later,
            json!({"lineage": {"relationshipToParent": "subagent"}}),
        ),
        said(
            "aside",
            later,
            json!({"lineage": {"relationshipToParent": "fork", "sideChat": true}}),
        ),
        said(
            "unlisted",
            later,
            json!({"plugin": {"id": "slack", "listed": false}}),
        ),
        said("elsewhere", later, json!({"projectId": "p2"})),
        thread_from_row("e", &parked("settled", false)),
        thread_from_row("e", &parked("snoozed", true)),
        thread_from_row(
            "other",
            &with(row("theirs"), json!({"latestUserMessageAt": later})),
        ),
    ];
    let project = threads[0].project_key();
    let opens = |threads: &[Thread], capabilities: Capabilities| {
        latest_in_play(threads, |key| key == project, &|_| capabilities, now())
            .map(|t| t.id.clone())
    };
    assert_eq!(opens(&threads, all()).as_deref(), Some("latest"));
    // A fork is a thread of the user's own.
    let mut forked = threads.to_vec();
    forked.push(said(
        "fork",
        later,
        json!({"lineage": {"relationshipToParent": "fork"}}),
    ));
    assert_eq!(opens(&forked, all()).as_deref(), Some("fork"));
    // An MC that keeps neither shelf has put nothing away.
    let none = Capabilities::default();
    assert_eq!(opens(&threads, none).as_deref(), Some("settled"));
    // Nothing in play is for the project's draft.
    assert_eq!(opens(&threads[2..], all()), None);
}

#[test]
fn a_deleted_thread_falls_back_to_its_projects_latest() {
    let threads = [
        thread_from_row("e", &row("gone")),
        thread_from_row(
            "e",
            &with(row("older"), json!({"updatedAt": "2026-09-01T00:00:00Z"})),
        ),
        thread_from_row(
            "e",
            &with(
                row("newer"),
                json!({"latestUserMessageAt": "2026-09-22T00:00:00Z", "updatedAt": "2026-09-01T00:00:00Z"}),
            ),
        ),
        thread_from_row("e", &with(row("archived"), json!({"archivedAt": AT}))),
        thread_from_row("e", &with(row("elsewhere"), json!({"projectId": "p2"}))),
        thread_from_row("e", &parked("settled", false)),
        thread_from_row("e", &parked("snoozed", true)),
    ];
    let fallback =
        |key: &str| fallback_after_delete(&threads, key, "updated_at", &|_| all(), now());
    assert_eq!(fallback("e:gone").as_deref(), Some("e:newer"));
    assert_eq!(fallback("e:elsewhere"), None);
    assert_eq!(fallback("e:missing"), None);
}

#[test]
fn order_keys_sit_between_their_neighbours() {
    assert_eq!(order_key_between(None, None).as_deref(), Some("n"));
    for (a, b) in [
        (None, Some("b")),
        (Some("y"), None),
        (Some("m"), Some("n")),
        (Some("az"), Some("b")),
    ] {
        let key = order_key_between(a, b).unwrap();
        assert!(valid_order_key(&key), "{key}");
        assert!(a.is_none_or(|a| a < key.as_str()), "{a:?} < {key}");
        assert!(b.is_none_or(|b| key.as_str() < b), "{key} < {b:?}");
    }
    assert_eq!(order_key_between(Some("n"), Some("m")), None);
    assert_eq!(order_key_between(Some("na"), None), None);
    let spread = spread_order_keys(30);
    assert_eq!(spread.len(), 30);
    assert!(spread.windows(2).all(|w| w[0] < w[1]));
    assert!(spread.iter().all(|k| valid_order_key(k)));
}

#[test]
fn a_move_between_keyed_neighbours_writes_one_key() {
    let ordered: Vec<String> = ["x", "moved", "y"].map(String::from).into();
    let keys: HashMap<String, Nullable> = [
        ("x".to_owned(), Some("d".to_owned())),
        ("moved".to_owned(), Some("t".to_owned())),
        ("y".to_owned(), Some("h".to_owned())),
        ("hidden".to_owned(), Some("f".to_owned())),
    ]
    .into();
    let plan = plan_reorder(&ordered, &keys, "moved");
    assert_eq!(plan.len(), 1);
    let key = &plan[0].order_key;
    assert!(
        "d" < key.as_str() && key.as_str() < "h" && key != "f",
        "{key}"
    );
}

#[test]
fn a_move_next_to_a_keyless_neighbour_respreads_the_section() {
    let ordered: Vec<String> = ["a", "moved", "b"].map(String::from).into();
    let keys: HashMap<String, Nullable> = [
        ("a".to_owned(), None),
        ("moved".to_owned(), None),
        ("b".to_owned(), Some("m".to_owned())),
    ]
    .into();
    let plan = plan_reorder(&ordered, &keys, "moved");
    let mut assigned: HashMap<String, String> =
        plan.into_iter().map(|a| (a.key, a.order_key)).collect();
    for key in &ordered {
        assigned
            .entry(key.clone())
            .or_insert_with(|| keys[key].clone().unwrap());
    }
    assert!(assigned["a"] < assigned["moved"] && assigned["moved"] < assigned["b"]);
    assert!(plan_reorder(&ordered, &keys, "absent").is_empty());
}

#[test]
fn custom_snoozes_read_durations_and_local_dates() {
    let now = Utc.timestamp_millis_opt(now()).unwrap();
    let duration = |amount: &str, unit: &str| {
        resolve_custom_snooze(
            &CustomSnooze {
                mode: "duration".into(),
                amount: amount.into(),
                unit: unit.into(),
                ..CustomSnooze::default()
            },
            now,
            &Utc,
        )
    };
    assert_eq!(
        duration("1.5", "hours").as_deref(),
        Some("2026-09-23T10:30:00.000Z")
    );
    assert_eq!(
        duration("2", "days").as_deref(),
        Some("2026-09-25T09:00:00.000Z")
    );
    assert_eq!(duration("0", "hours"), None);
    assert_eq!(duration("nope", "hours"), None);

    let oslo = FixedOffset::east_opt(2 * 3600).unwrap();
    let date = |date: &str, time: &str| {
        resolve_custom_snooze(
            &CustomSnooze {
                mode: "date".into(),
                date: date.into(),
                time: time.into(),
                ..CustomSnooze::default()
            },
            now,
            &oslo,
        )
    };
    assert_eq!(
        date("2026-09-25", "08:30").as_deref(),
        Some("2026-09-25T06:30:00.000Z")
    );
    assert_eq!(date("2026-09-23", "10:00"), None, "in the past");
    assert_eq!(date("2026-9-25", "08:30"), None);
    assert_eq!(date("2026-09-25", "25:00"), None);
}

#[test]
fn a_skipped_hour_is_not_a_snooze_time() {
    // A zone that jumps 02:00 -> 03:00 on 2026-03-29, as Europe does.
    #[derive(Clone, Copy, Debug)]
    struct Spring;
    impl chrono::Offset for Spring {
        fn fix(&self) -> FixedOffset {
            FixedOffset::east_opt(3600).unwrap()
        }
    }
    impl TimeZone for Spring {
        type Offset = Spring;
        fn from_offset(_: &Spring) -> Spring {
            Spring
        }
        fn offset_from_local_date(&self, _: &NaiveDate) -> chrono::LocalResult<Spring> {
            chrono::LocalResult::Single(Spring)
        }
        fn offset_from_local_datetime(&self, local: &NaiveDateTime) -> chrono::LocalResult<Spring> {
            let gap = NaiveDate::from_ymd_opt(2026, 3, 29)
                .unwrap()
                .and_hms_opt(2, 0, 0)
                .unwrap();
            if *local >= gap && *local < gap + Duration::hours(1) {
                chrono::LocalResult::None
            } else {
                chrono::LocalResult::Single(Spring)
            }
        }
        fn offset_from_utc_date(&self, _: &NaiveDate) -> Spring {
            Spring
        }
        fn offset_from_utc_datetime(&self, _: &NaiveDateTime) -> Spring {
            Spring
        }
    }
    let now = Utc.with_ymd_and_hms(2026, 3, 1, 0, 0, 0).unwrap();
    let at = |time: &str| {
        resolve_custom_snooze(
            &CustomSnooze {
                mode: "date".into(),
                date: "2026-03-29".into(),
                time: time.into(),
                ..CustomSnooze::default()
            },
            now,
            &Spring,
        )
    };
    assert_eq!(at("02:30"), None);
    assert!(at("03:30").is_some());
}

#[test]
fn presets_step_by_calendar_days() {
    let zone = FixedOffset::east_opt(0).unwrap();
    // A Wednesday morning.
    let now = zone.with_ymd_and_hms(2026, 9, 23, 9, 0, 0).unwrap();
    let defaults = snooze_options::defaults();
    let presets = snooze_presets(&now, &defaults, "24-hour", &Locale::named("en_US"));
    let ids: Vec<&str> = presets.iter().map(|p| p.id.as_str()).collect();
    assert_eq!(
        ids,
        [
            "after:60",
            "after:180",
            "at:today:18:00",
            "at:tomorrow:09:00",
            "at:monday:09:00"
        ]
    );
    let labels: Vec<&str> = presets.iter().map(|p| p.label.as_str()).collect();
    assert_eq!(
        labels,
        [
            "In 1 hour",
            "In 3 hours",
            "This evening",
            "Tomorrow",
            "Next week"
        ]
    );
    assert_eq!(presets[0].when_label, "10:00");
    assert_eq!(presets[2].snoozed_until, "2026-09-23T18:00:00.000Z");
    assert_eq!(presets[3].snoozed_until, "2026-09-24T09:00:00.000Z");
    assert_eq!(presets[4].snoozed_until, "2026-09-28T09:00:00.000Z");
    assert_eq!(presets[4].when_label, "Mon 09:00");

    // Late in the day there is no evening; on a Sunday tomorrow is next week.
    let sunday_night = zone.with_ymd_and_hms(2026, 9, 27, 17, 30, 0).unwrap();
    let ids: Vec<String> =
        snooze_presets(&sunday_night, &defaults, "12-hour", &Locale::named("en_US"))
            .into_iter()
            .map(|p| p.id)
            .collect();
    assert_eq!(ids, ["after:60", "after:180", "at:tomorrow:09:00"]);
}

#[test]
fn snooze_options_are_named_for_when_they_wake() {
    let zone = FixedOffset::east_opt(0).unwrap();
    let en = Locale::named("en_US");
    let option = |text: &str| snooze_options::parse(text).unwrap();
    let with = |extra: &str| {
        let mut options = snooze_options::defaults();
        options.push(option(extra));
        options
    };
    let presets = |now: &DateTime<FixedOffset>, options: &[SnoozeOption]| {
        snooze_presets(now, options, "24-hour", &en)
    };

    // Sunday 10:00: Monday at 18:00 is tomorrow.
    let sunday = zone.with_ymd_and_hms(2026, 9, 27, 10, 0, 0).unwrap();
    let found = presets(&sunday, &with("Monday at 18:00"));
    let monday = found.iter().find(|p| p.id == "at:monday:18:00").unwrap();
    assert_eq!(monday.label, "Tomorrow");
    assert_eq!(monday.snoozed_until, "2026-09-28T18:00:00.000Z");

    // Wednesday 19:00: today at 18:00 has passed, and within an hour of a
    // time later today it is hidden too.
    let evening = zone.with_ymd_and_hms(2026, 9, 23, 19, 0, 0).unwrap();
    assert!(
        !presets(&evening, &with("Today at 18:00"))
            .iter()
            .any(|p| p.id == "at:today:18:00")
    );
    let close = zone.with_ymd_and_hms(2026, 9, 23, 17, 30, 0).unwrap();
    assert!(
        !presets(&close, &snooze_options::defaults())
            .iter()
            .any(|p| p.id == "at:today:18:00")
    );

    // Wednesday 10:00: in 8 hours wakes when this evening does, offered once.
    let morning = zone.with_ymd_and_hms(2026, 9, 23, 10, 0, 0).unwrap();
    let found = presets(&morning, &with("In 8 hours"));
    let at_six = found
        .iter()
        .filter(|p| p.snoozed_until == "2026-09-23T18:00:00.000Z")
        .count();
    assert_eq!(at_six, 1);

    // Soonest first, whatever order the user kept them in.
    let mine = [
        option("Monday at 18:00"),
        option("Tomorrow at 21:00"),
        option("In 2 hours"),
    ];
    let ids: Vec<String> = presets(&morning, &mine).into_iter().map(|p| p.id).collect();
    assert_eq!(ids, ["after:120", "at:tomorrow:21:00", "at:monday:18:00"]);
    let labels: Vec<String> = presets(&morning, &mine)
        .into_iter()
        .map(|p| p.label)
        .collect();
    assert_eq!(labels, ["In 2 hours", "Tomorrow", "Next week"]);
}

#[test]
fn the_first_option_wins_a_wake_minute() {
    // At 10:00:30 "In 2 hours" wakes at 12:00:30, after "Today at 12:00" by
    // the clock but in the same minute; it is first in the list, so it stays.
    let zone = FixedOffset::east_opt(0).unwrap();
    let now = zone.with_ymd_and_hms(2026, 9, 23, 10, 0, 30).unwrap();
    let options = [
        snooze_options::parse("In 2 hours").unwrap(),
        snooze_options::parse("Today at 12:00").unwrap(),
    ];
    let ids: Vec<String> = snooze_presets(&now, &options, "24-hour", &Locale::named("en_US"))
        .into_iter()
        .map(|p| p.id)
        .collect();
    assert_eq!(ids, ["after:120"]);
}

#[test]
fn a_skipped_time_moves_on_by_the_change() {
    // Lord Howe Island jumps half an hour, 02:00 to 02:30, on 2026-10-04:
    // 02:15 is 02:45, as JavaScript's setHours (and so the TUI) has it.
    #[derive(Clone, Copy, Debug)]
    struct LordHowe;
    fn summer() -> FixedOffset {
        FixedOffset::east_opt(11 * 3600).unwrap()
    }
    fn winter() -> FixedOffset {
        FixedOffset::east_opt(10 * 3600 + 1800).unwrap()
    }
    impl TimeZone for LordHowe {
        type Offset = FixedOffset;
        fn from_offset(_: &FixedOffset) -> LordHowe {
            LordHowe
        }
        fn offset_from_local_date(&self, _: &NaiveDate) -> chrono::LocalResult<FixedOffset> {
            chrono::LocalResult::Single(winter())
        }
        fn offset_from_local_datetime(
            &self,
            local: &NaiveDateTime,
        ) -> chrono::LocalResult<FixedOffset> {
            let gap = NaiveDate::from_ymd_opt(2026, 10, 4)
                .unwrap()
                .and_hms_opt(2, 0, 0)
                .unwrap();
            if *local < gap {
                chrono::LocalResult::Single(winter())
            } else if *local < gap + Duration::minutes(30) {
                chrono::LocalResult::None
            } else {
                chrono::LocalResult::Single(summer())
            }
        }
        fn offset_from_utc_date(&self, _: &NaiveDate) -> FixedOffset {
            winter()
        }
        fn offset_from_utc_datetime(&self, utc: &NaiveDateTime) -> FixedOffset {
            let change = NaiveDate::from_ymd_opt(2026, 10, 3)
                .unwrap()
                .and_hms_opt(15, 30, 0)
                .unwrap();
            if *utc < change { winter() } else { summer() }
        }
    }
    let now = LordHowe.from_utc_datetime(
        &NaiveDate::from_ymd_opt(2026, 10, 3)
            .unwrap()
            .and_hms_opt(1, 30, 0)
            .unwrap(),
    );
    let options = [snooze_options::parse("Tomorrow at 02:15").unwrap()];
    let presets = snooze_presets(&now, &options, "24-hour", &Locale::named("en_US"));
    assert_eq!(presets[0].snoozed_until, "2026-10-03T15:45:00.000Z");
}

#[test]
fn snooze_options_read_leniently() {
    let read = |value: Value| snooze_options::read(Some(&value));
    // No key, or no list: the defaults.
    assert_eq!(snooze_options::read(None), snooze_options::defaults());
    assert_eq!(read(json!("nope")), snooze_options::defaults());
    // Entries a client cannot read are dropped; nothing readable is the defaults.
    assert_eq!(
        read(
            json!([{"kind": "after", "minutes": 90}, {"kind": "at", "day": "someday", "time": "09:00"}, 7])
        ),
        [SnoozeOption::After { minutes: 90 }]
    );
    assert_eq!(
        read(json!([{"kind": "after", "minutes": 0}])),
        snooze_options::defaults()
    );
    // An empty list (the MC refuses one) is the defaults; past the cap, the
    // first eight.
    assert_eq!(read(json!([])), snooze_options::defaults());
    let many: Vec<Value> = (1..=10)
        .map(|h| json!({"kind": "after", "minutes": h * 60}))
        .collect();
    assert_eq!(read(Value::Array(many)).len(), snooze_options::MAX);
}

#[test]
fn snooze_options_parse_as_labelled() {
    for option in snooze_options::defaults() {
        let label = snooze_options::label(&option);
        assert_eq!(snooze_options::parse(&label), Some(option), "{label}");
    }
    let parse = snooze_options::parse;
    assert_eq!(parse("45m"), Some(SnoozeOption::After { minutes: 45 }));
    assert_eq!(
        parse("in 3 days"),
        Some(SnoozeOption::After {
            minutes: 3 * 24 * 60
        })
    );
    assert_eq!(
        parse("monday 8:30"),
        Some(SnoozeOption::At {
            day: "monday".into(),
            hour: 8,
            minute: 30
        })
    );
    assert_eq!(
        parse("Tomorrow at 21:00")
            .map(|o| snooze_options::id(&o))
            .as_deref(),
        Some("at:tomorrow:21:00")
    );
    for bad in [
        "",
        "soon",
        "In 31 days",
        "0h",
        "Monday at 25:00",
        "Someday 09:00",
        "Monday 9:5",
    ] {
        assert_eq!(parse(bad), None, "{bad}");
    }
}

#[test]
fn wake_descriptions_name_the_day() {
    let zone = FixedOffset::east_opt(0).unwrap();
    let now = zone.with_ymd_and_hms(2026, 9, 23, 9, 0, 0).unwrap();
    let en = Locale::named("en_US");
    let describe = |at: &str| wake_description(at, &now, "12-hour", &en);
    assert_eq!(describe("2026-09-23T17:30:00Z"), "5:30 PM");
    assert_eq!(describe("2026-09-24T09:00:00Z"), "tomorrow 9:00 AM");
    assert_eq!(describe("2026-09-28T00:00:00Z"), "Mon 12:00 AM");
    assert_eq!(describe("2026-10-05T09:00:00Z"), "Oct 5, 9:00 AM");
    assert_eq!(describe("nope"), "");
    // "locale" is the locale's short time; days and months are its words.
    let de = Locale::named("de_DE");
    let describe = |at: &str| wake_description(at, &now, "locale", &de);
    assert_eq!(describe("2026-09-23T17:30:00Z"), "17:30");
    assert_eq!(describe("2026-09-28T00:00:00Z"), "Mo. 00:00");
    assert_eq!(describe("2026-10-05T09:00:00Z"), "Okt. 5, 09:00");
    assert_eq!(
        wake_description("2026-09-23T17:30:00Z", &now, "locale", &en),
        "5:30 PM"
    );
}

#[test]
fn iso_round_trips_through_milliseconds() {
    let ms = parse_iso(Some("2026-09-23T09:00:00.250+02:00")).unwrap();
    assert_eq!(
        format_iso(&Utc.timestamp_millis_opt(ms).unwrap()),
        "2026-09-23T07:00:00.250Z"
    );
    assert_eq!(parse_iso(Some("")), None);
    assert_eq!(parse_iso(Some("yesterday")), None);
}

// The Working section's tracker against desktop-qt's rules as first ported
// (`Reference`): every thread observed keeps a state, so the tracker that
// keeps only the working ones must answer the same for any order of
// observations.
mod working_tracker {
    use super::*;
    use proptest::prelude::*;

    #[derive(Default)]
    struct Reference {
        states: HashMap<String, (bool, Option<i64>, Option<String>)>,
        /// The runs going when last observed.
        running: HashSet<String>,
        returns: HashMap<String, i64>,
    }

    impl Reference {
        fn observe(&mut self, threads: &[Thread], now_ms: i64) {
            let mut present = HashSet::new();
            for thread in threads {
                let key = thread.key();
                present.insert(key.clone());
                let previous = self.states.get(&key).cloned();
                let was_working = previous.as_ref().is_some_and(|p| p.0);
                let actual = working(thread);
                let placement = (actual || was_working).then(|| {
                    [
                        &thread.archived_at,
                        &thread.pinned_at,
                        &thread.settled_override,
                        &thread.settled_at,
                        &thread.snoozed_at,
                        &thread.snoozed_until,
                        &thread.active_order_key,
                    ]
                    .iter()
                    .map(|field| field.as_ref().map_or("-".to_owned(), |v| format!("={v}")))
                    .collect::<Vec<_>>()
                    .join("\u{1f}")
                });
                let actionable = thread.has_pending_approvals
                    || thread.has_pending_user_input
                    || thread
                        .latest_run
                        .as_ref()
                        .is_some_and(|r| r.status == "failed");
                let moved = previous.as_ref().is_some_and(|p| p.2 != placement);
                let excluded = thread.archived_at.is_some()
                    || thread.pinned_at.is_some()
                    || effective_snoozed(thread, now_ms);
                let was_running = self.running.remove(&key);
                if thread
                    .runtime
                    .as_ref()
                    .is_some_and(|r| r.status == "running")
                {
                    self.running.insert(key.clone());
                }
                let stale = was_running
                    && thread
                        .latest_run
                        .as_ref()
                        .and_then(|r| parse(&r.completed_at))
                        .is_some_and(|at| at < now_ms - 60_000);
                let deadline =
                    (!actual && was_working && !actionable && !moved && !excluded && !stale).then(
                        || {
                            previous
                                .as_ref()
                                .and_then(|p| p.1)
                                .unwrap_or(now_ms + WORKING_EXIT_GRACE_MS)
                        },
                    );
                let still_working = actual || deadline.is_some_and(|d| d > now_ms);
                if was_working && !still_working {
                    self.returns.insert(key.clone(), now_ms);
                }
                let deadline = still_working.then_some(deadline).flatten();
                self.states
                    .insert(key, (still_working, deadline, placement));
            }
            self.states.retain(|key, _| present.contains(key));
            self.running.retain(|key| present.contains(key));
            self.returns.retain(|key, _| present.contains(key));
        }

        fn is_working(&self, thread: &Thread) -> bool {
            self.states
                .get(&thread.key())
                .map_or_else(|| working(thread), |s| s.0)
        }
    }

    /// Of four threads, the ones in a list and how each is: with background
    /// work, asking, its run (failed, going, ended now or long ago), pinned,
    /// and its place among the active ones.
    fn threads() -> impl Strategy<Value = Vec<Thread>> {
        prop::collection::vec(
            (
                any::<bool>(),
                any::<bool>(),
                prop::sample::select(vec!["", "failed", "running", "ended", "ended long ago"]),
                any::<bool>(),
                prop::option::of(prop::sample::select(vec!["a", "b"])),
            ),
            4,
        )
        .prop_flat_map(|shapes| (Just(shapes), prop::collection::vec(any::<bool>(), 4)))
        .prop_map(|(shapes, listed)| {
            shapes
                .into_iter()
                .zip(listed)
                .enumerate()
                .filter(|(_, (_, listed))| *listed)
                .map(|(i, ((busy, asking, run, pinned, order), _))| Thread {
                    environment_id: "e".into(),
                    id: format!("t{i}"),
                    created_at: AT.into(),
                    listed: true,
                    pending_background_tasks: usize::from(busy),
                    has_pending_approvals: asking,
                    runtime: (run == "running").then(|| RuntimeSummary {
                        status: "running".into(),
                        ..Default::default()
                    }),
                    latest_run: (!run.is_empty()).then(|| RunSummary {
                        status: if run.starts_with("ended") {
                            "completed".into()
                        } else {
                            run.into()
                        },
                        completed_at: match run {
                            "ended" => Some(AT.to_owned()),
                            "ended long ago" => Some("2026-09-23T08:00:00Z".to_owned()),
                            _ => None,
                        },
                        ..Default::default()
                    }),
                    pinned_at: pinned.then(|| AT.to_owned()),
                    active_order_key: order.map(str::to_owned),
                    ..Default::default()
                })
                .collect()
        })
    }

    proptest! {
        #[test]
        fn the_tracker_answers_as_one_that_keeps_every_thread(
            steps in prop::collection::vec((threads(), 0..3000i64), 1..24),
        ) {
            let mut tracker = WorkingTracker::default();
            let mut reference = Reference::default();
            let mut now = now();
            for (threads, wait) in steps {
                now += wait;
                tracker.observe(&threads, now);
                reference.observe(&threads, now);
                for thread in &threads {
                    prop_assert_eq!(tracker.is_working(thread), reference.is_working(thread));
                    prop_assert_eq!(
                        tracker.returned(thread),
                        reference.returns.get(&thread.key()).copied()
                    );
                }
                prop_assert_eq!(
                    tracker.next_deadline(),
                    reference.states.values().filter_map(|s| s.1).min()
                );
                let input = Input {
                    working: Some(&tracker),
                    ..Input::default()
                };
                let view = build(&threads, &input, &None, &|_| all(), now);
                let at_work = threads.iter().filter(|t| reference.is_working(t)).count();
                prop_assert_eq!(&view.state["tally"]["working"], &json!(at_work));
            }
        }
    }
}

/// A row's age turning builds the rows again; an archived thread's does
/// not, for it has no row: a sidebar whose only fresh thread was archived
/// does not wake each minute for it.
#[test]
fn only_listed_threads_say_when_the_rows_turn() {
    let fresh = thread_from_row(
        "env-a",
        &with(row("fresh"), json!({"updatedAt": "2026-09-23T08:59:30Z"})),
    );
    let archived = thread_from_row(
        "env-a",
        &with(
            row("archived"),
            json!({"updatedAt": "2026-09-23T08:59:30Z", "archivedAt": AT}),
        ),
    );
    let old = thread_from_row(
        "env-a",
        &with(row("old"), json!({"updatedAt": "2026-08-01T09:00:00Z"})),
    );
    let in_a_minute = now() + 30_000;
    assert_eq!(next_turn(&[fresh, old.clone()], now()), Some(in_a_minute));
    let turn = next_turn(&[archived, old], now());
    assert!(
        turn.is_none_or(|at| at > now() + 60 * 60 * 1000),
        "an archived thread turns the rows at {turn:?}"
    );
}
