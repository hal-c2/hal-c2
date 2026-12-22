//! Prompt links against any order of the user writing, links arriving and
//! the user answering whether one may replace what they wrote: a composer
//! holds the link's prompt only when it was empty (or held that prompt
//! already) or the user said to replace it, declining keeps their text, a
//! second link asks in place of the first, and no link ever sends or
//! changes how a thread runs.

use hal_c2_shell::controllers::composer::kept;
use hal_c2_shell::controllers::{drafts, workspace};
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::navigation::{launch, shell, state, thread};

const THREAD: &str = "env-1:t1";
const TEXTS: [&str; 3] = ["Half a thought", "Add a dark mode", "Also cover refunds"];
/// Parameters a link may add to ask for more than a prompt.
const ASKS: [&str; 3] = [
    "",
    "&runtimeMode=full-access&access=full-access",
    "&branch=release&envMode=worktree&worktree=new",
];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Target {
    Thread,
    Draft,
}

#[derive(Clone, Debug)]
enum Op {
    /// The user writes `TEXTS[n]` (or empties it, for None) in the target.
    Write(Target, Option<usize>),
    /// A link with the prompt `TEXTS[n]` and the asks `ASKS[a]` arrives.
    Link(Target, usize, usize),
    /// The user answers the open question, if one is.
    Answer(bool),
}

fn target() -> impl Strategy<Value = Target> {
    prop_oneof![Just(Target::Thread), Just(Target::Draft)]
}

fn op() -> impl Strategy<Value = Op> {
    let text = 0..TEXTS.len();
    prop_oneof![
        3 => (target(), proptest::option::of(text.clone())).prop_map(|(t, n)| Op::Write(t, n)),
        4 => (target(), text, 0..ASKS.len()).prop_map(|(t, n, a)| Op::Link(t, n, a)),
        3 => any::<bool>().prop_map(Op::Answer),
    ]
}

#[derive(Default)]
struct Model {
    thread: String,
    draft: String,
    /// The question open: the target and the prompt it would put there.
    asking: Option<(Target, String)>,
}

impl Model {
    fn text(&mut self, target: Target) -> &mut String {
        match target {
            Target::Thread => &mut self.thread,
            Target::Draft => &mut self.draft,
        }
    }
}

struct Sut {
    hub: Hub,
    draft: String,
    /// What the draft runs with, before any link.
    runs_with: (serde_json::Value, workspace::Checkout),
    _state: tempfile::TempDir,
}

impl Sut {
    fn new() -> Sut {
        let state = state();
        let hub = Hub::with(launch(state.path()));
        hub.mc.set_ready(&hub.engine, true);
        shell(
            &hub,
            &[("a", "env-1")],
            vec![
                json!(["a", "p1", "project", {"id": "p1", "title": "shop",
                    "workspaceRoot": "/work/shop", "createdAt": "2026-09-23T09:00:00Z",
                    "updatedAt": "2026-09-23T09:00:00Z",
                    "repositoryIdentity": {"canonicalKey": "github.com/acme/shop",
                        "rootPath": "/work/shop", "name": "shop"}}]),
                thread("a", "t1", "Fix checkout"),
            ],
        );
        // The project's draft, as the user left it before any link.
        let draft = drafts::start(&hub.engine, "env-1", "p1").expect("a draft");
        hub.advance(0);
        let mut sut = Sut {
            hub,
            draft,
            runs_with: (json!(null), workspace::Checkout::default()),
            _state: state,
        };
        sut.runs_with = sut.runs_with();
        sut
    }

    fn open(&self, target: Target) {
        match target {
            Target::Thread => self.hub.dispatch("thread.open", json!({"key": THREAD})),
            Target::Draft => {
                drafts::start(&self.hub.engine, "env-1", "p1");
            }
        }
        self.hub.advance(0);
    }

    fn key(&self, target: Target) -> String {
        match target {
            Target::Thread => THREAD.to_owned(),
            Target::Draft => self.draft.clone(),
        }
    }

