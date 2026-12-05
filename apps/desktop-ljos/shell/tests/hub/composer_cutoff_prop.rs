//! Sends cut off by a dropped connection, as a state machine
//! (tst_ComposerProp.cpp's sendsCutOffByARestart, without the restart): a
//! thread's prompts are sent while the MC takes them, or drops the
//! connection under the one in flight, having got it or not. Each prompt
//! reaches the MC once, or comes back as the draft (or behind a toast when
//! the draft has newer typing), unless a newer user message from elsewhere
//! is in the thread by then: the user moved on, so it is dropped. Each send
//! is measured from the user message before it: the thread's newest as it
//! was sent, or, once the send ahead of it is taken, that one.

use std::collections::VecDeque;

use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::{DISPATCH, commands, draft, on_threads, pending_to, thread_row};
use crate::composer_queue::Streams;
use crate::page::toasts;
use crate::workspace::{project, shell};

const THREAD: &str = "t1";
const NOT_SENT: &str = "A prompt was not sent";

#[derive(Clone, Debug)]
enum Op {
    /// Types a prompt and sends it, so the draft is empty again.
    Prompt,
    /// Types something and leaves it in the draft.
    Typing,
    /// The MC takes the oldest send in flight.
    Take,
    /// The connection drops under the oldest send in flight, which the MC
    /// got (`received`) or not, and comes back.
    Drop { received: bool },
    /// Another device's prompt reaches the thread.
    Elsewhere,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        4 => Just(Op::Prompt),
        1 => Just(Op::Typing),
        2 => Just(Op::Take),
        2 => any::<bool>().prop_map(|received| Op::Drop { received }),
        2 => Just(Op::Elsewhere),
    ]
}

#[derive(Clone, Debug)]
struct Sent {
    text: String,
    /// The user message it follows: it comes back only while that is still
    /// the thread's newest.
    after: String,
}

struct World {
    hub: Hub,
    streams: Streams,
    /// The sends the shell holds, the oldest at the MC.
    queue: VecDeque<Sent>,
    draft: String,
    /// The toasts offering a prompt back.
    offers: usize,
    typed: u32,
    /// What reached the MC, in order.
    dispatched: Vec<String>,
    /// The clock of the thread's messages, in seconds.
    clock: u32,
    /// The thread's newest user message, other than the sends cut off
    /// (empty while it has none).
    newest: String,
}

fn at(clock: u32) -> String {
    format!("2026-09-23T10:{:02}:{:02}.000Z", clock / 60, clock % 60)
}

impl World {
    fn new() -> World {
        let hub = on_threads(&[THREAD]);
        let mut streams = Streams::default();
        // The thread is followed and its messages are known (empty).
        streams.answer(&hub);
        World {
            hub,
            streams,
            queue: VecDeque::new(),
            draft: String::new(),
            offers: 0,
            typed: 0,
            dispatched: Vec::new(),
            clock: 0,
            newest: String::new(),
        }
    }

    fn type_text(&mut self, text: &str) {
        self.hub.dispatch(
            "composer.text.set",
            json!({"target": format!("env-1:{THREAD}"), "text": text,
                "cursor": text.encode_utf16().count()}),
        );
        self.draft = text.to_owned();
    }

    /// The message id of the oldest dispatch in flight, and its index.
    fn in_flight(&self) -> Option<(usize, String)> {
        let index = pending_to(&self.hub, THREAD)?;
        let id = self.hub.mc.calls.borrow()[index].2["messageId"]
            .as_str()?
            .to_owned();
        Some((index, id))
    }

    /// The MC's thread gains a user message.
    fn land(&mut self, id: &str, text: &str, by: &str) {
        self.clock += 1;
        self.streams.land(
            &self.hub,
            THREAD,
            json!({"id": id, "role": "user", "createdBy": by,
                "createdAt": at(self.clock), "text": text}),
        );
    }

    fn step(&mut self, op: Op) {
        match op {
            Op::Prompt => {
                self.typed += 1;
                let text = format!("p{}", self.typed);
                self.type_text(&text);
                self.hub.dispatch("composer.submit", json!({}));
                self.draft.clear();
                self.queue.push_back(Sent {
                    text,
                    after: self.newest.clone(),
                });
                if self.queue.len() == 1 {
                    self.dispatched.push(self.queue[0].text.clone());
                }
            }
            Op::Typing => {
                self.typed += 1;
                let text = format!("t{}", self.typed);
                self.type_text(&text);
            }
            Op::Take => {
                let Some((index, id)) = self.in_flight() else {
                    return;
                };
                let sent = self.queue.pop_front().expect("a send in flight");
                self.land(&id, &sent.text, "user");
                self.hub.mc.reply(&self.hub.engine, index, Ok(json!({})));
                // The sends behind it follow it in the thread now.
                self.newest = id;
                for sent in &mut self.queue {
                    sent.after = self.newest.clone();
                }
                if let Some(next) = self.queue.front() {
                    self.dispatched.push(next.text.clone());
                }
            }
            Op::Drop { received } => {
                let Some((index, id)) = self.in_flight() else {
                    return;
                };
                // The connection goes; the MC keeps what it got and the
                // client hears nothing of the answer.
                self.hub.mc.set_ready(&self.hub.engine, false);
                self.streams.dropped();
                let cut: Vec<Sent> = self.queue.drain(..).collect();
                if received {
                    self.land(&id, &cut[0].text, "user");
                }
                self.hub
                    .mc
                    .reply(&self.hub.engine, index, Err(McError::new("disconnected")));
                self.hub.mc.set_ready(&self.hub.engine, true);
                // Back, the MC sends the shell and the thread whole again.
                shell(&self.hub, vec![project(json!({})), thread_row(THREAD)]);
                self.streams.answer(&self.hub);
                let back: Vec<&Sent> = cut
                    .iter()
                    .enumerate()
                    .filter(|(i, sent)| !(received && *i == 0) && sent.after == self.newest)
                    .map(|(_, sent)| sent)
                    .collect();
                if received {
                    self.newest = id;
                }
                if back.is_empty() {
                    return;
                }
                let restored = back
                    .iter()
                    .map(|sent| sent.text.as_str())
                    .collect::<Vec<_>>()
                    .join("\n\n");
                if self.draft.is_empty() {
                    self.draft = restored;
                } else {
                    self.offers += 1;
                }
            }
            Op::Elsewhere => {
                self.clock += 1;
                let id = format!("elsewhere-{}", self.clock);
                self.land(&id, "from another device", "user");
                self.newest = id;
            }
        }
    }

    fn check(&self) {
        assert_eq!(draft(&self.hub, THREAD), self.draft, "the draft");
        let texts: Vec<String> = commands(&self.hub)
            .iter()
            .filter(|c| c["type"] == "message.dispatch")
            .map(|c| c["text"].as_str().unwrap_or_default().to_owned())
            .collect();
        assert_eq!(texts, self.dispatched, "what reached the MC, once each");
        let in_flight = self
            .hub
            .mc
            .calls
            .borrow()
            .iter()
            .enumerate()
            .filter(|(i, call)| call.1 == DISPATCH && self.hub.mc.is_pending(*i))
            .count();
        assert_eq!(in_flight, usize::from(!self.queue.is_empty()), "in flight");
        let offered = toasts(&self.hub)
            .iter()
            .filter(|(title, _)| title == NOT_SENT)
            .count();
        assert_eq!(offered, self.offers, "the prompts offered back");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn a_send_cut_off_reaches_the_mc_once_or_comes_back(
        ops in proptest::collection::vec(op(), 1..30),
    ) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
