//! `threadFind`: find in the open thread. The MC finds the text
//! (`orchestration.searchThread`: how many matches the whole thread has and
//! where one of them is) and the timeline shows the place; [`Find`] is what
//! the bar knows between the two.
//!
//! Publishes `threadFind`: null while closed, else {threadKey, query (as
//! typed), total and index (from 1; null until the query is answered),
//! entryId and occurrence (the selected match), reveal (changes when the
//! timeline is to go to it), focus (changes when the bar is to take the
//! keyboard), error, outdated}.
//!
//! Actions: `threadFind.open`, `threadFind.close`, `threadFind.type {text}`,
//! `threadFind.next`, `threadFind.previous`, and `threadFind.reading {query,
//! entryId, occurrence}`, which the timeline sends for each new query: where
//! the user is reading, for the search to start at.
//!
//! Command: `thread.find`, while a thread is open. No capability says whether
//! an MC can find; one that cannot refuses the call by name, so the bar asks
//! when it opens and, while it is open, on each new connection: the MC may
//! have been updated. One that cannot is not asked again on that connection,
//! and the palette leaves the command out.
//!
//! The bar waits for one search at a time. One it gave up on (another query,
//! a closed bar, no answer in time) is not cancelled: the MC finishes it, in
//! one pass over the thread, and nobody hears its answer.

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use ljos::prelude::{Engine, ObjectId};
use serde_json::json;

use crate::bridge::Bridge;
use crate::commands::Commands;
use crate::controller::{Controller, Init, Me};
use crate::controllers::navigation::{self, Route};
use crate::controllers::threads;
use crate::json::Json;
use crate::schedule::{self, Schedule};
use crate::store;
use crate::thread_view::find_text;
use crate::thread_view::timeline_model::TimelineModel;

const KEY: &str = "threadFind";
pub const COMMAND: &str = "thread.find";
const METHOD: &str = "orchestration.searchThread";

/// How long typing waits before it is searched for.
pub const TYPING: Duration = Duration::from_millis(120);
/// The least time between counts of a thread that is being written.
pub const RECOUNT: Duration = Duration::from_secs(1);
/// How long an answer may take.
pub const TIMEOUT: Duration = Duration::from_secs(30);

/// One match: the entry it is in and which of that entry's matches it is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    pub entry: String,
    pub occurrence: u64,
}

/// The MC's answer; `index` counts from 0, and nothing found has no place.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Found {
    pub total: u64,
    pub index: u64,
    pub place: Option<Place>,
}

/// A search to send. Its answer goes to [`Find::answered`] with its `number`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ask {
    pub number: u64,
    pub thread: String,
    pub query: String,
    pub start: Option<Place>,
    pub offset: i64,
}

#[derive(Clone, Copy, Debug)]
struct Out {
    number: u64,
    /// Its answer moves the selection, so the timeline goes there.
    reveals: bool,
}

/// What the find bar knows. It waits for one search at most, and drops the
/// answer to any other. Everything that sends one returns it.
#[derive(Debug, Default)]
pub struct Find {
    open: bool,
    /// "environmentId:threadId".
    thread: String,
    text: String,
    found: Option<Found>,
    error: String,
    /// The last search came to nothing, with an error to show or without.
    failed: bool,
    out: Option<Out>,
    /// Typed, and not searched for yet.
    waiting: bool,
    /// Presses of next (less those of previous) no search carries yet.
    presses: i64,
    /// Where the user was reading when they typed.
    reading: Option<Place>,
    /// The thread has changed since it was last searched.
    changed: bool,
    asked: u64,
    reveal: u64,
}

fn environment(key: &str) -> &str {
    key.split_once(':')
        .map_or("", |(environment, _)| environment)
}

impl Find {
    pub fn is_open(&self) -> bool {
        self.open
    }

    pub fn thread(&self) -> &str {
        &self.thread
    }

    /// As typed.
    pub fn text(&self) -> &str {
        &self.text
    }

    /// The answer for the text and the thread shown.
    pub fn found(&self) -> Option<&Found> {
        self.found.as_ref()
    }

    pub fn error(&self) -> &str {
        &self.error
    }

    pub fn reveal(&self) -> u64 {
        self.reveal
    }

    /// Whether a search has to be sent once typing pauses ([`Find::due`]).
    pub fn is_waiting(&self) -> bool {
        self.waiting
    }

    /// Whether the thread is to be counted again ([`Find::recount`]).
    pub fn is_changed(&self) -> bool {
        self.changed && self.out.is_none() && !self.waiting
    }

