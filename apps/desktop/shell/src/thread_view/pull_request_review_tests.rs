//! PullRequestReview's core: what it reads of a pull request and what it
//! sends back (PullRequestSteps, features/pull-requests/review.feature).

use serde_json::json;

use super::{DIFF_PATH, Done, Effect, Json, Review, Then, detail_of};

const ENVIRONMENT: &str = "env-a";

fn reference() -> Json {
    json!({"projectId": "p1", "host": "github.com", "repository": "acme/app", "number": 7})
}

/// The calls and posts it made: (method or path, payload, then).
fn asked(review: &mut Review) -> Vec<(String, Json, Then)> {
    review
        .take_effects()
        .into_iter()
        .filter_map(|e| match e {
            Effect::Call {
                environment,
                method,
                payload,
                then,
            } => {
                assert_eq!(environment, ENVIRONMENT);
                Some((method.to_owned(), payload, then))
            }
            Effect::Post { path, body, then } => Some((format!("POST {path}"), body, then)),
            _ => None,
        })
        .collect()
}

fn then_of(asked: &[(String, Json, Then)], method: &str) -> Then {
    asked
        .iter()
        .find(|(m, ..)| m == method)
        .map(|(.., then)| then.clone())
        .unwrap_or_else(|| panic!("{method} was asked"))
}

fn detail() -> Json {
    json!({
        "title": "Speed up",
        "body": "Faster.",
        "url": "https://github.com/acme/app/pull/7",
        "author": {"login": "ada"},
        "state": "open",
        "isDraft": false,
        "headBranch": "fast",
        "baseBranch": "main",
        "labels": [{"name": "perf"}],
        "reviewers": [{"login": "bob"}],
        "mergeability": "mergeable",
        "behindBy": 2,
        "checks": [{"name": "ci", "status": "passing", "description": "", "url": "u"}],
        "capabilities": {"actions": ["merge", "comment"], "mergeMethods": ["squash", "merge", "rebase"]},
        "mergeCapabilities": {"squash": true, "merge": false, "rebase": true},
    })
}

/// The detail came in: the code's read, asked with that.
fn code_of(review: &mut Review, first: &[(String, Json, Then)]) -> Then {
    review.answer(then_of(first, "pullRequests.detail"), Ok(detail()));
    then_of(&asked(review), "POST /api/pull-requests/diff")
}

/// Shown and online: what it asked when it loaded.
fn loaded() -> (Review, Vec<(String, Json, Then)>) {
    let mut review = Review::new();
    review.set_online(true);
    review.set_active(true);
    review.set_pull_request(ENVIRONMENT, "p1", "github.com", "acme/app", 7);
    let asked = asked(&mut review);
    (review, asked)
}

fn ready() -> Review {
    let (mut review, asked) = loaded();
    review.answer(then_of(&asked, "pullRequests.detail"), Ok(detail()));
    review.take_effects();
    review.take_notes();
    review
}

#[test]
fn the_detail_shows_what_the_host_says() {
    let shown = detail_of(&detail());
    assert_eq!(shown["author"], "ada");
    assert_eq!(shown["stateLabel"], "Open");
    assert_eq!(shown["branches"], "fast › main");
    assert_eq!(shown["labels"], json!(["perf"]));
    assert_eq!(shown["reviewers"], json!(["bob"]));
    assert_eq!(shown["behindBy"], 2);
    assert_eq!(shown["canMerge"], true);
    assert_eq!(
        shown["mergeMethods"],
        json!(["squash", "rebase"]),
        "only what the repository allows"
    );

    let mut draft = detail();
    draft["isDraft"] = json!(true);
    draft["mergeCapabilities"] = json!({});
    let shown = detail_of(&draft);
    assert_eq!(
        (shown["state"].as_str(), shown["stateLabel"].as_str()),
        (Some("draft"), Some("Draft"))
    );
    assert_eq!(shown["canMerge"], false);
    assert_eq!(shown["mergeMethods"], json!(["squash", "merge", "rebase"]));

    let mut barred = detail();
    barred["viewerPermissions"] = json!({"actions": ["comment"]});
    assert_eq!(detail_of(&barred)["canMerge"], false);
    let mut merged = detail();
    merged["state"] = json!("merged");
    assert_eq!(detail_of(&merged)["stateLabel"], "Merged");
}

