//! Find in thread as a state machine: typing, next and previous, the MC's
//! answers and refusals in any order, earlier pages, other threads and
//! another environment, messages arriving before and after the match, and an
//! MC that comes back able to find or not. The number shown belongs to the
//! text in the field and the thread on screen, n presses of next land n
//! matches further, one search is waited for at a time, only the answer to
//! what the user asked moves the timeline, and nothing is asked once the bar
//! is closed.

use std::collections::HashSet;

use hal_c2_shell::controllers::thread_find::{RECOUNT, TIMEOUT, TYPING};
use hal_c2_shell::controllers::threads;
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::{McError, SubId};
use hal_c2_shell::thread_view::timeline::Timeline;
use hal_c2_shell::thread_view::timeline_model::TimelineModel;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const FIND: &str = "orchestration.searchThread";
const THREADS: [(&str, &str); 3] = [("env-1", "t1"), ("env-1", "t2"), ("env-2", "t3")];
/// Each environment and its MC.
const ENVIRONMENTS: [(&str, &str); 2] = [("env-1", "a"), ("env-2", "b")];
const TEXTS: [&str; 7] = ["", "  ", "deploy", "deploy ", "Deploy", "wait", "nothing"];
/// Short of the five minutes after which a thread left is closed.
const LONGEST: u64 = 280_000;

/// The environment of `thread`, by its place among them.
fn environment_of(thread: usize) -> usize {
    let of = THREADS[thread].0;
    let at = ENVIRONMENTS.iter().position(|(id, _)| *id == of);
    at.expect("an environment of ours")
}

fn key(thread: usize) -> String {
    format!("{}:{}", THREADS[thread].0, THREADS[thread].1)
}

/// One message: how often it says "deploy" and "wait".
#[derive(Clone, Debug)]
struct Message {
    id: String,
    deploy: u64,
    wait: u64,
}

type Place = (String, u64);

/// The MC's thread, and what `HalC2.ThreadFind` answers about it.
#[derive(Clone, Debug, Default)]
struct Thread {
    messages: Vec<Message>,
    offset: i64,
}

impl Thread {
    fn count(message: &Message, query: &str) -> u64 {
        match query.trim().to_lowercase().as_str() {
            "deploy" => message.deploy,
            "wait" => message.wait,
            _ => 0,
        }
    }

    fn places(&self, query: &str) -> Vec<Place> {
        self.messages
            .iter()
            .flat_map(|m| (0..Self::count(m, query)).map(|n| (m.id.clone(), n)))
            .collect()
    }

