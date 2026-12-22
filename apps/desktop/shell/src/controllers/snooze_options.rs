//! `snoozeOptions`: Settings → Snooze options, the snooze choices every
//! client of the environment offers (the MC's `snoozeOptions`, read and
//! written as [`crate::sidebar_model::snooze_options`] does). The page adds,
//! changes, removes and resets them; every save is the whole list through
//! `hal-c2.writeSettings` ([`Settings::change`]), so the MC's cap and shape
//! apply. A reset removes the key, which is the five defaults.
//!
//! Publishes `snoozeOptions`: {ready (the MC's settings are read), options:
//! [{label}], count, max, custom (the user's own list, not the defaults),
//! editing (the row being changed, or -1), adding, status, error (whether
//! `status` is a refusal), formats (how an option is written), busy}.
//!
//! Actions: `snoozeOptions.add` asks for a new option, or is refused at
//! [`snooze_options::MAX`] before anything is asked; `snoozeOptions.edit`
//! {index} asks to change one; `snoozeOptions.submit` {text} saves what was
//! asked for (a text that is no option keeps the question open, and an
//! option another row already holds is not saved again);
//! `snoozeOptions.cancel`; `snoozeOptions.remove` {index}, refused before
//! anything is saved when it is the last option; `snoozeOptions.reset`.

use std::cell::RefCell;
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::{Map, Value, json};

use crate::bridge::Bridge;
use crate::controller::{Controller, Init, Me};
use crate::controllers::settings::Settings;
use crate::json::Json;
use crate::sidebar_model::snooze_options::{self, SnoozeOption};

const KEY: &str = "snoozeOptions";

/// How an option is written, for a text that is not one.
pub const FORMATS: &str = "Write an option as a span (\"In 2 hours\", \"45m\", \"In 3 days\") or a day and time (\"Tomorrow at 21:00\", \"Monday 18:00\", \"Today at 18:00\").";

/// Why a ninth option is refused.
pub fn full() -> String {
    format!(
        "No more than {} snooze options can be kept.",
        snooze_options::MAX
    )
}

pub const RESET: &str = "Snooze options reset to the defaults.";

/// Why a change to a row is refused: another client changed it first.
pub const GONE: &str = "That option was changed elsewhere; nothing was saved.";

/// Why the last option is not removed: a menu with no choices is no menu,
/// and a reset is the way back to the defaults (the MC refuses an empty list
/// with the same words).
pub const LAST: &str =
    "At least one snooze option must be kept; reset them to bring back the defaults.";

/// Why an option already kept is not added again.
pub fn already(option: &SnoozeOption) -> String {
    format!(
        "\"{}\" is already a snooze option.",
        snooze_options::label(option)
    )
}

/// Whether `options` holds `option`, named the same (as the TUI compares
/// them), in a row other than `except`.
fn holds(options: &[SnoozeOption], option: &SnoozeOption, except: Option<usize>) -> bool {
    let label = snooze_options::label(option);
    options
        .iter()
        .enumerate()
        .any(|(index, kept)| Some(index) != except && snooze_options::label(kept) == label)
}

/// One change the page asks for, applied to the list the MC holds when it
/// is saved, so a save another client made first is kept (a stale save is
/// applied again to the list as it is then).
#[derive(Clone, Debug)]
enum Change {
    Add(SnoozeOption),
    /// Row `index`, while it still holds `was`.
    Replace {
        index: usize,
        was: SnoozeOption,
        now: SnoozeOption,
    },
    Remove {
        index: usize,
        was: SnoozeOption,
    },
    /// Back to the defaults: the key removed.
    Reset,
}

impl Change {
    /// `settings` with the change made, or why it cannot be.
    fn apply(&self, settings: &Map<String, Value>) -> Result<Map<String, Value>, String> {
        let mut settings = settings.clone();
        let mut options = snooze_options::read(settings.get(KEY));
        match self {
            Change::Reset => {
                settings.remove(KEY);
                return Ok(settings);
            }
            // Another client added it first: kept once, nothing to save.
            Change::Add(option) if holds(&options, option, None) => return Ok(settings),
            Change::Add(_) if options.len() >= snooze_options::MAX => return Err(full()),
            Change::Add(option) => options.push(option.clone()),
            Change::Replace { index, now, .. } if holds(&options, now, Some(*index)) => {
                return Err(already(now));
            }
            Change::Replace { index, was, now } if options.get(*index) == Some(was) => {
                options[*index] = now.clone();
            }
            Change::Remove { .. } if options.len() <= 1 => return Err(LAST.to_owned()),
            Change::Remove { index, was } if options.get(*index) == Some(was) => {
                options.remove(*index);
            }
            Change::Replace { .. } | Change::Remove { .. } => return Err(GONE.to_owned()),
        }
        let list = options.iter().map(snooze_options::to_json).collect();
        settings.insert(KEY.to_owned(), Value::Array(list));
        Ok(settings)
    }
}

pub struct SnoozeOptions {
    bridge: Bridge,
    me: Me<SnoozeOptions>,
    active: bool,
    adding: bool,
    // The row being changed and what it held when asked, or none.
    editing: Option<(usize, SnoozeOption)>,
    status: String,
    error: bool,
    // Saves sent and not yet answered.
    saving: usize,
}

