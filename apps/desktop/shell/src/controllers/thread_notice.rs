//! `threadNotice`, desktop-qt's ThreadNoticeController: what the open
//! thread says above the composer, most pressing first:
//!
//! - A finished turn that left background work running (subagents, watch
//!   loops) says what it is waiting on and can stop it, as the web's
//!   background-work banner did (features/timeline/runs-and-queue.feature).
//!   Once the turn settles this is the only way left to stop that work. A
//!   stop the MC accepts may not have ended the work yet, so it reads
//!   "Stopping..." until the tasks it stopped end (work started since does
//!   not count), for up to [`STOP_WAIT_MS`], then Stop is offered again;
//!   one it refuses is told to the user.
//! - A Stop of the thread's turn the agent has not finished reads
//!   "Stopping" until the run really ends; once the MC gave up waiting for
//!   the agent it reads "Agent not responding to Stop" and offers Force
//!   stop, which ends the run and kills the thread's own agent
//!   (features/mc/orchestration/runs.feature, upstream's runStopNowItem).
//!   It comes first: the turn's background work stops with it.
//! - A settled thread says so, and can be un-settled from there, as the
//!   web's parked-thread banner did (features/threads/settle.feature).
//!   Sending a message un-settles it too; the MC does that.
//! - A snoozed thread says so, and wakes from there; at its wake time the
//!   notice turns into the woke one by itself
//!   (features/threads/snooze.feature).
//! - A thread that woke says so until the user dismisses it, or sends a
//!   message (the MC ends the snooze). Opening the thread acknowledges the
//!   wake in the thread list, so the wake seen on opening is kept here.
//!
//! Publishes `threadNotice`: null, or {threadKey, kind ("stop",
//! "background", "settled", "snoozed" or "woke"), title, label (the title
//! in a word or two, where there is little room), description, actionLabel
//! (empty: no action), busy}.
//!
//! Registers `thread.forceStop`, the keybinding command, the Thread menu's
//! Force Stop and the palette's: it runs `threadNotice.forceStop`, and is
//! enabled and listed only while the open thread offers Force stop.
//!
//! Actions: `threadNotice.forceStop` force stops the run the open
//! thread's unanswered Stop went to (`run.force-stop`); a refusal is the
//! thread's error. `threadNotice.stop` stops the open thread's background work,
//! reading "Stopping..." until that work ends or the wait is over.
//! `threadNotice.unsettle` un-settles the open thread; while the MC
//! answers, the notice reads "Un-settling..." for that thread only; a
//! refusal is a toast, and the thread stays settled. `threadNotice.wake`
//! wakes the open thread, and `threadNotice.dismissWoke` puts its woke
//! notice away, both as the thread's row does (Sidebar).

use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::time::Duration;

use ljos::prelude::{Engine, ObjectId};
use serde_json::json;

use crate::bridge::Bridge;
use crate::commands::Commands;
use crate::controller::{self, Controller, Init, Me};
use crate::controllers::navigation::{self, Route};
use crate::controllers::sidebar;
use crate::controllers::thread_error;
use crate::controllers::threads;
use crate::controllers::toasts::Toasts;
use crate::json::Json;
use crate::keybindings::command_label;
use crate::mc::Mc;
use crate::sidebar_model as model;
use crate::store;
use crate::thread_view::run_stop::{self, RunStop};
use crate::thread_view::timeline::Out;
use crate::thread_view::timeline_model::TimelineModel;

/// How long an accepted stop waits for the work it stopped to end before
/// Stop is offered again.
pub const STOP_WAIT_MS: i64 = 10_000;

/// The keybinding command that force stops the open thread's run.
pub const FORCE_STOP: &str = "thread.forceStop";

/// A stop of a thread's background work: the tasks it stopped, and once
/// the MC accepted it, until when it waits for them to end.
struct Stopping {
    tasks: HashSet<String>,
    /// 0 while the MC has not answered.
    deadline: i64,
}