#[test]
fn a_shown_pull_request_reads_its_detail_activity_viewed_files_stack_and_code() {
    let (mut review, mut first) = loaded();
    assert_eq!(review.status(), "loading");
    assert_eq!(review.code_status(), "loading");
    // The code comes after the detail, which says what commit it is of.
    review.answer(then_of(&first, "pullRequests.detail"), Ok(detail()));
    first.extend(asked(&mut review));
    let methods: Vec<&str> = first.iter().map(|(m, ..)| m.as_str()).collect();
    assert_eq!(
        methods,
        [
            "pullRequests.detail",
            "pullRequests.stack",
            "pullRequests.activity",
            "pullRequests.filesViewed",
            "POST /api/pull-requests/diff",
        ]
    );
    assert!(first.iter().all(|(_, payload, _)| *payload == reference()));
    assert_eq!(review.key(), "github.com/acme/app#7");
}

#[test]
fn it_reads_nothing_until_shown_and_online() {
    let mut review = Review::new();
    review.set_pull_request(ENVIRONMENT, "p1", "github.com", "acme/app", 7);
    assert!(asked(&mut review).is_empty());
    review.set_active(true);
    assert!(asked(&mut review).is_empty(), "offline");
    review.set_online(true);
    assert_eq!(asked(&mut review).len(), 4);
    // Once.
    review.set_active(false);
    review.set_active(true);
    assert!(asked(&mut review).is_empty());
    review.reload();
    assert_eq!(asked(&mut review).len(), 4);
}

#[test]
fn back_online_a_failed_read_is_read_again() {
    let (mut review, asked_first) = loaded();
    review.answer(
        then_of(&asked_first, "pullRequests.detail"),
        Err("unreachable".into()),
    );
    assert_eq!(
        (review.status(), review.message()),
        ("error", "unreachable")
    );
    let code = asked(&mut review);
    assert_eq!(code.len(), 1, "the code is read all the same");
    then_of(&code, "POST /api/pull-requests/diff");
    review.set_online(false);
    review.set_online(true);
    assert_eq!(asked(&mut review).len(), 4);
}

/// Turning away ends the reads out, even offline where no new ones go.
#[test]
fn a_read_asked_before_turning_away_changes_nothing() {
    let (mut review, first) = loaded();
    let code = code_of(&mut review, &first);
    review.reload();
    let first = asked(&mut review);
    review.set_online(false);
    for number in [8, 7] {
        review.set_pull_request(ENVIRONMENT, "p1", "github.com", "acme/app", number);
    }
    assert!(asked(&mut review).is_empty(), "offline");
    review.answer(then_of(&first, "pullRequests.detail"), Ok(detail()));
    review.answer(code, Ok(json!({"patch": "diff --git a/old b/old\n"})));
    assert_eq!((review.status(), review.code_status()), ("idle", "idle"));
    assert_eq!(review.detail(), &json!({}));
    assert!(review.take_effects().is_empty(), "no code is put up");

    review.set_online(true);
    let again = asked(&mut review);
    assert_eq!(again.len(), 4);
    let mut newer = detail();
    newer["title"] = json!("Speed up more");
    review.answer(then_of(&again, "pullRequests.detail"), Ok(newer));
    assert_eq!(review.status(), "ready");
    assert_eq!(review.detail()["title"], "Speed up more");
}

/// A host's rate limit refuses a refresh: what was read stays, with why.
#[test]
fn a_refresh_that_fails_keeps_what_was_read() {
    let limited = "gitlab.com's API rate limit was reached; calls are paused until it resets at 10:00:45 UTC.";
    let (mut review, first) = loaded();
    let code = code_of(&mut review, &first);
    review.answer(code, Ok(json!({"patch": "diff --git a/x b/x\n"})));
    review.take_effects();

    review.reload();
    let again = asked(&mut review);
    assert_eq!((review.status(), review.code_status()), ("ready", "ready"));
    let detail_read = then_of(&again, "pullRequests.detail");
    review.answer(detail_read, Err(limited.into()));
    let code = then_of(&asked(&mut review), "POST /api/pull-requests/diff");
    review.answer(code, Err(limited.into()));
    assert_eq!((review.status(), review.message()), ("ready", limited));
    assert_eq!(
        (review.code_status(), review.code_message()),
        ("ready", limited)
    );
    assert_eq!(review.detail()["title"], "Speed up");
    assert!(review.take_effects().is_empty(), "the code stays");

    // Back online it is read again, and what comes takes the reason away.
    review.set_online(false);
    review.set_online(true);
    let last = asked(&mut review);
    let code = code_of(&mut review, &last);
    review.answer(code, Ok(json!({"patch": "diff --git a/y b/y\n"})));
    assert_eq!((review.message(), review.code_message()), ("", ""));
}

