//! Review comments while the agent waits on an answer, as a state machine
//! (features/composer/question-answers.feature, upstream #34855): questions
//! asked one after another, comments added and taken off, answers sent and
//! the MC taking or refusing them, in any order. A comment added while a
//! question waits goes with that question's answer, and with nothing else;
//! one added with no question waiting, or while the answer is on its way,
//! stays in the draft. An answer the MC took lets go of its comments; one it
//! refused keeps them for the next try. A question that ends without an
//! answer from here (the turn stopped, the question expired, another device
//! answered it) gives what was typed and its comments back to the draft
//! (#3511, upstream #23617), once no answer from here is on its way.

use proptest::prelude::*;
use serde_json::{Value as Json, json};

use crate::Hub;
use crate::composer::on_threads;
use crate::composer_queue::Streams;

const THREAD: &str = "t1";
const RESPOND: &str = "runtime-request.respond";

#[derive(Clone, Debug)]
enum Op {
    /// The agent asks a question that takes a typed answer, if none waits.
    Ask,
    Comment,
    /// Takes off the comment at this place among the answer's and the
    /// draft's.
    Remove(usize),
    Answer,
    /// The MC answers the answer on its way: takes it (and resolves the
    /// question) or refuses it.
    Reply(bool),
    /// The user types into the waiting question's answer (empty clears it).
    Type(Option<u8>),
    /// The waiting question ends without an answer from here, with this
    /// status: the run stopped, it expired, or another device answered.
    End(&'static str),
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => Just(Op::Ask),
        4 => Just(Op::Comment),
        2 => (0usize..4).prop_map(Op::Remove),
        3 => Just(Op::Answer),
        3 => any::<bool>().prop_map(Op::Reply),
        3 => proptest::option::weighted(0.8, any::<u8>()).prop_map(Op::Type),
        2 => prop_oneof![Just("cancelled"), Just("expired"), Just("resolved")].prop_map(Op::End),
    ]
}

#[derive(Default)]
struct Model {
    /// The question waiting, if any.
    waiting: Option<String>,
    responding: bool,
    /// The waiting answer's comments and the draft's, by their text.
    answer: Vec<String>,
    draft: Vec<String>,
    /// What the user typed into the answer, and the draft's text.
    typed: Option<String>,
    text: String,
    /// The comments each answer sent carried, in order.
    sent: Vec<Vec<String>>,
    asked: u32,
    written: u32,
}

impl Model {
    /// The held answer goes back to the draft: its text after the draft's,
    /// its comments after the draft's.
    fn recover(&mut self) {
        if let Some(typed) = self.typed.take() {
            self.text = if self.text.is_empty() {
                typed
            } else {
                format!("{}\n\n{typed}", self.text)
            };
        }
        self.draft.append(&mut self.answer);
    }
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

    fn texts(list: &Json) -> Vec<String> {
        list.as_array()
            .into_iter()
            .flatten()
            .map(|c| c["text"].as_str().unwrap_or_default().to_owned())
            .collect()
    }

    fn ids(list: &Json) -> Vec<String> {
        list.as_array()
            .into_iter()
            .flatten()
            .map(|c| c["id"].as_str().unwrap_or_default().to_owned())
            .collect()
    }

