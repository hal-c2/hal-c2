//! The thread a notification or a link asked for, until the phone has it:
//! it opens by itself once its environment lists it, and until then a toast
//! says that it is opening, or that it is unavailable for now with a way to
//! reconnect (features/mobile/offline-and-lifecycle.feature). Closing the
//! toast gives the thread up, so nothing opens in front of the user later.
//!
//! Also says so when the thread on screen is deleted elsewhere: the phone
//! goes home then ([`Navigation`]), which alone would look like a glitch.

use std::cell::Cell;
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::controller::{self, Controller, Init, Me};
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::toasts::{Action, DEFAULT_TIMEOUT_MS, Toasts};
use hal_c2_shell::json::Json;
use hal_c2_shell::store;
use ljos::prelude::Engine;
use serde_json::json;

/// How the environment stands while a thread is waited for.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Reach {
    /// Still loading, or a connection that has not had its chance yet.
    #[default]
    Opening,
    /// The connection failed; the client tries again on its own.
    Down,
    /// Connected, everything loaded, and the thread is not there.
    Missing,
}

/// What the user is told of the thread waited for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Notice {
    Opening,
    Unavailable,
    Missing,
}

/// What follows from a look at the thread waited for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Step {
    /// Nothing is waited for: no notice stays.
    Idle,
    Tell(Notice),
    Open(String),
}

/// The thread waited for, one at a time: the last one asked for.
#[derive(Debug, Default)]
pub struct Waiting {
    key: String,
}

impl Waiting {
    pub fn ask(&mut self, key: &str) {
        self.key = key.to_owned();
    }

    pub fn give_up(&mut self) {
        self.key.clear();
    }

    /// The thread waited for, "" for none.
    pub fn key(&self) -> &str {
        &self.key
    }

    /// `listed` is the key the thread waited for is listed under, if it is:
    /// it opens, once.
    pub fn look(&mut self, listed: Option<String>, reach: Reach) -> Step {
        if self.key.is_empty() {
            return Step::Idle;
        }
        if let Some(key) = listed {
            self.key.clear();
            return Step::Open(key);
        }
        Step::Tell(match reach {
            Reach::Opening => Notice::Opening,
            Reach::Down => Notice::Unavailable,
            Reach::Missing => Notice::Missing,
        })
    }
}

/// `connection` as the wait reads it; `synchronized` is whether the rows
/// that came are all there are.
fn reach(connection: &Json, synchronized: bool) -> Reach {
    if connection["settling"] == Json::Bool(true) {
        return Reach::Opening;
    }
    match connection["phase"].as_str().unwrap_or_default() {
        "reconnecting" | "offline" | "refused" | "blocked" | "problem" => Reach::Down,
        "connected" if synchronized => Reach::Missing,
        _ => Reach::Opening,
    }
}

pub struct PendingThread {
    bridge: Bridge,
    me: Me<PendingThread>,
    waiting: Waiting,
    /// The toast shown, and what it says.
    toast: Option<(String, Notice)>,
    queued: Rc<Cell<bool>>,
}

/// Opens the thread `key` now, or once the phone has it.
pub fn open(engine: &Engine, key: &str) {
    controller::with::<PendingThread, _>(engine, |c, engine| {
        c.waiting.ask(key);
        c.update(engine);
    });
}

/// The environment was forgotten: its thread is waited for no more.
pub fn forget(engine: &Engine) {
    controller::with::<PendingThread, _>(engine, |c, engine| {
        c.waiting.give_up();
        c.update(engine);
    });
}

impl PendingThread {
    fn update(&mut self, engine: &Engine) {
        // One from before the thread moved opens it where it lives now.
        let (listed, synchronized) = store::with(engine, |store| {
            let key = store.located(self.waiting.key());
            (store.thread(&key).map(|_| key), store.synchronized())
        });
        let connection = self
            .bridge
            .published(engine, "connection")
            .unwrap_or_default();
        match self.waiting.look(listed, reach(&connection, synchronized)) {
            Step::Idle => self.untell(engine),
            Step::Tell(notice) => self.tell(engine, notice, &connection),
            Step::Open(key) => {
                self.untell(engine);
                controller::with::<Navigation, _>(engine, |navigation, engine| {
                    if *navigation.route() != Route::Thread(key.clone()) {
                        navigation.open(engine, Route::Thread(key));
                    }
                });
            }
        }
    }