pub struct ThreadNotice {
    bridge: Bridge,
    mc: Rc<dyn Mc>,
    me: Me<ThreadNotice>,
    active: bool,
    timer: Option<crate::schedule::Schedule>,
    /// Threads whose un-settle the MC has not answered yet.
    pending: HashSet<String>,
    /// Threads whose background work is being stopped, by thread key.
    stopping: HashMap<String, Stopping>,
    /// Threads whose Force stop the MC has not answered yet.
    force_stopping: HashSet<String>,
    /// The timelines whose turn changes republish.
    observed: HashSet<ObjectId>,
    /// The wake each opened thread had and whether the user dismissed it,
    /// by thread key, for as long as the thread has that wake.
    woke: HashMap<String, (String, bool)>,
    /// The open thread, while it is snoozed.
    asleep: Option<String>,
    /// Publishes again at the open thread's wake time.
    wake_timer: Option<crate::schedule::Schedule>,
}

fn later(
    engine: &Engine,
    me: &Me<ThreadNotice>,
    f: impl FnOnce(&mut ThreadNotice, &Engine) + 'static,
) {
    let me = me.clone();
    Bridge::of(engine).defer(engine, move |engine| me.run(engine, f));
}

fn open_key(engine: &Engine) -> String {
    match navigation::shown(engine) {
        Route::Thread(key) => key,
        _ => String::new(),
    }
}

fn settled(engine: &Engine, key: &str) -> bool {
    if key.is_empty() {
        return false;
    }
    store::with(engine, |s| {
        s.thread(key).is_some_and(|thread| {
            s.capabilities(&thread.environment_id).settlement
                && thread.settled_override.as_deref() == Some("settled")
        })
    })
}

/// When the thread is snoozed until, in ms; none for one that is awake.
fn snoozed_until(engine: &Engine, key: &str) -> Option<i64> {
    let now = sidebar::now_ms(engine);
    store::with(engine, |s| {
        let thread = s.thread(key)?;
        if !model::effective_snoozed(&thread, now) {
            return None;
        }
        model::parse_iso(thread.snoozed_until.as_deref())
    })
}

/// What the thread's finished turn left running, by description (else its
/// task id); none while a turn runs, when stopping the turn stops them.
fn background_tasks(engine: &Engine, key: &str) -> Vec<String> {
    if key.is_empty() {
        return Vec::new();
    }
    store::with(engine, |s| {
        let Some(thread) = s.thread(key) else {
            return Vec::new();
        };
        if thread.active_run_id.is_some() {
            return Vec::new();
        }
        s.thread_row(key)
            .and_then(|row| row.get("pendingBackgroundTasks"))
            .and_then(Json::as_array)
            .map(|tasks| {
                tasks
                    .iter()
                    .map(|task| {
                        let description =
                            task.get("description").and_then(Json::as_str).unwrap_or("");
                        if description.is_empty() {
                            task.get("taskId")
                                .and_then(Json::as_str)
                                .unwrap_or("")
                                .to_owned()
                        } else {
                            description.to_owned()
                        }
                    })
                    .collect()
            })
            .unwrap_or_default()
    })
}

/// The task ids the MC's row of the thread still lists as running.
fn pending_task_ids(engine: &Engine, key: &str) -> HashSet<String> {
    store::with(engine, |s| {
        s.thread_row(key)
            .and_then(|row| row.get("pendingBackgroundTasks"))
            .and_then(Json::as_array)
            .map(|tasks| {
                tasks
                    .iter()
                    .filter_map(|task| task.get("taskId").and_then(Json::as_str).map(str::to_owned))
                    .collect()
            })
            .unwrap_or_default()
    })
}

/// Whether the open thread `key` offers Force stop: the agent did not
/// answer its Stop.
pub fn force_stoppable(engine: &Engine, key: &str) -> bool {
    run_stop(engine, key).is_some_and(|stop| stop.unresponsive)
}

/// The open thread's Stop in progress: none for a Stop of background work
/// that has ended, which the background notice tells.
fn run_stop(engine: &Engine, key: &str) -> Option<RunStop> {
    if key.is_empty() || threads::active(engine) != key {
        return None;
    }
    let timeline = threads::timeline(engine)?;
    TimelineModel::read(engine, timeline, |t| {
        run_stop::present(t.entities("run"), t.entities("turn-item"))
    })
    .flatten()
    .filter(|stop| !stop.background || !pending_task_ids(engine, key).is_empty())
}

