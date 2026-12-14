//! The composer's sends as a state machine (tst_ComposerProp.cpp): prompts
//! typed and sent on two threads, the MC answering each thread's oldest
//! dispatch in any order, taking it, refusing it or dropping the answer.
//! Each thread has one dispatch in flight and its messages reach the MC in
//! the order they were sent; a refused prompt and the ones behind it come
//! back to an empty draft or wait behind a toast; nothing else moves.

use std::collections::VecDeque;

use hal_c2_shell::mc::McError;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::{
    DISPATCH, commands, draft, on_threads, open, pending_to, running_with_session, use_session,
};

const THREADS: [&str; 2] = ["t1", "t2"];

#[derive(Clone, Copy, Debug)]
enum Answer {
    Take,
    Refuse,
    /// The connection went before the answer came.
    Drop,
}

#[derive(Clone, Debug)]
enum Op {
    /// Replaces the shown draft with a new prompt, or empties it.
    Type {
        empty: bool,
    },
    Send,
    Answer {
        thread: usize,
        answer: Answer,
    },
    Open {
        thread: usize,
    },
    /// Clicks the newest toast's action, if it has one.
    Click,
}

fn op() -> impl Strategy<Value = Op> {
    let answer = prop_oneof![
        4 => Just(Answer::Take),
        2 => Just(Answer::Refuse),
        1 => Just(Answer::Drop),
    ];
    prop_oneof![
        4 => (0u8..5).prop_map(|n| Op::Type { empty: n == 0 }),
        4 => Just(Op::Send),
        5 => (0usize..2, answer).prop_map(|(thread, answer)| Op::Answer { thread, answer }),
        2 => (0usize..2).prop_map(|thread| Op::Open { thread }),
        1 => Just(Op::Click),
    ]
}

#[derive(Clone, Debug, PartialEq)]
struct Toast {
    title: String,
    /// What "Restore prompt" gives back, and to which thread.
    restores: Option<(usize, String)>,
}

#[derive(Default)]
struct Model {
    open: usize,
    drafts: [String; 2],
    /// The thread's sends, the oldest at the MC.
    queues: [VecDeque<String>; 2],
    /// What reached the MC, per thread, in order.
    dispatched: [Vec<String>; 2],
    /// Newest first.
    toasts: Vec<Toast>,
    typed: u32,
}

struct World {
    hub: Hub,
    model: Model,
}

impl World {
    fn new() -> World {
        World {
            hub: on_threads(&THREADS),
            model: Model::default(),
        }
    }

    fn target(thread: usize) -> String {
        format!("env-1:{}", THREADS[thread])
    }

    fn step(&mut self, op: Op) {
        let (hub, model) = (&self.hub, &mut self.model);
        match op {
            Op::Type { empty } => {
                let text = if empty {
                    String::new()
                } else {
                    model.typed += 1;
                    format!("p{}", model.typed)
                };
                hub.dispatch(
                    "composer.text.set",
                    json!({"target": Self::target(model.open), "text": text,
                        "cursor": text.encode_utf16().count()}),
                );
                model.drafts[model.open] = text;
            }
            Op::Send => {
                hub.dispatch("composer.submit", json!({}));
                let t = model.open;
                let prompt = std::mem::take(&mut model.drafts[t]);
                if !prompt.trim().is_empty() {
                    model.queues[t].push_back(prompt.clone());
                    if model.queues[t].len() == 1 {
                        model.dispatched[t].push(prompt);
                    }
                }
            }
            Op::Answer { thread: t, answer } => {
                let Some(index) = pending_to(hub, THREADS[t]) else {
                    return;
                };
                let result = match answer {
                    Answer::Take => Ok(json!({})),
                    Answer::Refuse => Err(McError::new("refused")),
                    Answer::Drop => Err(McError::new("disconnected")),
                };
                hub.mc.reply(&hub.engine, index, result);
                match answer {
                    Answer::Take => {
                        model.queues[t].pop_front();
                        if let Some(next) = model.queues[t].front() {
                            model.dispatched[t].push(next.clone());
                        }
                    }
                    // Kept for the thread's messages to settle.
                    Answer::Drop => model.queues[t].clear(),
                    Answer::Refuse => {
                        let restored = model.queues[t].drain(..).collect::<Vec<_>>().join("\n\n");
                        let restores = if model.drafts[t].is_empty() {
                            model.drafts[t] = restored;
                            None
                        } else {
                            Some((t, restored))
                        };
                        model.toasts.insert(
                            0,
                            Toast {
                                title: "Failed to send message".into(),
                                restores,
                            },
                        );
                    }
                }
            }
            Op::Open { thread } => {
                open(hub, THREADS[thread]);
                model.open = thread;
            }
            Op::Click => {
                let Some(newest) = model.toasts.first() else {
                    return;
                };
                if newest.restores.is_none() {
                    return;
                }
                let id = hub.published("toasts")["items"][0]["id"].clone();
                hub.dispatch(
                    "notification.action",
                    json!({"id": id, "actionId": "primary"}),
                );
                let Some((t, text)) = model.toasts.remove(0).restores else {
                    return;
                };
                // Only into an emptied draft, which it then shows.
                if model.drafts[t].is_empty() {
                    model.drafts[t] = text;
                    model.open = t;
                }
            }
        }
    }

