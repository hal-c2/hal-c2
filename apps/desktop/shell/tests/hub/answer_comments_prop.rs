//! Review comments and files while the agent waits on an answer, as a state
//! machine (features/composer/question-answers.feature, upstream #34855):
//! questions asked one after another, comments added and taken off, files
//! attached, answers sent and the MC taking or refusing them, and a queued
//! message edited meanwhile, in any order. A comment added while a question
//! waits goes with that question's answer, and with nothing else; one added
//! with no question waiting, or while the answer is on its way, stays in the
//! draft. An answer the MC took lets go of its comments; one it refused
//! keeps them for the next try. A question that ends unanswered (the turn
//! stopped, the question expired) gives what was typed, its files and its
//! comments back to the draft (#3511, upstream #23617), once no answer from
//! here is on its way; during a queued-message edit they go to the draft the
//! edit set aside, and show once it ends. One another device answered lets
//! go of all of it (upstream #25457).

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
    /// A file attached to the waiting question's answer, uploaded at once.
    Attach,
    /// A queued message's edit opens (a new queued message, while no
    /// question waits) or, when false, is cancelled.
    Edit(bool),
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
        2 => Just(Op::Attach),
        2 => any::<bool>().prop_map(Op::Edit),
    ]
}

/// A queued message being edited: its text, and the review comments that
/// came back to the draft it set aside.
struct Edit {
    run: String,
    text: String,
    comments: Vec<String>,
}

#[derive(Default)]
struct Model {
    /// The question waiting, if any.
    waiting: Option<String>,
    responding: bool,
    /// How the question ended while its answer was on its way.
    ended: Option<&'static str>,
    /// The files the waiting answer holds and the draft's, by name.
    answer_files: Vec<String>,
    files: Vec<String>,
    attached: u32,
    /// The queued-message edit open, and the queued messages made.
    edit: Option<Edit>,
    queued: u32,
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
    /// The held answer goes back to the draft (the one an edit set aside):
    /// its text after the draft's, its files and comments after the
    /// draft's.
    fn recover(&mut self) {
        if let Some(typed) = self.typed.take() {
            self.text = if self.text.is_empty() {
                typed
            } else {
                format!("{}\n\n{typed}", self.text)
            };
        }
        self.files.append(&mut self.answer_files);
        match &mut self.edit {
            Some(edit) => edit.comments.append(&mut self.answer),
            None => self.draft.append(&mut self.answer),
        }
    }

    /// How the question ended decides: answered elsewhere lets go of the
    /// held answer, unanswered gives it back.
    fn ended(&mut self, status: &str) {
        if status == "resolved" {
            self.typed = None;
            self.answer.clear();
            self.answer_files.clear();
        } else {
            self.recover();
        }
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
                let ended = model.ended.take();
                if !take && model.waiting.is_none() {
                    model.ended(ended.unwrap_or("cancelled"));
                }
                if take {
                    model.answer.clear();
                    model.answer_files.clear();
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
                if model.responding {
                    model.ended = Some(status);
                } else {
                    model.ended(status);
                }
            }
            Op::Attach => {
                let Some(request) = model.waiting.clone() else {
                    return;
                };
                if model.responding {
                    return;
                }
                model.attached += 1;
                let name = format!("f{}.txt", model.attached);
                hub.dispatch(
                    "composer.question.attach",
                    json!({"requestId": request, "questionId": "why",
                        "files": [{"name": name, "text": "x"}]}),
                );
                Self::upload(hub, model.attached);
                model.answer_files.push(name);
            }
            Op::Edit(true) => {
                // A waiting question keeps the queue from being edited.
                if model.edit.is_some() || model.waiting.is_some() {
                    return;
                }
                let message = self.streams.enqueue(hub, THREAD, false, false);
                model.queued += 1;
                let run = format!("run-{}", model.queued);
                hub.dispatch("composer.queue.edit", json!({"runId": run}));
                model.edit = Some(Edit {
                    run,
                    text: message["text"].as_str().unwrap_or_default().to_owned(),
                    comments: Vec::new(),
                });
            }
            Op::Edit(false) => {
                let Some(edit) = model.edit.take() else {
                    return;
                };
                hub.dispatch("composer.queue.edit.cancel", json!({}));
                let added = std::mem::take(&mut model.draft);
                model.draft = edit.comments;
                model.draft.extend(added);
            }
        }
    }

    /// The MC answers the file's upload: where to put it, and that it took it.
    fn upload(hub: &Hub, n: u32) {
        loop {
            if let Some(i) = hub.mc.pending("attachments.createUploadUrl") {
                let id = format!("file-{n}");
                hub.mc.reply(
                    &hub.engine,
                    i,
                    Ok(json!({"attachmentId": id,
                        "relativeUrl": format!("/api/attachments/upload/{id}"),
                        "expiresAt": 4102444800000u64})),
                );
                continue;
            }
            if let Some(i) = hub.mc.pending("http.upload") {
                hub.mc.reply(&hub.engine, i, Ok(json!({})));
                continue;
            }
            break;
        }
    }

    fn names(list: &Json) -> Vec<String> {
        list.as_array()
            .into_iter()
            .flatten()
            .map(|a| a["name"].as_str().unwrap_or_default().to_owned())
            .collect()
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
        let composer = hub.published("composer");
        // An edit shows its message; the draft it set aside waits.
        let (text, files) = match &model.edit {
            Some(edit) => (edit.text.clone(), Vec::new()),
            None => (model.text.clone(), model.files.clone()),
        };
        assert_eq!(
            composer["editingQueuedRunId"].as_str(),
            model.edit.as_ref().map(|e| e.run.as_str()),
            "the queued message being edited"
        );
        assert_eq!(
            composer["text"].as_str().unwrap_or_default(),
            text,
            "the composer's text"
        );
        assert_eq!(
            Self::names(&composer["attachments"]),
            files,
            "the composer's files"
        );
        let answer_files = if model.waiting.is_some() {
            model.answer_files.clone()
        } else {
            Vec::new()
        };
        assert_eq!(
            Self::names(&shown["questions"][0]["attachments"]),
            answer_files,
            "the answer's files"
        );
        assert_eq!(
            Self::texts(&composer["reviewComments"]),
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

/// A question that ends unanswered while a queued message is edited: its
/// review comment waits in the draft the edit set aside, not in the edit on
/// screen, and shows once the edit ends (#3659).
#[test]
fn comments_of_an_ended_answer_wait_for_the_edit_to_end() {
    let mut world = World::new();
    let ops = [
        Op::Edit(true),
        Op::Ask,
        Op::Comment,
        Op::Attach,
        Op::End("cancelled"),
        Op::Edit(false),
    ];
    for op in ops {
        world.step(op);
        world.check();
    }
    let composer = world.hub.published("composer");
    assert_eq!(World::texts(&composer["reviewComments"]), ["c1"]);
    assert_eq!(World::names(&composer["attachments"]), ["f1.txt"]);
}

/// Another device answers a question whose answer holds typed text, a file
/// and a review comment: none of it comes to the draft (upstream #25457).
#[test]
fn an_answer_from_another_device_lets_go_of_what_was_held() {
    let mut world = World::new();
    let ops = [
        Op::Ask,
        Op::Type(Some(1)),
        Op::Comment,
        Op::Attach,
        Op::End("resolved"),
    ];
    for op in ops {
        world.step(op);
        world.check();
    }
    let composer = world.hub.published("composer");
    assert_eq!(composer["text"].as_str().unwrap_or_default(), "");
    assert!(World::texts(&composer["reviewComments"]).is_empty());
    assert!(World::names(&composer["attachments"]).is_empty());
}