#[test]
fn the_code_is_read_a_slice_at_a_time() {
    let (mut review, first) = loaded();
    let code = code_of(&mut review, &first);
    review.answer(
        code,
        Ok(json!({"patch": "diff --git a/x b/x", "nextCursor": "c2"})),
    );
    let effects = review.take_effects();
    assert_eq!(effects[0], Effect::Patch("diff --git a/x b/x".into()));
    let Effect::Post { path, body, then } = &effects[1] else {
        panic!("{effects:?}");
    };
    assert_eq!(*path, DIFF_PATH);
    assert_eq!(body["cursor"], "c2");
    assert_eq!(body["number"], 7);
    assert_eq!(review.code_status(), "loading");
    review.answer(
        then.clone(),
        Ok(json!({"patch": "diff --git a/y b/y\n", "nextCursor": ""})),
    );
    assert_eq!(
        review.take_effects(),
        vec![Effect::Patch(
            "diff --git a/x b/x\ndiff --git a/y b/y\n".into()
        )]
    );
    assert_eq!(review.code_status(), "ready");
}

/// Ready with `diff --git a/x b/x` on screen, and a refresh asked.
fn refreshing_code() -> (Review, Then) {
    let (mut review, first) = loaded();
    let code = code_of(&mut review, &first);
    review.answer(code, Ok(json!({"patch": "diff --git a/x b/x\n"})));
    review.take_effects();
    review.reload();
    let again = asked(&mut review);
    let code = code_of(&mut review, &again);
    (review, code)
}

/// The next slice's read, the only thing a slice with more to come asks for
/// while code is on screen.
fn only_the_next_slice(review: &mut Review) -> Then {
    let effects = review.take_effects();
    let [Effect::Post { then, .. }] = effects.as_slice() else {
        panic!("{effects:?}");
    };
    then.clone()
}

#[test]
fn a_refresh_of_the_code_replaces_it_once_the_last_slice_is_in() {
    let (mut review, code) = refreshing_code();
    review.answer(code, Err("limited".into()));
    review.reload();
    let again = asked(&mut review);
    let code = code_of(&mut review, &again);
    review.answer(
        code,
        Ok(json!({"patch": "diff --git a/y b/y", "nextCursor": "c2"})),
    );
    let next = only_the_next_slice(&mut review);
    assert_eq!(
        (review.code_status(), review.code_message()),
        ("ready", "limited")
    );
    review.answer(next, Ok(json!({"patch": "diff --git a/z b/z\n"})));
    assert_eq!(
        review.take_effects(),
        vec![Effect::Patch(
            "diff --git a/y b/y\ndiff --git a/z b/z\n".into()
        )]
    );
    assert_eq!((review.code_status(), review.code_message()), ("ready", ""));
}

#[test]
fn a_refresh_that_fails_on_a_later_slice_keeps_the_code() {
    let (mut review, code) = refreshing_code();
    review.answer(
        code,
        Ok(json!({"patch": "diff --git a/y b/y", "nextCursor": "c2"})),
    );
    let next = only_the_next_slice(&mut review);
    review.answer(next, Err("limited".into()));
    assert_eq!(
        (review.code_status(), review.code_message()),
        ("ready", "limited")
    );
    assert!(review.take_effects().is_empty(), "the code stays");
}

#[test]
fn a_first_read_that_fails_on_a_later_slice_is_an_error() {
    let (mut review, first) = loaded();
    let code = code_of(&mut review, &first);
    review.answer(
        code,
        Ok(json!({"patch": "diff --git a/x b/x", "nextCursor": "c2"})),
    );
    let effects = review.take_effects();
    let Some(Effect::Post { then, .. }) = effects.last() else {
        panic!("{effects:?}");
    };
    review.answer(then.clone(), Err("limited".into()));
    assert_eq!(
        (review.code_status(), review.code_message()),
        ("error", "limited")
    );
}

