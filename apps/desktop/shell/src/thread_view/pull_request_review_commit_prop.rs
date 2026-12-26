//! Which commit [`Review`] says a merge, a review and a viewed mark are of,
//! over any order of pushes, reads, presses and failures, against an MC that
//! keeps what it reads: never one newer than what is on screen, never two
//! changes at once, and what a refusal leaves behind is a pull request read
//! again, which the next press is then of.

use std::collections::BTreeSet;

use proptest::prelude::*;
use serde_json::json;

use super::{Effect, Json, Review, Then};

const FILES: [&str; 2] = ["a.rs", "b.rs"];
const MOVED: &str = "There are new commits since you read this.";

#[derive(Clone, Debug)]
enum Step {
    /// The author pushes a commit, which changes every file.
    Push,
    /// The MC forgets what it kept: its time is up.
    Expire,
    Reload,
    Tick(usize, bool),
    Merge,
    Review,
    /// The MC works out one of the answers it owes, or cannot.
    Serve {
        pick: prop::sample::Index,
        fails: bool,
        more: bool,
    },
    /// One of the answers worked out arrives, any of them.
    Deliver(prop::sample::Index),
}

fn step() -> impl Strategy<Value = Step> {
    let pick = any::<prop::sample::Index>;
    prop_oneof![
        2 => Just(Step::Push),
        1 => Just(Step::Expire),
        1 => Just(Step::Reload),
        2 => (0..FILES.len(), any::<bool>()).prop_map(|(file, on)| Step::Tick(file, on)),
        2 => Just(Step::Merge),
        2 => Just(Step::Review),
        8 => (pick(), prop::bool::weighted(0.15), prop::bool::weighted(0.3))
            .prop_map(|(pick, fails, more)| Step::Serve { pick, fails, more }),
        8 => pick().prop_map(Step::Deliver),
    ]
}

/// What the review asked: its answer once the MC worked it out.
struct Out {
    method: String,
    payload: Json,
    then: Then,
    answer: Option<Result<Json, String>>,
}

fn sha(commit: usize) -> String {
    format!("{commit:040x}")
}

fn commit_of(sha: &Json) -> Option<usize> {
    usize::from_str_radix(sha.as_str()?, 16).ok()
}

/// The commits a text of `at N` lines was read at.
fn commits(text: &str) -> Vec<usize> {
    text.lines()
        .map(|line| line.trim_start_matches("at ").parse().expect("a commit"))
        .collect()
}

#[derive(Default)]
struct World {
    /// The host's head, and the files it holds viewed at it.
    head: usize,
    viewed: BTreeSet<String>,
    /// What the MC keeps: the detail's commit and the first slice's.
    kept_detail: Option<usize>,
    kept_diff: Option<usize>,
    out: Vec<Out>,
    /// The code on screen.
    patch: String,
    /// Code was put up that was asked before any detail came in, so nothing
    /// says what commit it is of.
    unknown: bool,
    /// What the pull request must be read at, after the last refusal: none
    /// where a read since could not be made.
    moved_to: usize,
    /// What was said to be posted since the last answer.
    posted: Vec<String>,
}

impl World {
    /// The detail's commit on screen.
    fn detail(review: &Review) -> Option<usize> {
        Some(commits(review.detail()["title"].as_str()?)[0])
    }

    fn collect(&mut self, review: &mut Review) -> Result<(), TestCaseError> {
        for effect in review.take_effects() {
            let (method, payload, then) = match effect {
                Effect::Call {
                    method,
                    payload,
                    then,
                    ..
                } => (method.to_owned(), payload, then),
                Effect::Post { path, body, then } => {
                    if self.patch.is_empty() {
                        self.unknown = World::detail(review).is_none();
                    }
                    (path.to_owned(), body, then)
                }
                Effect::Patch(patch) => {
                    self.patch = patch;
                    continue;
                }
                Effect::Posted { body, .. } => {
                    self.posted.push(body);
                    continue;
                }
                _ => continue,
            };
            self.named(review, &method, &payload)?;
            self.out.push(Out {
                method,
                payload,
                then,
                answer: None,
            });
        }
        let changing = self
            .out
            .iter()
            .filter(|out| matches!(out.then, Then::Change { .. }))
            .count();
        prop_assert!(changing <= 1, "a change was sent while one was on its way");
        prop_assert_eq!(review.busy(), changing == 1);
        Ok(())
    }

