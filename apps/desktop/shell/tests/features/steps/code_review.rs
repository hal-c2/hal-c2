//! The code-review plugin's own UI (features/source-control/agent-code-review.feature):
//! its real package from plugins/code-review, drawn by the desktop against a fake
//! of its MC part that publishes `reviews` and `threads` as the MC part does and
//! answers the calls the UI makes: desktop-qt's CodeReviewSteps.cpp.

use std::rc::Rc;

use hal_c2_shell::json;
use ljos::prelude::{ObjectId, Value};
use serde_json::{Map, Value as Json, json};

use super::mc_plugin::{
    FakePluginPart, add_plugin_thread, entry_of, fake_plugin_part, is_mc_plugin, manifest,
    open_plugin_thread, package, publish_topic, run_fake_plugin, shown_named, switch_to_tab,
};
use super::plugin::{click_item, draws_text, find_named, shell};
use crate::fake_mc::{FakeMc, Rpc};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const ID: &str = "code-review";
const REPOSITORY: &str = "acme/api";

fn package_dir() -> String {
    package("code-review")
}

/// The MC part's state: what it watches and its reviews, by key.
struct FakeCodeReview {
    settings: Json,
    watching: Json,
    activation: String,
    order: Vec<String>,
    reviews: std::collections::HashMap<String, Json>,
    /// Until when reviews are paused, as ISO 8601, or empty.
    paused_until: String,
}

impl Default for FakeCodeReview {
    fn default() -> Self {
        Self {
            settings: Json::Null,
            watching: json!([]),
            activation: "selective".into(),
            order: Vec::new(),
            reviews: Default::default(),
            paused_until: String::new(),
        }
    }
}

fn state(mc: &mut FakeMc) -> &mut FakeCodeReview {
    mc.part::<FakeCodeReview>()
}

fn key(number: i64) -> String {
    format!("{REPOSITORY}#{number}")
}

/// What the `reviews` list leaves out of each review, as the MC part does: the
/// page reads them by the `review` call for the review it opens.
const DETAILS: [&str; 4] = ["summary", "comments", "general", "validation"];

/// What the MC part publishes: `reviews` for the page, each without its findings,
/// and `threads`, each review thread's review, for the header and the row mark.
fn publish(mc: &mut FakeMc) -> Outcome {
    let fake = state(mc);
    let mut reviews = Vec::new();
    let mut threads = Map::new();
    for each in &fake.order {
        let review = fake.reviews[each].clone();
        let thread = text(&review["threadId"]);
        if !thread.is_empty() {
            let mut fields = Map::new();
            for field in [
                "key",
                "repository",
                "number",
                "title",
                "url",
                "headBranch",
                "baseBranch",
                "status",
                "verdict",
                "error",
                "publishError",
                "version",
            ] {
                if let Some(value) = review.get(field) {
                    fields.insert(field.into(), value.clone());
                }
            }
            threads.insert(thread, Json::Object(fields));
        }
        let mut listed = review;
        if let Some(fields) = listed.as_object_mut() {
            for field in DETAILS {
                fields.remove(field);
            }
        }
        reviews.push(listed);
    }
    let paused = !fake.paused_until.is_empty();
    let reviews = json!({"reviews": reviews,
                         "problem": if paused {
                             json!("Reviews are paused: the agent hit its usage limit.")
                         } else {
                             Json::Null
                         },
                         "pausedUntil": if paused {
                             json!(fake.paused_until)
                         } else {
                             Json::Null
                         },
                         "unwatched": [],
                         "watching": fake.watching, "activation": fake.activation,
                         "checkedAt": "2026-10-07T09:00:00Z"});
    let part = fake_plugin_part(mc, ID)?;
    part.topics.insert("reviews".into(), reviews);
    part.topics.insert("threads".into(), Json::Object(threads));
    publish_topic(mc, ID, "reviews")?;
    publish_topic(mc, ID, "threads")
}

fn add<'a>(mc: &'a mut FakeMc, number: i64, status: &str, title: &str) -> &'a mut Json {
    let fake = state(mc);
    let at = key(number);
    if !fake.order.contains(&at) {
        fake.order.push(at.clone());
    }
    let mut review = json!({"key": at, "repository": REPOSITORY, "number": number,
        "title": title, "author": "octocat",
        "url": format!("https://github.com/{REPOSITORY}/pull/{number}"),
        "headBranch": format!("feature/{number}"), "baseBranch": "main",
        "headSha": format!("abc{number}"), "status": status, "comments": []});
    if status == "failed" {
        review["error"] = json!("The agent gave no findings.");
    }
    fake.reviews.insert(at.clone(), review);
    fake.reviews.get_mut(&at).unwrap_or_else(|| unreachable!())
}

fn comment(id: &str, line: i64, body: &str) -> Json {
    json!({"id": id, "path": "src/limits.ts", "line": line, "side": "new", "body": body,
           "dismissed": false})
}

/// A finished review with a verdict, a summary and two comments.
fn finish(review: &mut Json, status: &str, verdict: &str) {
    review["status"] = json!(status);
    review["verdict"] = json!(verdict);
    review["summary"] = json!("The limits are not checked per user.");
    review["version"] = json!("v1");
    review["comments"] = json!([
        comment("c1", 12, "This counts every user together."),
        comment("c2", 30, "The window never resets.")
    ]);
}

/// A review with a thread of its own, in the thread list unless the reviews
/// are only shown on the page.
fn give_thread(world: &mut World, key_of: &str, listed: bool) -> Outcome {
    let review = &mut state(&mut world.mc).reviews;
    let Some(review) = review.get_mut(key_of) else {
        fail!("no review {key_of}")
    };
    let number = review["number"].as_i64().unwrap_or(0);
    let thread = format!("t-review-{number}");
    review["threadId"] = json!(thread);
    let title = format!("Review {}", text(&review["key"]));
    add_plugin_thread(
        world,
        &thread,
        &title,
        json!({"id": ID, "kind": "review", "listed": listed}),
    )
}

