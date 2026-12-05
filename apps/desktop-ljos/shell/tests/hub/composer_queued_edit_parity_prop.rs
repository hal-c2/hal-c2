//! Editing a queued message with its attachments (tst_ComposerQueuedEditProp.cpp):
//! the composer shows the message's own attachments (`sent`) beside any the
//! user adds, with the draft's own set aside, and gives those back whichever
//! way the edit ends (saved, cancelled, or its run leaving the queue). A save
//! names the attachments only when they changed, and then names what the
//! composer showed: the ones kept and the ones added. The queue card lists
//! what each queued message carries, as the MC holds it. A save the MC
//! refused leaves the edit open, and saving again stores none of its images a
//! second time. Saves go one at a time, and of those made while one is
//! unanswered only the newest goes. Each thread keeps its own edit: going to
//! another thread and back finds it open, unless its message left the queue
//! meanwhile. A thread that moves to another machine ends its edit, and takes
//! the draft set aside for it along.

use hal_c2_shell::controllers::composer::kept;
use hal_c2_shell::json::Json;
use hal_c2_shell::store;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::composer::{DISPATCH, commands, on_threads, thread_row};
use crate::composer_queue::Streams;
use crate::page::failure;
use crate::workspace::{project, shell};

const KEY: &str = "env-1:t1";
const OTHER: &str = "env-1:t2";
const EDIT: &str = "queued-run.edit";
/// A 1x1 PNG.
const PNG: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";
const UNSTORED: &str = "?";

#[derive(Clone)]
struct Queued {
    run: String,
    attachments: Vec<String>,
    text: String,
}

#[derive(Default)]
struct Model {
    queue: Vec<Queued>,
    /// The thread's own draft attachments.
    draft_images: usize,
    editing: Option<String>,
    /// The edited message's attachments still on the edit.
    sent: Vec<String>,
    sent_changed: bool,
    /// What was added in the composer during the edit, in order: a file's id
    /// (file-n), an image's id once the MC stored it, UNSTORED until then.
    added: Vec<String>,
    /// The draft's attachments set aside for the edit.
    set_aside: usize,
    /// queued-run.edit commands the MC got.
    edits: usize,
    counter: usize,
    /// Images the MC has stored (stored-n).
    stored: usize,
    /// Files the MC took (file-n).
    files: usize,
    /// The thread lives on another machine now; nothing follows.
    moved: bool,
    /// The draft's text while no edit is open; the draft's text set aside
    /// for the edit; the edited message's text, in the composer.
    text: String,
    saved: String,
    shown: String,
}

impl Model {
    /// The MC stores the added images not stored yet.
    fn store_added(&mut self) {
        for id in &mut self.added {
            if id == UNSTORED {
                self.stored += 1;
                *id = format!("stored-{}", self.stored);
            }
        }
    }

    /// The edit ends: the draft set aside comes back.
    fn end(&mut self) {
        self.text = self.saved.clone();
        self.close();
    }

    /// The edited message started: a changed edit stays in an empty composer.
    fn left(&mut self) {
        self.text = if self.dirty() && self.saved.trim().is_empty() {
            self.shown.clone()
        } else {
            self.saved.clone()
        };
        self.close();
    }

    fn close(&mut self) {
        self.draft_images = self.set_aside + self.added.len();
        self.editing = None;
        self.sent.clear();
        self.sent_changed = false;
        self.added.clear();
        self.set_aside = 0;
    }

    fn own(&self) -> usize {
        if self.editing.is_some() {
            self.added.len()
        } else {
            self.draft_images
        }
    }

    fn dirty(&self) -> bool {
        self.sent_changed || !self.added.is_empty()
    }
}

#[derive(Clone, Debug)]
enum Op {
    Enqueue(usize),
    Attach,
    AttachFile,
    Edit(usize),
    RemoveSent(usize),
    Cancel,
    Save,
    SaveRefused,
    SaveWhileSaving(usize, bool),
    Leave,
    Away(bool),
    Move,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0usize..3).prop_map(Op::Enqueue),
        1 => Just(Op::Attach),
        1 => Just(Op::AttachFile),
        2 => (0usize..3).prop_map(Op::Edit),
        1 => (0usize..2).prop_map(Op::RemoveSent),
        1 => Just(Op::Cancel),
        1 => Just(Op::Save),
        1 => Just(Op::SaveRefused),
        1 => (1usize..3, any::<bool>()).prop_map(|(m, r)| Op::SaveWhileSaving(m, r)),
        1 => Just(Op::Leave),
        1 => any::<bool>().prop_map(Op::Away),
        1 => Just(Op::Move),
    ]
}

