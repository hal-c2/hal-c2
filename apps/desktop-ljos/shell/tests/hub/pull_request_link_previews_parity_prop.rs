//! The hover cards and clicks of pull request links against an MC whose
//! replies to `pullRequests.preview` arrive in any order, or after the thread
//! moved to another environment (ported from desktop-qt's
//! tst_PullRequestLinkPreviewsProp.cpp). Whatever the order: a link has at
//! most one read in flight, a reply from a previous environment changes
//! nothing, a click opens the review only once its pull request was read, the
//! address in the browser when it could not be, and only the latest click acts.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use hal_c2_shell::json::{self, Json};
use hal_c2_shell::mc::{Mc, McError};
use hal_c2_shell::thread_view::pull_request_links::LinkPreviews;
use ljos::prelude::{ObjectId, Value};
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const PULL: &str = "https://github.com/acme/shop/pull/42";
const ISSUE: &str = "https://github.com/acme/shop/issues/7";
const COMMIT: &str = "https://github.com/acme/shop/commit/0a1b2c3";
const LOOKALIKE: &str = "https://github.com.evil.test/acme/shop/pull/42";
const ENVIRONMENTS: [&str; 3] = ["", "env-a", "env-b"];
const PREVIEW: &str = "pullRequests.preview";

fn projects() -> Vec<serde_json::Map<String, Json>> {
    vec![
        json!({"id": "shop", "repositoryIdentity": {"canonicalKey": "github.com/acme/shop"}})
            .as_object()
            .cloned()
            .unwrap(),
    ]
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Read {
    Pending,
    Ready,
    Failed,
}

#[derive(Clone, Debug)]
enum Op {
    Hover(&'static str),
    Follow(&'static str, bool),
    Reply(usize, bool),
    Move(usize),
}

fn op() -> impl Strategy<Value = Op> {
    let hovered = prop::sample::select(vec!["", PULL, ISSUE, COMMIT, LOOKALIKE]);
    let followed = prop::sample::select(vec![PULL, ISSUE, COMMIT, LOOKALIKE]);
    prop_oneof![
        3 => hovered.prop_map(Op::Hover),
        6 => (followed, any::<bool>()).prop_map(|(url, external)| Op::Follow(url, external)),
        6 => (0usize..4, any::<bool>()).prop_map(|(index, ok)| Op::Reply(index, ok)),
        1 => (0usize..3).prop_map(Op::Move),
    ]
}

struct Model {
    environment: usize,
    epoch: u64,
    /// The reads in flight, oldest first: the epoch they were asked in, and the link.
    in_flight: Vec<(u64, &'static str)>,
    reads: HashMap<&'static str, Read>,
    address: &'static str,
    following: &'static str,
    opened: Vec<String>,
}

impl Model {
    fn claims(&self, url: &str) -> bool {
        self.environment != 0 && (url == PULL || url == ISSUE)
    }

    fn key_of(url: &str) -> &'static str {
        if url == PULL {
            "github.com/acme/shop#42"
        } else {
            "github.com/acme/shop#7"
        }
    }

    fn read(&mut self, url: &'static str) {
        if self.reads.get(url).is_some_and(|r| *r != Read::Failed) {
            return;
        }
        self.reads.insert(url, Read::Pending);
        self.in_flight.push((self.epoch, url));
    }

    fn settle(&mut self, url: &'static str) {
        self.following = "";
        self.opened
            .push(if self.reads.get(url) == Some(&Read::Ready) {
                format!("review {}", Self::key_of(url))
            } else {
                format!("browser {url}")
            });
    }

    fn status(&self) -> &'static str {
        if self.address.is_empty() {
            return "";
        }
        match self.reads.get(self.address) {
            None => "",
            Some(Read::Pending) => "loading",
            Some(Read::Ready) => "ready",
            Some(Read::Failed) => "failed",
        }
    }

    fn apply(&mut self, op: &Op) {
        match *op {
            Op::Hover(url) => {
                if self.claims(url) {
                    self.read(url);
                }
                self.address = if self.claims(url) { url } else { "" };
            }
            Op::Follow(url, external) => {
                self.following = "";
                if external {
                    self.opened.push(format!("browser {url}"));
                } else if !self.claims(url) {
                    self.opened.push(format!("ordinary {url}"));
                } else {
                    self.read(url);
                    self.following = url;
                    if self.reads[url] != Read::Pending {
                        self.settle(url);
                    }
                }
            }
            Op::Reply(index, ok) => {
                let (epoch, url) = self.in_flight.remove(index);
                if epoch != self.epoch {
                    return;
                }
                self.reads
                    .insert(url, if ok { Read::Ready } else { Read::Failed });
                if self.following == url {
                    self.settle(url);
                }
            }
            Op::Move(environment) => {
                if environment == self.environment {
                    return;
                }
                self.environment = environment;
                self.epoch += 1;
                self.reads.clear();
                self.address = "";
                self.following = "";
            }
        }
    }
}

struct World {
    hub: Hub,
    previews: ObjectId,
    opened: Rc<RefCell<Vec<String>>>,
}

impl World {
    fn new() -> World {
        let hub = Hub::new();
        let opened = Rc::new(RefCell::new(Vec::new()));
        let record = |what: &'static str| {
            let opened = opened.clone();
            move |_: &ljos::prelude::Engine, url: &str| {
                opened.borrow_mut().push(format!("{what} {url}"))
            }
        };
        let mc: Rc<dyn Mc> = hub.mc.clone();
        let previews = LinkPreviews::create(
            &hub.engine,
            None,
            mc,
            record("review"),
            record("browser"),
            record("ordinary"),
        )
        .expect("the previews are made");
        LinkPreviews::set_context(&hub.engine, previews, ENVIRONMENTS[1], projects());
        World {
            hub,
            previews,
            opened,
        }
    }

    fn text(&self, name: &str) -> String {
        match self.hub.engine.read_by_name(self.previews, name) {
            Value::String(s) => s.as_str().to_owned(),
            _ => String::new(),
        }
    }

    /// The reads the MC has yet to answer: the call's index and link.
    fn in_flight(&self) -> Vec<(usize, &'static str)> {
        let calls = self.hub.mc.calls.borrow();
        (0..calls.len())
            .filter(|&i| calls[i].1 == PREVIEW && self.hub.mc.is_pending(i))
            .map(|i| {
                (
                    i,
                    if calls[i].2["number"] == 42 {
                        PULL
                    } else {
                        ISSUE
                    },
                )
            })
            .collect()
    }

    fn step(&self, op: &Op) {
        let engine = &self.hub.engine;
        match *op {
            Op::Hover(url) => LinkPreviews::hover(engine, self.previews, url),
            Op::Follow(url, external) => LinkPreviews::follow(engine, self.previews, url, external),
            Op::Reply(index, ok) => {
                let (call, url) = self.in_flight()[index];
                let result = if ok {
                    Ok(
                        json!({"repository": "acme/shop", "number": if url == PULL { 42 } else { 7 },
                        "title": "Tax line fix", "state": "open", "author": {"login": "ada"},
                        "createdAt": "2026-11-01T10:00:00Z"}),
                    )
                } else {
                    Err(McError::new("failed"))
                };
                self.hub.mc.reply(engine, call, result);
            }
            Op::Move(environment) => LinkPreviews::set_context(
                engine,
                self.previews,
                ENVIRONMENTS[environment],
                if environment == 0 {
                    Vec::new()
                } else {
                    projects()
                },
            ),
        }
    }

    fn check(&self, model: &Model) {
        assert_eq!(*self.opened.borrow(), model.opened);
        // The same reads in flight, of the same links in the same order: a
        // `Reply(index)` answers the same read on both sides.
        let asked: Vec<&str> = self.in_flight().iter().map(|(_, url)| *url).collect();
        let expected: Vec<&str> = model.in_flight.iter().map(|(_, url)| *url).collect();
        assert_eq!(asked, expected);
        assert_eq!(self.text("address"), model.address);
        assert_eq!(self.text("status"), model.status());
        let card = json::from_value(
            &self.hub.engine,
            &self.hub.engine.read_by_name(self.previews, "card"),
        );
        let has_card = card.as_object().is_some_and(|c| !c.is_empty());
        assert_eq!(self.text("status") == "ready", has_card);
        // At most one read of a link in flight in the current environment.
        let mut current = HashSet::new();
        for (epoch, url) in &model.in_flight {
            if *epoch == model.epoch {
                assert!(current.insert(*url), "{url} is read twice at once");
            }
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn a_link_is_read_once_at_a_time_and_only_the_latest_click_acts_on_what_was_read(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let world = World::new();
        let mut model = Model {
            environment: 1,
            epoch: 0,
            in_flight: Vec::new(),
            reads: HashMap::new(),
            address: "",
            following: "",
            opened: Vec::new(),
        };
        for op in ops {
            // A reply needs a read in flight; the property skips the rest.
            if let Op::Reply(index, _) = op && index >= model.in_flight.len() {
                continue;
            }
            model.apply(&op);
            world.step(&op);
            world.check(&model);
        }
    }
}
