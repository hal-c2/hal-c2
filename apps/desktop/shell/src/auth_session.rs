//! Reading the MC's `/api/auth/session`, what the user's session may do,
//! from a host that may be slow to describe it (upstream #25526).
//!
//! Each attempt waits longer than the one before, up to [`WAITS_MS`]'s last.
//! An attempt that lapses unanswered is asked again; its request stays out,
//! and the first answer from any attempt settles the read. A refusal settles
//! it at once. Only the last attempt lapsing unanswered, or a refusal, is a
//! failure, so a host that answers in ten seconds is not one.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use ljos::prelude::Engine;

use crate::json::Json;
use crate::mc::{Mc, McError};
use crate::schedule::{self, Schedule};

pub const PATH: &str = "/api/auth/session";

/// How long each attempt waits for its answer, in ms.
pub const WAITS_MS: [u64; 5] = [6_000, 12_000, 24_000, 48_000, 60_000];

/// What a read comes to: the session, or why there is none.
pub type Answer = Result<Json, String>;

/// What the reader does next.
#[derive(Clone, Debug, PartialEq)]
pub enum Step {
    /// Sends attempt `attempt` and waits `wait_ms` for it.
    Ask { attempt: usize, wait_ms: u64 },
    /// Hands the read's answer over; nothing follows.
    Settle(Answer),
    /// Nothing: a late answer, or the lapse of an attempt already followed.
    Nothing,
}

/// One read's attempts, apart from the requests and timers that carry them.
#[derive(Debug, Default)]
pub struct Reading {
    /// The attempt whose wait runs.
    attempt: usize,
    settled: bool,
}

impl Reading {
    /// A new read and its first attempt.
    pub fn start() -> (Reading, Step) {
        let step = Step::Ask {
            attempt: 0,
            wait_ms: WAITS_MS[0],
        };
        (Reading::default(), step)
    }

    pub fn settled(&self) -> bool {
        self.settled
    }

    /// An attempt's request came back: the first answer settles the read.
    pub fn answered(&mut self, answer: Answer) -> Step {
        if self.settled {
            return Step::Nothing;
        }
        self.settled = true;
        Step::Settle(answer)
    }

    /// Attempt `attempt`'s wait ran out.
    pub fn lapsed(&mut self, attempt: usize) -> Step {
        if self.settled || attempt != self.attempt {
            return Step::Nothing;
        }
        let next = attempt + 1;
        let Some(&wait_ms) = WAITS_MS.get(next) else {
            self.settled = true;
            let seconds = WAITS_MS[attempt] / 1000;
            return Step::Settle(Err(format!(
                "It did not describe your session within {seconds} seconds."
            )));
        };
        self.attempt = next;
        Step::Ask {
            attempt: next,
            wait_ms,
        }
    }
}

/// What the read hands its answer to.
type Then = Box<dyn FnOnce(&Engine, Answer)>;

struct Read {
    reading: Reading,
    timer: Option<Schedule>,
    then: Option<Then>,
}

/// Reads the session of the shell's own MC, and hands what it came to to
/// `then` once.
pub fn read(engine: &Engine, mc: &Rc<dyn Mc>, then: impl FnOnce(&Engine, Answer) + 'static) {
    let (reading, step) = Reading::start();
    let read = Rc::new(RefCell::new(Read {
        reading,
        timer: None,
        then: Some(Box::new(then)),
    }));
    follow(engine, mc, &read, step);
}

fn follow(engine: &Engine, mc: &Rc<dyn Mc>, read: &Rc<RefCell<Read>>, step: Step) {
    match step {
        Step::Nothing => {}
        Step::Settle(answer) => {
            let then = {
                let mut read = read.borrow_mut();
                schedule::clear(engine, &mut read.timer);
                read.then.take()
            };
            if let Some(then) = then {
                then(engine, answer);
            }
        }
        Step::Ask { attempt, wait_ms } => {
            let answered = {
                let (mc, read) = (mc.clone(), read.clone());
                move |engine: &Engine, result: Result<Json, McError>| {
                    let step = read
                        .borrow_mut()
                        .reading
                        .answered(result.map_err(|e| e.message));
                    follow(engine, &mc, &read, step);
                }
            };
            let lapsed = {
                let (mc, read) = (mc.clone(), read.clone());
                move |engine: &Engine| {
                    let step = read.borrow_mut().reading.lapsed(attempt);
                    follow(engine, &mc, &read, step);
                }
            };
            let timer = schedule::after(
                engine,
                "session read",
                None,
                Duration::from_millis(wait_ms),
                lapsed,
            );
            read.borrow_mut().timer = Some(timer);
            mc.get(PATH, Box::new(answered));
        }
    }
}

#[cfg(test)]
#[path = "auth_session_prop.rs"]
mod prop;
