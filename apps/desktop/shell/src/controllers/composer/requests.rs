//! The composer's actions: the text and its suggestions, the history, the
//! picker's model and options, the modes, the stash, the thread's pending
//! requests and its queue.

use std::collections::HashMap;
use std::sync::LazyLock;

use ljos::prelude::Engine;
use regex::Regex;
use serde_json::json;

use super::kept::{self, StashEntry};
use super::state::options_of;
use super::text::{
    self, MAX_CITATION_LENGTH, MAX_STASH_ENTRIES, ULTRATHINK_PREFIX, items_of, left, recallable,
    stale_request,
};
use super::{
    Composer, ModeKind, Recall, SettingMode, back, find_attachment, now_iso, publish_everywhere,
    same_selection, stale_selection, string, thread_of, toast, toast_error, unanswered, uuid,
};
use crate::composer_model as model;
use crate::controller;
use crate::controllers::settings::Settings;
use crate::controllers::threads;
use crate::controllers::toasts::{DEFAULT_TIMEOUT_MS, Toasts};
use crate::controllers::workspace;
use crate::json::Json;
use crate::store;
use crate::thread_view::summary::{Obj, as_object, text as field};
use crate::thread_view::timeline_model::TimelineModel;

/// Whether a scheduled task sent this user message: by its id, or as an older
/// MC marked it, by a "[Triggered by schedule task: …]" prefix on a
/// scheduled-task-message id.
fn sent_by_scheduled_task(item: &Obj) -> bool {
    !field(item, "scheduledTaskId").is_empty()
        || (field(item, "text").starts_with("[Triggered by schedule task: ")
            && field(item, "id").starts_with("scheduled-task-message:"))
}

static SLASH_MODE: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"(?i)^/(plan|default)\s*$").ok());
static SLASH_USAGE_LIMITS: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"(?i)^/usage-limits\s*$").ok());
static ULTRATHINK: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"(?i)^Ultrathink:\s*").ok());
static SLASH_COMMAND: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"^/[^\s/]+(?:\s|$)").ok());

/// The link `select_suggestion` puts in the text for the thread carried as
/// context `id`, and the space before it.
fn thread_link(id: &str) -> Regex {
    let pattern = format!(
        r" ?\[@[^\]]*\]\(hal-c2-context://v1/thread/thread_{}\)",
        regex::escape(id)
    );
    Regex::new(&pattern).unwrap_or_else(|_| Regex::new("$^").expect("a valid pattern"))
}

fn matches(regex: &LazyLock<Option<Regex>>, text: &str) -> bool {
    regex.as_ref().is_some_and(|r| r.is_match(text))
}