    fn untell(&mut self, engine: &Engine) {
        if let Some((id, _)) = self.toast.take() {
            controller::with::<Toasts, _>(engine, |toasts, e| toasts.dismiss(e, &id));
        }
    }

    fn tell(&mut self, engine: &Engine, notice: Notice, connection: &Json) {
        if self.toast.as_ref().is_some_and(|(_, told)| *told == notice) {
            return;
        }
        let label = match connection["label"].as_str() {
            Some(label) if !label.is_empty() => label.to_owned(),
            _ => "its environment".to_owned(),
        };
        let (kind, title, description) = match notice {
            Notice::Opening => ("loading", "Opening the thread…", String::new()),
            Notice::Unavailable => (
                "warning",
                "Thread unavailable for now",
                format!("It opens by itself once {label} is back."),
            ),
            Notice::Missing => (
                "warning",
                "Thread unavailable",
                format!("{label} does not list it. It opens by itself if it turns up."),
            ),
        };
        let actions = if notice == Notice::Opening {
            Vec::new()
        } else {
            vec![
                Action::new("Reconnect", |engine: &Engine| {
                    Bridge::of(engine).dispatch(engine, "connection.retry", json!({}));
                })
                .keeping_toast(),
            ]
        };
        let shown = self.toast.take().map(|(id, _)| id);
        let id = controller::with::<Toasts, _>(engine, |toasts, e| {
            if let Some(id) = shown
                && toasts.replace(e, &id, kind, title, &description, actions.clone(), 0)
            {
                return id;
            }
            toasts.show_actions(e, kind, title, &description, actions, 0)
        });
        self.toast = id.map(|id| (id, notice));
    }

    fn closed(&mut self, engine: &Engine, id: &str) {
        if self.toast.as_ref().is_some_and(|(shown, _)| shown == id) {
            self.waiting.give_up();
            self.update(engine);
        }
    }
}

/// Looks again once the change in progress is over, however much it says.
fn later(engine: &Engine, me: &Me<PendingThread>, queued: &Rc<Cell<bool>>) {
    if queued.replace(true) {
        return;
    }
    let (me, queued) = (me.clone(), queued.clone());
    Bridge::of(engine).defer(engine, move |engine| {
        queued.set(false);
        me.run(engine, |c, e| c.update(e));
    });
}

impl Controller for PendingThread {
    fn new(init: Init<'_, Self>) -> Self {
        PendingThread {
            bridge: init.bridge,
            me: init.me,
            waiting: Waiting::default(),
            toast: None,
            queued: Rc::default(),
        }
    }

    fn activate(&mut self, engine: &Engine) {
        let (me, queued) = (self.me.clone(), self.queued.clone());
        self.bridge.watch(engine, "connection", move |engine, _| {
            later(engine, &me, &queued);
        });
        let (me, queued) = (self.me.clone(), self.queued.clone());
        store::on_changed(engine, move |engine| later(engine, &me, &queued));
        let me = self.me.clone();
        controller::with::<Toasts, _>(engine, |toasts, _| {
            toasts.on_closed_by_user(move |engine, id| {
                me.run(engine, |c, e| c.closed(e, id));
            });
        });
        controller::with::<Navigation, _>(engine, |navigation, _| {
            navigation.on_thread_gone(|engine| {
                controller::with::<Toasts, _>(engine, |toasts, e| {
                    toasts.show(
                        e,
                        "info",
                        "This thread was deleted or is no longer available",
                        "",
                        None,
                        DEFAULT_TIMEOUT_MS,
                    );
                });
            });
        });
    }
}