/// The calls the UI makes, answered as the MC part answers them.
fn answer(mc: &mut FakeMc, rpc: &Rpc) -> Outcome {
    let method = text(&rpc.payload["method"]);
    let input = rpc.payload["input"].clone();
    let at = text(&input["key"]);
    if method == "settings" {
        let settings = state(mc).settings.clone();
        mc.reply(
            rpc,
            json!({"settings": settings,
                   "providers": [{"instanceId": "claudeAgent", "name": "Claude", "models": []}],
                   "repositories": [REPOSITORY]}),
        );
        return Ok(());
    }
    if method == "resume" {
        state(mc).paused_until.clear();
        mc.reply(rpc, Json::Null);
        return publish(mc);
    }
    if method == "start" {
        let number = input["number"].as_i64().unwrap_or(0);
        add(mc, number, "running", "Add rate limits")["repository"] = input["repository"].clone();
        mc.reply(rpc, Json::Null);
        return publish(mc);
    }
    // A queued review asked for starts now, past a pause.
    let now = method == "retry"
        && state(mc)
            .reviews
            .get(&at)
            .is_some_and(|r| r["status"] == json!("queued"));
    if now {
        state(mc).paused_until.clear();
    }
    if method == "discard" {
        return discard(mc, rpc, &at, &input);
    }
    let Some(review) = state(mc).reviews.get_mut(&at) else {
        mc.refuse(rpc, &format!("no review {at}"));
        return Ok(());
    };
    if method == "review" {
        let review = review.clone();
        mc.reply(rpc, review);
        return Ok(());
    }
    if method == "preview" {
        // What publishing would post: here the summary as the body, and the
        // comments kept.
        let comments: Vec<Json> = review["comments"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|each| each["dismissed"] != json!(true))
            .map(|each| json!({"path": each["path"], "line": each["line"], "body": each["body"]}))
            .collect();
        let answer = json!({"version": review["version"], "verdict": review["verdict"],
                            "body": review["summary"], "comments": comments});
        mc.reply(rpc, answer);
        return Ok(());
    }
    if method == "dismiss" {
        let mut comments = review["comments"].as_array().cloned().unwrap_or_default();
        for each in &mut comments {
            if each["id"] == input["commentId"] {
                each["dismissed"] = input["dismissed"].clone();
            }
        }
        review["comments"] = json!(comments);
        // The findings changed, and their version with them, as the MC part's does.
        review["version"] = json!(next_version(&review["version"]));
    } else if method == "retry" {
        review["status"] = json!(if now { "running" } else { "queued" });
        review["elsewhere"] = Json::Null;
    } else if method == "approve" {
        review["approved"] =
            json!({"headSha": input["headSha"], "baseBranch": input["baseBranch"]});
        review["status"] = json!("queued");
    } else if method == "unapprove" {
        review["approved"] = Json::Null;
        if review["status"] == json!("queued") {
            review["status"] = json!("ready");
        }
    } else if method == "publish" {
        // What is posted is the review the user saw.
        if input["version"] != review["version"] || input["verdict"] != review["verdict"] {
            mc.refuse(
                rpc,
                &format!("The review of {at} changed since you looked at it."),
            );
            return Ok(());
        }
        review["status"] = json!("published");
        review["publishedAt"] = json!("2026-10-07T09:30:00Z");
    } else {
        mc.refuse(rpc, "no such call");
        return Ok(());
    }
    mc.reply(rpc, Json::Null);
    publish(mc)
}

/// A discard names the run the page showed, as the MC part's does: one run
/// again since is refused, and nothing is discarded.
fn discard(mc: &mut FakeMc, rpc: &Rpc, at: &str, input: &Json) -> Outcome {
    let Some(review) = state(mc).reviews.get(at) else {
        mc.refuse(rpc, &format!("no review {at}"));
        return Ok(());
    };
    if input.get("threadId") != Some(&review["threadId"]) {
        mc.refuse(
            rpc,
            &format!(
                "The review of {at} was run again since you were asked; nothing was discarded."
            ),
        );
        return Ok(());
    }
    let fake = state(mc);
    fake.reviews.remove(at);
    fake.order.retain(|each| each != at);
    mc.reply(rpc, Json::Null);
    publish(mc)
}

/// The version after `version`: `v1` → `v2`.
fn next_version(version: &Json) -> String {
    let at = text(version)
        .trim_start_matches('v')
        .parse::<i64>()
        .unwrap_or(0);
    format!("v{}", at + 1)
}

/// The calls of `method` the UI made, with their input.
fn asked(mc: &FakeMc, method: &str) -> Vec<Json> {
    mc.calls
        .iter()
        .filter(|rpc| rpc.method == "plugins.call" && text(&rpc.payload["method"]) == method)
        .map(|rpc| rpc.payload["input"].clone())
        .collect()
}

fn saved_settings(mc: &FakeMc) -> Vec<Json> {
    mc.calls
        .iter()
        .filter(|rpc| rpc.method == "plugins.saveSettings")
        .map(|rpc| rpc.payload["settings"].clone())
        .collect()
}

/// The review's row on the page.
fn row(world: &mut World, number: i64) -> Outcome<ObjectId> {
    shown_named(world, &format!("codeReview:{}", key(number)))
}

fn text_of(world: &mut World, object_name: &str) -> Outcome<String> {
    let brick = shell(world)?;
    let found = shown_named(world, object_name)?;
    Ok(brick.text_of(world, found, "text"))
}