    pub fn open(&mut self, thread: &str) {
        if !self.open {
            *self = Find {
                open: true,
                thread: thread.to_owned(),
                asked: self.asked,
                reveal: self.reveal,
                ..Find::default()
            };
        }
    }

    pub fn close(&mut self) {
        *self = Find {
            asked: self.asked,
            reveal: self.reveal,
            ..Find::default()
        };
    }

    /// The field holds `text` now.
    pub fn typed(&mut self, text: &str) {
        if !self.open {
            return;
        }
        let same = text.trim() == self.text.trim();
        text.clone_into(&mut self.text);
        if same {
            return;
        }
        self.forget();
        self.waiting = self.searches();
    }

    /// Where the user is reading, told for the text `query`.
    pub fn reading(&mut self, query: &str, place: Place) {
        if self.waiting && query == self.text {
            self.reading = Some(place);
        }
    }

    /// Typing paused.
    pub fn due(&mut self) -> Option<Ask> {
        if !std::mem::take(&mut self.waiting) {
            return None;
        }
        let presses = std::mem::take(&mut self.presses);
        Some(self.ask(self.reading.clone(), presses, true))
    }

    /// Next (1) or previous (-1). One pressed while a search is out goes with
    /// the next, as many as there are.
    pub fn step(&mut self, by: i64) -> Option<Ask> {
        if !self.open || !self.searches() {
            return None;
        }
        self.presses += by;
        if self.waiting {
            return self.due();
        }
        if self.out.is_some() {
            return None;
        }
        self.send_presses()
    }

    /// The thread's text may have changed.
    pub fn thread_changed(&mut self) {
        self.changed = self.open && self.searches();
    }

    /// Counts the changed thread again, staying on the selected match.
    pub fn recount(&mut self) -> Option<Ask> {
        if !self.is_changed() {
            return None;
        }
        let start = self.selected().or_else(|| self.reading.clone());
        Some(self.ask(start, 0, false))
    }

    /// The MC may answer now what it did not before: that is asked again,
    /// staying on the selected match if there is one.
    pub fn again(&mut self) -> Option<Ask> {
        let answered = self.found.is_some() && !self.failed;
        if !self.searches() || self.waiting || self.out.is_some() || answered {
            return None;
        }
        let start = self.selected().or_else(|| self.reading.clone());
        Some(self.ask(start, 0, self.found.is_none()))
    }

    /// The window shows `thread`. The search goes on in another thread of the
    /// same environment, from its end, where it opens; it does not follow
    /// into another environment.
    pub fn switched(&mut self, thread: &str) -> Option<Ask> {
        if !self.open || thread == self.thread {
            return None;
        }
        let moved = environment(thread) != environment(&self.thread);
        thread.clone_into(&mut self.thread);
        self.forget();
        if moved {
            self.text.clear();
        }
        self.searches().then(|| self.ask(None, -1, true))
    }

    /// The answer to search `number`; an old search's is dropped.
    pub fn answered(&mut self, number: u64, answer: Result<Found, String>) -> Option<Ask> {
        let out = self.out.filter(|out| out.number == number)?;
        self.out = None;
        self.failed = answer.is_err();
        match answer {
            Ok(found) => {
                self.error.clear();
                if out.reveals && found.place.is_some() {
                    self.reveal += 1;
                }
                let none = found.total == 0;
                self.found = Some(found);
                if none {
                    self.presses = 0;
                }
                (self.presses != 0).then(|| self.send_presses()).flatten()
            }
            // Next tries again, rather than going on from presses nobody
            // remembers making.
            Err(error) => {
                self.error = error;
                self.presses = 0;
                None
            }
        }
    }

    /// Whether there is anything to look for: accents alone are nothing.
    fn searches(&self) -> bool {
        !find_text::comparable(&self.text).is_empty()
    }

    fn selected(&self) -> Option<Place> {
        self.found.as_ref().and_then(|found| found.place.clone())
    }

    /// Nothing known of the text any more, nor of what was asked about it.
    fn forget(&mut self) {
        self.found = None;
        self.error.clear();
        self.failed = false;
        self.out = None;
        self.waiting = false;
        self.presses = 0;
        self.reading = None;
        self.changed = false;
    }

    fn send_presses(&mut self) -> Option<Ask> {
        let presses = std::mem::take(&mut self.presses);
        Some(match self.selected() {
            Some(place) => self.ask(Some(place), presses, true),
            // Nothing is selected to step from: the first search again.
            None => self.ask(self.reading.clone(), 0, true),
        })
    }

