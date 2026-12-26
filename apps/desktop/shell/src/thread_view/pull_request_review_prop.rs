//! What [`Review`] shows of a pull request, over any order of refreshes,
//! answers and failures, the environment going offline and coming back, and
//! the user turning to another pull request: once its detail or its code was
//! read it stays shown, whole and never another pull request's, until a newer
//! read replaces it, and a read that failed since says why.

use proptest::prelude::*;
use serde_json::json;

use super::{Effect, Review, Then};

#[derive(Clone, Debug)]
enum Step {
    /// Turns to pull request `n`, or stays on it.
    Open(i64),
    Reload,
    Online(bool),
    /// Answers one of the reads out, any of them: a code read `more` with
    /// another slice to come.
    Answer {
        pick: prop::sample::Index,
        ok: bool,
        more: bool,
    },
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        1 => (1..3i64).prop_map(Step::Open),
        2 => Just(Step::Reload),
        1 => any::<bool>().prop_map(Step::Online),
        8 => (any::<prop::sample::Index>(), any::<bool>(), any::<bool>())
            .prop_map(|(pick, ok, more)| Step::Answer { pick, ok, more }),
    ]
}

/// A detail or code read out: its pull request and which load asked it.
struct Out {
    number: i64,
    load: usize,
    then: Then,
}

/// What is known of the detail, or of the code, of the pull request shown.
#[derive(Default)]
struct Held {
    /// The read shown, whole.
    shown: Option<String>,
    /// Why the last read failed.
    failed: String,
}

#[derive(Default)]
struct Model {
    number: i64,
    load: usize,
    answers: usize,
    out: Vec<Out>,
    detail: Held,
    code: Held,
    /// The code on screen, whole or not.
    patch: String,
    /// The slices read so far, and which load is reading them.
    slices: (usize, Vec<String>),
}

impl Model {
    fn collect(&mut self, review: &mut Review) {
        for effect in review.take_effects() {
            let then = match effect {
                Effect::Call { then, .. } if matches!(then, Then::Detail { .. }) => {
                    self.load += 1;
                    then
                }
                Effect::Post { then, .. } => then,
                Effect::Patch(patch) => {
                    self.patch = patch;
                    continue;
                }
                Effect::Clear => {
                    self.patch.clear();
                    continue;
                }
                _ => continue,
            };
            self.out.push(Out {
                number: self.number,
                load: self.load,
                then,
            });
        }
    }

    fn step(&mut self, review: &mut Review, step: &Step) {
        match step {
            Step::Open(number) => {
                if *number != self.number {
                    // Ends the reads out, even offline where none follows.
                    self.load += 1;
                    self.detail = Held::default();
                    self.code = Held::default();
                }
                self.number = *number;
                review.set_pull_request("env-a", "p1", "gitlab.com", "acme/app", *number);
            }
            Step::Reload => review.reload(),
            Step::Online(online) => review.set_online(*online),
            Step::Answer { pick, ok, more } => {
                if self.out.is_empty() {
                    return;
                }
                let out = self.out.remove(pick.index(self.out.len()));
                self.answers += 1;
                let current = out.number == self.number && out.load == self.load;
                let said = format!("#{} read {}", out.number, self.answers);
                let why = format!("limited {}", self.answers);
                let is_code = matches!(out.then, Then::Code { .. });
                let answer = match (ok, is_code) {
                    (false, _) => Err(why.clone()),
                    (true, false) => Ok(json!({"title": said, "state": "open"})),
                    (true, true) => {
                        Ok(json!({"patch": said, "nextCursor": if *more { "next" } else { "" }}))
                    }
                };
                review.answer(out.then, answer);
                if current {
                    self.answered(is_code, *ok, *more, said, why);
                }
            }
        }
        self.collect(review);
    }

    fn answered(&mut self, is_code: bool, ok: bool, more: bool, said: String, why: String) {
        let held = if is_code {
            &mut self.code
        } else {
            &mut self.detail
        };
        if !ok {
            held.failed = why;
            return;
        }
        let mut read = said;
        if is_code {
            if self.slices.0 != self.load {
                self.slices = (self.load, Vec::new());
            }
            self.slices.1.push(read);
            // Code on screen, and why it is not newer, stay until the last slice.
            if more {
                return;
            }
            read = self.slices.1.join("\n");
        }
        held.failed.clear();
        held.shown = Some(read);
    }

    fn check(&self, review: &Review) -> Result<(), TestCaseError> {
        for (what, held, status, message) in [
            ("detail", &self.detail, review.status(), review.message()),
            (
                "code",
                &self.code,
                review.code_status(),
                review.code_message(),
            ),
        ] {
            prop_assert_eq!(
                held.shown.is_some(),
                status == "ready",
                "the {} is {}: {:?}",
                what,
                status,
                &held.shown
            );
            if status == "ready" || status == "error" {
                prop_assert_eq!(message, &held.failed, "why the {} is not newer", what);
            }
        }
        if let Some(title) = &self.detail.shown {
            prop_assert_eq!(review.detail()["title"].as_str(), Some(title.as_str()));
        }
        if let Some(code) = &self.code.shown {
            prop_assert_eq!(code, &self.patch, "the code read before stays");
            let own = format!("#{} ", self.number);
            prop_assert!(code.starts_with(&own), "another pull request's code");
        }
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    #[test]
    fn what_was_read_stays_until_a_newer_read(steps in prop::collection::vec(step(), 1..40)) {
        let mut review = Review::new();
        let mut model = Model { number: 1, ..Model::default() };
        review.set_online(true);
        review.set_active(true);
        review.set_pull_request("env-a", "p1", "gitlab.com", "acme/app", 1);
        model.collect(&mut review);
        for step in &steps {
            model.step(&mut review, step);
            model.check(&review)?;
        }
    }
}