struct World {
    hub: Hub,
    streams: Streams,
    model: Model,
    stored: usize,
    files: usize,
    revision: u64,
    /// The ids of the composer's own attachments (the draft's, or those
    /// added to the edit) as last checked, and of the draft's set aside for
    /// the edit.
    own: Vec<String>,
    aside: Vec<String>,
    /// The ids the draft holds once an edit has just closed.
    expect_own: Option<Vec<String>>,
}

impl World {
    fn new() -> World {
        let hub = on_threads(&["t1", "t2"]);
        let mut streams = Streams::default();
        streams.answer(&hub);
        World {
            hub,
            streams,
            model: Model::default(),
            stored: 0,
            files: 0,
            revision: 0,
            own: Vec::new(),
            aside: Vec::new(),
            expect_own: None,
        }
    }

    fn edits(&self) -> Vec<Json> {
        commands(&self.hub)
            .into_iter()
            .filter(|c| c["type"] == EDIT)
            .collect()
    }

    /// The MC edits the queued message: its text, and its attachments when
    /// named.
    fn accept(&mut self, command: &Json) {
        let run = command["runId"].as_str().unwrap_or_default();
        let message = format!("message-{}", run.trim_start_matches("run-"));
        let mut fields = json!({"text": command["text"]});
        if command.get("attachments").is_some() {
            fields["attachments"] = command["attachments"].clone();
        }
        self.streams
            .set(&self.hub, "t1", "message", &message, fields);
    }

    /// Answers what the composer asked the MC: the images stored for a
    /// message, a file's upload, and the edit (refused, or held).
    fn settle(&mut self, refuse: bool, hold_edit: bool) {
        loop {
            if let Some(i) = self.hub.mc.pending("assets.persistChatAttachments") {
                let payload = self.hub.mc.calls.borrow()[i].2.clone();
                let mut images = Vec::new();
                for image in payload["attachments"].as_array().into_iter().flatten() {
                    let mut image = image.clone();
                    image.as_object_mut().map(|o| o.remove("dataUrl"));
                    self.stored += 1;
                    image["id"] = json!(format!("stored-{}", self.stored));
                    images.push(image);
                }
                self.hub
                    .mc
                    .reply(&self.hub.engine, i, Ok(json!({"attachments": images})));
                continue;
            }
            if let Some(i) = self.hub.mc.pending("attachments.createUploadUrl") {
                self.files += 1;
                let id = format!("file-{}", self.files);
                self.hub.mc.reply(
                    &self.hub.engine,
                    i,
                    Ok(json!({"attachmentId": id,
                        "relativeUrl": format!("/api/attachments/upload/{id}"),
                        "expiresAt": 4102444800000u64})),
                );
                continue;
            }
            if let Some(i) = self.hub.mc.pending("http.upload") {
                self.hub.mc.reply(&self.hub.engine, i, Ok(json!({})));
                continue;
            }
            if !hold_edit
                && let Some(i) = self.hub.mc.pending_where(DISPATCH, |c| c["type"] == EDIT)
            {
                let command = self.hub.mc.calls.borrow()[i].2.clone();
                if refuse {
                    self.hub
                        .mc
                        .reply(&self.hub.engine, i, Err(failure("The queue changed.")));
                } else {
                    self.accept(&command);
                    self.hub.mc.reply(&self.hub.engine, i, Ok(json!({})));
                }
                continue;
            }
            return;
        }
    }

    fn open(&mut self, key: &str) {
        self.hub.dispatch("thread.open", json!({"key": key}));
        self.streams.answer(&self.hub);
    }

    fn type_text(&mut self, text: &str) {
        self.revision += 1;
        self.hub.dispatch(
            "composer.text.set",
            json!({"target": KEY, "text": text, "cursor": text.chars().count(),
                "edit": {"clientId": "qml", "revision": self.revision}}),
        );
    }

    fn step(&mut self, op: Op) {
        if self.model.moved {
            return;
        }
        let editing = self.model.editing.is_some();
        // A save takes what was added along; any other close gives it back.
        let added_back = !matches!(op, Op::Save | Op::SaveWhileSaving(..));
        self.act(op);
        if editing && self.model.editing.is_none() && !self.model.moved {
            let mut draft = std::mem::take(&mut self.aside);
            if added_back {
                draft.extend(self.own.iter().cloned());
            }
            draft.sort();
            self.expect_own = Some(draft);
        }
    }