#[test]
fn a_reply_for_the_pull_request_before_is_dropped() {
    let (mut review, first) = loaded();
    let code = code_of(&mut review, &first);
    review.set_pull_request(ENVIRONMENT, "p1", "github.com", "acme/app", 8);
    assert!(review.take_effects().contains(&Effect::Clear));
    review.answer(then_of(&first, "pullRequests.detail"), Ok(detail()));
    review.answer(code, Err("late".into()));
    assert_eq!(review.detail(), &json!({}));
    assert_eq!(review.code_status(), "loading");
}

#[test]
fn the_conversation_and_review_threads_come_from_the_activity() {
    let (mut review, first) = loaded();
    review.answer(
        then_of(&first, "pullRequests.activity"),
        Ok(json!({
            "comments": [{"id": "c1", "kind": "review", "author": {"login": "bob"}, "body": "LGTM", "reviewState": "approved"}],
            "reviewThreads": [{"id": "t1", "path": "x.rs", "line": 3, "isResolved": true, "comments": [{"author": {"login": "ada"}, "body": "?"}]}],
        })),
    );
    assert_eq!(
        review.conversation(),
        [
            json!({"id": "c1", "kind": "review", "author": "bob", "body": "LGTM", "createdAt": "", "reviewState": "approved", "path": ""})
        ]
    );
    assert_eq!(
        review.review_threads(),
        [
            json!({"id": "t1", "path": "x.rs", "line": 3, "resolved": true, "outdated": false, "comments": [{"author": "ada", "body": "?"}]})
        ]
    );
}

#[test]
fn a_file_marked_viewed_folds_at_once_and_unfolds_if_the_host_refuses() {
    let (mut review, first) = loaded();
    review.answer(
        then_of(&first, "pullRequests.filesViewed"),
        Ok(json!({"files": [{"path": "a.rs", "state": "viewed"}, {"path": "b.rs", "state": "unviewed"}]})),
    );
    assert_eq!(review.take_effects(), vec![Effect::FoldViewed]);
    let paths: Vec<String> = ["a.rs", "b.rs", "c.rs"].map(String::from).into();
    assert_eq!(review.viewed_of(&paths), ["a.rs"]);

    review.set_viewed("a.rs", true);
    assert!(review.take_effects().is_empty(), "already viewed");
    review.set_viewed("b.rs", true);
    let effects = review.take_effects();
    assert_eq!(
        effects[0],
        Effect::Expand {
            path: "b.rs".into(),
            expanded: false
        }
    );
    let Effect::Call {
        method: "pullRequests.setFilesViewed",
        payload,
        then,
        ..
    } = &effects[1]
    else {
        panic!("{effects:?}");
    };
    assert_eq!(payload["files"], json!([{"path": "b.rs", "viewed": true}]));
    assert!(review.is_viewed("b.rs"));
    review.answer(then.clone(), Err("forbidden".into()));
    assert!(!review.is_viewed("b.rs"));
    assert_eq!(
        review.take_effects(),
        vec![
            Effect::Expand {
                path: "b.rs".into(),
                expanded: true
            },
            Effect::Notify {
                kind: "error",
                title: "Could not mark the file viewed".into(),
                description: "forbidden".into(),
            },
            // The MC keeps the detail over a refused mark.
            Effect::Call {
                environment: ENVIRONMENT.into(),
                method: "pullRequests.invalidate",
                payload: json!({"reference": reference()}),
                then: Then::Forgotten {
                    place: review.place()
                },
            },
        ]
    );
}

/// The host has more news than one refusal: the pull request is read once
/// the MC forgot what it kept, for however many marks were refused.
#[test]
fn a_mark_refused_has_the_pull_request_read_again() {
    let mut review = ready();
    for path in ["a.rs", "b.rs"] {
        review.set_viewed(path, true);
    }
    let marks = asked(&mut review);
    review.answer(marks[0].2.clone(), Err("There are new commits".into()));
    let forget = asked(&mut review);
    assert_eq!(forget[0].0, "pullRequests.invalidate");
    review.answer(marks[1].2.clone(), Err("There are new commits".into()));
    assert!(asked_nothing(&mut review), "one at a time");
    review.answer(forget[0].2.clone(), Ok(Json::Null));
    let again = asked(&mut review);
    assert_eq!(again[0].0, "pullRequests.invalidate", "for the second");
    assert_eq!(again.len(), 1);
    review.answer(again[0].2.clone(), Err("unreachable".into()));
    then_of(&asked(&mut review), "pullRequests.detail");
}