    /// A press names a commit no newer than anything on screen it is of.
    fn named(&self, review: &Review, method: &str, payload: &Json) -> Result<(), TestCaseError> {
        let (field, by_detail) = match method {
            "pullRequests.runAction" => ("expectedHeadSha", true),
            "pullRequests.submitReview" => ("commitId", true),
            "pullRequests.setFilesViewed" => ("expectedHeadSha", false),
            _ => return Ok(()),
        };
        let named = commit_of(&payload[field]);
        let detail = World::detail(review);
        prop_assert_eq!(named.is_some(), detail.is_some(), "{} names one", method);
        let mut shown = Vec::new();
        if !self.unknown {
            shown.extend(commits(&self.patch));
        }
        if by_detail || shown.is_empty() {
            shown.extend(detail);
        }
        if let (Some(named), Some(oldest)) = (named, shown.iter().min()) {
            prop_assert!(
                named <= *oldest,
                "{} names {}, on screen is {:?}",
                method,
                named,
                shown
            );
        }
        Ok(())
    }

    fn forget(&mut self) {
        self.kept_detail = None;
        self.kept_diff = None;
    }

    fn serve(&mut self, index: usize, fails: bool, more: bool) {
        let head = self.head;
        let (method, payload) = {
            let out = &self.out[index];
            (out.method.clone(), out.payload.clone())
        };
        let change = matches!(self.out[index].then, Then::Change { .. });
        let answer = if fails {
            Err("no answer".to_owned())
        } else {
            match method.as_str() {
                "pullRequests.detail" => {
                    let commit = *self.kept_detail.get_or_insert_with(|| {
                        self.kept_diff = self.kept_diff.filter(|kept| *kept == head);
                        head
                    });
                    Ok(json!({
                        "title": format!("at {commit}"),
                        "headSha": sha(commit),
                        "state": "open",
                        "capabilities": {"actions": ["merge"], "mergeMethods": ["squash"]},
                    }))
                }
                "/api/pull-requests/diff" => {
                    let commit = *self.kept_diff.get_or_insert(head);
                    let next = if more { "next" } else { "" };
                    Ok(json!({"patch": format!("at {commit}\n"), "nextCursor": next}))
                }
                "pullRequests.filesViewed" => {
                    let files: Vec<Json> = self
                        .viewed
                        .iter()
                        .map(|path| json!({"path": path, "state": "viewed"}))
                        .collect();
                    Ok(json!({"files": files}))
                }
                "pullRequests.setFilesViewed" => {
                    let file = &payload["files"][0];
                    let path = file["path"].as_str().expect("a path").to_owned();
                    if file["viewed"] == false {
                        self.viewed.remove(&path);
                        Ok(json!({}))
                    } else if commit_of(&payload["expectedHeadSha"]).is_some_and(|c| c != head) {
                        Err(MOVED.to_owned())
                    } else {
                        self.viewed.insert(path);
                        Ok(json!({}))
                    }
                }
                "pullRequests.runAction" | "pullRequests.submitReview"
                    if [&payload["expectedHeadSha"], &payload["commitId"]]
                        .into_iter()
                        .find_map(commit_of)
                        .is_some_and(|c| c != head) =>
                {
                    Err(MOVED.to_owned())
                }
                "pullRequests.invalidate" => {
                    self.forget();
                    Ok(Json::Null)
                }
                _ => Ok(json!({})),
            }
        };
        if change {
            self.forget();
        }
        if answer == Err(MOVED.to_owned()) {
            self.moved_to = head;
        } else if fails && !change && method != "pullRequests.setFilesViewed" {
            self.moved_to = 0;
        }
        self.out[index].answer = Some(answer);
    }