impl Composer {
    pub(super) fn handle_action(&mut self, engine: &Engine, action: &str, payload: &Json) -> bool {
        let target = self.target(engine);
        if let Some(done) = self.handle_place(engine, action, payload) {
            return done;
        }
        let id = string(payload, "id");
        match action {
            "composer.text.set" => {
                // A target the window has left: its last keystrokes are
                // dropped.
                if target.is_empty() || string(payload, "target") != target {
                    return true;
                }
                let cursor = text::number(&payload["cursor"]) as i64;
                self.set_text(
                    engine,
                    &target,
                    &string(payload, "text"),
                    cursor,
                    payload.get("edit").unwrap_or(&Json::Null),
                );
            }
            "composer.suggest.select" => {
                if !target.is_empty() {
                    self.select_suggestion(engine, &target, &id);
                }
            }
            "composer.suggest.dismiss" => {
                if target.is_empty() {
                    return true;
                }
                kept::edit_draft(engine, &target, |kept| kept.dismissed = true);
                self.publish(engine);
            }
            "composer.history.step" => {
                if !target.is_empty() {
                    let backward = string(payload, "direction") != "forward";
                    self.step_history(engine, &target, backward);
                }
            }
            "composer.terminalContext.add" => return self.add_terminal_context(engine, payload),
            "composer.reviewComment.add" => return self.add_review_comment(engine, payload),
            "composer.citation.add" => return self.add_citation(engine, payload),
            "composer.citation.comment" => {
                if target.is_empty() {
                    return true;
                }
                // withAssistantCitationComment: a blank comment is no
                // comment.
                let comment =
                    left(string(payload, "comment").trim(), MAX_CITATION_LENGTH).to_owned();
                let found = kept::edit_draft(engine, &target, |kept| {
                    let excerpt = kept
                        .excerpts
                        .iter_mut()
                        .find(|e| e.id == id && !e.citation.is_empty())?;
                    if comment.is_empty() {
                        excerpt.citation.remove("comment");
                    } else {
                        excerpt.citation.insert("comment".into(), json!(comment));
                    }
                    Some(())
                });
                if found.is_some() {
                    self.publish(engine);
                }
            }
            "composer.terminalContext.remove"
            | "composer.citation.remove"
            | "composer.reviewComment.remove" => {
                if target.is_empty() {
                    return true;
                }
                // One a question's answer holds comes off the answer.
                let off_answer = kept::write(engine, |d| {
                    let mut found = false;
                    for list in d.answer_excerpts.values_mut().flat_map(|q| q.values_mut()) {
                        let before = list.len();
                        list.retain(|e| e.id != id);
                        found |= list.len() != before;
                    }
                    found
                });
                if off_answer {
                    self.publish(engine);
                    return true;
                }
                let removed = kept::edit_draft(engine, &target, |kept| {
                    let before = kept.excerpts.len();
                    let thread = kept
                        .excerpts
                        .iter()
                        .any(|e| e.id == id && !e.thread.is_empty());
                    kept.excerpts.retain(|e| e.id != id);
                    (kept.excerpts.len() != before).then_some(thread)
                });
                // A carried thread's link is in the text where it was
                // chosen: taking its chip off takes the link out too, or
                // the send carries a link with no record behind it.
                if removed == Some(true) {
                    let text = kept::draft(engine, &target);
                    let stripped = thread_link(&id).replace_all(&text, "").into_owned();
                    if stripped != text {
                        let cursor = kept::draft_of(engine, &target)
                            .cursor
                            .min(model::utf16_len(&stripped) as i64);
                        self.set_text(engine, &target, &stripped, cursor, &Json::Null);
                    }
                }
                if removed.is_some() {
                    self.publish(engine);
                }
            }
            "composer.model.select" => {
                if !target.is_empty() {
                    self.select_model(
                        engine,
                        &target,
                        &string(payload, "instanceId"),
                        &string(payload, "model"),
                    );
                }
            }
            "composer.model.multiple.toggle" => {
                if !target.is_empty() {
                    self.toggle_multiple_model(
                        engine,
                        &target,
                        &string(payload, "instanceId"),
                        &string(payload, "model"),
                    );
                }
            }
            "composer.model.favorite.toggle" => {
                let settings = Settings::of(engine);
                let favorites = model::toggle_favorite(
                    &settings.device_value("favorites").unwrap_or(Json::Null),
                    &string(payload, "instanceId"),
                    &string(payload, "model"),
                );
                settings.write_device(engine, "favorites", favorites);
            }
            "composer.usageLimits.dismiss" => {
                if self.usage_limits.remove(&target).is_some() {
                    self.publish(engine);
                }
            }
            "composer.effort.step" => {
                if !target.is_empty() {
                    let direction = payload.get("direction").and_then(Json::as_i64).unwrap_or(0);
                    self.step_effort(engine, &target, direction);
                }
            }
            "composer.option.set" => {
                if !target.is_empty() {
                    self.set_option(
                        engine,
                        &target,
                        &id,
                        payload.get("value").unwrap_or(&Json::Null),
                    );
                }
            }
            "composer.runtimeMode.set" => {
                if target.is_empty() {
                    return true;
                }
                let mode = string(payload, "mode");
                let selection = self.selection(engine, &target);
                let known = model::runtime_modes(self.instance_of(&selection))
                    .iter()
                    .any(|entry| entry["value"] == mode.as_str());
                if !known || mode == self.runtime_mode_of(engine, &target) {
                    return true;
                }
                let picked = mode.clone();
                kept::edit_draft(engine, &target, |kept| kept.runtime_mode = picked);
                kept::save(engine);
                // Shown once it is on its way: an existing thread's pick
                // counts only then (`picked_runtime_mode`).
                self.set_thread_mode(engine, &target, ModeKind::Runtime, &mode);
                self.publish(engine);
            }
            "composer.interactionMode.set" => {
                if !target.is_empty() {
                    self.set_interaction_mode(engine, &target, &string(payload, "mode"));
                }
            }
            "composer.stash" => return self.stash(engine, &target),
            "composer.stash.restore" => {
                if !target.is_empty() {
                    self.restore_stash(engine, &target, &id);
                }
            }
            "composer.stash.delete" => {
                let removed = kept::write(engine, |d| {
                    let before = d.stash.len();
                    d.stash.retain(|entry| entry.id != id);
                    (d.stash.len() != before).then_some(d.stash.is_empty())
                });
                let Some(empty) = removed else {
                    return true;
                };
                if empty {
                    self.stash_open = false;
                }
                kept::save(engine);
                self.publish(engine);
            }
            "composer.stash.menu" => {
                let open = payload
                    .get("open")
                    .and_then(Json::as_bool)
                    .unwrap_or(!self.stash_open);
                self.set_stash_open(engine, open);
            }
            "composer.interrupt" => {
                // A notice's Stop names its run, and stops nothing once that
                // run is no longer the thread's.
                let only = payload.get("runId").and_then(Json::as_str).unwrap_or("");
                return self.interrupt(engine, only);
            }
            "composer.resume" => return self.resume(engine),
            "composer.allowSandboxHost" => {
                let item = payload.get("itemId").and_then(Json::as_str).unwrap_or("");
                return self.allow_sandbox_host(engine, item);
            }
            "composer.submit" => return self.submit(engine, payload),
            "composer.attach" => {
                if target.is_empty() {
                    return true;
                }
                let folders = list(payload, "folders");
                if !folders.is_empty() {
                    self.attach_folders(engine, &target, &folders);
                }
                let files = list(payload, "files");
                if files.is_empty() {
                    return true;
                }
                // While the agent waits on an answer, files are the answer's.
                let turn = self.turn_state(engine);
                if let Some(first) = turn["questions"].as_array().and_then(|q| q.first()) {
                    let request_id = first["requestId"].as_str().unwrap_or_default().to_owned();
                    return self.attach_to_answer(engine, &request_id, "", &files);
                }
                return self.attach(engine, &files);
            }
            "composer.question.attach" => {
                return self.attach_to_answer(
                    engine,
                    &string(payload, "requestId"),
                    &string(payload, "questionId"),
                    &list(payload, "files"),
                );
            }
            "composer.attachment.remove" | "composer.question.attachment.remove" => {
                // One the queued message being edited carries comes off it.
                let off_sent = action == "composer.attachment.remove"
                    && kept::write(engine, |d| {
                        let Some(edit) = d.queued_edits.get_mut(&target) else {
                            return false;
                        };
                        let before = edit.sent.len();
                        edit.sent.retain(|a| a["id"].as_str() != Some(id.as_str()));
                        edit.sent_changed |= edit.sent.len() != before;
                        edit.sent.len() != before
                    });
                if off_sent {
                    self.publish(engine);
                    return true;
                }
                let Some(found) = find_attachment(engine, &id) else {
                    return true;
                };
                // An upload no message took is the MC's to drop.
                if !found.remote_id.is_empty() {
                    self.mc.call(
                        &found.environment_id,
                        "attachments.delete",
                        json!({"attachmentId": found.remote_id}),
                        Box::new(|_, _| {}),
                    );
                }
                kept::write(engine, |d| {
                    for kept in d.drafts.values_mut() {
                        kept.attachments.retain(|a| a.id != id);
                    }
                    for questions in d.answer_files.values_mut() {
                        for files in questions.values_mut() {
                            files.retain(|a| a.id != id);
                        }
                    }
                });
                kept::save(engine);
                self.publish(engine);
            }
            "composer.attachment.retry" => {
                if let Some(found) = find_attachment(engine, &id)
                    && found.file
                    && found.upload == "failed"
                {
                    let environment_id = if found.environment_id.is_empty() {
                        self.environment_of(engine, &self.thread.clone())
                    } else {
                        found.environment_id
                    };
                    self.upload_file(engine, &id, &environment_id);
                }
            }
            "composer.approval.respond" => {
                let mut fields = Obj::new();
                fields.insert("decision".into(), json!(string(payload, "decision")));
                return self.respond(
                    engine,
                    &string(payload, "requestId"),
                    fields,
                    "Failed to submit approval decision.",
                );
            }
            // The reply typed on an approval's card, kept until the MC
            // takes the decline it goes with; not while that is on its way.
            "composer.approval.reply.set" => {
                let request_id = string(payload, "requestId");
                if request_id.is_empty() || self.responding.contains(&request_id) {
                    return true;
                }
                let typed = string(payload, "text");
                kept::write(engine, |d| {
                    if typed.is_empty() {
                        d.approval_replies.remove(&request_id);
                    } else {
                        d.approval_replies.insert(request_id, typed);
                    }
                });
                self.publish(engine);
            }
            // Declines the approval, telling the agent the reply. Only some
            // providers can take one (the MC says which by refusing it), so
            // the reply stays on the card until the MC took it.
            "composer.approval.reply" => {
                let request_id = string(payload, "requestId");
                let reply = kept::read(engine, |d| {
                    d.approval_replies
                        .get(&request_id)
                        .map(|reply| reply.trim().to_owned())
                        .unwrap_or_default()
                });
                if reply.is_empty() {
                    toast_error(
                        engine,
                        "Decline failed",
                        "Type what to tell the agent first.",
                    );
                    return true;
                }
                let mut fields = Obj::new();
                fields.insert("decision".into(), json!("decline"));
                fields.insert("feedback".into(), json!(reply));
                return self.respond(engine, &request_id, fields, "Decline failed");
            }
            "composer.question.answer" => {
                let request_id = string(payload, "requestId");
                let mut fields = Obj::new();
                let mut answers = as_object(&payload["answers"]).clone();
                let comments = kept::read(engine, |d| {
                    d.answer_excerpts
                        .get(&request_id)
                        .cloned()
                        .unwrap_or_default()
                });
                if let Some(context) = text::with_comments(&mut answers, &comments) {
                    fields.insert("context".into(), context);
                }
                fields.insert("answers".into(), Json::Object(answers));
                let attached = kept::read(engine, |d| {
                    d.answer_files.get(&request_id).cloned().unwrap_or_default()
                });
                let mut files = Obj::new();
                for (question, list) in &attached {
                    if list.is_empty() {
                        continue;
                    }
                    if self.files_block(engine, list, "answering") {
                        return true;
                    }
                    files.insert(
                        question.clone(),
                        Json::Array(super::attachments::file_records(list)),
                    );
                }
                if !files.is_empty() {
                    fields.insert("attachmentsByQuestionId".into(), Json::Object(files));
                }
                return self.respond(engine, &request_id, fields, "Failed to submit answers.");
            }
            // What the user types as a question's answer, held with its
            // files and comments until the answer goes.
            "composer.question.type" => {
                let request_id = string(payload, "requestId");
                let question_id = string(payload, "questionId");
                if request_id.is_empty() || question_id.is_empty() || self.thread.is_empty() {
                    return true;
                }
                let typed = string(payload, "text");
                let thread = self.thread.clone();
                kept::write(engine, |d| {
                    let answer = d.answering(&request_id, &thread);
                    if typed.is_empty() {
                        answer.typed.remove(&question_id);
                    } else {
                        answer.typed.insert(question_id, typed);
                    }
                });
            }
            "composer.question.dismiss" => {
                return self.respond(
                    engine,
                    &string(payload, "requestId"),
                    Obj::new(),
                    "Failed to dismiss the question.",
                );
            }
            "composer.plan.implement" => {
                if thread_of(engine, &target).is_none() {
                    return true;
                }
                return self.send_turn(engine, &target, "", "auto", true, false);
            }
            "composer.queue.remove" => {
                return self.queue_command(engine, "queued-run.cancel", &string(payload, "runId"));
            }
            "composer.queue.edit" => {
                return self.edit_queued(engine, &target, &string(payload, "runId"));
            }
            "composer.queue.edit.cancel" => {
                if kept::read(engine, |d| d.queued_edits.contains_key(&target)) {
                    self.end_queued_edit(engine, &target, false);
                }
            }
            "composer.queue.resume" => return self.resume_queue(engine),
            "composer.queue.steer" => {
                // Without a run, the first queued one (the steer key).
                let mut run_id = string(payload, "runId");
                if run_id.is_empty() {
                    let turn = self.turn_state(engine);
                    run_id = turn["queue"][0]["runId"]
                        .as_str()
                        .unwrap_or_default()
                        .to_owned();
                }
                return self.queue_command(engine, "queued-message.promote-to-steer", &run_id);
            }
            _ => return false,
        }
        true
    }

