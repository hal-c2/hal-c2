//! A review's "Linked threads" menu as a state machine over what the user does
//! in it and what the MC answers: switching the pull request reviewed,
//! linking it to or unlinking it from this thread, choosing a thread in the
//! picker, the MC refusing, and the MC's counts arriving late (ported from
//! desktop-qt's tst_PullRequestThreadLinksProp.cpp). One change is sent at a
//! time, a refused one changes nothing but says why, and a count lands only
//! for the pull request it was asked about. The review and the threads' links
//! spell the repository's name in different ways, which changes nothing.

use std::cell::Cell;
use std::collections::{BTreeSet, HashSet};
use std::rc::Rc;

use hal_c2_shell::json::Json;
use hal_c2_shell::mc::{Mc, McError};
use hal_c2_shell::thread_view::pull_request_links::ThreadLinks;
use hal_c2_shell::thread_view::pull_requests::Target;
use ljos::prelude::ObjectId;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const ENV: &str = "env-1";
const AT: &str = "2026-09-01T09:00:00Z";
const THREADS: [&str; 2] = ["t1", "t2"];
const TITLES: [&str; 2] = ["Tax rules", "Other work"];
const QUERIES: [&str; 5] = ["", "tax", "other", "shop", "none"];
const DISPATCH: &str = "orchestration.dispatchCommand";
const LINKED: &str = "pullRequests.linkedThreads";

/// One repository, as an address, the MC and older versions spell it.
const SPELLINGS: [&str; 3] = ["acme/my%20shop", "Acme/My%20Shop", "acme/%6dy%20shop"];

fn url_of(number: i64) -> String {
    format!("https://github.com/acme/my%20shop/pull/{number}")
}

#[derive(Clone, Debug)]
enum Op {
    /// The review shows another pull request, or the same one in or outside the thread.
    Show(i64, bool),
    /// "Link to this thread" / "Unlink from this thread", clicked twice before
    /// the MC answers: only the first is sent.
    ToggleHere,
    /// A thread chosen in the picker; one that links it already is not linked again.
    Choose(usize),
    SetPicker(bool),
    Search(&'static str),
    /// The MC starts or stops refusing links and unlinks ("Thread is archived").
    Refusing(bool),
    /// The MC answers every count asked, oldest or newest first.
    AnswerCounts(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (1i64..3, any::<bool>()).prop_map(|(number, in_thread)| Op::Show(number, in_thread)),
        2 => Just(Op::ToggleHere),
        1 => (0usize..2).prop_map(Op::Choose),
        1 => any::<bool>().prop_map(Op::SetPicker),
        1 => prop::sample::select(QUERIES.to_vec()).prop_map(Op::Search),
        1 => any::<bool>().prop_map(Op::Refusing),
        2 => any::<bool>().prop_map(Op::AnswerCounts),
    ]
}

#[derive(Clone)]
struct Model {
    /// The pull request reviewed (1 or 2, 0 before any) and whether it is shown in t1.
    number: i64,
    in_thread: bool,
    /// Which threads link which pull request.
    links: BTreeSet<(usize, i64)>,
    count: i64,
    picker_open: bool,
    query: String,
    refusing: bool,
    toasts: usize,
    sent: usize,
    /// Each pull request shown in turn; showing the same one again is not a new turn.
    turn: usize,
    /// Counts asked for and not yet answered: the turn asked in, and how many
    /// threads linked its pull request then.
    asked: Vec<(usize, i64)>,
}

impl Model {
    fn new() -> Model {
        Model {
            number: 0,
            in_thread: false,
            links: BTreeSet::new(),
            count: -1,
            picker_open: false,
            query: String::new(),
            refusing: false,
            toasts: 0,
            sent: 0,
            turn: 0,
            asked: Vec::new(),
        }
    }

    fn linking(&self, pr: i64) -> i64 {
        (0..2).filter(|t| self.links.contains(&(*t, pr))).count() as i64
    }

    fn ask(&mut self) {
        self.asked.push((self.turn, self.linking(self.number)));
    }

    /// A change sent for `thread`: refused, or done and counted again.
    fn change(&mut self, thread: usize, link: bool) {
        self.sent += 1;
        if self.refusing {
            self.toasts += 1;
            return;
        }
        if link {
            self.links.insert((thread, self.number));
        } else {
            self.links.remove(&(thread, self.number));
        }
        self.picker_open = false;
        self.query.clear();
        self.ask();
    }