    fn ask(&mut self, start: Option<Place>, offset: i64, reveals: bool) -> Ask {
        self.asked += 1;
        self.changed = false;
        self.out = Some(Out {
            number: self.asked,
            reveals,
        });
        Ask {
            number: self.asked,
            thread: self.thread.clone(),
            query: self.text.trim().to_owned(),
            start,
            offset,
        }
    }
}

/// The payload of `ask`.
fn payload(ask: &Ask) -> Json {
    let thread = ask.thread.split_once(':').map_or("", |(_, id)| id);
    let mut payload = json!({"threadId": thread, "query": ask.query, "offset": ask.offset});
    if let Some(place) = &ask.start {
        payload["start"] = json!({"entryId": place.entry, "occurrence": place.occurrence});
    }
    payload
}

fn found(answer: &Json) -> Found {
    let number = |name: &str| answer.get(name).and_then(Json::as_u64).unwrap_or(0);
    let place = answer.get("match").filter(|place| place.is_object());
    Found {
        total: number("totalMatches"),
        index: number("activeIndex"),
        place: place.map(|place| Place {
            entry: place["entryId"].as_str().unwrap_or("").to_owned(),
            occurrence: place["occurrence"].as_u64().unwrap_or(0),
        }),
    }
}

/// An MC refuses a method it does not have by its name.
fn unserved(message: &str) -> bool {
    message.contains("is not served")
}

pub struct ThreadFind {
    bridge: Bridge,
    me: Me<ThreadFind>,
    mc: std::rc::Rc<dyn crate::mc::Mc>,
    active: bool,
    find: Find,
    focus: u64,
    /// Environments whose MC was asked whether it finds, by the connection
    /// it was asked on.
    known: HashMap<String, (u64, bool)>,
    /// The connection the bar was last published for, and whether it said
    /// that connection's MC cannot find.
    shown: (u64, bool),
    /// Where the shown thread's stream was when it was last looked at.
    offset: i64,
    observed: HashSet<ObjectId>,
    typing: Option<Schedule>,
    recount: Option<Schedule>,
    timeout: Option<Schedule>,
}

impl ThreadFind {
    pub fn find(&self) -> &Find {
        &self.find
    }

    fn later(&self, engine: &Engine, f: impl FnOnce(&mut Self, &Engine) + 'static) {
        let me = self.me.clone();
        self.bridge.defer(engine, move |engine| me.run(engine, f));
    }

    /// The route, the store or the shown timeline changed.
    fn refresh(&mut self, engine: &Engine) {
        let shown = match navigation::shown(engine) {
            Route::Thread(key) => key,
            _ => String::new(),
        };
        let commands = Commands::of(engine);
        if shown.is_empty() {
            commands.remove(engine, COMMAND);
            self.close(engine);
            return;
        }
        if !commands.contains(engine, COMMAND) {
            let bridge = self.bridge;
            commands.add(engine, COMMAND, "Find in thread", move |engine| {
                bridge.dispatch(engine, "threadFind.open", Json::Null);
            });
            commands.set_terms(COMMAND, &["search conversation text messages"]);
        }
        let connection = Self::connection(engine, environment(&shown));
        let outdated = self.outdated(engine, environment(&shown));
        commands.set_listed(engine, COMMAND, !outdated);
        if !self.find.is_open() {
            return;
        }
        let switched = self.find.thread() != shown;
        if switched {
            schedule::clear(engine, &mut self.typing);
            let ask = self.find.switched(&shown);
            self.rest(engine);
            self.observe(engine);
            self.send(engine, ask);
        }
        // Another environment's, or the same one's MC back, maybe updated.
        if connection != self.shown.0 {
            self.probe(engine);
        }
        if switched || (connection, outdated) != self.shown {
            self.publish(engine);
        }
    }

    fn connection(engine: &Engine, environment: &str) -> u64 {
        store::with(engine, |s| s.environment_connection(environment))
    }

    fn outdated(&self, engine: &Engine, environment: &str) -> bool {
        self.known.get(environment) == Some(&(Self::connection(engine, environment), false))
    }