    /// Up and Down on an empty composer bring back the thread's sent
    /// prompts, newest first.
    fn step_history(&mut self, engine: &Engine, target: &str, backward: bool) {
        if self.timeline.is_none() || target != self.thread {
            return;
        }
        let kept = kept::draft_of(engine, target);
        let current = kept::draft(engine, target);
        // Oldest first; a prompt sent twice in a row is one entry, its newest.
        let entries: Vec<(String, String)> = self.read_timeline(engine, |t| {
            let mut entries: Vec<(String, String)> = Vec::new();
            for item in items_of(t.entities("turn-item"), "user_message") {
                // Only what the user typed: not a scheduled task's, another
                // agent's or the app's message.
                let by = field(item, "createdBy");
                if (!by.is_empty() && by != "user")
                    || sent_by_scheduled_task(item)
                    || !field(item, "senderThreadId").is_empty()
                {
                    continue;
                }
                let prompt = recallable(field(item, "text"));
                if prompt.is_empty() {
                    continue;
                }
                if entries.last().is_some_and(|(_, last)| *last == prompt) {
                    entries.pop();
                }
                entries.push((field(item, "id").to_owned(), prompt));
            }
            entries
        });
        let mut active: Option<usize> = None;
        if let Some(recall) = &self.recall
            && recall.target == target
            && recall.recalled == current
        {
            active = entries.iter().rposition(|(id, _)| *id == recall.entry_id);
            if active.is_none() {
                active = entries.iter().rposition(|(_, prompt)| *prompt == current);
            }
        }
        let next = if backward {
            // Only an empty composer starts a recall: attachments count as
            // content.
            if active.is_none() && (!current.is_empty() || kept.carries()) {
                return;
            }
            match active {
                None if entries.is_empty() => return,
                None => entries.len() - 1,
                Some(0) => return,
                Some(i) => i - 1,
            }
        } else {
            match active {
                None => return,
                Some(i) => i + 1,
            }
        };
        let Some((entry_id, prompt)) = entries.get(next).cloned() else {
            self.recall = None;
            self.set_text_end(engine, target, "");
            return;
        };
        self.recall = Some(Recall {
            target: target.to_owned(),
            entry_id,
            recalled: prompt.clone(),
        });
        self.set_text_end(engine, target, &prompt);
    }

    /// The draft goes to the stash and the composer empties; an empty draft
    /// brings back the only entry, or opens the list. Nothing while an
    /// approval waits; a question waiting opens the list instead.
    fn stash(&mut self, engine: &Engine, target: &str) -> bool {
        if target.is_empty() {
            return true;
        }
        let turn = self.turn_state(engine);
        if turn["approvals"].as_array().is_some_and(|a| !a.is_empty()) {
            return true;
        }
        if turn["questions"].as_array().is_some_and(|q| !q.is_empty()) {
            self.set_stash_open(engine, !self.stash_open);
            return true;
        }
        let kept = kept::draft_of(engine, target);
        if kept.attachments.iter().any(|a| a.upload == "uploading") {
            toast(
                engine,
                "warning",
                "Wait for file uploads before stashing this prompt",
                "",
            );
            return true;
        }
        let text = kept::draft(engine, target).trim().to_owned();
        if text.is_empty() && !kept.carries() {
            let only = kept::read(engine, |d| {
                (d.stash.len() == 1).then(|| d.stash[0].id.clone())
            });
            match only {
                Some(id) => self.restore_stash(engine, target, &id),
                None => self.set_stash_open(engine, !self.stash_open),
            }
            return true;
        }
        let entry = StashEntry {
            id: uuid(),
            created_at: now_iso(engine),
            text,
            attachments: kept.attachments,
            excerpts: kept.excerpts,
        };
        let oldest = kept::write(engine, |d| {
            d.stash.insert(0, entry);
            (d.stash.len() > MAX_STASH_ENTRIES)
                .then(|| d.stash.pop())
                .flatten()
        });
        // A stash that cannot be written keeps nothing: the prompt stays in
        // the composer.
        if !kept::saved(engine) {
            kept::write(engine, |d| {
                d.stash.remove(0);
                d.stash.extend(oldest);
            });
            toast_error(
                engine,
                "Could not stash this prompt",
                "The stash could not be saved on this machine.",
            );
            self.publish(engine);
            return true;
        }
        if oldest.is_some() {
            toast(
                engine,
                "warning",
                "Oldest stashed prompt discarded",
                &format!(
                    "The stash holds {MAX_STASH_ENTRIES} prompts; the oldest was removed to make room."
                ),
            );
        }
        kept::edit_draft(engine, target, |kept| {
            kept.attachments.clear();
            kept.excerpts.clear();
        });
        // Clearing publishes.
        self.set_text_end(engine, target, "");
        kept::save(engine);
        true
    }

