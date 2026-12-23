//! The issue tracker's own UI (features/source-control/issue-tracker.feature):
//! its real package from plugins/issue-tracker, drawn by the desktop against a
//! fake of its MC part that publishes `tracker` as the MC part does and answers
//! the calls its page and its settings make. What applying a proposal would ask
//! GitHub for is kept, as the MC's own scenarios keep it, so a step can say
//! what reached GitHub; the prompts its agents get are the MC's, checked by its
//! scenarios, and here a step checks the page asked for the right issue.

use std::collections::HashMap;
use std::rc::Rc;

use hal_c2_shell::json;
use ljos::prelude::{ObjectId, Value};
use serde_json::{Map, Value as Json, json};

use super::mc_plugin::{
    FakePluginPart, entry_of, fake_plugin_part, manifest, named, open_settings, package,
    publish_topic, run_fake_plugin, shown_named, switch_to_tab,
};
use super::plugin::{click_item, draws_text, shell};
use crate::brick::Brick;
use crate::fake_mc::{FakeMc, Rpc};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const ID: &str = "issue-tracker";
const REPOSITORY: &str = "acme/api";

fn package_dir() -> String {
    package(ID)
}

/// The MC part's state, and the GitHub it reads.
#[derive(Default)]
struct FakeTracker {
    settings: Json,
    /// The repositories it follows, in order.
    following: Vec<String>,
    /// Each repository's open issues on GitHub, with their bodies.
    github: HashMap<String, Vec<Json>>,
    /// Repositories whose issues GitHub does not give.
    unreadable: Vec<String>,
    /// What the tracker saw when it last looked.
    repositories: Vec<Json>,
    seen: Vec<Json>,
    problem: Json,
    looks: i64,
    /// Every triage run, newest first.
    runs: Vec<Json>,
    /// "implement:<key>" → the thread last started for it.
    threads: Map<String, Json>,
    /// What the MC asked GitHub to do: `{"label": n, "labels": […]}` or
    /// `{"comment": n, "body": …}`.
    asked_github: Vec<Json>,
    /// Another caller takes over the apply the user asks for.
    taken_over: bool,
}

fn state(mc: &mut FakeMc) -> &mut FakeTracker {
    mc.part::<FakeTracker>()
}

fn key(number: i64) -> String {
    format!("{REPOSITORY}#{number}")
}

fn number(capture: &str) -> i64 {
    capture.trim_start_matches('#').parse().unwrap_or(0)
}

/// An open issue as GitHub has it, through the MC's `Triage.slim`, with its
/// body.
fn issue(number: i64, title: &str, labels: &[&str]) -> Json {
    json!({"key": key(number), "repository": REPOSITORY, "number": number,
           "title": title, "state": "OPEN",
           "url": format!("https://github.com/{REPOSITORY}/issues/{number}"),
           "author": "octocat", "assignees": [], "labels": labels, "milestone": null,
           "createdAt": "2026-10-01T09:00:00Z", "updatedAt": "2026-10-01T09:00:00Z",
           "blockedBy": [], "pullRequests": [], "subIssues": {"total": 0, "completed": 0},
           "body": "Limits would be nice."})
}

/// `issue` put on GitHub, replacing one of its number; the issue to change.
fn on_github(mc: &mut FakeMc, made: Json) -> &mut Json {
    let issues = state(mc)
        .github
        .entry(text(&made["repository"]))
        .or_default();
    issues.retain(|each| each["number"] != made["number"]);
    issues.push(made);
    issues.last_mut().unwrap_or_else(|| unreachable!())
}

/// The tracker looks at GitHub, as the MC part's `look` does: each followed
/// repository's issues, newest activity first, and a problem naming each one
/// that could not be read.
fn look(mc: &mut FakeMc) -> Outcome {
    let fake = state(mc);
    fake.looks += 1;
    let mut seen = Vec::new();
    let mut problems = Vec::new();
    let mut repositories = Vec::new();
    for repository in &fake.following {
        repositories.push(json!({"repository": repository,
            "project": if repository == REPOSITORY { json!("api") } else { Json::Null },
            "truncated": false}));
        if fake.unreadable.contains(repository) {
            problems.push(format!(
                "{repository} could not be read: HTTP 404: Not Found"
            ));
            continue;
        }
        let mut issues = fake.github.get(repository).cloned().unwrap_or_default();
        issues.sort_by_key(|each| std::cmp::Reverse(text(&each["updatedAt"])));
        for mut each in issues {
            if let Some(fields) = each.as_object_mut() {
                fields.remove("body");
            }
            seen.push(each);
        }
    }
    fake.repositories = repositories;
    fake.seen = seen;
    fake.problem = if problems.is_empty() {
        Json::Null
    } else {
        json!(problems.join(" "))
    };
    publish(mc)
}

fn snapshot(fake: &FakeTracker) -> Json {
    json!({"repositories": fake.repositories, "issues": fake.seen, "runs": fake.runs,
           "threads": fake.threads,
           "checkedAt": if fake.looks > 0 {
               json!(1_791_450_000_000_i64 + fake.looks * 60_000)
           } else {
               Json::Null
           },
           "looking": false, "problem": fake.problem})
}

/// What the MC part publishes on `tracker`.
fn publish(mc: &mut FakeMc) -> Outcome {
    let value = snapshot(state(mc));
    fake_plugin_part(mc, ID)?
        .topics
        .insert("tracker".into(), value);
    publish_topic(mc, ID, "tracker")
}

/// A triage run, newest first, as the MC part starts one: running in a
/// thread of its own.
fn start_run<'a>(mc: &'a mut FakeMc, action: &str, issue_number: Option<i64>) -> &'a mut Json {
    let fake = state(mc);
    let at = fake.runs.len() + 1;
    let run = json!({"id": format!("run-{at}"), "action": action, "repository": REPOSITORY,
                     "number": issue_number, "threadId": format!("t-run-{at}"),
                     "status": "running", "createdAt": at, "title": null, "summary": null,
                     "error": null, "report": null});
    fake.runs.insert(0, run);
    &mut fake.runs[0]
}

