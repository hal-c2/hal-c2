//! The thread a notification or a link asked for (`pendingThread`) as a
//! state machine over what is asked for, what the environment lists and how
//! it stands: the last thread asked for opens as soon as it is listed, once,
//! never after it was given up, and until then the user is told what the
//! connection warrants. A failure this finds also gets a plain regression
//! test.

use std::collections::HashSet;

use hal_c2_mobile::pending_thread::{Notice, Reach, Step, Waiting};
use proptest::prelude::*;

const THREADS: [&str; 3] = ["env-1:t1", "env-1:t2", "env-2:t1"];

#[derive(Clone, Debug)]
enum Op {
    Ask(usize),
    /// The toast is closed, or the environment forgotten.
    GiveUp,
    List(usize),
    Unlist(usize),
    Reach(Reach),
    /// The store or the connection changed and says the same.
    Look,
}

fn op() -> impl Strategy<Value = Op> {
    let thread = || 0..THREADS.len();
    prop_oneof![
        3 => thread().prop_map(Op::Ask),
        1 => Just(Op::GiveUp),
        3 => thread().prop_map(Op::List),
        2 => thread().prop_map(Op::Unlist),
        3 => prop_oneof![Just(Reach::Opening), Just(Reach::Down), Just(Reach::Missing)]
            .prop_map(Op::Reach),
        2 => Just(Op::Look),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 256, ..ProptestConfig::default() })]

    #[test]
    fn the_thread_asked_for_opens_once_it_is_listed(ops in prop::collection::vec(op(), 1..40)) {
        let mut waiting = Waiting::default();
        let mut listed = HashSet::new();
        let mut reach = Reach::default();
        // The model: the asks not yet answered by an open or a give-up.
        let mut asked: Option<&str> = None;
        for op in ops {
            match op {
                Op::Ask(i) => {
                    waiting.ask(THREADS[i]);
                    asked = Some(THREADS[i]);
                }
                Op::GiveUp => {
                    waiting.give_up();
                    asked = None;
                }
                Op::List(i) => {
                    listed.insert(THREADS[i]);
                }
                Op::Unlist(i) => {
                    listed.remove(THREADS[i]);
                }
                Op::Reach(now) => reach = now,
                Op::Look => {}
            }
            let found = listed.get(waiting.key()).map(|key| (*key).to_owned());
            let step = waiting.look(found, reach);
            let wanted = match asked {
                None => Step::Idle,
                Some(key) if listed.contains(key) => {
                    asked = None;
                    Step::Open(key.to_owned())
                }
                Some(_) => Step::Tell(match reach {
                    Reach::Opening => Notice::Opening,
                    Reach::Down => Notice::Unavailable,
                    Reach::Missing => Notice::Missing,
                }),
            };
            prop_assert_eq!(step, wanted);
            prop_assert_eq!(waiting.key(), asked.unwrap_or_default());
        }
    }
}
