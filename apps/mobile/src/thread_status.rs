//! `threadStatus`: the line above the open thread's composer that says why
//! the conversation may not be current: how the connection stands, that its
//! messages are loading or catching up, or that the agent is compacting it
//! (features/mobile/offline-and-lifecycle.feature). The turn's subagents
//! (`TurnAgents`) and the thread's notices (ThreadNotice) have lines of their
//! own.
//!
//! Publishes `threadStatus`: null, or {text, retry (a tap tries the
//! connection again, `connection.retry`)}. The connection is
//! ConnectionHealth's, so a reconnect it still holds back is not said here
//! either.

use std::cell::Cell;
use std::collections::HashSet;
use std::time::Duration;

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::controller::{self, Controller, Init, Me};
use hal_c2_shell::controllers::navigation::{self, Route};
use hal_c2_shell::controllers::threads;
use hal_c2_shell::json::Json;
use hal_c2_shell::schedule::Held;
use hal_c2_shell::thread_view::timeline::Out;
use hal_c2_shell::thread_view::timeline_model::TimelineModel;
use ljos::prelude::{Engine, ObjectId};
use serde_json::json;

/// How long a reconnect goes on in front of the user before it reads as a
/// failure.
pub const FAILED_AFTER_MS: i64 = 5_000;
/// How long a conversation loads before the line says so: most are there
/// at once, and a line that comes and goes moves the composer.
pub const LOADING_AFTER_MS: i64 = 300;

/// How the connection stands for the line, from `connection`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Link {
    /// Connected, or a reconnect ConnectionHealth still holds back.
    #[default]
    Up,
    Connecting,
    /// Trying again after a failure.
    Retrying,
    Offline,
    /// The environment speaks another version.
    Unsupported,
    Refused,
}

/// How much of the conversation there is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Conversation {
    #[default]
    Live,
    /// Nothing to show yet.
    Loading,
    /// This device's copy, while the environment sends the rest.
    CatchingUp,
}

/// What the line is read from.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Seen {
    /// The open thread, "" for none.
    pub thread: String,
    pub link: Link,
    pub environment: String,
    pub conversation: Conversation,
    pub compacting: bool,
}

/// The line, and when it reads differently with nothing else changing.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Line {
    pub text: String,
    pub retry: bool,
    pub until: Option<i64>,
}

/// Since when, in front of the user, the connection and the conversation
/// have been on their way.
#[derive(Debug, Default)]
pub struct ThreadStatus {
    thread: String,
    reconnecting: Option<i64>,
    loading: Option<i64>,
}

impl ThreadStatus {
    pub fn see(&mut self, seen: &Seen, now: i64) -> Line {
        if seen.thread != self.thread {
            *self = ThreadStatus {
                thread: seen.thread.clone(),
                ..ThreadStatus::default()
            };
        }
        let since = |slot: &mut Option<i64>, on: bool| {
            if on {
                Some(*slot.get_or_insert(now))
            } else {
                *slot = None;
                None
            }
        };
        let reconnecting = since(
            &mut self.reconnecting,
            matches!(seen.link, Link::Connecting | Link::Retrying),
        );
        let loading = since(
            &mut self.loading,
            seen.link == Link::Up && seen.conversation != Conversation::Live,
        );
        if seen.thread.is_empty() {
            return Line::default();
        }
        let name = &seen.environment;
        let connection = |text: String, retry: bool| Line {
            text,
            retry,
            until: None,
        };
        match seen.link {
            Link::Up => {}
            Link::Offline => return connection("You are offline".to_owned(), false),
            Link::Unsupported => return connection("Client not supported".to_owned(), true),
            Link::Refused => return connection(format!("Failed to connect to {name}"), true),
            Link::Connecting | Link::Retrying => {
                let fails_at = reconnecting.unwrap_or(now) + FAILED_AFTER_MS;
                if seen.link == Link::Retrying && now >= fails_at {
                    return connection(format!("Failed to connect. Retrying {name}..."), true);
                }
                return Line {
                    text: format!("Reconnecting to {name}..."),
                    retry: true,
                    until: (now < fails_at).then_some(fails_at),
                };
            }
        }
        if let Some(loading) = loading {
            let says_at = loading + LOADING_AFTER_MS;
            if now < says_at {
                return Line {
                    until: Some(says_at),
                    ..Line::default()
                };
            }
            return connection(
                if seen.conversation == Conversation::Loading {
                    "Loading messages..."
                } else {
                    "Syncing messages..."
                }
                .to_owned(),
                false,
            );
        }
        if seen.compacting {
            return connection("Compacting…".to_owned(), false);
        }
        Line::default()
    }
}