    fn apply(&mut self, op: &Op) {
        match *op {
            Op::Show(number, in_thread) => {
                if number != self.number {
                    self.count = -1;
                    self.picker_open = false;
                    self.query.clear();
                    self.number = number;
                    self.turn += 1;
                    self.ask();
                }
                self.in_thread = in_thread;
            }
            Op::ToggleHere => {
                if self.number == 0 {
                    return;
                }
                if !self.in_thread {
                    if !self.picker_open {
                        self.query.clear();
                    }
                    self.picker_open = true;
                    return;
                }
                let linked = self.links.contains(&(0, self.number));
                self.change(0, !linked);
            }
            Op::Choose(thread) => {
                if self.number > 0 && !self.links.contains(&(thread, self.number)) {
                    self.change(thread, true);
                }
            }
            Op::SetPicker(open) => {
                if self.number > 0 && open != self.picker_open {
                    self.picker_open = open;
                    self.query.clear();
                }
            }
            Op::Search(query) => self.query = query.to_owned(),
            Op::Refusing(refusing) => self.refusing = refusing,
            Op::AnswerCounts(newest_first) => {
                let mut asked = self.asked.clone();
                if newest_first {
                    asked.reverse();
                }
                for (turn, count) in asked {
                    if turn == self.turn {
                        self.count = count;
                    }
                }
                self.asked.clear();
            }
        }
    }
}

struct World {
    hub: Hub,
    links: ObjectId,
    toasts: Rc<Cell<usize>>,
    /// The MC's rows of the threads, by index, and the version of its frames.
    rows: Vec<Json>,
    rev: i64,
    refusing: bool,
    /// Calls already taken in by the MC.
    seen: HashSet<usize>,
    /// The counts asked and held: the call's index, and the threads linking then.
    held: Vec<(usize, i64)>,
}

impl World {
    fn new() -> World {
        let hub = Hub::clustered();
        hub.mc.set_ready(&hub.engine, true);
        let rows = (0..2)
            .map(|i| {
                json!({"id": THREADS[i], "projectId": "p1", "title": TITLES[i],
                    "createdAt": AT, "updatedAt": format!("2026-09-0{}T09:00:00Z", 2 - i),
                    "pullRequests": []})
            })
            .collect::<Vec<_>>();
        let project = json!({"id": "p1", "title": "Shop", "workspaceRoot": "/work/shop",
            "createdAt": AT, "updatedAt": AT, "scripts": []});
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell",
                "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
                    "environment": {"environmentId": ENV, "label": "Here",
                        "capabilities": {"threadPullRequests": true}}}],
                "rows": [["a", "p1", "project", project],
                    ["a", THREADS[0], "thread", rows[0]], ["a", THREADS[1], "thread", rows[1]]]}),
        );
        let toasts = Rc::new(Cell::new(0));
        let counted = toasts.clone();
        let mc: Rc<dyn Mc> = hub.mc.clone();
        let links = ThreadLinks::create(
            &hub.engine,
            None,
            mc,
            move |_, _, _, _| counted.set(counted.get() + 1),
            |_, _| {},
        )
        .expect("the links are made");
        World {
            hub,
            links,
            toasts,
            rows,
            rev: 1,
            refusing: false,
            seen: HashSet::new(),
            held: Vec::new(),
        }
    }

    fn linking(&self, number: i64) -> i64 {
        self.rows
            .iter()
            .filter(|row| {
                row["pullRequests"]
                    .as_array()
                    .is_some_and(|links| links.iter().any(|l| l["number"] == number))
            })
            .count() as i64
    }

    /// The MC's projection of a link or unlink, sent to the shell.
    fn project(&mut self, command: &Json) {
        let thread = THREADS
            .iter()
            .position(|t| command["threadId"] == *t)
            .expect("a known thread");
        let number = command["number"].as_i64().unwrap_or(0);
        let mut kept: Vec<Json> = self.rows[thread]["pullRequests"]
            .as_array()
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .filter(|l| l["number"] != number)
            .collect();
        if command["type"] == "thread.pull-request.link" {
            kept.push(
                json!({"host": "github.com", "repository": SPELLINGS[self.rev as usize % 3], "number": number,
                "url": command["url"], "source": "manual", "linkedAt": "2026-09-23T09:05:00Z"}),
            );
        }
        self.rows[thread]["pullRequests"] = Json::Array(kept);
        self.rev += 1;
        self.hub.mc.frame(
            &self.hub.engine,
            "shell",
            "",
            json!({"t": "shell.rows", "mc": "a", "epoch": "e", "rev": self.rev,
                "rows": [[THREADS[thread], "thread", self.rows[thread]]]}),
        );
    }

    /// The MC takes in what it was sent: each change is projected (or
    /// refused) and answered, and each count asked is counted now and held.
    fn pump(&mut self) {
        loop {
            let next = {
                let calls = self.hub.mc.calls.borrow();
                (0..calls.len()).find(|i| {
                    !self.seen.contains(i)
                        && self.hub.mc.is_pending(*i)
                        && (calls[*i].1 == DISPATCH || calls[*i].1 == LINKED)
                })
            };
            let Some(index) = next else { break };
            self.seen.insert(index);
            let (method, payload) = {
                let calls = self.hub.mc.calls.borrow();
                (calls[index].1.clone(), calls[index].2.clone())
            };
            if method == LINKED {
                let number = payload["number"].as_i64().unwrap_or(0);
                self.held.push((index, self.linking(number)));
            } else if self.refusing {
                self.hub.mc.reply(
                    &self.hub.engine,
                    index,
                    Err(McError::new("Thread is archived")),
                );
            } else {
                self.project(&payload);
                self.hub.mc.reply(&self.hub.engine, index, Ok(json!({})));
            }
        }
    }

    fn step(&mut self, before: &Model, op: &Op) {
        let engine = &self.hub.engine;
        let spelling = SPELLINGS[self.hub.mc.calls.borrow().len() % 3];
        match *op {
            Op::Show(number, in_thread) => ThreadLinks::set_target(
                engine,
                self.links,
                ENV,
                if in_thread { THREADS[0] } else { "" },
                Target {
                    host: "github.com".into(),
                    repository: spelling.into(),
                    number,
                    url: url_of(number),
                },
            ),
            Op::ToggleHere => {
                ThreadLinks::toggle_here(engine, self.links);
                if before.in_thread && before.number > 0 {
                    assert!(ThreadLinks::view(engine, self.links).is_some_and(|v| v.pending));
                    ThreadLinks::toggle_here(engine, self.links);
                }
            }
            Op::Choose(thread) => ThreadLinks::choose(engine, self.links, THREADS[thread]),
            Op::SetPicker(open) => ThreadLinks::set_picker_open(engine, self.links, open),
            Op::Search(query) => ThreadLinks::set_query(engine, self.links, query),
            Op::Refusing(refusing) => self.refusing = refusing,
            Op::AnswerCounts(newest_first) => {
                let mut held = std::mem::take(&mut self.held);
                if newest_first {
                    held.reverse();
                }
                for (index, count) in held {
                    let threads: Vec<Json> =
                        (0..count).map(|i| json!({"id": format!("x{i}")})).collect();
                    self.hub
                        .mc
                        .reply(&self.hub.engine, index, Ok(json!({"threads": threads})));
                }
            }
        }
        self.pump();
    }

    fn check(&self, model: &Model) {
        let view = ThreadLinks::view(&self.hub.engine, self.links).expect("the links are there");
        assert!(!view.pending, "a change is still on its way");
        assert_eq!(view.available, model.number > 0);
        assert_eq!(view.count, model.count);
        assert_eq!(view.picker_open, model.picker_open);
        assert_eq!(view.query, model.query);
        assert_eq!(self.toasts.get(), model.toasts);
        let sent = self
            .hub
            .mc
            .calls
            .borrow()
            .iter()
            .filter(|c| {
                c.1 == DISPATCH
                    && c.2["type"]
                        .as_str()
                        .is_some_and(|t| t.starts_with("thread.pull-request."))
            })
            .count();
        assert_eq!(sent, model.sent);
        assert_eq!(self.held.len(), model.asked.len());
        let here = model.in_thread && model.links.contains(&(0, model.number));
        assert_eq!(view.linked_here, here);
        assert_eq!(
            view.menu_label,
            if here {
                "Unlink from this thread"
            } else if model.in_thread {
                "Link to this thread"
            } else {
                "Link to thread"
            }
        );
        let wanted: Vec<Json> = if model.picker_open {
            (0..2)
                .filter(|i| {
                    format!("{} Shop", TITLES[*i])
                        .to_lowercase()
                        .contains(&model.query)
                })
                .map(|i| {
                    json!({"id": THREADS[i], "title": TITLES[i], "project": "Shop",
                        "linked": model.links.contains(&(i, model.number))})
                })
                .collect()
        } else {
            Vec::new()
        };
        assert_eq!(view.candidates, wanted);
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn one_change_at_a_time_a_refusal_changes_nothing_a_count_lands_only_for_its_pull_request(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let mut world = World::new();
        let mut model = Model::new();
        for op in ops {
            // Counts need an ask to answer; the property skips the rest.
            if matches!(op, Op::AnswerCounts(_)) && model.asked.is_empty() {
                continue;
            }
            let before = model.clone();
            model.apply(&op);
            world.step(&before, &op);
            world.check(&model);
        }
    }
}
