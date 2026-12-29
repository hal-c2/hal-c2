//! Sending: a thread's follow-ups one at a time and in order, a new
//! thread's launch (placed, its images stored first), a launch on several
//! models, stop, and the prompts a quit or a drop cut off coming back.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::rc::Rc;

use ljos::prelude::Engine;
use serde_json::json;

use super::attachments::{file_records, image_records};
use super::kept::{self, Attachment, Excerpt, Send, Unsent};
use super::text::{self, IMPLEMENT_PREFIX, MAX_TERMINAL_TEXT, launch_title, newest_user_message};
use super::{
    Composer, SettingMode, back, later, now_iso, setting, stand_on_refusal, string, thread_of,
    toast, toast_error, unanswered, uuid,
};
use crate::bridge::Bridge;
use crate::composer_model::{self as model, Instance};
use crate::controller;
use crate::controllers::drafts;
use crate::controllers::navigation::{Navigation, Route};
use crate::controllers::toasts::{Action, DEFAULT_TIMEOUT_MS, Toasts};
use crate::controllers::workspace;
use crate::json::Json;
use crate::mc::McError;
use crate::store;
use crate::thread_view::summary::{Obj, as_object, text as field};
use crate::thread_view::timeline_model::TimelineModel;

/// How long a new thread waits on the MC to place it before it starts where
/// the user picked (desktop-qt's kPlacementWaitMs).
const PLACEMENT_WAIT_MS: i32 = 3000;

const NEWER_DRAFT: &str =
    "Your newer draft is unchanged. Restore the failed prompt when this composer is empty.";
const MULTIPLE_NEED_GIT: &str =
    "Multiple models need a new thread in a Git project. Each gets its own worktree.";

/// What one message can carry (packages/contracts: a provider turn's
/// attachments, and COMPOSER_CONTEXT_MAX_RECORDS / its serialized size).
const MAX_ATTACHMENTS: usize = 100;
const MAX_CONTEXT_RECORDS: usize = 200;
const MAX_CONTEXT_CHARS: usize = 16_000_000;

const ANTIGRAVITY_UNAVAILABLE_TITLE: &str = "Antigravity model unavailable";
const ANTIGRAVITY_UNAVAILABLE_BODY: &str =
    "Set up Antigravity on the desktop, or choose another model.";

/// How long `text` is as the MC measures a context: UTF-16 units of the JSON
/// it is written as.
fn json_size(text: &str) -> usize {
    text.chars()
        .map(|c| match c {
            '"' | '\\' | '\n' | '\r' | '\t' | '\u{8}' | '\u{c}' => 2,
            c if c < ' ' => 6,
            c => c.len_utf16(),
        })
        .sum()
}

/// Why a draft cannot be sent for what it carries, else None.
pub(crate) fn carry_problem(attachments: &[Attachment], excerpts: &[Excerpt]) -> Option<String> {
    if attachments.len() > MAX_ATTACHMENTS {
        return Some(format!(
            "Remove attachments until there are at most {MAX_ATTACHMENTS}."
        ));
    }
    // Each excerpt rides as one context record (with_excerpts); a quote rides
    // as a link with none, and a blank terminal excerpt is omitted on send.
    // A draft kept from before excerpts were cut may hold a longer one.
    let mut records: usize = 0;
    let mut chars: usize = 0;
    for context in excerpts {
        if !context.citation.is_empty() {
            continue;
        }
        if !context.review.is_empty() {
            records += 1;
            chars += json_size(&context.text)
                + json_size(field(&context.review, "filePath"))
                + json_size(field(&context.review, "diff"));
            continue;
        }
        if context.text.trim().is_empty() {
            continue;
        }
        if model::utf16_len(&context.text) > MAX_TERMINAL_TEXT {
            return Some(format!(
                "The excerpt from {} is longer than the 64,000 characters a message can carry. \
                 Remove it and add fewer lines.",
                context.terminal_label
            ));
        }
        records += 1;
        chars += json_size(&context.text) + json_size(&context.terminal_label);
    }
    if records > MAX_CONTEXT_RECORDS {
        return Some(format!(
            "Remove context items until there are at most {MAX_CONTEXT_RECORDS}."
        ));
    }
    if chars > MAX_CONTEXT_CHARS {
        return Some(
            "This draft has too much context to send. Remove some context items and try again."
                .into(),
        );
    }
    None
}

/// What a send gives back when it fails.
#[derive(Clone, Debug, Default)]
struct Prompt {
    text: String,
    attachments: Vec<Attachment>,
    excerpts: Vec<Excerpt>,
}

/// A new thread's launch on its way.
#[derive(Clone)]
struct Launching {
    draft_id: String,
    thread_id: String,
    message_id: String,
    background: bool,
    prompt: Prompt,
}

/// A send to several models, as their launches answer.
struct Batch {
    id: String,
    draft_id: String,
    prompt: Prompt,
    pending: Cell<usize>,
    started: Cell<usize>,
    unanswered: Cell<usize>,
    first: RefCell<String>,
}

/// One model's launch of a [`Batch`].
struct ModelLaunch {
    batch: Rc<Batch>,
    name: String,
    thread_key: String,
    message_id: String,
    environment_id: String,
}

type Placed = Box<dyn FnOnce(&mut Composer, &Engine, String, String)>;

/// The worktree each model of a several-model first message starts in: off
/// the draft's base, the new worktree's or the checkout's branch. None
/// without one. A checkout's branch may be local to its machine: where the
/// threads land on another, the base gives way (`fallbackBase`) to that
/// repository's default branch when it has no such branch.
fn models_worktree(strategy: &Obj, moved: bool) -> Option<Json> {
    let base = match field(strategy, "type") {
        "worktree" => field(strategy, "baseRef"),
        "root" => field(strategy, "branch"),
        _ => "",
    };
    if base.is_empty() {
        return None;
    }
    let mut worktree = json!({"type": "worktree", "baseRef": base});
    if moved && field(strategy, "type") == "root" {
        worktree["fallbackBase"] = json!(true);
    }
    if strategy
        .get("startFromOrigin")
        .and_then(Json::as_bool)
        .unwrap_or(false)
    {
        worktree["startFromOrigin"] = json!(true);
    }
    Some(worktree)
}

fn not_connected(engine: &Engine) {
    toast(
        engine,
        "warning",
        "Not connected: message not sent",
        "Reconnecting to the environment. Try again once it is connected.",
    );
}

/// A success toast whose Open shows `thread_key`.
fn started(engine: &Engine, title: &str, thread_key: String) {
    let open = Action::new("Open", move |engine| {
        let route = Route::Thread(thread_key.clone());
        controller::with::<Navigation, _>(engine, |n, e| n.open(e, route));
    });
    controller::with::<Toasts, _>(engine, |t, e| {
        t.show(e, "success", title, "", Some(open), DEFAULT_TIMEOUT_MS);
    });
}

fn sticky_error(engine: &Engine, title: &str, description: &str, action: Action) -> Option<String> {
    controller::with::<Toasts, _>(engine, |t, e| {
        t.show(e, "error", title, description, Some(action), 0)
    })
}

/// Terminal excerpts whose text the store did not keep.
fn expired(excerpts: &[Excerpt]) -> usize {
    excerpts
        .iter()
        .filter(|e| {
            e.citation.is_empty()
                && e.review.is_empty()
                && e.thread.is_empty()
                && e.text.trim().is_empty()
        })
        .count()
}

/// A draft of nothing but expired excerpts is not sent: the user is told,
/// and keeps it.
fn stop_for_expired(engine: &Engine, text: &str, draft: &kept::Draft) -> bool {
    let count = expired(&draft.excerpts);
    if count == 0
        || count != draft.excerpts.len()
        || !text.trim().is_empty()
        || !draft.attachments.is_empty()
    {
        return false;
    }
    let title = if count == 1 {
        "Expired terminal context won't be sent"
    } else {
        "Expired terminal contexts won't be sent"
    };
    toast(
        engine,
        "warning",
        title,
        if count == 1 {
            "Remove it or re-add it to include terminal output."
        } else {
            "Remove them or re-add them to include terminal output."
        },
    );
    true
}

/// Says the expired excerpts were left out of a message sent without them.
fn warn_of_expired(engine: &Engine, excerpts: &[Excerpt]) {
    let count = expired(excerpts);
    if count == 0 {
        return;
    }
    let title = if count == 1 {
        "Expired terminal context omitted from message"
    } else {
        "Expired terminal contexts omitted from message"
    };
    toast(
        engine,
        "warning",
        title,
        if count == 1 {
            "Re-add it if you want that terminal output included."
        } else {
            "Re-add them if you want that terminal output included."
        },
    );
}

fn object(value: Json) -> Obj {
    match value {
        Json::Object(map) => map,
        _ => Obj::new(),
    }
}