    /// Asks an MC not asked on this connection whether it finds: with nothing
    /// to look for, which one that does refuses without reading the thread.
    fn probe(&mut self, engine: &Engine) {
        let environment = environment(self.find.thread()).to_owned();
        let connection = Self::connection(engine, &environment);
        let known = self.known.get(&environment);
        if connection == 0 || known.is_some_and(|k| k.0 == connection) {
            return;
        }
        let me = self.me.clone();
        let of = environment.clone();
        self.mc.call(
            &environment,
            METHOD,
            json!({"threadId": self.find.thread().split_once(':').map_or("", |k| k.1), "query": ""}),
            Box::new(move |engine, answer| {
                let serves = match &answer {
                    Ok(_) => true,
                    Err(error) if unserved(&error.message) => false,
                    // The MC's own refusal; a lost connection tells nothing.
                    Err(error) if error.message.starts_with("Invalid find") => true,
                    Err(_) => return,
                };
                me.run_after(engine, move |c, engine| c.learned(engine, &of, connection, serves));
            }),
        );
    }

    fn learned(&mut self, engine: &Engine, environment: &str, connection: u64, serves: bool) {
        self.known
            .insert(environment.to_owned(), (connection, serves));
        self.refresh(engine);
        if serves && environment == self::environment(self.find.thread()) {
            let ask = self.find.again();
            self.send(engine, ask);
        }
    }

    fn open(&mut self, engine: &Engine) {
        let Route::Thread(key) = navigation::shown(engine) else {
            return;
        };
        // The bar is over the timeline, which the stage can put away.
        let stage = self.bridge.published(engine, "panel");
        let stage = stage.as_ref().map_or(&Json::Null, |panel| &panel["stage"]);
        if stage["focus"] == true && stage["tabs"].as_array().is_some_and(|t| !t.is_empty()) {
            self.bridge
                .dispatch(engine, "stage.toggleFocus", Json::Null);
        }
        self.focus += 1;
        if !self.find.is_open() {
            self.find.open(&key);
            self.observe(engine);
            self.probe(engine);
        }
        self.publish(engine);
    }

    fn close(&mut self, engine: &Engine) {
        if !self.find.is_open() {
            return;
        }
        self.find.close();
        for timer in [&mut self.typing, &mut self.recount, &mut self.timeout] {
            schedule::clear(engine, timer);
        }
        self.publish(engine);
    }

    /// Hears of what the shown thread's stream brings: messages come and
    /// grow, and the count with them.
    fn observe(&mut self, engine: &Engine) {
        let Some(model) = threads::timeline(engine) else {
            return;
        };
        self.offset = stream_offset(engine, model);
        if !self.observed.insert(model) {
            return;
        }
        let me = self.me.clone();
        TimelineModel::observe(engine, model, move |engine, _| {
            me.run_after(engine, move |c, engine| c.stream_moved(engine, model));
        });
    }

    fn stream_moved(&mut self, engine: &Engine, model: ObjectId) {
        if !self.find.is_open() || threads::timeline(engine) != Some(model) {
            return;
        }
        let offset = stream_offset(engine, model);
        if offset != self.offset {
            self.offset = offset;
            self.find.thread_changed();
            self.arm_recount(engine);
        }
    }

    fn arm_recount(&mut self, engine: &Engine) {
        if self.recount.is_some() || !self.find.is_changed() {
            return;
        }
        let me = self.me.clone();
        self.recount = Some(schedule::after(
            engine,
            "find in thread, count",
            None,
            RECOUNT,
            move |engine| {
                me.run(engine, |c, engine| {
                    c.recount = None;
                    let ask = c.find.recount();
                    c.send(engine, ask);
                });
            },
        ));
    }

    fn typed(&mut self, engine: &Engine, text: &str) {
        self.find.typed(text);
        self.rest(engine);
        schedule::clear(engine, &mut self.typing);
        if self.find.is_waiting() {
            let me = self.me.clone();
            self.typing = Some(schedule::after(
                engine,
                "find in thread, typing",
                None,
                TYPING,
                move |engine| {
                    me.run(engine, |c, engine| {
                        c.typing = None;
                        let ask = c.find.due();
                        c.send(engine, ask);
                    });
                },
            ));
        }
        self.publish(engine);
    }