impl ThreadNotice {
    /// Follows the shown thread's turn, then publishes.
    fn refresh(&mut self, engine: &Engine) {
        if let Some(timeline) = threads::timeline(engine)
            && self.observed.insert(timeline)
        {
            let me = self.me.clone();
            TimelineModel::observe(engine, timeline, move |engine, out| {
                if matches!(out, Out::TurnChanged) {
                    later(engine, &me, |c, e| c.publish(e));
                }
            });
        }
        self.publish(engine);
    }

    /// Whether the open thread `key` still says it woke: the wake it was
    /// opened with, which opening it acknowledged, or the one it had while
    /// open (`watched`), until dismissed.
    fn woke(&mut self, engine: &Engine, key: &str, watched: bool) -> bool {
        let now = sidebar::now_ms(engine);
        let (wake, unseen) = store::with(engine, |s| {
            let Some(thread) = s.thread(key) else {
                return (None, false);
            };
            // As in the thread list: no marker without visit tracking, nor
            // on a thread settled by hand.
            if !s.capabilities(&thread.environment_id).visited_tracking
                || thread.settled_override.as_deref() == Some("settled")
            {
                return (None, false);
            }
            (
                model::woke_at(&thread, now),
                model::visible_woke_at(&thread, now).is_some(),
            )
        });
        let Some(wake) = wake else {
            self.woke.remove(key);
            return false;
        };
        match self.woke.get(key) {
            Some((kept, dismissed)) if *kept == wake => !dismissed,
            // Being open visits a thread, so a wake seen happen may already
            // count as seen.
            _ if unseen || watched => {
                self.woke.insert(key.to_owned(), (wake, false));
                true
            }
            _ => {
                self.woke.remove(key);
                false
            }
        }
    }

    /// Publishes again once the open thread, snoozed `until`, wakes.
    fn wait_for_wake(&mut self, engine: &Engine, until: Option<i64>) {
        crate::schedule::clear(engine, &mut self.wake_timer);
        let Some(until) = until else {
            return;
        };
        let me = self.me.clone();
        self.wake_timer = Some(crate::controller::after(
            engine,
            "thread notice wake",
            Duration::from_millis((until - sidebar::now_ms(engine)).max(1).unsigned_abs()),
            move |engine| {
                me.run(engine, |c, e| {
                    c.wake_timer = None;
                    c.publish(e);
                });
            },
        ));
    }

    fn publish(&mut self, engine: &Engine) {
        if !self.active {
            return;
        }
        let key = open_key(engine);
        let snoozed = snoozed_until(engine, &key);
        self.wait_for_wake(engine, snoozed);
        let watched = self.asleep.take().is_some_and(|asleep| asleep == key);
        let woke = self.woke(engine, &key, watched);
        self.asleep = snoozed.is_some().then(|| key.clone());
        let stop = run_stop(engine, &key);
        let forceable = stop.as_ref().is_some_and(|stop| stop.unresponsive)
            && !self.force_stopping.contains(&key);
        let commands = Commands::of(engine);
        commands.set_enabled(engine, FORCE_STOP, forceable);
        commands.set_listed(engine, FORCE_STOP, forceable);
        if let Some(stop) = stop {
            let busy = self.force_stopping.contains(&key);
            let (title, description, action) = if !stop.unresponsive {
                ("Stopping", "", "")
            } else {
                (
                    "Agent not responding to Stop",
                    "It may be short on memory. Force stop kills its processes.",
                    if busy {
                        "Force stopping..."
                    } else {
                        "Force stop"
                    },
                )
            };
            self.bridge.publish(
                engine,
                "threadNotice",
                json!({
                    "threadKey": key,
                    "kind": "stop",
                    "title": title,
                    "label": title,
                    "description": description,
                    "actionLabel": action,
                    "busy": busy,
                }),
            );
            return;
        }
        let tasks = background_tasks(engine, &key);
        if !tasks.is_empty() {
            let busy = self.stopping.contains_key(&key);
            let title = if tasks.len() == 1 {
                "Waiting on background task".to_owned()
            } else {
                format!("Waiting on {} background tasks", tasks.len())
            };
            self.bridge.publish(
                engine,
                "threadNotice",
                json!({
                    "threadKey": key,
                    "kind": "background",
                    "title": title,
                    "label": title,
                    "description": tasks.join(", "),
                    "actionLabel": if busy { "Stopping..." } else { "Stop" },
                    "busy": busy,
                }),
            );
            return;
        }
        if !settled(engine, &key) {
            let said = if snoozed.is_some() {
                json!({
                    "threadKey": key,
                    "kind": "snoozed",
                    "title": "This thread is snoozed",
                    "label": "Snoozed",
                    "description": "Send a message to wake it",
                    "actionLabel": "Wake now",
                    "busy": false,
                })
            } else if woke {
                json!({
                    "threadKey": key,
                    "kind": "woke",
                    "title": "Thread woke from snooze",
                    "label": "Woke from snooze",
                    "description": "Send a message to continue",
                    "actionLabel": "Dismiss",
                    "busy": false,
                })
            } else {
                Json::Null
            };
            self.bridge.publish(engine, "threadNotice", said);
            return;
        }
        let busy = self.pending.contains(&key);
        self.bridge.publish(
            engine,
            "threadNotice",
            json!({
                "threadKey": key,
                "kind": "settled",
                "title": "This thread is settled",
                "label": "Settled",
                "description": "Send a message to unsettle",
                "actionLabel": if busy { "Un-settling..." } else { "Un-settle" },
                "busy": busy,
            }),
        );
    }

