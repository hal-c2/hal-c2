//! The session read's attempts, over any host: one that answers after any
//! delay or never, that describes the session or refuses it, and any order
//! of answers and of lapsed waits, stale ones included. The read settles
//! exactly once; a host that answers within the attempts' waits is never a
//! failure, however slow, and its first answer is the one handed over; a
//! refusal is handed over when it comes; only a host still silent once the
//! last wait runs out fails, after every attempt was asked; each attempt
//! waits longer than the one before, never more than 60 seconds; and nothing
//! is asked or settled once the read has.

use proptest::prelude::*;

use super::{Answer, Reading, Step, WAITS_MS};

fn session() -> Answer {
    Ok(serde_json::json!({"scopes": ["orchestration:operate"]}))
}

#[derive(Clone, Debug)]
enum Op {
    /// An attempt's request came back, refused or not.
    Answer(bool),
    /// Attempt `n`'s wait ran out (one long followed is stale).
    Lapse(usize),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        any::<bool>().prop_map(Op::Answer),
        (0..WAITS_MS.len() + 1).prop_map(Op::Lapse),
    ]
}

proptest! {
    /// Any order of answers and lapses, against a model of the attempts.
    #[test]
    fn steps_follow_the_model(ops in prop::collection::vec(op(), 0..24)) {
        let (mut reading, first) = Reading::start();
        prop_assert_eq!(first, Step::Ask { attempt: 0, wait_ms: WAITS_MS[0] });
        let (mut attempt, mut settled, mut settles) = (0usize, false, 0);
        for op in ops {
            let step = match &op {
                Op::Answer(refused) => reading.answered(if *refused {
                    Err("refused".into())
                } else {
                    session()
                }),
                Op::Lapse(n) => reading.lapsed(*n),
            };
            let wanted = match op {
                _ if settled => Step::Nothing,
                Op::Answer(true) => Step::Settle(Err("refused".into())),
                Op::Answer(false) => Step::Settle(session()),
                Op::Lapse(n) if n != attempt => Step::Nothing,
                Op::Lapse(n) if n + 1 == WAITS_MS.len() => {
                    Step::Settle(Err("It did not describe your session within 60 seconds.".into()))
                }
                Op::Lapse(n) => Step::Ask { attempt: n + 1, wait_ms: WAITS_MS[n + 1] },
            };
            if let Step::Settle(_) = wanted {
                settled = true;
                settles += 1;
            }
            if let Step::Ask { attempt: next, .. } = wanted {
                attempt = next;
            }
            prop_assert_eq!(step, wanted);
            prop_assert_eq!(reading.settled(), settled);
        }
        prop_assert!(settles <= 1);
    }

    /// A host that answers every request `delay` ms after it is sent, or
    /// never, run on a clock: what settles, and when.
    #[test]
    fn a_slow_host_is_not_a_failure(delay in prop::option::of(0u64..200_000), refuses: bool) {
        let (mut reading, first) = Reading::start();
        // Requests out (when each answers) and the running wait's lapse.
        let mut answers: Vec<u64> = Vec::new();
        let mut lapse: Option<(usize, u64)> = None;
        let mut asked: Vec<u64> = Vec::new();
        let mut step = first;
        let mut now = 0u64;
        let mut settled: Option<(u64, Answer)> = None;
        loop {
            match step {
                Step::Ask { attempt, wait_ms } => {
                    prop_assert!(wait_ms <= 60_000);
                    prop_assert!(asked.last().is_none_or(|&last| wait_ms > last));
                    asked.push(wait_ms);
                    if let Some(delay) = delay {
                        answers.push(now + delay);
                    }
                    lapse = Some((attempt, now + wait_ms));
                }
                Step::Settle(answer) => {
                    prop_assert!(settled.is_none());
                    settled = Some((now, answer));
                }
                Step::Nothing => {}
            }
            // The next thing to happen; an answer before a lapse due then.
            let answer_at = answers.iter().copied().min();
            let next_lapse = lapse.filter(|_| !reading.settled());
            step = match (answer_at, next_lapse) {
                (Some(at), lapse) if lapse.is_none_or(|(_, due)| at <= due) => {
                    answers.retain(|&a| a != at);
                    now = at;
                    reading.answered(if refuses { Err("refused".into()) } else { session() })
                }
                (_, Some((attempt, due))) => {
                    lapse = None;
                    now = due;
                    reading.lapsed(attempt)
                }
                _ => break,
            };
        }
        let total: u64 = WAITS_MS.iter().sum();
        let (at, answer) = settled.expect("the read settles");
        match delay {
            Some(delay) if delay <= total => {
                // Within every wait: the first request's answer, when it comes.
                prop_assert_eq!(at, delay);
                prop_assert_eq!(answer.is_err(), refuses);
            }
            _ => {
                prop_assert_eq!(at, total);
                prop_assert_eq!(asked.len(), WAITS_MS.len());
                prop_assert!(answer.unwrap_err().contains("60 seconds"));
            }
        }
    }
}