    /// The match `offset` further than the first at or after `start`.
    fn find(&self, query: &str, start: Option<&Place>, offset: i64) -> (u64, u64, Option<Place>) {
        let places = self.places(query);
        if places.is_empty() {
            return (0, 0, None);
        }
        let before = start.map_or(0, |(entry, occurrence)| {
            let mut before = 0;
            for message in &self.messages {
                let here = Self::count(message, query);
                if message.id == *entry {
                    return before + occurrence.min(&here);
                }
                before += here;
            }
            0
        });
        let total = places.len() as i64;
        let at = (before as i64 + offset).rem_euclid(total);
        (total as u64, at as u64, Some(places[at as usize].clone()))
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Op {
    /// mod+f.
    Open,
    /// Escape.
    Close,
    /// The field's text, and the message the timeline says is being read.
    Type(usize, Option<usize>),
    Next,
    Previous,
    /// The MC answers one of the searches still waiting, any of them.
    Answer {
        pick: usize,
        ok: bool,
    },
    /// The window shows another thread, or none.
    Route(Option<usize>),
    /// The agent writes a message: into thread, at its start or its end.
    Write {
        thread: usize,
        first: bool,
        deploy: u64,
        wait: u64,
    },
    /// The timeline asks for earlier turns and gets them.
    Page,
    /// The MC of an environment goes, failing what it was asked, and comes
    /// back: updated to one that finds, or one that does not. `seen`: the
    /// app gets to look at it in between.
    Reconnect {
        environment: usize,
        finds: bool,
        seen: bool,
    },
    Pass(u64),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        3 => Just(Op::Open),
        1 => Just(Op::Close),
        4 => (0..TEXTS.len(), proptest::option::of(0usize..6))
            .prop_map(|(text, reading)| Op::Type(text, reading)),
        6 => Just(Op::Next),
        2 => Just(Op::Previous),
        8 => (any::<usize>(), proptest::bool::weighted(0.85))
            .prop_map(|(pick, ok)| Op::Answer { pick, ok }),
        2 => proptest::option::weighted(0.85, 0..THREADS.len()).prop_map(Op::Route),
        3 => (0..THREADS.len(), any::<bool>(), 0u64..3, 0u64..3)
            .prop_map(|(thread, first, deploy, wait)| Op::Write { thread, first, deploy, wait }),
        1 => Just(Op::Page),
        2 => (0..ENVIRONMENTS.len(), any::<bool>(), any::<bool>())
            .prop_map(|(environment, finds, seen)| Op::Reconnect { environment, finds, seen }),
        6 => Just(Op::Pass(TYPING.as_millis() as u64)),
        2 => Just(Op::Pass(RECOUNT.as_millis() as u64)),
        1 => Just(Op::Pass(TIMEOUT.as_millis() as u64)),
    ]
}

/// A search on its way: its call, where it starts, how many presses it
/// carries, and whether its answer moves the timeline.
#[derive(Clone, Debug)]
struct Out {
    call: usize,
    start: Option<Place>,
    presses: i64,
    reveals: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Timer {
    Typing,
    Recount,
    Timeout,
}

/// What the bar should show and have asked for.
#[derive(Debug, Default)]
struct Model {
    open: bool,
    shown: Option<usize>,
    /// The thread the bar is about.
    thread: usize,
    text: String,
    reading: Option<Place>,
    waiting: bool,
    out: Option<Out>,
    presses: i64,
    /// total, index, place.
    found: Option<(u64, u64, Option<Place>)>,
    /// The last search came back with an error to show.
    failed: bool,
    /// The last search was not answered, by an error or by an MC that
    /// cannot find.
    unanswered: bool,
    /// Matches the timeline was sent to.
    reveal: u64,
    changed: bool,
    now: u64,
    /// When each timer is due, in the order they were set.
    timers: Vec<(u64, Timer)>,
}

impl Model {
    fn searches(&self) -> bool {
        !self.text.trim().is_empty()
    }

    fn set(&mut self, timer: Timer, after: u64) {
        self.unset(timer);
        self.timers.push((self.now + after, timer));
    }

    fn unset(&mut self, timer: Timer) {
        self.timers.retain(|(_, t)| *t != timer);
    }

    fn forget(&mut self) {
        self.unset(Timer::Timeout);
        self.reading = None;
        self.waiting = false;
        self.out = None;
        self.presses = 0;
        self.found = None;
        self.failed = false;
        self.unanswered = false;
        self.changed = false;
    }

    fn close(&mut self) {
        self.open = false;
        self.text.clear();
        self.forget();
        self.timers.clear();
    }

    fn selected(&self) -> Option<Place> {
        self.found.as_ref().and_then(|(.., place)| place.clone())
    }

