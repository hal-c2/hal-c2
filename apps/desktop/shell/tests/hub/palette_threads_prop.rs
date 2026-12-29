//! The palette's thread search as a state machine: two machines with the
//! same project and thread ids, searches answered late, out of order or not
//! at all, machines dropping out and coming back, and threads renamed, put
//! away or deleted while it is open. Every match is listed once, those by
//! messages below the others; no answer and no machine moves a row or the
//! highlight; and a project opens at its latest thread in play.

use std::collections::{BTreeMap, BTreeSet};

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::drafts;
use hal_c2_shell::controllers::palette::{Palette, SEARCH_DELAY_MS};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
use ljos::prelude::Value;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::palette::{AT, invoke, object, prop, prop_text, role, type_query};

const MESSAGES: &str = "orchestration.searchThreads";
/// Each machine's name, environment and the title of its project "p1".
const MACHINES: [(&str, &str, &str); 2] = [("a", "env-1", "Shop"), ("b", "env-2", "Blog")];
const THREADS: [&str; 3] = ["one", "two", "six"];
// Few words, mostly said rather than in a title: what the messages alone
// find, on both machines, is what late answers can move.
const TITLES: [&str; 4] = ["Tidy", "Notes", "Cart", "Zebra"];
const BRANCHES: [&str; 3] = ["main", "zebra", "t3-abcd1234"];
const SAID: [&str; 4] = ["zebra stripes", "zebra and cart", "the cart", "nothing yet"];
const QUERIES: [&str; 5] = ["zebra", "cart", "zebra cart", "shop zebra", "t3-ab"];
const TYPED: [&str; 5] = ["", "zebra", "cart", "t3-ab", "zeb"];

#[derive(Clone, Copy, Debug, PartialEq)]
enum Shelf {
    Active,
    Settled,
    Snoozed,
    Archived,
}