    fn shown_question(hub: &Hub) -> Json {
        hub.published("turn")["questions"][0].clone()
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
                if model.waiting.is_some() || model.responding {
                    return;
                }
                model.asked += 1;
                let request = format!("req-{}", model.asked);
                self.streams.set(
                    hub,
                    THREAD,
                    "runtime-request",
                    &request,
                    json!({"id": request, "status": "pending"}),
                );
                self.streams.set(
                    hub,
                    THREAD,
                    "turn-item",
                    &format!("item-{}", model.asked),
                    json!({"id": format!("item-{}", model.asked), "type": "user_input_request",
                        "ordinal": model.asked, "requestId": request, "status": "waiting",
                        "questions": [{"id": "why", "header": "Why", "question": "Why?",
                            "options": [{"label": "Because", "description": ""}],
                            "allowCustomAnswer": true}]}),
                );
                model.waiting = Some(request);
            }
            Op::Comment => {
                model.written += 1;
                let note = format!("c{}", model.written);
                hub.dispatch(
                    "composer.reviewComment.add",
                    json!({"filePath": "src/a.rs", "lineStart": model.written,
                        "lineEnd": model.written, "text": note, "diff": "+x"}),
                );
                if model.waiting.is_some() && !model.responding {
                    model.answer.push(note);
                } else {
                    model.draft.push(note);
                }
            }
            Op::Remove(at) => {
                let mut ids =
                    Self::ids(&Self::shown_question(hub)["questions"][0]["reviewComments"]);
                ids.extend(Self::ids(&hub.published("composer")["reviewComments"]));
                let Some(id) = ids.get(at) else {
                    return;
                };
                hub.dispatch("composer.reviewComment.remove", json!({"id": id}));
                // An answer on its way after its question ended is not shown.
                let shown = if model.waiting.is_some() {
                    model.answer.len()
                } else {
                    0
                };
                if at < shown {
                    model.answer.remove(at);
                } else {
                    model.draft.remove(at - shown);
                }
            }
            Op::Answer => {
                let Some(request) = model.waiting.clone() else {
                    return;
                };
                hub.dispatch(
                    "composer.question.answer",
                    json!({"requestId": request, "answers": {"why": "typed"}}),
                );
                if !model.responding {
                    model.responding = true;
                    model.sent.push(model.answer.clone());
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
                    Err(hal_c2_shell::mc::McError::new("refused"))
                };
                hub.mc.reply(&hub.engine, index, result);
                model.responding = false;
                if !take && model.waiting.is_none() {
                    model.recover();
                }
                if take {
                    model.answer.clear();
                    model.typed = None;
                    if let Some(request) = model.waiting.take() {
                        self.streams.set(
                            hub,
                            THREAD,
                            "runtime-request",
                            &request,
                            json!({"status": "resolved"}),
                        );
                    }
                }
            }
            Op::Type(typed) => {
                let Some(request) = model.waiting.clone() else {
                    return;
                };
                let typed = typed.map(|n| format!("t{n}"));
                hub.dispatch(
                    "composer.question.type",
                    json!({"requestId": request, "questionId": "why",
                        "text": typed.clone().unwrap_or_default()}),
                );
                model.typed = typed;
            }
            Op::End(status) => {
                let Some(request) = model.waiting.take() else {
                    return;
                };
                self.streams.set(
                    hub,
                    THREAD,
                    "runtime-request",
                    &request,
                    json!({"status": status}),
                );
                if !model.responding {
                    model.recover();
                }
            }
        }
    }

    fn check(&self) {
        let (hub, model) = (&self.hub, &self.model);
        let shown = Self::shown_question(hub);
        assert_eq!(
            shown["requestId"].as_str().map(str::to_owned),
            model.waiting,
            "the question waiting"
        );
        let shown_answer = if model.waiting.is_some() {
            model.answer.clone()
        } else {
            Vec::new()
        };
        assert_eq!(
            Self::texts(&shown["questions"][0]["reviewComments"]),
            shown_answer,
            "the answer's comments"
        );
        assert_eq!(
            hub.published("composer")["text"]
                .as_str()
                .unwrap_or_default(),
            model.text,
            "the draft's text"
        );
        assert_eq!(
            Self::texts(&hub.published("composer")["reviewComments"]),
            model.draft,
            "the draft's comments"
        );
        let calls = hub.mc.calls.borrow();
        let sent: Vec<Vec<String>> = Self::responds(hub)
            .into_iter()
            .map(|i| Self::texts(&calls[i].2["context"]["records"]))
            .collect();
        assert_eq!(sent, model.sent, "the comments each answer carried");
        for &i in &Self::responds(hub) {
            let answer = calls[i].2["answers"]["why"].as_str().unwrap_or_default();
            let links = answer.matches("hal-c2-context://").count();
            assert_eq!(
                links,
                calls[i].2["context"]["records"]
                    .as_array()
                    .map_or(0, Vec::len),
                "the answer names each comment it carries: {answer}"
            );
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 96, ..ProptestConfig::default() })]

    #[test]
    fn comments_and_typing_go_with_the_answer_or_back_to_the_draft(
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

/// Typed into an answer already on its way, with nothing held before it was
/// sent: the question ending meanwhile gives nothing back to the draft yet,
/// and a refused reply gives it back (found by the property above).
#[test]
fn typing_after_sending_waits_for_the_reply() {
    let mut world = World::new();
    let ops = [
        Op::Ask,
        Op::Answer,
        Op::Type(Some(0)),
        Op::End("cancelled"),
        Op::Reply(false),
    ];
    for op in ops {
        world.step(op);
        world.check();
    }
}