    /// The change is counted a moment after it, not while a search is out.
    fn count_later(&mut self) {
        if self.changed
            && self.out.is_none()
            && !self.waiting
            && !self.timers.iter().any(|(_, t)| *t == Timer::Recount)
        {
            self.set(Timer::Recount, RECOUNT.as_millis() as u64);
        }
    }
}

struct World {
    hub: Hub,
    mc: [Thread; 3],
    /// Whether each environment's MC finds.
    finds: [bool; 2],
    model: Model,
    /// The stream subscriptions sent their thread.
    served: HashSet<SubId>,
    /// Searches seen so far, those that look for nothing left out.
    asked: usize,
    written: usize,
}

impl World {
    fn new() -> World {
        let hub = Hub::clustered();
        hub.mc.set_ready(&hub.engine, true);
        let mc = |name: &str, environment: &str| {
            json!({"mc": name, "online": true, "epoch": "e", "rev": 1,
                "environment": {"environmentId": environment, "label": environment}})
        };
        let mut rows = Vec::new();
        for (name, project) in [("a", "p1"), ("b", "p2")] {
            rows.push(
                json!([name, project, "project", {"id": project, "title": "P", "workspaceRoot": "/w"}]),
            );
        }
        for (environment, id) in THREADS {
            let (name, project) = if environment == "env-1" {
                ("a", "p1")
            } else {
                ("b", "p2")
            };
            rows.push(json!([name, id, "thread", {"id": id, "projectId": project, "title": id}]));
        }
        hub.mc.frame(
            &hub.engine,
            "shell",
            "",
            json!({"t": "shell", "mcs": [mc("a", "env-1"), mc("b", "env-2")], "rows": rows}),
        );
        let thread = |index: usize| Thread {
            messages: (0..3)
                .map(|n| Message {
                    id: format!("{}-{n}", THREADS[index].1),
                    deploy: n,
                    wait: 1,
                })
                .collect(),
            offset: 1,
        };
        let mut world = World {
            hub,
            mc: [thread(0), thread(1), thread(2)],
            finds: [true; 2],
            model: Model::default(),
            served: HashSet::new(),
            asked: 0,
            written: 0,
        };
        // Followed from the start: what a thread's first copy changes is
        // the timeline's to show (tst_Timeline), not a new message.
        for index in [2, 1, 0] {
            world.route(Some(index));
        }
        world
    }

    fn route(&mut self, thread: Option<usize>) {
        match thread {
            Some(index) => self.hub.dispatch("thread.open", json!({"key": key(index)})),
            None => self
                .hub
                .dispatch("settings.navigate", json!({"to": "/settings"})),
        }
        self.hub.advance(0);
        self.serve();
        self.model.shown = thread;
    }

    /// Each thread newly followed gets its copy.
    fn serve(&mut self) {
        for (id, shape) in self.hub.mc.subscriptions() {
            if shape["type"] != "stream" || !self.served.insert(id) {
                continue;
            }
            let index = THREADS
                .iter()
                .position(|(_, t)| shape["stream"] == *t)
                .expect("a thread of ours");
            let offset = self.mc[index].offset;
            for frame in [
                json!({"t": "snapshot", "part": 0, "rows": [], "done": true, "offset": offset,
                    "handle": "log-1", "floor": 0}),
                json!({"t": "live", "offset": offset, "handle": "log-1"}),
            ] {
                self.hub.mc.frame_to(&self.hub.engine, id, frame);
            }
        }
    }

    /// The calls to find something, by their place among all calls. The
    /// look at whether the MC can find at all is answered as it comes.
    fn searches(&self) -> Vec<usize> {
        let looks: Vec<usize> = {
            let calls = self.hub.mc.calls.borrow();
            let looks = |i: &usize| calls[*i].1 == FIND && calls[*i].2["query"] == "";
            (0..calls.len()).filter(looks).collect()
        };
        for look in looks {
            if !self.hub.mc.is_pending(look) {
                continue;
            }
            let asked = self.hub.mc.calls.borrow()[look].0.clone();
            let at = ENVIRONMENTS.iter().position(|(id, _)| *id == asked);
            let refusal = if self.finds[at.expect("an environment of ours")] {
                "Invalid find: the query must be 1 to 200 characters, and its place a match's."
            } else {
                "orchestration.searchThread is not served by this MC yet"
            };
            let refusal = Err(McError::new(refusal));
            self.hub.mc.reply(&self.hub.engine, look, refusal);
            self.hub.advance(0);
        }
        let calls = self.hub.mc.calls.borrow();
        (0..calls.len())
            .filter(|i| calls[*i].1 == FIND && calls[*i].2["query"] != "")
            .collect()
    }

    /// The bar says its MC cannot find.
    fn outdated(&self) -> bool {
        self.model.open && !self.finds[environment_of(self.model.thread)]
    }