    fn act(&mut self, op: Op) {
        match op {
            Op::Enqueue(count) if self.model.queue.len() < 3 => {
                let n = self.model.counter + 1;
                let ids: Vec<String> = (0..count).map(|i| format!("sent-{n}-{i}")).collect();
                let message = self.streams.enqueue(&self.hub, "t1", false, false);
                let carried: Vec<Json> = ids
                    .iter()
                    .map(|id| {
                        json!({"type": "image", "id": id, "name": format!("{id}.png"),
                            "mimeType": "image/png", "sizeBytes": 10})
                    })
                    .collect();
                let id = message["id"].as_str().unwrap_or_default().to_owned();
                self.streams.set(
                    &self.hub,
                    "t1",
                    "message",
                    &id,
                    json!({"attachments": carried}),
                );
                self.model.queue.push(Queued {
                    run: format!("run-{n}"),
                    attachments: ids,
                    text: format!("queued {n}"),
                });
                self.model.counter += 1;
            }
            Op::Attach if self.model.own() < 2 => {
                self.hub.dispatch(
                    "composer.attach",
                    json!({"files": [{"name": "shot.png", "mimeType": "image/png",
                        "base64": PNG}]}),
                );
                if self.model.editing.is_some() {
                    self.model.added.push(UNSTORED.into());
                } else {
                    self.model.draft_images += 1;
                }
            }
            Op::AttachFile if self.model.editing.is_some() && self.model.added.len() < 3 => {
                self.hub.dispatch(
                    "composer.attach",
                    json!({"files": [{"name": "notes.md", "mimeType": "text/markdown",
                        "text": "# notes\n"}]}),
                );
                self.settle(false, false);
                self.model.files += 1;
                let id = format!("file-{}", self.model.files);
                self.model.added.push(id);
            }
            Op::Edit(at) if at < self.model.queue.len() => {
                let m = &mut self.model;
                match &m.editing {
                    None => {
                        m.set_aside = m.draft_images;
                        m.draft_images = 0;
                        m.saved = m.text.clone();
                        self.aside = self.own.clone();
                    }
                    Some(open) if *open != m.queue[at].run => {
                        // What was added for the message left goes aside with
                        // the draft.
                        m.set_aside += m.added.len();
                        m.added.clear();
                        self.aside.extend(self.own.iter().cloned());
                    }
                    Some(_) => {}
                }
                m.shown = m.queue[at].text.clone();
                let run = m.queue[at].run.clone();
                m.sent = m.queue[at].attachments.clone();
                m.editing = Some(run.clone());
                m.sent_changed = false;
                self.hub
                    .dispatch("composer.queue.edit", json!({"runId": run}));
            }
            Op::RemoveSent(at) if self.model.editing.is_some() && at < self.model.sent.len() => {
                let id = self.model.sent.remove(at);
                self.model.sent_changed = true;
                self.hub
                    .dispatch("composer.attachment.remove", json!({"id": id}));
            }
            Op::Cancel if self.model.editing.is_some() => {
                self.model.end();
                self.hub.dispatch("composer.queue.edit.cancel", json!({}));
            }
            Op::Save if self.model.editing.is_some() => {
                let run = self.model.editing.clone().unwrap();
                let named = self.model.dirty();
                let m = &mut self.model;
                m.edits += 1;
                if named {
                    m.store_added();
                    let kept_ids = m.sent.clone();
                    let added = m.added.clone();
                    for queued in &mut m.queue {
                        if queued.run == run {
                            // The added ones, in the order added, follow the
                            // kept ones.
                            queued.attachments = [kept_ids.clone(), added.clone()].concat();
                        }
                    }
                }
                m.added.clear();
                m.end();
                self.hub.dispatch("composer.submit", json!({}));
                self.settle(false, false);
                let last = self.edits().pop().expect("the save reached the MC");
                assert_eq!(last["runId"], run.as_str());
                // Named only when they changed.
                assert_eq!(last.get("attachments").is_some(), named, "{last}");
            }
            Op::SaveRefused if self.model.editing.is_some() => {
                let m = &mut self.model;
                m.edits += 1;
                if m.dirty() {
                    m.store_added();
                }
                self.hub.dispatch("composer.submit", json!({}));
                self.settle(true, false);
            }
            Op::SaveWhileSaving(more, refused)
                if self.model.editing.is_some() && !self.model.dirty() =>
            {
                let run = self.model.editing.clone().unwrap();
                let before = self.model.edits;
                self.type_text("save 0");
                self.hub.dispatch("composer.submit", json!({}));
                assert_eq!(self.edits().len(), before + 1);
                for i in 1..=more {
                    self.type_text(&format!("save {i}"));
                    self.hub.dispatch("composer.submit", json!({}));
                }
                // Still one: the rest wait for its answer.
                assert_eq!(self.edits().len(), before + 1);
                let first = self
                    .hub
                    .mc
                    .pending_where(DISPATCH, |c| c["type"] == EDIT)
                    .expect("the first save is unanswered");
                let command = self.hub.mc.calls.borrow()[first].2.clone();
                if refused {
                    self.hub
                        .mc
                        .reply(&self.hub.engine, first, Err(failure("The queue changed.")));
                } else {
                    self.accept(&command);
                    self.hub.mc.reply(&self.hub.engine, first, Ok(json!({})));
                }
                assert_eq!(self.edits().len(), before + 2, "only the newest goes");
                self.settle(false, false);
                let last = self.edits().pop().unwrap();
                assert_eq!(last["text"], format!("save {more}"));
                assert_eq!(last["runId"], run.as_str());
                let m = &mut self.model;
                m.edits += 2;
                for queued in &mut m.queue {
                    if queued.run == run {
                        queued.text = format!("save {more}");
                    }
                }
                m.end();
            }
            Op::Leave if !self.model.queue.is_empty() => {
                let run = self.model.queue.remove(0).run;
                if self.model.editing.as_deref() == Some(run.as_str()) {
                    self.model.left();
                }
                self.streams.leave(&self.hub, "t1", "running");
            }
            Op::Away(starts) if !starts || !self.model.queue.is_empty() => {
                self.open(OTHER);
                if starts {
                    let run = self.model.queue.remove(0).run;
                    if self.model.editing.as_deref() == Some(run.as_str()) {
                        self.model.left();
                    }
                    self.streams.leave(&self.hub, "t1", "running");
                }
                self.open(KEY);
            }
            Op::Move => {
                // Ending the edit gives back the draft set aside for it, and
                // what was added to the edit; otherwise the draft is as it was.
                let mut ids = if self.model.editing.is_some() {
                    self.model.end();
                    let mut ids = std::mem::take(&mut self.aside);
                    ids.extend(self.own.iter().cloned());
                    ids
                } else {
                    self.own.clone()
                };
                ids.sort();
                let text = self.model.text.clone();
                self.model.queue.clear();
                self.model.moved = true;
                let mut row = thread_row("t1");
                row[3]["movedTo"] = json!({"environmentId": "env-b", "mc": "mc-b"});
                shell(&self.hub, vec![project(json!({})), row, thread_row("t2")]);
                let there = "env-b:t1";
                let located = store::with(&self.hub.engine, |s| s.located(KEY));
                assert_eq!(located, there);
                assert_eq!(
                    kept::attachments(&self.hub.engine, there).len(),
                    self.model.draft_images,
                    "the draft's attachments follow the thread"
                );
                let mut moved: Vec<String> = kept::attachments(&self.hub.engine, there)
                    .iter()
                    .map(|a| a["id"].as_str().unwrap_or_default().to_owned())
                    .collect();
                moved.sort();
                assert_eq!(moved, ids, "the draft's own attachments follow the thread");
                assert!(kept::attachments(&self.hub.engine, KEY).is_empty());
                assert!(self.hub.published("composer")["editingQueuedRunId"].is_null());
                assert_eq!(
                    kept::draft(&self.hub.engine, there),
                    text,
                    "the draft follows"
                );
                assert_eq!(self.edits().len(), self.model.edits);
                assert_eq!(self.stored, self.model.stored);
            }
            _ => {}
        }
    }