    /// The entry joins what the draft already holds, after a blank line,
    /// and leaves the stash.
    fn restore_stash(&mut self, engine: &Engine, target: &str, id: &str) {
        let entry = kept::write(engine, |d| {
            let index = d.stash.iter().position(|e| e.id == id)?;
            Some(d.stash.remove(index))
        });
        let Some(entry) = entry else {
            return;
        };
        self.stash_open = false;
        kept::edit_draft(engine, target, |kept| {
            kept.attachments.extend(entry.attachments);
            kept.excerpts.extend(entry.excerpts);
        });
        let current = kept::draft(engine, target);
        let text = if current.trim().is_empty() {
            entry.text
        } else {
            format!("{}\n\n{}", current.trim(), entry.text)
        };
        self.set_text_end(engine, target, &text);
        kept::save(engine);
    }

    fn set_stash_open(&mut self, engine: &Engine, open: bool) {
        if open == self.stash_open {
            return;
        }
        self.stash_open = open;
        self.publish(engine);
    }

    /// Answers an approval or a question (`fields` empty dismisses it).
    fn respond(&mut self, engine: &Engine, request_id: &str, fields: Obj, failure: &str) -> bool {
        let Some(thread) = thread_of(engine, &self.thread) else {
            return true;
        };
        if request_id.is_empty() || self.responding.contains(request_id) {
            return true;
        }
        let mut command = Obj::new();
        command.insert(
            "type".into(),
            json!(if fields.is_empty() {
                "thread.user-input.dismiss"
            } else {
                "runtime-request.respond"
            }),
        );
        command.insert("threadId".into(), json!(thread.id));
        command.insert("requestId".into(), json!(request_id));
        command.extend(fields);
        self.responding.insert(request_id.to_owned());
        // Not the user's to get back while it is on its way, in any window,
        // nor is what they type into it meanwhile.
        let target = self.thread.clone();
        kept::write(engine, |d| d.answering(request_id, &target).sending = true);
        self.publish(engine);
        let request_id = request_id.to_owned();
        let failure = failure.to_owned();
        let environment_id = thread.environment_id;
        let answer = move |c: &mut Composer, _: &Engine| {
            c.mc.dispatch_command(
                &environment_id,
                Json::Object(command),
                back(&c.me, move |c, engine, result| {
                    c.responding.remove(&request_id);
                    kept::write(engine, |d| {
                        if let Some(answer) = d.answers.get_mut(&request_id) {
                            answer.sending = false;
                        }
                    });
                    match result {
                        Ok(_) => {
                            kept::write(engine, |d| {
                                d.take_answer(&request_id);
                                d.approval_replies.remove(&request_id);
                            });
                        }
                        Err(error) if stale_request(&error.message) => {
                            kept::write(engine, |d| {
                                d.approval_replies.remove(&request_id);
                            });
                            c.closed.insert(request_id);
                        }
                        Err(error) => toast_error(engine, &failure, &error.message),
                    }
                    c.publish(engine);
                }),
            );
        };
        // A model picked just before answering is saved first, so the turn
        // the answer resumes runs on it.
        let target = self.thread.clone();
        if self.pick_settling(&target) {
            self.after_pick
                .entry(target)
                .or_default()
                .push(Box::new(answer));
        } else {
            answer(self, engine);
        }
        true
    }

    /// Lets the MC start a queue it holds (after a restart or a usage
    /// limit). One request at a time per thread across every window, and
    /// only for a queue still held: a click on a stale card, after another
    /// device resumed it, asks nothing. The thread's stream has to be caught
    /// up too: the held flag a reconnected window still shows may be one the
    /// MC has since cleared. The answer is handled apart from this window,
    /// which may close before it comes: a refusal is told in the window that
    /// asked, else in the one in front.
    fn resume_queue(&mut self, engine: &Engine) -> bool {
        let Some(thread) = thread_of(engine, &self.thread) else {
            return true;
        };
        let key = self.thread.clone();
        if kept::read(engine, |d| d.resuming.contains(&key)) || !self.queue_held(engine) {
            return true;
        }
        let live = self.read_timeline(engine, |t| t.thread_key() == key && t.status() == "live");
        let connected = self.mc.is_ready()
            && store::with(engine, |s| s.synchronized() && s.thread_online(&key));
        if !connected || !live {
            // One warning however often the button is pressed while
            // reconnecting: a toast still showing is renewed rather than
            // stacked.
            let title = "Not connected: queue not resumed";
            let description = "Reconnecting to the environment. Try again once it is connected.";
            let shown = self.not_connected_toast.clone();
            let id = controller::with::<Toasts, _>(engine, |t, e| {
                if !shown.is_empty()
                    && t.replace(e, &shown, "warning", title, description, Vec::new(), 5000)
                {
                    return shown;
                }
                t.show(e, "warning", title, description, None, DEFAULT_TIMEOUT_MS)
            });
            if let Some(id) = id {
                self.not_connected_toast = id;
            }
            return true;
        }
        // The shared MC, not this window's: the answer has to clear
        // `resuming` even when this window has closed. It comes as the
        // window that asked while that is open, else as the one in front.
        let Some(mc) = controller::mc(engine) else {
            return true;
        };
        kept::write(engine, |d| d.resuming.insert(key.clone()));
        mc.dispatch_command(
            &thread.environment_id,
            json!({"type": "queue.resume", "threadId": thread.id}),
            Box::new(move |engine, result| {
                // Cleared by the answer alone, not by the held flag clearing
                // on the stream: the answer may come first, and until the
                // event follows, the button is enabled for a queue still
                // shown as held. A click then asks again, which is harmless:
                // `queue.resume` only clears the flag and starts the next run
                // if none is active. Holding `resuming` until the flag clears
                // would instead leave "Resuming…" stuck whenever the queue is
                // held again at once (the next run hitting the same usage
                // limit).
                kept::write(engine, |d| d.resuming.remove(&key));
                if let Err(error) = result {
                    toast_error(engine, "Failed to resume the queue.", &error.message);
                }
                publish_everywhere(engine);
            }),
        );
        // This window greys the button now, so a second click cannot ask
        // again; the others follow once the composer returns.
        self.publish(engine);
        publish_everywhere(engine);
        true
    }

    /// A standalone "/plan" or "/default" only switches the mode.
    pub(super) fn slash_mode(&mut self, engine: &Engine, target: &str, text: &str) -> bool {
        let trimmed = text.trim();
        if !matches(&SLASH_MODE, trimmed)
            || kept::draft_of(engine, target).carries()
            || !self.plan_on_for(engine, target)
        {
            return false;
        }
        let mode = trimmed[1..].trim().to_lowercase();
        self.set_interaction_mode(engine, target, &mode);
        self.set_text_end(engine, target, "");
        true
    }

    /// "/usage-limits" shows the provider's limits above the composer.
    pub(super) fn slash_usage_limits(&mut self, engine: &Engine, target: &str, text: &str) -> bool {
        if !matches(&SLASH_USAGE_LIMITS, text.trim()) {
            return false;
        }
        let selection = self.selection(engine, target);
        // Offered by the environment only where there are limits to show.
        let Some(instance) = self.instance_of(&selection).filter(|i| {
            i.slash_commands
                .iter()
                .any(|command| command["name"] == "usage-limits")
        }) else {
            return false;
        };
        let config = workspace::environment_config(engine);
        let list = |key: &str| {
            config
                .get(key)
                .and_then(Json::as_array)
                .cloned()
                .unwrap_or_default()
        };
        let limits = model::usage_limits_report(
            &instance.instance_id,
            &list("providers"),
            &list("usageLimitSources"),
        );
        self.usage_limits.insert(target.to_owned(), limits);
        self.set_text_end(engine, target, "");
        self.publish(engine);
        true
    }