    /// The search that must have gone out just now, and only it; to an MC
    /// that cannot find, none.
    fn sent(&mut self, start: Option<Place>, presses: i64, reveals: bool) {
        if self.outdated() {
            self.model.changed = false;
            self.model.waiting = false;
            self.model.unset(Timer::Typing);
            self.model.unset(Timer::Timeout);
            self.model.failed = false;
            self.model.unanswered = true;
            self.model.presses = 0;
            return;
        }
        let searches = self.searches();
        assert_eq!(searches.len(), self.asked + 1, "one search went out");
        self.asked += 1;
        let call = searches[self.asked - 1];
        let (environment, _, payload) = self.hub.mc.calls.borrow()[call].clone();
        assert_eq!(environment, THREADS[self.model.thread].0);
        assert_eq!(payload["threadId"], THREADS[self.model.thread].1);
        assert_eq!(payload["query"], self.model.text.trim());
        self.model.changed = false;
        self.model.waiting = false;
        self.model.unset(Timer::Typing);
        self.model.set(Timer::Timeout, TIMEOUT.as_millis() as u64);
        self.model.out = Some(Out {
            call,
            start,
            presses,
            reveals,
        });
    }

    fn send_presses(&mut self) {
        let presses = std::mem::take(&mut self.model.presses);
        match self.model.selected() {
            Some(place) => self.sent(Some(place), presses, true),
            None => self.sent(self.model.reading.clone(), 0, true),
        }
    }

    fn press(&mut self, by: i64) {
        self.hub.dispatch(
            if by > 0 {
                "threadFind.next"
            } else {
                "threadFind.previous"
            },
            Json::Null,
        );
        if !self.model.open || !self.model.searches() {
            return;
        }
        if self.model.waiting {
            let start = self.model.reading.clone();
            self.sent(start, by, true);
            return;
        }
        self.model.presses += by;
        if self.model.out.is_none() {
            self.send_presses();
        }
    }

    fn type_text(&mut self, text: &str, reading: Option<usize>) {
        self.hub.dispatch("threadFind.type", json!({"text": text}));
        if self.model.open {
            let same = self.model.text.trim() == text.trim();
            text.clone_into(&mut self.model.text);
            if !same {
                self.model.forget();
                self.model.unset(Timer::Typing);
                if self.model.searches() {
                    self.model.waiting = true;
                }
            }
            if self.model.waiting {
                self.model.set(Timer::Typing, TYPING.as_millis() as u64);
            }
        }
        let messages = &self.mc[self.model.thread].messages;
        let Some(message) = reading.map(|at| messages[at % messages.len()].id.clone()) else {
            return;
        };
        self.hub.dispatch(
            "threadFind.reading",
            json!({"query": text, "entryId": message, "occurrence": 0}),
        );
        if self.model.waiting {
            self.model.reading = Some((message, 0));
        }
    }

    fn answer(&mut self, pick: usize, ok: bool) {
        let waiting: Vec<usize> = self
            .searches()
            .into_iter()
            .filter(|call| self.hub.mc.is_pending(*call))
            .collect();
        if waiting.is_empty() {
            return;
        }
        let call = waiting[pick % waiting.len()];
        let payload = self.hub.mc.calls.borrow()[call].2.clone();
        let of = THREADS
            .iter()
            .position(|(_, id)| payload["threadId"] == *id)
            .expect("a thread of ours");
        let start = payload.get("start").map(|start| {
            (
                start["entryId"].as_str().unwrap().to_owned(),
                start["occurrence"].as_u64().unwrap(),
            )
        });
        let (total, index, place) = self.mc[of].find(
            payload["query"].as_str().unwrap(),
            start.as_ref(),
            payload["offset"].as_i64().unwrap(),
        );
        let result = if ok {
            Ok(
                json!({"snapshotSequence": self.mc[of].offset, "totalMatches": total,
                "activeIndex": index,
                "match": place.map(|(entry, occurrence)| {
                    json!({"entryId": entry, "runId": null, "occurrence": occurrence})
                })}),
            )
        } else {
            Err(McError::new("The MC is busy"))
        };
        self.hub.mc.reply(&self.hub.engine, call, result);
        self.hub.advance(0);
        if self.model.out.as_ref().is_some_and(|out| out.call == call) {
            self.answered(ok);
        }
    }