    /// Forgets the accepted stops whose tasks have all ended or whose
    /// wait is over, and arms the timer for the next deadline.
    fn settle_stops(&mut self, engine: &Engine) {
        let now = sidebar::now_ms(engine);
        let mut next: i64 = 0;
        self.stopping.retain(|key, stopping| {
            if stopping.deadline == 0 {
                return true;
            }
            if stopping.deadline <= now
                || pending_task_ids(engine, key).is_disjoint(&stopping.tasks)
            {
                return false;
            }
            if next == 0 || stopping.deadline < next {
                next = stopping.deadline;
            }
            true
        });
        if let Some(timer) = self.timer.take() {
            timer.cancel(engine);
        }
        if next != 0 {
            let me = self.me.clone();
            self.timer = Some(crate::schedule::at(
                engine,
                "thread notice",
                None,
                engine.now() + Duration::from_millis((next - now).max(0) as u64),
                move |engine| {
                    me.run(engine, |c, e| {
                        c.timer = None;
                        c.settle_stops(e);
                        c.publish(e);
                    });
                },
            ));
        }
    }

    /// Stops that have waited STOP_WAIT_MS give up; the timer calls it at
    /// the next deadline.
    pub fn expire(&mut self, engine: &Engine) {
        self.settle_stops(engine);
        self.publish(engine);
    }

    /// Force stops the run the open thread's unanswered Stop went to, so a
    /// Force stop cannot reach a newer run.
    fn force_stop(&mut self, engine: &Engine, key: &str) {
        let Some(stop) = run_stop(engine, key) else {
            return;
        };
        if !stop.unresponsive || self.force_stopping.contains(key) {
            return;
        }
        let Some(thread) = store::with(engine, |s| s.thread(key)) else {
            return;
        };
        self.force_stopping.insert(key.to_owned());
        self.publish(engine);
        let me = self.me.clone();
        let key_owned = key.to_owned();
        self.mc.dispatch_command(
            &thread.environment_id,
            json!({"type": "run.force-stop", "threadId": thread.id, "runId": stop.run_id}),
            Box::new(move |engine, result| {
                me.run(engine, |c, e| {
                    c.force_stopping.remove(&key_owned);
                    if let Err(error) = result {
                        let message = if error.message.is_empty() {
                            "Could not force stop the agent.".to_owned()
                        } else {
                            error.message.clone()
                        };
                        thread_error::report(e, &key_owned, &message);
                    }
                    c.publish(e);
                });
            }),
        );
    }