    /// An existing thread takes a new mode at once, as the TUI's does: a
    /// turn waiting on approvals blocks the composer, so the next send may
    /// never come, and the provider can apply it to the running turn. The
    /// draft shows it meanwhile, and goes once the MC holds it; a refused
    /// change goes too, so the picker shows the mode the thread really has.
    /// A pick back to the thread's mode still goes while another is on its
    /// way, which would otherwise land after it.
    fn set_thread_mode(&mut self, engine: &Engine, target: &str, kind: ModeKind, mode: &str) {
        let Some(thread) = thread_of(engine, target) else {
            return;
        };
        let held = match kind {
            ModeKind::Runtime => &thread.runtime_mode,
            ModeKind::Interaction => &thread.interaction_mode,
        };
        if held == mode && !self.settings(kind).contains_key(target) {
            return;
        }
        self.settings_mut(kind).insert(
            target.to_owned(),
            SettingMode {
                mode: mode.to_owned(),
                ..SettingMode::default()
            },
        );
        let (target, mode) = (target.to_owned(), mode.to_owned());
        let command = match kind {
            ModeKind::Runtime => json!({
                "type": "thread.runtime-mode.set",
                "threadId": thread.id,
                "runtimeMode": mode,
            }),
            ModeKind::Interaction => json!({
                "type": "thread.interaction-mode.set",
                "threadId": thread.id,
                "interactionMode": mode,
            }),
        };
        let own = self.own_sent(engine, &target);
        self.mc.dispatch_command(
            &thread.environment_id,
            command,
            back(&self.me, move |c, engine, result| {
                c.own_answered(engine, &target, &own, result.as_ref().ok());
                if c.settings(kind).get(&target).map(|s| s.mode.as_str()) != Some(mode.as_str()) {
                    return;
                }
                match result {
                    Ok(answer) => {
                        let shell = &answer["shell"];
                        if let Some(setting) = c.settings_mut(kind).get_mut(&target) {
                            setting.accepted = true;
                            setting.mc = shell["mc"].as_str().unwrap_or_default().to_owned();
                            setting.epoch = shell["epoch"].as_str().unwrap_or_default().to_owned();
                            setting.rev = shell["rev"].as_f64().unwrap_or(0.0) as i64;
                        }
                        c.settle_modes(engine);
                    }
                    Err(error) => {
                        c.settings_mut(kind).remove(&target);
                        let message = match kind {
                            ModeKind::Runtime => "Failed to change the thread's access.",
                            ModeKind::Interaction => "Failed to change the thread's mode.",
                        };
                        toast_error(engine, message, &error.message);
                        if kept::read(engine, |d| {
                            d.drafts
                                .get(&target)
                                .is_some_and(|kept| *kind.of(kept) == mode)
                        }) {
                            kept::edit_draft(engine, &target, |kept| kind.of_mut(kept).clear());
                            kept::save(engine);
                            c.publish(engine);
                        }
                    }
                }
            }),
        );
    }

    /// Drops the drafts of mode changes the threads' rows now hold,
    /// whatever mode they show: the row and the MC's answer travel apart,
    /// and another device's change can land with ours or after it.
    pub(super) fn settle_modes(&mut self, engine: &Engine) {
        let mut changed = false;
        for kind in [ModeKind::Runtime, ModeKind::Interaction] {
            let mut settled = Vec::new();
            for (target, setting) in self.settings(kind) {
                // From an MC that names no version, the row is as good as it gets.
                let landed = setting.accepted
                    && (setting.epoch.is_empty()
                        || store::with(engine, |s| {
                            s.reached(&setting.mc, &setting.epoch, setting.rev)
                        }));
                if thread_of(engine, target).is_none() || landed {
                    settled.push(target.clone());
                }
            }
            for target in settled {
                let Some(setting) = self.settings_mut(kind).remove(&target) else {
                    continue;
                };
                if kept::read(engine, |d| {
                    d.drafts
                        .get(&target)
                        .is_some_and(|kept| *kind.of(kept) == setting.mode)
                }) {
                    kept::edit_draft(engine, &target, |kept| kind.of_mut(kept).clear());
                    changed = true;
                }
            }
        }
        // A started thread's draft shows a mode of its own only while a
        // change to it is on its way, or one an earlier build saved to go
        // with the next message waits to be made: once the thread can be
        // reached and has no sends in flight, it is made, or dropped where
        // the thread already has it.
        let marked: Vec<(String, String, String)> = kept::read(engine, |d| {
            d.drafts
                .iter()
                .filter(|(_, k)| !k.runtime_mode.is_empty() || !k.interaction_mode.is_empty())
                .map(|(key, k)| {
                    (
                        key.clone(),
                        k.runtime_mode.clone(),
                        k.interaction_mode.clone(),
                    )
                })
                .collect()
        });
        let mut pending = Vec::new();
        for (target, runtime, interaction) in marked {
            let Some(thread) = thread_of(engine, &target) else {
                continue;
            };
            if self.mode_waits(engine, &target) {
                continue;
            }
            // Read once the provider is known, which says what the modes
            // can be.
            let selection = self.selection(engine, &target);
            let Some(instance) = self.instance_of(&selection) else {
                continue;
            };
            let plan_on = self.plan_mode_on(engine, Some(instance));
            // A started thread's permissions pick counts only while it is
            // on its way (`picked_runtime_mode`): one kept past a quit gives
            // way to what the thread was given since.
            if !runtime.is_empty() && !self.setting_mode.contains_key(&target) {
                kept::edit_draft(engine, &target, |kept| kept.runtime_mode.clear());
                changed = true;
            }
            // A plan pick waits while plan mode is off, which shows and
            // sends the default.
            if interaction.is_empty() || self.setting_interaction.contains_key(&target) || !plan_on
            {
                continue;
            }
            let has = &thread.interaction_mode;
            // A thread the MC has no mode for keeps the MC's default.
            if interaction == *has || (has.is_empty() && interaction == "default") {
                kept::edit_draft(engine, &target, |kept| kept.interaction_mode.clear());
                changed = true;
            } else {
                pending.push((target, interaction));
            }
        }
        if changed {
            kept::save(engine);
            self.publish(engine);
        }
        for (target, mode) in pending {
            self.set_thread_mode(engine, &target, ModeKind::Interaction, &mode);
        }
    }

    /// A mode change to the thread waits while it cannot reach the MC or
    /// sends to it are in flight.
    fn mode_waits(&self, engine: &Engine, target: &str) -> bool {
        !self.mc.is_ready()
            || !store::with(engine, |s| s.thread_online(target))
            || kept::read(engine, |d| d.queues.contains_key(target))
    }

    fn settings(&self, kind: ModeKind) -> &HashMap<String, SettingMode> {
        match kind {
            ModeKind::Runtime => &self.setting_mode,
            ModeKind::Interaction => &self.setting_interaction,
        }
    }