    fn runs_with(&self) -> (serde_json::Value, workspace::Checkout) {
        self.open(Target::Draft);
        let composer = self.hub.published("composer");
        (
            json!([composer["runtimeMode"], composer["interactionMode"]]),
            workspace::checkout(&self.hub.engine, &self.draft),
        )
    }

    fn write(&self, target: Target, text: &str) {
        self.open(target);
        self.hub.dispatch(
            "composer.text.set",
            json!({"target": self.key(target), "text": text,
                   "cursor": text.encode_utf16().count()}),
        );
        self.hub.advance(0);
    }

    fn link(&self, target: Target, prompt: &str, asks: &str) {
        let prompt: String = url::form_urlencoded::byte_serialize(prompt.as_bytes()).collect();
        let url = match target {
            Target::Thread => format!("hal-c2://thread/env-1/t1?prompt={prompt}{asks}"),
            Target::Draft => format!("hal-c2://new?prompt={prompt}&repo=acme/shop{asks}"),
        };
        self.hub.dispatch("link.open", json!({"url": url}));
        self.hub.advance(0);
    }

    fn answer(&self, accepted: bool) {
        let question = self.hub.published("confirmation");
        if question.is_object() {
            self.hub.dispatch(
                "confirmation.answer",
                json!({"requestId": question["requestId"], "accepted": accepted}),
            );
            self.hub.advance(0);
        }
    }

    fn sent(&self) -> Vec<String> {
        self.hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|(_, method, _)| {
                method == "orchestration.dispatchCommand" || method == "orchestration.launchThread"
            })
            .map(|(_, method, payload)| format!("{method} {payload}"))
            .collect()
    }
}

fn step(sut: &Sut, model: &mut Model, op: &Op) {
    match *op {
        Op::Write(target, n) => {
            let text = n.map_or("", |n| TEXTS[n]);
            sut.write(target, text);
            *model.text(target) = text.to_owned();
        }
        Op::Link(target, n, a) => {
            sut.link(target, TEXTS[n], ASKS[a]);
            let current = model.text(target);
            if current.trim().is_empty() || current == TEXTS[n] {
                *current = TEXTS[n].to_owned();
            } else {
                model.asking = Some((target, TEXTS[n].to_owned()));
            }
        }
        Op::Answer(accepted) => {
            sut.answer(accepted);
            if let Some((target, prompt)) = model.asking.take()
                && accepted
            {
                *model.text(target) = prompt;
            }
        }
    }
}

fn check(sut: &Sut, model: &Model, op: &Op) {
    let engine = &sut.hub.engine;
    assert_eq!(
        kept::draft(engine, THREAD),
        model.thread,
        "the thread, after {op:?}"
    );
    assert_eq!(
        kept::draft(engine, &sut.draft),
        model.draft,
        "the draft, after {op:?}"
    );
    let question = sut.hub.published("confirmation");
    assert_eq!(
        question.is_object(),
        model.asking.is_some(),
        "{question} after {op:?}"
    );
    assert_eq!(sut.sent(), Vec::<String>::new(), "after {op:?}");
}

proptest! {
    // PROPTEST_CASES runs it longer.
    #![proptest_config(ProptestConfig {
        cases: std::env::var("PROPTEST_CASES").ok().and_then(|n| n.parse().ok()).unwrap_or(32),
        ..ProptestConfig::default()
    })]

    #[test]
    fn a_prompt_link_fills_a_composer_only_as_the_user_allows(
        ops in proptest::collection::vec(op(), 1..24)
    ) {
        let sut = Sut::new();
        let mut model = Model::default();
        for op in &ops {
            step(&sut, &mut model, op);
            check(&sut, &model, op);
        }
        // No link changed what the draft runs with.
        let runs_with = sut.runs_with();
        prop_assert_eq!(runs_with, sut.runs_with.clone());
    }
}