/// A read asked before a press does not put the tick back.
#[test]
fn a_file_marked_while_the_marks_are_read_stays_marked() {
    let (mut review, first) = loaded();
    review.set_viewed("a.rs", true);
    let sent = asked(&mut review);
    let old = json!({"files": [{"path": "b.rs", "state": "viewed"}]});
    review.answer(then_of(&first, "pullRequests.filesViewed"), Ok(old.clone()));
    assert!(review.is_viewed("a.rs") && review.is_viewed("b.rs"));
    // Once the host has it, the next read has the last word.
    review.answer(sent[0].2.clone(), Ok(json!({})));
    review.reload();
    let again = asked(&mut review);
    review.answer(then_of(&again, "pullRequests.filesViewed"), Ok(old));
    assert!(!review.is_viewed("a.rs"));

    // Taken back at once, the first press's refusal leaves the second.
    review.set_viewed("a.rs", true);
    review.set_viewed("a.rs", false);
    let sent = asked(&mut review);
    review.answer(sent[0].2.clone(), Err("no".into()));
    assert!(!review.is_viewed("a.rs"));
}

fn stack() -> Json {
    json!({
        "number": 7,
        "base": "main",
        "layers": [
            {"number": 5, "title": "One", "state": "merged", "headSha": "a"},
            {"number": 6, "title": "Two", "state": "open", "headSha": "b"},
            {"number": 7, "title": "Three", "state": "open", "headSha": "c"},
            {"number": 8, "title": "Four", "state": "open", "headSha": "d"},
        ],
    })
}

fn stacked() -> Review {
    let (mut review, first) = loaded();
    review.answer(then_of(&first, "pullRequests.detail"), Ok(detail()));
    review.answer(then_of(&first, "pullRequests.stack"), Ok(stack()));
    review.take_effects();
    review
}

#[test]
fn a_stack_shows_where_this_layer_is_and_what_can_be_done() {
    let review = stacked();
    let shown = review.stack();
    assert_eq!(shown["position"], 3);
    assert_eq!(shown["size"], 4);
    assert_eq!(shown["mergeCount"], 2);
    assert_eq!(shown["canMerge"], true);
    assert_eq!(shown["canRebase"], true);
    assert_eq!(shown["layers"][2]["current"], true);
    assert_eq!(shown["notice"], "");
}

#[test]
fn a_stack_that_could_not_be_read_again_is_stale() {
    let mut review = stacked();
    review.retry_stack();
    let asked = asked(&mut review);
    review.answer(then_of(&asked, "pullRequests.stack"), Err("timeout".into()));
    let shown = review.stack();
    assert_eq!(shown["stale"], true);
    assert_eq!(shown["canMerge"], false);
    assert_eq!(
        shown["notice"],
        "Stack data may be stale. We couldn’t refresh it."
    );
}

#[test]
fn merging_a_stack_asks_first_then_sends_the_heads_seen() {
    let mut review = stacked();
    assert!(review.request_stack_merge(""));
    let confirmation = review.stack_confirmation().clone();
    assert_eq!(confirmation["title"], "Merge 2 pull requests?");
    assert_eq!(
        confirmation["description"],
        "Merge #7 and its unmerged layers below into main using squash. GitHub checks their rules before merging or queueing them and rebases the remaining stack after merging."
    );
    review.cancel_stack();
    assert_eq!(review.stack_confirmation(), &json!({}));
    assert!(review.request_stack_merge("rebase"));
    review.confirm_stack();
    assert!(review.busy());
    let asked = asked(&mut review);
    let [(method, payload, then)] = asked.as_slice() else {
        panic!("{asked:?}");
    };
    assert_eq!(method, "pullRequests.runAction");
    assert_eq!(
        *payload,
        json!({
            "projectId": "p1", "host": "github.com", "repository": "acme/app", "number": 7,
            "stackNumber": 7,
            "expectedStackHeads": [{"number": 6, "headSha": "b"}, {"number": 7, "headSha": "c"}],
            "action": "merge",
            "mergeMethod": "rebase",
        })
    );
    review.answer(then.clone(), Ok(json!({})));
    assert!(!review.busy());
    let effects = review.take_effects();
    assert_eq!(
        effects[0],
        Effect::Notify {
            kind: "success",
            title: "Stack merge request completed".into(),
            description: "GitHub merged the stack or added it to its merge queue.".into(),
        }
    );
    assert!(
        effects.iter().any(|e| matches!(
            e,
            Effect::Call {
                method: "pullRequests.detail",
                ..
            }
        )),
        "read again"
    );
}