    fn deliver(&mut self, review: &mut Review, index: usize) -> Result<(), TestCaseError> {
        let out = self.out.remove(index);
        let answer = out.answer.expect("worked out");
        let refused = answer.as_ref().err().cloned();
        let review_sent = out.method == "pullRequests.submitReview";
        let change = matches!(out.then, Then::Change { .. });
        review.answer(out.then, answer);
        if let (true, Some(why)) = (change, &refused) {
            prop_assert_eq!(review.problem(), why, "why it was refused shows");
        }
        self.posted.clear();
        self.collect(review)?;
        // What was written is given up when the host has it, and only then.
        let landed = review_sent && refused.is_none();
        prop_assert_eq!(self.posted.len(), usize::from(landed));
        if review_sent {
            prop_assert_eq!(review.verdict().is_empty(), landed);
        }
        Ok(())
    }

    fn step(&mut self, review: &mut Review, step: &Step) -> Result<(), TestCaseError> {
        match step {
            Step::Push => {
                self.head += 1;
                self.viewed.clear();
            }
            Step::Expire => self.forget(),
            Step::Reload => review.reload(),
            Step::Tick(file, viewed) => {
                review.set_viewed(FILES[*file], *viewed);
                prop_assert_eq!(review.is_viewed(FILES[*file]), *viewed, "shown at once");
            }
            Step::Merge => {
                review.merge("");
            }
            Step::Review => {
                review.submit_review("approve", "Fine");
            }
            Step::Serve { pick, fails, more } => {
                let owed: Vec<usize> = (0..self.out.len())
                    .filter(|i| self.out[*i].answer.is_none())
                    .collect();
                if !owed.is_empty() {
                    self.serve(*pick.get(&owed), *fails, *more);
                }
            }
            Step::Deliver(pick) => {
                let ready: Vec<usize> = (0..self.out.len())
                    .filter(|i| self.out[*i].answer.is_some())
                    .collect();
                if !ready.is_empty() {
                    return self.deliver(review, *pick.get(&ready));
                }
            }
        }
        self.collect(review)
    }

    /// Everything out is answered, and what that asks, with nothing failing.
    fn settle(&mut self, review: &mut Review) -> Result<(), TestCaseError> {
        for _ in 0..200 {
            if self.out.is_empty() {
                return Ok(());
            }
            if self.out[0].answer.is_none() {
                self.serve(0, false, false);
            }
            self.deliver(review, 0)?;
        }
        Err(TestCaseError::fail("the reads never end"))
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(1024))]

    #[test]
    fn a_press_is_of_the_commit_on_screen(steps in prop::collection::vec(step(), 1..60)) {
        let mut review = Review::new();
        let mut world = World { head: 1, ..World::default() };
        review.set_online(true);
        review.set_active(true);
        review.set_pull_request("env-a", "p1", "github.com", "acme/app", 7);
        world.collect(&mut review)?;
        for step in &steps {
            world.step(&mut review, step)?;
        }

        // A refusal for new commits has them read, code and all, unasked.
        world.settle(&mut review)?;
        if world.moved_to > 0 {
            prop_assert!(World::detail(&review) >= Some(world.moved_to), "the detail is read again");
            prop_assert!(
                commits(&world.patch).iter().all(|c| *c >= world.moved_to),
                "the code is read again: {:?}, moved to {}", &world.patch, world.moved_to
            );
        }

        // Read again, it is whole and of the head, and so is a merge.
        world.forget();
        review.reload();
        world.collect(&mut review)?;
        world.settle(&mut review)?;
        prop_assert_eq!(World::detail(&review), Some(world.head));
        prop_assert_eq!(commits(&world.patch), vec![world.head]);
        for file in FILES {
            prop_assert_eq!(review.is_viewed(file), world.viewed.contains(file), "{} viewed", file);
        }
        prop_assert!(review.merge(""));
        world.collect(&mut review)?;
        prop_assert_eq!(commit_of(&world.out[0].payload["expectedHeadSha"]), Some(world.head));
    }
}