/// The options the environment keeps now.
fn held(engine: &Engine) -> Vec<SnoozeOption> {
    snooze_options::read(Settings::of(engine).value(KEY).as_ref())
}

/// Row `index` of the options kept now, with what it holds.
fn row(engine: &Engine, index: Option<usize>) -> Option<(usize, SnoozeOption)> {
    let index = index?;
    Some((index, held(engine).get(index)?.clone()))
}

impl SnoozeOptions {
    fn publish(&self, engine: &Engine) {
        let settings = Settings::of(engine);
        let options = held(engine);
        let rows: Vec<Value> = options
            .iter()
            .map(|option| json!({"label": snooze_options::label(option)}))
            .collect();
        self.bridge.publish(
            engine,
            KEY,
            json!({
                "ready": settings.ready(),
                "options": rows,
                "count": options.len(),
                "max": snooze_options::MAX,
                "custom": settings.value(KEY).is_some(),
                "editing": self.editing.as_ref().map_or(-1, |(index, _)| *index as i64),
                "adding": self.adding,
                "status": self.status,
                "error": self.error,
                "formats": FORMATS,
                "busy": self.saving > 0,
            }),
        );
    }

    fn say(&mut self, engine: &Engine, status: impl Into<String>, error: bool) {
        self.status = status.into();
        self.error = error;
        self.publish(engine);
    }

    /// Saves `change` to the environment's list, and says `done` once it is
    /// saved, or why it was not.
    fn save(&mut self, engine: &Engine, change: Change, done: String) {
        self.adding = false;
        self.editing = None;
        self.saving += 1;
        self.say(engine, "", false);
        // Why the last try of the change could not be made, if it could not.
        let refused: Rc<RefCell<Option<String>>> = Rc::default();
        let why = refused.clone();
        let me = self.me.clone();
        Settings::of(engine).change(
            engine,
            move |settings| match change.apply(settings) {
                Ok(next) => {
                    why.borrow_mut().take();
                    next
                }
                Err(reason) => {
                    *why.borrow_mut() = Some(reason);
                    settings.clone()
                }
            },
            // A change that leaves the list as it is answers at once, while
            // this controller is still running.
            move |engine, error| {
                me.run_after(engine, move |c, engine| {
                    c.saving = c.saving.saturating_sub(1);
                    match error.or_else(|| refused.borrow_mut().take()) {
                        Some(error) => c.say(engine, error, true),
                        None => c.say(engine, done, false),
                    }
                });
            },
        );
    }

    fn submit(&mut self, engine: &Engine, text: &str) {
        let Some(option) = snooze_options::parse(text) else {
            self.say(engine, FORMATS, true);
            return;
        };
        let label = snooze_options::label(&option);
        let change = match self.editing.clone() {
            Some((index, _)) if holds(&held(engine), &option, Some(index)) => {
                self.editing = None;
                self.say(engine, already(&option), true);
                return;
            }
            Some((index, was)) => Change::Replace {
                index,
                was,
                now: option,
            },
            None if !self.adding => return,
            None if holds(&held(engine), &option, None) => {
                self.adding = false;
                self.say(engine, already(&option), true);
                return;
            }
            None if held(engine).len() >= snooze_options::MAX => {
                self.adding = false;
                self.say(engine, full(), true);
                return;
            }
            None => Change::Add(option),
        };
        self.save(engine, change, format!("Saved \"{label}\"."));
    }
}

impl Controller for SnoozeOptions {
    fn new(init: Init<'_, Self>) -> Self {
        SnoozeOptions {
            bridge: init.bridge,
            me: init.me,
            active: false,
            adding: false,
            editing: None,
            status: String::new(),
            error: false,
            saving: 0,
        }
    }

    fn activate(&mut self, engine: &Engine) {
        if self.active {
            return;
        }
        self.active = true;
        let me = self.me.clone();
        Settings::of(engine).on_settings_changed(move |engine| me.run(engine, |c, e| c.publish(e)));
        self.publish(engine);
    }

    fn handle(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        if !action.starts_with("snoozeOptions.") {
            return false;
        }
        let index = payload["index"].as_u64().map(|i| i as usize);
        match action {
            "snoozeOptions.add" => {
                self.editing = None;
                // Refused before anything is asked.
                if held(engine).len() >= snooze_options::MAX {
                    self.adding = false;
                    self.say(engine, full(), true);
                } else {
                    self.adding = true;
                    self.say(engine, "", false);
                }
            }
            "snoozeOptions.edit" => {
                if let Some(row) = row(engine, index) {
                    self.adding = false;
                    self.editing = Some(row);
                    self.say(engine, "", false);
                }
            }
            "snoozeOptions.submit" => {
                let text = payload["text"].as_str().unwrap_or_default().to_owned();
                self.submit(engine, &text);
            }
            "snoozeOptions.cancel" => {
                self.adding = false;
                self.editing = None;
                self.say(engine, "", false);
            }
            "snoozeOptions.remove" => {
                if held(engine).len() <= 1 {
                    self.say(engine, LAST, true);
                } else if let Some((index, was)) = row(engine, index) {
                    let done = format!("Removed \"{}\".", snooze_options::label(&was));
                    self.save(engine, Change::Remove { index, was }, done);
                }
            }
            "snoozeOptions.reset" => self.save(engine, Change::Reset, RESET.to_owned()),
            _ => return false,
        }
        true
    }
}