#[test]
fn rebasing_a_stack_updates_its_top_onto_the_base() {
    let mut review = stacked();
    assert!(review.request_stack_rebase());
    assert_eq!(
        review.stack_confirmation()["title"],
        "Rebase 3 pull requests?"
    );
    review.confirm_stack();
    let asked = asked(&mut review);
    let payload = &asked[0].1;
    assert_eq!(payload["number"], 8);
    assert_eq!(payload["action"], "update-branch");
    assert_eq!(payload["updateMethod"], "rebase");
    assert_eq!(payload["expectedStackHeads"].as_array().unwrap().len(), 3);
}

#[test]
fn a_merge_takes_an_allowed_method_and_says_so() {
    let mut review = ready();
    assert!(!review.merge("merge"));
    assert_eq!(
        review.problem(),
        "This repository does not allow that merge method."
    );
    assert!(review.merge(""));
    assert_eq!(review.problem(), "");
    let asked = asked(&mut review);
    assert_eq!(asked[0].1["mergeMethod"], "squash");
    review.answer(asked[0].2.clone(), Ok(json!({})));
    assert_eq!(
        review.take_effects()[0],
        Effect::Notify {
            kind: "success",
            title: "Merged".into(),
            description: "#7".into()
        }
    );
}

#[test]
fn a_change_refused_is_the_problem_and_a_toast() {
    let mut review = ready();
    assert!(review.comment("Nice"));
    let asked = asked(&mut review);
    assert_eq!(asked[0].0, "pullRequests.comment");
    assert_eq!(asked[0].1["body"], "Nice");
    let Then::Change { done, .. } = &asked[0].2 else {
        panic!("a change");
    };
    assert_eq!(*done, Done::Nothing);
    review.answer(asked[0].2.clone(), Err("locked".into()));
    assert_eq!(review.problem(), "locked");
    let effects = review.take_effects();
    assert_eq!(
        effects[0],
        Effect::Notify {
            kind: "error",
            title: "Could not comment".into(),
            description: "locked".into()
        }
    );
    assert!(matches!(
        effects[1],
        Effect::Call {
            method: "pullRequests.detail",
            ..
        }
    ));
}

/// What was written is given up only once the host has it, and pressing
/// again while it is on its way sends nothing.
#[test]
fn a_review_keeps_its_words_and_verdict_until_the_host_has_them() {
    let mut review = ready();
    assert!(review.submit_review("request-changes", "Name it"));
    let sent = asked(&mut review);
    assert_eq!(review.verdict(), "request-changes");
    assert!(!review.submit_review("request-changes", "Name it"));
    assert!(!review.comment("Name it"));
    assert!(!review.merge(""));
    assert!(asked_nothing(&mut review), "one is on its way");

    let posted = Effect::Posted {
        key: review.key(),
        body: "Name it".into(),
    };
    review.answer(sent[0].2.clone(), Err("There are new commits".into()));
    assert!(!review.take_effects().contains(&posted));
    assert_eq!(review.problem(), "There are new commits");
    assert_eq!(review.verdict(), "request-changes");

    assert!(review.submit_review("request-changes", "Name it"));
    let sent = asked(&mut review);
    review.answer(sent[0].2.clone(), Ok(json!({})));
    assert!(review.take_effects().contains(&posted));
    assert_eq!((review.problem(), review.verdict()), ("", ""));
}

/// A refusal is told though the pull request was read again, or another was
/// turned to, while the change was on its way.
#[test]
fn a_refusal_is_told_whatever_was_read_since() {
    let mut review = ready();
    assert!(review.merge(""));
    let sent = asked(&mut review);
    review.reload();
    asked(&mut review);
    review.answer(sent[0].2.clone(), Err("There are new commits".into()));
    assert!(!review.busy());
    assert_eq!(review.problem(), "There are new commits");
    asked(&mut review);

    assert!(review.comment("Nice"));
    let sent = asked(&mut review);
    review.set_pull_request(ENVIRONMENT, "p1", "github.com", "acme/app", 8);
    asked(&mut review);
    assert!(!review.busy(), "that one is of another pull request");
    review.answer(sent[0].2.clone(), Err("locked".into()));
    assert_eq!(review.problem(), "");
    assert_eq!(
        review.take_effects(),
        vec![Effect::Notify {
            kind: "error",
            title: "Could not comment".into(),
            description: "locked".into()
        }]
    );
}

