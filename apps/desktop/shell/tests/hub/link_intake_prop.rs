//! The links a launch hands the app (`hal_c2_shell::open_links`, #3400)
//! against any order of their arrival, the MC's first snapshot, the user
//! writing and answering: a link that comes before the snapshot opens
//! nothing until it is in, then every held link opens in the order it came,
//! as one opened later would; none is lost or opened twice, and none ever
//! sends.

use hal_c2_shell::controllers::composer::kept;
use hal_c2_shell::controllers::drafts;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::navigation::{kind, launch, shell, state, thread};

const THREAD: &str = "env-1:t1";
const TEXTS: [&str; 3] = ["Half a thought", "Add a dark mode", "Also cover refunds"];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Target {
    Thread,
    Draft,
}

#[derive(Clone, Debug)]
enum Op {
    /// A launch hands over a link with the prompt `TEXTS[n]`.
    Link(Target, usize),
    /// The MC's first snapshot comes in (once; later, nothing new).
    Sync,
    /// The user writes `TEXTS[n]` (or empties it) in the target, once the
    /// app shows the MC's state.
    Write(Target, Option<usize>),
    /// The user answers the open question, if one is.
    Answer(bool),
}

fn target() -> impl Strategy<Value = Target> {
    prop_oneof![Just(Target::Thread), Just(Target::Draft)]
}

fn op() -> impl Strategy<Value = Op> {
    let text = 0..TEXTS.len();
    prop_oneof![
        4 => (target(), text.clone()).prop_map(|(t, n)| Op::Link(t, n)),
        2 => Just(Op::Sync),
        2 => (target(), proptest::option::of(text)).prop_map(|(t, n)| Op::Write(t, n)),
        2 => any::<bool>().prop_map(Op::Answer),
    ]
}

#[derive(Default)]
struct Model {
    synced: bool,
    /// The links that came before the snapshot, in order.
    held: Vec<(Target, String)>,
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

    /// A link opened (prompt_links_prop's rule): an empty composer, or one
    /// holding the prompt already, takes it; else the user is asked.
    fn open(&mut self, target: Target, prompt: String) {
        let current = self.text(target);
        if current.trim().is_empty() || *current == prompt {
            *current = prompt;
        } else {
            self.asking = Some((target, prompt));
        }
    }
}

struct Sut {
    hub: Hub,
    synced: bool,
    _state: tempfile::TempDir,
}

impl Sut {
    fn new() -> Sut {
        let state = state();
        let hub = Hub::with(launch(state.path()));
        hub.mc.set_ready(&hub.engine, true);
        hub.advance(0);
        Sut {
            hub,
            synced: false,
            _state: state,
        }
    }

    fn sync(&mut self) {
        if self.synced {
            self.hub.advance(0);
            return;
        }
        self.synced = true;
        shell(
            &self.hub,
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
    }

    fn link(&self, target: Target, prompt: &str) {
        let prompt: String = url::form_urlencoded::byte_serialize(prompt.as_bytes()).collect();
        let url = match target {
            Target::Thread => format!("hal-c2://thread/env-1/t1?prompt={prompt}"),
            Target::Draft => format!("hal-c2://new?prompt={prompt}&repo=acme/shop"),
        };
        hal_c2_shell::open_links(&self.hub.engine, vec![url]);
        self.hub.advance(0);
    }

    /// The project's draft, once there is one.
    fn draft(&self) -> Option<String> {
        drafts::all(&self.hub.engine)
            .into_iter()
            .filter(|d| d.environment_id == "env-1" && d.project_id == "p1")
            .map(|d| d.id)
            .next_back()
    }

    fn write(&self, target: Target, text: &str) {
        let key = match target {
            Target::Thread => {
                self.hub.dispatch("thread.open", json!({"key": THREAD}));
                THREAD.to_owned()
            }
            Target::Draft => drafts::start(&self.hub.engine, "env-1", "p1").expect("a draft"),
        };
        self.hub.advance(0);
        self.hub.dispatch(
            "composer.text.set",
            json!({"target": key, "text": text, "cursor": text.encode_utf16().count()}),
        );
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

fn step(sut: &mut Sut, model: &mut Model, op: &Op) {
    match *op {
        Op::Link(target, n) => {
            sut.link(target, TEXTS[n]);
            if model.synced {
                model.open(target, TEXTS[n].to_owned());
            } else {
                model.held.push((target, TEXTS[n].to_owned()));
            }
        }
        Op::Sync => {
            sut.sync();
            if !model.synced {
                model.synced = true;
                for (target, prompt) in std::mem::take(&mut model.held) {
                    model.open(target, prompt);
                }
            }
        }
        Op::Write(target, n) => {
            if model.synced {
                let text = n.map_or("", |n| TEXTS[n]);
                sut.write(target, text);
                *model.text(target) = text.to_owned();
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
    if !model.synced {
        // Held: the app has nothing to open a link in yet, and opens none.
        assert!(
            !hal_c2_shell::active(engine),
            "active before the snapshot, after {op:?}"
        );
        let shown = kind(&sut.hub);
        assert!(
            shown != "draft" && shown != "thread",
            "a link opened a {shown} before the snapshot, after {op:?}"
        );
    }
    assert_eq!(
        kept::draft(engine, THREAD),
        model.thread,
        "the thread, after {op:?}"
    );
    let draft = sut
        .draft()
        .map(|id| kept::draft(engine, &id))
        .unwrap_or_default();
    assert_eq!(draft, model.draft, "the draft, after {op:?}");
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
    fn a_launch_link_waits_for_the_first_snapshot_and_opens_once(
        ops in proptest::collection::vec(op(), 1..24)
    ) {
        let mut sut = Sut::new();
        let mut model = Model::default();
        for op in &ops {
            step(&mut sut, &mut model, op);
            check(&sut, &model, op);
        }
    }
}