fn text_now(world: &World, object_name: &str, brick: crate::brick::Brick) -> String {
    super::mc_plugin::named(world, brick, object_name)
        .map(|found| brick.text_of(world, found, "text"))
        .unwrap_or_default()
}

fn wait_text(world: &mut World, object_name: &str, wanted: &str) -> Outcome {
    let brick = shell(world)?;
    shown_named(world, object_name)?;
    world.wait_for_with(
        |w| text_now(w, object_name, brick) == wanted,
        |w| {
            format!(
                "{object_name} to say {wanted}, not {}",
                text_now(w, object_name, brick)
            )
        },
    )
}

fn click(world: &mut World, target: ObjectId) -> Outcome {
    let brick = shell(world)?;
    world.wait_for_with(
        |w| brick.flag(w, target, "enabled"),
        |_| "the control to be enabled".to_owned(),
    )?;
    click_item(world, target)
}

fn parent_of(world: &World, target: ObjectId) -> Outcome<ObjectId> {
    match world.engine().read_by_name(target, "parent") {
        Value::Object(parent) => Ok(parent),
        _ => fail!("the item has no parent"),
    }
}

fn part_of(world: &mut World, root: ObjectId, name: &str) -> Outcome<ObjectId> {
    match find_named(world, root, name)? {
        Some(found) => Ok(found),
        None => fail!("{name} is not under it"),
    }
}

fn dismiss_button(world: &mut World) -> Outcome<ObjectId> {
    let comment = shown_named(world, "codeReviewComment:c1")?;
    part_of(world, comment, "codeReviewDismiss")
}