    fn send(&mut self, engine: &Engine, ask: Option<Ask>) {
        let Some(ask) = ask else {
            return;
        };
        schedule::clear(engine, &mut self.typing);
        schedule::clear(engine, &mut self.timeout);
        let number = ask.number;
        if self.outdated(engine, environment(&ask.thread)) {
            self.find.answered(number, Err(String::new()));
            return;
        }
        let me = self.me.clone();
        self.timeout = Some(schedule::after(
            engine,
            "find in thread, answer",
            None,
            TIMEOUT,
            move |engine| {
                me.run(engine, |c, engine| {
                    c.timeout = None;
                    c.answered(engine, number, Err("The search took too long.".into()));
                });
            },
        ));
        let me = self.me.clone();
        let environment = environment(&ask.thread).to_owned();
        let of = environment.clone();
        let connection = Self::connection(engine, &environment);
        self.mc.call(
            &environment,
            METHOD,
            payload(&ask),
            Box::new(move |engine, answer| {
                me.run_after(engine, move |c, engine| {
                    let answer = match answer {
                        Ok(answer) => Ok(found(&answer)),
                        // The bar says so itself, as long as it is so.
                        Err(error) if unserved(&error.message) => {
                            c.learned(engine, &of, connection, false);
                            Err(String::new())
                        }
                        Err(error) => Err(error.message),
                    };
                    c.answered(engine, number, answer);
                });
            }),
        );
    }

    fn answered(&mut self, engine: &Engine, number: u64, answer: Result<Found, String>) {
        let ask = self.find.answered(number, answer);
        self.rest(engine);
        self.send(engine, ask);
        self.arm_recount(engine);
        self.publish(engine);
    }

    /// With no search out there is no answer to time.
    fn rest(&mut self, engine: &Engine) {
        if self.find.out.is_none() {
            schedule::clear(engine, &mut self.timeout);
        }
    }

    fn publish(&mut self, engine: &Engine) {
        if !self.active {
            return;
        }
        let find = &self.find;
        if !find.is_open() {
            self.bridge.publish(engine, KEY, Json::Null);
            return;
        }
        let environment = environment(find.thread());
        let outdated = self.outdated(engine, environment);
        self.shown = (Self::connection(engine, environment), outdated);
        let place = find.found().and_then(|found| found.place.as_ref());
        self.bridge.publish(
            engine,
            KEY,
            json!({
                "threadKey": find.thread(),
                "query": find.text(),
                "total": find.found().map(|found| found.total),
                "index": place.and(find.found()).map(|found| found.index + 1),
                "entryId": place.map_or("", |place| place.entry.as_str()),
                "occurrence": place.map_or(0, |place| place.occurrence),
                "reveal": find.reveal(),
                "focus": self.focus,
                "error": if outdated { "" } else { find.error() },
                "outdated": outdated,
            }),
        );
    }
}

fn stream_offset(engine: &Engine, model: ObjectId) -> i64 {
    TimelineModel::read(engine, model, |t| t.cursor().offset).unwrap_or(0)
}

impl Controller for ThreadFind {
    fn new(init: Init<'_, Self>) -> Self {
        ThreadFind {
            bridge: init.bridge,
            me: init.me,
            mc: init.mc,
            active: false,
            find: Find::default(),
            focus: 0,
            known: HashMap::new(),
            shown: (0, false),
            offset: 0,
            observed: HashSet::new(),
            typing: None,
            recount: None,
            timeout: None,
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let refresh = |me: Me<ThreadFind>| {
            move |engine: &Engine| {
                let me = me.clone();
                Bridge::of(engine).defer(engine, move |engine| {
                    me.run(engine, |c, engine| c.refresh(engine));
                });
            }
        };
        let on_route = refresh(self.me.clone());
        self.bridge
            .watch(engine, "route", move |engine, _| on_route(engine));
        store::on_changed(engine, refresh(self.me.clone()));
        // The route comes before the thread's timeline does.
        let me = self.me.clone();
        threads::on_active_changed(engine, move |engine| {
            me.run_after(engine, |c, engine| {
                if c.find.is_open() {
                    c.observe(engine);
                }
            });
        });
        self.publish(engine);
        self.later(engine, |c, engine| c.refresh(engine));
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        let Some(action) = action.strip_prefix("threadFind.") else {
            return false;
        };
        let text = |field: &str| payload.get(field).and_then(Json::as_str).unwrap_or("");
        match action {
            "open" => self.open(engine),
            "close" => self.close(engine),
            "type" => self.typed(engine, text("text")),
            "next" | "previous" => {
                let ask = self.find.step(if action == "next" { 1 } else { -1 });
                self.send(engine, ask);
            }
            "reading" => self.find.reading(
                text("query"),
                Place {
                    entry: text("entryId").to_owned(),
                    occurrence: payload["occurrence"].as_u64().unwrap_or(0),
                },
            ),
            _ => return false,
        }
        true
    }
}