    fn settings_mut(&mut self, kind: ModeKind) -> &mut HashMap<String, SettingMode> {
        match kind {
            ModeKind::Runtime => &mut self.setting_mode,
            ModeKind::Interaction => &mut self.setting_interaction,
        }
    }

    fn set_interaction_mode(&mut self, engine: &Engine, target: &str, mode: &str) {
        if mode != "plan" && mode != "default" {
            return;
        }
        if mode == "plan" && !self.plan_on_for(engine, target) {
            return;
        }
        if mode == self.interaction_mode_of(engine, target) {
            return;
        }
        // The mode is picked here now, so the next carry leaves it be; a
        // carried model is not picked by this (`model_carried` stays).
        kept::edit_draft(engine, target, |kept| {
            kept.interaction_mode = mode.to_owned();
            kept.carried = false;
        });
        kept::save(engine);
        self.publish(engine);
        self.set_thread_mode(engine, target, ModeKind::Interaction, mode);
    }

    /// A new thread starts from the model last sent with.
    pub(super) fn remember_model(&self, engine: &Engine, selection: &Obj) {
        let instance_id = field(selection, "instanceId");
        if instance_id.is_empty() {
            return;
        }
        kept::write(engine, |d| {
            if let Some(options) = selection.get("options") {
                d.model_options.insert(
                    format!("{instance_id}\n{}", field(selection, "model")),
                    options.clone(),
                );
            }
            if d.last_instance == instance_id && d.last_models.get(instance_id) == Some(selection) {
                return;
            }
            d.last_instance = instance_id.to_owned();
            d.last_models
                .insert(instance_id.to_owned(), selection.clone());
        });
    }

    /// A model its session cannot switch to says why instead; another
    /// provider takes the thread over on the next send.
    fn select_model(
        &mut self,
        engine: &Engine,
        target: &str,
        instance_id: &str,
        chosen_model: &str,
    ) -> bool {
        if instance_id.is_empty() || chosen_model.is_empty() {
            return false;
        }
        // Only what the picker offers: a ready provider's own models.
        let Some(next) = model::find(&self.catalogue, instance_id) else {
            return false;
        };
        if !next.ready() || model::find_model(next, chosen_model).is_empty() {
            return false;
        }
        if let Some(thread) = thread_of(engine, target)
            && thread.runtime.is_some()
        {
            let current = &thread.model_selection;
            if let Some(block) = model::block_reason(
                &self.catalogue,
                field(current, "instanceId"),
                field(current, "model"),
                instance_id,
                chosen_model,
            ) {
                toast(engine, "warning", &block.title, &block.description);
                return false;
            }
        }
        let mut chosen = Obj::new();
        chosen.insert("instanceId".into(), json!(instance_id));
        chosen.insert("model".into(), json!(chosen_model));
        // Options belong to the model they were picked with: this model's
        // own come back. Nothing given to it on this device: the options the
        // thread (or the project's default, for a draft) already holds for
        // this model, or the ones the composer shows for it now, stay with it.
        if let Some(options) = kept::model_options(engine, instance_id, chosen_model) {
            chosen.insert("options".into(), options);
        } else {
            for held in [
                self.selection(engine, target),
                self.base_selection(engine, target),
            ] {
                if field(&held, "instanceId") == instance_id
                    && field(&held, "model") == chosen_model
                    && let Some(options) = held.get("options")
                {
                    chosen.insert("options".into(), options.clone());
                    break;
                }
            }
        }
        self.note_pick(engine, target);
        kept::edit_draft(engine, target, |kept| {
            kept.model_selection = Some(chosen);
            kept.multiple_models = None;
            kept.carried = false;
            kept.model_carried = false;
        });
        self.forget_taken_picks(engine);
        kept::save(engine);
        self.publish(engine);
        self.pick_on_thread(engine, target);
        true
    }

    /// A pick on a started thread whose MC counts selection revisions is
    /// the thread's at once, so a turn that starts any other way (an
    /// answered question, another agent's message) runs on it too
    /// (upstream #31739). An MC that counts none takes the pick at send
    /// (`send_turn`), and a new thread's draft with its first turn.
    fn pick_on_thread(&mut self, engine: &Engine, target: &str) {
        if !thread_of(engine, target).is_some_and(|t| t.selection_revision.is_some()) {
            return;
        }
        self.unsaved_picks.insert(target.to_owned());
        *self.pick_generation.entry(target.to_owned()).or_default() += 1;
        self.save_pick(engine, target);
    }

    /// Whether the thread's latest pick is still on its way to being saved:
    /// one waiting to go, or this client's own change (the save among them)
    /// still unanswered.
    fn pick_settling(&self, target: &str) -> bool {
        self.own_pending(target) || self.unsaved_picks.contains(target)
    }

    /// Saves the thread's latest pick if it waits, then lets the answers
    /// that waited for it go once nothing is left to save: never on an
    /// earlier pick's answer while a newer one has yet to go.
    pub(super) fn settle_pick(&mut self, engine: &Engine, target: &str) {
        self.save_pick(engine, target);
        if self.pick_settling(target) {
            return;
        }
        for answer in self.after_pick.remove(target).unwrap_or_default() {
            answer(self, engine);
        }
    }

    /// Saves the thread's latest pick (`thread.model-selection.set`) once
    /// none of this client's own changes to it, nor a send, is on its way:
    /// picks made in quick succession (an effort key held down) are one
    /// save, made past the answers before it (`standing_base`), so they are
    /// never refused for each other. The save is an own change like a mode
    /// change, which a send and an answer wait for (`dispatch_all`,
    /// `respond`). A refusal for a change made elsewhere drops the pick;
    /// any other failure keeps it, for the next send to carry.
    fn save_pick(&mut self, engine: &Engine, target: &str) {
        if !self.unsaved_picks.contains(target)
            || self.own_pending(target)
            || kept::read(engine, |d| d.queues.contains_key(target))
        {
            return;
        }
        self.unsaved_picks.remove(target);
        let Some(thread) = thread_of(engine, target) else {
            return;
        };
        let draft = kept::draft_of(engine, target);
        let (Some(pick), Some(base)) = (
            draft.model_selection,
            draft.pick_base.or(thread.selection_revision),
        ) else {
            return;
        };
        let command = json!({
            "type": "thread.model-selection.set",
            "threadId": thread.id,
            "modelSelection": pick.clone(),
            "selectionBase": self.standing_base(target, base),
            "createdAt": now_iso(engine),
        });
        let target = target.to_owned();
        let generation = self.pick_generation.get(&target).copied();
        let own = self.own_sent(engine, &target);
        self.mc.dispatch_command(
            &thread.environment_id,
            command,
            back(&self.me, move |c, engine, result| {
                if let Err(error) = &result {
                    let current =
                        kept::draft_of(engine, &target).model_selection.as_ref() == Some(&pick);
                    if error.detail["code"] == "selection-stale" {
                        let runs_it = same_selection(&stale_selection(&error.detail), &pick);
                        if current && runs_it {
                            // A thread already on the pick (a send carried
                            // it, or another client chose it too) holds it
                            // as a saved pick: it stays, from the revision
                            // the refusal names on, and nothing was refused.
                            // The same pick made again meanwhile stands
                            // there too.
                            if let Some(at) = error.detail["selectionRevision"].as_i64() {
                                kept::edit_draft(engine, &target, |draft| draft.stand_at(at));
                                kept::save(engine);
                            }
                        } else if current && c.pick_generation.get(&target).copied() == generation {
                            // Only this save's pick goes: a newer one, made
                            // against its own base, speaks for itself,
                            // whether its save is still to come or a send
                            // carried it.
                            kept::edit_draft(engine, &target, kept::Draft::drop_picks);
                            kept::save(engine);
                            c.toast_stale(
                                engine,
                                &error.detail,
                                "Model not changed",
                                "Pick again.",
                            );
                        }
                    } else if !unanswered(error) {
                        toast_error(
                            engine,
                            "Failed to change the thread's model.",
                            &error.message,
                        );
                    }
                }
                c.own_answered(engine, &target, &own, result.as_ref().ok());
            }),
        );
    }