fn last_review(mc: &mut FakeMc) -> Outcome<String> {
    match state(mc).order.last() {
        Some(at) => Ok(at.clone()),
        None => fail!("no review"),
    }
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("an MC running the plugin {Q} with GitHub as its host"),
        |world, c, _| {
            expect!(c[0] == ID, "only {ID} is faked");
            let read = manifest(&package_dir())?;
            let mut settings = Map::new();
            for each in read["settings"].as_array().into_iter().flatten() {
                settings.insert(text(&each["key"]), each["default"].clone());
            }
            settings.insert("host".into(), json!("github"));
            let settings = Json::Object(settings);
            state(&mut world.mc).settings = settings.clone();
            let part = FakePluginPart {
                package: package_dir(),
                call: Some(Rc::new(answer)),
                ..FakePluginPart::default()
            };
            run_fake_plugin(world, entry_of(ID, &read, &settings), part)?;
            publish(&mut world.mc)
        },
    );
    // The MC part finds the repository's project itself; the client sees only
    // what it watches.
    steps.step(
        &format!("the project {Q} whose remote is {Q} on GitHub"),
        |_, _, _| Ok(()),
    );

    steps.step(
        "reviews of #(\\d+) running, #(\\d+) waiting to be published and #(\\d+) failed",
        |world, c, _| {
            let n = |i: usize| c[i].parse::<i64>().unwrap_or(0);
            add(&mut world.mc, n(0), "running", "Add rate limits");
            finish(
                add(&mut world.mc, n(1), "waiting", "Cache the session"),
                "waiting",
                "comment",
            );
            add(&mut world.mc, n(2), "failed", "Bump the parser");
            publish(&mut world.mc)
        },
    );
    steps.step(
        "#(\\d+), #(\\d+) and #(\\d+) are listed with their states",
        |world, c, _| {
            let brick = shell(world)?;
            let states = ["Reviewing", "Waiting to publish", "Failed"];
            let mut above = -1.0;
            for (i, wanted) in states.iter().enumerate() {
                let number = c[i].parse::<i64>().unwrap_or(0);
                let listed = row(world, number)?;
                // Each state's first review names it, above the review.
                let parent = parent_of(world, listed)?;
                expect!(
                    draws_text(world, parent, wanted)?,
                    "#{} is not under {wanted}",
                    c[i]
                );
                let y = brick.at(world, listed, 0.0, 0.0)?.1;
                expect!(y > above, "#{} is listed out of order", c[i]);
                above = y;
            }
            Ok(())
        },
    );

    steps.step(
        "the review of #(\\d+) is waiting with two comments",
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            finish(
                add(&mut world.mc, number, "waiting", "Add rate limits"),
                "waiting",
                "request-changes",
            );
            publish(&mut world.mc)
        },
    );
    steps.step(
        "the review of #(\\d+) is waiting with two comments from its run",
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let review = add(&mut world.mc, number, "waiting", "Add rate limits");
            finish(review, "waiting", "request-changes");
            review["threadId"] = json!(format!("t-review-{number}"));
            publish(&mut world.mc)
        },
    );
    steps.step(
        &format!(
            "the review of #(\\d+) is waiting with a medium finding on line (\\d+) of {Q} kept for the summary"
        ),
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let line = c[1].parse::<i64>().unwrap_or(0);
            let review = add(&mut world.mc, number, "waiting", "Add rate limits");
            finish(review, "waiting", "comment");
            review["general"] = json!([{"path": c[2], "line": line, "severity": "medium"}]);
            publish(&mut world.mc)
        },
    );
    steps.step(
        &format!("the finding is shown as {Q} with its severity"),
        |world, c, _| {
            wait_text(
                world,
                "codeReviewGeneralPlace",
                &format!("{} · 🟡 Medium", c[0]),
            )
        },
    );
    steps.step(
        "the user discards the review from the page",
        |world, _, _| {
            let discard = shown_named(world, "codeReviewDiscard")?;
            click(world, discard)
        },
    );
    steps.step(
        "the MC is asked to discard the run of #(\\d+) the page showed, and #(\\d+) is no longer listed",
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            world.wait_for_with(
                |w| !asked(&w.mc, "discard").is_empty(),
                |_| "the MC to be asked to discard".to_owned(),
            )?;
            let wanted = json!([{"key": key(number), "threadId": format!("t-review-{number}")}]);
            let discards = json!(asked(&world.mc, "discard"));
            expect!(discards == wanted, "the MC was asked {}", show(&discards));
            let brick = shell(world)?;
            let listed = format!("codeReview:{}", key(c[1].parse::<i64>().unwrap_or(0)));
            world.wait_for_with(
                |w| shown_named_now(w, brick, &listed).is_none(),
                |_| format!("{listed} to be gone from the page"),
            )
        },
    );
    steps.step(
        &format!("the user opens the review of #(\\d+) on the {Q} page"),
        |world, c, _| {
            switch_to_tab(world, &c[1])?;
            let number = c[0].parse::<i64>().unwrap_or(0);
            let listed = row(world, number)?;
            click(world, listed)?;
            wait_text(
                world,
                "codeReviewTitle",
                &format!("#{}  Add rate limits", c[0]),
            )
        },
    );
    steps.step(
        "its verdict, summary and comments are shown",
        |world, _, _| {
            wait_text(world, "codeReviewVerdict", "Request changes")?;
            let summary = text_of(world, "codeReviewSummary")?;
            expect!(
                summary.contains("not checked per user"),
                "the summary says {summary}"
            );
            for (id, place) in [("c1", "src/limits.ts:12"), ("c2", "src/limits.ts:30")] {
                let shown = shown_named(world, &format!("codeReviewComment:{id}"))?;
                expect!(
                    draws_text(world, shown, place)?,
                    "comment {id} is not on {place}"
                );
            }
            Ok(())
        },
    );
    steps.step(
        "the user can dismiss comments, and publish it once shown how it is posted",
        |world, _, _| {
            let brick = shell(world)?;
            // A changed review draws its comments again.
            let first = dismiss_button(world)?;
            click(world, first)?;
            world.wait_for_with(
                |w| {
                    shown_named_now(w, brick, "codeReviewComment:c1").is_some_and(|c| {
                        matches!(brick.find_under(w, c, "codeReviewDismiss"),
                        Ok(Some(b)) if brick.text_of(w, b, "text") == "Keep")
                    })
                },
                |_| "the comment to be dismissed".to_owned(),
            )?;
            let dismissed = asked(&world.mc, "dismiss")
                .first()
                .cloned()
                .unwrap_or(Json::Null);
            expect!(
                dismissed == json!({"key": key(13), "commentId": "c1", "dismissed": true}),
                "the MC was asked {}",
                show(&dismissed)
            );
            // Publishing first shows how the post goes, and posts only what
            // the user confirms.
            let publish_button = shown_named(world, "codeReviewPublish")?;
            click(world, publish_button)?;
            let at = last_review(&mut world.mc)?;
            let verdict = text(&state(&mut world.mc).reviews[&at]["verdict"]);
            world.wait_for_with(
                |w| text_now(w, "codeReviewPublishVerdict", brick).starts_with("Posted as: "),
                |w| text_now(w, "codeReviewPublishVerdict", brick),
            )?;
            expect!(
                asked(&world.mc, "publish").is_empty(),
                "the review was published before the user confirmed"
            );
            let confirm = shown_named(world, "codeReviewPublishConfirm")?;
            click(world, confirm)?;
            world.wait_for_with(
                |w| text_now(w, "codeReviewStatus", brick).starts_with("Published"),
                |w| text_now(w, "codeReviewStatus", brick),
            )?;
            expect!(
                asked(&world.mc, "publish")
                    == [json!({"key": key(13), "version": "v2", "verdict": verdict})],
                "the review was not published once, as shown"
            );
            Ok(())
        },
    );

    steps.step(
        "the review of #(\\d+) is waiting with a check its machine blocked",
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let review = add(&mut world.mc, number, "waiting", "Add rate limits");
            finish(review, "waiting", "comment");
            review["headline"] = json!("2 findings.");
            review["validation"] = json!({
                "ran": [{"command": "mix test", "result": "412 passed"}],
                "notRun": [],
                "blocked": [{"check": "the e2e tests", "error": "STRIPE_KEY is not set"}]
            });
            publish(&mut world.mc)
        },
    );
    steps.step(
        "the blocked check is shown as something to fix on the MC's machine, apart from the verdict",
        |world, _, _| {
            let blocked = text_of(world, "codeReviewBlockedText")?;
            expect!(
                blocked.contains("the e2e tests: STRIPE_KEY is not set")
                    && blocked.contains("on the MC's machine"),
                "the blocked check reads {blocked}"
            );
            wait_text(world, "codeReviewVerdict", "Comment")?;
            wait_text(world, "codeReviewHeadline", "2 findings.")?;
            let ran = text_of(world, "codeReviewValidationLines:ran")?;
            expect!(
                ran.contains("mix test: 412 passed"),
                "what ran reads {ran}"
            );
            Ok(())
        },
    );

    steps.step(
        &format!("#(\\d+) by {Q}, who is not a member or collaborator, is listed"),
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let review = add(&mut world.mc, number, "ready", "Add rate limits");
            review["author"] = json!(c[1]);
            review["untrusted"] = json!(format!(
                "Opened by {}, who is not a member or collaborator of the repository.",
                c[1]
            ));
            publish(&mut world.mc)
        },
    );
    steps.step(
        &format!("it says {Q} is not a member or collaborator"),
        |world, c, _| {
            let note = text_of(world, "codeReviewProblem")?;
            expect!(
                note.contains(&c[0]) && note.contains("not a member or collaborator"),
                "the review says {note}"
            );
            world.sync()?;
            let brick = shell(world)?;
            let retry = brick.find(world, "codeReviewRetry")?;
            expect!(
                retry.is_some_and(|retry| !brick.flag(world, retry, "visible")),
                "it can be reviewed without an approval"
            );
            Ok(())
        },
    );
    steps.step(
        "the user can approve #(\\d+) at the commit shown, and withdraw the approval",
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let approve = shown_named(world, "codeReviewApprove")?;
            click(world, approve)?;
            wait_text(world, "codeReviewStatus", "Queued")?;
            let approved = asked(&world.mc, "approve")
                .first()
                .cloned()
                .unwrap_or(Json::Null);
            expect!(
                approved == json!({"key": key(number), "headSha": format!("abc{number}"), "baseBranch": "main"}),
                "the MC was asked {}",
                show(&approved)
            );
            let unapprove = shown_named(world, "codeReviewUnapprove")?;
            click(world, unapprove)?;
            wait_text(world, "codeReviewStatus", "Not reviewed")?;
            expect!(
                asked(&world.mc, "unapprove") == [json!({"key": key(number)})],
                "the approval was not withdrawn once"
            );
            shown_named(world, "codeReviewApprove")?;
            Ok(())
        },
    );
    steps.step(
        &format!("#(\\d+) by {Q}, who is not a member or collaborator, is listed with an approval of an earlier commit"),
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let review = add(&mut world.mc, number, "ready", "Add rate limits");
            review["author"] = json!(c[1]);
            review["untrusted"] = json!(format!(
                "Opened by {}, who is not a member or collaborator of the repository.",
                c[1]
            ));
            review["approved"] = json!(format!("old{number}"));
            publish(&mut world.mc)
        },
    );
    steps.step(
        "the user can withdraw the approval of #(\\d+)",
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let unapprove = shown_named(world, "codeReviewUnapprove")?;
            click(world, unapprove)?;
            world.wait_for_with(
                |w| !asked(&w.mc, "unapprove").is_empty(),
                |_| "the withdrawal to be asked".to_owned(),
            )?;
            expect!(
                asked(&world.mc, "unapprove") == [json!({"key": key(number)})],
                "the approval was not withdrawn once"
            );
            world.sync()?;
            let brick = shell(world)?;
            let withdraw = brick.find(world, "codeReviewUnapprove")?;
            expect!(
                withdraw.is_some_and(|item| !brick.flag(world, item, "visible")),
                "the approval is still offered for withdrawal"
            );
            Ok(())
        },
    );
    steps.step(
        "#(\\d+) is pushed to while the page is open",
        |world, c, _| {
            wait_text(
                world,
                "codeReviewApproveCommit",
                &format!("At commit abc{} into main", c[0]),
            )?;
            let number = c[0].parse::<i64>().unwrap_or(0);
            if let Some(review) = state(&mut world.mc).reviews.get_mut(&key(number)) {
                review["headSha"] = json!(format!("def{number}"));
            }
            publish(&mut world.mc)
        },
    );
    steps.step(
        "the page says #(\\d+) was pushed since the user opened it",
        |world, c, _| {
            wait_text(
                world,
                "codeReviewApproveCommit",
                &format!(
                    "Pushed since you opened it: now at def{n}, not abc{n}",
                    n = c[0]
                ),
            )
        },
    );
    steps.step(
        "the user approves #(\\d+) only at the new commit, once they have taken it in",
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            // The first click takes in the new commit and approves nothing.
            let approve = shown_named(world, "codeReviewApprove")?;
            click(world, approve)?;
            wait_text(
                world,
                "codeReviewApproveCommit",
                &format!("At commit def{number} into main"),
            )?;
            expect!(
                asked(&world.mc, "approve").is_empty(),
                "a commit the user had not seen was approved"
            );
            let approve = shown_named(world, "codeReviewApprove")?;
            click(world, approve)?;
            wait_text(world, "codeReviewStatus", "Queued")?;
            let approved = asked(&world.mc, "approve")
                .first()
                .cloned()
                .unwrap_or(Json::Null);
            expect!(
                approved == json!({"key": key(number), "headSha": format!("def{number}"), "baseBranch": "main"}),
                "the MC was asked {}",
                show(&approved)
            );
            Ok(())
        },
    );

    // A review another machine holds: here it is not queued, and says where it runs.
    steps.step(
        &format!("the review of #(\\d+) is running on the user's machine {Q}(, which is out of reach)?"),
        |world, c, _| {
            let number = c[0].parse::<i64>().unwrap_or(0);
            let mut elsewhere = json!({"machine": c[1], "node": format!("hal_c2_{}@127.0.0.1", c[1]),
                                       "status": "running"});
            if !c[2].is_empty() {
                elsewhere["claimed"] = json!(true);
                elsewhere["away"] = json!(true);
            }
            add(&mut world.mc, number, "ready", "Add rate limits")["elsewhere"] = elsewhere;
            publish(&mut world.mc)
        },
    );
    steps.step(&format!("the review says {Q}"), |world, c, _| {
        wait_text(world, "codeReviewProblem", &c[0])?;
        let at = last_review(&mut world.mc)?;
        let number = state(&mut world.mc).reviews[&at]["number"]
            .as_i64()
            .unwrap_or(0);
        let listed = row(world, number)?;
        expect!(
            draws_text(world, listed, &c[0])?,
            "the row of #{number} does not say {}",
            c[0]
        );
        Ok(())
    });
    steps.step(
        "it cannot be reviewed again on this machine",
        |world, _, _| {
            shown_named(world, "codeReviewProblem")?;
            world.sync()?;
            let brick = shell(world)?;
            let retry = brick.find(world, "codeReviewRetry")?;
            expect!(
                retry.is_some_and(|retry| !brick.flag(world, retry, "visible")),
                "the review can be started here"
            );
            Ok(())
        },
    );
    steps.step("it can be reviewed on this machine", |world, _, _| {
        let at = last_review(&mut world.mc)?;
        let retry = shown_named(world, "codeReviewRetry")?;
        click(world, retry)?;
        world.wait_for_with(
            |w| asked(&w.mc, "retry") == [json!({"key": at})],
            |_| "the MC to be asked to review it here".to_owned(),
        )?;
        wait_text(world, "codeReviewStatus", "Queued")
    });

    steps.step(
        &format!("the review of #(\\d+) finished with the verdict {Q}"),
        |world, c, _| {
            expect!(c[1] == "approved", "no verdict {}", c[1]);
            let number = c[0].parse::<i64>().unwrap_or(0);
            let review = add(&mut world.mc, number, "waiting", "Cache the session");
            finish(review, "waiting", "approve");
            give_thread(world, &key(number), true)?;
            publish(&mut world.mc)
        },
    );
    steps.step("the user opens the review's thread", |world, _, _| {
        let at = last_review(&mut world.mc)?;
        let thread = text(&state(&mut world.mc).reviews[&at]["threadId"]);
        open_plugin_thread(world, &thread)
    });
    steps.step(
        "the pull request, the verdict and the publish action are shown above the conversation",
        |world, _, _| {
            let brick = shell(world)?;
            let header = shown_named(world, "codeReviewHeader")?;
            let thread_header = shown_named(world, "pluginThreadHeader")?;
            expect!(
                find_named(world, thread_header, "codeReviewHeader")? == Some(header),
                "the header is not the thread's"
            );
            let says = |w: &World, name: &str| match brick.find_under(w, header, name) {
                Ok(Some(found)) => brick.text_of(w, found, "text"),
                _ => String::new(),
            };
            world.wait_for_with(
                |w| says(w, "codeReviewPullRequest") == "Review of #13 Cache the session",
                |w| says(w, "codeReviewPullRequest"),
            )?;
            expect!(
                says(world, "codeReviewVerdict") == "Approve",
                "the verdict is not shown"
            );
            let publish_button = part_of(world, header, "codeReviewPublish")?;
            expect!(
                brick.flag(world, publish_button, "visible"),
                "the review cannot be published"
            );
            Ok(())
        },
    );

    steps.step(
        "the user publishes the review from above the conversation",
        |world, _, _| {
            let header = shown_named(world, "codeReviewHeader")?;
            let publish_button = part_of(world, header, "codeReviewPublish")?;
            click(world, publish_button)
        },
    );
    steps.step(
        "the summary and comments that will be posted are shown, and nothing is posted yet",
        |world, _, _| {
            wait_text(
                world,
                "codeReviewConfirmBody",
                "The limits are not checked per user.",
            )?;
            for (index, body) in [
                (0, "This counts every user together."),
                (1, "The window never resets."),
            ] {
                let shown = shown_named(world, &format!("codeReviewConfirmComment:{index}"))?;
                expect!(
                    draws_text(world, shown, body)?,
                    "comment {index} is not shown"
                );
            }
            expect!(
                asked(&world.mc, "preview") == [json!({"key": key(13)})],
                "what will be posted was not read once"
            );
            expect!(
                asked(&world.mc, "publish").is_empty(),
                "the review was published before the user confirmed"
            );
            Ok(())
        },
    );
    steps.step("the review changes while they are shown", |world, _, _| {
        // Another of the user's devices dismisses a comment.
        let at = last_review(&mut world.mc)?;
        if let Some(review) = state(&mut world.mc).reviews.get_mut(&at) {
            if let Some(second) = review["comments"].as_array_mut().and_then(|c| c.get_mut(1)) {
                second["dismissed"] = json!(true);
            }
            review["version"] = json!("v2");
        }
        publish(&mut world.mc)
    });
    steps.step("what is shown is read again", |world, _, _| {
        world.wait_for_with(
            |w| asked(&w.mc, "preview").len() == 2,
            |_| "what will be posted to be read again".to_owned(),
        )?;
        let brick = shell(world)?;
        world.wait_for_with(
            |w| {
                let gone = brick.find(w, "codeReviewConfirmComment:1");
                let kept = brick.find(w, "codeReviewConfirmComment:0");
                (match gone {
                    Ok(None) => true,
                    Ok(Some(item)) => !brick.flag(w, item, "visible"),
                    Err(_) => false,
                }) && matches!(kept, Ok(Some(_)))
            },
            |_| "the dismissed comment to leave what is shown".to_owned(),
        )
    });
    steps.step("the user confirms what will be posted", |world, _, _| {
        let confirm = shown_named(world, "codeReviewConfirmPublishButton")?;
        click(world, confirm)
    });
    steps.step("the review is published as it was shown", |world, _, _| {
        let expected = vec![json!({"key": key(13), "version": "v2", "verdict": "approve"})];
        world.wait_for_with(
            |w| asked(&w.mc, "publish") == expected,
            |w| {
                format!(
                    "the MC to be asked to publish what was shown, not {}",
                    show(
                        &asked(&w.mc, "publish")
                            .first()
                            .cloned()
                            .unwrap_or(Json::Null)
                    )
                )
            },
        )
    });

    steps.step(&format!("{Q} shows reviews as {Q}"), |world, c, _| {
        state(&mut world.mc).settings["display"] = json!(c[1]);
        Ok(())
    });
    steps.step("#(\\d+) is reviewed", |world, c, _| {
        let number = c[0].parse::<i64>().unwrap_or(0);
        add(&mut world.mc, number, "running", "Add rate limits");
        let listed = state(&mut world.mc).settings["display"] != json!("page");
        give_thread(world, &key(number), listed)?;
        publish(&mut world.mc)
    });
    steps.step(
        "its thread is listed with the review mark and the state of the review",
        |world, _, _| {
            let marked = |world: &mut World, wanted: &str| -> Outcome {
                let brick = shell(world)?;
                world.wait_for_with(
                    |w| {
                        let Some(host) = super::mc_plugin::named(w, brick, "pluginRowMark") else {
                            return false;
                        };
                        let Ok(Some(mark)) = brick.find_under(w, host, "codeReviewRowMark") else {
                            return false;
                        };
                        matches!(brick.shows_under(w, mark, wanted), Ok(true))
                    },
                    |_| format!("the row mark to say {wanted}"),
                )
            };
            marked(world, "Reviewing")?;
            // The mark follows the review.
            let at = last_review(&mut world.mc)?;
            if let Some(review) = state(&mut world.mc).reviews.get_mut(&at) {
                finish(review, "waiting", "approve");
            }
            publish(&mut world.mc)?;
            marked(world, "Approve")
        },
    );

    steps.step(&format!("{Q} watches {Q} selectively"), |world, c, _| {
        let fake = state(&mut world.mc);
        fake.watching = json!([c[1]]);
        fake.activation = "selective".into();
        publish(&mut world.mc)
    });
    steps.step(
        &format!("the user starts a review of #(\\d+) from the {Q} tab"),
        |world, c, _| {
            let brick = shell(world)?;
            switch_to_tab(world, &c[1])?;
            let number = shown_named(world, "codeReviewStartNumber")?;
            brick.write(world, number, "text", Value::from(c[0].as_str()))?;
            let start = shown_named(world, "codeReviewStart")?;
            click(world, start)
        },
    );
    steps.step(
        "the review of #(\\d+) is listed as running",
        |world, c, _| {
            let n = c[0].parse::<i64>().unwrap_or(0);
            let started = json!({"repository": REPOSITORY, "number": n});
            world.wait_for_with(
                |w| asked(&w.mc, "start") == [started.clone()],
                |w| {
                    let first = asked(&w.mc, "start").first().cloned().unwrap_or(Json::Null);
                    format!(
                        "a review of #{} to be started, not {}",
                        c[0],
                        show(&Json::Array(vec![first]))
                    )
                },
            )?;
            let listed = row(world, n)?;
            let parent = parent_of(world, listed)?;
            expect!(
                draws_text(world, parent, "Reviewing")?,
                "#{} is not listed as running",
                c[0]
            );
            wait_text(
                world,
                "codeReviewTitle",
                &format!("#{}  Add rate limits", c[0]),
            )
        },
    );

    steps.step(
        &format!("reviews are paused until the usage limit resets at {Q}, with #(\\d+) queued"),
        |world, c, _| {
            state(&mut world.mc).paused_until = c[0].clone();
            let number = c[1].parse::<i64>().unwrap_or(0);
            add(&mut world.mc, number, "queued", "Add rate limits");
            publish(&mut world.mc)
        },
    );
    steps.step(
        "the page says when reviews start again, in the user's own time",
        |world, _, _| {
            let until = state(&mut world.mc).paused_until.clone();
            // The time as the user reads it, not the MC's ISO 8601: the
            // harness pins the zone to UTC and the locale to en-US (world's
            // clock), so the fixture's own reading is the one expected —
            // an invalid or wrongly zoned rendering does not produce it.
            let at = match chrono::DateTime::parse_from_rfc3339(&until) {
                Ok(at) => at.with_timezone(&chrono::Utc),
                Err(_) => fail!("the pause's end is not a time: {until}"),
            };
            let expected = format!("They start again at {}.", at.format("%-m/%-d %-I:%M %p"));
            let object_name = format!("codeReviewProblem:{}", world.mc.environment_id);
            let brick = shell(world)?;
            shown_named(world, &object_name)?;
            world.wait_for_with(
                |w| text_now(w, &object_name, brick).contains(&expected),
                |w| {
                    format!(
                        "the page to say \"{expected}\", not {}",
                        text_now(w, &object_name, brick)
                    )
                },
            )?;
            let shown = text_now(world, &object_name, brick);
            expect!(
                !shown.contains(&until[..16.min(until.len())]),
                "the page shows the raw time: {shown}"
            );
            Ok(())
        },
    );
    steps.step(
        "the user resumes the reviews from the page",
        |world, _, _| {
            let resume = shown_named(
                world,
                &format!("codeReviewResume:{}", world.mc.environment_id),
            )?;
            click(world, resume)
        },
    );
    steps.step(
        "the MC is asked to resume them, and the page no longer says they are paused",
        |world, _, _| {
            world.wait_for_with(
                |w| asked(&w.mc, "resume").len() == 1,
                |_| "the MC to be asked to resume".to_owned(),
            )?;
            let object_name = format!("codeReviewProblem:{}", world.mc.environment_id);
            let brick = shell(world)?;
            world.wait_for_with(
                |w| {
                    shown_named_now(w, brick, &object_name)
                        .is_none_or(|line| !brick.flag(w, line, "visible"))
                },
                |_| "the pause to be gone from the page".to_owned(),
            )
        },
    );

    steps.step("the review of #(\\d+) is queued", |world, c, _| {
        let number = c[0].parse::<i64>().unwrap_or(0);
        add(&mut world.mc, number, "queued", "Add rate limits");
        publish(&mut world.mc)
    });
    steps.step("the user asks to review it now", |world, _, _| {
        let brick = shell(world)?;
        let now = shown_named(world, "codeReviewRetry")?;
        let said = brick.text_of(world, now, "text");
        expect!(said == "Review now", "the button says {said}");
        click(world, now)
    });
    steps.step(
        "the MC is asked to review #(\\d+) now, and it is listed as running",
        |world, c, _| {
            let n = c[0].parse::<i64>().unwrap_or(0);
            world.wait_for_with(
                |w| asked(&w.mc, "retry") == [json!({"key": key(n)})],
                |_| "the MC to be asked to review it now".to_owned(),
            )?;
            wait_text(world, "codeReviewStatus", "Reviewing")
        },
    );

    steps.step(
        &format!("the user searches the reviews for {Q}"),
        |world, c, _| {
            let brick = shell(world)?;
            let search = shown_named(world, "codeReviewSearch")?;
            brick.write(world, search, "text", Value::from(c[0].as_str()))
        },
    );
    steps.step("only #(\\d+) is listed", |world, c, _| {
        if is_mc_plugin(world, "issue-tracker") {
            return super::issue_tracker::only_listed(world, c[0].parse().unwrap_or(0));
        }
        let wanted = key(c[0].parse::<i64>().unwrap_or(0));
        let order = state(&mut world.mc).order.clone();
        let brick = shell(world)?;
        world.wait_for_with(
            |w| {
                order.iter().all(|each| {
                    let name = format!("codeReview:{each}");
                    let shown = matches!(brick.find(w, &name), Ok(Some(found))
                        if brick.flag(w, found, "visible"));
                    shown == (*each == wanted)
                })
            },
            |_| format!("only #{} to be listed", c[0]),
        )
    });

    steps.step(
        "the user changed the review prompt and turned off REVIEW.md",
        |world, _, _| {
            let brick = shell(world)?;
            let settings = shown_named(world, "codeReviewSettings")?;
            world.wait_for_with(
                |w| brick.flag(w, settings, "loaded"),
                |_| "the settings to be read".to_owned(),
            )?;
            for (name, value) in [
                ("prompt", Value::from("Review it my way.")),
                ("readReviewMd", Value::Bool(false)),
            ] {
                expect!(
                    world
                        .engine()
                        .invoke_by_name(settings, "set", &[Value::from(name), value])
                        .is_ok(),
                    "the settings cannot be changed"
                );
            }
            world.sync()
        },
    );
    steps.step("the user resets the review prompt", |world, _, _| {
        let brick = shell(world)?;
        // The button sits below the fold of the settings page, out of the
        // mouse's reach.
        let reset = shown_named(world, "codeReviewResetPrompt")?;
        world.wait_for_with(
            |w| brick.flag(w, reset, "enabled"),
            |_| "the reset to be enabled".to_owned(),
        )?;
        expect!(
            world.engine().emit_by_name(reset, "clicked", &[]).is_ok(),
            "the reset cannot be pressed"
        );
        world.sync()
    });
    steps.step("only the prompt is saved", |world, _, _| {
        world.wait_for_with(
            |w| !saved_settings(&w.mc).is_empty(),
            |_| "the settings to be saved".to_owned(),
        )?;
        let saved = saved_settings(&world.mc);
        expect!(
            saved == [json!({"prompt": null})],
            "the MC was sent {}",
            show(&Json::Array(saved.clone()))
        );
        Ok(())
    });
    steps.step(
        "REVIEW.md is still turned off, waiting to be saved",
        |world, _, _| {
            let brick = shell(world)?;
            let settings = shown_named(world, "codeReviewSettings")?;
            let plugins = text(&state(&mut world.mc).settings["prompt"]);
            // Read again after the save, the prompt is the plugin's and the
            // other change is made again.
            let values =
                |w: &World| json::from_value(w.engine(), &brick.read(w, settings, "values"));
            world.wait_for_with(
                |w| {
                    let values = values(w);
                    text(&values["prompt"]) == plugins
                        && values["readReviewMd"] == json!(false)
                        && brick.flag(w, settings, "dirty")
                },
                |w| {
                    format!(
                        "the settings to be read again with REVIEW.md off, not {}",
                        show(&values(w))
                    )
                },
            )
        },
    );

    steps.step(
        "GitHub, GitLab, Forgejo, Bitbucket and Azure DevOps are offered as hosts",
        |world, _, _| {
            let hosts = shown_named(world, "codeReviewHosts")?;
            for (value, label) in [
                ("github", "GitHub"),
                ("gitlab", "GitLab (coming later)"),
                ("forgejo", "Forgejo"),
                ("bitbucket", "Bitbucket (coming later)"),
                ("azure-devops", "Azure DevOps (coming later)"),
            ] {
                let option = find_named(world, hosts, &format!("choice:{value}"))?;
                expect!(
                    match option {
                        Some(option) => draws_text(world, option, label)?,
                        None => false,
                    },
                    "{label} is not offered"
                );
            }
            Ok(())
        },
    );
    steps.step(
        "only GitHub and Forgejo can be chosen today",
        |world, _, _| {
            let brick = shell(world)?;
            let settings = shown_named(world, "codeReviewSettings")?;
            let hosts = shown_named(world, "codeReviewHosts")?;
            // The other hosts are offered but disabled: a click on one does nothing.
            let gitlab = part_of(world, hosts, "choice:gitlab")?;
            expect!(
                !brick.flag(world, gitlab, "enabled"),
                "GitLab can be chosen"
            );
            let values = json::from_value(world.engine(), &brick.read(world, settings, "values"));
            expect!(
                values["host"] == json!("github") && !brick.flag(world, settings, "dirty"),
                "GitLab was chosen"
            );
            let github = part_of(world, hosts, "choice:github")?;
            expect!(
                brick.flag(world, github, "chosen"),
                "GitHub is not the host"
            );
            let forgejo = part_of(world, hosts, "choice:forgejo")?;
            click_item(world, forgejo)?;
            world.sync()?;
            let values = json::from_value(world.engine(), &brick.read(world, settings, "values"));
            expect!(
                values["host"] == json!("forgejo") && brick.flag(world, settings, "dirty"),
                "Forgejo could not be chosen, the host is {}",
                values["host"]
            );
            Ok(())
        },
    );
}

fn shown_named_now(w: &World, brick: crate::brick::Brick, name: &str) -> Option<ObjectId> {
    super::mc_plugin::named(w, brick, name)
}
