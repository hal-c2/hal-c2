//! Declining an approval with a reply, as a state machine
//! (features/providers/claude.feature, #2942): approvals asked one after
//! another, a reply typed and cleared on the card, declines with and without
//! it, and the MC taking or refusing each answer, in any order. The reply
//! goes with the decline it was typed for, trimmed, and with nothing else;
//! it cannot change while that decline is on its way. One the MC took
//! leaves the card; one it refused (a provider that cannot take a reply)
//! stays for the next try.

use proptest::prelude::*;
use serde_json::{Value as Json, json};

use crate::Hub;
use crate::composer::on_threads;
use crate::composer_queue::Streams;

const THREAD: &str = "t1";
const RESPOND: &str = "runtime-request.respond";
const TYPED: [&str; 4] = [
    "",
    "   ",
    "run it in a safer manner",
    " use the staging db ",
];

#[derive(Clone, Debug)]
enum Op {
    /// The agent asks for an approval, if none waits.
    Ask,
    /// The user types one of `TYPED` in the reply box.
    Type(usize),
    /// Declines with the reply.
    Send,
    /// Declines without it.
    Decline,
    /// The MC answers the answer on its way: takes it (and resolves the
    /// approval) or refuses it.
    Reply(bool),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => Just(Op::Ask),
        4 => (0..TYPED.len()).prop_map(Op::Type),
        3 => Just(Op::Send),
        1 => Just(Op::Decline),
        3 => any::<bool>().prop_map(Op::Reply),
    ]
}

#[derive(Default)]
struct Model {
    /// The approval waiting, if any.
    waiting: Option<String>,
    responding: bool,
    reply: String,
    /// What each answer sent asked: its request, decision and reply.
    sent: Vec<(String, String, Option<String>)>,
    asked: u32,
}

struct World {
    hub: Hub,
    streams: Streams,
    model: Model,
}

impl World {
    fn new() -> World {
        let hub = on_threads(&[THREAD]);
        let mut streams = Streams::default();
        streams.answer(&hub);
        World {
            hub,
            streams,
            model: Model::default(),
        }
    }

    fn shown(hub: &Hub) -> Json {
        hub.published("turn")["approvals"][0].clone()
    }

    fn responds(hub: &Hub) -> Vec<usize> {
        let calls = hub.mc.calls.borrow();
        (0..calls.len())
            .filter(|&i| calls[i].2["type"] == RESPOND)
            .collect()
    }

    fn step(&mut self, op: Op) {
        let (hub, model) = (&self.hub, &mut self.model);
        match op {
            Op::Ask => {
                if model.waiting.is_some() {
                    return;
                }
                model.asked += 1;
                let request = format!("req-{}", model.asked);
                self.streams.set(
                    hub,
                    THREAD,
                    "runtime-request",
                    &request,
                    json!({"id": request, "status": "pending",
                        "responseCapability": {"type": "live"}}),
                );
                self.streams.set(
                    hub,
                    THREAD,
                    "turn-item",
                    &format!("item-{}", model.asked),
                    json!({"id": format!("item-{}", model.asked), "type": "approval_request",
                        "ordinal": model.asked, "requestId": request, "status": "waiting",
                        "requestKind": "command", "prompt": "Bash: npm test"}),
                );
                model.waiting = Some(request);
                model.reply.clear();
            }
            Op::Type(at) => {
                let Some(request) = model.waiting.clone() else {
                    return;
                };
                hub.dispatch(
                    "composer.approval.reply.set",
                    json!({"requestId": request, "text": TYPED[at]}),
                );
                if !model.responding {
                    model.reply = TYPED[at].to_owned();
                }
            }
            Op::Send => {
                let Some(request) = model.waiting.clone() else {
                    return;
                };
                hub.dispatch("composer.approval.reply", json!({"requestId": request}));
                let reply = model.reply.trim();
                if !model.responding && !reply.is_empty() {
                    model.responding = true;
                    model
                        .sent
                        .push((request, "decline".into(), Some(reply.to_owned())));
                }
            }
            Op::Decline => {
                let Some(request) = model.waiting.clone() else {
                    return;
                };
                hub.dispatch(
                    "composer.approval.respond",
                    json!({"requestId": request, "decision": "decline"}),
                );
                if !model.responding {
                    model.responding = true;
                    model.sent.push((request, "decline".into(), None));
                }
            }
            Op::Reply(take) => {
                let Some(index) = Self::responds(hub)
                    .into_iter()
                    .find(|&i| hub.mc.is_pending(i))
                else {
                    return;
                };
                let result = if take {
                    Ok(json!({}))
                } else {
                    Err(hal_c2_shell::mc::McError::new(
                        "This approval cannot take feedback.",
                    ))
                };
                hub.mc.reply(&hub.engine, index, result);
                model.responding = false;
                if take && let Some(request) = model.waiting.take() {
                    model.reply.clear();
                    self.streams.set(
                        hub,
                        THREAD,
                        "runtime-request",
                        &request,
                        json!({"status": "resolved", "decision": "decline"}),
                    );
                }
            }
        }
    }

    fn check(&self) {
        let (hub, model) = (&self.hub, &self.model);
        let shown = Self::shown(hub);
        assert_eq!(
            shown["requestId"].as_str().map(str::to_owned),
            model.waiting,
            "the approval waiting"
        );
        if model.waiting.is_some() {
            assert_eq!(shown["reply"], json!(model.reply), "the card's reply");
            assert_eq!(shown["canReply"], json!(true), "a reply is offered");
            assert_eq!(
                shown["responding"],
                json!(model.responding),
                "whether an answer is on its way"
            );
        }
        let calls = hub.mc.calls.borrow();
        let sent: Vec<(String, String, Option<String>)> = Self::responds(hub)
            .into_iter()
            .map(|i| {
                let command = &calls[i].2;
                (
                    command["requestId"].as_str().unwrap_or_default().to_owned(),
                    command["decision"].as_str().unwrap_or_default().to_owned(),
                    command["feedback"].as_str().map(str::to_owned),
                )
            })
            .collect();
        assert_eq!(sent, model.sent, "what each answer asked");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    #[test]
    fn a_reply_goes_with_its_decline_and_stays_until_taken(
        ops in proptest::collection::vec(op(), 1..30)
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