/// `connection` as the line reads it.
fn link(connection: &Json) -> Link {
    if connection["settling"] == Json::Bool(true) {
        return Link::Up;
    }
    match connection["phase"].as_str().unwrap_or_default() {
        "connecting" => Link::Connecting,
        "reconnecting" => Link::Retrying,
        "offline" => Link::Offline,
        "blocked" if connection["unsupported"] == Json::Bool(true) => Link::Unsupported,
        "blocked" | "refused" => Link::Refused,
        _ => Link::Up,
    }
}

/// The controller: feeds [`ThreadStatus`] the open thread.
pub struct ThreadStatusLine {
    bridge: Bridge,
    me: Me<ThreadStatusLine>,
    status: ThreadStatus,
    timer: Held,
    /// The timelines whose status changes publish again.
    observed: HashSet<ObjectId>,
    queued: std::rc::Rc<Cell<bool>>,
}

impl ThreadStatusLine {
    fn publish(&mut self, engine: &Engine) {
        let thread = match navigation::shown(engine) {
            Route::Thread(key) => key,
            _ => String::new(),
        };
        let timeline = threads::timeline(engine).filter(|_| threads::active(engine) == thread);
        if let Some(timeline) = timeline
            && self.observed.insert(timeline)
        {
            let (me, queued) = (self.me.clone(), self.queued.clone());
            TimelineModel::observe(engine, timeline, move |engine, out| {
                if matches!(
                    out,
                    Out::StatusChanged | Out::CountChanged | Out::WorkingChanged
                ) {
                    later(engine, &me, &queued);
                }
            });
        }
        let (conversation, compacting) = timeline
            .and_then(|model| {
                TimelineModel::read(engine, model, |t| {
                    let conversation = match (t.status(), t.row_count()) {
                        ("loading", 0) => Conversation::Loading,
                        ("loading", _) => Conversation::CatchingUp,
                        _ => Conversation::Live,
                    };
                    (conversation, t.compacting())
                })
            })
            .unwrap_or_default();
        let connection = self
            .bridge
            .published(engine, "connection")
            .unwrap_or_default();
        let now = millis(engine);
        let seen = Seen {
            compacting,
            link: link(&connection),
            environment: connection["label"].as_str().unwrap_or_default().to_owned(),
            thread,
            conversation,
        };
        let line = self.status.see(&seen, now);
        self.timer.cancel(engine);
        if let Some(until) = line.until {
            let me = self.me.clone();
            let wait = Duration::from_millis((until - now).max(1).unsigned_abs());
            self.timer.hold(
                engine,
                controller::after(engine, "thread status", wait, move |engine| {
                    me.run(engine, |c, e| c.publish(e));
                }),
            );
        }
        self.bridge.publish(
            engine,
            "threadStatus",
            if line.text.is_empty() {
                Json::Null
            } else {
                json!({"text": line.text, "retry": line.retry})
            },
        );
    }
}

/// The engine's clock in ms, which only moves forward.
fn millis(engine: &Engine) -> i64 {
    i64::try_from(engine.now().as_micros() / 1000).unwrap_or(i64::MAX)
}

/// Publishes once the change in progress is over, however much it says.
fn later(engine: &Engine, me: &Me<ThreadStatusLine>, queued: &std::rc::Rc<Cell<bool>>) {
    if queued.replace(true) {
        return;
    }
    let (me, queued) = (me.clone(), queued.clone());
    Bridge::of(engine).defer(engine, move |engine| {
        queued.set(false);
        me.run(engine, |c, e| c.publish(e));
    });
}

impl Controller for ThreadStatusLine {
    fn new(init: Init<'_, Self>) -> Self {
        ThreadStatusLine {
            bridge: init.bridge,
            me: init.me,
            status: ThreadStatus::default(),
            timer: Held::default(),
            observed: HashSet::new(),
            queued: std::rc::Rc::default(),
        }
    }

    fn activate(&mut self, engine: &Engine) {
        for key in ["route", "connection"] {
            let (me, queued) = (self.me.clone(), self.queued.clone());
            self.bridge
                .watch(engine, key, move |engine, _| later(engine, &me, &queued));
        }
        let (me, queued) = (self.me.clone(), self.queued.clone());
        threads::on_active_changed(engine, move |engine| later(engine, &me, &queued));
        self.publish(engine);
    }
}