    /// A started thread, or a model with one sibling, is one model's; a new
    /// thread's draft may name several.
    fn toggle_multiple_model(
        &mut self,
        engine: &Engine,
        target: &str,
        instance_id: &str,
        chosen_model: &str,
    ) -> bool {
        if self.draft_id.is_empty() || target != self.draft_id {
            return false;
        }
        let Some(instance) = model::find(&self.catalogue, instance_id) else {
            return false;
        };
        if !instance.ready() || model::find_model(instance, chosen_model).is_empty() {
            return false;
        }
        // Each model needs a worktree of its own: a folder that is not a Git
        // repository runs one model, the one just chosen.
        let not_repo = workspace::git(engine).is_some_and(|git| {
            !git.local
                .get("isRepo")
                .and_then(Json::as_bool)
                .unwrap_or(true)
        });
        if not_repo {
            toast(
                engine,
                "warning",
                "Only one model can be chosen",
                "Multiple models need a new thread in a Git project. Each gets its own worktree.",
            );
            kept::edit_draft(engine, target, |kept| kept.multiple_models = None);
            crate::controllers::workspace::refresh(engine);
            return self.select_model(engine, target, instance_id, chosen_model);
        }
        let selection = self.selection(engine, target);
        let (models, was_multiple) = kept::read(engine, |d| {
            let multiple = d.drafts.get(target).and_then(|k| k.multiple_models.clone());
            let was = multiple.is_some();
            (multiple.unwrap_or_else(|| vec![selection]), was)
        });
        let same = |chosen: &Obj| {
            field(chosen, "instanceId") == instance_id && field(chosen, "model") == chosen_model
        };
        let mut models = models;
        let before = models.len();
        models.retain(|chosen| !same(chosen));
        if models.len() == before {
            let mut added = Obj::new();
            added.insert("instanceId".into(), json!(instance_id));
            added.insert("model".into(), json!(chosen_model));
            models.push(added);
        }
        if models.len() <= 1 {
            // One model left is the draft's model again.
            kept::edit_draft(engine, target, |kept| {
                if let Some(first) = models.into_iter().next() {
                    kept.model_selection = Some(first);
                }
                kept.multiple_models = None;
                kept.carried = false;
                kept.model_carried = false;
            });
        } else {
            // Each model's thread starts in a worktree of its own.
            if !was_multiple {
                self.bridge
                    .dispatch(engine, "workspace.envMode.set", json!({"mode": "worktree"}));
            }
            kept::edit_draft(engine, target, |kept| {
                kept.multiple_models = Some(models);
                kept.model_carried = false;
            });
        }
        crate::controllers::workspace::refresh(engine);
        kept::save(engine);
        self.publish(engine);
        true
    }

    /// The effort one level up or down, as the picker would set it, without
    /// opening it (composer.increaseEffort / decreaseEffort). It stands down
    /// while something else owns the composer: an approval or question
    /// waiting, a queued message being edited, or the prompt's own ultrathink.
    fn step_effort(&mut self, engine: &Engine, target: &str, direction: i64) -> bool {
        let chosen = self.selection(engine, target);
        let Some(instance) = self.instance_of(&chosen) else {
            return false;
        };
        if !instance.ready() {
            return false;
        }
        if kept::read(engine, |d| d.queued_edits.contains_key(target)) {
            return false;
        }
        if target == self.thread {
            let turn = self.turn_state(engine);
            let waiting = |key: &str| turn[key].as_array().is_some_and(|list| !list.is_empty());
            if waiting("approvals") || waiting("questions") {
                return false;
            }
        }
        let descriptors = model::descriptors(
            &model::find_model(instance, field(&chosen, "model")),
            &options_of(&chosen),
            self.plan_mode_on(engine, Some(instance)),
        );
        let Some(effort) = model::effort_index(&descriptors) else {
            return false;
        };
        let mut descriptor = as_object(&descriptors[effort]).clone();
        let text = kept::draft(engine, target);
        let injected = descriptor
            .get("promptInjectedValues")
            .and_then(Json::as_array)
            .cloned()
            .unwrap_or_default();
        if !injected.is_empty() && model::ultrathink_in_words(&text) {
            return false;
        }
        // The step starts from the effort shown: Ultrathink while the prompt
        // carries its prefix, though the saved level is underneath.
        if let Some(first) = injected.first()
            && text.trim().starts_with(ULTRATHINK_PREFIX.trim())
        {
            descriptor.insert("currentValue".into(), first.clone());
        }
        let Some(next) = model::stepped_choice(&descriptor, direction) else {
            return false;
        };
        let id = field(&descriptor, "id").to_owned();
        self.set_option(engine, target, &id, &Json::String(next))
    }

    /// A choice the provider takes from the prompt (Claude's ultrathink) is
    /// put there instead; any other choice takes it out.
    fn set_option(&mut self, engine: &Engine, target: &str, id: &str, value: &Json) -> bool {
        let mut chosen = self.selection(engine, target);
        let Some(instance) = self.instance_of(&chosen) else {
            return false;
        };
        if !instance.ready() {
            return false;
        }
        let descriptors = model::descriptors(
            &model::find_model(instance, field(&chosen, "model")),
            &options_of(&chosen),
            self.plan_mode_on(engine, Some(instance)),
        );
        for descriptor in &descriptors {
            let injected = descriptor["promptInjectedValues"]
                .as_array()
                .cloned()
                .unwrap_or_default();
            if descriptor["id"] != id || injected.is_empty() {
                continue;
            }
            let text = kept::draft(engine, target).trim().to_owned();
            if injected.contains(value) {
                if !text.starts_with(ULTRATHINK_PREFIX.trim()) && !matches(&SLASH_COMMAND, &text) {
                    self.set_text_end(engine, target, &format!("{ULTRATHINK_PREFIX}{text}"));
                }
                return true;
            }
            if let Some(prefix) = ULTRATHINK.as_ref()
                && prefix.is_match(&text)
            {
                let next = prefix.replace(&text, "").into_owned();
                self.set_text_end(engine, target, &next);
            }
        }
        let Some(options) = model::apply_option(&descriptors, id, value) else {
            return false;
        };
        kept::write(engine, |d| {
            d.model_options.insert(
                format!(
                    "{}\n{}",
                    field(&chosen, "instanceId"),
                    field(&chosen, "model")
                ),
                Json::Array(options.clone()),
            );
        });
        chosen.insert("options".into(), Json::Array(options));
        self.note_pick(engine, target);
        kept::edit_draft(engine, target, |kept| {
            kept.model_selection = Some(chosen);
            kept.carried = false;
            kept.model_carried = false;
        });
        self.forget_taken_picks(engine);
        kept::save(engine);
        self.publish(engine);
        self.pick_on_thread(engine, target);
        true
    }