    fn check(&self) {
        let (hub, model) = (&self.hub, &self.model);
        assert_eq!(
            hub.published("composer")["target"],
            Self::target(model.open).as_str()
        );
        let calls = hub.mc.calls.borrow();
        for (t, thread) in THREADS.iter().enumerate() {
            assert_eq!(draft(hub, thread), model.drafts[t], "{thread}'s draft");
            let dispatches: Vec<usize> = (0..calls.len())
                .filter(|&i| calls[i].1 == DISPATCH && calls[i].2["threadId"] == *thread)
                .collect();
            let texts: Vec<&str> = dispatches
                .iter()
                .map(|&i| calls[i].2["text"].as_str().unwrap_or_default())
                .collect();
            assert_eq!(
                texts, model.dispatched[t],
                "what reached the MC for {thread}"
            );
            let in_flight = dispatches.iter().filter(|&&i| hub.mc.is_pending(i)).count();
            assert_eq!(
                in_flight,
                usize::from(!model.queues[t].is_empty()),
                "{thread}'s dispatches in flight"
            );
        }
        let toasts: Vec<(String, bool)> = hub.published("toasts")["items"]
            .as_array()
            .cloned()
            .unwrap_or_default()
            .iter()
            .map(|t| {
                (
                    t["title"].as_str().unwrap_or_default().to_owned(),
                    t["actions"][0]["label"] == "Restore prompt",
                )
            })
            .collect();
        let expected: Vec<(String, bool)> = model
            .toasts
            .iter()
            .map(|t| (t.title.clone(), t.restores.is_some()))
            .collect();
        assert_eq!(toasts, expected);
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 128, ..ProptestConfig::default() })]

    #[test]
    fn sends_follow_their_model(ops in proptest::collection::vec(op(), 1..40)) {
        let mut world = World::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}