#[test]
fn a_review_takes_only_the_verdicts_offered() {
    let mut barred = detail();
    assert_eq!(
        detail_of(&barred)["verdicts"],
        json!(["comment", "approve", "request-changes"]),
        "one that says nothing takes them all"
    );
    barred["capabilities"]["review"] = json!({"verdicts": ["approve", "comment"]});
    assert_eq!(
        detail_of(&barred)["verdicts"],
        json!(["comment", "approve"])
    );
    let (mut review, first) = loaded();
    review.answer(then_of(&first, "pullRequests.detail"), Ok(barred.clone()));
    asked(&mut review);
    assert!(!review.submit_review("request-changes", "Name it"));
    assert_eq!(
        review.problem(),
        "This pull request does not take that kind of review from you."
    );
    assert!(review.submit_review("comment", "Name it"));

    barred["viewerPermissions"] = json!({"verdicts": []});
    assert_eq!(detail_of(&barred)["verdicts"], json!([]));
}

/// Azure's code starts over when a commit lands between two slices.
#[test]
fn code_that_starts_over_leaves_the_slices_before_it() {
    let (mut review, code) = refreshing_code();
    review.answer(
        code,
        Ok(json!({"patch": "diff --git a/old b/old\n", "nextCursor": "c2"})),
    );
    let next = only_the_next_slice(&mut review);
    review.answer(
        next,
        Ok(json!({"patch": "diff --git a/new b/new\n", "restarted": true})),
    );
    assert_eq!(
        review.take_effects(),
        vec![Effect::Patch("diff --git a/new b/new\n".into())]
    );
}

#[test]
fn what_cannot_be_sent_says_why() {
    let mut review = ready();
    assert!(!review.comment("  "));
    assert_eq!(review.problem(), "A comment cannot be empty.");
    assert!(!review.submit_review("comment", ""));
    assert_eq!(
        review.problem(),
        "A review needs a summary or at least one comment."
    );
    assert!(!review.submit_review("shrug", "x"));
    assert!(review.submit_review("approve", ""));
    let asked = asked(&mut review);
    assert_eq!(asked[0].1["verdict"], "approve");
    assert_eq!(asked[0].1["comments"], json!([]));
    review.answer(asked[0].2.clone(), Ok(json!({})));
    assert_eq!(
        review.take_effects()[0],
        Effect::Notify {
            kind: "success",
            title: "Approved".into(),
            description: "#7".into()
        }
    );

    review.set_online(false);
    review.set_thread_resolved("t1", true);
    assert_eq!(review.problem(), "The environment is offline.");
    assert!(asked_nothing(&mut review));
}

fn asked_nothing(review: &mut Review) -> bool {
    asked(review).is_empty()
}

#[test]
fn copy_and_open_take_the_number_and_the_page() {
    let mut review = ready();
    review.copy_number();
    review.open_on_host();
    assert_eq!(
        review.take_effects(),
        vec![
            Effect::CopyNumber("#7".into()),
            Effect::Open("https://github.com/acme/app/pull/7".into()),
        ]
    );
    review.clear();
    review.copy_number();
    assert_eq!(review.take_effects(), vec![Effect::Clear]);
}

#[test]
fn a_merge_request_is_copied_and_told_as_gitlab_writes_it() {
    let mut review = Review::new();
    review.set_online(true);
    review.set_active(true);
    review.set_pull_request(ENVIRONMENT, "p1", "git.acme.dev", "acme/app", 7);
    let asked = asked(&mut review);
    // Before it is read, the link's page says how to write it.
    review.set_page("https://git.acme.dev/acme/app/-/merge_requests/7");
    review.take_effects();
    review.copy_number();
    assert_eq!(review.take_effects(), vec![Effect::CopyNumber("!7".into())]);
    // Once read, its own page does.
    review.set_page("");
    let mut read = detail();
    read["url"] = json!("https://git.acme.dev/acme/app/-/merge_requests/7");
    review.answer(then_of(&asked, "pullRequests.detail"), Ok(read));
    review.take_effects();
    review.copy_number();
    assert_eq!(review.take_effects(), vec![Effect::CopyNumber("!7".into())]);
    assert!(review.submit_review("approve", ""));
    let sent = self::asked(&mut review);
    review.answer(then_of(&sent, "pullRequests.submitReview"), Ok(json!({})));
    assert!(review.take_effects().contains(&Effect::Notify {
        kind: "success",
        title: "Approved".into(),
        description: "!7".into()
    }));
}