    /// The search that counts came back.
    fn answered(&mut self, ok: bool) {
        let out = self.model.out.take().expect("a search is out");
        self.model.unset(Timer::Timeout);
        self.model.failed = !ok;
        self.model.unanswered = !ok;
        if ok {
            // Where the presses lead by the thread as it is now.
            let found =
                self.mc[self.model.thread].find(&self.model.text, out.start.as_ref(), out.presses);
            let none = found.0 == 0;
            self.model.reveal += u64::from(out.reveals && !none);
            self.model.found = Some(found);
            if none {
                self.model.presses = 0;
            } else if self.model.presses != 0 {
                self.send_presses();
            }
        } else {
            self.model.presses = 0;
        }
        self.model.count_later();
    }

    fn show(&mut self, thread: Option<usize>) {
        let before = self.model.shown;
        self.route(thread);
        if !self.model.open || before == thread {
            return;
        }
        let Some(thread) = thread else {
            self.model.close();
            return;
        };
        let moved = THREADS[thread].0 != THREADS[self.model.thread].0;
        self.model.thread = thread;
        self.model.forget();
        self.model.unset(Timer::Typing);
        if moved {
            self.model.text.clear();
        }
        if self.model.searches() {
            // Its last match, by where the thread opens.
            self.sent(None, -1, true);
        }
    }

    fn write(&mut self, thread: usize, first: bool, deploy: u64, wait: u64) {
        self.written += 1;
        let message = Message {
            id: format!("w{}", self.written),
            deploy,
            wait,
        };
        let mc = &mut self.mc[thread];
        mc.offset += 1;
        let event = json!([mc.offset, "plan", message.id, {"s": {"id": message.id}},
            "2026-10-08T10:00:00Z"]);
        if first {
            mc.messages.insert(0, message);
        } else {
            mc.messages.push(message);
        }
        let offset = mc.offset;
        self.hub.mc.frame_where(
            &self.hub.engine,
            |shape| shape["type"] == "stream" && shape["stream"] == THREADS[thread].1,
            json!({"t": "events", "offset": offset, "events": [event]}),
        );
        self.hub.advance(0);
        if self.model.open && self.model.shown == Some(thread) && self.model.searches() {
            self.model.changed = true;
            self.model.count_later();
        }
    }

    /// Time goes on by `ms`, one timer at a time.
    fn pass(&mut self, ms: u64) {
        let until = self.model.now + ms;
        if until > LONGEST {
            return;
        }
        loop {
            // The first set goes first among those due together.
            let due = self
                .model
                .timers
                .iter()
                .filter(|(at, _)| *at <= until)
                .min_by_key(|(at, _)| *at)
                .copied();
            let Some((at, timer)) = due else { break };
            // All that are due now, before the asks they make are looked at.
            self.hub.advance(at - self.model.now);
            self.model.now = at;
            self.model.unset(timer);
            match timer {
                Timer::Typing => {
                    let start = self.model.reading.clone();
                    self.sent(start, 0, true);
                }
                Timer::Recount => {
                    if self.model.changed && self.model.out.is_none() && !self.model.waiting {
                        let start = self.model.selected().or(self.model.reading.clone());
                        self.sent(start, 0, false);
                    }
                }
                Timer::Timeout => self.answered(false),
            }
        }
        self.hub.advance(until - self.model.now);
        self.model.now = until;
    }

    fn page(&mut self) {
        let Some(model) = threads::timeline(&self.hub.engine) else {
            return;
        };
        let before = self.hub.mc.mores.borrow().len();
        TimelineModel::update(&self.hub.engine, model, Timeline::load_earlier);
        let more = self.hub.mc.mores.borrow().get(before).copied();
        if let (Some((id, _)), Some(shown)) = (more, self.model.shown) {
            self.hub.mc.frame_to(
                &self.hub.engine,
                id,
                json!({"t": "page", "rows": [], "offset": self.mc[shown].offset, "floor": 0,
                    "done": true}),
            );
        }
        self.hub.advance(0);
    }