/// A running thread whose provider sessions may or may not steer, sent to
/// with each intent: steer is offered, and used, only while the session
/// of the current run can steer, whatever the sessions it left behind say.
#[derive(Clone, Debug)]
enum SteerOp {
    /// The current session reports whether it can steer.
    Session(bool),
    /// The thread moves to a new provider: a new run on a new session,
    /// the old one left behind.
    Switch(bool),
    Send(&'static str),
}

fn steer_op() -> impl Strategy<Value = SteerOp> {
    prop_oneof![
        any::<bool>().prop_map(SteerOp::Session),
        any::<bool>().prop_map(SteerOp::Switch),
        prop_oneof![Just("steer"), Just("restart"), Just("")].prop_map(SteerOp::Send),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    #[test]
    fn steer_is_offered_only_when_the_session_can_steer(
        ops in proptest::collection::vec(steer_op(), 1..12)
    ) {
        use crate::composer_queue::Streams;
        let hub = running_with_session(true);
        let mut streams = Streams::default();
        streams.answer(&hub);
        use_session(&hub, &mut streams, 1, true);
        let mut steers = true;
        let mut session = 1;
        let mut seen = 0;
        for op in ops {
            match op {
                SteerOp::Session(now) => {
                    streams.set(
                        &hub,
                        "t1",
                        "provider-session",
                        &format!("s{session}"),
                        json!({"capabilities": {"turns": {"supportsActiveSteering": now}}}),
                    );
                    steers = now;
                }
                SteerOp::Switch(now) => {
                    session += 1;
                    use_session(&hub, &mut streams, session, now);
                    steers = now;
                }
                SteerOp::Send(intent) => {
                    hub.dispatch(
                        "composer.text.set",
                        json!({"target": "env-1:t1", "text": "more", "cursor": 4}),
                    );
                    hub.dispatch("composer.submit", json!({"intent": intent}));
                    hub.mc.answer(&hub.engine, DISPATCH, Ok(json!({})));
                    let sent = commands(&hub);
                    prop_assert_eq!(sent.len(), seen + 1);
                    let mode = sent[seen]["dispatchMode"]["type"].clone();
                    seen += 1;
                    if !steers {
                        prop_assert_eq!(mode, "queue_after_active");
                    }
                }
            }
            prop_assert_eq!(hub.published("composer")["canSteer"].clone(), json!(steers));
        }
    }
}

const PERSIST: &str = "assets.persistChatAttachments";

#[derive(Clone, Debug)]
enum RefusalOp {
    Type {
        empty: bool,
    },
    /// Attach `count` photos (0 clears all attachments on the open thread).
    Attach {
        count: usize,
    },
    /// Add `count` terminal context excerpts (0 clears all excerpts on the open thread).
    Context {
        count: usize,
    },
    /// Add a quoted reply (carries no context record toward the 200 cap).
    AddQuote,
    /// Change Antigravity's availability and whether `gemini-3` is in its catalog.
    SetAntigravity {
        ready: bool,
        listed: bool,
    },
    /// Switch the open thread.
    Open {
        thread: usize,
    },
    Send,
    /// Answer the oldest pending persist or dispatch on `thread`.
    Answer {
        thread: usize,
        accept: bool,
    },
}

fn refusal_op() -> impl Strategy<Value = RefusalOp> {
    prop_oneof![
        3 => (0u8..4).prop_map(|n| RefusalOp::Type { empty: n == 0 }),
        3 => prop_oneof![
            Just(RefusalOp::Attach { count: 0 }),
            Just(RefusalOp::Attach { count: 1 }),
            Just(RefusalOp::Attach { count: 50 }),
            Just(RefusalOp::Attach { count: 101 }),
        ],
        3 => prop_oneof![
            Just(RefusalOp::Context { count: 0 }),
            Just(RefusalOp::Context { count: 1 }),
            Just(RefusalOp::Context { count: 100 }),
            Just(RefusalOp::Context { count: 201 }),
        ],
        1 => Just(RefusalOp::AddQuote),
        3 => (any::<bool>(), any::<bool>())
            .prop_map(|(ready, listed)| RefusalOp::SetAntigravity { ready, listed }),
        2 => (0usize..2).prop_map(|thread| RefusalOp::Open { thread }),
        5 => Just(RefusalOp::Send),
        4 => (0usize..2, any::<bool>())
            .prop_map(|(thread, accept)| RefusalOp::Answer { thread, accept }),
    ]
}

#[derive(Clone, Debug, Default)]
struct RefusalDraft {
    text: String,
    attachments: usize,
    /// Non-empty terminal context excerpts (each becomes 1 record).
    contexts: usize,
    /// Quoted replies (ride as links with no record, but count as carries()).
    quotes: usize,
}

impl RefusalDraft {
    fn has_extras(&self) -> bool {
        self.attachments > 0 || self.contexts > 0 || self.quotes > 0
    }

    fn empty(&self) -> bool {
        self.text.trim().is_empty() && !self.has_extras()
    }
}

#[derive(Clone, Debug)]
struct InFlightSend {
    draft: RefusalDraft,
    /// Waiting on `assets.persistChatAttachments` before `message.dispatch`.
    needs_persist: bool,
}

struct RefusalModel {
    open: usize,
    drafts: [RefusalDraft; 2],
    queues: [VecDeque<InFlightSend>; 2],
    dispatched: [usize; 2],
    ag_ready: bool,
    ag_listed: bool,
    /// Newest first: (title, body_prefix).
    toasts: Vec<(String, String)>,
    typed: u32,
}

impl Default for RefusalModel {
    fn default() -> Self {
        Self {
            open: 0,
            drafts: Default::default(),
            queues: Default::default(),
            dispatched: [0, 0],
            ag_ready: false,
            ag_listed: true,
            toasts: Vec::new(),
            typed: 0,
        }
    }
}

struct RefusalWorld {
    hub: Hub,
    model: RefusalModel,
}

impl RefusalWorld {
    fn new() -> Self {
        let hub = crate::workspace::clustered(hal_c2_shell::Launch::default());
        hub.mc.set_ready(&hub.engine, true);
        let t1 = crate::composer::thread_row("t1");
        let mut t2 = crate::composer::thread_row("t2");
        t2[3]["modelSelection"] = json!({"instanceId": "antigravity", "model": "gemini-3"});
        crate::workspace::shell(&hub, vec![crate::workspace::project(json!({})), t1, t2]);
        open(&hub, "t1");
        let world = Self {
            hub,
            model: RefusalModel::default(),
        };
        world.publish_providers();
        world
    }

    fn publish_providers(&self) {
        let ag_models = if self.model.ag_listed {
            json!([{"slug": "gemini-3", "name": "Gemini 3"}])
        } else {
            json!([{"slug": "gemini-other", "name": "Gemini Other"}])
        };
        let ag_status = if self.model.ag_ready {
            "ready"
        } else {
            "error"
        };
        self.hub.mc.frame(
            &self.hub.engine,
            "config",
            "",
            json!({"t": "config", "config": {
                "availableEditors": [],
                "keybindingRules": [],
                "providers": [
                    {
                        "instanceId": "codex",
                        "driver": "codex",
                        "enabled": true,
                        "installed": true,
                        "status": "ready",
                        "models": [{"slug": "gpt-a", "name": "gpt-a", "isDefault": true}],
                    },
                    {
                        "instanceId": "antigravity",
                        "driver": "antigravity",
                        "displayName": "Antigravity",
                        "enabled": true,
                        "installed": self.model.ag_ready,
                        "status": ag_status,
                        "models": ag_models,
                    },
                ],
            }}),
        );
    }

    fn target(thread: usize) -> String {
        format!("env-1:{}", THREADS[thread])
    }

    fn pending_persist(&self, thread: usize) -> Option<usize> {
        let calls = self.hub.mc.calls.borrow();
        (0..calls.len()).find(|&i| {
            calls[i].1 == PERSIST
                && calls[i].2["threadId"] == THREADS[thread]
                && self.hub.mc.is_pending(i)
        })
    }

    fn step(&mut self, op: RefusalOp) {
        match op {
            RefusalOp::Type { empty } => {
                let text = if empty {
                    String::new()
                } else {
                    self.model.typed += 1;
                    format!("m{}", self.model.typed)
                };
                self.hub.dispatch(
                    "composer.text.set",
                    json!({
                        "target": Self::target(self.model.open),
                        "text": text,
                        "cursor": text.encode_utf16().count(),
                    }),
                );
                self.model.drafts[self.model.open].text = text;
            }
            RefusalOp::Attach { count } => {
                let t = self.model.open;
                if count == 0 {
                    let ids: Vec<String> = self.hub.published("composer")["attachments"]
                        .as_array()
                        .cloned()
                        .unwrap_or_default()
                        .iter()
                        .filter_map(|a| a["id"].as_str().map(str::to_owned))
                        .collect();
                    for id in ids {
                        self.hub
                            .dispatch("composer.attachment.remove", json!({"id": id}));
                    }
                    self.model.drafts[t].attachments = 0;
                } else {
                    let files: Vec<serde_json::Value> = (0..count)
                        .map(|i| {
                            json!({
                                "name": format!("a{i}.png"),
                                "mimeType": "image/png",
                                "base64": "AQID",
                            })
                        })
                        .collect();
                    self.hub
                        .dispatch("composer.attach", json!({"files": files}));
                    self.model.drafts[t].attachments += count;
                }
            }
            RefusalOp::Context { count } => {
                let t = self.model.open;
                if count == 0 {
                    let ids: Vec<String> = self.hub.published("composer")["terminalContexts"]
                        .as_array()
                        .cloned()
                        .unwrap_or_default()
                        .iter()
                        .filter_map(|c| c["id"].as_str().map(str::to_owned))
                        .collect();
                    for id in ids {
                        self.hub
                            .dispatch("composer.terminalContext.remove", json!({"id": id}));
                    }
                    let cids: Vec<String> = self.hub.published("composer")["citations"]
                        .as_array()
                        .cloned()
                        .unwrap_or_default()
                        .iter()
                        .filter_map(|c| c["id"].as_str().map(str::to_owned))
                        .collect();
                    for id in cids {
                        self.hub
                            .dispatch("composer.citation.remove", json!({"id": id}));
                    }
                    self.model.drafts[t].contexts = 0;
                    self.model.drafts[t].quotes = 0;
                } else {
                    for i in 0..count {
                        self.hub.dispatch(
                            "composer.terminalContext.add",
                            json!({
                                "terminalId": "term-1",
                                "terminalLabel": "Shell",
                                "lineStart": i + 1,
                                "lineEnd": i + 1,
                                "text": "out",
                            }),
                        );
                    }
                    self.model.drafts[t].contexts += count;
                }
            }
            RefusalOp::AddQuote => {
                let t = self.model.open;
                self.hub.dispatch(
                    "composer.citation.add",
                    json!({
                        "messageId": "m-1",
                        "text": "quoted",
                        "start": 0,
                        "end": 6,
                    }),
                );
                self.model.drafts[t].quotes += 1;
            }
            RefusalOp::SetAntigravity { ready, listed } => {
                self.model.ag_ready = ready;
                self.model.ag_listed = listed;
                self.publish_providers();
            }
            RefusalOp::Open { thread } => {
                open(&self.hub, THREADS[thread]);
                self.model.open = thread;
            }
            RefusalOp::Send => {
                self.hub.dispatch("composer.submit", json!({}));
                let t = self.model.open;
                let current = &self.model.drafts[t];
                // 1. Carry limits (attachments > 100, then context records > 200).
                if current.attachments > 100 {
                    self.model.toasts.insert(
                        0,
                        (
                            "Message not sent".into(),
                            "Remove attachments until there are at most 100.".into(),
                        ),
                    );
                    return;
                }
                if current.contexts > 200 {
                    self.model.toasts.insert(
                        0,
                        (
                            "Message not sent".into(),
                            "Remove context items until there are at most 200.".into(),
                        ),
                    );
                    return;
                }
                if current.empty() {
                    return;
                }
                // 2. Antigravity unavailable on t2 (t1 runs on ready Codex).
                if t == 1 && (!self.model.ag_ready || !self.model.ag_listed) {
                    self.model.toasts.insert(
                        0,
                        (
                            "Antigravity model unavailable".into(),
                            "Set up Antigravity on the desktop, or choose another model.".into(),
                        ),
                    );
                    return;
                }
                // Allowed: draft empties and enters the thread's send queue.
                let taken = std::mem::take(&mut self.model.drafts[t]);
                let needs_persist = taken.attachments > 0;
                self.model.queues[t].push_back(InFlightSend {
                    draft: taken,
                    needs_persist,
                });
                if self.model.queues[t].len() == 1 && !needs_persist {
                    self.model.dispatched[t] += 1;
                }
            }
            RefusalOp::Answer { thread: t, accept } => {
                if self.model.queues[t]
                    .front()
                    .is_some_and(|f| f.needs_persist)
                {
                    let Some(idx) = self.pending_persist(t) else {
                        return;
                    };
                    if accept {
                        self.hub
                            .mc
                            .reply(&self.hub.engine, idx, Ok(json!({"attachments": []})));
                        if let Some(front) = self.model.queues[t].front_mut() {
                            front.needs_persist = false;
                        }
                        self.model.dispatched[t] += 1;
                    } else {
                        self.hub.mc.reply(
                            &self.hub.engine,
                            idx,
                            Err(McError::new("upload failed")),
                        );
                        self.fail_queue(t, "upload failed");
                    }
                    return;
                }
                let Some(idx) = pending_to(&self.hub, THREADS[t]) else {
                    return;
                };
                if accept {
                    self.hub.mc.reply(&self.hub.engine, idx, Ok(json!({})));
                    self.model.queues[t].pop_front();
                    if self.model.queues[t]
                        .front()
                        .is_some_and(|next| !next.needs_persist)
                    {
                        self.model.dispatched[t] += 1;
                    }
                } else {
                    self.hub
                        .mc
                        .reply(&self.hub.engine, idx, Err(McError::new("refused")));
                    self.fail_queue(t, "refused");
                }
            }
        }
    }

    fn fail_queue(&mut self, t: usize, body: &str) {
        let failed: Vec<InFlightSend> = self.model.queues[t].drain(..).collect();
        let restored = failed
            .iter()
            .map(|s| s.draft.text.as_str())
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("\n\n");
        let toast_body = if restored.is_empty() || self.model.drafts[t].text.is_empty() {
            if !restored.is_empty() {
                self.model.drafts[t].text = restored;
            }
            body
        } else {
            "Your newer draft is unchanged. Restore the failed prompt when this composer is empty."
        };
        self.model.drafts[t].attachments +=
            failed.iter().map(|s| s.draft.attachments).sum::<usize>();
        self.model.drafts[t].contexts += failed.iter().map(|s| s.draft.contexts).sum::<usize>();
        self.model.drafts[t].quotes += failed.iter().map(|s| s.draft.quotes).sum::<usize>();
        self.model
            .toasts
            .insert(0, ("Failed to send message".into(), toast_body.into()));
    }

    fn check(&self) {
        let open_t = self.model.open;
        let published = self.hub.published("composer");
        assert_eq!(published["target"], Self::target(open_t).as_str());
        assert_eq!(
            published["attachments"].as_array().map(Vec::len),
            Some(self.model.drafts[open_t].attachments),
            "open thread attachments"
        );
        assert_eq!(
            published["terminalContexts"].as_array().map(Vec::len),
            Some(self.model.drafts[open_t].contexts),
            "open thread terminal contexts"
        );
        assert_eq!(
            published["citations"].as_array().map(Vec::len),
            Some(self.model.drafts[open_t].quotes),
            "open thread citations"
        );
        let calls = self.hub.mc.calls.borrow();
        for (t, thread) in THREADS.iter().enumerate() {
            assert_eq!(
                draft(&self.hub, thread),
                self.model.drafts[t].text,
                "{thread} draft"
            );
            let dispatches = calls
                .iter()
                .filter(|(_, m, c)| m == DISPATCH && c["threadId"] == *thread)
                .count();
            assert_eq!(
                dispatches, self.model.dispatched[t],
                "{thread} dispatch count"
            );
        }
        let actual_toasts: Vec<(String, String)> = self.hub.published("toasts")["items"]
            .as_array()
            .cloned()
            .unwrap_or_default()
            .iter()
            .map(|t| {
                (
                    t["title"].as_str().unwrap_or_default().to_owned(),
                    t["description"].as_str().unwrap_or_default().to_owned(),
                )
            })
            .collect();
        assert_eq!(actual_toasts.len(), self.model.toasts.len());
        for (actual, expected) in actual_toasts.iter().zip(self.model.toasts.iter()) {
            assert_eq!(actual.0, expected.0, "toast title");
            assert!(
                actual.1.contains(&expected.1),
                "toast body {:?} should contain {:?}",
                actual.1,
                expected.1
            );
        }
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn refusals_follow_their_model(ops in proptest::collection::vec(refusal_op(), 1..30)) {
        let mut world = RefusalWorld::new();
        world.check();
        for op in ops {
            world.step(op);
            world.check();
        }
    }
}