#[derive(Clone, Debug)]
enum Op {
    Show,
    Dismiss,
    /// Types it and waits for its search to go out.
    Search(&'static str),
    Type(&'static str),
    /// Typing pauses: the search waiting goes out.
    Pause,
    /// One of the searches on its way is answered, or fails.
    Answer {
        pick: usize,
        ok: bool,
    },
    Drop(usize),
    Back(usize),
    /// Drops out and comes back.
    Bounce(usize),
    Move(i32),
    /// The user writes in a thread, which may be new, renamed or on another
    /// branch by then.
    Write {
        machine: usize,
        thread: usize,
        title: &'static str,
        branch: &'static str,
        said: &'static str,
    },
    Park {
        machine: usize,
        thread: usize,
        shelf: Shelf,
    },
    Delete {
        machine: usize,
        thread: usize,
    },
    /// Chooses the machine's project.
    Project(usize),
}

/// What a thread is called, its branch and what was said in it.
fn words() -> impl Strategy<Value = (&'static str, &'static str, &'static str)> {
    (
        proptest::sample::select(&TITLES[..]),
        proptest::sample::select(&BRANCHES[..]),
        proptest::sample::select(&SAID[..]),
    )
}

/// The weights are measured: with them each way the search can go wrong
/// shows in at least one case of twenty.
fn op() -> impl Strategy<Value = Op> {
    let machine = || 0..MACHINES.len();
    let place = || (0..MACHINES.len(), 0..THREADS.len());
    let shelf = prop_oneof![
        Just(Shelf::Active),
        Just(Shelf::Settled),
        Just(Shelf::Snoozed),
        Just(Shelf::Archived)
    ];
    prop_oneof![
        1 => Just(Op::Dismiss),
        3 => proptest::sample::select(&QUERIES[..]).prop_map(Op::Search),
        2 => proptest::sample::select(&TYPED[..]).prop_map(Op::Type),
        2 => Just(Op::Pause),
        16 => (any::<usize>(), proptest::bool::weighted(0.8))
            .prop_map(|(pick, ok)| Op::Answer { pick, ok }),
        1 => machine().prop_map(Op::Drop),
        2 => machine().prop_map(Op::Back),
        5 => machine().prop_map(Op::Bounce),
        2 => (-2i32..3).prop_map(Op::Move),
        6 => (place(), words()).prop_map(|((machine, thread), (title, branch, said))| {
            Op::Write { machine, thread, title, branch, said }
        }),
        2 => (place(), shelf)
            .prop_map(|((machine, thread), shelf)| Op::Park { machine, thread, shelf }),
        1 => place().prop_map(|(machine, thread)| Op::Delete { machine, thread }),
        1 => machine().prop_map(Op::Project),
    ]
}

#[derive(Clone, Debug)]
struct Thread {
    title: &'static str,
    branch: &'static str,
    said: &'static str,
    shelf: Shelf,
    /// The minute the user last wrote in it.
    written: usize,
}

impl Thread {
    /// Whether a word of a query is in the thread's branch, a temporary one
    /// by its hex.
    fn on_branch(&self, word: &str) -> bool {
        match self.branch.strip_prefix("t3-") {
            Some(hex) => {
                let word = word.strip_prefix("t3-").unwrap_or(word);
                !word.is_empty() && hex.starts_with(word)
            }
            None => self.branch.contains(word),
        }
    }
}

/// A search on its way: its call, whom it asked, and on which connection.
#[derive(Clone, Debug)]
struct Ask {
    call: usize,
    machine: usize,
    search: usize,
    connection: usize,
    query: String,
}

/// What the palette should show and ask for.
#[derive(Default)]
struct Model {
    /// By machine and thread.
    threads: BTreeMap<(usize, usize), Thread>,
    minute: usize,
    open: bool,
    query: String,
    /// A search waits for typing to pause; which search is the newest.
    waiting: bool,
    search: usize,
    /// The query the matches in messages are for, and those threads in the
    /// order they were found.
    searched: String,
    matches: Vec<(usize, usize)>,
    asks: Vec<Ask>,
    failed: BTreeSet<usize>,
    offline: BTreeSet<usize>,
    connection: [usize; 2],
    /// What each machine found last, and for what.
    kept: BTreeMap<usize, (String, Vec<(usize, usize)>)>,
}

impl Model {
    fn words(&self) -> Vec<&str> {
        self.query.split_whitespace().collect()
    }

    /// Whether the query lists the thread by what it is, not what was said.
    fn names(&self, at: (usize, usize)) -> bool {
        let thread = &self.threads[&at];
        // An archived one is found by its pull requests, and has none.
        thread.shelf != Shelf::Archived
            && self.words().iter().all(|word| {
                let project = MACHINES[at.0].2.to_lowercase();
                thread.title.to_lowercase().contains(word)
                    || project.contains(word)
                    || THREADS[at.1].contains(word)
                    || thread.on_branch(word)
            })
    }

    /// Why a listed thread is, when its title does not say.
    fn reason(&self, at: (usize, usize)) -> String {
        let thread = &self.threads[&at];
        let title = thread.title.to_lowercase();
        let by_branch = |word: &&str| !title.contains(*word) && thread.on_branch(word);
        if self.names(at) && self.words().iter().any(by_branch) {
            format!("Branch: {}", thread.branch)
        } else {
            String::new()
        }
    }

    /// The threads listed below those the query names, in order.
    fn said(&self) -> Vec<(usize, usize)> {
        if self.query.is_empty() || self.searched != self.query {
            return Vec::new();
        }
        let listed = |at: &(usize, usize)| {
            let thread = self.threads.get(at);
            thread.is_some_and(|t| t.shelf != Shelf::Archived) && !self.names(*at)
        };
        self.matches.iter().copied().filter(listed).collect()
    }

    fn add_found(&mut self, found: &[(usize, usize)]) {
        for at in found {
            if !self.matches.contains(at) {
                self.matches.push(*at);
            }
        }
    }

    fn forget_search(&mut self) {
        self.waiting = false;
        self.search += 1;
        self.searched.clear();
        self.matches.clear();
        self.failed.clear();
    }

    /// Where choosing the machine's project goes: a thread, or its draft.
    fn opens(&self, machine: usize) -> Option<usize> {
        let mut own: Vec<_> = self
            .threads
            .iter()
            .filter(|((on, _), t)| *on == machine && t.shelf == Shelf::Active)
            .map(|((_, thread), t)| (t.written, *thread))
            .collect();
        own.sort_unstable();
        own.last().map(|(_, thread)| *thread)
    }
}

fn key(at: (usize, usize)) -> String {
    format!("{}:{}", MACHINES[at.0].1, THREADS[at.1])
}

/// What a machine finds for `query`, newest first as the MC lists it.
fn finds(model: &Model, machine: usize, query: &str) -> Vec<(usize, usize)> {
    let mut found: Vec<_> = model
        .threads
        .iter()
        .filter(|((on, _), t)| {
            *on == machine
                && t.shelf != Shelf::Archived
                && query.split_whitespace().all(|word| t.said.contains(word))
        })
        .map(|(at, t)| (std::cmp::Reverse(t.written), *at))
        .collect();
    found.sort_unstable();
    found.into_iter().map(|(_, at)| at).collect()
}

#[derive(Clone, Debug, PartialEq)]
struct Row {
    kind: String,
    id: String,
}

struct World {
    hub: Hub,
    _dir: tempfile::TempDir,
    model: Model,
    /// The calls to the MC already in the model.
    seen: usize,
}

impl World {
    fn new() -> World {
        let dir = tempfile::tempdir().expect("a cache directory");
        let hub = Hub::with(Launch {
            mc_origin: Some("http://127.0.0.1:1".into()),
            cache_dir: Some(dir.path().to_owned()),
            ..Launch::default()
        });
        hub.mc.set_ready(&hub.engine, true);
        let member = |(mc, environment, _): &(&str, &str, &str)| {
            json!({"mc": mc, "online": true, "epoch": "e", "rev": 1,
                "environment": {"environmentId": environment, "label": environment,
                    "capabilities": {"threadSettlement": true, "threadSnooze": true}}})
        };
        let project = |(mc, _, title): &(&str, &str, &str)| {
            json!([mc, "p1", "project", {"id": "p1", "title": title,
                "workspaceRoot": format!("/work/{title}"), "createdAt": AT, "updatedAt": AT}])
        };
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": MACHINES.iter().map(member).collect::<Vec<_>>(),
                "rows": MACHINES.iter().map(project).collect::<Vec<_>>()}),
        );
        World {
            hub,
            _dir: dir,
            model: Model::default(),
            seen: 0,
        }
    }

    fn send(&self, at: (usize, usize)) {
        let id = THREADS[at.1];
        let row = self.model.threads.get(&at).map_or(json!({}), |t| {
            let mut row = json!({"id": id, "projectId": "p1", "title": t.title,
                "branch": t.branch, "createdAt": AT, "updatedAt": AT,
                "latestUserMessageAt": format!("2026-09-23T10:{:02}:00Z", t.written)});
            match t.shelf {
                Shelf::Active => {}
                Shelf::Settled => row["settledOverride"] = json!("settled"),
                Shelf::Snoozed => {
                    row["snoozedUntil"] = json!("2099-01-01T00:00:00Z");
                    row["snoozedAt"] = json!(AT);
                }
                Shelf::Archived => row["archivedAt"] = json!(AT),
            }
            row
        });
        let frame = json!({"t": "shell.rows", "mc": MACHINES[at.0].0,
            "rows": [[id, "thread", row]]});
        self.hub.mc.frame(&self.hub.engine, "shell", "", frame);
    }

    fn online(&self, machine: usize, online: bool) {
        let frame = json!({"t": "shell.mc", "mc": MACHINES[machine].0, "online": online});
        self.hub.mc.frame(&self.hub.engine, "shell", "", frame);
        self.hub.advance(0);
    }

    fn rows(&self) -> Vec<Row> {
        self.hub.with_controller::<Palette, _>(|c, _| {
            (0..c.count())
                .map(|row| Row {
                    kind: c.kind_at(row),
                    id: c.id_at(row),
                })
                .collect()
        })
    }

    fn highlighted(&self) -> i64 {
        prop(&self.hub, "highlighted").to_number() as i64
    }

    /// Takes the searches that went out since into the model: exactly one to
    /// each of `machines`.
    fn asked(&mut self, machines: &[usize]) {
        let calls = self.hub.mc.calls.borrow().clone();
        let mut asked = Vec::new();
        for (call, (environment, method, _)) in calls.iter().enumerate().skip(self.seen) {
            if method != MESSAGES {
                continue;
            }
            let machine = MACHINES.iter().position(|m| m.1 == environment);
            let machine = machine.expect("a machine of the cluster");
            asked.push(machine);
            self.model.asks.push(Ask {
                call,
                machine,
                search: self.model.search,
                connection: self.model.connection[machine],
                query: self.model.searched.clone(),
            });
        }
        self.seen = calls.len();
        asked.sort_unstable();
        assert_eq!(asked, machines, "the machines asked");
    }

    /// Does it one step at a time, the model checked after each. Typing opens
    /// the palette, and it opens again once a project was chosen.
    fn run(&mut self, op: Op) {
        let shown = self.model.open;
        let steps = match op {
            Op::Search(query) if shown => vec![Op::Type(query), Op::Pause],
            Op::Search(query) => vec![Op::Show, Op::Type(query), Op::Pause],
            Op::Type(_) if !shown => vec![Op::Show, op],
            Op::Bounce(machine) => vec![Op::Drop(machine), Op::Back(machine)],
            Op::Project(_) => vec![op, Op::Show],
            op => vec![op],
        };
        for step in steps {
            self.step(step);
            self.check();
        }
    }

    fn step(&mut self, op: Op) {
        // What neither an answer nor a machine may move.
        let before = (self.rows(), self.highlighted());
        let holds = matches!(op, Op::Answer { .. } | Op::Drop(_) | Op::Back(_));
        let mut asks = Vec::new();
        match op {
            Op::Show => {
                self.model.open = true;
                self.model.query.clear();
                self.model.forget_search();
                invoke(&self.hub, "show", &[]);
            }
            Op::Dismiss => {
                self.close();
                invoke(&self.hub, "dismiss", &[]);
            }
            Op::Type(query) => {
                if self.model.query != query {
                    self.model.query = query.to_owned();
                    if self.model.open && query.is_empty() {
                        self.model.forget_search();
                    } else if self.model.open {
                        self.model.waiting = true;
                        self.model.search += 1;
                    }
                }
                type_query(&self.hub, query);
            }
            Op::Pause => {
                if std::mem::take(&mut self.model.waiting) {
                    self.model.searched = self.model.query.clone();
                    self.model.matches.clear();
                    self.model.failed.clear();
                    let kept = self.model.kept.clone();
                    for machine in 0..MACHINES.len() {
                        if !self.model.offline.contains(&machine) {
                            asks.push(machine);
                        } else if let Some((query, found)) = kept.get(&machine)
                            && *query == self.model.query
                        {
                            self.model.add_found(found);
                        }
                    }
                }
                self.hub.advance(SEARCH_DELAY_MS);
            }
            Op::Answer { pick, ok } => {
                if self.model.asks.is_empty() {
                    return;
                }
                let pick = pick % self.model.asks.len();
                let ask = self.model.asks.remove(pick);
                let found = finds(&self.model, ask.machine, &ask.query);
                let counts = self.model.open
                    && ask.search == self.model.search
                    && ask.connection == self.model.connection[ask.machine];
                if counts && ok {
                    self.model.add_found(&found);
                    self.model
                        .kept
                        .insert(ask.machine, (ask.query, found.clone()));
                } else if counts {
                    self.model.failed.insert(ask.machine);
                }
                let matches: Vec<Json> = found
                    .iter()
                    .map(|at| {
                        json!({"threadId": THREADS[at.1],
                        "snippet": self.model.threads[at].said})
                    })
                    .collect();
                let answer = if ok {
                    Ok(json!({"matches": matches}))
                } else {
                    Err(McError::new("The search failed."))
                };
                self.hub.mc.reply(&self.hub.engine, ask.call, answer);
            }
            Op::Drop(machine) => {
                self.model.offline.insert(machine);
                self.online(machine, false);
            }
            Op::Back(machine) => {
                if self.model.offline.remove(&machine) {
                    self.model.connection[machine] += 1;
                    if self.model.open && !self.model.waiting && !self.model.searched.is_empty() {
                        self.model.failed.remove(&machine);
                        asks.push(machine);
                    }
                }
                self.online(machine, true);
            }
            Op::Move(delta) => {
                invoke(&self.hub, "move", &[Value::Int(delta)]);
            }
            Op::Write {
                machine,
                thread,
                title,
                branch,
                said,
            } => {
                let at = (machine, thread);
                self.model.minute += 1;
                let shelf = self
                    .model
                    .threads
                    .get(&at)
                    .map_or(Shelf::Active, |t| t.shelf);
                let written = self.model.minute;
                self.model.threads.insert(
                    at,
                    Thread {
                        title,
                        branch,
                        said,
                        shelf,
                        written,
                    },
                );
                self.send(at);
            }
            Op::Park {
                machine,
                thread,
                shelf,
            } => {
                let Some(row) = self.model.threads.get_mut(&(machine, thread)) else {
                    return;
                };
                row.shelf = shelf;
                self.send((machine, thread));
            }
            Op::Delete { machine, thread } => {
                if self.model.threads.remove(&(machine, thread)).is_some() {
                    self.send((machine, thread));
                }
            }
            Op::Search(_) | Op::Bounce(_) => unreachable!("run() takes them apart"),
            Op::Project(machine) => {
                self.open_project(machine);
                self.close();
            }
        }
        self.asked(&asks);
        if holds {
            let (rows, highlighted) = (self.rows(), self.highlighted());
            assert!(
                rows.starts_with(&before.0),
                "{:?} moved to {rows:?}",
                before.0
            );
            assert_eq!(highlighted, before.1, "the highlight");
        }
    }

    fn close(&mut self) {
        self.model.open = false;
        self.model.waiting = false;
        self.model.search += 1;
    }

    fn open_project(&mut self, machine: usize) {
        let (_, environment, title) = MACHINES[machine];
        invoke(&self.hub, "show", &[]);
        type_query(&self.hub, title);
        let row = (0..self.rows().len()).find(|&row| {
            let read = |name| role(&self.hub.engine, object(&self.hub), row, name);
            read("kind") == "project" && read("title") == title
        });
        let row = row.expect("the project is listed");
        assert_eq!(
            invoke(&self.hub, "run", &[Value::Int(row as i32)]),
            Value::Bool(true)
        );
        self.model.query = title.to_owned();
        let route = self.hub.published("route");
        match self.model.opens(machine) {
            Some(thread) => {
                assert_eq!(route["threadKey"], key((machine, thread)), "{title} opens")
            }
            None => {
                assert_eq!(route["kind"], "draft", "{title} has nothing in play");
                let id = route["draftId"].as_str().unwrap_or_default();
                let draft = drafts::draft(&self.hub.engine, id).expect("the draft");
                assert_eq!(draft.environment_id, environment);
            }
        }
    }

    fn check(&self) {
        let model = &self.model;
        assert_eq!(prop(&self.hub, "open"), Value::Bool(model.open));
        if !model.open {
            return;
        }
        assert_eq!(prop_text(&self.hub, "query"), model.query);
        let obj = object(&self.hub);
        let threads: Vec<(usize, String)> = self
            .rows()
            .into_iter()
            .enumerate()
            .filter(|(_, row)| row.kind == "thread")
            .map(|(at, row)| (at, row.id))
            .collect();
        let named: BTreeSet<String> = model
            .threads
            .keys()
            .filter(|at| model.names(**at))
            .map(|at| key(*at))
            .collect();
        let said: Vec<String> = model.said().into_iter().map(key).collect();
        let ids: Vec<String> = threads.iter().map(|(_, id)| id.clone()).collect();
        let (first, last) = ids.split_at(named.len().min(ids.len()));
        assert_eq!(
            first.iter().cloned().collect::<BTreeSet<_>>(),
            named,
            "named by {:?}",
            model.query
        );
        assert_eq!(last, said, "said {:?}", model.query);
        for (row, id) in threads {
            let at = model.threads.keys().find(|at| key(**at) == id);
            let at = *at.expect("a thread the MC has");
            let read = |name| role(&self.hub.engine, obj, row, name);
            assert_eq!(read("title"), model.threads[&at].title);
            assert_eq!(
                read("reason"),
                model.reason(at),
                "{id} for {:?}",
                model.query
            );
        }
        let status = if model.query.is_empty() {
            String::new()
        } else {
            let labels = |machines: &mut dyn Iterator<Item = &usize>| {
                machines
                    .map(|m| MACHINES[*m].1)
                    .collect::<Vec<_>>()
                    .join(", ")
            };
            let offline = labels(&mut model.offline.iter());
            // A failure of the search before is named until typing pauses.
            let failed = labels(&mut model.failed.difference(&model.offline));
            let mut parts = Vec::new();
            if !offline.is_empty() {
                parts.push(format!("Not searched (offline): {offline}"));
            }
            if !failed.is_empty() {
                parts.push(format!("Not searched (failed): {failed}"));
            }
            parts.join(" · ")
        };
        assert_eq!(prop_text(&self.hub, "status"), status);
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn no_answer_and_no_machine_moves_a_thread_the_palette_lists(
        threads in proptest::collection::vec(words(), MACHINES.len() * THREADS.len()),
        ops in proptest::collection::vec(op(), 20..60)
    ) {
        let mut world = World::new();
        for (at, (title, branch, said)) in threads.into_iter().enumerate() {
            let (machine, thread) = (at % MACHINES.len(), at / MACHINES.len());
            world.run(Op::Write { machine, thread, title, branch, said });
        }
        world.run(Op::Show);
        for op in ops {
            world.run(op);
        }
    }
}
