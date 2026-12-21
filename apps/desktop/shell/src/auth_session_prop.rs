//! The session read's attempts, over any host: one that answers after any
//! delay or never, that describes the session or refuses it, that drops a
//! request without answering it, and any order of answers, lost requests and
//! lapsed waits, stale ones included, and the read cancelled at any point.
//! The read settles at most once; a host that answers within the attempts'
//! waits is never a failure, however slow, and its first answer is the one
//! handed over; a refusal is handed over when it comes; a request lost is
//! asked again once its wait lapses, never a failure by itself; only a host
//! still silent once the last wait runs out fails, after every attempt was
//! asked; each attempt waits longer than the one before, never more than 60
//! seconds; and nothing is asked or settled once the read has settled or
//! been cancelled.

use proptest::prelude::*;

use super::{Answer, Reading, Step, WAITS_MS};

fn session() -> Answer {
    Ok(serde_json::json!({"scopes": ["orchestration:operate"]}))
}

const LAPSED: &str = "This environment did not describe your session within 60 seconds.";

#[derive(Clone, Debug)]
enum Op {
    /// An attempt's request came back, refused or not.
    Answer(bool),
    /// An attempt's request came back with no answer (the connection
    /// closed first).
    Lose,
    /// Attempt `n`'s wait ran out (one long followed is stale).
    Lapse(usize),
    /// Whoever started the read ends it.
    Cancel,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        4 => any::<bool>().prop_map(Op::Answer),
        3 => Just(Op::Lose),
        6 => (0..WAITS_MS.len() + 1).prop_map(Op::Lapse),
        1 => Just(Op::Cancel),
    ]
}

proptest! {
    /// Any order of answers, losses, lapses and a cancel, against a model of
    /// the attempts.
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
                Op::Lose => reading.lost(),
                Op::Lapse(n) => reading.lapsed(*n),
                Op::Cancel => {
                    reading.cancel();
                    Step::Nothing
                }
            };
            let wanted = match op {
                _ if settled => Step::Nothing,
                Op::Cancel | Op::Lose => Step::Nothing,
                Op::Answer(true) => Step::Settle(Err("refused".into())),
                Op::Answer(false) => Step::Settle(session()),
                Op::Lapse(n) if n != attempt => Step::Nothing,
                Op::Lapse(n) if n + 1 == WAITS_MS.len() => Step::Settle(Err(LAPSED.into())),
                Op::Lapse(n) => Step::Ask { attempt: n + 1, wait_ms: WAITS_MS[n + 1] },
            };
            if matches!(op, Op::Cancel) {
                settled = true;
            }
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

    /// A host that drops the first `losses` requests at once, unanswered,
    /// and answers every later one `delay` ms after it is sent, or never,
    /// run on a clock: what settles, and when.
    #[test]
    fn a_slow_host_is_not_a_failure(
        delay in prop::option::of(0u64..200_000),
        refuses: bool,
        losses in 0..=WAITS_MS.len(),
    ) {
        let (mut reading, first) = Reading::start();
        // Requests out (when each comes back, and whether it is lost) and
        // the running wait's lapse.
        let mut back: Vec<(u64, bool)> = Vec::new();
        let mut lapse: Option<(usize, u64)> = None;
        let mut asked: Vec<(u64, u64)> = Vec::new();
        let mut step = first;
        let mut now = 0u64;
        let mut settled: Option<(u64, Answer)> = None;
        loop {
            match step {
                Step::Ask { attempt, wait_ms } => {
                    prop_assert!(wait_ms <= 60_000);
                    prop_assert!(asked.last().is_none_or(|&(_, last)| wait_ms > last));
                    asked.push((now, wait_ms));
                    if attempt < losses {
                        back.push((now, true));
                    } else if let Some(delay) = delay {
                        back.push((now + delay, false));
                    }
                    lapse = Some((attempt, now + wait_ms));
                }
                Step::Settle(answer) => {
                    prop_assert!(settled.is_none());
                    settled = Some((now, answer));
                }
                Step::Nothing => {}
            }
            // The next thing to happen; a request back before a lapse due
            // then.
            let back_at = back.iter().copied().min();
            let next_lapse = lapse.filter(|_| !reading.settled());
            step = match (back_at, next_lapse) {
                (Some((at, lost)), lapse) if lapse.is_none_or(|(_, due)| at <= due) => {
                    back.retain(|&b| b != (at, lost));
                    now = at;
                    if lost {
                        reading.lost()
                    } else {
                        reading.answered(if refuses { Err("refused".into()) } else { session() })
                    }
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
        // The first request not lost goes out once the lost ones' waits
        // have run out.
        let sent: u64 = WAITS_MS[..losses].iter().sum();
        let (at, answer) = settled.expect("the read settles");
        match delay {
            Some(delay) if losses < WAITS_MS.len() && sent + delay <= total => {
                // Within every wait: that request's answer, when it comes.
                prop_assert_eq!(at, sent + delay);
                prop_assert_eq!(answer.is_err(), refuses);
            }
            _ => {
                prop_assert_eq!(at, total);
                prop_assert_eq!(asked.len(), WAITS_MS.len());
                prop_assert_eq!(answer.unwrap_err(), LAPSED);
            }
        }
    }
}