    /// Puts the suggestion in the trigger's place; the composer's own
    /// commands act instead.
    fn select_suggestion(&mut self, engine: &Engine, target: &str, id: &str) -> bool {
        let text = kept::draft(engine, target);
        let kept = kept::draft_of(engine, target);
        let Some(trigger) = self.trigger_of(engine, target, &text, kept.cursor) else {
            return false;
        };
        if kept.dismissed {
            return false;
        }
        let offered = self.suggestions(engine, target, Some(&trigger));
        let Some(chosen) = offered.into_iter().find(|item| item.id == id) else {
            return false;
        };
        let mut replacement = chosen.replacement;
        if chosen.kind == "thread" {
            // The draft carries the thread as context; the text names it
            // with the record's link. Choosing it again reuses the same
            // reference.
            let named = id.strip_prefix("thread:").unwrap_or(id);
            let (environment_id, thread_id) = named.split_once(':').unwrap_or((named, ""));
            let held = kept::draft_of(engine, target)
                .excerpts
                .into_iter()
                .find(|e| {
                    field(&e.thread, "environmentId") == environment_id
                        && field(&e.thread, "threadId") == thread_id
                });
            let excerpt_id = match held {
                Some(held) => held.id,
                None => {
                    let excerpt_id = uuid();
                    let mut thread = Obj::new();
                    thread.insert("environmentId".into(), json!(environment_id));
                    thread.insert("threadId".into(), json!(thread_id));
                    thread.insert("title".into(), json!(chosen.label));
                    kept::edit_draft(engine, target, |kept| {
                        kept.excerpts.push(kept::Excerpt {
                            id: excerpt_id.clone(),
                            thread,
                            ..kept::Excerpt::default()
                        });
                    });
                    excerpt_id
                }
            };
            let label = chosen.label.replace(['[', ']'], " ");
            replacement = format!(
                "[@{}](hal-c2-context://v1/thread/thread_{excerpt_id}) ",
                label.trim()
            );
        }
        let length = model::utf16_len(&text);
        let mut end = trigger.end;
        if replacement.ends_with(' ') && end < length && model::slice(&text, end, end + 1) == " " {
            end += 1;
        }
        let next = format!(
            "{}{}{}",
            model::slice(&text, 0, trigger.start),
            replacement,
            model::slice(&text, end, length)
        );
        let cursor = (trigger.start + model::utf16_len(&replacement)) as i64;
        self.set_text(engine, target, &next, cursor, &Json::Null);
        if id == "slash:model" {
            self.bridge
                .send_to_bricks(engine, "composer.modelPicker.toggle", &Json::Null);
        } else if id == "slash:plan" || id == "slash:default" {
            self.set_interaction_mode(engine, target, &id[6..]);
        }
        true
    }
}

impl Composer {
    /// Each answer whose question ended unanswered (the turn was stopped, or
    /// the question expired) returns to its thread's draft: what was typed
    /// after the draft's text, in the order the questions were asked, and
    /// its files and review comments with the draft's. A queued message
    /// being edited stays as it is on screen; the draft it set aside gets the
    /// answer. One another device answered is let go of (upstream #25457).
    /// True when one came back, which has published already.
    pub(super) fn recover_answers(&mut self, engine: &Engine) -> bool {
        let held: Vec<(String, String)> = kept::read(engine, |d| {
            d.answers
                .iter()
                .filter(|(_, a)| !a.sending)
                .map(|(request, a)| (request.clone(), a.thread.clone()))
                .collect()
        });
        // Rows read from the cache are not the MC's word on a thread.
        if held.is_empty() || !store::with(engine, |s| s.synchronized()) {
            return false;
        }
        let mut recovered = false;
        for (request, thread) in held {
            if thread_of(engine, &thread).is_none() {
                kept::write(engine, |d| d.take_answer(&request));
                continue;
            }
            // The questions in the order they were asked, once the thread's
            // stream says the request no longer waits, and whether it was
            // answered: the MC resolves an answered one, and cancels one a
            // stop or expiry ended.
            let ended = threads::timeline_of(engine, &thread).and_then(|obj| {
                TimelineModel::read(engine, obj, |t| {
                    if t.status() != "live" {
                        return None;
                    }
                    let status = t
                        .entities("runtime-request")
                        .get(&request)
                        .map(|r| field(r, "status").to_owned())
                        .unwrap_or_default();
                    if status == "pending" && !self.closed.contains(&request) {
                        return None;
                    }
                    if status == "resolved" {
                        return Some(None);
                    }
                    let asked = items_of(t.entities("turn-item"), "user_input_request")
                        .into_iter()
                        .find(|item| field(item, "requestId") == request)
                        .and_then(|item| item.get("questions").and_then(Json::as_array))
                        .into_iter()
                        .flatten()
                        .filter_map(|q| q.get("id").and_then(Json::as_str))
                        .map(str::to_owned)
                        .collect::<Vec<_>>();
                    Some(Some(asked))
                })
                .flatten()
            });
            let Some(ended) = ended else {
                continue;
            };
            let held = kept::write(engine, |d| d.take_answer(&request));
            let Some(mut asked) = ended else {
                continue;
            };
            for id in held
                .typed
                .keys()
                .chain(held.files.keys())
                .chain(held.excerpts.keys())
            {
                if !asked.contains(id) {
                    asked.push(id.clone());
                }
            }
            let typed = asked
                .iter()
                .filter_map(|id| held.typed.get(id).map(|t| t.trim()))
                .filter(|t| !t.is_empty())
                .collect::<Vec<_>>()
                .join("\n\n");
            let files: Vec<_> = asked
                .iter()
                .flat_map(|id| held.files.get(id).into_iter().flatten().cloned())
                .collect();
            let excerpts: Vec<_> = asked
                .iter()
                .flat_map(|id| held.excerpts.get(id).into_iter().flatten().cloned())
                .collect();
            if typed.is_empty() && files.is_empty() && excerpts.is_empty() {
                continue;
            }
            recovered = true;
            let after = |text: &str| match (text.is_empty(), typed.is_empty()) {
                (_, true) => text.to_owned(),
                (true, false) => typed.clone(),
                (false, false) => format!("{text}\n\n{typed}"),
            };
            let editing = kept::write(engine, |d| {
                if let Some(edit) = d.queued_edits.get_mut(&thread) {
                    edit.saved = after(&edit.saved);
                    edit.saved_attachments.extend(files.iter().cloned());
                    edit.saved_excerpts.extend(excerpts.iter().cloned());
                    return true;
                }
                let draft = d.drafts.entry(thread.clone()).or_default();
                draft.attachments.extend(files.iter().cloned());
                draft.excerpts.extend(excerpts.iter().cloned());
                false
            });
            if editing {
                kept::save(engine);
                self.publish(engine);
            } else {
                let text = after(&kept::draft(engine, &thread));
                self.set_text_end(engine, &thread, &text);
            }
        }
        recovered
    }
}

/// A payload's list field.
fn list(payload: &Json, key: &str) -> Vec<Json> {
    payload
        .get(key)
        .and_then(Json::as_array)
        .cloned()
        .unwrap_or_default()
}
