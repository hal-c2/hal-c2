//! tst_ResumeProp's state machine over `Resume`: the app's states as
//! the system reports them, time passing in and out of them, and the
//! MC dropping the phone and coming back. A connection that still
//! looks ready after a long enough stay away is replaced once, at
//! once; anything else is left as it is: a short stay, a shade over
//! the app, a connection already down.
//!
//! The C++ counted the connections an MC had taken; here the client's
//! readiness is the input `ready` and the connections taken are the
//! replacements the decision asked for plus the retries a come-back
//! makes.

use hal_c2_mobile::resume::{AppState, Decision, Resume};
use proptest::prelude::*;

const THRESHOLD: i64 = 10_000;

#[derive(Clone, Debug)]
enum Step {
    /// The app goes behind another, is suspended, or has a shade over it.
    Leave(AppState),
    Pass(i64),
    /// The app is in the foreground again.
    Return,
    /// The MC drops the phone and takes no other connection for now.
    Drop,
    /// The MC takes connections again, and the phone tries.
    ComeBack,
}

fn step() -> impl Strategy<Value = Step> {
    prop_oneof![
        2 => prop_oneof![
            Just(AppState::Inactive),
            Just(AppState::Hidden),
            Just(AppState::Suspended),
        ].prop_map(Step::Leave),
        2 => prop_oneof![
            0i64..3000,
            Just(THRESHOLD - 1),
            Just(THRESHOLD),
            0i64..60_000,
        ].prop_map(Step::Pass),
        2 => Just(Step::Return),
        1 => Just(Step::Drop),
        1 => Just(Step::ComeBack),
    ]
}

struct Model {
    state: AppState,
    now: i64,
    /// When the app went to the background, while it is there.
    since: Option<i64>,
    up: bool,
    connections: usize,
}

proptest! {
    #![proptest_config(proptest::test_runner::Config { cases: 256, ..proptest::test_runner::Config::default() })]

    /// A ready connection is replaced once on return from a long stay
    /// away, and nothing else is.
    #[test]
    fn a_ready_connection_is_replaced_once_on_return_from_a_long_stay_and_nothing_else_is(
        steps in prop::collection::vec(step(), 0..40),
    ) {
        let mut resume = Resume::new();
        prop_assert_eq!(resume.threshold(), THRESHOLD);
        let mut model = Model {
            state: AppState::Active,
            now: 0,
            since: None,
            up: true,
            connections: 1,
        };
        // What the system under test has been asked for.
        let mut taken = 1usize;
        let mut up = true;
        let mut now = 0i64;
        for step in steps {
            match step {
                Step::Leave(state) => {
                    if state != AppState::Inactive && model.since.is_none() {
                        model.since = Some(model.now);
                    }
                    model.state = state;
                    let decision = resume.state_changed(state, now, up);
                    prop_assert_eq!(decision, Decision::Keep, "leaving reconnects");
                }
                Step::Pass(ms) => {
                    model.now += ms;
                    now += ms;
                }
                Step::Return => {
                    // The C++ step needs the app away from the front.
                    if model.state == AppState::Active {
                        continue;
                    }
                    let long = model.since.is_some_and(|since| model.now - since >= THRESHOLD);
                    let replaced = long && model.up;
                    if replaced {
                        model.connections += 1;
                    }
                    model.since = None;
                    model.state = AppState::Active;
                    let decision = resume.state_changed(AppState::Active, now, up);
                    prop_assert_eq!(
                        decision == Decision::Reconnect,
                        replaced,
                        "back after {:?}, ready {}",
                        model.since,
                        up
                    );
                    if decision == Decision::Reconnect {
                        taken += 1;
                    }
                }
                Step::Drop => {
                    if !model.up {
                        continue;
                    }
                    model.up = false;
                    up = false;
                }
                Step::ComeBack => {
                    if model.up {
                        continue;
                    }
                    model.up = true;
                    model.connections += 1;
                    up = true;
                    taken += 1;
                }
            }
            prop_assert_eq!(taken, model.connections, "connections taken");
            prop_assert_eq!(up, model.up);
        }
    }
}