    /// Interrupts the thread, as the web did: with no run named, the MC
    /// stops what its provider session still has running.
    fn stop(&mut self, engine: &Engine, key: &str) {
        if background_tasks(engine, key).is_empty() || self.stopping.contains_key(key) {
            return;
        }
        let Some(thread) = store::with(engine, |s| s.thread(key)) else {
            return;
        };
        self.stopping.insert(
            key.to_owned(),
            Stopping {
                tasks: pending_task_ids(engine, key),
                deadline: 0,
            },
        );
        self.publish(engine);
        let me = self.me.clone();
        let key_owned = key.to_owned();
        self.mc.dispatch_command(
            &thread.environment_id,
            json!({"type": "run.interrupt", "threadId": thread.id}),
            Box::new(move |engine, result| {
                me.run(engine, |c, e| {
                    match result {
                        Err(error) => {
                            c.stopping.remove(&key_owned);
                            let message = if error.message.is_empty() {
                                "Failed to stop background work.".to_owned()
                            } else {
                                error.message.clone()
                            };
                            thread_error::report(e, &key_owned, &message);
                        }
                        Ok(_) => {
                            if let Some(stopping) = c.stopping.get_mut(&key_owned) {
                                stopping.deadline = sidebar::now_ms(e) + STOP_WAIT_MS;
                            }
                        }
                    }
                    c.settle_stops(e);
                    c.publish(e);
                });
            }),
        );
    }
}

impl Controller for ThreadNotice {
    fn new(init: Init<'_, Self>) -> Self {
        ThreadNotice {
            bridge: init.bridge,
            mc: init.mc,
            me: init.me,
            active: false,
            timer: None,
            pending: HashSet::new(),
            stopping: HashMap::new(),
            force_stopping: HashSet::new(),
            observed: HashSet::new(),
            woke: HashMap::new(),
            asleep: None,
            wake_timer: None,
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let commands = Commands::of(engine);
        commands.add(engine, FORCE_STOP, &command_label(FORCE_STOP), |engine| {
            Bridge::of(engine).dispatch(engine, "threadNotice.forceStop", Json::Null);
        });
        commands.set_terms(FORCE_STOP, &["kill", "agent", "not responding"]);
        let me = self.me.clone();
        self.bridge.watch(engine, "route", move |e, _| {
            later(e, &me, |c, e| c.refresh(e));
        });
        let me = self.me.clone();
        store::on_changed(engine, move |e| {
            later(e, &me, |c, e| {
                c.settle_stops(e);
                c.refresh(e);
            });
        });
        self.refresh(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, _payload: &Json) -> bool {
        if !self.active {
            return false;
        }
        if action == "threadNotice.forceStop" {
            let key = open_key(engine);
            self.force_stop(engine, &key);
            return true;
        }
        if action == "threadNotice.stop" {
            let key = open_key(engine);
            self.stop(engine, &key);
            return true;
        }
        if action == "threadNotice.wake" {
            let key = open_key(engine);
            if snoozed_until(engine, &key).is_some() {
                self.bridge
                    .dispatch(engine, "thread.unsnooze", json!({"key": key}));
            }
            return true;
        }
        if action == "threadNotice.dismissWoke" {
            let key = open_key(engine);
            let unseen = store::with(engine, |s| {
                s.thread(&key).is_some_and(|thread| {
                    model::visible_woke_at(&thread, sidebar::now_ms(engine)).is_some()
                })
            });
            if let Some((_, dismissed)) = self.woke.get_mut(&key) {
                *dismissed = true;
            }
            if unseen {
                self.bridge
                    .dispatch(engine, "thread.wokeDismiss", json!({"key": key}));
            }
            self.publish(engine);
            return true;
        }
        if action != "threadNotice.unsettle" {
            return false;
        }
        let key = open_key(engine);
        if !settled(engine, &key) || self.pending.contains(&key) {
            return true;
        }
        self.pending.insert(key.clone());
        self.publish(engine);
        let (environment, thread) = match key.split_once(':') {
            Some((environment, thread)) => (environment.to_owned(), thread.to_owned()),
            None => (String::new(), key.clone()),
        };
        let me = self.me.clone();
        self.mc.dispatch_command(
            &environment,
            json!({"type": "thread.unsettle", "threadId": thread, "reason": "user"}),
            Box::new(move |engine, result| {
                me.run(engine, |c, e| {
                    c.pending.remove(&key);
                    if let Err(error) = result {
                        controller::with::<Toasts, _>(e, |t, e| {
                            t.error(e, "Failed to un-settle thread", &error.message);
                        });
                    }
                    c.publish(e);
                });
            }),
        );
        true
    }
}