    fn reconnect(&mut self, environment: usize, finds: bool, seen: bool) {
        let (id, name) = ENVIRONMENTS[environment];
        let calls = self.searches();
        let lost: Vec<usize> = calls
            .into_iter()
            .filter(|call| self.hub.mc.is_pending(*call))
            .filter(|call| self.hub.mc.calls.borrow()[*call].0 == id)
            .collect();
        for call in lost {
            let error = Err(McError::new("The connection was lost"));
            self.hub.mc.reply(&self.hub.engine, call, error);
            self.hub.advance(0);
            if self.model.out.as_ref().is_some_and(|out| out.call == call) {
                self.answered(false);
            }
        }
        for online in [false, true] {
            self.hub.mc.frame(
                &self.hub.engine,
                "shell",
                "",
                json!({"t": "shell.mc", "mc": name, "online": online}),
            );
            if seen {
                self.hub.advance(0);
            }
        }
        self.finds[environment] = finds;
        self.hub.advance(0);
        self.serve();
        // The look at what the MC does now is answered here.
        self.searches();
        let ours = self.model.open && environment_of(self.model.thread) == environment;
        let answered = self.model.found.is_some() && !self.model.unanswered;
        if ours
            && finds
            && self.model.searches()
            && !self.model.waiting
            && self.model.out.is_none()
            && !answered
        {
            let start = self.model.selected().or(self.model.reading.clone());
            let reveals = self.model.found.is_none();
            self.sent(start, 0, reveals);
        }
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Open => {
                self.hub.dispatch("threadFind.open", Json::Null);
                if let (false, Some(shown)) = (self.model.open, self.model.shown) {
                    self.model.open = true;
                    self.model.thread = shown;
                }
            }
            Op::Close => {
                self.hub.dispatch("threadFind.close", Json::Null);
                self.model.close();
            }
            Op::Type(text, reading) => self.type_text(TEXTS[text], reading),
            Op::Next => self.press(1),
            Op::Previous => self.press(-1),
            Op::Answer { pick, ok } => self.answer(pick, ok),
            Op::Route(thread) => self.show(thread),
            Op::Write {
                thread,
                first,
                deploy,
                wait,
            } => self.write(thread, first, deploy, wait),
            Op::Page => self.page(),
            Op::Reconnect {
                environment,
                finds,
                seen,
            } => self.reconnect(environment, finds, seen),
            Op::Pass(ms) => self.pass(ms),
        }
    }

    fn check(&self) -> Result<(), TestCaseError> {
        prop_assert_eq!(self.searches().len(), self.asked, "nothing else was asked");
        let bar = self.hub.published("threadFind");
        if !self.model.open {
            prop_assert_eq!(bar, Json::Null);
            return Ok(());
        }
        prop_assert_eq!(&bar["threadKey"], &json!(key(self.model.thread)));
        prop_assert_eq!(&bar["query"], &json!(self.model.text));
        let outdated = self.outdated();
        prop_assert_eq!(&bar["outdated"], &json!(outdated), "{}", bar);
        let failed = self.model.failed && !outdated;
        prop_assert_eq!(bar["error"] != "", failed, "{}", bar);
        prop_assert_eq!(&bar["reveal"], &json!(self.model.reveal), "{}", bar);
        let found = self.model.found.clone();
        prop_assert_eq!(&bar["total"], &json!(found.as_ref().map(|f| f.0)));
        let (index, entry, occurrence) = match found {
            Some((_, index, Some((entry, occurrence)))) => (json!(index + 1), entry, occurrence),
            _ => (Json::Null, String::new(), 0),
        };
        prop_assert_eq!(&bar["index"], &index, "{}", bar);
        prop_assert_eq!(&bar["entryId"], &json!(entry));
        prop_assert_eq!(&bar["occurrence"], &json!(occurrence));
        Ok(())
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    #[test]
    fn the_bar_shows_what_was_asked_of_the_thread_on_screen(
        ops in proptest::collection::vec(op(), 1..60),
    ) {
        let mut world = World::new();
        // Most of what can go wrong needs a search under way.
        for op in [Op::Open, Op::Type(2, Some(1))].iter().chain(&ops) {
            world.step(*op);
            world.check()?;
        }
    }
}