/// The stored records `persistChatAttachments` answered, then the files.
fn stored(result: &Json, files: &[Json]) -> Json {
    let mut stored = result["attachments"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    stored.extend(files.iter().cloned());
    Json::Array(stored)
}

impl Composer {
    /// Stops the route thread's turn: its run, else the run it waits on or
    /// whose background tasks still run.
    pub(super) fn interrupt(&mut self, engine: &Engine, only: &str) -> bool {
        let open = if self.draft_id.is_empty() {
            self.thread.clone()
        } else {
            String::new()
        };
        let Some(thread) = thread_of(engine, &open) else {
            return false;
        };
        let mut run_id = thread.active_run_id.clone();
        if run_id.is_none()
            && (thread.activity_run_status.as_deref() == Some("waiting")
                || thread.pending_background_tasks > 0)
        {
            run_id = thread.latest_run_id.clone();
        }
        let Some(run_id) = run_id.filter(|run| only.is_empty() || run == only) else {
            return true;
        };
        // The turn the user stops here stays open once it settles.
        if let Some(obj) = self.timeline {
            TimelineModel::update(engine, obj, |t| t.keep_open(&run_id));
        }
        self.mc.dispatch_command(
            &thread.environment_id,
            // The user's Stop also stops what the thread delegated.
            json!({"type": "run.interrupt", "threadId": thread.id, "runId": run_id,
                   "stopDelegated": true}),
            back(&self.me, |_, engine, result| {
                if let Err(error) = result {
                    toast_error(
                        engine,
                        "Failed to interrupt the current turn.",
                        &error.message,
                    );
                }
            }),
        );
        true
    }

    /// The thread's latest run when the user stopped it and nothing runs
    /// now: the run Resume continues. A run a steer replaced is not one.
    pub(super) fn resumable_run(&self, engine: &Engine) -> Option<String> {
        if !self.draft_id.is_empty() {
            return None;
        }
        let thread = thread_of(engine, &self.thread)?;
        if thread.active_run_id.is_some() {
            return None;
        }
        let latest = thread.latest_run_id?;
        self.read_timeline(engine, |t| {
            let run = t.entities("run").get(&latest)?;
            (field(run, "status") == "interrupted" && field(run, "steeredByRunId").is_empty())
                .then_some(latest)
        })
    }

    /// Resume: the MC sends the stopped run's request again when its
    /// provider never accepted it, and otherwise refuses with why, which
    /// the user is told. The draft stays as it is. One Resume at a time per
    /// thread (`turn.resuming`).
    pub(super) fn resume(&mut self, engine: &Engine) -> bool {
        let Some(thread) = thread_of(engine, &self.thread) else {
            return false;
        };
        let Some(run_id) = self.resumable_run(engine) else {
            return true;
        };
        let key = self.thread.clone();
        if !self.resuming.insert(key.clone()) {
            return true;
        }
        self.mc.dispatch_command(
            &thread.environment_id,
            json!({"type": "message.dispatch", "createdBy": "user", "creationSource": "web",
                   "threadId": thread.id, "messageId": uuid(), "text": "", "attachments": [],
                   "manualContinuationOfRunId": run_id,
                   "dispatchMode": {"type": "start_immediately"}}),
            back(&self.me, move |c, engine, result| {
                c.resuming.remove(&key);
                if let Err(error) = result {
                    toast_error(engine, "Failed to resume the turn.", &error.message);
                }
                c.publish(engine);
            }),
        );
        self.publish(engine);
        true
    }

    /// A refused-host notice's Allow (`item_id`): the thread's MC adds the
    /// host to the project's allowed hosts, from the thread's next turn.
    pub(super) fn allow_sandbox_host(&mut self, engine: &Engine, item_id: &str) -> bool {
        let Some(thread) = thread_of(engine, &self.thread) else {
            return false;
        };
        if item_id.is_empty() {
            return true;
        }
        self.mc.dispatch_command(
            &thread.environment_id,
            json!({"type": "sandbox-host.allow", "threadId": thread.id, "itemId": item_id}),
            back(&self.me, |_, engine, result| {
                if let Err(error) = result {
                    toast_error(engine, "Failed to allow the host.", &error.message);
                }
            }),
        );
        true
    }

    /// A send from the composer: the brick's text (else the draft's), with
    /// the draft's images, model and modes. During a turn it follows the
    /// follow-up setting (`followUpBehavior`, steer by default), the
    /// alternate intent the other way; with the thread idle on a proposed
    /// plan it refines the plan (or implements it, with no text).
    pub(super) fn submit(&mut self, engine: &Engine, payload: &Json) -> bool {
        let target = self.target(engine);
        if target.is_empty() {
            return true;
        }
        let text = if payload.get("text").is_some() {
            string(payload, "text")
        } else {
            kept::draft(engine, &target)
        };
        // The submit is the brick's newest edit, so it takes the cleared (or
        // restored) text as the answer to it.
        let end = model::utf16_len(&text) as i64;
        self.set_text(
            engine,
            &target,
            &text,
            end,
            payload.get("edit").unwrap_or(&Json::Null),
        );
        if let Some(done) = self.submit_place(engine, &target, &text) {
            return done;
        }
        let editing = kept::read(engine, |d| d.queued_edits.contains_key(&target));
        if editing {
            return self.save_queued_edit(engine, &target, &text);
        }
        if self.slash_mode(engine, &target, &text)
            || self.slash_usage_limits(engine, &target, &text)
        {
            return true;
        }
        // The next message closes the limits "/usage-limits" opened.
        if !text.trim().is_empty() {
            self.usage_limits.remove(&target);
        }
        if !self.draft_id.is_empty() {
            return self.submit_draft(engine, &target, payload);
        }
        let kept = kept::draft_of(engine, &target);
        if let Some(problem) = carry_problem(&kept.attachments, &kept.excerpts) {
            toast_error(engine, "Message not sent", &problem);
            return true;
        }
        let has_extras = kept.carries();
        let plan_follow_up = !has_extras && !self.turn_state(engine)["plan"].is_null();
        if text.trim().is_empty() && !has_extras && !plan_follow_up {
            return true;
        }
        if stop_for_expired(engine, &text, &kept::draft_of(engine, &target)) {
            return true;
        }
        let running = thread_of(engine, &target).is_some_and(|t| t.active_run_id.is_some());
        let mut mode = "auto";
        if running {
            let queue = setting(engine, "followUpBehavior").as_str() == Some("queue");
            let intent = string(payload, "intent");
            let alternate = intent == "alternate";
            // The send menu's ways name their mode; the keys flip the
            // setting.
            mode = match intent.as_str() {
                "restart" => "restart",
                "steer" => "steer",
                "queue" => "queue",
                _ if queue != alternate => "queue",
                _ => "steer",
            };
            // A provider that cannot take a steer is only offered the queue.
            if matches!(mode, "steer" | "restart") && !self.can_steer(engine) {
                mode = "queue";
            }
        }
        self.send_turn(engine, &target, &text, mode, plan_follow_up, true)
    }

    /// A thread's follow-up (or the plan's implementation, `from_draft`
    /// false, which leaves the draft alone): the mode and provider changes,
    /// then the message, queued behind the thread's sends in flight.
    pub(super) fn send_turn(
        &mut self,
        engine: &Engine,
        target: &str,
        text: &str,
        mode: &str,
        plan_follow_up: bool,
        from_draft: bool,
    ) -> bool {
        let Some(thread) = thread_of(engine, target) else {
            return false;
        };
        // An Antigravity model its environment has not set up cannot be sent
        // to: its setup lives on the desktop, so say so instead of dispatching.
        let chosen = self.selection(engine, target);
        if model::antigravity_unavailable(self.instance_of(&chosen), &chosen) {
            toast_error(
                engine,
                ANTIGRAVITY_UNAVAILABLE_TITLE,
                ANTIGRAVITY_UNAVAILABLE_BODY,
            );
            return true;
        }
        // Nothing leaves while the MC is out of reach: the draft stays as it
        // is.
        if !self.mc.is_ready() || !store::with(engine, |s| s.thread_online(target)) {
            not_connected(engine);
            return true;
        }
        if from_draft
            && self.files_block(
                engine,
                &kept::draft_of(engine, target).attachments,
                "sending",
            )
        {
            return true;
        }
        // Nor while the thread is on its way to another machine, which would
        // refuse it.
        if let Some(to) = &thread.moving_to {
            toast(
                engine,
                "warning",
                &format!("{} is moving to {to}", thread.title),
                "Send the message once it has arrived.",
            );
            return true;
        }
        let trimmed = text.trim();
        let mut plan = Obj::new();
        if plan_follow_up {
            plan = as_object(&self.turn_state(engine)["plan"]).clone();
            if plan.is_empty() {
                return true;
            }
        }
        let implement = plan_follow_up && trimmed.is_empty();

        let created_at = now_iso(engine);
        // Only what the user picked goes: with no pick the thread runs on
        // what it holds when the turn starts, so a change made elsewhere
        // since stands. A thread whose own provider is known not to run
        // here needs a pick (`needs_pick`); one the catalogue cannot judge
        // yet is the MC's to run.
        let picks = kept::draft_of(engine, target);
        let model_picked = picks.model_selection.is_some();
        if !model_picked
            && !thread.model_selection.is_empty()
            && !self.catalogue.is_empty()
            && !self
                .instance_of(&thread.model_selection)
                .is_some_and(Instance::ready)
        {
            toast_error(
                engine,
                "Choose a model to send",
                "This thread's provider is unavailable here. Pick a model, then send again.",
            );
            return true;
        }
        // The send carries the pick, so no save of it is due (`save_pick`).
        self.unsaved_picks.remove(target);
        let shown_selection = self.selection(engine, target);
        let model_selection = if model_picked {
            shown_selection.clone()
        } else {
            Obj::new()
        };
        // The modes are set as the user picks them (`set_thread_mode`), and
        // a change on its way carries its mode. The send sets one where the
        // composer shows another than the thread will have: a saved mode
        // the provider no longer offers, or the mode a plan's follow-up
        // chooses. Like the user's, these name no revision, and are this
        // client's own changes, which the model pick stands past.
        let shown_instance = self.instance_of(&shown_selection);
        let held = |settings: &HashMap<String, SettingMode>, row: &str| {
            settings
                .get(target)
                .map_or_else(|| row.to_owned(), |setting| setting.mode.clone())
        };
        let mut runtime_mode = String::new();
        let held_runtime = held(&self.setting_mode, &thread.runtime_mode);
        let wanted = if picks.runtime_mode.is_empty() {
            held_runtime.clone()
        } else {
            picks.runtime_mode.clone()
        };
        if !wanted.is_empty() {
            let shown = model::shown_runtime_mode(shown_instance, &wanted);
            if shown != held_runtime {
                runtime_mode = shown;
            }
        }
        let held_interaction = held(&self.setting_interaction, &thread.interaction_mode);
        let mut interaction_mode = if plan_follow_up {
            if implement { "default" } else { "plan" }.to_owned()
        } else {
            self.interaction_mode_of(engine, target)
        };
        // The message names the mode it is sent in, which is its own however long it
        // waits and whatever the thread's becomes (#4315).
        let sent_in = interaction_mode.clone();
        // A thread the MC has no mode for keeps the MC's default.
        if interaction_mode == held_interaction
            || (held_interaction.is_empty() && interaction_mode == "default")
        {
            interaction_mode.clear();
        }
        // The pick names the revision it was made against; `dispatch_all`
        // moves it on past this client's own changes.
        let base = match thread.selection_revision {
            Some(revision) if model_picked => Some(picks.pick_base.unwrap_or(revision)),
            _ => None,
        };
        let with_base = |command: &mut Obj| {
            if let Some(base) = base {
                command.insert("selectionBase".into(), json!(base));
            }
        };
        let mut commands: Vec<Obj> = Vec::new();
        if !runtime_mode.is_empty() {
            commands.push(object(json!({
                "type": "thread.runtime-mode.set",
                "threadId": thread.id,
                "runtimeMode": runtime_mode,
                "createdAt": created_at,
            })));
        }
        if !interaction_mode.is_empty() {
            commands.push(object(json!({
                "type": "thread.interaction-mode.set",
                "threadId": thread.id,
                "interactionMode": interaction_mode,
                "createdAt": created_at,
            })));
        }
        // Another provider takes the thread over, handed its conversation by
        // the MC.
        let instance_id = field(&model_selection, "instanceId");
        // A thread the MC has no provider for yet is not taken over from one.
        let current = field(&thread.model_selection, "instanceId");
        if !instance_id.is_empty() && !current.is_empty() && instance_id != current {
            let mut command = object(json!({
                "type": "provider.switch",
                "threadId": thread.id,
                "modelSelection": model_selection,
                "createdAt": created_at,
            }));
            with_base(&mut command);
            commands.push(command);
        } else if model_picked
            && thread.selection_revision.is_none()
            && !model::pick_matches_thread(&model_selection, &thread.model_selection)
        {
            // An MC that counts no revisions runs a plain send on the
            // message's model but keeps the thread's own: the pick is saved
            // to the thread first, so it is what the thread runs and every
            // client shows.
            commands.push(object(json!({
                "type": "thread.model-selection.set",
                "threadId": thread.id,
                "modelSelection": model_selection,
                "createdAt": created_at,
            })));
        }
        let message_id = uuid();
        let message_text = if implement {
            format!("{IMPLEMENT_PREFIX}{}", field(&plan, "markdown").trim())
        } else {
            trimmed.to_owned()
        };
        let title_seed = if plan_follow_up || trimmed.is_empty() {
            thread.title.clone()
        } else {
            trimmed.to_owned()
        };
        let mut message = object(json!({
            "type": "message.dispatch",
            "createdBy": "user",
            "creationSource": "web",
            "threadId": thread.id,
            "messageId": message_id,
            "text": message_text,
            "attachments": [],
            "titleSeed": title_seed,
        }));
        if !sent_in.is_empty() {
            message.insert("interactionMode".into(), json!(sent_in));
        }
        if !model_selection.is_empty() {
            message.insert(
                "modelSelection".into(),
                Json::Object(model_selection.clone()),
            );
            with_base(&mut message);
        }
        // This device's memory of the model and its options, picked or not.
        self.remember_model(engine, &shown_selection);
        if implement {
            message.insert(
                "sourcePlanRef".into(),
                json!({"threadId": thread.id, "planId": field(&plan, "id")}),
            );
        }
        // The MC resolves the context.
        if mode == "queue" {
            message.insert("dispatchMode".into(), json!({"type": "queue_after_active"}));
        } else if let (Some(run), "restart") = (thread.active_run_id.as_ref(), mode) {
            // A restart is of the run the user saw: if that one has ended
            // by the time the MC takes the message, the MC starts a new run,
            // or refuses it when another runs, instead of restarting that one.
            message.insert("deliveryIntent".into(), json!(mode));
            message.insert(
                "dispatchMode".into(),
                json!({"type": "restart_active", "targetRunId": run}),
            );
        } else {
            message.insert("deliveryIntent".into(), json!(mode));
            message.insert("dispatchMode".into(), json!({"type": "start_immediately"}));
        }
        // Implementing from the plan's own button leaves the draft alone.
        let (attachments, excerpts) = kept::edit_draft(engine, target, |kept| {
            if from_draft {
                (
                    std::mem::take(&mut kept.attachments),
                    std::mem::take(&mut kept.excerpts),
                )
            } else {
                (Vec::new(), Vec::new())
            }
        });
        warn_of_expired(engine, &excerpts);
        text::with_excerpts(&mut message, &excerpts);
        commands.push(message);
        // Sending again is newer than what a restart left of the thread's
        // sends.
        kept::write(engine, |d| {
            d.unsent.retain(|u| !(u.kept && u.target == target))
        });
        let after = self.newest_before(engine, target);
        let prompt = if from_draft {
            text.to_owned()
        } else {
            String::new()
        };
        let first = kept::write(engine, |d| {
            // Kept until the MC answers.
            if from_draft && (!text.is_empty() || !attachments.is_empty() || !excerpts.is_empty()) {
                d.unsent.push(Unsent {
                    target: target.to_owned(),
                    thread: target.to_owned(),
                    message_id: message_id.clone(),
                    after,
                    prompt: text.to_owned(),
                    attachments: attachments.clone(),
                    excerpts: excerpts.clone(),
                    ..Unsent::default()
                });
            }
            // A send made while an earlier one is still in flight waits its
            // turn.
            let queue = d.queues.entry(target.to_owned()).or_default();
            queue.push_back(Send {
                target: target.to_owned(),
                environment_id: thread.environment_id.clone(),
                thread_id: thread.id.clone(),
                commands,
                attachments,
                excerpts,
                prompt,
                message_id,
                plan_follow_up,
            });
            queue.len() == 1
        });
        if from_draft {
            self.set_text_end(engine, target, "");
        }
        kept::save(engine);
        self.publish(engine);
        if first {
            self.send_next(engine, target);
        }
        true
    }

    /// Uploads the thread's oldest send's images, dispatches it command by
    /// command, then the next send.
    fn send_next(&mut self, engine: &Engine, target: &str) {
        let Some(send) = kept::read(engine, |d| {
            d.queues.get(target).and_then(|q| q.front().cloned())
        }) else {
            return;
        };
        let files = file_records(&send.attachments);
        if send.attachments.iter().all(|a| a.file) {
            let mut ready = send;
            if !files.is_empty()
                && let Some(message) = ready.commands.last_mut()
            {
                message.insert("attachments".into(), Json::Array(files));
            }
            self.dispatch_all(engine, ready, 0);
            return;
        }
        let message = send.commands.last().cloned().unwrap_or_default();
        let payload = json!({
            "threadId": send.thread_id,
            "messageId": message.get("messageId").cloned().unwrap_or(Json::Null),
            "attachments": image_records(&send.attachments),
        });
        let environment_id = send.environment_id.clone();
        self.mc.call(
            &environment_id,
            "assets.persistChatAttachments",
            payload,
            back(&self.me, move |c, engine, result| match result {
                Err(error) => c.finish_send(engine, &send.target, Some(error)),
                Ok(result) => {
                    let mut carried = send;
                    if let Some(message) = carried.commands.last_mut() {
                        message.insert("attachments".into(), stored(&result, &files));
                    }
                    c.dispatch_all(engine, carried, 0);
                }
            }),
        );
    }

    /// The send's commands, one after another. A send's model pick names
    /// the revision it was made against. It is made past this client's own
    /// changes before it goes: the pick in the draft moved on across them
    /// (`next_pick`), and so does the next command once one before it in
    /// the send answers the revision right after its base. Nothing else
    /// moves it, so a change made elsewhere meanwhile refuses it
    /// (`selection-stale`).
    fn dispatch_all(&mut self, engine: &Engine, mut send: Send, index: usize) {
        let Some(command) = send.commands.get(index).cloned() else {
            return;
        };
        if let Some(sent_base) = command.get("selectionBase").and_then(Json::as_i64) {
            // The MC takes calls side by side, so a pick sent while one of
            // this client's own changes is on its way could reach it before
            // or after that change: it waits for the answer, then is made
            // past it.
            if self.own_pending(&send.target) {
                self.after_own
                    .entry(send.target.clone())
                    .or_default()
                    .push(Box::new(move |c, e| c.dispatch_all(e, send, index)));
                return;
            }
            let mut base = sent_base;
            let picks = kept::draft_of(engine, &send.target);
            if let (Some(pick), Some(moved)) = (&picks.model_selection, picks.pick_base)
                && moved > base
                && command.get("modelSelection") == Some(&Json::Object(pick.clone()))
            {
                base = moved;
            }
            base = self.standing_base(&send.target, base);
            if base != sent_base {
                rebase(&mut send, index, base);
                return self.dispatch_all(engine, send, index);
            }
        }
        // The send's own mode change moves the revision on like the user's,
        // and so does its pick: a pick made next, while the row still lags,
        // moves past it.
        let kind = field(&command, "type");
        let own = (kind == "thread.runtime-mode.set"
            || kind == "thread.interaction-mode.set"
            || command.contains_key("selectionBase"))
        .then(|| self.own_sent(engine, &send.target));
        let environment_id = send.environment_id.clone();
        self.mc.dispatch_command(
            &environment_id,
            Json::Object(command),
            back(&self.me, move |c, engine, result| {
                // Before the rows are read again (`own_answered`), which
                // would count the changes made elsewhere against the pick.
                if let Err(error) = &result
                    && selection_stale(error)
                {
                    stand_on_refusal(engine, &send.target, &error.detail);
                }
                if let Some(own) = &own {
                    c.own_answered(engine, &send.target, own, result.as_ref().ok());
                }
                match result {
                    Ok(answer) if index + 1 < send.commands.len() => {
                        let mut rest = send;
                        let next = rest.commands[index + 1]
                            .get("selectionBase")
                            .and_then(Json::as_i64);
                        if let (Some(moved), Some(next)) =
                            (answer["selectionRevision"].as_i64(), next)
                            && moved == next + 1
                        {
                            rebase(&mut rest, index + 1, moved);
                        }
                        c.dispatch_all(engine, rest, index + 1);
                    }
                    Ok(_) => c.finish_send(engine, &send.target, None),
                    Err(error) => c.finish_send(engine, &send.target, Some(error)),
                }
            }),
        );
    }

    /// The thread's oldest send was answered. A pick made while the thread's
    /// sends were on their way is saved once the last of them is answered,
    /// so it never moves the revision a send was made against.
    fn finish_send(&mut self, engine: &Engine, target: &str, error: Option<McError>) {
        self.end_send(engine, target, error);
        self.settle_pick(engine, target);
    }

    fn end_send(&mut self, engine: &Engine, target: &str, error: Option<McError>) {
        if let Some(error) = error {
            // The sends queued behind it would reach the MC out of order, so
            // they stop too and come back with it.
            let unsent: Vec<Send> = kept::write(engine, |d| d.queues.remove(target))
                .map(Vec::from)
                .unwrap_or_default();
            if unanswered(&error) {
                // The MC may have the first: the thread's messages tell once
                // it is back, and the ones behind it come back with it or
                // without it.
                for queued in &unsent {
                    self.keep_unanswered(engine, &queued.message_id, Obj::new());
                }
                self.publish(engine);
                return;
            }
            if selection_stale(&error) {
                self.restore_stale(engine, target, unsent, &error.detail);
                return;
            }
            let plan_follow_up = unsent.first().is_some_and(|first| first.plan_follow_up);
            let mut prompts = Vec::new();
            let mut attachments = Vec::new();
            let mut excerpts = Vec::new();
            for queued in unsent {
                if !queued.prompt.is_empty() {
                    prompts.push(queued.prompt);
                }
                attachments.extend(queued.attachments);
                excerpts.extend(queued.excerpts);
                self.forget_unsent(engine, &queued.message_id);
            }
            let restored = prompts.join("\n\n");
            // Only into an untouched draft: newer typing is the user's, and
            // the toast gives the prompt back once the draft is empty.
            if restored.is_empty() || kept::draft(engine, target).is_empty() {
                // A plan's feedback says so, with a reason even when the MC
                // gave none.
                if plan_follow_up {
                    let reason = if error.message.is_empty() {
                        "Failed to send plan follow-up."
                    } else {
                        error.message.as_str()
                    };
                    toast_error(engine, "Plan follow-up not sent", reason);
                } else {
                    toast_error(engine, "Failed to send message", &error.message);
                }
                if !restored.is_empty() {
                    self.set_text_end(engine, target, &restored);
                }
            } else {
                self.offer_restore(
                    engine,
                    target,
                    "Failed to send message",
                    NEWER_DRAFT,
                    Prompt {
                        text: restored,
                        ..Prompt::default()
                    },
                );
            }
            kept::edit_draft(engine, target, |kept| {
                attachments.append(&mut kept.attachments);
                kept.attachments = attachments;
                excerpts.append(&mut kept.excerpts);
                kept.excerpts = excerpts;
            });
            kept::save(engine);
            self.publish(engine);
            return;
        }
        // A draft's first turn makes it a thread (a no-op for a thread the MC
        // already has).
        drafts::promote(engine, target);
        let next = kept::write(engine, |d| {
            let queue = d.queues.get_mut(target)?;
            let delivered = queue.pop_front()?.message_id;
            let more = !queue.is_empty();
            if !more {
                d.queues.remove(target);
            }
            // The sends behind it come after it in the thread.
            for unsent in &mut d.unsent {
                if unsent.target == target && !unsent.kept && unsent.after.is_some() {
                    unsent.after = Some(delivered.clone());
                }
            }
            d.delivered.insert(target.to_owned(), delivered.clone());
            Some((delivered, more))
        });
        let Some((delivered, more)) = next else {
            return;
        };
        self.forget_unsent(engine, &delivered);
        if more {
            self.send_next(engine, target);
        } else {
            // A mode change made behind the sends goes now.
            self.settle_modes(engine);
            self.publish(engine);
        }
    }

    /// The MC refused the message of a send whose choice was made against a
    /// selection the thread has since left (mode changes sent ahead of it in
    /// the same send may already have gone through): its prompts come back
    /// ahead of what was typed since, and the composer shows the thread's
    /// own, for the user to check.
    fn restore_stale(&mut self, engine: &Engine, target: &str, unsent: Vec<Send>, detail: &Json) {
        let mut prompts = Vec::new();
        let mut attachments = Vec::new();
        let mut excerpts = Vec::new();
        for queued in unsent {
            if !queued.prompt.is_empty() {
                prompts.push(queued.prompt);
            }
            attachments.extend(queued.attachments);
            excerpts.extend(queued.excerpts);
            self.forget_unsent(engine, &queued.message_id);
        }
        self.toast_stale(
            engine,
            detail,
            "Message not sent",
            "Check it and send again.",
        );
        let typed = kept::draft(engine, target);
        if !typed.is_empty() {
            prompts.push(typed.clone());
        }
        let restored = prompts.join("\n\n");
        // A pick made after the send went is the user's newer choice: it is
        // saved on its own (`save_pick`), judged against its own base. One a
        // queued send carried stays too while the thread runs it.
        let newer_pick =
            self.unsaved_picks.contains(target) || stand_on_refusal(engine, target, detail);
        kept::edit_draft(engine, target, |kept| {
            attachments.append(&mut kept.attachments);
            kept.attachments = attachments;
            excerpts.append(&mut kept.excerpts);
            kept.excerpts = excerpts;
            if !newer_pick {
                kept.drop_picks();
            }
        });
        if restored != typed {
            self.set_text_end(engine, target, &restored);
        }
        kept::save(engine);
        self.publish(engine);
    }

    /// Where a new thread starts. With more than one machine in the cluster
    /// the MC this shell is connected to chooses (`hal-c2.placeThread`): it
    /// answers the user's own pick while balancing is off or no machine has
    /// more room, else another machine and its checkout of the repository.
    /// The pick stands for a draft the user tied to its machine, and
    /// whenever the MC cannot be followed: it refuses, takes longer than
    /// [`PLACEMENT_WAIT_MS`], or names a project or machine this shell
    /// cannot reach. Balancing never holds a first message back. The MC
    /// is told each agent the first message runs on (`instances`), and
    /// chooses only a machine that can run them all.
    fn place(
        &mut self,
        engine: &Engine,
        environment_id: &str,
        project_id: &str,
        tied: bool,
        instances: &[&str],
        then: Placed,
    ) {
        let mut machines = store::with(engine, |s| s.environments());
        machines.sort();
        machines.dedup();
        if tied || machines.len() < 2 {
            then(
                self,
                engine,
                environment_id.to_owned(),
                project_id.to_owned(),
            );
            return;
        }
        let mut input = json!({"environmentId": environment_id, "projectId": project_id});
        let mut agents: Vec<&str> = Vec::new();
        for instance in instances {
            if !instance.is_empty() && !agents.contains(instance) {
                agents.push(instance);
            }
        }
        match agents.as_slice() {
            [] => {}
            [one] => input["instanceId"] = json!(one),
            // An older MC reads only `instanceId`.
            several => {
                input["instanceId"] = json!(several[0]);
                input["instanceIds"] = json!(several);
            }
        }
        // The MC's answer or the wait running out, whichever is first.
        let pending: Rc<RefCell<Option<Placed>>> = Rc::new(RefCell::new(Some(then)));
        let timer: Rc<Cell<Option<crate::schedule::Schedule>>> = Rc::new(Cell::new(None));
        let answer = {
            let (pending, timer) = (pending.clone(), timer.clone());
            let picked = (environment_id.to_owned(), project_id.to_owned());
            move |c: &mut Composer, engine: &Engine, result: Result<Json, McError>| {
                let Some(then) = pending.borrow_mut().take() else {
                    return;
                };
                crate::schedule::clear_cell(engine, &timer);
                let placed = result.unwrap_or(Json::Null);
                let on = placed["environmentId"]
                    .as_str()
                    .unwrap_or_default()
                    .to_owned();
                let into = placed["projectId"].as_str().unwrap_or_default().to_owned();
                let reachable = !on.is_empty()
                    && store::with(engine, |s| {
                        s.environment_online(&on) && s.project_row(&on, &into).is_some()
                    });
                if reachable {
                    then(c, engine, on, into);
                } else {
                    then(c, engine, picked.0, picked.1);
                }
            }
        };
        let answer = Rc::new(RefCell::new(Some(answer)));
        let replied = answer.clone();
        self.mc.call(
            &self.mc.environment(),
            "hal-c2.placeThread",
            input,
            back(&self.me, move |c, engine, result| {
                if let Some(answer) = replied.borrow_mut().take() {
                    answer(c, engine, result);
                }
            }),
        );
        let me = self.me.clone();
        let wait = std::time::Duration::from_millis(PLACEMENT_WAIT_MS.unsigned_abs().into());
        let owner = Some(Bridge::of(engine).object());
        timer.set(Some(crate::schedule::after(
            engine,
            "thread placement wait",
            owner,
            wait,
            move |engine| {
                let Some(answer) = answer.borrow_mut().take() else {
                    return;
                };
                later(&me, engine, move |c, e| {
                    answer(c, e, Err(McError::new("no answer")))
                });
            },
        )));
    }

    /// A new thread's first send: the thread is placed, its images stored,
    /// then it is launched with the message in the draft's checkout (or the
    /// one it was placed in). The draft empties as it is sent, as a
    /// follow-up's composer does, and gets its text and images back if the
    /// launch fails; once the MC confirms, the window shows the thread in
    /// its place. A background send leaves the window on the draft, emptied
    /// for another prompt.
    fn submit_draft(&mut self, engine: &Engine, draft_id: &str, payload: &Json) -> bool {
        let Some(draft) = drafts::draft(engine, draft_id) else {
            return true;
        };
        let background = string(payload, "intent") == "background";
        let text = draft.text.clone();
        let kept = kept::draft_of(engine, draft_id);
        let mut attachments = kept.attachments;
        let excerpts = kept.excerpts;
        if text.trim().is_empty() && attachments.is_empty() && excerpts.is_empty() {
            return true;
        }
        if let Some(problem) = carry_problem(&attachments, &excerpts) {
            toast_error(engine, "Message not sent", &problem);
            return true;
        }
        let model_selection = self.selection(engine, draft_id);
        let multiple = kept::read(engine, |d| {
            d.drafts
                .get(draft_id)
                .and_then(|k| k.multiple_models.clone())
        });
        // Refused before anything leaves: no workspace, no re-uploaded files.
        let chosen = multiple
            .as_deref()
            .unwrap_or(std::slice::from_ref(&model_selection));
        if chosen
            .iter()
            .any(|m| model::antigravity_unavailable(self.instance_of(m), m))
        {
            toast_error(
                engine,
                ANTIGRAVITY_UNAVAILABLE_TITLE,
                ANTIGRAVITY_UNAVAILABLE_BODY,
            );
            return true;
        }
        if stop_for_expired(engine, &text, &kept::draft_of(engine, draft_id)) {
            return true;
        }
        if self.launching.contains(draft_id) {
            return true;
        }
        let place = workspace::launch(engine, draft_id);
        // A draft whose project is gone (its machine left, or the project
        // went before the draft heard) keeps its prompt for another project.
        let project = format!("{}:{}", place.environment_id, place.project_id);
        if place.problem.is_empty() && store::with(engine, |s| s.project(&project).is_none()) {
            toast(
                engine,
                "warning",
                "Choose a project first",
                "This draft no longer points to an available project.",
            );
            return true;
        }
        if !place.problem.is_empty() {
            toast_error(engine, "Could not create thread", &place.problem);
            return true;
        }
        if !self.mc.is_ready()
            || !store::with(engine, |s| s.environment_online(&place.environment_id))
        {
            not_connected(engine);
            return true;
        }
        // A file sent to another machine before the draft moved goes up
        // again.
        let mut moved = false;
        for attachment in attachments.clone() {
            if !attachment.file
                || !attachment.upload.is_empty()
                || attachment.environment_id == place.environment_id
            {
                continue;
            }
            moved = true;
            self.upload_file(engine, &attachment.id, &place.environment_id);
        }
        if moved {
            attachments = kept::draft_of(engine, draft_id).attachments;
        }
        if self.files_block(engine, &attachments, "sending") {
            return true;
        }
        let trimmed = text.trim();
        let message_id = uuid();
        let first_name = attachments.first().map(|a| a.name.as_str()).unwrap_or("");
        let mut initial = object(json!({
            "messageId": message_id,
            "text": trimmed,
            "attachments": [],
        }));
        warn_of_expired(engine, &excerpts);
        text::with_excerpts(&mut initial, &excerpts);
        let mut input = object(json!({
            "commandId": uuid(),
            "creationSource": "web",
            "threadId": draft.thread_id,
            "projectId": place.project_id,
            "title": launch_title(trimmed, first_name),
            "generateTitle": true,
            "runtimeMode": self.runtime_mode_of(engine, draft_id),
            "interactionMode": self.interaction_mode_of(engine, draft_id),
            "workspaceStrategy": place.strategy,
            "initialMessage": initial,
        }));
        if !model_selection.is_empty() {
            input.insert(
                "modelSelection".into(),
                Json::Object(model_selection.clone()),
            );
        }
        self.remember_model(engine, &model_selection);
        let prompt = Prompt {
            text,
            attachments,
            excerpts,
        };

        if let Some(models) = multiple {
            if models_worktree(&place.strategy, false).is_none() {
                toast(
                    engine,
                    "warning",
                    "Choose models and a base branch",
                    MULTIPLE_NEED_GIT,
                );
                return true;
            }
            // Placed as one thread is: every model's thread starts on the
            // machine chosen, each a worktree off the same base.
            self.launching.insert(draft_id.to_owned());
            self.publish(engine);
            let has_files = prompt.attachments.iter().any(|a| a.file);
            let instances: Vec<String> = models
                .iter()
                .map(|m| field(m, "instanceId").to_owned())
                .collect();
            let instances: Vec<&str> = instances.iter().map(String::as_str).collect();
            let draft_id = draft_id.to_owned();
            let picked = place.clone();
            self.place(
                engine,
                &place.environment_id,
                &place.project_id,
                place.tied || has_files,
                &instances,
                Box::new(move |c, engine, environment_id, project_id| {
                    c.launching.remove(&draft_id);
                    let moved =
                        environment_id != picked.environment_id || project_id != picked.project_id;
                    let worktree = models_worktree(&picked.strategy, moved).unwrap_or(Json::Null);
                    let mut input = input;
                    input.insert("projectId".into(), json!(project_id));
                    c.submit_to_models(
                        engine,
                        &draft_id,
                        models,
                        input,
                        worktree,
                        &environment_id,
                        prompt,
                    );
                }),
            );
            return true;
        }
        // The prompt leaves the composer as a follow-up's does, and comes
        // back if the launch fails.
        let thread_id = draft.thread_id.clone();
        kept::write(engine, |d| {
            if let Some(kept) = d.drafts.get_mut(draft_id) {
                kept.attachments.clear();
                kept.excerpts.clear();
            }
            // Kept, before the draft lets go of it, until the MC answers the
            // launch.
            d.unsent.push(Unsent {
                target: draft_id.to_owned(),
                thread: format!("{}:{thread_id}", place.environment_id),
                message_id: message_id.clone(),
                after: None,
                prompt: prompt.text.clone(),
                attachments: prompt.attachments.clone(),
                excerpts: prompt.excerpts.clone(),
                ..Unsent::default()
            });
        });
        kept::save(engine);
        if background {
            // The thread is on its way; the draft takes the next prompt under
            // a new thread id, so the launched thread's row does not end it.
            drafts::renew(engine, draft_id);
        } else {
            self.launching.insert(draft_id.to_owned());
        }
        self.set_text_end(engine, draft_id, "");
        self.publish(engine);
        // Files already went to the machine the user picked, so the thread
        // starts there.
        let has_files = prompt.attachments.iter().any(|a| a.file);
        let job = Launching {
            draft_id: draft_id.to_owned(),
            thread_id,
            message_id,
            background,
            prompt,
        };
        let picked = place.clone();
        self.place(
            engine,
            &place.environment_id,
            &place.project_id,
            place.tied || has_files,
            &[field(&model_selection, "instanceId")],
            Box::new(move |c, engine, environment_id, project_id| {
                let mut input = input;
                if environment_id != picked.environment_id || project_id != picked.project_id {
                    input.insert("projectId".into(), json!(project_id));
                    // The branch this machine's checkout is on says nothing of
                    // another's; a new worktree's base is the repository's on
                    // either.
                    let mut strategy = picked.strategy.clone();
                    if field(&strategy, "type") == "root" {
                        strategy.remove("branch");
                    }
                    input.insert("workspaceStrategy".into(), Json::Object(strategy));
                }
                c.begin_launch(engine, job, environment_id, input);
            }),
        );
        true
    }

    /// The images go to the machine the thread starts on, then the thread
    /// does.
    fn begin_launch(
        &mut self,
        engine: &Engine,
        job: Launching,
        environment_id: String,
        mut input: Obj,
    ) {
        let thread = format!("{environment_id}:{}", job.thread_id);
        kept::write(engine, |d| {
            for unsent in &mut d.unsent {
                if unsent.message_id == job.message_id {
                    unsent.thread = thread.clone();
                }
            }
        });
        kept::save(engine);
        let files = file_records(&job.prompt.attachments);
        let mut message = as_object(input.get("initialMessage").unwrap_or(&Json::Null)).clone();
        if job.prompt.attachments.iter().all(|a| a.file) {
            if !files.is_empty() {
                message.insert("attachments".into(), Json::Array(files));
                input.insert("initialMessage".into(), Json::Object(message));
            }
            self.start_launch(job, environment_id, input);
            return;
        }
        let payload = json!({
            "threadId": job.thread_id,
            "messageId": message.get("messageId").cloned().unwrap_or(Json::Null),
            "attachments": image_records(&job.prompt.attachments),
        });
        self.mc.call(
            &environment_id.clone(),
            "assets.persistChatAttachments",
            payload,
            back(&self.me, move |c, engine, result| match result {
                Err(error) => {
                    c.forget_unsent(engine, &job.message_id);
                    c.launch_answered(engine, &job, String::new(), Some(error));
                }
                Ok(result) => {
                    message.insert("attachments".into(), stored(&result, &files));
                    input.insert("initialMessage".into(), Json::Object(message));
                    c.start_launch(job, environment_id, input);
                }
            }),
        );
    }

    fn start_launch(&mut self, job: Launching, environment_id: String, input: Obj) {
        self.mc.call(
            &environment_id.clone(),
            "orchestration.launchThread",
            Json::Object(input.clone()),
            back(&self.me, move |c, engine, result| {
                if let Err(error) = &result
                    && unanswered(error)
                {
                    // The thread may be there: the draft becomes it if so
                    // (drafts' reconcile), else it is asked for again.
                    c.keep_unanswered(engine, &job.message_id, input);
                    c.launching.remove(&job.draft_id);
                    c.publish(engine);
                    return;
                }
                c.forget_unsent(engine, &job.message_id);
                let mut thread_id = result
                    .as_ref()
                    .ok()
                    .and_then(|r| r["threadId"].as_str())
                    .unwrap_or_default()
                    .to_owned();
                if thread_id.is_empty() {
                    thread_id = field(&input, "threadId").to_owned();
                }
                let thread_key = format!("{environment_id}:{thread_id}");
                c.launch_answered(engine, &job, thread_key, result.err());
            }),
        );
    }

    fn launch_answered(
        &mut self,
        engine: &Engine,
        job: &Launching,
        thread_key: String,
        error: Option<McError>,
    ) {
        if job.background {
            self.launched_in_background(engine, job, thread_key, error);
        } else {
            self.launched(engine, job, &thread_key, error);
        }
    }

    /// The launch's answer: the draft becomes the thread, or gets its prompt
    /// back with a toast.
    fn launched(
        &mut self,
        engine: &Engine,
        job: &Launching,
        thread_key: &str,
        error: Option<McError>,
    ) {
        self.launching.remove(&job.draft_id);
        if let Some(error) = error {
            self.restore_launch(engine, &job.draft_id, &job.prompt);
            toast_error(engine, "Could not create thread", &error.message);
            self.publish(engine);
            return;
        }
        workspace::forget_draft(engine, &job.draft_id);
        drafts::promote_draft(engine, &job.draft_id, thread_key);
        kept::write(engine, |d| d.drafts.remove(&job.draft_id));
        kept::save(engine);
        self.publish(engine);
    }

    /// A failed launch's prompt back in its draft. Only into an empty one:
    /// newer typing is the user's.
    fn restore_launch(&mut self, engine: &Engine, draft_id: &str, prompt: &Prompt) -> bool {
        if drafts::draft(engine, draft_id).is_none()
            || !kept::draft(engine, draft_id).is_empty()
            || kept::draft_of(engine, draft_id).carries()
        {
            return false;
        }
        kept::edit_draft(engine, draft_id, |kept| {
            kept.attachments = prompt.attachments.clone();
            kept.excerpts = prompt.excerpts.clone();
        });
        // The draft keeps its text; the images and excerpts are the
        // composer's.
        kept::save(engine);
        self.set_text_end(engine, draft_id, &prompt.text);
        true
    }

    /// A background launch's answer: a toast that opens the new thread, or
    /// the prompt back in the draft (or, when the draft has a newer prompt,
    /// a toast that gives it back once the draft is empty).
    fn launched_in_background(
        &mut self,
        engine: &Engine,
        job: &Launching,
        thread_key: String,
        error: Option<McError>,
    ) {
        let Some(error) = error else {
            started(engine, "Started 1 thread in background", thread_key);
            // Nothing comes back into the draft now.
            drafts::reconcile(engine);
            return;
        };
        if self.restore_launch(engine, &job.draft_id, &job.prompt) {
            toast_error(
                engine,
                "A background prompt could not be sent",
                &error.message,
            );
            return;
        }
        let me = self.me.clone();
        let (draft_id, prompt) = (job.draft_id.clone(), job.prompt.clone());
        let restore = Action::new("Restore prompt", move |engine| {
            let (draft_id, prompt) = (draft_id.clone(), prompt.clone());
            later(&me, engine, move |c, engine| {
                kept::forget_gone_offers(engine);
                if !c.restore_launch(engine, &draft_id, &prompt) {
                    return;
                }
                controller::with::<Navigation, _>(engine, |n, e| n.open(e, Route::Draft(draft_id)));
            });
        });
        // While the toast offers the prompt back, the draft it goes to is
        // kept even once emptied (drafts::reconcile).
        if let Some(toast_id) = sticky_error(
            engine,
            "A background prompt could not be sent",
            NEWER_DRAFT,
            restore,
        ) {
            kept::offer(engine, &job.draft_id, toast_id);
        }
    }

    /// Send to multiple models: each gets a thread of its own, in a new
    /// worktree off the draft's branch, and the draft is ready for the next
    /// prompt. A thread that fails to start says so; if none starts the
    /// prompt comes back, then or, for launches a quit or drop left
    /// unanswered, once the shell shows none of their threads.
    #[allow(clippy::too_many_arguments)]
    fn submit_to_models(
        &mut self,
        engine: &Engine,
        draft_id: &str,
        models: Vec<Obj>,
        input: Obj,
        worktree: Json,
        environment_id: &str,
        prompt: Prompt,
    ) {
        kept::edit_draft(engine, draft_id, |kept| {
            kept.attachments.clear();
            kept.excerpts.clear();
        });
        drafts::renew(engine, draft_id);
        self.set_text_end(engine, draft_id, "");

        let images = image_records(&prompt.attachments);
        let files = file_records(&prompt.attachments);
        let batch = Rc::new(Batch {
            id: uuid(),
            draft_id: draft_id.to_owned(),
            pending: Cell::new(models.len()),
            started: Cell::new(0),
            unanswered: Cell::new(0),
            first: RefCell::new(String::new()),
            prompt,
        });
        for chosen in models {
            let mut launch = input.clone();
            let mut message =
                as_object(launch.get("initialMessage").unwrap_or(&Json::Null)).clone();
            let thread_id = uuid();
            let message_id = uuid();
            message.insert("messageId".into(), json!(message_id));
            message.insert("attachments".into(), Json::Array(files.clone()));
            launch.insert("commandId".into(), json!(uuid()));
            launch.insert("threadId".into(), json!(thread_id));
            let name = field(&chosen, "model").to_owned();
            launch.insert("modelSelection".into(), Json::Object(chosen));
            launch.insert("workspaceStrategy".into(), worktree.clone());
            launch.insert("initialMessage".into(), Json::Object(message.clone()));
            let thread_key = format!("{environment_id}:{thread_id}");
            // Kept until the MC answers this model's launch.
            kept::write(engine, |d| {
                d.unsent.push(Unsent {
                    target: draft_id.to_owned(),
                    thread: thread_key.clone(),
                    message_id: message_id.clone(),
                    after: None,
                    prompt: batch.prompt.text.clone(),
                    attachments: batch.prompt.attachments.clone(),
                    excerpts: batch.prompt.excerpts.clone(),
                    batch: batch.id.clone(),
                    ..Unsent::default()
                });
            });
            let one = ModelLaunch {
                batch: batch.clone(),
                name,
                thread_key,
                message_id: message_id.clone(),
                environment_id: environment_id.to_owned(),
            };
            if images.is_empty() {
                self.start_model(one, launch);
                continue;
            }
            let files = files.clone();
            self.mc.call(
                environment_id,
                "assets.persistChatAttachments",
                json!({"threadId": thread_id, "messageId": message_id, "attachments": images}),
                back(&self.me, move |c, engine, result| match result {
                    // No thread was launched, whatever became of the images.
                    Err(error) => c.settle_model(engine, &one, Some(error), false, Obj::new()),
                    Ok(result) => {
                        message.insert("attachments".into(), stored(&result, &files));
                        launch.insert("initialMessage".into(), Json::Object(message));
                        c.start_model(one, launch);
                    }
                }),
            );
        }
        kept::save(engine);
        self.publish(engine);
    }

    fn start_model(&mut self, one: ModelLaunch, launch: Obj) {
        let environment_id = one.environment_id.clone();
        self.mc.call(
            &environment_id,
            "orchestration.launchThread",
            Json::Object(launch.clone()),
            back(&self.me, move |c, engine, result| {
                let lost = matches!(&result, Err(error) if unanswered(error));
                c.settle_model(engine, &one, result.err(), lost, launch);
            }),
        );
    }

    fn settle_model(
        &mut self,
        engine: &Engine,
        one: &ModelLaunch,
        error: Option<McError>,
        lost: bool,
        launch: Obj,
    ) {
        let batch = &one.batch;
        if lost {
            self.keep_unanswered(engine, &one.message_id, launch);
            batch.unanswered.set(batch.unanswered.get() + 1);
        } else if let Some(error) = error {
            self.forget_unsent(engine, &one.message_id);
            toast_error(
                engine,
                &format!("Could not start a thread on {}", one.name),
                &error.message,
            );
        } else {
            // A thread has the prompt: none of the launches brings it back.
            let removed = kept::write(engine, |d| {
                let before = d.unsent.len();
                d.unsent.retain(|u| u.batch != batch.id);
                d.unsent.len() != before
            });
            if removed {
                kept::save(engine);
            }
            if batch.started.get() == 0 {
                *batch.first.borrow_mut() = one.thread_key.clone();
            }
            batch.started.set(batch.started.get() + 1);
        }
        batch.pending.set(batch.pending.get().saturating_sub(1));
        if batch.pending.get() > 0 {
            return;
        }
        let count = batch.started.get();
        if count > 0 {
            let title = if count == 1 {
                "Started 1 thread in background".to_owned()
            } else {
                format!("Started {count} threads in background")
            };
            started(engine, &title, batch.first.borrow().clone());
            return;
        }
        // Nothing started: the prompt goes back into an untouched draft,
        // unless a launch may have (reconcile_unsent).
        if batch.unanswered.get() > 0
            || drafts::draft(engine, &batch.draft_id).is_none()
            || !kept::draft(engine, &batch.draft_id).is_empty()
        {
            return;
        }
        kept::edit_draft(engine, &batch.draft_id, |kept| {
            kept.attachments = batch.prompt.attachments.clone();
            kept.excerpts = batch.prompt.excerpts.clone();
        });
        kept::save(engine);
        self.set_text_end(engine, &batch.draft_id, &batch.prompt.text);
    }

    /// A sticky toast that gives `prompt` back to `target` once its draft
    /// is empty, and shows it.
    fn offer_restore(
        &self,
        engine: &Engine,
        target: &str,
        title: &str,
        description: &str,
        prompt: Prompt,
    ) {
        let me = self.me.clone();
        let target = target.to_owned();
        let restore = Action::new("Restore prompt", move |engine| {
            let (target, prompt) = (target.clone(), prompt.clone());
            later(&me, engine, move |c, engine| {
                if !kept::draft(engine, &target).is_empty() {
                    return;
                }
                kept::edit_draft(engine, &target, |kept| {
                    let mut attachments = prompt.attachments;
                    attachments.append(&mut kept.attachments);
                    kept.attachments = attachments;
                    let mut excerpts = prompt.excerpts;
                    excerpts.append(&mut kept.excerpts);
                    kept.excerpts = excerpts;
                });
                c.set_text_end(engine, &target, &prompt.text);
                kept::save(engine);
                let route = if drafts::draft(engine, &target).is_some() {
                    Route::Draft(target)
                } else {
                    Route::Thread(target)
                };
                controller::with::<Navigation, _>(engine, |n, e| n.open(e, route));
            });
        });
        sticky_error(engine, title, description, restore);
    }

    fn forget_unsent(&self, engine: &Engine, message_id: &str) {
        let removed = kept::write(engine, |d| {
            let before = d.unsent.len();
            d.unsent.retain(|u| u.message_id != message_id);
            d.unsent.len() != before
        });
        if removed {
            kept::save(engine);
        }
    }

    /// A send whose answer a drop took: reconciled against the shell as it
    /// is after the drop; a launch is asked again (`launch`).
    fn keep_unanswered(&self, engine: &Engine, message_id: &str, launch: Obj) {
        let seen = store::with(engine, |s| s.snapshots());
        let found = kept::write(engine, |d| {
            let unsent = d.unsent.iter_mut().find(|u| u.message_id == message_id)?;
            unsent.kept = true;
            unsent.seen = seen;
            unsent.launch = launch;
            Some(())
        });
        if found.is_some() {
            kept::save(engine);
        }
    }

    /// The MC may have taken the launch and not made its thread yet: asked
    /// again under its command id, it answers once, and only a refusal
    /// brings the prompt back (reconcile_unsent).
    fn retry_launch(&mut self, message_id: &str, engine: &Engine) {
        let found = kept::write(engine, |d| {
            let unsent = d.unsent.iter_mut().find(|u| u.message_id == message_id)?;
            unsent.kept = false;
            Some((std::mem::take(&mut unsent.launch), unsent.thread.clone()))
        });
        let Some((launch, thread)) = found else {
            return;
        };
        let environment_id = thread.split(':').next().unwrap_or_default().to_owned();
        let id = message_id.to_owned();
        self.mc.call(
            &environment_id,
            "orchestration.launchThread",
            Json::Object(launch.clone()),
            back(&self.me, move |c, engine, result| {
                if let Err(error) = &result
                    && unanswered(error)
                {
                    c.keep_unanswered(engine, &id, launch);
                    return;
                }
                let found = kept::write(engine, |d| {
                    let index = d.unsent.iter().position(|u| u.message_id == id)?;
                    if result.is_err() {
                        d.unsent[index].kept = true;
                    } else {
                        // A thread has the prompt, the draft becomes it
                        // (drafts' reconcile).
                        let batch = d.unsent[index].batch.clone();
                        d.unsent.retain(|u| {
                            u.message_id != id && (batch.is_empty() || u.batch != batch)
                        });
                    }
                    Some(())
                });
                if found.is_none() {
                    return;
                }
                kept::save(engine);
                c.reconcile_unsent(engine);
            }),
        );
    }

    /// The thread's newest user message ahead of the sends still on their
    /// way to it, once its messages are known.
    fn newest_before(&self, engine: &Engine, thread: &str) -> Option<String> {
        let (pending, delivered) = kept::read(engine, |d| {
            let pending: HashSet<String> = d
                .unsent
                .iter()
                .filter(|u| u.target == thread)
                .map(|u| u.message_id.clone())
                .collect();
            (
                pending,
                d.delivered.get(thread).cloned().unwrap_or_default(),
            )
        });
        self.timeline
            .and_then(|obj| {
                TimelineModel::read(engine, obj, |t| {
                    if t.thread_key() != thread || t.status() != "live" {
                        return None;
                    }
                    let messages = t.entities("message");
                    if !delivered.is_empty() && !messages.contains_key(&delivered) {
                        return Some(delivered);
                    }
                    Some(newest_user_message(messages, &pending))
                })
            })
            .flatten()
    }

    /// A kept send's fate shows once the thread's messages do: one the MC
    /// got is there and is dropped; one behind a newer user message
    /// (another device's, or this one's after the restart) is dropped too,
    /// as the user moved on. The rest come back to the draft: into it when
    /// it is empty, else behind a toast that restores them once it is. A new
    /// thread's first send waits for the shell to know whether the thread
    /// exists.
    pub(super) fn reconcile_unsent(&mut self, engine: &Engine) {
        let timeline = self.timeline.and_then(|obj| {
            TimelineModel::read(engine, obj, |t| {
                (t.thread_key().to_owned(), t.status() == "live")
            })
        });
        // A send made before its thread's messages were known measures from
        // when they are, so a newer message from elsewhere still drops it.
        if let Some((key, _)) = &timeline {
            let unmeasured = |u: &Unsent| !u.kept && u.after.is_none() && u.target == *key;
            if kept::read(engine, |d| d.unsent.iter().any(unmeasured))
                && let Some(newest) = self.newest_before(engine, key)
            {
                kept::write(engine, |d| {
                    for unsent in d.unsent.iter_mut().filter(|u| unmeasured(u)) {
                        unsent.after = Some(newest.clone());
                    }
                });
                kept::save(engine);
            }
        }
        let unsent: Vec<Unsent> = kept::read(engine, |d| {
            if d.unsent.iter().any(|u| u.kept) {
                d.unsent.clone()
            } else {
                Vec::new()
            }
        });
        if !self.active || unsent.is_empty() {
            return;
        }
        let (key, live) = timeline.unwrap_or_default();
        let messages: BTreeMap<String, Obj> = if live {
            self.read_timeline(engine, |t| t.entities("message").clone())
        } else {
            BTreeMap::new()
        };
        let mine: HashSet<String> = unsent
            .iter()
            .filter(|u| u.kept)
            .map(|u| u.message_id.clone())
            .collect();
        let newest = if live {
            newest_user_message(&messages, &mine)
        } else {
            String::new()
        };
        // Where each send's thread is now, whether the shell lists it, and
        // whether its machine is heard from.
        struct Seen {
            key: String,
            exists: bool,
            online: bool,
        }
        let (snapshots, seen): (u64, Vec<Seen>) = store::with(engine, |s| {
            let synchronized = s.synchronized();
            let seen = unsent
                .iter()
                .map(|u| {
                    let key = s.located(&u.thread);
                    let environment = key.split(':').next().unwrap_or_default();
                    Seen {
                        exists: s.thread(&key).is_some(),
                        online: synchronized && s.environment_online(environment),
                        key,
                    }
                })
                .collect();
            (s.snapshots(), seen)
        });
        // The sends to several models that started a thread, or have come
        // back; and those with a launch still to be answered, which may yet
        // start one.
        let mut started: HashSet<String> = HashSet::new();
        let mut waiting: HashSet<String> = HashSet::new();
        for (u, seen) in unsent.iter().zip(&seen) {
            if u.batch.is_empty() {
                continue;
            }
            if u.kept && seen.exists {
                started.insert(u.batch.clone());
            }
            if !u.kept || (!u.launch.is_empty() && !seen.exists) {
                waiting.insert(u.batch.clone());
            }
        }
        // What each target gets back, in the order the targets were sent to.
        let mut targets: Vec<String> = Vec::new();
        let mut restores: HashMap<String, Vec<&Unsent>> = HashMap::new();
        let mut settled: HashSet<String> = HashSet::new();
        let mut retries: Vec<String> = Vec::new();
        for (u, seen) in unsent.iter().zip(&seen) {
            // One whose answer a drop took waits for the shell as it is after
            // the drop.
            if !u.kept || snapshots <= u.seen {
                continue;
            }
            let mut into = String::new();
            if u.target != u.thread {
                // A launch: the thread it made, or the draft it came from.
                if !seen.online {
                    continue;
                }
                if !seen.exists && !u.launch.is_empty() {
                    retries.push(u.message_id.clone());
                    continue;
                }
                if !seen.exists && waiting.contains(&u.batch) && !started.contains(&u.batch) {
                    continue;
                }
                if !seen.exists
                    && drafts::draft(engine, &u.target).is_some()
                    && !started.contains(&u.batch)
                {
                    into = u.target.clone();
                }
                if !u.batch.is_empty() {
                    started.insert(u.batch.clone());
                }
            } else if seen.online && !seen.exists {
                // The thread is gone.
            } else if !live || key != seen.key {
                continue;
            } else if !messages.contains_key(&u.message_id)
                && u.after.as_ref().is_none_or(|after| *after == newest)
            {
                into = seen.key.clone();
            }
            settled.insert(u.message_id.clone());
            if into.is_empty() {
                continue;
            }
            if !restores.contains_key(&into) {
                targets.push(into.clone());
            }
            restores.entry(into).or_default().push(u);
        }
        for message_id in &retries {
            self.retry_launch(message_id, engine);
        }
        if settled.is_empty() {
            return;
        }
        kept::write(engine, |d| {
            d.unsent.retain(|u| !settled.contains(&u.message_id))
        });
        for target in &targets {
            let mut prompt = Prompt::default();
            let mut prompts = Vec::new();
            for u in restores.get(target).into_iter().flatten() {
                if !u.prompt.is_empty() {
                    prompts.push(u.prompt.clone());
                }
                prompt.attachments.extend(u.attachments.iter().cloned());
                prompt.excerpts.extend(u.excerpts.iter().cloned());
            }
            prompt.text = prompts.join("\n\n");
            let empty =
                kept::draft(engine, target).is_empty() && !kept::draft_of(engine, target).carries();
            if empty {
                kept::edit_draft(engine, target, |kept| {
                    kept.attachments = prompt.attachments;
                    kept.excerpts = prompt.excerpts;
                });
                self.set_text_end(engine, target, &prompt.text);
            } else {
                self.offer_restore(
                    engine,
                    target,
                    "A prompt was not sent",
                    "HAL-C2 closed before it was sent. Your newer draft is unchanged. Restore the prompt when this composer is empty.",
                    prompt,
                );
            }
        }
        kept::save(engine);
        self.publish(engine);
    }
}

/// The thread's model, runtime or interaction mode changed after the choice
/// the send carries was made: the MC took none of it.
fn selection_stale(error: &McError) -> bool {
    error.detail["code"] == "selection-stale"
}

/// The send's choice at `index` made against `base`.
fn rebase(send: &mut Send, index: usize, base: i64) {
    send.commands[index].insert("selectionBase".into(), json!(base));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn excerpt(text: &str) -> Excerpt {
        Excerpt {
            text: text.into(),
            ..Excerpt::default()
        }
    }

    fn citation(text: &str) -> Excerpt {
        Excerpt {
            citation: object(json!({"quote": text})),
            ..Excerpt::default()
        }
    }

    #[test]
    fn carry_problem_caps_attachments_at_100() {
        let hundred = vec![Attachment::default(); MAX_ATTACHMENTS];
        assert_eq!(carry_problem(&hundred, &[]), None);

        let too_many = vec![Attachment::default(); MAX_ATTACHMENTS + 1];
        assert_eq!(
            carry_problem(&too_many, &[]),
            Some("Remove attachments until there are at most 100.".into())
        );
    }

    #[test]
    fn carry_problem_caps_non_citation_non_blank_contexts_at_200() {
        let mut excerpts: Vec<Excerpt> = (0..MAX_CONTEXT_RECORDS)
            .map(|i| excerpt(&format!("line {i}")))
            .collect();
        // Citations and blank excerpts do not count toward the 200-record cap.
        excerpts.push(citation("quoted assistant text"));
        excerpts.push(excerpt("   \n\t  "));
        assert_eq!(carry_problem(&[], &excerpts), None);

        excerpts.push(excerpt("one too many"));
        assert_eq!(
            carry_problem(&[], &excerpts),
            Some("Remove context items until there are at most 200.".into())
        );
    }

    #[test]
    fn carry_problem_caps_context_at_16m_chars_of_json() {
        // Excerpts within their own limit, whose quotes JSON writes as two.
        let mut full = vec![excerpt(&"\"".repeat(MAX_TERMINAL_TEXT)); 125];
        assert_eq!(carry_problem(&[], &full), None);

        full.push(excerpt("x"));
        assert_eq!(
            carry_problem(&[], &full),
            Some(
                "This draft has too much context to send. Remove some context items and try again."
                    .into()
            )
        );
    }

    #[test]
    fn carry_problem_names_an_excerpt_too_long_to_send() {
        // As a draft kept from before excerpts were cut may hold; an emoji is
        // two characters.
        let at_limit = excerpt(&"😀".repeat(MAX_TERMINAL_TEXT / 2));
        assert_eq!(carry_problem(&[], &[at_limit]), None);

        let over = Excerpt {
            terminal_label: "Terminal 2".into(),
            ..excerpt(&format!("x{}", "😀".repeat(MAX_TERMINAL_TEXT / 2)))
        };
        assert_eq!(
            carry_problem(&[], &[excerpt("fine"), over]),
            Some(
                "The excerpt from Terminal 2 is longer than the 64,000 characters a message can \
                 carry. Remove it and add fewer lines."
                    .into()
            )
        );
    }

    #[test]
    fn carry_problem_reports_attachments_before_context() {
        let too_many_attachments = vec![Attachment::default(); MAX_ATTACHMENTS + 1];
        let too_many_contexts: Vec<Excerpt> =
            (0..=MAX_CONTEXT_RECORDS).map(|_| excerpt("x")).collect();
        assert_eq!(
            carry_problem(&too_many_attachments, &too_many_contexts),
            Some("Remove attachments until there are at most 100.".into())
        );
    }
}