fn run_of(fake: &mut FakeTracker, id: &str) -> Option<usize> {
    fake.runs.iter().position(|run| text(&run["id"]) == id)
}

/// What applying `run` asks GitHub for, as `Triage.apply` does: each item's
/// labels, its `priority:` label replaced, then its comment.
fn apply(fake: &mut FakeTracker, run: &Json) {
    for item in run["report"]["items"].as_array().into_iter().flatten() {
        let issue_number = item["number"].as_i64().unwrap_or(0);
        let current: Vec<String> = fake
            .github
            .get(REPOSITORY)
            .and_then(|issues| issues.iter().find(|each| each["number"] == item["number"]))
            .map(|each| {
                each["labels"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(text)
                    .collect()
            })
            .unwrap_or_default();
        let mut labels = current.clone();
        if let Some(priority) = item["priority"].as_str() {
            labels.retain(|label| !label.to_lowercase().starts_with("priority:"));
            labels.push(format!("priority: {priority}"));
        }
        for label in item["labels"].as_array().into_iter().flatten() {
            if !labels.contains(&text(label)) {
                labels.push(text(label));
            }
        }
        if labels != current {
            fake.asked_github
                .push(json!({"label": issue_number, "labels": labels}));
        }
        if let Some(comment) = item["comment"].as_str().filter(|c| !c.is_empty()) {
            fake.asked_github
                .push(json!({"comment": issue_number, "body": comment}));
        }
    }
}

/// The calls the page and its settings make, answered as the MC part answers
/// them.
fn answer(mc: &mut FakeMc, rpc: &Rpc) -> Outcome {
    let method = text(&rpc.payload["method"]);
    let input = rpc.payload["input"].clone();
    let issue_number = input["number"].as_i64();
    match method.as_str() {
        "tracker" => {
            let value = snapshot(state(mc));
            mc.reply(rpc, value);
            Ok(())
        }
        "refresh" => {
            mc.reply(rpc, Json::Null);
            look(mc)
        }
        "settings" => {
            let settings = state(mc).settings.clone();
            mc.reply(
                rpc,
                json!({"settings": settings,
                       "providers": [{"instanceId": "claudeAgent", "name": "Claude", "models": []}],
                       "projects": [{"id": "p-api", "title": "api", "repository": REPOSITORY}],
                       "repositories": [REPOSITORY]}),
            );
            Ok(())
        }
        "issue" => {
            let found = state(mc)
                .github
                .get(&text(&input["repository"]))
                .and_then(|issues| issues.iter().find(|each| each["number"] == input["number"]))
                .cloned();
            match found {
                Some(found) => mc.reply(rpc, found),
                None => mc.refuse(rpc, "Could not resolve to an issue."),
            }
            Ok(())
        }
        "prioritise" | "followUp" | "summarise" => {
            let run = start_run(mc, &method, issue_number).clone();
            mc.reply(rpc, run);
            publish(mc)
        }
        "implement" => {
            let at = format!(
                "{}#{}",
                text(&input["repository"]),
                issue_number.unwrap_or(0)
            );
            let thread = format!("t-implement-{}", issue_number.unwrap_or(0));
            state(mc).threads.insert(
                format!("implement:{at}"),
                json!({"threadId": thread, "startedAt": 1_791_450_600_000_i64,
                       "status": "running"}),
            );
            mc.reply(rpc, json!({"threadId": thread}));
            publish(mc)
        }
        "apply" | "discard" => {
            let id = text(&input["runId"]);
            let fake = state(mc);
            let Some(at) = run_of(fake, &id) else {
                mc.refuse(rpc, &format!("No run {id}."));
                return Ok(());
            };
            let status = text(&fake.runs[at]["status"]);
            let allowed = status == "proposed" || (method == "discard" && status == "done");
            if !allowed {
                mc.refuse(rpc, &format!("That run is {status}, not proposed."));
                return Ok(());
            }
            if method == "discard" {
                fake.runs[at]["status"] = json!("discarded");
            } else if fake.taken_over {
                // The other caller holds the claim: the run is applying, and
                // this caller gets it as it stands.
                fake.runs[at]["status"] = json!("applying");
            } else {
                let run = fake.runs[at].clone();
                apply(fake, &run);
                fake.runs[at]["status"] = json!("applied");
                fake.runs[at]["error"] = Json::Null;
            }
            let run = state(mc).runs[at].clone();
            mc.reply(rpc, run);
            publish(mc)
        }
        _ => {
            mc.refuse(rpc, &format!("issue-tracker has no method {method}."));
            Ok(())
        }
    }
}

/// The access an agent may run with, as the MC part's `@runtime_modes`.
const RUNTIME_MODES: [&str; 4] = [
    "approval-required",
    "auto-accept-edits",
    "auto",
    "full-access",
];

/// The settings the MC part refuses, and why: its `validate_settings`, check for check, so a
/// row the fake accepts is one the MC would.
fn refused(settings: &Json) -> Option<String> {
    let repositories = &settings["repositories"];
    let part = |part: &str| {
        !part.is_empty()
            && part
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-'))
    };
    let named = |each: &Json| {
        each.as_str().is_some_and(|name| {
            let parts: Vec<&str> = name.split('/').collect();
            parts.len() == 2 && parts.iter().all(|each| part(each))
        })
    };
    // An agent names its provider, and any model, options and access it gives are well formed.
    let agent = |agent: &Json| {
        agent["provider"]
            .as_str()
            .is_some_and(|provider| !provider.trim().is_empty())
            && (agent["model"].is_null() || agent["model"].is_string())
            && (agent["modelOptions"].is_null() || agent["modelOptions"].is_object())
            && (agent["runtimeMode"].is_null()
                || agent["runtimeMode"]
                    .as_str()
                    .is_some_and(|mode| RUNTIME_MODES.contains(&mode)))
    };
    if !(repositories.is_null()
        || repositories
            .as_array()
            .is_some_and(|list| list.iter().all(named)))
    {
        return Some("repositories: give each as owner/name.".into());
    }
    if !settings["pollMinutes"].as_f64().is_some_and(|n| n >= 1.0) {
        return Some("pollMinutes: look at most once a minute.".into());
    }
    for role in ["prioritising", "followingUp", "summarising", "implementing"] {
        if !agent(&settings[role]) {
            return Some(format!("{role}: name the agent that runs it."));
        }
    }
    for prompt in [
        "prioritisePrompt",
        "followUpPrompt",
        "summarisePrompt",
        "implementPrompt",
    ] {
        // The MC trims the stored value itself, so a prompt that is not text is refused too.
        let value = &settings[prompt];
        if !value.as_str().is_some_and(|it| !it.trim().is_empty()) {
            return Some(format!("{prompt}: the prompt cannot be empty."));
        }
    }
    let label = &settings["issueLabel"];
    if !(label.is_null() || label.is_string()) {
        return Some("issueLabel: give it as text.".into());
    }
    None
}

/// The calls of `method` the page made, with their input.
fn asked(mc: &FakeMc, method: &str) -> Vec<Json> {
    mc.calls
        .iter()
        .filter(|rpc| rpc.method == "plugins.call" && text(&rpc.payload["method"]) == method)
        .map(|rpc| rpc.payload["input"].clone())
        .collect()
}

/// The Issues page, opened from its tab. The MC part has looked at GitHub
/// once it runs.
fn open_page(world: &mut World) -> Outcome<ObjectId> {
    if state(&mut world.mc).looks == 0 {
        look(&mut world.mc)?;
    }
    let brick = shell(world)?;
    let shown = named(world, brick, "issueTrackerPage")
        .is_some_and(|page| brick.flag(world, page, "visible"));
    if !shown {
        switch_to_tab(world, "Issues")?;
    }
    shown_named(world, "issueTrackerPage")
}

/// The page's `view`: its issues or its proposals.
fn open_view(world: &mut World, view: &str) -> Outcome {
    let page = open_page(world)?;
    let brick = shell(world)?;
    if text_of(world, brick, page, "view") == view {
        return Ok(());
    }
    let button = shown_named(
        world,
        if view == "issues" {
            "issueTrackerIssues"
        } else {
            "issueTrackerProposals"
        },
    )?;
    click(world, button)?;
    world.wait_for_with(
        |w| text_of(w, brick, page, "view") == view,
        |_| format!("the page to show its {view}"),
    )
}

fn text_of(world: &World, brick: Brick, item: ObjectId, name: &str) -> String {
    brick.text_of(world, item, name)
}

fn click(world: &mut World, target: ObjectId) -> Outcome {
    let brick = shell(world)?;
    world.wait_for_with(
        |w| brick.flag(w, target, "enabled"),
        |_| "the control to be enabled".to_owned(),
    )?;
    click_item(world, target)
}

/// The texts drawn under `item`, its own first.
fn texts(world: &World, brick: Brick, item: ObjectId) -> Vec<String> {
    let mut found = Vec::new();
    let mut pending = vec![item];
    while let Some(next) = pending.pop() {
        if !brick.flag(world, next, "visible") {
            continue;
        }
        if let Value::String(drawn) = brick.read(world, next, "text") {
            found.push(drawn.as_str().to_owned());
        }
        if let Value::List(children) = brick.read(world, next, "children") {
            pending.extend(children.iter().rev().filter_map(|child| match child {
                Value::Object(child) => Some(*child),
                _ => None,
            }));
        }
    }
    found
}

fn row_name(issue_number: i64) -> String {
    format!("issueTracker:{}", key(issue_number))
}

/// Whether #`issue_number`'s row is listed now.
fn listed_now(world: &World, brick: Brick, issue_number: i64) -> bool {
    matches!(brick.find(world, &row_name(issue_number)), Ok(Some(row))
        if brick.flag(world, row, "visible"))
}

/// The issues listed, top to bottom.
fn listed(world: &World, brick: Brick) -> Vec<i64> {
    let mut rows: Vec<(f64, i64)> = state_numbers(world)
        .into_iter()
        .filter(|each| listed_now(world, brick, *each))
        .filter_map(|each| {
            let row = brick.find(world, &row_name(each)).ok().flatten()?;
            Some((brick.at(world, row, 0.0, 0.0).ok()?.1, each))
        })
        .collect();
    rows.sort_by(|a, b| a.0.total_cmp(&b.0));
    rows.into_iter().map(|(_, each)| each).collect()
}

/// Every issue number GitHub has.
fn state_numbers(world: &World) -> Vec<i64> {
    let Some(fake) = world.mc.peek::<FakeTracker>() else {
        return Vec::new();
    };
    fake.github
        .values()
        .flatten()
        .filter_map(|each| each["number"].as_i64())
        .collect()
}

fn wait_listed(world: &mut World, wanted: &[i64]) -> Outcome {
    open_view(world, "issues")?;
    let brick = shell(world)?;
    world.wait_for_with(
        |w| listed(w, brick) == wanted,
        |w| format!("the queue to list {wanted:?}, not {:?}", listed(w, brick)),
    )
}

/// Only #`issue_number` is listed: the issue tracker's half of the step the
/// code-review steps define.
pub fn only_listed(world: &mut World, issue_number: i64) -> Outcome {
    wait_listed(world, &[issue_number])
}

/// The user opens #`issue_number` from the queue; the detail shows it.
fn open_issue(world: &mut World, issue_number: i64) -> Outcome<ObjectId> {
    open_view(world, "issues")?;
    let row = shown_named(world, &row_name(issue_number))?;
    click(world, row)?;
    let brick = shell(world)?;
    let page = shown_named(world, "issueTrackerPage")?;
    world.wait_for_with(
        |w| text_of(w, brick, page, "selected") == key(issue_number),
        |_| format!("#{issue_number} to open"),
    )?;
    shown_named(world, "issueTrackerDetail")
}

/// The run row of the newest run, in the Proposals view. The call that starts
/// a run crosses a socket, so a click returns before the MC has the run.
fn newest_run(world: &mut World) -> Outcome<(String, ObjectId)> {
    let newest = |w: &World| {
        let fake = w.mc.peek::<FakeTracker>()?;
        fake.runs.first().map(|run| text(&run["id"]))
    };
    world.wait_for_with(
        |w| newest(w).is_some(),
        |w| {
            let calls = w.mc.calls.iter();
            let methods: Vec<String> = calls
                .filter(|rpc| rpc.method == "plugins.call")
                .map(|rpc| text(&rpc.payload["method"]))
                .collect();
            format!("a triage run to start; the page asked for {methods:?}")
        },
    )?;
    let Some(id) = newest(world) else {
        fail!("no triage run")
    };
    open_view(world, "proposals")?;
    let row = shown_named(world, &format!("issueTrackerRun:{id}"))?;
    Ok((id, row))
}

/// The newest run's row says `wanted`. Each publish of `tracker` makes the
/// run rows anew, so the row is looked up again each time.
fn wait_run_says(world: &mut World, wanted: &str) -> Outcome<(String, ObjectId)> {
    let (id, _) = newest_run(world)?;
    let brick = shell(world)?;
    let name = format!("issueTrackerRun:{id}");
    let says = |w: &World| {
        let row = named(w, brick, &name)?;
        texts(w, brick, row)
            .iter()
            .any(|each| each.contains(wanted))
            .then_some(row)
    };
    world.wait_for_with(
        |w| says(w).is_some(),
        |w| {
            let drawn = named(w, brick, &name).map(|row| texts(w, brick, row));
            format!("the run to say {wanted}, not {drawn:?}")
        },
    )?;
    match says(world) {
        Some(row) => Ok((id, row)),
        None => fail!("the run stopped saying {wanted}"),
    }
}

fn shown_now(world: &World, brick: Brick, name: &str) -> bool {
    matches!(brick.find(world, name), Ok(Some(found)) if brick.flag(world, found, "visible"))
}

/// The user types `typed` into the field `field`, as from the keyboard.
fn type_into(world: &mut World, field: &str, typed: &str) -> Outcome {
    let brick = shell(world)?;
    let found = shown_named(world, field)?;
    click_item(world, found)?;
    world.wait_for_with(
        |w| brick.flag(w, found, "activeFocus"),
        |_| format!("{field} to take the keyboard"),
    )?;
    let _ = world.engine().invoke_by_name(found, "selectAll", &[]);
    world.type_text(typed)
}

/// A proposed follow-up run on #`issue_number` with `comment`.
fn proposed_follow_up(world: &mut World, issue_number: i64, comment: &str) -> Outcome {
    on_github(
        &mut world.mc,
        issue(issue_number, "Add limits", &["backend"]),
    );
    look(&mut world.mc)?;
    let run = start_run(&mut world.mc, "followUp", Some(issue_number));
    run["status"] = json!("proposed");
    run["summary"] = json!("The body never says which limits.");
    run["report"] = json!({"summary": "The body never says which limits.",
        "items": [{"repository": REPOSITORY, "number": issue_number, "comment": comment}]});
    publish(&mut world.mc)
}

fn configured(world: &mut World, action: &str) -> Outcome {
    // A run of the configured agent: running, with a thread to open.
    let (_, row) = wait_run_says(world, "Running")?;
    let run = state(&mut world.mc).runs[0].clone();
    expect!(
        text(&run["action"]) == action && !text(&run["threadId"]).is_empty(),
        "the newest run is {}",
        show(&run)
    );
    expect!(
        draws_text(world, row, "Thread")?,
        "the run offers no thread to open"
    );
    Ok(())
}

/// The page asked for `method` once, with `input`.
fn asked_once(world: &mut World, method: &str, input: Json) -> Outcome {
    world.wait_for_with(
        |w| !asked(&w.mc, method).is_empty(),
        |_| format!("the page to ask for {method}"),
    )?;
    let calls = asked(&world.mc, method);
    expect!(
        calls == [input.clone()],
        "the page asked for {method} with {}, not {}",
        show(&Json::Array(calls.clone())),
        show(&input)
    );
    Ok(())
}

fn wait_github(world: &mut World, wanted: Json) -> Outcome {
    world.wait_for_with(
        |w| {
            w.mc.peek::<FakeTracker>()
                .is_some_and(|fake| fake.asked_github.contains(&wanted))
        },
        |w| {
            let asked =
                w.mc.peek::<FakeTracker>()
                    .map(|fake| Json::Array(fake.asked_github.clone()))
                    .unwrap_or_default();
            format!("GitHub to be asked {}, not {}", show(&wanted), show(&asked))
        },
    )
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("an MC running the plugin {Q} over GitHub issues"),
        |world, c, _| {
            expect!(c[0] == ID, "only {ID} is faked");
            let read = manifest(&package_dir())?;
            let mut settings = Map::new();
            for each in read["settings"].as_array().into_iter().flatten() {
                settings.insert(text(&each["key"]), each["default"].clone());
            }
            let settings = Json::Object(settings);
            state(&mut world.mc).settings = settings.clone();
            let part = FakePluginPart {
                package: package_dir(),
                call: Some(Rc::new(answer)),
                check_settings: Some(Rc::new(refused)),
                ..FakePluginPart::default()
            };
            run_fake_plugin(world, entry_of(ID, &read, &settings), part)?;
            publish(&mut world.mc)
        },
    );
    steps.step(&format!("{Q} follows {Q}"), |world, c, _| {
        expect!(c[0] == ID, "only {ID} is faked");
        let fake = state(&mut world.mc);
        fake.following = vec![c[1].clone()];
        fake.settings["repositories"] = json!([c[1]]);
        Ok(())
    });
    steps.step(&format!("{Q} also follows {Q}"), |world, c, _| {
        expect!(c[0] == ID, "only {ID} is faked");
        let fake = state(&mut world.mc);
        fake.following.push(c[1].clone());
        fake.settings["repositories"] = json!(fake.following);
        Ok(())
    });
    steps.step(
        &format!("{Q} has the open issues #(\\d+) {Q} and #(\\d+) {Q}"),
        |world, c, _| {
            expect!(c[0] == REPOSITORY, "only {REPOSITORY} has issues");
            // The first one listed has the newer activity, as GitHub lists them.
            let first = on_github(&mut world.mc, issue(number(&c[1]), &c[2], &["backend"]));
            first["author"] = json!("dana");
            first["updatedAt"] = json!("2026-10-06T09:00:00Z");
            let second = on_github(&mut world.mc, issue(number(&c[3]), &c[4], &["flaky"]));
            second["updatedAt"] = json!("2026-10-05T09:00:00Z");
            Ok(())
        },
    );
    steps.step(
        &format!(
            "{Q} has the open issues #(\\d+) labelled {Q}, #(\\d+) labelled {Q} and #(\\d+) with no priority"
        ),
        |world, c, _| {
            expect!(c[0] == REPOSITORY, "only {REPOSITORY} has issues");
            for (at, (number_at, label)) in [(1, Some(2)), (3, Some(4)), (5, None)]
                .into_iter()
                .enumerate()
            {
                let labels: Vec<&str> = label.map(|i| c[i].as_str()).into_iter().collect();
                let made = on_github(
                    &mut world.mc,
                    issue(number(&c[number_at]), &format!("Issue {}", c[number_at]), &labels),
                );
                made["updatedAt"] = json!(format!("2026-10-0{}T09:00:00Z", 6 - at));
            }
            Ok(())
        },
    );
    steps.step(
        &format!(
            "{Q} has the open issues #(\\d+) and #(\\d+), #(\\d+) opened later and #(\\d+) updated later"
        ),
        |world, c, _| {
            expect!(c[0] == REPOSITORY, "only {REPOSITORY} has issues");
            let opened = on_github(&mut world.mc, issue(number(&c[3]), "Opened later", &[]));
            opened["createdAt"] = json!("2026-10-03T09:00:00Z");
            opened["updatedAt"] = json!("2026-10-04T09:00:00Z");
            let updated = on_github(&mut world.mc, issue(number(&c[4]), "Updated later", &[]));
            updated["createdAt"] = json!("2026-10-01T09:00:00Z");
            updated["updatedAt"] = json!("2026-10-05T09:00:00Z");
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} has the open issue #(\\d+), blocked by #(\\d+), in the milestone {Q}"),
        |world, c, _| {
            expect!(c[0] == REPOSITORY, "only {REPOSITORY} has issues");
            let made = on_github(&mut world.mc, issue(number(&c[1]), "Add limits", &[]));
            made["milestone"] = json!(c[3]);
            made["blockedBy"] = json!([{"repository": REPOSITORY, "number": number(&c[2]),
                                        "title": "Count requests", "state": "OPEN"}]);
            made["body"] = json!("Limits would be nice, once requests are counted.");
            Ok(())
        },
    );
    steps.step(&format!("#(\\d+) {Q} by {Q} says {Q}"), |world, c, _| {
        let made = on_github(&mut world.mc, issue(number(&c[0]), &c[1], &[]));
        made["author"] = json!(c[2]);
        made["body"] = json!(c[3]);
        Ok(())
    });
    steps.step(
        &format!("the issues of {Q} cannot be read"),
        |world, c, _| {
            state(&mut world.mc).unreadable.push(c[0].clone());
            Ok(())
        },
    );
    steps.step(
        "(?:the tracker looks at GitHub|the tracker has looked at GitHub)",
        |world, _, _| look(&mut world.mc),
    );

    steps.step(
        "#(\\d+) and #(\\d+) are listed with their titles, authors and labels",
        |world, c, _| {
            open_view(world, "issues")?;
            let brick = shell(world)?;
            let issues: Vec<Json> = state(&mut world.mc)
                .github
                .get(REPOSITORY)
                .cloned()
                .unwrap_or_default();
            for at in [0, 1] {
                let wanted = number(&c[at]);
                let Some(issue) = issues.iter().find(|each| each["number"] == json!(wanted)) else {
                    fail!("GitHub has no #{wanted}")
                };
                let row = shown_named(world, &row_name(wanted))?;
                let title = format!("#{wanted}  {}", text(&issue["title"]));
                let labels: Vec<String> = issue["labels"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(text)
                    .collect();
                let meta = format!("{} · {}", text(&issue["author"]), labels.join(", "));
                world.wait_for_with(
                    |w| {
                        let drawn = texts(w, brick, row);
                        drawn.contains(&title) && drawn.iter().any(|each| each.starts_with(&meta))
                    },
                    |w| {
                        format!(
                            "#{wanted} to draw {title} and {meta}, not {:?}",
                            texts(w, brick, row)
                        )
                    },
                )?;
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the tracker says {Q} could not be read"),
        |world, c, _| {
            open_page(world)?;
            let brick = shell(world)?;
            let problem = shown_named(world, "issueTrackerProblem")?;
            let wanted = format!("{} could not be read", c[0]);
            world.wait_for_with(
                |w| {
                    brick.flag(w, problem, "visible")
                        && text_of(w, brick, problem, "text").contains(&wanted)
                },
                |w| {
                    format!(
                        "the page to say {wanted}, not {:?}",
                        text_of(w, brick, problem, "text")
                    )
                },
            )
        },
    );

    steps.step("the user asks the plugin to look now", |world, _, _| {
        open_page(world)?;
        let refresh = shown_named(world, "issueTrackerRefresh")?;
        click(world, refresh)
    });
    steps.step("the tracker looks at GitHub again", |world, _, _| {
        asked_once(world, "refresh", json!({}))?;
        world.wait_for_with(
            |w| {
                w.mc.peek::<FakeTracker>()
                    .is_some_and(|fake| fake.looks == 2)
            },
            |_| "the tracker to look again".to_owned(),
        )
    });

    steps.step("the user opens the Issues page", |world, _, _| {
        open_page(world).map(|_| ())
    });
    steps.step("the queue lists (#\\d+(?:, then #\\d+)+)", |world, c, _| {
        let wanted: Vec<i64> = c[0].split(", then ").map(number).collect();
        wait_listed(world, &wanted)
    });
    steps.step(
        "issues of the same priority list newest activity first",
        |world, _, _| {
            // #7 is ranked as #9 is; its newer activity then lists it first.
            let made = on_github(&mut world.mc, issue(7, "Issue #7", &["priority: high"]));
            made["updatedAt"] = json!("2026-10-07T09:00:00Z");
            look(&mut world.mc)?;
            wait_listed(world, &[7, 9, 3])
        },
    );
    steps.step(
        &format!("the user sorts the queue by {Q}"),
        |world, c, _| {
            open_view(world, "issues")?;
            let brick = shell(world)?;
            let combo = shown_named(world, "issueTrackerOrder")?;
            let labels = json::from_value(world.engine(), &brick.read(world, combo, "model"));
            let Some(index) = labels
                .as_array()
                .and_then(|list| list.iter().position(|each| text(each) == c[0]))
            else {
                fail!("the queue cannot be sorted by {}: {}", c[0], show(&labels))
            };
            expect!(
                world
                    .engine()
                    .emit_by_name(combo, "activated", &[Value::Int(index as i32)])
                    .is_ok(),
                "the order cannot be picked"
            );
            world.sync()
        },
    );
    steps.step(
        &format!("the user searches the queue for {Q}"),
        |world, c, _| {
            open_view(world, "issues")?;
            type_into(world, "issueTrackerSearch", &c[0])
        },
    );

    steps.step("the user opens #(\\d+)", |world, c, _| {
        open_issue(world, number(&c[0])).map(|_| ())
    });
    steps.step(
        "they get #(\\d+) with its body, milestone and the issue blocking it",
        |world, c, _| {
            let wanted = number(&c[0]);
            asked_once(
                world,
                "issue",
                json!({"repository": REPOSITORY, "number": wanted}),
            )?;
            let brick = shell(world)?;
            let detail = shown_named(world, "issueTrackerDetail")?;
            let body = shown_named(world, "issueTrackerBody")?;
            world.wait_for_with(
                |w| {
                    let drawn = texts(w, brick, detail);
                    text_of(w, brick, body, "text")
                        == "Limits would be nice, once requests are counted."
                        && drawn.iter().any(|each| each.starts_with(&key(wanted)))
                        && drawn.iter().any(|each| {
                            each.contains("milestone Beta")
                                && each.contains(&format!("blocked by {REPOSITORY}#5"))
                        })
                },
                |w| format!("#{wanted} to open, not {:?}", texts(w, brick, detail)),
            )
        },
    );

    steps.step(
        &format!("the user asks for {Q} to be prioritised"),
        |world, c, _| {
            expect!(c[0] == REPOSITORY, "only {REPOSITORY} is followed");
            open_view(world, "issues")?;
            let prioritise = shown_named(world, "issueTrackerPrioritise")?;
            click(world, prioritise)
        },
    );
    steps.step("the user asks for a follow-up on #(\\d+)", |world, c, _| {
        open_issue(world, number(&c[0]))?;
        let button = shown_named(world, "issueTrackerFollowUp")?;
        click(world, button)
    });
    steps.step(
        "the user asks for #(\\d+) to be summarised",
        |world, c, _| {
            open_issue(world, number(&c[0]))?;
            let button = shown_named(world, "issueTrackerSummarise")?;
            click(world, button)
        },
    );
    steps.step(
        "a (prioritising|follow-up|summarising) run is running in a thread of the configured agent",
        |world, c, _| {
            let action = match c[0].as_str() {
                "prioritising" => "prioritise",
                "follow-up" => "followUp",
                _ => "summarise",
            };
            configured(world, action)
        },
    );
    // What the thread is asked is the MC's to fill in; the page's half is
    // asking for the run on the right repository or issue.
    steps.step(
        &format!("its thread is asked with the queue of {Q} filled in"),
        |world, c, _| asked_once(world, "prioritise", json!({"repository": c[0]})),
    );
    steps.step(
        "its thread is asked with #(\\d+), its body and its reporter filled in",
        |world, c, _| {
            asked_once(
                world,
                "followUp",
                json!({"repository": REPOSITORY, "number": number(&c[0])}),
            )
        },
    );
    steps.step(
        "its thread is asked with #(\\d+) and the other open titles filled in",
        |world, c, _| {
            asked_once(
                world,
                "summarise",
                json!({"repository": REPOSITORY, "number": number(&c[0])}),
            )
        },
    );

    steps.step(
        &format!("a proposed prioritising run with #(\\d+) {Q} and #(\\d+) {Q}"),
        |world, c, _| {
            let (first, second) = (number(&c[0]), number(&c[2]));
            on_github(&mut world.mc, issue(second, "Add limits", &[]));
            on_github(
                &mut world.mc,
                issue(first, "Flaky test", &["priority: low", "backend"]),
            );
            look(&mut world.mc)?;
            let run = start_run(&mut world.mc, "prioritise", None);
            run["status"] = json!("proposed");
            run["summary"] = json!("Ranked.");
            run["report"] = json!({"summary": "Ranked.", "items": [
                {"repository": REPOSITORY, "number": first, "priority": c[1], "reason": "Blocks."},
                {"repository": REPOSITORY, "number": second, "priority": c[3], "reason": "Later."}
            ]});
            publish(&mut world.mc)
        },
    );
    steps.step(
        &format!("a proposed follow-up run on #(\\d+) with the comment {Q}"),
        |world, c, _| proposed_follow_up(world, number(&c[0]), &c[1]),
    );
    steps.step(
        "#(\\d+) is listed with a proposed follow-up",
        |world, c, _| proposed_follow_up(world, number(&c[0]), "Which limits, and per what?"),
    );
    steps.step(
        "the user applies the proposal(?: in the queue)?",
        |world, _, _| {
            let (id, _) = wait_run_says(world, "Waiting for you")?;
            let apply = shown_named(world, &format!("issueTrackerApply:{id}"))?;
            click(world, apply)
        },
    );
    steps.step("the user dismisses the proposal", |world, _, _| {
        let (id, _) = wait_run_says(world, "Waiting for you")?;
        let discard = shown_named(world, &format!("issueTrackerDiscard:{id}"))?;
        click(world, discard)
    });
    steps.step(
        &format!("GitHub is asked to label #(\\d+) {Q} and {Q}"),
        |world, c, _| {
            wait_github(
                world,
                json!({"label": number(&c[0]), "labels": [c[1], c[2]]}),
            )
        },
    );
    steps.step(
        &format!("GitHub is asked to label #(\\d+) {Q}"),
        |world, c, _| wait_github(world, json!({"label": number(&c[0]), "labels": [c[1]]})),
    );
    steps.step(
        &format!("GitHub is asked to comment {Q} on #(\\d+)"),
        |world, c, _| wait_github(world, json!({"comment": number(&c[1]), "body": c[0]})),
    );
    steps.step("the triage run is applied", |world, _, _| {
        wait_run_says(world, "Applied").map(|_| ())
    });
    steps.step("the run is discarded", |world, _, _| {
        wait_run_says(world, "Dismissed").map(|_| ())
    });
    steps.step("GitHub is asked for nothing", |world, _, _| {
        world.sync()?;
        let asked = state(&mut world.mc).asked_github.clone();
        expect!(
            asked.is_empty(),
            "GitHub was asked {}",
            show(&Json::Array(asked))
        );
        Ok(())
    });

    steps.step(
        "triage runs on #(\\d+) that are running, failed, and done with nothing to apply",
        |world, c, _| {
            let issue_number = number(&c[0]);
            on_github(&mut world.mc, issue(issue_number, "Add limits", &[]));
            look(&mut world.mc)?;
            start_run(&mut world.mc, "followUp", Some(issue_number));
            let failed = start_run(&mut world.mc, "summarise", Some(issue_number));
            failed["status"] = json!("failed");
            failed["error"] = json!("The agent finished without reporting.");
            let done = start_run(&mut world.mc, "followUp", Some(issue_number));
            done["status"] = json!("done");
            done["summary"] = json!("Ready to work on.");
            publish(&mut world.mc)
        },
    );
    steps.step(
        "the queue lists each run with how it stands",
        |world, _, _| {
            open_view(world, "proposals")?;
            let brick = shell(world)?;
            for (id, wanted) in [
                ("run-1", "Running"),
                ("run-2", "Failed"),
                ("run-3", "Nothing to apply"),
            ] {
                let row = shown_named(world, &format!("issueTrackerRun:{id}"))?;
                world.wait_for_with(
                    |w| texts(w, brick, row).iter().any(|each| each == wanted),
                    |w| format!("{id} to say {wanted}, not {:?}", texts(w, brick, row)),
                )?;
            }
            let failed = shown_named(world, "issueTrackerRun:run-2")?;
            expect!(
                draws_text(world, failed, "The agent finished without reporting.")?,
                "the failed run does not say why"
            );
            Ok(())
        },
    );
    steps.step(
        "of those only the run with nothing to apply offers anything, to dismiss it",
        |world, _, _| {
            let brick = shell(world)?;
            for id in ["run-1", "run-2", "run-3"] {
                let apply = shown_now(world, brick, &format!("issueTrackerApply:{id}"));
                let dismiss = shown_now(world, brick, &format!("issueTrackerDiscard:{id}"));
                expect!(!apply, "{id} offers to apply");
                expect!(
                    dismiss == (id == "run-3"),
                    "{id} offers to dismiss: {dismiss}"
                );
            }
            Ok(())
        },
    );

    steps.step(
        "another caller takes over applying it as the user applies it",
        |world, _, _| {
            state(&mut world.mc).taken_over = true;
            Ok(())
        },
    );
    steps.step(
        "the user is told it is still being applied",
        |world, _, _| {
            let (id, _) = wait_run_says(world, "Applying…")?;
            let brick = shell(world)?;
            expect!(
                !shown_now(world, brick, &format!("issueTrackerApply:{id}")),
                "a run being applied offers to apply it again"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the other caller's apply fails with {Q}"),
        |world, c, _| {
            let fake = state(&mut world.mc);
            fake.taken_over = false;
            let Some(run) = fake.runs.first_mut() else {
                fail!("no triage run")
            };
            run["status"] = json!("proposed");
            run["error"] = json!(format!(
                "Part of the proposal did not reach GitHub: {}",
                c[0]
            ));
            publish(&mut world.mc)
        },
    );
    steps.step(
        &format!("the user is told applying failed with {Q}"),
        |world, c, _| {
            let wanted = format!("Part of the proposal did not reach GitHub: {}", c[0]);
            let (id, _) = wait_run_says(world, &wanted)?;
            let brick = shell(world)?;
            let apply = format!("issueTrackerApply:{id}");
            world.wait_for_with(
                |w| shown_now(w, brick, &apply),
                |_| "the proposal to be offered again".to_owned(),
            )
        },
    );

    steps.step("the user asks to implement #(\\d+)", |world, c, _| {
        open_issue(world, number(&c[0]))?;
        let button = shown_named(world, "issueTrackerImplement")?;
        click(world, button)
    });
    steps.step(
        &format!("a thread in a new worktree of {Q} starts on #(\\d+)"),
        |world, c, _| {
            expect!(c[0] == "api", "only the project api is on the MC");
            let wanted = number(&c[1]);
            asked_once(
                world,
                "implement",
                json!({"repository": REPOSITORY, "number": wanted}),
            )?;
            wait_implement(world, wanted, "Last implement: running")
        },
    );
    // The prompt is the MC's to fill in; the page's half is asking to
    // implement that issue.
    steps.step(
        "it is asked to open a pull request that closes #(\\d+)",
        |world, c, _| {
            asked_once(
                world,
                "implement",
                json!({"repository": REPOSITORY, "number": number(&c[0])}),
            )
        },
    );
    steps.step(
        "an implementing thread on #(\\d+) whose turn has finished",
        |world, c, _| {
            let issue_number = number(&c[0]);
            on_github(&mut world.mc, issue(issue_number, "Add limits", &[]));
            state(&mut world.mc).threads.insert(
                format!("implement:{}", key(issue_number)),
                json!({"threadId": format!("t-implement-{issue_number}"),
                       "startedAt": 1_791_450_600_000_i64, "status": "completed"}),
            );
            look(&mut world.mc)
        },
    );
    steps.step(
        "#(\\d+) shows its implementing thread done",
        |world, c, _| {
            let wanted = number(&c[0]);
            open_issue(world, wanted)?;
            wait_implement(world, wanted, "Last implement: done")
        },
    );

    steps.step(
        &format!(
            "the user saves the settings with (an empty follow-up prompt|a repository {Q}|no agent for prioritising|looking every (\\d+) minutes)"
        ),
        |world, c, _| {
            let settings = open_settings(world, ID)?;
            let brick = shell(world)?;
            let page = shown_named(world, "issueTrackerSettings")?;
            world.wait_for_with(
                |w| brick.flag(w, page, "loaded"),
                |_| "the settings to be read".to_owned(),
            )?;
            let _ = settings;
            if c[0] != "an empty follow-up prompt" {
                fail!(
                    "the page cannot save {}: it offers only the MC's GitHub repositories, \
                     always names an agent, and looks at most once a minute",
                    c[0]
                );
            }
            // The prompt sits below the fold of the settings page, out of the
            // mouse's reach: it takes the keyboard as a Tab would give it.
            let prompt = shown_named(world, "issueTrackerSetting:followUpPrompt")?;
            expect!(
                world
                    .engine()
                    .invoke_by_name(prompt, "forceActiveFocus", &[])
                    .is_ok(),
                "the prompt cannot take the keyboard"
            );
            let _ = world.engine().invoke_by_name(prompt, "selectAll", &[]);
            brick.press(world, "backspace")?;
            world.wait_for_with(
                |w| text_of(w, brick, prompt, "text").is_empty() && brick.flag(w, page, "dirty"),
                |_| "the prompt to be emptied".to_owned(),
            )?;
            let save = shown_named(world, "issueTrackerSave")?;
            world.wait_for_with(
                |w| brick.flag(w, save, "enabled"),
                |_| "Save to be enabled".to_owned(),
            )?;
            expect!(
                world.engine().emit_by_name(save, "clicked", &[]).is_ok(),
                "Save cannot be pressed"
            );
            world.sync()
        },
    );
    steps.step(&format!("the save is refused, told {Q}"), |world, c, _| {
        let brick = shell(world)?;
        let page = shown_named(world, "issueTrackerSettings")?;
        let refusal = shown_named(world, "issueTrackerRefusal")?;
        let wanted = format!("Not saved: {}", c[0]);
        world.wait_for_with(
            |w| brick.flag(w, refusal, "visible") && text_of(w, brick, refusal, "text") == wanted,
            |w| {
                format!(
                    "the page to say {wanted}, not {:?}",
                    text_of(w, brick, refusal, "text")
                )
            },
        )?;
        // What was refused is still the page's, waiting to be saved.
        let values = json::from_value(world.engine(), &brick.read(world, page, "values"));
        expect!(
            brick.flag(world, page, "dirty") && text(&values["followUpPrompt"]).is_empty(),
            "the refused settings were not kept: {}",
            show(&values)
        );
        Ok(())
    });
}

fn wait_implement(world: &mut World, issue_number: i64, wanted: &str) -> Outcome {
    let brick = shell(world)?;
    let button = shown_named(world, "issueTrackerImplementThread")?;
    let page = shown_named(world, "issueTrackerPage")?;
    world.wait_for_with(
        |w| {
            text_of(w, brick, page, "selected") == key(issue_number)
                && brick.flag(w, button, "visible")
                && text_of(w, brick, button, "text") == wanted
        },
        |w| {
            format!(
                "#{issue_number} to say {wanted}, not {:?}",
                text_of(w, brick, button, "text")
            )
        },
    )
}