    fn check(&mut self) {
        let m = &self.model;
        if m.moved {
            return;
        }
        if m.editing.is_none() {
            assert_eq!(
                kept::draft(&self.hub.engine, KEY),
                m.text,
                "the draft's text"
            );
        }
        let composer = self.hub.published("composer");
        let editing = &composer["editingQueuedRunId"];
        match &m.editing {
            Some(run) => assert_eq!(editing, run.as_str(), "{composer}"),
            None => assert!(editing.is_null(), "{composer}"),
        }
        let mut sent = Vec::new();
        let mut own = Vec::new();
        for attachment in composer["attachments"].as_array().into_iter().flatten() {
            let id = attachment["id"].as_str().unwrap_or_default().to_owned();
            if attachment["sent"] == true {
                sent.push(id);
            } else {
                own.push(id);
            }
        }
        own.sort();
        assert_eq!(sent, m.sent, "what the edit carries: {composer}");
        assert_eq!(own.len(), m.own(), "what the composer adds: {composer}");
        if let Some(expected) = self.expect_own.take() {
            assert_eq!(
                own, expected,
                "the draft's own attachments, given back: {composer}"
            );
        }
        self.own = own;
        // The queue card lists what each message carries.
        let turn = self.hub.published("turn");
        let queue = turn["queue"].as_array().cloned().unwrap_or_default();
        assert_eq!(queue.len(), m.queue.len(), "{turn}");
        for (shown, expected) in queue.iter().zip(&m.queue) {
            assert_eq!(shown["runId"], expected.run.as_str());
            let carried: Vec<String> = shown["attachments"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|a| a["id"].as_str().unwrap_or_default().to_owned())
                .collect();
            assert_eq!(carried, expected.attachments, "{turn}");
        }
        assert_eq!(self.edits().len(), m.edits, "the saves the MC got");
        // No image is stored twice.
        assert_eq!(self.stored, m.stored, "the images the MC stored");
    }
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 64, ..ProptestConfig::default() })]

    #[test]
    fn a_queued_messages_edit_shows_and_saves_its_attachments_and_gives_the_drafts_back(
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
