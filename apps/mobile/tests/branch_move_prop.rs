//! Moving a push off the default branch (the git controller's
//! `BranchMove`, Upstream #22098) against a model of what it may ask of
//! the MC: starts, answers to reads and creates for this move or an
//! earlier one, failures, and cancels (the route moved, the connection
//! went), in any order. A branch is made only after this move's read
//! answers, under a name none of the branches it read has; a read that
//! fails, or a move that was dropped, makes nothing; an answer to any
//! move but the running one changes nothing.

use hal_c2_shell::controllers::git::{BranchMove, MoveStep, auto_feature_branch_name};
use proptest::prelude::*;

#[derive(Clone, Debug)]
enum Op {
    Start,
    /// The read of the move this many starts back answers.
    Read(u64, Result<Vec<String>, String>),
    Created(u64, Result<(), String>),
    Cancel,
}

fn branches() -> impl Strategy<Value = Vec<String>> {
    prop::collection::vec(
        prop_oneof![
            Just("main".to_owned()),
            Just("feature/update".to_owned()),
            Just("Feature/Update".to_owned()),
            (2u32..6).prop_map(|n| format!("feature/update-{n}")),
            "[a-z]{1,6}".prop_map(|s| format!("feature/{s}")),
        ],
        0..8,
    )
}

fn op() -> impl Strategy<Value = Op> {
    let back = 0u64..3;
    prop_oneof![
        2 => Just(Op::Start),
        3 => (back.clone(), prop_oneof![
            4 => branches().prop_map(Ok),
            1 => Just(Err("fatal: not a git repository".to_owned())),
        ])
            .prop_map(|(b, r)| Op::Read(b, r)),
        3 => (back, prop_oneof![
            4 => Just(Ok(())),
            1 => Just(Err("a branch of that name exists".to_owned())),
        ])
            .prop_map(|(b, r)| Op::Created(b, r)),
        1 => Just(Op::Cancel),
    ]
}

/// What the move must be doing.
#[derive(Clone, Debug, PartialEq)]
enum Expect {
    Idle,
    Reading(u64),
    Creating(u64, String),
}

proptest! {
    #[test]
    fn a_move_makes_only_a_free_branch_after_its_own_read(ops in prop::collection::vec(op(), 1..40)) {
        let mut real = BranchMove::default();
        let mut model = Expect::Idle;
        let mut last = 0u64;
        for op in ops {
            match op {
                Op::Start => {
                    let step = real.start();
                    if model == Expect::Idle {
                        last += 1;
                        prop_assert_eq!(step, MoveStep::Read(last));
                        model = Expect::Reading(last);
                    } else {
                        prop_assert_eq!(step, MoveStep::Nothing);
                    }
                }
                Op::Read(back, result) => {
                    let id = last.saturating_sub(back);
                    let step = real.read(id, result.clone());
                    match (&model, result) {
                        (Expect::Reading(running), Ok(read)) if *running == id => {
                            let name = auto_feature_branch_name(read.iter().map(String::as_str));
                            prop_assert!(!read.iter().any(|b| b.eq_ignore_ascii_case(&name)));
                            prop_assert_eq!(step, MoveStep::Create(id, name.clone()));
                            model = Expect::Creating(id, name);
                        }
                        (Expect::Reading(running), Err(why)) if *running == id => {
                            prop_assert_eq!(step, MoveStep::Fail(why));
                            model = Expect::Idle;
                        }
                        _ => prop_assert_eq!(step, MoveStep::Nothing),
                    }
                }
                Op::Created(back, result) => {
                    let id = last.saturating_sub(back);
                    let step = real.created(id, result.clone());
                    match (&model, result) {
                        (Expect::Creating(running, name), Ok(())) if *running == id => {
                            prop_assert_eq!(step, MoveStep::Run(name.clone()));
                            model = Expect::Idle;
                        }
                        (Expect::Creating(running, _), Err(why)) if *running == id => {
                            prop_assert_eq!(step, MoveStep::Fail(why));
                            model = Expect::Idle;
                        }
                        _ => prop_assert_eq!(step, MoveStep::Nothing),
                    }
                }
                Op::Cancel => {
                    real.cancel();
                    model = Expect::Idle;
                }
            }
            prop_assert_eq!(real.busy(), model != Expect::Idle);
        }
    }
}

/// A read that answers after its move was dropped and another began
/// names nothing for the new one.
#[test]
fn a_dropped_moves_read_does_not_name_the_next_ones_branch() {
    let mut moving = BranchMove::default();
    assert_eq!(moving.start(), MoveStep::Read(1));
    moving.cancel();
    assert_eq!(moving.start(), MoveStep::Read(2));
    assert_eq!(moving.read(1, Ok(vec!["main".into()])), MoveStep::Nothing);
    assert_eq!(
        moving.read(2, Ok(vec!["feature/update".into()])),
        MoveStep::Create(2, "feature/update-2".into())
    );
}