const FIRST: &str = "1111111111111111111111111111111111111111";
const SECOND: &str = "2222222222222222222222222222222222222222";

/// The detail as the host has it at `head`.
fn detail_at(head: &str) -> Json {
    let mut detail = detail();
    detail["headSha"] = json!(head);
    detail
}

/// Answers `out`, and every read that follows, with the pull request at `head`.
fn read_at(review: &mut Review, mut out: Vec<(String, Json, Then)>, head: &str) {
    while !out.is_empty() {
        for (method, _, then) in std::mem::take(&mut out) {
            let answer = match method.as_str() {
                "pullRequests.detail" => detail_at(head),
                "POST /api/pull-requests/diff" => json!({"patch": format!("code at {head}\n")}),
                _ => json!({}),
            };
            review.answer(then, Ok(answer));
            out.extend(asked(review));
        }
    }
}

/// Read at `FIRST`, then read again after a push to `SECOND`: the detail is
/// in, the code is still the one of `FIRST`. What is out.
fn read_again_after_a_push() -> (Review, Vec<(String, Json, Then)>) {
    let (mut review, first) = loaded();
    read_at(&mut review, first, FIRST);
    review.reload();
    let mut out = asked(&mut review);
    let detail = then_of(&out, "pullRequests.detail");
    out.retain(|(method, ..)| method != "pullRequests.detail");
    review.answer(detail, Ok(detail_at(SECOND)));
    out.extend(asked(&mut review));
    (review, out)
}

#[test]
fn a_merge_names_the_commit_the_user_was_shown() {
    let (mut review, first) = loaded();
    read_at(&mut review, first, FIRST);
    // A read on its way changes nothing of what the user sees.
    review.reload();
    asked(&mut review);
    assert!(review.merge(""));
    let sent = asked(&mut review);
    assert_eq!(sent[0].0, "pullRequests.runAction");
    assert_eq!(sent[0].1["expectedHeadSha"], FIRST);

    // The code on screen is what was read, whatever the newer detail says.
    let (mut review, _) = read_again_after_a_push();
    assert!(review.merge(""));
    assert_eq!(asked(&mut review)[0].1["expectedHeadSha"], FIRST);
    let (mut review, out) = read_again_after_a_push();
    read_at(&mut review, out, SECOND);
    assert!(review.merge(""));
    assert_eq!(asked(&mut review)[0].1["expectedHeadSha"], SECOND);
}

#[test]
fn a_file_is_marked_viewed_at_the_commit_of_the_diff_on_screen() {
    let (mut review, out) = read_again_after_a_push();
    review.set_viewed("a.rs", true);
    let sent = asked(&mut review);
    assert_eq!(sent[0].0, "pullRequests.setFilesViewed");
    assert_eq!(sent[0].1["expectedHeadSha"], FIRST);
    read_at(&mut review, out, SECOND);
    review.set_viewed("b.rs", true);
    assert_eq!(asked(&mut review)[0].1["expectedHeadSha"], SECOND);
}

#[test]
fn a_review_names_the_commit_the_user_read() {
    let (mut review, _) = read_again_after_a_push();
    assert!(review.submit_review("approve", ""));
    let sent = asked(&mut review);
    assert_eq!(sent[0].0, "pullRequests.submitReview");
    assert_eq!(sent[0].1["commitId"], FIRST);
}

/// A host whose detail has no commit goes by its own head.
#[test]
fn no_commit_is_named_where_the_host_gives_none() {
    let mut review = ready();
    review.set_viewed("a.rs", true);
    assert!(review.merge(""));
    let sent = asked(&mut review);
    assert_eq!(sent.len(), 2);
    for (method, payload, _) in &sent {
        assert_eq!(payload.get("expectedHeadSha"), None, "{method}");
    }
    let mut review = ready();
    assert!(review.submit_review("approve", ""));
    assert_eq!(asked(&mut review)[0].1.get("commitId"), None);
}
