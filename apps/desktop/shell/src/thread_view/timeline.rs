//! One thread's timeline (desktop-qt's TimelineModel): the MC's `stream`
//! shape folded into its entities and projected into rows, as
//! apps/tui/src/timeline.ts does.
//!
//! Rows are messages, groups of consecutive tool calls (the latest shown,
//! the rest behind "+N previous tool calls"), folds of settled turns
//! ("Worked for 2m"), plan cards, subagents, errors and context markers.
//! Each row keeps its id across updates. Streamed text and output only
//! touch the row that shows the item ([`Out::DataChanged`]); new items,
//! visibility and run changes derive the row list again and apply it as
//! removes, inserts and moves.
//!
//! The timeline owns where its copy of the thread stands ([`Cursor`]): the
//! MC log it follows, the offset it reflects and the window it holds. A
//! thread opens as its newest turns ([`WINDOW_ITEMS`]); `load_earlier`
//! adds the ones before. Every frame leaves the copy whole as of its
//! offset, and what changed goes to the [`ThreadCache`] with that offset,
//! so a thread opened again is restored and sent only what it lacks.
//!
//! This is the model without Qt or Ljós: what it would signal goes to
//! [`Timeline::take_out`], in order. `timeline_model` is the QML object
//! over it.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::rc::Rc;
use std::sync::LazyLock;

use chrono::{DateTime, Utc};
use regex::Regex;
use serde_json::json;

use super::cache::{self, Cursor, ThreadCache};
use super::command_label;
use super::file_render::{extension_of, grouped};
use super::summary::{self, Obj, as_object, flag, object, text};
use super::time::{self, Clock};
use crate::composer_model;
use crate::controllers::composer::text::data_size;
use crate::json::Json;

/// Calls shown per collapsed work group.
pub const VISIBLE_WORK_ENTRIES: usize = 1;
/// The turn items a thread opens with, and that each load of earlier turns
/// adds; the MC rounds both up to whole runs.
pub const WINDOW_ITEMS: i64 = 200;
/// How long changes wait for more before they go to the cache.
pub const FLUSH_DELAY_MS: i32 = 500;

/// The entity kinds the timeline reads; the stream's others (nodes, ...)
/// are left out. Plans, the user's messages and provider sessions (what
/// their turns can do: steering) are kept for the composer (turnChanged),
/// checkpoints for the diff panel
/// (checkpointsChanged) and a reply's revert (checkpointOf), subagents for
/// the Agents tab (agentsChanged); they draw no rows.
pub const KINDS: [&str; 10] = [
    "turn-item",
    "run",
    "run-attempt",
    "runtime-request",
    "plan",
    "message",
    "checkpoint",
    "subagent",
    "provider-thread",
    "provider-session",
];
/// The kinds a window bounds (HalC2.Streams.View): the client holds those
/// of the runs from its floor on. The rest are held whole.
const WINDOWED: [&str; 2] = ["turn-item", "message"];
/// Turn items the composer's turn state reads (requests).
const TURN_ITEMS: [&str; 4] = [
    "approval_request",
    "user_input_request",
    // A Stop in progress (thread_notice's run_stop::present).
    "run_interrupt_request",
    "run_interrupt_result",
];
/// Turn item fields that move, regroup or refold rows. Anything else
/// (text, output, status) only redraws the row showing the item.
const STRUCTURAL: [&str; 6] = [
    "type",
    "runId",
    "ordinal",
    "streaming",
    "inputIntent",
    "nodeId",
];
/// The fields of a member's subagent a subagents group draws: avatars,
/// statuses and span.
const GROUP_MEMBER_FIELDS: [&str; 4] = ["title", "status", "startedAt", "completedAt"];
const SETTLED: [&str; 4] = ["completed", "failed", "interrupted", "cancelled"];
const RUNNING: [&str; 4] = ["preparing", "starting", "running", "waiting"];

static NONE: LazyLock<Obj> = LazyLock::new(Obj::new);
static NO_ENTITIES: LazyLock<BTreeMap<String, Obj>> = LazyLock::new(BTreeMap::new);

/// A row's roles, as QML names them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Role {
    Id,
    /// message, work, fold, plan, subagent, error or marker
    Kind,
    /// A message's: user or assistant.
    Author,
    /// A message's text, a plan's markdown under its title, an error's
    /// message, a marker's or subagent's detail.
    Text,
    Streaming,
    /// A fold's, plan's, marker's or subagent's heading.
    Title,
    Status,
    /// What the row's status reads as ("Working", "Failed", ...).
    StatusLabel,
    /// The key of a subagent's state in the QML's AgentState.
    AgentState,
    /// How a user message reached the agent, when not as a new turn.
    Marker,
    /// A work group's calls on screen: [{id, type, label, detail, command,
    /// status, statusLabel, exitCode, path, icon, time}].
    Entries,
    /// A work group's calls behind "+N previous tool calls", a fold's rows.
    HiddenCount,
    Expanded,
    /// The files an assistant reply's turn changed: [{path, additions,
    /// deletions}]. Only the first of them when it changed very many.
    Files,
    /// How many files that turn changed and their lines, counting the ones
    /// `Files` leaves out: {count, additions, deletions}.
    FilesTotal,
    /// When the row happened, in the device's timestampFormat.
    Time,
    /// The lucide icon of a marker, error or subagent row.
    Icon,
    /// A user message's inputIntent.
    Intent,
    /// Who sent a user message when not the user.
    Attribution,
    /// Whether an assistant reply carries its time and actions.
    Meta,
    /// What a settled turn's group of calls did, in a sentence.
    Summary,
    /// Whether a call the group's summary counts failed.
    SummaryFailed,
    /// The id of the thread a row leads to.
    Thread,
    /// The model a subagent runs on.
    Model,
    /// The first pull (or merge) request address a message mentions.
    PullRequestUrl,
    /// An assistant reply's message.
    MessageId,
    /// A user message's images: [{id, name, url}].
    Attachments,
    /// A user message's other attachments, listed by name: [{id, name,
    /// detail}]. `detail` is a file's kind and size ("PDF · 2.0 MiB"), empty
    /// for a kind this client does not know.
    SentFiles,
    /// Whether an error row is a wait rather than a failure.
    Warning,
    /// A long plan's first lines, until it is opened.
    Preview,
    /// What a marker or created-thread card offers ("Open chat").
    Action,
    /// "Inherited" or "Synthetic", for work not this thread's agent's.
    Visibility,
    /// Where inherited work came from ("From Cart work").
    Source,
    /// A handoff's ends: [{side, provider, model, tooltip}].
    Handoff,
    /// A subagent group's first members: [{title, status}].
    Avatars,
    /// How many members a group has past its avatars.
    More,
    /// A group's span, from first launch to last finish.
    Span,
    /// The scheduled task a message came from.
    ScheduledTask,
    /// The run a work group's plugin notice offers to stop, folded or not.
    StopRun,
    /// The model that answered a settled turn, on its last reply, when the
    /// provider reported one other than the pick (an alias's version).
    ServedModel,
}

impl Role {
    pub const ALL: [Role; 40] = [
        Role::Id,
        Role::Kind,
        Role::Author,
        Role::Text,
        Role::Streaming,
        Role::Title,
        Role::Status,
        Role::StatusLabel,
        Role::AgentState,
        Role::Marker,
        Role::Entries,
        Role::HiddenCount,
        Role::Expanded,
        Role::Files,
        Role::FilesTotal,
        Role::Time,
        Role::Icon,
        Role::Intent,
        Role::Attribution,
        Role::Meta,
        Role::Summary,
        Role::SummaryFailed,
        Role::Thread,
        Role::Model,
        Role::PullRequestUrl,
        Role::MessageId,
        Role::Attachments,
        Role::SentFiles,
        Role::Warning,
        Role::Preview,
        Role::Action,
        Role::Visibility,
        Role::Source,
        Role::Handoff,
        Role::Avatars,
        Role::More,
        Role::Span,
        Role::ScheduledTask,
        Role::StopRun,
        Role::ServedModel,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Role::Id => "rowId",
            Role::Kind => "kind",
            Role::Author => "author",
            Role::Text => "text",
            Role::Streaming => "streaming",
            Role::Title => "title",
            Role::Status => "status",
            Role::StatusLabel => "statusLabel",
            Role::AgentState => "agentState",
            Role::Marker => "marker",
            Role::Entries => "entries",
            Role::HiddenCount => "hiddenCount",
            Role::Expanded => "expanded",
            Role::Files => "files",
            Role::FilesTotal => "filesTotal",
            Role::Time => "time",
            Role::Icon => "icon",
            Role::Intent => "intent",
            Role::Attribution => "attribution",
            Role::Meta => "meta",
            Role::Summary => "summary",
            Role::SummaryFailed => "summaryFailed",
            Role::Thread => "thread",
            Role::Model => "agentModel",
            Role::PullRequestUrl => "pullRequestUrl",
            Role::MessageId => "messageId",
            Role::Attachments => "attachments",
            Role::SentFiles => "sentFiles",
            Role::Warning => "warning",
            Role::Preview => "preview",
            Role::Action => "action",
            Role::Visibility => "visibility",
            Role::Source => "source",
            Role::Handoff => "handoff",
            Role::Avatars => "avatars",
            Role::More => "more",
            Role::Span => "span",
            Role::ScheduledTask => "scheduledTask",
            Role::StopRun => "stopRun",
            Role::ServedModel => "servedModel",
        }
    }

    pub fn from_name(name: &str) -> Option<Role> {
        Role::ALL.into_iter().find(|r| r.name() == name)
    }
}

/// What the timeline tells its views and its owner, in order: desktop-qt's
/// row signals and the model's own.
#[derive(Clone, Debug, PartialEq)]
pub enum Out {
    /// The `count` rows from `first` went.
    Removed {
        first: usize,
        count: usize,
    },
    /// Rows with these ids now start at `first`.
    Inserted {
        first: usize,
        ids: Vec<String>,
    },
    /// The row at `from` is now at `to` (`to < from`).
    Moved {
        from: usize,
        to: usize,
    },
    /// Rows `first..=last` read differently in `roles` (none: any).
    DataChanged {
        first: usize,
        last: usize,
        roles: Vec<Role>,
    },
    CountChanged,
    StatusChanged,
    /// `working_since` or `compacting` changed.
    WorkingChanged,
    PhoneChanged,
    /// After a snapshot, or events that touched runs, requests, plans or
    /// the request, stop and user message items: what `entities()` gives the
    /// composer.
    TurnChanged,
    /// After a snapshot, or events that touched checkpoints.
    CheckpointsChanged,
    /// After a snapshot, or events that touched subagents, runs or
    /// commands starting and settling.
    AgentsChanged,
    /// After a snapshot, or a command or file change starting or settling.
    WorkspaceChanged,
    /// After a snapshot, or events that touched provider threads.
    ContextChanged,
    /// After the time format changed: stamps read differently.
    TimesChanged,
    EarlierChanged,
    /// An image on screen has no address yet (`load_attachment`).
    AttachmentWanted(String),
    /// The MC signed an image's address (`set_attachment_url`), "" when it
    /// had none: the large image viewer follows it.
    AttachmentSigned {
        id: String,
        url: String,
    },
    /// `load_earlier`: the runs before the window holding this many turn
    /// items are wanted.
    EarlierWanted(i64),
    /// Start (true) or stop the flush timer: `flush` once it fires, after
    /// [`FLUSH_DELAY_MS`].
    FlushTimer(bool),
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Row {
    id: String,
    kind: &'static str,
    /// The turn items it shows, oldest first: a message's one, a group's
    /// calls.
    items: Vec<String>,
    /// A reply's: the checkpoint item whose files it lists.
    checkpoint: String,
    /// A fold's.
    label: String,
    hidden: usize,
    expanded: bool,
    /// A fold's: when its turn started.
    at: Option<DateTime<Utc>>,
    /// A reply's: whether it is its settled turn's last.
    meta: bool,
    /// A meta reply's: the model that answered, when it says more than the
    /// pick ([`served_model`]).
    served: String,
    /// A work group's: its turn settled and it has several calls, so it
    /// collapses into its summary.
    summarized: bool,
    /// A work group's: its run was stopped here, so it starts open.
    starts_open: bool,
    /// A work group's: its turn is still running, so its latest call reads
    /// as the live "Ran git".
    live: bool,
    /// A synthetic row's item (the fork's marker, a turn's created
    /// resources): an item of no turn item of its own.
    item: Option<Obj>,
}

/// An image's signed address; no `expires_at` while it is asked for.
#[derive(Clone, Debug, Default)]
struct AttachmentUrl {
    url: String,
    expires_at: Option<DateTime<Utc>>,
}

type Entities = BTreeMap<String, BTreeMap<String, Obj>>;

/// The fields an item's stream appends to.
const STREAMED: [&str; 5] = ["text", "output", "markdown", "progress", "summary"];

/// Whether `now` is `was` with text appended to some of its streamed
/// fields, as an item's stream leaves it (the first append makes the
/// field); any other field that changed (a title that was empty) restates
/// it, as a set does.
fn only_appended(was: &Obj, now: &Obj) -> bool {
    was.keys().all(|key| now.contains_key(key))
        && now.iter().all(|(key, value)| match (was.get(key), value) {
            (None | Some(Json::String(_)), Json::String(after))
                if STREAMED.contains(&key.as_str()) =>
            {
                let before = was.get(key).and_then(Json::as_str).unwrap_or_default();
                after.starts_with(before)
            }
            (Some(before), after) => before == after,
            (None, _) => false,
        })
}

/// The model a run's provider reported answering on (its `appliedModel`),
/// when that says more than the pick: the version an alias such as `opus`
/// runs, what `auto` chose, or another model. Empty when it reported none or
/// the same model, dated or suffixed (`[1m]`), as the MC's `AppliedModel`
/// reads them. Shown without its suffix.
pub(crate) fn served_model(run: &Obj) -> String {
    let applied = text(run, "appliedModel").trim();
    let picked = text(object(run, "modelSelection"), "model");
    if applied.is_empty() || plain_model(applied) == plain_model(picked) {
        return String::new();
    }
    unsuffixed(applied).to_owned()
}

/// A model name without its `[...]` suffix.
fn unsuffixed(name: &str) -> &str {
    match name.strip_suffix(']').and_then(|rest| rest.rfind('[')) {
        Some(at) => name[..at].trim_end(),
        None => name,
    }
}

/// A model name without its case, its `[...]` suffix or its release date
/// (`-20251001`).
fn plain_model(name: &str) -> String {
    let name = unsuffixed(name.trim()).to_lowercase();
    let bytes = name.as_bytes();
    let dated = bytes.len() > 9
        && bytes[bytes.len() - 8..].iter().all(u8::is_ascii_digit)
        && matches!(bytes[bytes.len() - 9], b'-' | b'@');
    if dated {
        name[..name.len() - 9].to_owned()
    } else {
        name
    }
}

/// Names another thread of this one's environment by id; empty when it is
/// not known.
pub type ThreadTitles = Rc<dyn Fn(&str) -> String>;
/// A thread's row by id; empty when it is not known.
pub type ThreadRow = Rc<dyn Fn(&str) -> Obj>;
/// The environment's providers (config entries).
pub type Providers = Rc<dyn Fn() -> Vec<Obj>>;
/// Where the thread works (its worktree, else its project's root); empty
/// when it is not known.
pub type WorkspaceRoot = Rc<dyn Fn() -> String>;

/// One thread's timeline. See the module.
pub struct Timeline {
    thread_key: String,
    status: String,
    problem: String,
    entities: Entities,
    /// A snapshot arriving in parts.
    incoming: Entities,
    /// Turn item ids by (ordinal, id).
    order: Vec<String>,
    rows: Vec<Row>,
    row_of_item: HashMap<String, usize>,
    /// The turn items of the events being applied that changed in more
    /// than streamed text.
    reshaped: HashSet<String>,
    /// The turn items of the events being applied that changed in more
    /// than appended fields (a subagent's progress streams in one).
    restated: HashSet<String>,
    /// Run ids.
    expanded_folds: HashSet<String>,
    /// Work groups the user toggled, by row id: open ones, or closed ones
    /// of a run stopped here (`Row::starts_open`).
    expanded_groups: HashSet<String>,
    /// Subagent groups ("subagents:<providerTurnId>") the user opened.
    open_subagent_groups: HashSet<String>,
    /// A thread's row by id, from the store.
    thread_row: Option<ThreadRow>,
    /// The environment's providers, for a handoff's ends.
    providers: Option<Providers>,
    /// A project's title by id, for where a subagent works.
    project_title: Option<ThreadTitles>,
    kept_open: HashSet<String>,
    attachment_urls: HashMap<String, AttachmentUrl>,
    working_since: Option<DateTime<Utc>>,
    compacting: bool,
    turn_touched: bool,
    checkpoints_touched: bool,
    agents_touched: bool,
    workspace_touched: bool,
    context_touched: bool,
    /// The subagents the events being applied touch, each as it was before
    /// them.
    agent_models: HashMap<String, Obj>,
    clock: Clock,
    thread_titles: Option<ThreadTitles>,
    /// `fork_shown` as last drawn.
    fork_shown: String,
    /// Phone mode: enables hold-to-copy, the Thinking live row, and hides
    /// workspace preparation, delegations with a subagent card, and calls
    /// that never reported an end in settled turns unless still running in
    /// the background.
    phone: bool,
    /// Task ids of `pendingBackgroundTasks` on this thread's row.
    background_work: HashSet<String>,
    workspace_root: Option<WorkspaceRoot>,
    timestamp_format: String,
    cursor: Cursor,
    /// Between a `sub` frame and the `live` that answers it.
    catching_up: bool,
    /// `events` frames of a catch-up whose last part has not come: its
    /// parts only make sense together, so none is applied before it.
    catch_up: Vec<Vec<Json>>,
    /// The rows of a page whose last part has not come.
    page: Vec<Vec<Json>>,
    loading_earlier: bool,
    cache: Option<Rc<dyn ThreadCache>>,
    /// What the cache has not been handed: entities by (kind, id),
    /// everything after a snapshot, or the cursor alone.
    dirty: BTreeSet<(String, String)>,
    dirty_all: bool,
    cursor_dirty: bool,
    flush_armed: bool,
    out: Vec<Out>,
}

impl std::fmt::Debug for Timeline {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Timeline")
            .field("thread_key", &self.thread_key)
            .field("status", &self.status)
            .field("rows", &self.rows.len())
            .field("cursor", &self.cursor)
            .finish_non_exhaustive()
    }
}

// --- Reading entities ---------------------------------------------------------------

/// A token count as the web's composer wrote it: 940, 8.5k, 144k, 1.2m.
/// Counts just under a million round up to a million, not "1000k".
fn tokens(value: f64) -> String {
    fn trimmed(v: f64) -> String {
        let mut text = format!("{v:.1}");
        if text.ends_with(".0") {
            text.truncate(text.len() - 2);
        }
        text
    }
    if value < 1000.0 {
        return format!("{}", value.round() as i64);
    }
    if value < 10000.0 {
        return format!("{}k", trimmed(value / 1000.0));
    }
    if value < 999500.0 {
        return format!("{}k", (value / 1000.0).round() as i64);
    }
    format!("{}m", trimmed(value / 1000000.0))
}

/// A number field, or 0 (QJsonValue::toDouble).
fn number(obj: &Obj, field: &str) -> f64 {
    obj.get(field).and_then(Json::as_f64).unwrap_or(0.0)
}

fn is_number(value: Option<&Json>) -> bool {
    matches!(value, Some(Json::Number(_)))
}

/// A whole number field, or 0 (QJsonValue::toInt).
fn int(obj: &Obj, field: &str) -> i64 {
    match obj.get(field) {
        Some(Json::Number(n)) => n.as_i64().unwrap_or_else(|| {
            let f = n.as_f64().unwrap_or(0.0);
            if f.fract() == 0.0 && f.abs() < i32::MAX as f64 {
                f as i64
            } else {
                0
            }
        }),
        _ => 0,
    }
}

fn array<'a>(obj: &'a Obj, field: &str) -> &'a [Json] {
    obj.get(field)
        .and_then(Json::as_array)
        .map_or(&[], Vec::as_slice)
}

/// A frame field as an offset: a number, else none.
fn offset_of(frame: &Obj, field: &str) -> Option<i64> {
    frame.get(field).and_then(Json::as_f64).map(|v| v as i64)
}

fn settled(status: &str) -> bool {
    SETTLED.contains(&status)
}

/// The checkpoints that count as diff turns, in run order: ready ones of
/// completed runs, as the MC counts getTurnDiff's turns (turn N is the Nth
/// of these, so rewound and unfinished runs leave no gaps). A run the
/// entities do not hold is not evidence against a checkpoint.
fn diff_checkpoints<'a>(
    checkpoints: &'a BTreeMap<String, Obj>,
    runs: &BTreeMap<String, Obj>,
) -> Vec<(&'a String, &'a Obj)> {
    let mut counted: Vec<(&String, &Obj)> = checkpoints
        .iter()
        .filter(|(_, checkpoint)| {
            is_number(checkpoint.get("appRunOrdinal"))
                && text(checkpoint, "status") == "ready"
                && runs
                    .get(text(checkpoint, "runId"))
                    .is_none_or(|run| text(run, "status") == "completed")
        })
        .collect();
    counted.sort_by_key(|(_, checkpoint)| int(checkpoint, "appRunOrdinal"));
    counted
}

/// A run's diff turn: its counted checkpoint's position, from 1, or 0.
fn diff_turn_of(
    checkpoints: &BTreeMap<String, Obj>,
    runs: &BTreeMap<String, Obj>,
    run_id: &str,
) -> i64 {
    for (index, (_, checkpoint)) in diff_checkpoints(checkpoints, runs).iter().enumerate() {
        if text(checkpoint, "runId") == run_id {
            return index as i64 + 1;
        }
    }
    0
}

/// Held for the user and never started: still queued, or cancelled while held.
fn held_never_started(run: &Obj) -> bool {
    let status = text(run, "status");
    (status == "queued" || status == "cancelled")
        && run
            .get("queueHeld")
            .and_then(Json::as_bool)
            .unwrap_or(false)
}

/// Whether a run ever started: not one still queued, held or not, nor one that
/// ended with no start time (cancelled from the queue, its workspace never ready).
fn ever_started(run: &Obj) -> bool {
    let status = text(run, "status");
    if status == "queued" || held_never_started(run) {
        return false;
    }
    let ended_early = matches!(status, "cancelled" | "failed" | "interrupted");
    !ended_early || run.get("startedAt").is_some_and(Json::is_string)
}

/// HalC2.Patch: `s` sets, `u` unsets, `a` appends to strings, `d` deletes
/// (alone) or replaces (with `s`/`a`). None when the entity is gone.
pub fn patched(entity: Option<&Obj>, patch: &Obj) -> Option<Obj> {
    let replace = flag(patch, "d");
    if replace && !patch.contains_key("s") && !patch.contains_key("a") {
        return None;
    }
    let mut next = if replace {
        Obj::new()
    } else {
        entity.cloned().unwrap_or_default()
    };
    for (field, value) in object(patch, "s") {
        next.insert(field.clone(), value.clone());
    }
    for field in array(patch, "u") {
        next.remove(field.as_str().unwrap_or(""));
    }
    for (field, value) in object(patch, "a") {
        let grown = format!("{}{}", text(&next, field), value.as_str().unwrap_or(""));
        next.insert(field.clone(), Json::String(grown));
    }
    Some(next)
}

/// The task an older MC wrote into a scheduled message's id.
fn legacy_task_id(item: &Obj) -> &str {
    static ID: LazyLock<Regex> =
        LazyLock::new(|| regex(r"scheduled-task-message:(.+):\d+:(?:scheduled|manual)$"));
    ID.captures(text(item, "id"))
        .and_then(|c| c.get(1))
        .map_or("", |m| m.as_str())
}

/// The prefix an older MC put on a scheduled task's message in place of its
/// id (client-runtime userMessage.ts LEGACY_AUTOMATION_PREFIX): its length,
/// or 0.
fn legacy_automation_prefix(item: &Obj) -> usize {
    static PREFIX: LazyLock<Regex> =
        LazyLock::new(|| regex(r"^\[Triggered by schedule task: [^\r\n]+\]\r?\n\r?\n"));
    let Some(found) = PREFIX.find(text(item, "text")) else {
        return 0;
    };
    if legacy_task_id(item).is_empty() && text(item, "createdBy") != "agent" {
        0
    } else {
        found.end()
    }
}

/// The scheduled task that sent a user message: its id, or the one an older
/// MC wrote into the message's id.
fn scheduled_task_of(item: &Obj) -> &str {
    if !text(item, "scheduledTaskId").is_empty() {
        text(item, "scheduledTaskId")
    } else if legacy_automation_prefix(item) > 0 {
        legacy_task_id(item)
    } else {
        ""
    }
}

/// Whether a scheduled task sent this user message (the composer's recall
/// skips it).
fn sent_by_scheduled_task(item: &Obj) -> bool {
    !text(item, "scheduledTaskId").is_empty() || legacy_automation_prefix(item) > 0
}

fn regex(pattern: &str) -> Regex {
    Regex::new(pattern).expect("a valid pattern")
}

/// When a turn item happened: its start, else its last update.
fn item_time(item: &Obj, clock: &Clock) -> Option<DateTime<Utc>> {
    time::time_of(item.get("startedAt"), clock.zone)
        .or_else(|| time::time_of(item.get("updatedAt"), clock.zone))
}

/// A changed file as the row labels it: relative to the workspace, when it
/// is inside it.
fn workspace_path(path: &str, root: &str) -> String {
    let mut base = root;
    while base.len() > 1 && base.ends_with('/') {
        base = &base[..base.len() - 1];
    }
    if base.is_empty() || base == "/" {
        return path.to_owned();
    }
    match path
        .strip_prefix(base)
        .and_then(|rest| rest.strip_prefix('/'))
    {
        Some(inside) => inside.to_owned(),
        None => path.to_owned(),
    }
}

/// A thought as its row labels it: the words of its Markdown on one line,
/// which the row elides. Only its start is read, and the lines are kept: a
/// row asks for its labels again each time it redraws.
pub fn thought_line(thought: &str) -> String {
    use pulldown_cmark::{Event, Options, Parser, TagEnd};
    static SPACE: LazyLock<Regex> = LazyLock::new(|| regex(r"\s+"));
    thread_local! {
        static LINES: RefCell<HashMap<String, String>> = RefCell::new(HashMap::new());
    }
    let start: String = thought.chars().take(600).collect();
    if let Some(kept) = LINES.with(|lines| lines.borrow().get(&start).cloned()) {
        return kept;
    }
    // QTextDocument's markdown as plain text: each block's text (an
    // image's alt text) and a space after it.
    let mut line = String::new();
    let options =
        Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TASKLISTS;
    for event in Parser::new_ext(&start, options) {
        match event {
            Event::Text(t) | Event::Code(t) => line.push_str(&t),
            Event::SoftBreak | Event::HardBreak => line.push(' '),
            Event::End(
                TagEnd::Paragraph
                | TagEnd::Heading(_)
                | TagEnd::CodeBlock
                | TagEnd::Item
                | TagEnd::TableCell
                | TagEnd::HtmlBlock,
            )
            | Event::Rule => line.push(' '),
            _ => {}
        }
    }
    let line: String = SPACE
        .replace_all(&line, " ")
        .trim()
        .chars()
        .take(200)
        .collect();
    LINES.with(|lines| {
        let mut lines = lines.borrow_mut();
        // QCache's 256; all go at once rather than the least used.
        if lines.len() >= 256 {
            lines.clear();
        }
        lines.insert(start, line.clone());
    });
    line
}

/// The icon of a turn item the timeline shows as a call or a row.
fn icon_of(item: &Obj) -> &'static str {
    match text(item, "type") {
        "command_execution" => return "terminal",
        "file_change" => return "square-pen",
        _ => {}
    }
    if summary::is_file_read(item) {
        return "eye";
    }
    match text(item, "type") {
        "file_search" => return "search",
        "web_search" => return "globe",
        "dynamic_tool" => return "wrench",
        "reasoning" => return "brain",
        "approval_request" | "user_input_request" => return "message-circle",
        "subagent" => return "bot",
        "error" => return "circle-alert",
        _ => {}
    }
    if is_extension_notice(item) {
        return "info";
    }
    if let Some(notice) = summary::notice_of(item) {
        return if notice.outcome == "failed" {
            "circle-alert"
        } else {
            "zap"
        };
    }
    // V2LifecycleRow's dividers and interrupt request; the info tone.
    match text(item, "type") {
        "compaction" => "minus",
        "fork" => "git-fork",
        "handoff" => "arrow-right-left",
        "thread_created" => "message-square",
        "run_interrupt_request" => "square",
        "run_interrupt_result" => "x",
        _ => "check",
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    Message,
    Work,
    Plan,
    Subagent,
    Error,
    Notice,
    Marker,
    Checkpoint,
}

/// An agent extension's notification (Pi's `notify`; the MC marks it
/// `origin: "extension"`): a row of its own with every line, where other
/// notices are progress a work group counts.
fn is_extension_notice(item: &Obj) -> bool {
    text(item, "type") == "system_notice" && text(item, "origin") == "extension"
}

/// An extension notice's first line, its heading, and the lines after it.
fn notice_lines(item: &Obj) -> (&str, &str) {
    let message = match text(item, "message") {
        "" => text(item, "title"),
        message => message,
    };
    let message = message.trim_matches('\n');
    message
        .split_once('\n')
        .map_or((message, ""), |(head, rest)| {
            (head, rest.trim_matches('\n'))
        })
}

fn classify(item: &Obj) -> Kind {
    if summary::notice_of(item).is_some() {
        return Kind::Marker;
    }
    match text(item, "type") {
        "user_message" | "assistant_message" => Kind::Message,
        "proposed_plan" => Kind::Plan,
        "subagent" => Kind::Subagent,
        "error" => Kind::Error,
        _ if is_extension_notice(item) => Kind::Notice,
        "checkpoint" => Kind::Checkpoint,
        "fork" | "handoff" | "compaction" | "thread_created" => Kind::Marker,
        _ => Kind::Work,
    }
}

fn kind_name(kind: Kind) -> &'static str {
    match kind {
        Kind::Message => "message",
        Kind::Work => "work",
        Kind::Plan => "plan",
        Kind::Subagent => "subagent",
        Kind::Error => "error",
        Kind::Notice => "notice",
        Kind::Marker | Kind::Checkpoint => "marker",
    }
}

/// apps/tui/src/worklog.ts: how a tool call ended; empty once it completed.
fn call_status_label(status: &str) -> &'static str {
    match status {
        "failed" => "Failed",
        "cancelled" | "interrupted" => "Stopped",
        "declined" => "Declined",
        "completed" => "",
        _ => "Running",
    }
}

fn intent_marker(intent: &str) -> &'static str {
    match intent {
        "queued_turn" => "Queued behind the active turn",
        "steer" => "Steered the active turn",
        "promoted_queued_to_steer" => "Originally queued, then promoted to steer the active turn",
        _ => "",
    }
}

/// apps/tui/src/proposedPlan.ts: the first heading, else "Proposed plan".
pub fn plan_title(markdown: &str) -> String {
    static HEADING: LazyLock<Regex> = LazyLock::new(|| regex(r"(?m)^\s{0,3}#{1,6}\s+(.+)$"));
    let title = HEADING
        .captures(markdown)
        .and_then(|c| c.get(1))
        .map_or("", |m| m.as_str().trim());
    if title.is_empty() {
        "Proposed plan".into()
    } else {
        title.to_owned()
    }
}

/// The plan's markdown without the heading it opens with (the card's
/// title) or a "Summary" heading after it.
pub fn plan_body(markdown: &str) -> String {
    static HEADING: LazyLock<Regex> = LazyLock::new(|| regex(r"^\s{0,3}#{1,6}\s+(.+)$"));
    static LINES: LazyLock<Regex> = LazyLock::new(|| regex(r"\r?\n"));
    let mut lines: Vec<&str> = LINES.split(markdown.trim_end()).collect();
    let mut at = 0;
    let drop_blank = |at: &mut usize, lines: &[&str]| {
        while *at < lines.len() && lines[*at].trim().is_empty() {
            *at += 1;
        }
    };
    if !lines.is_empty() && HEADING.is_match(lines[0]) {
        at = 1;
    }
    drop_blank(&mut at, &lines);
    let summary_heading = lines
        .get(at)
        .and_then(|line| HEADING.captures(line))
        .is_some_and(|c| {
            c.get(1)
                .is_some_and(|m| m.as_str().trim().eq_ignore_ascii_case("summary"))
        });
    if summary_heading {
        at += 1;
        drop_blank(&mut at, &lines);
    }
    lines.drain(..at);
    lines.join("\n")
}

/// Whether a command's output is only its own text echoed back
/// (commandDetailRepeatsCommand): equal to it, or a start of it cut off
/// with "..." or "…".
fn repeats_command(output: &str, commands: &[&str]) -> bool {
    let shown = output.trim();
    let cut = shown
        .strip_suffix("...")
        .or_else(|| shown.strip_suffix('…'))
        .unwrap_or("");
    commands.iter().any(|candidate| {
        let command = candidate.trim();
        !command.is_empty()
            && (command == shown
                || (!cut.is_empty() && command.len() > cut.len() && command.starts_with(cut)))
    })
}

/// The id the MC gives a call's background task (HalC2.Projection.BackgroundWork).
fn background_task_id(item: &Obj) -> &str {
    let native = text(object(item, "nativeItemRef"), "nativeId");
    if native.is_empty() {
        text(item, "id")
    } else {
        native
    }
}

/// An icon address a provider supplied: http(s) or a data: image.
fn explicit_icon_url(value: Option<&Json>) -> String {
    let address = value.and_then(Json::as_str).unwrap_or("");
    if address.is_empty() || address.len() > 4096 {
        return String::new();
    }
    match url::Url::parse(address) {
        Ok(url) if matches!(url.scheme(), "http" | "https" | "data") => url.to_string(),
        _ => String::new(),
    }
}

/// The site's own icon for a page, in one appearance (toolActivityFaviconUrl):
/// what the provider supplied, a site whose usual favicon is illegible in that
/// appearance, then the origin's favicon.ico.
fn website_icon_url(icon: &Obj, dark: bool) -> String {
    let page = text(icon, "pageUrl");
    let parsed = (page.len() <= 4096)
        .then(|| url::Url::parse(page).ok())
        .flatten()
        .filter(|url| matches!(url.scheme(), "http" | "https"));
    let site = parsed
        .as_ref()
        .and_then(|url| url.host_str())
        .filter(|host| host.eq_ignore_ascii_case("github.com"))
        .map(|_| {
            if dark {
                "https://github.githubassets.com/favicons/favicon-dark.svg"
            } else {
                "https://github.githubassets.com/favicons/favicon.svg"
            }
        })
        .unwrap_or("");
    let origin = parsed
        .as_ref()
        .and_then(|url| url.join("/favicon.ico").ok())
        .map(|url| url.to_string())
        .unwrap_or_default();
    let mut chosen = if dark {
        explicit_icon_url(icon.get("faviconUrlDark"))
    } else {
        explicit_icon_url(icon.get("faviconUrl"))
    };
    if chosen.is_empty() {
        chosen = site.to_owned();
    }
    if chosen.is_empty() && dark {
        chosen = explicit_icon_url(icon.get("faviconUrl"));
    }
    if chosen.is_empty() { origin } else { chosen }
}

/// A web address the details may link to: http(s) only, "//host" read
/// as https (resolveExternalWebLinkHref); empty for anything else.
fn safe_web_address(address: &str) -> String {
    if address.is_empty() {
        return String::new();
    }
    let full = if address.starts_with("//") {
        format!("https:{address}")
    } else {
        address.to_owned()
    };
    match url::Url::parse(&full) {
        Ok(url)
            if matches!(url.scheme(), "http" | "https")
                && url.host_str().is_some_and(|h| !h.is_empty()) =>
        {
            url.to_string()
        }
        _ => String::new(),
    }
}

/// An image a call viewed that the thread's workspace can serve: relative
/// to the workspace, with an image's extension; empty for one outside it
/// or any other file.
fn workspace_image(path: &str, root: &str) -> String {
    const IMAGES: [&str; 8] = ["avif", "gif", "ico", "jpeg", "jpg", "png", "svg", "webp"];
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed.contains('\n') || trimmed.contains('\r') {
        return String::new();
    }
    let extension = extension_of(trimmed).to_lowercase();
    if !IMAGES.contains(&extension.as_str()) {
        return String::new();
    }
    let relative = workspace_path(trimmed, root);
    // A full path left as it was is outside the workspace; so is one
    // climbing out of it.
    if relative.starts_with('/') || relative.contains(":\\") || relative.starts_with('~') {
        return String::new();
    }
    let mut parts: Vec<&str> = Vec::new();
    for part in relative.split('/') {
        match part {
            "" | "." => {}
            ".." => {
                if parts.pop().is_none() {
                    return String::new();
                }
            }
            _ => parts.push(part),
        }
    }
    parts.join("/")
}

/// One answer as its preview reads (getQuestionAnswerText): text, a
/// list's items joined, an object's `answers`. A link to context sent with
/// it (a review comment) reads as its label; what the user typed stays.
fn answer_text(value: &Json) -> String {
    static CONTEXT_LINK: LazyLock<Regex> =
        LazyLock::new(|| regex(r"\[([^\]]*)\]\(hal-c2-context://[^)]*\)"));
    match value {
        Json::String(s) => CONTEXT_LINK.replace_all(s, "$1").into_owned(),
        Json::Array(parts) => parts
            .iter()
            .map(answer_text)
            .filter(|shown| !shown.is_empty())
            .collect::<Vec<_>>()
            .join(", "),
        Json::Object(o) => o.get("answers").map(answer_text).unwrap_or_default(),
        _ => String::new(),
    }
}

/// What the user answered a question with, on one line
/// (getQuestionAnswerPreview): the answers, else the files sent, else
/// the questions themselves.
fn answer_preview(answer: &Obj) -> String {
    let mut preview = as_object(answer.get("answers").unwrap_or(&Json::Null))
        .values()
        .map(answer_text)
        .filter(|shown| !shown.is_empty())
        .collect::<Vec<_>>()
        .join(" · ");
    if preview.is_empty() {
        preview = as_object(answer.get("attachmentsByQuestionId").unwrap_or(&Json::Null))
            .values()
            .filter_map(Json::as_array)
            .flatten()
            .map(|file| text(as_object(file), "name").to_owned())
            .collect::<Vec<_>>()
            .join(", ");
    }
    if preview.is_empty() {
        preview = as_object(answer.get("questionTextById").unwrap_or(&Json::Null))
            .values()
            .map(|q| q.as_str().unwrap_or("").to_owned())
            .collect::<Vec<_>>()
            .join(" · ");
    }
    preview.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// A long plan's first lines (desktop-qt's planPreview): empty when the
/// whole plan fits.
pub fn plan_preview(markdown: &str) -> String {
    if markdown.len() <= 900 && markdown.matches('\n').count() < 20 {
        return String::new();
    }
    const MAX_LINES: usize = 10;
    let body = plan_body(markdown);
    let body = body.trim_end();
    static LINES: LazyLock<Regex> = LazyLock::new(|| regex(r"\r?\n"));
    let mut preview: Vec<&str> = Vec::new();
    let mut visible = 0;
    let mut more = false;
    for line in LINES.split(body) {
        let line = line.trim_end();
        let shown = !line.trim().is_empty();
        if shown && visible >= MAX_LINES {
            more = true;
            break;
        }
        preview.push(line);
        if shown {
            visible += 1;
        }
    }
    while preview.last().is_some_and(|line| line.trim().is_empty()) {
        preview.pop();
    }
    if !more {
        return String::new();
    }
    if preview.is_empty() {
        return plan_title(markdown);
    }
    preview.push("");
    preview.push("...");
    preview.join("\n")
}

fn marker_title(item: &Obj) -> String {
    match text(item, "type") {
        // This thread's own start, or a fork made from it (V2LifecycleRow).
        "fork" => {
            if text(object(item, "source"), "type") == "run" {
                "Forked from conversation".into()
            } else {
                "Conversation fork".into()
            }
        }
        "handoff" => "Context handoff".into(),
        "compaction" => match text(item, "status") {
            "failed" => "Context compaction failed".into(),
            "cancelled" | "interrupted" => "Context compaction stopped".into(),
            "pending" | "running" | "waiting" => "Compacting context".into(),
            _ => "Context compacted".into(),
        },
        "thread_created" => "Created thread".into(),
        // A notification's work row is its summary alone.
        _ => match summary::notice_of(item) {
            Some(notice) if !notice.summary.is_empty() => notice.summary,
            _ => "Notification".into(),
        },
    }
}

fn marker_detail(item: &Obj) -> String {
    match text(item, "type") {
        "thread_created" => text(item, "title").to_owned(),
        "compaction" => {
            // Its summary, else the tokens it went from and to.
            if !text(item, "summary").is_empty() {
                return text(item, "summary").to_owned();
            }
            let count = |field: &str| match item.get(field) {
                Some(Json::Number(n)) => n.as_i64().map_or_else(|| "?".into(), |n| n.to_string()),
                _ => "?".into(),
            };
            if !matches!(item.get("beforeTokenCount"), Some(Json::Number(_)))
                && !matches!(item.get("afterTokenCount"), Some(Json::Number(_)))
            {
                return String::new();
            }
            format!(
                "{} › {} tokens",
                count("beforeTokenCount"),
                count("afterTokenCount")
            )
        }
        // A worker's result, which the card under its title shows.
        _ => summary::notice_of(item)
            .filter(|notice| !notice.worker_thread_id.is_empty())
            .map(|notice| notice.detail)
            .unwrap_or_default(),
    }
}

/// The first pull (or merge) request address in `text`: GitHub and
/// Forgejo pulls, GitLab merge requests, Bitbucket and Azure pull requests.
fn pull_request_url(text: &str) -> String {
    static ADDRESS: LazyLock<Regex> = LazyLock::new(|| {
        regex(
            r#"https?://[^\s<>()\[\]"']+/(?:pull|pulls|merge_requests|pull-requests|pullrequest)/\d+"#,
        )
    });
    ADDRESS
        .find(text)
        .map_or_else(String::new, |m| m.as_str().to_owned())
}

/// A JSON object written as QJsonDocument::Indented writes it: four
/// spaces a level. (A string holds no raw line breaks, so each line's
/// leading spaces are its indent.)
fn indented(value: &Obj) -> String {
    let pretty = serde_json::to_string_pretty(value).unwrap_or_default();
    pretty
        .lines()
        .map(|line| {
            let body = line.trim_start_matches(' ');
            format!("{}{body}", " ".repeat(2 * (line.len() - body.len())))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

impl Timeline {
    pub fn new(thread_key: &str) -> Timeline {
        Timeline {
            thread_key: thread_key.to_owned(),
            status: "loading".into(),
            problem: String::new(),
            entities: Entities::new(),
            incoming: Entities::new(),
            order: Vec::new(),
            rows: Vec::new(),
            row_of_item: HashMap::new(),
            reshaped: HashSet::new(),
            restated: HashSet::new(),
            expanded_folds: HashSet::new(),
            expanded_groups: HashSet::new(),
            open_subagent_groups: HashSet::new(),
            thread_row: None,
            providers: None,
            project_title: None,
            kept_open: HashSet::new(),
            attachment_urls: HashMap::new(),
            working_since: None,
            compacting: false,
            turn_touched: false,
            checkpoints_touched: false,
            agents_touched: false,
            workspace_touched: false,
            context_touched: false,
            agent_models: HashMap::new(),
            clock: Clock::default(),
            thread_titles: None,
            fork_shown: String::new(),
            phone: false,
            background_work: HashSet::new(),
            workspace_root: None,
            timestamp_format: "locale".into(),
            cursor: Cursor::default(),
            catching_up: false,
            catch_up: Vec::new(),
            page: Vec::new(),
            loading_earlier: false,
            cache: None,
            dirty: BTreeSet::new(),
            dirty_all: false,
            cursor_dirty: false,
            flush_armed: false,
            out: Vec::new(),
        }
    }

    /// What the timeline said since this was last asked, in order.
    pub fn take_out(&mut self) -> Vec<Out> {
        std::mem::take(&mut self.out)
    }

    pub fn thread_key(&self) -> &str {
        &self.thread_key
    }

    /// How full the thread's context window is, from the latest report
    /// of its provider threads (desktop-qt's
    /// TimelineModel::contextWindow): {usedTokens, maxTokens, percent,
    /// percentLabel, reading, nearlyFull, processed, cost, compactsAt};
    /// empty while no provider has reported. `compactsAt` says where the
    /// provider compacts by itself (its report's autoCompactThreshold, as
    /// the web's ContextWindowMeter does), empty when it did not say.
    pub fn context_window(&self) -> Obj {
        let mut usage: Option<&Obj> = None;
        let mut latest = String::new();
        for (id, thread) in self.entities("provider-thread") {
            let Some(report) = thread.get("contextUsage").and_then(Json::as_object) else {
                continue;
            };
            let Some(used) = report.get("usedTokens").and_then(Json::as_f64) else {
                continue;
            };
            if used < 0.0 {
                continue;
            }
            let at = format!("{}\u{0}{id}", text(thread, "updatedAt"));
            if usage.is_some() && at < latest {
                continue;
            }
            latest = at;
            usage = Some(report);
        }
        let Some(usage) = usage else {
            return Obj::new();
        };
        let used = number(usage, "usedTokens");
        let max = number(usage, "maxTokens");
        let percent = if max > 0.0 {
            (used / max * 100.0).min(100.0)
        } else {
            -1.0
        };
        let percent_label = if percent >= 0.0 {
            let mut label = if percent < 10.0 {
                format!("{percent:.1}")
            } else {
                format!("{}", percent.round() as i64)
            };
            if label.ends_with(".0") {
                label.truncate(label.len() - 2);
            }
            label.push('%');
            label
        } else {
            String::new()
        };
        let processed = number(usage, "totalProcessedTokens");
        let mut cost = String::new();
        if let Some(spent) = usage.get("cost").and_then(Json::as_object)
            && let Some(amount) = spent.get("amount").and_then(Json::as_f64)
            && !text(spent, "currency").is_empty()
        {
            let tiny = amount.abs() > 0.0 && amount.abs() < 0.01;
            cost = format!(
                "{} {}",
                text(spent, "currency"),
                if tiny {
                    format!("{amount:.4}")
                } else {
                    format!("{amount:.2}")
                }
            );
        }
        let mut window = Obj::new();
        window.insert("usedTokens".into(), Json::from(used));
        window.insert(
            "maxTokens".into(),
            Json::from(if max > 0.0 { max } else { 0.0 }),
        );
        window.insert("percent".into(), Json::from(percent));
        window.insert("percentLabel".into(), Json::from(percent_label.as_str()));
        window.insert(
            "reading".into(),
            Json::from(if percent >= 0.0 {
                format!("{percent_label} · {}/{}", tokens(used), tokens(max))
            } else {
                format!("{} used", tokens(used))
            }),
        );
        window.insert("nearlyFull".into(), Json::from(percent > 90.0));
        window.insert(
            "processed".into(),
            Json::from(if processed > 0.0 {
                tokens(processed)
            } else {
                String::new()
            }),
        );
        window.insert("cost".into(), Json::from(cost.as_str()));
        let threshold = number(usage, "autoCompactThreshold");
        window.insert(
            "compactsAt".into(),
            Json::from(if threshold > 0.0 {
                format!(
                    "Compacts automatically at {} tokens.",
                    grouped(threshold.round() as i64)
                )
            } else {
                String::new()
            }),
        );
        window
    }

    /// loading until the first snapshot lands, live, or unreachable (with
    /// the MC's reason in `problem`). Rows stay while it reloads or is
    /// unreachable.
    pub fn status(&self) -> &str {
        &self.status
    }

    pub fn problem(&self) -> &str {
        &self.problem
    }

    pub fn set_status(&mut self, status: &str, problem: &str) {
        if status == self.status && problem == self.problem {
            return;
        }
        self.status = status.to_owned();
        self.problem = problem.to_owned();
        // Earlier turns only come over a stream that is live.
        if status != "live" && std::mem::take(&mut self.loading_earlier) {
            self.out.push(Out::EarlierChanged);
        }
        self.out.push(Out::StatusChanged);
    }

    pub fn working(&self) -> bool {
        self.working_since.is_some()
    }

    pub fn working_since(&self) -> Option<DateTime<Utc>> {
        self.working_since
    }

    /// Whether the agent is compacting the conversation, asked to or on its
    /// own inside a turn. Kept up to date on the phone (`set_phone`), whose
    /// rows follow their items' status.
    pub fn compacting(&self) -> bool {
        self.compacting
    }

    /// "Working for 12s", from the clock; the brick asks once a second.
    pub fn working_label(&self) -> String {
        let Some(since) = self.working_since else {
            return String::new();
        };
        let seconds = (self.clock.now() - since).num_seconds().max(0);
        if seconds < 1 {
            "Working".into()
        } else {
            format!("Working for {}", time::format_duration(seconds * 1000))
        }
    }

    pub fn set_clock(&mut self, clock: Clock) {
        self.clock = clock;
    }

    /// Names another thread of this one's environment, for messages its
    /// agent sent here.
    pub fn set_thread_titles(&mut self, titles: Option<ThreadTitles>) {
        self.thread_titles = titles;
    }

    /// Whether this timeline runs on the phone.
    pub fn phone(&self) -> bool {
        self.phone
    }

    /// Switches phone-only timeline rules on or off (Thinking live row,
    /// hold-to-copy, phone tool-call filtering).
    pub fn set_phone(&mut self, phone: bool) {
        if phone == self.phone {
            return;
        }
        self.phone = phone;
        self.out.push(Out::PhoneChanged);
        self.restructure(&HashSet::new());
    }

    fn row_background_work(&self) -> HashSet<String> {
        let row = self.thread_row_of(self.own_thread_id());
        array(&row, "pendingBackgroundTasks")
            .iter()
            .filter_map(|task| {
                let id = text(as_object(task), "taskId");
                (!id.is_empty()).then(|| id.to_owned())
            })
            .collect()
    }

    /// A thread's row by id, for its source and where it was forked from;
    /// a change of either redraws the rows. The closed inherited run
    /// count clears with it.
    pub fn set_thread_rows(&mut self, rows: Option<ThreadRow>) {
        self.thread_row = rows;
        self.fork_shown = self.fork_shown();
        self.background_work = self.row_background_work();
        self.open_subagent_groups.clear();
        let rows = self.project();
        self.apply_rows(rows, &HashSet::new());
        self.everything_changed(&HashSet::new(), &HashSet::new());
    }

    /// Projects' titles by id, for where a subagent works.
    pub fn set_project_titles(&mut self, titles: Option<ThreadTitles>) {
        self.project_title = titles;
    }

    /// The environment's providers, for a handoff's ends.
    pub fn set_providers(&mut self, providers: Option<Providers>) {
        self.providers = providers;
    }

    fn thread_row_of(&self, thread_id: &str) -> Obj {
        if thread_id.is_empty() {
            return Obj::new();
        }
        self.thread_row
            .as_ref()
            .map(|row| row(thread_id))
            .unwrap_or_default()
    }

    fn own_thread_id(&self) -> &str {
        self.thread_key
            .rsplit_once(':')
            .map_or(self.thread_key.as_str(), |(_, id)| id)
    }

    /// The run this thread was forked from, as its row says; empty unless
    /// it names a run.
    fn fork_source(&self) -> Obj {
        let row = self.thread_row_of(self.own_thread_id());
        let from = object(&row, "forkedFrom");
        if text(from, "type") == "run" {
            from.clone()
        } else {
            Obj::new()
        }
    }

    /// "From <title>" for inherited work: the source thread's title, or its
    /// id when it has none.
    fn forked_from(&self) -> String {
        let source = self.fork_source();
        let id = text(&source, "threadId");
        let title = if id.is_empty() {
            String::new()
        } else {
            self.thread_titles
                .as_ref()
                .map(|titles| titles(id))
                .unwrap_or_default()
        };
        format!("From {}", if title.is_empty() { id } else { &title })
    }

    /// What the fork marker and inherited work show of where this thread
    /// came from, to tell when a thread row change must redraw them.
    fn fork_shown(&self) -> String {
        let from = self.fork_source();
        if from.is_empty() {
            return String::new();
        }
        format!("{}\n{}", Json::Object(from), self.forked_from())
    }

    /// The store's thread rows changed: redraws the fork marker and
    /// inherited work when where this thread came from did, and on the
    /// phone re-projects when pending background tasks changed.
    pub fn thread_rows_changed(&mut self) {
        let shown = self.fork_shown();
        let fork_changed = shown != self.fork_shown;
        let work = self.row_background_work();
        let work_changed = work != self.background_work;
        if !fork_changed && !work_changed {
            return;
        }
        self.fork_shown = shown;
        self.background_work = work;
        if fork_changed {
            let rows = self.project();
            self.apply_rows(rows, &HashSet::new());
            self.everything_changed(&HashSet::new(), &HashSet::new());
        } else if self.phone {
            self.restructure(&HashSet::new());
        }
    }

    /// The fork's run as a turn item: its items group under it, as a run's
    /// do.
    fn synthetic_fork_item(&self) -> Obj {
        let source = self.fork_source();
        let thread = self.own_thread_id().to_owned();
        let created = text(&self.thread_row_of(&thread), "createdAt").to_owned();
        let mut item = Obj::new();
        item.insert("id".into(), format!("turn-item:fork:{thread}").into());
        item.insert("type".into(), "fork".into());
        item.insert("status".into(), "completed".into());
        item.insert(
            "source".into(),
            json!({"type": "run", "threadId": text(&source, "threadId"),
                   "runId": text(&source, "runId")}),
        );
        if !text(&source, "itemId").is_empty() {
            item.insert(
                "point".into(),
                json!({"type": "turn_item", "itemId": text(&source, "itemId")}),
            );
        }
        item.insert("targetThreadId".into(), thread.into());
        item.insert("synthetic".into(), true.into());
        item.insert("completedAt".into(), created.clone().into());
        item.insert("updatedAt".into(), created.into());
        item
    }

    /// The source runs this thread begins from: everything up to the run
    /// it was forked from, which holds the items its own turn notionally
    /// follows.
    fn inherited_runs(&self) -> HashSet<String> {
        let mut runs = HashSet::new();
        let source = self.fork_source();
        let source_run = text(&source, "runId");
        if source_run.is_empty() {
            return runs;
        }
        let ordinal = |run: &Obj| run.get("ordinal").and_then(Json::as_f64).unwrap_or(0.0);
        let Some(point) = self.entities("run").get(source_run).map(ordinal) else {
            return runs;
        };
        for (id, run) in self.entities("run") {
            if ordinal(run) <= point {
                runs.insert(id.clone());
            }
        }
        runs
    }

    fn provider_instances(&self) -> Vec<composer_model::Instance> {
        let providers: Vec<Json> = self
            .providers
            .as_ref()
            .map(|providers| providers().into_iter().map(Json::Object).collect())
            .unwrap_or_default();
        composer_model::instances(&providers)
    }

    /// A provider instance's name, else its id.
    fn provider_name(&self, instance_id: &str) -> String {
        let known = self.provider_instances();
        match composer_model::find(&known, instance_id) {
            Some(instance) if !instance.display_name.is_empty() => instance.display_name.clone(),
            _ => instance_id.to_owned(),
        }
    }

    /// A model's name on an instance (or any instance that has it), else
    /// its slug made readable.
    fn model_name(&self, instance_id: &str, model: &str) -> String {
        if model.is_empty() {
            return String::new();
        }
        let known = self.provider_instances();
        let instance = composer_model::find(&known, instance_id).or_else(|| {
            known
                .iter()
                .rfind(|any| !composer_model::find_model(any, model).is_empty())
        });
        let name = instance
            .map(|i| text(&composer_model::find_model(i, model), "name").to_owned())
            .unwrap_or_default();
        if name.is_empty() {
            summary::subagent_model_name(model)
        } else {
            name
        }
    }

    /// A handoff's ends (client-runtime handoff.ts resolveHandoffEndpoints):
    /// the selections it came from, else the latest model each source
    /// instance ran before it; then where it went.
    fn handoff_ends(&self, item: &Obj) -> Vec<Json> {
        let runs = self.entities("run");
        let handoff_run = runs.get(text(item, "runId"));
        let ordinal = |run: &Obj| run.get("ordinal").and_then(Json::as_f64).unwrap_or(0.0);
        let before = handoff_run.map(ordinal).unwrap_or(0.0);
        let run_instance = |run: &Obj| -> String {
            match text(run, "providerInstanceId") {
                "" => text(object(run, "modelSelection"), "instanceId").to_owned(),
                instance => instance.to_owned(),
            }
        };
        let end = |side: &str, instance: &str, model: &str| {
            let provider = self.provider_name(instance);
            let name = self.model_name(instance, model);
            let tooltip = if name.is_empty() {
                provider.clone()
            } else {
                format!("{provider} · {name}")
            };
            json!({"side": side, "provider": provider, "model": name, "tooltip": tooltip})
        };
        let mut ends = Vec::new();
        let selections = array(item, "fromModelSelections");
        if !selections.is_empty() {
            for value in selections {
                let selection = as_object(value);
                ends.push(end(
                    "from",
                    text(selection, "instanceId"),
                    text(selection, "model"),
                ));
            }
        } else {
            for value in array(item, "fromProviderInstanceIds") {
                let instance = value.as_str().unwrap_or("");
                let mut latest: Option<&Obj> = None;
                for run in runs.values() {
                    if run_instance(run) != instance
                        || (handoff_run.is_some() && ordinal(run) >= before)
                    {
                        continue;
                    }
                    if latest.is_none_or(|l| ordinal(run) > ordinal(l)) {
                        latest = Some(run);
                    }
                }
                let model = latest.map_or("", |run| text(object(run, "modelSelection"), "model"));
                ends.push(end("from", instance, model));
            }
        }
        let to = text(item, "toProviderInstanceId");
        let mut to_model = text(item, "toModel").to_owned();
        if to_model.is_empty()
            && let Some(run) = handoff_run
            && run_instance(run) == to
        {
            to_model = text(object(run, "modelSelection"), "model").to_owned();
        }
        ends.push(end("to", to, &to_model));
        ends
    }

    /// Where a changed file's label is read from.
    pub fn set_workspace_root(&mut self, root: Option<WorkspaceRoot>) {
        self.workspace_root = root;
    }

    /// The device's timestampFormat the rows' times read in.
    pub fn timestamp_format(&self) -> &str {
        &self.timestamp_format
    }

    /// The device's timestampFormat (locale, 12-hour, 24-hour); a change
    /// redraws every row's time.
    pub fn set_timestamp_format(&mut self, format: &str) {
        let next = if format.is_empty() { "locale" } else { format };
        if next == self.timestamp_format {
            return;
        }
        self.timestamp_format = next.to_owned();
        self.redraw_times();
    }

    /// The locale its times are written in (ThreadStore's).
    pub fn set_locale(&mut self, locale: &ljos::locale::Locale) {
        if locale.name() == self.clock.locale.name() {
            return;
        }
        self.clock.locale = locale.clone();
        self.redraw_times();
    }

    fn redraw_times(&mut self) {
        self.out.push(Out::TimesChanged);
        if self.rows.is_empty() {
            return;
        }
        self.out.push(Out::DataChanged {
            first: 0,
            last: self.rows.len() - 1,
            roles: vec![Role::Time, Role::Entries],
        });
    }

    fn entity(&self, kind: &str, id: &str) -> &Obj {
        self.entities
            .get(kind)
            .and_then(|m| m.get(id))
            .unwrap_or(&NONE)
    }

    /// The thread's entities of one stream kind (run, runtime-request,
    /// plan, turn-item, ...) by id, for the composer's turn state.
    pub fn entities(&self, kind: &str) -> &BTreeMap<String, Obj> {
        self.entities.get(kind).unwrap_or(&NO_ENTITIES)
    }

    /// Whether the thread's provider can take a message into its running
    /// turn (the active session's `turns.supportsActiveSteering`); a
    /// provider that cannot is only offered the queue. The active session
    /// is the one of the latest running run's provider thread, as
    /// client-runtime's `activeProviderSession`: sessions are never
    /// deleted, so an earlier provider's session must not speak for the
    /// current one. With no running run, or no session known for it, the
    /// provider reads as able.
    pub fn can_steer(&self) -> bool {
        let run = self
            .entities("run")
            .values()
            .filter(|run| RUNNING.contains(&text(run, "status")))
            .max_by_key(|run| number(run, "ordinal") as i64);
        let session = run
            .map(|run| self.entity("provider-thread", text(run, "providerThreadId")))
            .map(|thread| self.entity("provider-session", text(thread, "providerSessionId")));
        session.is_none_or(|session| {
            session
                .get("capabilities")
                .and_then(|c| c.get("turns"))
                .and_then(|t| t.get("supportsActiveSteering"))
                != Some(&json!(false))
        })
    }

    fn row_time(&self, row: &Row) -> Option<DateTime<Utc>> {
        if row.kind == "fold" {
            return row.at;
        }
        if row.kind == "work" || row.items.is_empty() {
            return None;
        }
        let item = self.entity("turn-item", &row.items[0]);
        // A reply is stamped when it finished, so not while it streams.
        if text(item, "type") == "assistant_message" {
            if flag(item, "streaming") {
                return None;
            }
            return time::time_of(item.get("updatedAt"), self.clock.zone);
        }
        item_time(item, &self.clock)
    }

    /// A time as the rows show theirs; empty for none.
    pub fn stamp(&self, at: Option<DateTime<Utc>>) -> String {
        time::stamp(at, &self.clock, &self.timestamp_format)
    }

    /// A time that may be ahead, as a usage limit's reset reads.
    pub fn upcoming(&self, at: Option<DateTime<Utc>>) -> String {
        time::upcoming_stamp(at, &self.clock, &self.timestamp_format)
    }

    /// The long form of a row's time, or of one of its calls' (`entry_id`),
    /// for its tooltip: "9:41 AM, 23rd September 2026".
    pub fn time_title(&self, row_id: &str, entry_id: &str) -> String {
        let Some(at) = self.index_of(row_id) else {
            return String::new();
        };
        let row = &self.rows[at];
        let when = if entry_id.is_empty() {
            self.row_time(row)
        } else if row.items.iter().any(|i| i == entry_id) {
            item_time(self.entity("turn-item", entry_id), &self.clock)
        } else {
            None
        };
        when.map_or_else(String::new, |when| {
            time::long_time(when, &self.clock, &self.timestamp_format)
        })
    }

    // --- The fold --------------------------------------------------------------------

    /// The `kinds` a subscription to a thread's stream names: the entities
    /// the timeline folds, so the MC sends no others.
    pub fn stream_kinds() -> Json {
        let mut kinds = Obj::new();
        for kind in KINDS {
            kinds.insert(kind.into(), Json::Object(Obj::new()));
        }
        // The agent's replies are their turn items'; only the user's
        // messages are kept.
        kinds.insert("message".into(), serde_json::json!({"role": "user"}));
        Json::Object(kinds)
    }

    fn folds(kind: &str, entity: &Obj) -> bool {
        KINDS.contains(&kind) && (kind != "message" || text(entity, "role") == "user")
    }

    /// What a `sub` frame for the thread carries besides its shape: where
    /// the copy stands (`offset`, `handle`) and the window it holds, or the
    /// window to open with. Asked as each is sent, which starts the
    /// subscription over: a catch-up or a page cut off part-way is dropped.
    pub fn subscribing(&mut self) -> Json {
        self.catching_up = true;
        self.catch_up.clear();
        self.page.clear();
        self.incoming.clear();
        if std::mem::take(&mut self.loading_earlier) {
            self.out.push(Out::EarlierChanged);
        }
        if self.cursor.offset < 0 {
            return serde_json::json!({"offset": null, "window": {"items": WINDOW_ITEMS}});
        }
        let mut resume = serde_json::json!({
            "offset": self.cursor.offset,
            "window": {"floor": self.cursor.floor},
        });
        if !self.cursor.handle.is_empty() {
            resume["handle"] = Json::String(self.cursor.handle.clone());
        }
        resume
    }

    /// A frame of the thread's stream: `snapshot` (part 0 starts over,
    /// `done` swaps it in), `events` ([[seq, kind, id, patch, at]]),
    /// `live`, `page` (earlier turns, added above) or `resync`.
    pub fn receive(&mut self, frame: &Obj) {
        match text(frame, "t") {
            "snapshot" => self.snapshot(frame),
            "events" => self.events_frame(frame),
            "live" => self.live(frame),
            "page" => self.page(frame),
            "resync" => {
                // The MC dropped events it could not send: the
                // resubscription that follows continues from the offset it
                // names, never from an earlier one.
                if let Some(offset) = offset_of(frame, "offset")
                    && self.cursor.offset >= 0
                    && offset > self.cursor.offset
                {
                    self.cursor.offset = offset;
                    self.cursor_dirty = true;
                }
            }
            _ => {}
        }
    }

    fn snapshot(&mut self, frame: &Obj) {
        if int(frame, "part") == 0 {
            self.incoming.clear();
        }
        for row in array(frame, "rows") {
            let row = row.as_array().map_or(&[][..], Vec::as_slice);
            let kind = row.first().and_then(Json::as_str).unwrap_or("");
            let entity = row.get(2).map_or(&*NONE, as_object);
            if Self::folds(kind, entity) {
                let id = row.get(1).and_then(Json::as_str).unwrap_or("");
                self.incoming
                    .entry(kind.to_owned())
                    .or_default()
                    .insert(id.to_owned(), entity.clone());
            }
        }
        if !flag(frame, "done") {
            return;
        }
        // The rows keep their ids; only the ones that read differently are
        // redrawn.
        let incoming = std::mem::take(&mut self.incoming);
        let before = std::mem::replace(&mut self.entities, incoming);
        self.catch_up.clear();
        let had_earlier = self.has_earlier();
        self.cursor.handle = text(frame, "handle").to_owned();
        self.cursor.offset = offset_of(frame, "offset").unwrap_or(0);
        self.cursor.floor = offset_of(frame, "floor");
        let (changed, restated) = self.changed_since(&before);
        self.everything_changed(&changed, &restated);
        if self.has_earlier() != had_earlier {
            self.out.push(Out::EarlierChanged);
        }
        self.dirty_all = true;
        self.flush();
    }

    /// The turn items whose rows read differently than they did with
    /// `before`: the item itself, or the request or subagent it shows. And
    /// of those, the ones changed in more than what streamed into them, as
    /// a patch's appends ([`Self::restated`]).
    fn changed_since(&self, before: &Entities) -> (HashSet<String>, HashSet<String>) {
        let was = |kind: &str, id: &str| before.get(kind).and_then(|m| m.get(id));
        let differs = |kind: &str, id: &str| {
            !id.is_empty() && was(kind, id).unwrap_or(&NONE) != self.entity(kind, id)
        };
        // A subagents group draws only these of a member's subagent; its
        // model, progress and result are the lone subagent row's.
        let group_differs = |id: &str| {
            let was = was("subagent", id).unwrap_or(&NONE);
            let now = self.entity("subagent", id);
            GROUP_MEMBER_FIELDS
                .iter()
                .any(|field| was.get(*field) != now.get(*field))
        };
        let mut changed = HashSet::new();
        let mut restated = HashSet::new();
        for (id, item) in self.entities("turn-item") {
            let was_item = was("turn-item", id);
            let request = differs("runtime-request", text(item, "requestId"));
            let agent = text(item, "subagentId");
            let subagent = differs("subagent", agent);
            if was_item.unwrap_or(&NONE) == item && !request && !subagent {
                continue;
            }
            changed.insert(id.clone());
            if request
                || (subagent && group_differs(agent))
                || !was_item.is_some_and(|was| only_appended(was, item))
            {
                restated.insert(id.clone());
            }
        }
        (changed, restated)
    }

    fn everything_changed(&mut self, changed: &HashSet<String>, restated: &HashSet<String>) {
        // Set against a snapshot, not patched: whatever differs is drawn,
        // but streaming that was missed is still only streaming.
        self.restated.clone_from(restated);
        self.sort_items();
        self.restructure(changed);
        self.out.extend([
            Out::TurnChanged,
            Out::CheckpointsChanged,
            Out::AgentsChanged,
            Out::WorkspaceChanged,
            Out::ContextChanged,
        ]);
    }

    fn events_frame(&mut self, frame: &Obj) {
        let reached = offset_of(frame, "offset").unwrap_or(-1);
        let events = array(frame, "events").to_vec();
        // A catch-up that takes several frames is one set of merged
        // changes: its parts carry the offset the client is at, the last
        // one the offset they bring it to. Applied part-way and cut off, it
        // would be applied again.
        if self.catching_up && reached >= 0 && reached <= self.cursor.offset {
            self.catch_up.push(events);
            return;
        }
        // As one change: an item added and removed again while away redraws
        // nothing.
        self.catch_up.push(events);
        let all = self.caught_up();
        self.events(&all);
        // Only a copy has an offset to move: events before any snapshot do
        // not make one.
        if self.cursor.offset >= 0 && reached > self.cursor.offset {
            self.cursor.offset = reached;
        }
        self.cursor_dirty = true;
        if !self.flush_armed {
            self.flush_armed = true;
            self.out.push(Out::FlushTimer(true));
        }
    }

    /// The catch-up parts held so far, as one list of events.
    fn caught_up(&mut self) -> Vec<Json> {
        std::mem::take(&mut self.catch_up)
            .into_iter()
            .flatten()
            .collect()
    }

    fn live(&mut self, frame: &Obj) {
        self.catching_up = false;
        if !self.catch_up.is_empty() {
            let all = self.caught_up();
            self.events(&all);
        }
        if let Some(offset) = offset_of(frame, "offset")
            && self.cursor.offset >= 0
            && offset > self.cursor.offset
        {
            self.cursor.offset = offset;
            self.cursor_dirty = true;
        }
        // An MC that names its log now did not when the copy was taken: the
        // copy is the log's from here on, and the cache has none of it yet.
        let handle = text(frame, "handle");
        if !handle.is_empty() && handle != self.cursor.handle {
            self.cursor.handle = handle.to_owned();
            self.dirty_all = true;
        }
        self.flush();
        self.set_status("live", "");
    }

    fn page(&mut self, frame: &Obj) {
        self.page.push(array(frame, "rows").to_vec());
        if !flag(frame, "done") {
            return;
        }
        for row in std::mem::take(&mut self.page).into_iter().flatten() {
            let row = row.as_array().map_or(&[][..], Vec::as_slice);
            let kind = row.first().and_then(Json::as_str).unwrap_or("");
            let entity = row.get(2).map_or(&*NONE, as_object);
            if !Self::folds(kind, entity) {
                continue;
            }
            let id = row.get(1).and_then(Json::as_str).unwrap_or("");
            self.entities
                .entry(kind.to_owned())
                .or_default()
                .insert(id.to_owned(), entity.clone());
            self.dirty.insert((kind.to_owned(), id.to_owned()));
        }
        if let Some(offset) = offset_of(frame, "offset")
            && offset > self.cursor.offset
        {
            self.cursor.offset = offset;
        }
        self.cursor.floor = offset_of(frame, "floor");
        self.cursor_dirty = true;
        self.loading_earlier = false;
        // The earlier turns' rows go in above; the ones held keep their
        // place.
        self.sort_items();
        self.restructure(&HashSet::new());
        self.out
            .extend([Out::TurnChanged, Out::AgentsChanged, Out::EarlierChanged]);
        self.flush();
    }

    /// Whether the thread has turns before the ones held.
    pub fn has_earlier(&self) -> bool {
        self.cursor.floor.is_some()
    }

    /// Whether those are on their way.
    pub fn loading_earlier(&self) -> bool {
        self.loading_earlier
    }

    /// Asks for the turns before the ones held ([`Out::EarlierWanted`]).
    /// Their rows are inserted above the first; the rows held keep their
    /// ids.
    pub fn load_earlier(&mut self) {
        if !self.has_earlier() || self.loading_earlier || self.status != "live" {
            return;
        }
        self.loading_earlier = true;
        self.out.push(Out::EarlierChanged);
        self.out.push(Out::EarlierWanted(WINDOW_ITEMS));
    }

    // --- The cache -------------------------------------------------------------------

    /// Where the copy is kept between runs; without one nothing is.
    pub fn set_cache(&mut self, cache: Option<Rc<dyn ThreadCache>>) {
        self.cache = cache;
    }

    pub fn cursor(&self) -> &Cursor {
        &self.cursor
    }

    fn cached(&self, kind: &str, id: &str, fields: &Obj) -> cache::Entity {
        let mut entity = cache::Entity {
            kind: kind.to_owned(),
            id: id.to_owned(),
            fields: fields.clone(),
            run: None,
        };
        if WINDOWED.contains(&kind) {
            let run = self.entity("run", text(fields, "runId"));
            if !run.is_empty() {
                entity.run = Some(number(run, "ordinal") as i64);
            }
        }
        entity
    }

    /// The copy the cache held, for a timeline that has none yet: its rows
    /// show at once, `loading` until the MC says the thread is live.
    pub fn restore(&mut self, thread: &cache::Thread) {
        // Without the handle its offset came with, a copy cannot say what
        // it is a copy of.
        if !thread.found() || thread.cursor.handle.is_empty() || self.cursor.offset >= 0 {
            return;
        }
        let before = self.entities.clone();
        for entity in &thread.entities {
            if !Self::folds(&entity.kind, &entity.fields) {
                continue;
            }
            // Another window on the thread may have held more of it than
            // the cursor says.
            if let (Some(run), Some(floor)) = (entity.run, thread.cursor.floor)
                && run < floor
            {
                continue;
            }
            self.entities
                .entry(entity.kind.clone())
                .or_default()
                .insert(entity.id.clone(), entity.fields.clone());
        }
        self.cursor = thread.cursor.clone();
        let (changed, restated) = self.changed_since(&before);
        self.everything_changed(&changed, &restated);
        if self.has_earlier() {
            self.out.push(Out::EarlierChanged);
        }
    }

    /// Hands the cache what changed since the last time, with the cursor it
    /// reflects.
    pub fn flush(&mut self) {
        if std::mem::take(&mut self.flush_armed) {
            self.out.push(Out::FlushTimer(false));
        }
        let all = std::mem::take(&mut self.dirty_all);
        let dirty = std::mem::take(&mut self.dirty);
        let cursor = std::mem::take(&mut self.cursor_dirty);
        let Some(cache) = self.cache.clone() else {
            return;
        };
        if self.cursor.offset < 0 || self.cursor.handle.is_empty() {
            return;
        }
        if !all && !cursor && dirty.is_empty() {
            return;
        }
        let mut update = cache::ThreadUpdate {
            key: self.thread_key.clone(),
            cursor: self.cursor.clone(),
            replace: all,
            put: Vec::new(),
            gone: Vec::new(),
        };
        if all {
            for (kind, entities) in &self.entities {
                for (id, fields) in entities {
                    update.put.push(self.cached(kind, id, fields));
                }
            }
        } else {
            for (kind, id) in dirty {
                match self.entities.get(&kind).and_then(|m| m.get(&id)) {
                    Some(fields) => update.put.push(self.cached(&kind, &id, fields)),
                    None => update.gone.push((kind, id)),
                }
            }
        }
        cache.store_thread(update);
    }

    /// The thread is closing: flushes, and trims the cached copy back to
    /// the window a thread opens with.
    pub fn park(&mut self) {
        self.flush();
        let Some(cache) = self.cache.clone() else {
            return;
        };
        if self.cursor.offset < 0 || self.cursor.handle.is_empty() {
            return;
        }
        // The newest runs of the window that together hold WINDOW_ITEMS
        // turn items (HalC2.Streams.View.take_runs); the runs before them
        // leave the copy.
        let mut counts: HashMap<&str, i64> = HashMap::new();
        for item in self.entities("turn-item").values() {
            *counts.entry(text(item, "runId")).or_default() += 1;
        }
        let mut runs: Vec<(i64, &str)> = self
            .entities("run")
            .iter()
            .filter(|(_, run)| text(run, "status") != "rolled_back")
            .map(|(id, run)| (number(run, "ordinal") as i64, id.as_str()))
            .filter(|(ordinal, _)| self.cursor.floor.is_none_or(|floor| *ordinal >= floor))
            .collect();
        runs.sort_by(|a, b| b.cmp(a));
        let mut count = 0;
        for (ordinal, id) in runs.iter().take(runs.len().saturating_sub(1)) {
            count += counts.get(*id).copied().unwrap_or(0);
            if count < WINDOW_ITEMS {
                continue;
            }
            cache.trim_thread(&self.thread_key, *ordinal);
            return;
        }
    }

    // --- Events ----------------------------------------------------------------------

    /// One `events` frame's events, applied.
    fn events(&mut self, events: &[Json]) {
        let mut changed = HashSet::new();
        let mut structural = false;
        self.turn_touched = false;
        self.checkpoints_touched = false;
        self.agents_touched = false;
        self.workspace_touched = false;
        self.context_touched = false;
        self.reshaped.clear();
        self.restated.clear();
        self.agent_models.clear();
        for event in events {
            let event = event.as_array().map_or(&[][..], Vec::as_slice);
            // An event the copy already holds (a frame sent again on a
            // reconnect) would append its text twice.
            if self.cursor.offset >= 0
                && let Some(seq) = event.first().and_then(Json::as_f64)
                && seq as i64 <= self.cursor.offset
            {
                continue;
            }
            let kind = event.get(1).and_then(Json::as_str).unwrap_or("");
            let id = event.get(2).and_then(Json::as_str).unwrap_or("");
            let patch = event.get(3).map_or(&*NONE, as_object);
            structural |= self.apply(kind, id, patch, &mut changed);
        }
        if self.turn_touched {
            self.out.push(Out::TurnChanged);
        }
        if self.checkpoints_touched {
            self.out.push(Out::CheckpointsChanged);
        }
        if self.agents_touched {
            self.out.push(Out::AgentsChanged);
        }
        // A subagent's row shows its entity's model, status and latest
        // words.
        if !self.agent_models.is_empty() {
            for row in 0..self.rows.len() {
                if self.rows[row].kind != "subagent" {
                    continue;
                }
                let first = self.rows[row].items.first().map_or("", String::as_str);
                let agent = text(self.entity("turn-item", first), "subagentId");
                let Some(was) = self.agent_models.get(agent) else {
                    continue;
                };
                let now = self.entity("subagent", agent);
                let moved = ["model", "status", "progress", "result"]
                    .iter()
                    .any(|field| was.get(*field) != now.get(*field));
                if moved {
                    self.out.push(Out::DataChanged {
                        first: row,
                        last: row,
                        roles: vec![
                            Role::Model,
                            Role::Status,
                            Role::StatusLabel,
                            Role::AgentState,
                            Role::Text,
                        ],
                    });
                }
            }
        }
        if self.workspace_touched {
            self.out.push(Out::WorkspaceChanged);
        }
        if self.context_touched {
            self.out.push(Out::ContextChanged);
        }
        if structural {
            self.restructure(&changed);
            return;
        }
        // A row whose items only grew by streamed text says which role that
        // is, so a delta does not make its delegate read every other one
        // again.
        let mut redraw: BTreeMap<usize, bool> = BTreeMap::new(); // row -> only its text grew
        for id in &changed {
            let Some(&row) = self.row_of_item.get(id) else {
                continue;
            };
            if !self.shows(&self.rows[row], id) || !self.draws_change(&self.rows[row], id) {
                continue;
            }
            let text_only = !self.reshaped.contains(id);
            redraw
                .entry(row)
                .and_modify(|only| *only = *only && text_only)
                .or_insert(text_only);
        }
        for (row, text_only) in redraw {
            let roles = match (text_only, self.rows[row].kind) {
                (true, "message") => vec![Role::Text],
                (true, "work") => vec![Role::Entries],
                _ => Vec::new(),
            };
            self.out.push(Out::DataChanged {
                first: row,
                last: row,
                roles,
            });
        }
    }

    /// Whether what changed of `item` this frame is drawn in `row`: a
    /// subagents group draws its members' titles, statuses and times, not
    /// the progress they stream.
    fn draws_change(&self, row: &Row, item: &str) -> bool {
        row.kind != "subagents" || self.restated.contains(item)
    }

    /// Whether `row` draws anything of turn item `item`.
    fn shows(&self, row: &Row, item: &str) -> bool {
        // A collapsed work group draws its last entries and, summarized, a
        // summary of all of them.
        if row.kind != "work"
            || row.summarized
            || self.expanded_groups.contains(&row.id) != row.starts_open
        {
            return true;
        }
        row.items
            .iter()
            .position(|i| i == item)
            .is_some_and(|at| at + VISIBLE_WORK_ENTRIES >= row.items.len())
    }

    fn store(&mut self, kind: &str, id: &str, next: Option<Obj>) {
        let by_kind = self.entities.entry(kind.to_owned()).or_default();
        match next {
            Some(next) => {
                by_kind.insert(id.to_owned(), next);
            }
            None => {
                by_kind.remove(id);
            }
        }
    }

    /// Applies one event; true when the row list has to be derived again.
    fn apply(&mut self, kind: &str, id: &str, patch: &Obj, changed: &mut HashSet<String>) -> bool {
        if !KINDS.contains(&kind) {
            return false;
        }
        self.dirty.insert((kind.to_owned(), id.to_owned()));
        let current = self.entities.get(kind).and_then(|m| m.get(id)).cloned();
        let existed = current.is_some();
        let next = patched(current.as_ref(), patch);
        if kind == "provider-thread" {
            self.context_touched = true;
            self.store(kind, id, next);
            return false;
        }
        if kind == "checkpoint" || kind == "subagent" {
            if kind == "subagent" {
                self.agents_touched = true;
                if !self.agent_models.contains_key(id) {
                    self.agent_models
                        .insert(id.to_owned(), current.clone().unwrap_or_default());
                }
            } else {
                self.checkpoints_touched = true;
                self.workspace_touched = true;
            }
            self.store(kind, id, next);
            return false;
        }
        if kind == "plan" || kind == "message" || kind == "provider-session" {
            // The agent's streamed replies are the turn items'; only the
            // user's messages (a queued run's text) are kept.
            if kind == "message" && text(next.as_ref().unwrap_or(&NONE), "role") != "user" {
                self.store(kind, id, None);
                return false;
            }
            self.turn_touched = true;
            self.store(kind, id, next);
            return false;
        }
        if kind != "turn-item" {
            self.turn_touched = true;
            // A run rolled back drops its commands from the Agents tab.
            if kind == "run" {
                self.agents_touched = true;
            }
            // A renumbered run (it took its start ordinal) moves its
            // windowed entities' cached run ordinal with it: cache them
            // again, or restore() and park() would filter and trim by the
            // stale ordinal until they next change.
            let renumbered = kind == "run"
                && next
                    .as_ref()
                    .zip(current.as_ref())
                    .is_some_and(|(next, current)| next.get("ordinal") != current.get("ordinal"));
            // Runs, attempts and requests change fold labels, visibility
            // and the working state; they change far less often than items.
            self.store(kind, id, next);
            if renumbered {
                for windowed in WINDOWED {
                    let ids: Vec<String> = self
                        .entities(windowed)
                        .iter()
                        .filter(|(_, entity)| text(entity, "runId") == id)
                        .map(|(key, _)| key.clone())
                        .collect();
                    for key in ids {
                        self.dirty.insert((windowed.to_owned(), key));
                    }
                }
            }
            return true;
        }
        changed.insert(id.to_owned());
        let shape = next.as_ref().or(current.as_ref()).unwrap_or(&NONE);
        let kind_of_item = text(shape, "type").to_owned();
        if TURN_ITEMS.contains(&kind_of_item.as_str()) {
            self.turn_touched = true;
        }
        let is_command = kind_of_item == "command_execution";
        if (is_command || kind_of_item == "file_change") && !patch.contains_key("a") {
            self.workspace_touched = true;
        }
        let replaced = flag(patch, "d");
        // A command or a background tool starting, settling or going away, or
        // a subagent coming to wait on the user; not its streamed output.
        if (is_command || kind_of_item == "dynamic_tool" || kind_of_item == "subagent")
            && (!existed
                || next.is_none()
                || replaced
                || patch.contains_key("s")
                || patch.contains_key("u"))
        {
            self.agents_touched = true;
        }
        let mut fields: Vec<&str> = object(patch, "s").keys().map(String::as_str).collect();
        fields.extend(array(patch, "u").iter().map(|f| f.as_str().unwrap_or("")));
        let mut structural =
            !existed || next.is_none() || replaced || fields.iter().any(|f| STRUCTURAL.contains(f));
        if !structural
            && self.phone
            && let (Some(before), Some(after)) = (current.as_ref(), next.as_ref())
        {
            structural = text(before, "status") != text(after, "status")
                || summary::call_failed(before) != summary::call_failed(after)
                || summary::delegated_task(before) != summary::delegated_task(after)
                || (text(before, "type") == "command_execution"
                    && (text(before, "input") == "Preparing workspace")
                        != (text(after, "input") == "Preparing workspace"))
                || (text(before, "type") == "subagent"
                    && (text(before, "origin") != text(after, "origin")
                        || text(before, "subagentId") != text(after, "subagentId")));
        }
        if !existed || next.is_none() || replaced || !fields.is_empty() {
            self.restated.insert(id.to_owned());
        }
        // Anything but text appended to the item as it streams.
        let appended = object(patch, "a");
        if !existed
            || next.is_none()
            || replaced
            || !fields.is_empty()
            || appended.len() != 1
            || !appended.contains_key("text")
        {
            self.reshaped.insert(id.to_owned());
        }
        let moves = !existed || next.is_none() || replaced || fields.contains(&"ordinal");
        if existed && moves {
            self.unplace(id);
        }
        let placed = next.is_some();
        self.store(kind, id, next);
        if placed && moves {
            self.place(id);
        }
        structural
    }

    fn ordinal_of(&self, item: &str) -> f64 {
        number(self.entity("turn-item", item), "ordinal")
    }

    fn place(&mut self, item: &str) {
        let ordinal = self.ordinal_of(item);
        let at = self.order.partition_point(|other| {
            let theirs = self.ordinal_of(other);
            if theirs != ordinal {
                theirs < ordinal
            } else {
                other.as_str() < item
            }
        });
        self.order.insert(at, item.to_owned());
    }

    fn unplace(&mut self, item: &str) {
        if let Some(at) = self.order.iter().position(|i| i == item) {
            self.order.remove(at);
        }
    }

    /// Turn items are shown in ordinal order, as the MC sends them.
    fn sort_items(&mut self) {
        let mut order: Vec<(f64, String)> = self
            .entities("turn-item")
            .iter()
            .map(|(id, item)| (number(item, "ordinal"), id.clone()))
            .collect();
        order.sort_by(|a, b| a.0.total_cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
        self.order = order.into_iter().map(|(_, id)| id).collect();
    }

    // --- The projection --------------------------------------------------------------

    /// Derives the rows again, redrawing the ones `changed` shows.
    fn restructure(&mut self, changed: &HashSet<String>) {
        let rows = self.project();
        self.apply_rows(rows, changed);
        self.row_of_item.clear();
        for (at, row) in self.rows.iter().enumerate() {
            for item in &row.items {
                self.row_of_item.insert(item.clone(), at);
            }
            if !row.checkpoint.is_empty() {
                self.row_of_item.insert(row.checkpoint.clone(), at);
            }
        }
        self.update_working();
    }

    fn project(&self) -> Vec<Row> {
        let items = self.entities("turn-item");
        let runs = self.entities("run");
        let item = |id: &str| items.get(id).unwrap_or(&NONE);
        let run = |id: &str| runs.get(id).unwrap_or(&NONE);

        // Items of a rolled-back run, queued messages of a cancelled run,
        // and the interrupt result a plain steer leaves behind are hidden.
        let superseded: HashSet<String> = self
            .entities("run-attempt")
            .values()
            .filter(|attempt| text(attempt, "status") == "superseded")
            .map(|attempt| {
                format!(
                    "{}\n{}",
                    text(attempt, "runId"),
                    text(attempt, "rootNodeId")
                )
            })
            .collect();
        let interrupt_requested: HashSet<&str> = items
            .values()
            .filter(|item| text(item, "type") == "run_interrupt_request")
            .map(|item| text(item, "runId"))
            .collect();
        // The phone (apps/mobile/src/lib/threadActivity.ts): the subagents
        // whose cards the timeline shows, by run, stand in for the calls
        // that delegated them.
        let carded: HashSet<String> = if self.phone {
            items
                .values()
                .filter(|item| {
                    text(item, "type") == "subagent" && text(item, "origin") == "app_owned"
                })
                .map(|item| format!("{}\n{}", text(item, "runId"), text(item, "subagentId")))
                .collect()
        } else {
            HashSet::new()
        };
        let visible = |item: &Obj| {
            let run_id = text(item, "runId");
            let kind = text(item, "type");
            let status = text(run(run_id), "status");
            if status == "rolled_back" {
                return false;
            }
            if self.phone {
                // A call that never said it ended once its turn settled, the
                // workspace's preparation, and a delegation its subagent's
                // card shows.
                if settled(status)
                    && classify(item) == Kind::Work
                    && text(item, "status") == "running"
                    && !self.background_work.contains(background_task_id(item))
                {
                    return false;
                }
                if kind == "command_execution" && text(item, "input") == "Preparing workspace" {
                    return false;
                }
                let task = summary::delegated_task(item);
                if !task.is_empty() && carded.contains(&format!("{run_id}\n{task}")) {
                    return false;
                }
            }
            // Cancelled before it started: one its agent cancelled had its message sent.
            if status == "cancelled"
                && text(run(run_id), "startedAt").is_empty()
                && kind == "user_message"
                && text(item, "inputIntent") == "queued_turn"
            {
                return false;
            }
            !(kind == "run_interrupt_result"
                && !run_id.is_empty()
                && superseded.contains(&format!("{run_id}\n{}", text(item, "nodeId")))
                && !interrupt_requested.contains(run_id))
        };

        // The thread's latest run, as the MC's (HalC2.Projection.Shell
        // latest_run/1): a run held for the user that never started (still
        // queued, or cancelled while held) waits numbered above the run that
        // passed it. Equal ordinals (legacy runs stored without one read 0)
        // go to the later-starting run for runs with an item here: a run is
        // as new as its first item in timeline order. That is start order,
        // where the MC's tie-break is newest *made*; for legacy ties where a
        // later-made run passed an earlier-made one the two can disagree on
        // the pick. Runs with no item here (none created yet, or outside the
        // window) are settled by id instead. The item index is built only
        // when the highest ordinal actually ties, so the common case is one
        // pass over the runs.
        let held_never_started = |run: &Obj| {
            matches!(text(run, "status"), "queued" | "cancelled") && flag(run, "queueHeld")
        };
        let mut latest_run = "";
        let mut latest_ordinal = -1.0;
        let mut latest_tied = false;
        for (id, r) in runs {
            if held_never_started(r) {
                continue;
            }
            let ordinal = number(r, "ordinal");
            if ordinal > latest_ordinal {
                latest_ordinal = ordinal;
                latest_run = id;
                latest_tied = false;
            } else if ordinal == latest_ordinal {
                latest_tied = true;
            }
        }
        if latest_tied {
            let mut first_item: HashMap<&str, i64> = HashMap::new();
            for (i, id) in self.order.iter().enumerate() {
                let run_id = text(item(id), "runId");
                if !run_id.is_empty() {
                    first_item.entry(run_id).or_insert(i as i64);
                }
            }
            let mut latest_first = -1;
            for (id, r) in runs {
                if held_never_started(r) || number(r, "ordinal") != latest_ordinal {
                    continue;
                }
                let first = first_item.get(id.as_str()).copied().unwrap_or(-1);
                if first > latest_first || (first == latest_first && id.as_str() > latest_run) {
                    latest_first = first;
                    latest_run = id;
                }
            }
        }

        // Each run's items after the user message that started it.
        #[derive(Default)]
        struct Turn {
            items: Vec<String>,
            /// Its last assistant message.
            terminal: String,
            /// Its latest checkpoint with files.
            checkpoint: String,
            streaming: bool,
            boundary: Option<DateTime<Utc>>,
        }
        // A reply a steer cut off mid-way: it stopped as interrupted in a
        // run the MC marks with the steer that ended it (a stop, a crash or
        // a restart of the MC leaves no mark). It is never the turn's
        // answer; it folds on its own under "Cut off by a steer".
        let steered: HashSet<&str> = runs
            .iter()
            .filter(|(_, r)| !text(r, "steeredByRunId").is_empty())
            .map(|(id, _)| id.as_str())
            .collect();
        let cut_off = |it: &Obj| {
            text(it, "type") == "assistant_message"
                && text(it, "status") == "interrupted"
                && steered.contains(text(it, "runId"))
        };
        let mut shown: Vec<&Obj> = Vec::new();
        let mut turns: HashMap<String, Turn> = HashMap::new();
        let mut turn_order: Vec<String> = Vec::new();
        let mut asked: HashSet<&str> = HashSet::new(); // runs whose opening message came by
        let mut boundary: Option<DateTime<Utc>> = None;
        for id in &self.order {
            let it = item(id);
            if !visible(it) {
                continue;
            }
            shown.push(it);
            let kind = text(it, "type");
            let run_id = text(it, "runId");
            // A run begins at the user's message, or at what the MC sent in
            // its place: a notification ahead of everything else of its run.
            if kind == "user_message"
                || (kind == "notification"
                    && !run_id.is_empty()
                    && !asked.contains(run_id)
                    && !turns.contains_key(run_id))
            {
                asked.insert(run_id);
                boundary = time::time_of(it.get("startedAt"), self.clock.zone)
                    .or_else(|| time::time_of(it.get("updatedAt"), self.clock.zone));
                continue;
            }
            if run_id.is_empty() || cut_off(it) {
                continue;
            }
            let turn = turns.entry(run_id.to_owned()).or_insert_with(|| {
                turn_order.push(run_id.to_owned());
                Turn {
                    boundary: boundary.take(),
                    ..Turn::default()
                }
            });
            turn.items.push(id.clone());
            if kind == "assistant_message" {
                turn.terminal = id.clone();
                turn.streaming = turn.streaming || flag(it, "streaming");
            } else if kind == "checkpoint" && !array(it, "files").is_empty() {
                turn.checkpoint = id.clone();
            }
        }

        // A settled turn folds its work (tool calls, commentary) behind how
        // long it took, leaving its last reply in view.
        struct Fold {
            run_id: String,
            label: String,
            hidden: usize,
            open: bool,
            at: Option<DateTime<Utc>>,
        }
        let mut fold_at: HashMap<&str, Fold> = HashMap::new(); // by the turn's first item
        let mut folded: HashSet<&str> = HashSet::new(); // hidden items
        for run_id in &turn_order {
            let turn = &turns[run_id];
            let r = run(run_id);
            let status = text(r, "status");
            if !settled(status) || turn.streaming {
                continue;
            }
            let hidden: Vec<&str> = turn
                .items
                .iter()
                .filter(|id| **id != turn.terminal)
                .filter(|id| {
                    let it = item(id);
                    match classify(it) {
                        // Work a turn left running (a background command)
                        // stays in view.
                        Kind::Work => text(it, "status") != "running",
                        Kind::Message => true,
                        _ => false,
                    }
                })
                .map(String::as_str)
                .collect();
            if hidden.is_empty() {
                continue;
            }
            let interrupted = run_id == latest_run && status == "interrupted";
            let started = time::time_of(r.get("startedAt"), self.clock.zone);
            let completed = time::time_of(r.get("completedAt"), self.clock.zone);
            let elapsed = match (started, completed) {
                (Some(started), Some(completed)) => Some((completed - started).num_milliseconds()),
                _ if !interrupted => {
                    // No run times: from the user's message to the last
                    // item's update.
                    let first = item(&turn.items[0]);
                    let from = turn
                        .boundary
                        .or_else(|| time::time_of(first.get("startedAt"), self.clock.zone));
                    let to = turn
                        .items
                        .iter()
                        .map(|id| time::time_of(item(id).get("updatedAt"), self.clock.zone))
                        .max()
                        .flatten();
                    match (from, to) {
                        (Some(from), Some(to)) => Some((to - from).num_milliseconds().max(0)),
                        _ => None,
                    }
                }
                _ => None,
            };
            // A run stopped before it started has no duration.
            let label = match (interrupted, elapsed) {
                (true, Some(ms)) => format!("You stopped after {}", time::format_duration(ms)),
                (true, None) => "You stopped this response".into(),
                (false, Some(ms)) => format!("Worked for {}", time::format_duration(ms)),
                (false, None) => "Worked".into(),
            };
            let open = self.expanded_folds.contains(run_id) != self.kept_open.contains(run_id);
            // A turn fold reads the user's message's time, else its first
            // item's.
            let at = turn
                .boundary
                .or_else(|| item_time(item(&turn.items[0]), &self.clock));
            fold_at.insert(
                turn.items[0].as_str(),
                Fold {
                    run_id: run_id.clone(),
                    label,
                    hidden: hidden.len(),
                    open,
                    at,
                },
            );
            if !open {
                folded.extend(hidden);
            }
        }

        // Once a turn settles, the threads it created are listed after its
        // last reply as cards in place of their markers.
        let mut created: HashMap<String, Vec<String>> = HashMap::new();
        for it in &shown {
            let run_id = text(it, "runId");
            let Some(turn) = turns.get(run_id) else {
                continue;
            };
            if text(it, "type") != "thread_created"
                || turn.terminal.is_empty()
                || turn.streaming
                || !settled(text(run(run_id), "status"))
            {
                continue;
            }
            created
                .entry(run_id.to_owned())
                .or_default()
                .push(text(it, "id").to_owned());
        }
        // A fork's history ends at a marker of where it was forked from.
        let inherited = self.inherited_runs();
        let mut last_inherited: i64 = -1;
        for (i, it) in shown.iter().enumerate() {
            if inherited.contains(text(it, "runId")) {
                last_inherited = i as i64;
            }
        }

        let mut rows = Vec::new();
        let mut i = 0;
        while i < shown.len() {
            let it = shown[i];
            let id = text(it, "id");
            if i as i64 == last_inherited + 1 && last_inherited >= 0 {
                rows.push(Row {
                    id: "fork-marker".into(),
                    kind: "marker",
                    item: Some(self.synthetic_fork_item()),
                    ..Row::default()
                });
            }
            if let Some(fold) = fold_at.get(id) {
                rows.push(Row {
                    id: format!("fold:{}", fold.run_id),
                    kind: "fold",
                    label: fold.label.clone(),
                    hidden: fold.hidden,
                    expanded: fold.open,
                    at: fold.at,
                    ..Row::default()
                });
            }
            if cut_off(it) {
                let fold = format!("cut-off:{id}");
                let open = self.expanded_folds.contains(&fold);
                // The reply it folds is its item, so its run is read off it.
                rows.push(Row {
                    id: format!("fold:{fold}"),
                    kind: "fold",
                    items: vec![id.to_owned()],
                    label: "Cut off by a steer".into(),
                    hidden: 1,
                    expanded: open,
                    at: item_time(it, &self.clock),
                    ..Row::default()
                });
                if !open {
                    i += 1;
                    continue;
                }
            }
            let kind = classify(it);
            if folded.contains(id) || kind == Kind::Checkpoint {
                i += 1;
                continue;
            }
            let run_id = text(it, "runId");
            if kind == Kind::Work {
                // Consecutive calls of one turn make a group.
                let mut row = Row {
                    id: format!("work:{id}"),
                    kind: "work",
                    ..Row::default()
                };
                let mut next = i;
                while next < shown.len() {
                    let call = shown[next];
                    let call_id = text(call, "id");
                    if next > i && fold_at.contains_key(call_id) {
                        break;
                    }
                    let call_kind = classify(call);
                    if call_kind == Kind::Checkpoint {
                        next += 1;
                        continue;
                    }
                    if call_kind != Kind::Work
                        || folded.contains(call_id)
                        || text(call, "runId") != run_id
                    {
                        break;
                    }
                    row.items.push(call_id.to_owned());
                    next += 1;
                }
                row.live = !settled(text(run(run_id), "status"));
                row.summarized = row.items.len() > 1 && !row.live;
                row.starts_open = self.kept_open.contains(run_id);
                rows.push(row);
                i = next;
                continue;
            }
            // Subagents one turn started together are one group that opens
            // to their rows; a lone one is its own row.
            if kind == Kind::Subagent {
                let turn_id = text(it, "providerTurnId");
                let mut members: Vec<String> = Vec::new();
                let mut next = i;
                while next < shown.len() {
                    let other = shown[next];
                    let other_id = text(other, "id");
                    if next > i && fold_at.contains_key(other_id) {
                        break;
                    }
                    let other_kind = classify(other);
                    if other_kind == Kind::Checkpoint {
                        next += 1;
                        continue;
                    }
                    if other_kind != Kind::Subagent
                        || folded.contains(other_id)
                        || text(other, "runId") != run_id
                        || text(other, "providerTurnId") != turn_id
                    {
                        break;
                    }
                    members.push(other_id.to_owned());
                    next += 1;
                }
                if members.len() > 1 {
                    let group = format!("subagents:{id}");
                    let open = self.open_subagent_groups.contains(&group);
                    rows.push(Row {
                        id: group,
                        kind: "subagents",
                        items: members.clone(),
                        expanded: open,
                        ..Row::default()
                    });
                    if open {
                        for member in members {
                            rows.push(Row {
                                id: member.clone(),
                                kind: "subagent",
                                items: vec![member],
                                ..Row::default()
                            });
                        }
                    }
                    i = next;
                    continue;
                }
            }
            if text(it, "type") == "thread_created" && created.contains_key(run_id) {
                i += 1;
                continue;
            }
            let mut row = Row {
                id: id.to_owned(),
                kind: kind_name(kind),
                items: vec![id.to_owned()],
                ..Row::default()
            };
            if kind == Kind::Message
                && !run_id.is_empty()
                && let Some(turn) = turns.get(run_id)
                && turn.terminal == id
            {
                row.checkpoint = turn.checkpoint.clone();
                row.meta = !turn.streaming && settled(text(run(run_id), "status"));
                if row.meta {
                    row.served = served_model(run(run_id));
                }
            }
            let meta = row.meta;
            rows.push(row);
            i += 1;
            if meta {
                for thread in created.get(run_id).cloned().unwrap_or_default() {
                    rows.push(Row {
                        id: format!("summary:{thread}"),
                        kind: "resource",
                        items: vec![thread],
                        ..Row::default()
                    });
                }
            }
        }
        if last_inherited == shown.len() as i64 - 1 && last_inherited >= 0 {
            rows.push(Row {
                id: "fork-marker".into(),
                kind: "marker",
                item: Some(self.synthetic_fork_item()),
                ..Row::default()
            });
        }
        // On the phone, a running turn ends in one live row: its latest
        // call when that says what the agent is doing (still running, or
        // done without failing), a reply it is writing or a compaction
        // under way, else that it is thinking.
        if self.phone && RUNNING.contains(&text(run(latest_run), "status")) {
            let told = rows
                .last()
                .and_then(|last_row| last_row.items.last().map(|id| (last_row, item(id))))
                .is_some_and(|(last_row, last)| {
                    if text(last, "runId") != latest_run {
                        return false;
                    }
                    let kind = text(last, "type");
                    let status = text(last, "status");
                    if last_row.kind == "work" {
                        status == "running"
                            || (status == "completed" && !summary::call_failed(last))
                    } else {
                        (kind == "assistant_message" && flag(last, "streaming"))
                            || (kind == "compaction" && status == "running")
                    }
                });
            if !told {
                rows.push(Row {
                    id: format!("thinking:{latest_run}"),
                    kind: "thinking",
                    ..Row::default()
                });
            }
        }
        rows
    }

    /// Whether `row` shows an item `changed` names, or the checkpoint it
    /// lists.
    fn dirty_row(&self, row: &Row, changed: &HashSet<String>) -> bool {
        row.items.iter().any(|item| {
            changed.contains(item) && self.shows(row, item) && self.draws_change(row, item)
        }) || (!row.checkpoint.is_empty() && changed.contains(&row.checkpoint))
    }

    /// Brings the rows in line with `rows` by id: removes, inserts and
    /// moves them, and redraws the ones whose shape or items changed.
    fn apply_rows(&mut self, rows: Vec<Row>, changed: &HashSet<String>) {
        let before = self.rows.len();
        let wanted: HashSet<&str> = rows.iter().map(|r| r.id.as_str()).collect();
        let mut last = self.rows.len();
        while last > 0 {
            if wanted.contains(self.rows[last - 1].id.as_str()) {
                last -= 1;
                continue;
            }
            let mut first = last - 1;
            while first > 0 && !wanted.contains(self.rows[first - 1].id.as_str()) {
                first -= 1;
            }
            self.rows.drain(first..last);
            self.out.push(Out::Removed {
                first,
                count: last - first,
            });
            last = first;
        }
        let present: HashSet<String> = self.rows.iter().map(|r| r.id.clone()).collect();
        let mut i = 0;
        while i < rows.len() {
            let want = &rows[i];
            if !present.contains(&want.id) {
                let mut end = i + 1;
                while end < rows.len() && !present.contains(&rows[end].id) {
                    end += 1;
                }
                self.rows.splice(i..i, rows[i..end].iter().cloned());
                self.out.push(Out::Inserted {
                    first: i,
                    ids: rows[i..end].iter().map(|r| r.id.clone()).collect(),
                });
                i = end;
                continue;
            }
            if self.rows[i].id != want.id {
                let from = (i + 1..self.rows.len())
                    .find(|&from| self.rows[from].id == want.id)
                    .expect("a row present is further down");
                let row = self.rows.remove(from);
                self.rows.insert(i, row);
                self.out.push(Out::Moved { from, to: i });
            }
            // A turn settling ends its live call, which redraws only if
            // that changes how the call reads.
            let unlive = Row {
                live: self.rows[i].live,
                ..want.clone()
            };
            let relabelled =
                unlive.live != want.live && self.live_entry(&unlive) != self.live_entry(want);
            let redraw = self.rows[i] != unlive || relabelled || self.dirty_row(want, changed);
            self.rows[i] = want.clone();
            if redraw {
                self.out.push(Out::DataChanged {
                    first: i,
                    last: i,
                    roles: Vec::new(),
                });
            }
            i += 1;
        }
        if self.rows.len() != before {
            self.out.push(Out::CountChanged);
        }
    }

    /// The thread works while a run is under way, since the earliest one
    /// started.
    fn update_working(&mut self) {
        let mut since: Option<DateTime<Utc>> = None;
        for run in self.entities("run").values() {
            if !RUNNING.contains(&text(run, "status")) {
                continue;
            }
            let started = time::time_of(run.get("startedAt"), self.clock.zone)
                .or_else(|| time::time_of(run.get("requestedAt"), self.clock.zone))
                .unwrap_or_else(|| self.clock.now());
            if since.is_none_or(|since| started < since) {
                since = Some(started);
            }
        }
        // The turn's items are the last ones, so this reads no further back
        // than the turn.
        let compacting = since.is_some()
            && self
                .order
                .iter()
                .rev()
                .map(|id| self.entity("turn-item", id))
                .take_while(|item| {
                    RUNNING.contains(&text(self.entity("run", text(item, "runId")), "status"))
                })
                .any(|item| {
                    text(item, "type") == "compaction" && text(item, "status") == "running"
                });
        if (since, compacting) == (self.working_since, self.compacting) {
            return;
        }
        self.working_since = since;
        self.compacting = compacting;
        self.out.push(Out::WorkingChanged);
    }

    /// The user stopped this run here: once it settles its work stays
    /// open, fold and calls, so they see where it stopped. A stop from
    /// elsewhere, or one a restart forgot, folds as any turn does; `toggle`
    /// still closes it.
    pub fn keep_open(&mut self, run_id: &str) {
        if run_id.is_empty() || !self.kept_open.insert(run_id.to_owned()) {
            return;
        }
        // The sets hold what differs from how a row starts, and this run's
        // rows now start open: one opened before (by the user, or by find in
        // thread) must not read as closed.
        self.expanded_folds.remove(run_id);
        let (opened, others) = std::mem::take(&mut self.expanded_groups)
            .into_iter()
            .partition::<HashSet<String>, _>(|row| {
                let first = row.strip_prefix("work:");
                first.is_some_and(|id| text(self.entity("turn-item", id), "runId") == run_id)
            });
        self.expanded_groups = others;
        // Those read as they did, so they are not drawn again.
        for row in &mut self.rows {
            row.starts_open |= opened.contains(&row.id);
        }
        self.restructure(&HashSet::new());
    }

    /// Opens or closes a fold ("fold:<runId>") or a work group
    /// ("work:<itemId>").
    pub fn toggle(&mut self, row_id: &str) {
        if let Some(run_id) = row_id.strip_prefix("fold:") {
            if !self.expanded_folds.remove(run_id) {
                self.expanded_folds.insert(run_id.to_owned());
            }
            self.restructure(&HashSet::new());
            return;
        }
        if row_id.starts_with("subagents:") {
            if !self.open_subagent_groups.remove(row_id) {
                self.open_subagent_groups.insert(row_id.to_owned());
            }
            self.restructure(&HashSet::new());
            return;
        }
        let Some(row) = self.index_of(row_id) else {
            return;
        };
        if self.rows[row].kind == "plan" {
            if !self.expanded_groups.remove(row_id) {
                self.expanded_groups.insert(row_id.to_owned());
            }
            self.out.push(Out::DataChanged {
                first: row,
                last: row,
                roles: vec![Role::Expanded],
            });
            return;
        }
        if self.rows[row].kind != "work" {
            return;
        }
        if !self.expanded_groups.remove(row_id) {
            self.expanded_groups.insert(row_id.to_owned());
        }
        self.out.push(Out::DataChanged {
            first: row,
            last: row,
            roles: vec![Role::Entries, Role::HiddenCount, Role::Expanded],
        });
    }

    /// Opens what hides the entry `entry` (a message's id, or the turn item's
    /// of a plan or a question): its turn's fold, its own, or its group. The
    /// row it is in then; none while no turn loaded has it.
    pub fn reveal(&mut self, entry: &str) -> Option<String> {
        let items = self.entities("turn-item");
        let id = self
            .order
            .iter()
            .find(|id| {
                let item = &items[*id];
                *id == entry || text(item, "messageId") == entry
            })?
            .clone();
        let item = self.entity("turn-item", &id);
        let run = text(item, "runId").to_owned();
        let folds = text(item, "type") != "user_message";
        match self.index_of(&format!("fold:{run}")) {
            Some(at) if !self.row_of_item.contains_key(&id) => {
                if self.rows[at].expanded {
                    return None;
                }
                self.toggle(&format!("fold:{run}"));
            }
            // A turn still at work must not fold it away once it settles.
            None if folds && !self.kept_open.contains(&run) => {
                self.expanded_folds.insert(run);
            }
            _ => {}
        }
        let row = &self.rows[*self.row_of_item.get(&id)?];
        let (row_id, kind) = (row.id.clone(), row.kind);
        match kind {
            // Cut off by a steer: the reply's row is made once it opens.
            "fold" => {
                if !row.expanded {
                    self.toggle(&row_id);
                }
                return Some(id);
            }
            "work" if self.expanded_groups.contains(&row_id) == row.starts_open => {
                self.toggle(&row_id);
            }
            "plan" if !self.expanded_groups.contains(&row_id) => self.toggle(&row_id),
            _ => {}
        }
        Some(row_id)
    }

    /// The first entry at or below row `at`, as find in thread names it.
    pub fn entry_from(&self, at: usize) -> Option<&str> {
        self.rows.iter().skip(at).find_map(|row| {
            let id = match row.items.first() {
                Some(id) => id,
                // A turn's fold stands before the turn's items.
                None => {
                    let run = row.id.strip_prefix("fold:")?;
                    self.order.iter().find(|id| {
                        let item = self.entity("turn-item", id);
                        text(item, "runId") == run && text(item, "type") != "user_message"
                    })?
                }
            };
            let message = text(self.entity("turn-item", id), "messageId");
            Some(if message.is_empty() { id } else { message })
        })
    }

    pub fn index_of(&self, row_id: &str) -> Option<usize> {
        self.rows.iter().position(|r| r.id == row_id)
    }

    pub fn row_count(&self) -> usize {
        self.rows.len()
    }

    pub fn row_id(&self, row: usize) -> Option<&str> {
        self.rows.get(row).map(|r| r.id.as_str())
    }

    /// The text `copy` puts on the clipboard: a message's; none for any
    /// other row.
    pub fn copy_text(&self, row_id: &str) -> Option<String> {
        let at = self.index_of(row_id)?;
        if self.rows[at].kind != "message" {
            return None;
        }
        Some(
            self.data(at, Role::Text)
                .and_then(|v| v.as_str().map(str::to_owned))
                .unwrap_or_default(),
        )
    }

    /// A message row's turn item of `kind` (user_message or
    /// assistant_message).
    fn message_item(&self, row_id: &str, kind: &str) -> Option<&Obj> {
        let row = &self.rows[self.index_of(row_id)?];
        if row.kind != "message" || row.items.is_empty() {
            return None;
        }
        let item = self.entity("turn-item", &row.items[0]);
        (text(item, "type") == kind).then_some(item)
    }

    /// The run an assistant reply's row belongs to once it has finished (a
    /// fork can start from it), else empty.
    pub fn finished_run_of(&self, row_id: &str) -> String {
        let Some(item) = self.message_item(row_id, "assistant_message") else {
            return String::new();
        };
        let run_id = text(item, "runId");
        if text(self.entity("run", run_id), "status") == "completed" {
            run_id.to_owned()
        } else {
            String::new()
        }
    }

    /// Where the thread rewinds to when the user edits from their message
    /// `row_id`: {turn (from 1), checkpointId and scopeId (the checkpoint
    /// the turn before it left), text, attachments}. Empty for any other
    /// row, and without `checkpointId` when no checkpoint precedes it.
    pub fn rewind_point_of(&self, row_id: &str) -> Obj {
        let Some(item) = self.message_item(row_id, "user_message") else {
            return Obj::new();
        };
        let run_id = text(item, "runId");
        let runs = self.entities("run");
        let checkpoints = self.entities("checkpoint");
        // The turn's number: its checkpoint's diff turn, else its place among
        // the runs that started and are still shown.
        let mut turn = diff_turn_of(checkpoints, runs, run_id);
        let ordinal = number(runs.get(run_id).unwrap_or(&NONE), "ordinal");
        if turn <= 0 {
            turn = runs
                .iter()
                .filter(|(id, other)| {
                    number(other, "ordinal") <= ordinal
                        && text(other, "status") != "rolled_back"
                        && (*id == run_id || ever_started(other))
                })
                .count() as i64;
        }
        let mut point = Obj::new();
        point.insert("turn".into(), Json::from(turn));
        point.insert("text".into(), Json::from(text(item, "text")));
        point.insert(
            "attachments".into(),
            Json::Array(array(item, "attachments").to_vec()),
        );
        // The checkpoint to rewind to: the last counted one before this run
        // (a run number one less is not it when a rewound or unfinished run
        // sits between).
        for (id, checkpoint) in diff_checkpoints(checkpoints, runs) {
            let counted_ordinal = runs.get(text(checkpoint, "runId")).map_or_else(
                || number(checkpoint, "appRunOrdinal"),
                |run| number(run, "ordinal"),
            );
            if counted_ordinal >= ordinal {
                break;
            }
            point.insert("checkpointId".into(), Json::from(id.as_str()));
            point.insert("scopeId".into(), Json::from(text(checkpoint, "scopeId")));
        }
        if !point.contains_key("checkpointId") && turn == 1 {
            for (id, checkpoint) in checkpoints {
                if text(checkpoint, "status") != "ready" || int(checkpoint, "appRunOrdinal") != 0 {
                    continue;
                }
                // Before the first turn it is the thread's baseline, which
                // has no turn.
                if is_number(checkpoint.get("appRunOrdinal")) || text(checkpoint, "runId") != run_id
                {
                    continue;
                }
                point.insert("checkpointId".into(), Json::from(id.as_str()));
                point.insert("scopeId".into(), Json::from(text(checkpoint, "scopeId")));
            }
        }
        point
    }

    /// The checkpoint an agent reply's settled turn left, to revert the
    /// thread to: {checkpointId, scopeId, turn} (turn counts from 1), or
    /// empty.
    pub fn checkpoint_of(&self, row_id: &str) -> Obj {
        let Some(item) = self.message_item(row_id, "assistant_message") else {
            return Obj::new();
        };
        let run_id = text(item, "runId");
        let run = self.entity("run", run_id);
        if !settled(text(run, "status")) {
            return Obj::new();
        }
        for (id, checkpoint) in self.entities("checkpoint") {
            if text(checkpoint, "runId") != run_id || text(checkpoint, "status") != "ready" {
                continue;
            }
            // The MC's turn number (the diff panel's). A ready checkpoint
            // that does not count as a diff turn (its run never completed)
            // has no point at all: its callers read turn 0 as "the shown or
            // latest turn", so Revert and Open diff would act on a
            // different turn.
            let turn = diff_turn_of(self.entities("checkpoint"), self.entities("run"), run_id);
            if turn <= 0 {
                return Obj::new();
            }
            let mut point = Obj::new();
            point.insert("checkpointId".into(), Json::from(id.as_str()));
            point.insert("scopeId".into(), Json::from(text(checkpoint, "scopeId")));
            point.insert("turn".into(), Json::from(turn));
            return point;
        }
        Obj::new()
    }

    /// Asks for an image's address ([`Out::AttachmentWanted`]) unless one
    /// that still works is known or on its way; its row's `attachments`
    /// carry it once `set_attachment_url` lands.
    pub fn load_attachment(&mut self, id: &str) {
        if let Some(known) = self.attachment_urls.get(id)
            && known
                .expires_at
                .is_none_or(|expires| expires > self.clock.now())
        {
            return;
        }
        self.attachment_urls
            .insert(id.to_owned(), AttachmentUrl::default());
        self.out.push(Out::AttachmentWanted(id.to_owned()));
    }

    /// The address the MC signed for an image, while one is known.
    pub fn attachment_address(&self, id: &str) -> Option<&str> {
        self.attachment_urls
            .get(id)
            .map(|known| known.url.as_str())
            .filter(|url| !url.is_empty())
    }

    /// The address the MC signed for an image and when it stops working;
    /// an empty one when the MC had none, so the next ask tries again.
    pub fn set_attachment_url(&mut self, id: &str, url: &str, expires_at: Option<DateTime<Utc>>) {
        self.out.push(Out::AttachmentSigned {
            id: id.to_owned(),
            url: url.to_owned(),
        });
        if url.is_empty() {
            self.attachment_urls.remove(id);
            return;
        }
        let was = self.attachment_urls.insert(
            id.to_owned(),
            AttachmentUrl {
                url: url.to_owned(),
                expires_at,
            },
        );
        let icon = id.starts_with("native-app-icon:");
        if icon || id.starts_with("workspace-file:") {
            // An app's icon or an image a call viewed: the work groups with
            // a call on screen that shows it, unless its address is the one
            // they already show.
            if was.is_some_and(|was| {
                was.url == url && was.expires_at.is_some_and(|e| e > self.clock.now())
            }) {
                return;
            }
            let key = if icon { "iconId" } else { "imageId" };
            let changed: Vec<usize> = (0..self.rows.len())
                .filter(|&at| {
                    self.rows[at].kind == "work"
                        && self.data(at, Role::Entries).is_some_and(|entries| {
                            entries
                                .as_array()
                                .is_some_and(|all| all.iter().any(|e| e[key] == id))
                        })
                })
                .collect();
            for at in changed {
                self.out.push(Out::DataChanged {
                    first: at,
                    last: at,
                    roles: vec![Role::Entries],
                });
            }
            return;
        }
        for (at, row) in self.rows.iter().enumerate() {
            if row.kind != "message" {
                continue;
            }
            let first = row.items.first().map_or("", String::as_str);
            let item = self.entity("turn-item", first);
            if array(item, "attachments")
                .iter()
                .any(|a| text(as_object(a), "id") == id)
            {
                self.out.push(Out::DataChanged {
                    first: at,
                    last: at,
                    roles: vec![Role::Attachments],
                });
                return;
            }
        }
    }

    // --- Rows ------------------------------------------------------------------------

    /// A work group's latest call as its live row draws it, or Null.
    fn live_entry(&self, row: &Row) -> Json {
        let Some(last) = row.items.last().filter(|_| row.kind == "work") else {
            return Json::Null;
        };
        let live = row.live && self.expanded_groups.contains(&row.id) == row.starts_open;
        self.entry(self.entity("turn-item", last), live)
    }

    /// One tool call of a work group (apps/tui/src/orchestrationV2Adapter.ts
    /// itemSummary); `live`, the running turn's latest, which a command
    /// names by its program ("Ran git").
    /// Whether `item` is a plugin's notice offering to stop its run, while
    /// that run works.
    fn offers_stop(&self, item: &Obj) -> bool {
        text(item, "type") == "system_notice"
            && item
                .get("actions")
                .and_then(Json::as_array)
                .is_some_and(|actions| actions.iter().any(|a| a == "interrupt"))
            && RUNNING.contains(&text(self.entity("run", text(item, "runId")), "status"))
    }

    fn entry(&self, item: &Obj, live: bool) -> Json {
        let kind = text(item, "type");
        let status = text(item, "status");
        let title = text(item, "title").trim();
        let mut entry = Obj::new();
        entry.insert("id".into(), Json::from(text(item, "id")));
        entry.insert("type".into(), Json::from(kind));
        entry.insert("status".into(), Json::from(status));
        // A call the provider finished whose result says it failed reads as
        // failed.
        let status_label = if status == "completed" && summary::call_failed(item) {
            "Failed"
        } else {
            call_status_label(status)
        };
        entry.insert("statusLabel".into(), Json::from(status_label));
        entry.insert("icon".into(), Json::from(icon_of(item)));
        entry.insert(
            "time".into(),
            Json::from(self.stamp(item_time(item, &self.clock))),
        );
        // A website's, an integration's or an app's own icon, drawn over
        // the kind's until it loads (ToolActivityIconView): an address for
        // each appearance, or an app's icon the environment serves, signed
        // like an attachment.
        let tool_icon = {
            let direct = object(item, "toolIcon");
            if direct.is_empty() {
                object(object(item, "toolSource"), "icon")
            } else {
                direct
            }
        };
        let mut icon_url = String::new();
        let mut icon_url_dark = String::new();
        let mut icon_id = String::new();
        match text(tool_icon, "_tag") {
            "website" => {
                icon_url = website_icon_url(tool_icon, false);
                icon_url_dark = website_icon_url(tool_icon, true);
            }
            "themed-logo" => {
                icon_url = explicit_icon_url(tool_icon.get("logoUrl"));
                let dark = explicit_icon_url(tool_icon.get("logoUrlDark"));
                icon_url_dark = if dark.is_empty() {
                    icon_url.clone()
                } else {
                    dark
                };
            }
            "native-app" => {
                if let Some(app @ Json::Object(_)) = tool_icon.get("app") {
                    let id = format!(
                        "native-app-icon:{}",
                        serde_json::to_string(app).unwrap_or_default()
                    );
                    let signed = self
                        .attachment_urls
                        .get(&id)
                        .filter(|known| known.expires_at.is_some_and(|e| e > self.clock.now()))
                        .map_or("", |known| known.url.as_str())
                        .to_owned();
                    icon_id = id;
                    icon_url = signed.clone();
                    icon_url_dark = signed;
                }
            }
            _ => {}
        }
        entry.insert("iconUrl".into(), Json::from(icon_url));
        entry.insert("iconUrlDark".into(), Json::from(icon_url_dark));
        entry.insert("iconId".into(), Json::from(icon_id));
        let mut label: String;
        let mut detail = String::new();
        match kind {
            "reasoning" => {
                let thinking = flag(item, "streaming") || status == "running";
                detail = text(item, "text").to_owned();
                let line = if thinking {
                    String::new()
                } else {
                    thought_line(&detail)
                };
                label = if thinking {
                    "Thinking".into()
                } else if line.is_empty() {
                    "Thought".into()
                } else {
                    line
                };
            }
            "command_execution" => {
                let command = summary::command_display_text(text(item, "input"));
                label = if command.is_empty() {
                    "Ran command".into()
                } else {
                    command.clone()
                };
                if live {
                    // The running turn's latest command, named by its program
                    // and how it went.
                    let program = command_label::command_program_name(text(item, "input"));
                    label = format!(
                        "{} {}",
                        if status_label.is_empty() {
                            "Ran"
                        } else {
                            status_label
                        },
                        if program.is_empty() {
                            "command"
                        } else {
                            program.as_str()
                        }
                    );
                }
                detail = text(item, "output").to_owned();
                // An output that only echoes the command says nothing new.
                if repeats_command(&detail, &[text(item, "input"), command.as_str()]) {
                    detail.clear();
                }
                entry.insert("command".into(), Json::from(text(item, "input")));
                if is_number(item.get("exitCode")) {
                    entry.insert("exitCode".into(), Json::from(int(item, "exitCode")));
                }
            }
            "file_change" => {
                let root = self
                    .workspace_root
                    .as_ref()
                    .map(|root| root())
                    .unwrap_or_default();
                label = workspace_path(text(item, "fileName"), &root);
                entry.insert("path".into(), Json::from(text(item, "fileName")));
                detail = format!("+{} -{}", int(item, "additions"), int(item, "deletions"));
                // The turn's diff names it as the checkpoint does: relative
                // to the project.
                entry.insert("diffPath".into(), Json::from(label.as_str()));
                if is_number(item.get("additions")) || is_number(item.get("deletions")) {
                    entry.insert("additions".into(), Json::from(int(item, "additions")));
                    entry.insert("deletions".into(), Json::from(int(item, "deletions")));
                }
                // What each change did, a rename with where the file came
                // from.
                let changes: Vec<Json> = array(item, "changes")
                    .iter()
                    .map(|change| {
                        let change = as_object(change);
                        let from = text(change, "oldPath");
                        Json::from(format!(
                            "{} {}{}",
                            text(change, "operation"),
                            if from.is_empty() {
                                String::new()
                            } else {
                                format!("{} › ", workspace_path(from, &root))
                            },
                            workspace_path(text(change, "path"), &root)
                        ))
                    })
                    .collect();
                entry.insert("changes".into(), Json::Array(changes));
            }
            "file_search" => {
                // What it looked for; a read's file (an ACP agent's `read`).
                label = if summary::is_file_read(item) {
                    "Read file"
                } else {
                    "Searched files"
                }
                .into();
                detail = text(item, "pattern").to_owned();
                // Where each match is, as "path:line:column", with its line.
                let root = self
                    .workspace_root
                    .as_ref()
                    .map(|root| root())
                    .unwrap_or_default();
                let matches: Vec<Json> = array(item, "results")
                    .iter()
                    .map(|result| {
                        let result = as_object(result);
                        let mut location = workspace_path(text(result, "fileName"), &root);
                        if is_number(result.get("line")) {
                            location += &format!(":{}", int(result, "line"));
                            if is_number(result.get("column")) {
                                location += &format!(":{}", int(result, "column"));
                            }
                        }
                        json!({"location": location,
                               "preview": text(result, "preview").trim()})
                    })
                    .collect();
                entry.insert("matches".into(), Json::Array(matches));
            }
            "web_search" => {
                label = "Searched the web".into();
                detail = array(item, "patterns")
                    .iter()
                    .map(|p| p.as_str().unwrap_or(""))
                    .collect::<Vec<_>>()
                    .join("\n");
                // A result links to its page only at a web address; any other
                // stays text.
                let results: Vec<Json> = array(item, "results")
                    .iter()
                    .map(|result| {
                        let result = as_object(result);
                        let title = text(result, "title").trim();
                        let address = text(result, "url").trim();
                        let shown = if !title.is_empty() {
                            title
                        } else if !address.is_empty() {
                            address
                        } else {
                            "Search result"
                        };
                        json!({"title": shown, "url": safe_web_address(address)})
                    })
                    .collect();
                entry.insert("results".into(), Json::Array(results));
            }
            "dynamic_tool" => {
                label = match item.get("toolName") {
                    Some(Json::String(name)) => name.clone(),
                    _ => "Used tool".into(),
                };
                let named = summary::hal_c2_tool_display_name(&label);
                if !named.is_empty() {
                    label = named;
                }
                // Its input; a result's body is not shown.
                match item.get("input") {
                    Some(Json::Object(input)) if !input.is_empty() => {
                        detail = indented(input).trim().to_owned();
                    }
                    Some(Json::String(input)) => detail = input.clone(),
                    _ => {}
                }
                // An image the agent looked at: shown only from the
                // workspace, else its path.
                let viewed = text(item, "viewedImagePath");
                if !viewed.is_empty() {
                    let root = self
                        .workspace_root
                        .as_ref()
                        .map(|root| root())
                        .unwrap_or_default();
                    let image = workspace_image(viewed, &root);
                    entry.insert("viewedPath".into(), Json::from(viewed));
                    if !image.is_empty() {
                        let id = format!("workspace-file:{image}");
                        let url = self
                            .attachment_urls
                            .get(&id)
                            .filter(|known| known.expires_at.is_some_and(|e| e > self.clock.now()))
                            .map_or("", |known| known.url.as_str());
                        entry.insert("imageUrl".into(), Json::from(url));
                        entry.insert("imageId".into(), Json::from(id));
                    }
                }
            }
            "approval_request" | "user_input_request" => {
                // Answered in the composer; the row records the ask.
                let approval = kind == "approval_request";
                label = if approval {
                    "Approval requested"
                } else {
                    "Input requested"
                }
                .into();
                detail = if approval {
                    text(item, "prompt").to_owned()
                } else {
                    array(item, "questions")
                        .iter()
                        .map(|q| text(as_object(q), "question"))
                        .collect::<Vec<_>>()
                        .join("\n")
                };
                // Answered: what the user said, and what they told the agent
                // when they declined an approval.
                if !approval && let Some(Json::Object(answer)) = item.get("questionAnswer") {
                    entry.insert("preview".into(), Json::from(answer_preview(answer)));
                }
                let reply = text(item, "feedback").trim();
                if approval && !reply.is_empty() {
                    entry.insert("preview".into(), Json::from(format!("You said: {reply}")));
                }
                let request = self.entity("runtime-request", text(item, "requestId"));
                if text(request, "decision") == "decline" {
                    entry.insert("statusLabel".into(), Json::from("Declined"));
                } else if text(request, "status") == "pending" {
                    entry.insert(
                        "statusLabel".into(),
                        Json::from(if approval {
                            "Waiting for approval"
                        } else {
                            "Waiting for an answer"
                        }),
                    );
                }
            }
            "todo_list" => {
                label = "Updated plan".into();
                detail = array(item, "steps")
                    .iter()
                    .map(|step| {
                        let step = as_object(step);
                        let done = text(step, "status") == "completed";
                        format!("{}{}", if done { "✓ " } else { "○ " }, text(step, "text"))
                    })
                    .collect::<Vec<_>>()
                    .join("\n");
            }
            "run_interrupt_request" => {
                label = "Interrupt requested".into();
                detail = text(item, "message").to_owned();
            }
            "run_interrupt_result" => {
                label = "Run interrupted".into();
                detail = text(item, "message").to_owned();
            }
            "system_notice" => {
                label = text(item, "message").to_owned();
                // A plugin's titled notice keeps its message as the detail
                // (Host.notice).
                if !title.is_empty() && title != label {
                    detail = label.clone();
                }
                // Stop names the notice's run (the composer's interrupt).
                if self.offers_stop(item) {
                    entry.insert("interrupt".into(), Json::from(text(item, "runId")));
                }
                // A host the agent sandbox refused, until the user allows it
                // (HalC2.AgentSandbox.Refusals).
                let allows = item
                    .get("actions")
                    .and_then(Json::as_array)
                    .is_some_and(|actions| actions.iter().any(|a| a == "allowHost"));
                if allows && item.get("allowed").and_then(Json::as_bool) != Some(true) {
                    entry.insert("allowHost".into(), Json::from(text(item, "sandboxHost")));
                }
            }
            _ => label = kind.to_owned(),
        }
        if !title.is_empty() && kind != "reasoning" {
            label = title.to_owned();
        }
        entry.insert("label".into(), Json::from(label));
        entry.insert("detail".into(), Json::from(detail));
        // Work HAL-C2 recorded rather than the agent, and where inherited
        // work came from.
        let inherited = self.inherited_runs().contains(text(item, "runId"));
        let visibility = if item.get("synthetic").and_then(Json::as_bool) == Some(true) {
            "Synthetic"
        } else if inherited {
            "Inherited"
        } else {
            ""
        };
        entry.insert("visibility".into(), Json::from(visibility));
        let source = if inherited {
            self.forked_from()
        } else {
            String::new()
        };
        entry.insert("source".into(), Json::from(source));
        Json::Object(entry)
    }

    /// Whether a subagent group is still going, so a span over it ticks.
    pub fn spans_ticking(&self) -> bool {
        for row in &self.rows {
            if row.kind != "subagents" {
                continue;
            }
            let members: Vec<Obj> = row.items.iter().map(|id| self.subagent_of(id)).collect();
            let members: Vec<&Obj> = members.iter().collect();
            if summary::group_span(&members).live {
                return true;
            }
        }
        false
    }

    pub fn tick_spans(&mut self) {
        for (row, shown) in self.rows.iter().enumerate() {
            if shown.kind != "subagents" {
                continue;
            }
            let members: Vec<Obj> = shown.items.iter().map(|id| self.subagent_of(id)).collect();
            let members: Vec<&Obj> = members.iter().collect();
            if summary::group_span(&members).live {
                self.out.push(Out::DataChanged {
                    first: row,
                    last: row,
                    roles: vec![Role::Span],
                });
            }
        }
    }

    /// Turn item `id` with its subagent's fields over it (subagentOf): the
    /// entity moves on after the launch, and keeps only what it has said.
    fn subagent_of(&self, id: &str) -> Obj {
        let mut agent = self.entity("turn-item", id).clone();
        let subagent = text(&agent, "subagentId").to_owned();
        for (key, value) in self.entity("subagent", &subagent) {
            if key != "id" && !value.is_null() {
                agent.insert(key.clone(), value.clone());
            }
        }
        let (status, _) = summary::subagent_standing(
            self.entity("subagent", &subagent),
            self.entity("turn-item", id),
        );
        let status = Json::from(status);
        agent.insert("status".into(), status);
        agent
    }

    /// The card of a subagent the user opened, the same on either desktop
    /// (SubagentCard, subagent-card.tsx): {} unless `row_id` names a
    /// subagent. Read of its entity, which moves on after the turn item.
    pub fn subagent_card(&self, row_id: &str) -> Obj {
        let Some(at) = self.index_of(row_id) else {
            return Obj::new();
        };
        let row = &self.rows[at];
        if row.kind != "subagent" {
            return Obj::new();
        }
        let agent = self.subagent_of(row.items.first().map_or("", String::as_str));
        let status = text(&agent, "status");
        let mut card = Obj::new();
        let model = text(&agent, "model").trim();
        card.insert(
            "model".into(),
            Json::from(if model.is_empty() {
                "Not reported".to_owned()
            } else {
                self.model_name(text(&agent, "providerInstanceId"), model)
            }),
        );
        // How long it has worked, or worked.
        let started = time::time_of(agent.get("startedAt"), self.clock.zone);
        let completed = time::time_of(agent.get("completedAt"), self.clock.zone);
        let until = match completed {
            Some(done) if !summary::subagent_live(status) => done,
            _ => self.clock.now(),
        };
        card.insert(
            "elapsed".into(),
            Json::from(started.map_or_else(String::new, |start| {
                summary::format_elapsed((until - start).num_seconds())
            })),
        );
        // Where it works, where that is not where its parent does.
        let parent = self.thread_row_of(self.own_thread_id());
        let child = self.thread_row_of(text(&agent, "childThreadId"));
        let project = text(&child, "projectId");
        card.insert(
            "project".into(),
            Json::from(match &self.project_title {
                Some(title) if !project.is_empty() && project != text(&parent, "projectId") => {
                    title(project)
                }
                _ => String::new(),
            }),
        );
        let branch = text(&child, "branch");
        let worktree = text(&child, "worktreePath");
        let place = if !branch.is_empty() && branch != text(&parent, "branch") {
            branch.to_owned()
        } else if branch.is_empty()
            && !worktree.is_empty()
            && worktree != text(&parent, "worktreePath")
        {
            std::path::Path::new(worktree.trim_end_matches('/'))
                .file_name()
                .map(|name| name.to_string_lossy().into_owned())
                .unwrap_or_default()
        } else {
            String::new()
        };
        card.insert("place".into(), Json::from(place));
        // Its answer once it ended, else its latest word (subagentDetailPreview).
        let preview = summary::subagent_detail(
            summary::subagent_settled(status),
            text(&agent, "progress"),
            text(&agent, "result"),
        );
        let mut preview = preview.split_whitespace().collect::<Vec<_>>().join(" ");
        if preview.chars().count() > 280 {
            preview = format!("{}…", preview.chars().take(280).collect::<String>());
        }
        card.insert("preview".into(), Json::from(preview));
        card
    }

    /// A row's role; None (undefined) where the row has none.
    pub fn data(&self, at: usize, role: Role) -> Option<Json> {
        let row = self.rows.get(at)?;
        match role {
            Role::Id => return Some(Json::from(row.id.as_str())),
            Role::Kind => return Some(Json::from(row.kind)),
            _ => {}
        }
        if row.kind == "fold" {
            return match role {
                Role::Title => Some(Json::from(row.label.as_str())),
                Role::HiddenCount => Some(Json::from(row.hidden)),
                Role::Expanded => Some(Json::from(row.expanded)),
                Role::Time => Some(Json::from(self.stamp(row.at))),
                _ => None,
            };
        }
        if row.kind == "thinking" {
            return match role {
                Role::Title => Some(Json::from("Thinking")),
                Role::Icon => Some(Json::from("brain")),
                _ => None,
            };
        }
        if row.kind == "work" {
            let expanded = self.expanded_groups.contains(&row.id) != row.starts_open;
            // A summarized group collapses into its summary alone.
            let shown = if row.summarized {
                0
            } else {
                VISIBLE_WORK_ENTRIES
            };
            return match role {
                Role::Expanded => Some(Json::from(expanded)),
                Role::HiddenCount => Some(Json::from(row.items.len().saturating_sub(shown))),
                // Every call counts, not only those on screen: a folded
                // notice keeps its Stop.
                Role::StopRun => Some(Json::from(
                    row.items
                        .iter()
                        .map(|id| self.entity("turn-item", id))
                        .find(|item| self.offers_stop(item))
                        .map_or("", |item| text(item, "runId")),
                )),
                Role::Entries => {
                    let first = if expanded {
                        0
                    } else {
                        row.items.len().saturating_sub(shown)
                    };
                    let last = row.items.len().saturating_sub(1);
                    Some(Json::Array(
                        row.items
                            .iter()
                            .enumerate()
                            .skip(first)
                            .map(|(i, id)| {
                                let live = row.live && !expanded && i == last;
                                self.entry(self.entity("turn-item", id), live)
                            })
                            .collect(),
                    ))
                }
                Role::Summary | Role::SummaryFailed => {
                    let summary = if row.summarized {
                        summary::summarize(row.items.iter().map(|id| self.entity("turn-item", id)))
                    } else {
                        summary::GroupSummary::default()
                    };
                    Some(if role == Role::Summary {
                        Json::from(summary.text)
                    } else {
                        Json::from(summary.failed)
                    })
                }
                _ => None,
            };
        }

        let synthetic = Obj::new();
        let item = match &row.item {
            Some(item) => item,
            None if row.items.is_empty() => &synthetic,
            None => self.entity("turn-item", row.items.first().map_or("", String::as_str)),
        };
        let kind = text(item, "type");
        // A subagents group's members, as their turn items read now.
        let members: Vec<Obj> = if row.kind == "subagents" {
            row.items.iter().map(|id| self.subagent_of(id)).collect()
        } else {
            Vec::new()
        };
        let members: Vec<&Obj> = members.iter().collect();
        // A subagent's row follows its entity, which moves on after the
        // turn item.
        let agent = if row.kind == "subagent" {
            self.entity("subagent", text(item, "subagentId"))
        } else {
            &NONE
        };
        let (status, waiting_on) = summary::subagent_standing(agent, item);
        let failure = object(item, "failure");
        let usage_limit = text(failure, "class") == "usage_limit";
        let value: Json = match role {
            Role::Author => Json::from(if kind == "user_message" {
                "user"
            } else {
                "assistant"
            }),
            Role::Streaming => Json::from(flag(item, "streaming")),
            Role::Status => Json::from(status),
            Role::Marker => Json::from(intent_marker(text(item, "inputIntent"))),
            Role::Intent => Json::from(text(item, "inputIntent")),
            Role::Attribution => {
                // Only a user message has a sender. Nor is what the agent
                // was sent for itself anyone's message (notice_of).
                if kind != "user_message" || row.kind != "message" {
                    Json::from("")
                } else if sent_by_scheduled_task(item) {
                    Json::from("Sent by automation")
                } else if text(item, "createdBy") == "agent" {
                    let sender = text(item, "senderThreadId");
                    let title = match &self.thread_titles {
                        Some(title_of) if !sender.is_empty() => title_of(sender),
                        _ => String::new(),
                    };
                    Json::from(if title.is_empty() {
                        "Sent by another agent".to_owned()
                    } else {
                        format!("From {title}")
                    })
                } else {
                    Json::from("")
                }
            }
            Role::Thread => {
                if row.kind == "subagent" {
                    Json::from(text(item, "childThreadId"))
                } else if kind == "fork" && text(object(item, "source"), "type") == "run" {
                    Json::from(text(object(item, "source"), "threadId"))
                } else if kind == "thread_created" || kind == "fork" {
                    Json::from(text(item, "targetThreadId"))
                } else if kind == "user_message" && text(item, "createdBy") == "agent" {
                    // Only a thread this environment knows opens.
                    let sender = text(item, "senderThreadId");
                    let known = !sender.is_empty()
                        && self
                            .thread_titles
                            .as_ref()
                            .is_some_and(|title_of| !title_of(sender).is_empty());
                    Json::from(if known && legacy_automation_prefix(item) == 0 {
                        sender
                    } else {
                        ""
                    })
                } else if row.kind == "marker" {
                    // A finished worker's notification opens the worker's thread.
                    Json::from(
                        summary::notice_of(item)
                            .map(|notice| notice.worker_thread_id)
                            .unwrap_or_default(),
                    )
                } else {
                    Json::from("")
                }
            }
            Role::PullRequestUrl => Json::from(if row.kind == "message" {
                pull_request_url(text(item, "text"))
            } else {
                String::new()
            }),
            Role::Model => Json::from(if row.kind == "subagent" {
                summary::subagent_model_name(text(agent, "model"))
            } else {
                String::new()
            }),
            Role::Meta => Json::from(row.meta),
            Role::ServedModel => Json::from(row.served.as_str()),
            Role::MessageId => Json::from(if kind == "assistant_message" {
                text(item, "messageId")
            } else {
                ""
            }),
            Role::Icon => Json::from(if row.kind == "message" || row.kind == "plan" {
                ""
            } else {
                icon_of(item)
            }),
            Role::Time => Json::from(self.stamp(self.row_time(row))),
            Role::StatusLabel => Json::from(if row.kind == "subagent" {
                summary::subagent_label(status, waiting_on)
            } else {
                ""
            }),
            Role::AgentState => Json::from(if row.kind == "subagent" {
                summary::agent_state(status, waiting_on)
            } else {
                ""
            }),
            Role::Title => match row.kind {
                "plan" => Json::from(plan_title(text(item, "markdown"))),
                "marker" => Json::from(marker_title(item)),
                "notice" => Json::from(notice_lines(item).0),
                // The MC names what it recorded ("Provider retry"); a plain
                // failure is an error.
                "error" if usage_limit => {
                    // One line, the wait named by when it ends.
                    let reset =
                        self.upcoming(time::time_of(failure.get("resetAt"), self.clock.zone));
                    Json::from(if reset.is_empty() {
                        "Usage limit reached.".to_owned()
                    } else {
                        format!("Usage limit reached. Retry after {reset}.")
                    })
                }
                "error" => Json::from(match text(item, "title") {
                    "" => "Error",
                    title => title,
                }),
                "subagent" => {
                    Json::from(match summary::subagent_title(text(item, "title").trim()) {
                        title if title.is_empty() => "Subagent".to_owned(),
                        title => title,
                    })
                }
                "subagents" => Json::from(if members.len() == 1 {
                    "1 subagent".to_owned()
                } else {
                    format!("{} subagents", members.len())
                }),
                // A thread the turn created, as a card after its last reply.
                "resource" if kind == "thread_created" => Json::from(match text(item, "title") {
                    "" => "Created thread",
                    title => title,
                }),
                "resource" => {
                    let resources = array(item, "resources");
                    Json::from(if resources.len() > 1 {
                        format!("Seeded {} items", resources.len())
                    } else {
                        match array(item, "resources")
                            .first()
                            .map(|r| text(as_object(r), "kind"))
                        {
                            Some("page") => "Page".to_owned(),
                            Some("file") => "File".to_owned(),
                            _ => "Thread".to_owned(),
                        }
                    })
                }
                _ => return None,
            },
            Role::Text => match row.kind {
                "subagents" => {
                    let statuses: Vec<&str> = members.iter().map(|m| text(m, "status")).collect();
                    Json::from(summary::summarize_statuses(&statuses))
                }
                "resource" => {
                    let resources = array(item, "resources");
                    if resources.is_empty() {
                        Json::from(marker_detail(item))
                    } else {
                        Json::from(
                            resources
                                .iter()
                                .filter(|r| !text(as_object(r), "summary").is_empty())
                                .map(|r| text(as_object(r), "summary"))
                                .collect::<Vec<_>>()
                                .join(" "),
                        )
                    }
                }
                "plan" => Json::from(plan_body(text(item, "markdown"))),
                "marker" => Json::from(marker_detail(item)),
                "notice" => Json::from(notice_lines(item).1),
                // The agent's own sentence stays in the conversation.
                "error" if usage_limit => Json::from(""),
                "error" => Json::from(text(failure, "message")),
                "subagent" => {
                    let field = |name: &str| {
                        if agent.contains_key(name) {
                            text(agent, name)
                        } else {
                            text(item, name)
                        }
                    };
                    let detail = summary::subagent_detail(
                        summary::subagent_settled(status),
                        field("progress"),
                        field("result"),
                    );
                    Json::from(if detail.is_empty() {
                        summary::plain_detail(text(item, "prompt"))
                    } else {
                        detail
                    })
                }
                _ if kind == "user_message" => {
                    Json::from(&text(item, "text")[legacy_automation_prefix(item)..])
                }
                _ => Json::from(text(item, "text")),
            },
            Role::Warning => Json::from(row.kind == "error" && usage_limit),
            Role::Preview => Json::from(if row.kind == "plan" {
                plan_preview(text(item, "markdown"))
            } else {
                String::new()
            }),
            Role::Action => Json::from(if row.kind == "resource" && kind == "thread_created" {
                "Open chat"
            } else if kind == "fork" {
                if text(object(item, "source"), "type") == "run" {
                    "Open source conversation"
                } else {
                    "Open fork"
                }
            } else if kind == "thread_created" && !text(item, "targetThreadId").is_empty() {
                "Open chat"
            } else {
                ""
            }),
            Role::Visibility => {
                // Work HAL-C2 recorded rather than the agent, or a fork
                // carried over from its source.
                Json::from(
                    if item.get("synthetic").and_then(Json::as_bool) == Some(true) {
                        "Synthetic"
                    } else if self.inherited_runs().contains(text(item, "runId")) {
                        "Inherited"
                    } else {
                        ""
                    },
                )
            }
            Role::Source => Json::from(if self.inherited_runs().contains(text(item, "runId")) {
                self.forked_from()
            } else {
                String::new()
            }),
            Role::Handoff => {
                if kind != "handoff" {
                    Json::Array(Vec::new())
                } else {
                    Json::Array(self.handoff_ends(item))
                }
            }
            Role::Avatars => {
                if row.kind != "subagents" {
                    Json::Array(Vec::new())
                } else {
                    Json::Array(
                        members
                            .iter()
                            .take(3)
                            .map(|member| {
                                json!({"title": summary::subagent_title(text(member, "title").trim()),
                                       "status": text(member, "status")})
                            })
                            .collect(),
                    )
                }
            }
            Role::More => Json::from(if row.kind == "subagents" {
                members.len().saturating_sub(3)
            } else {
                0
            }),
            Role::Span => {
                if row.kind != "subagents" {
                    Json::from("")
                } else {
                    let span = summary::group_span(&members);
                    let end = if span.live {
                        Some(self.clock.now())
                    } else {
                        span.end
                    };
                    Json::from(match (span.start, end) {
                        (Some(start), Some(end)) if end >= start => {
                            summary::format_elapsed((end - start).num_seconds())
                        }
                        _ => String::new(),
                    })
                }
            }
            // Only a work group offers to stop a run.
            Role::StopRun => Json::from(""),
            Role::ScheduledTask => Json::from(if kind == "user_message" && row.kind == "message" {
                scheduled_task_of(item)
            } else {
                ""
            }),
            Role::Attachments => {
                let mut images = Vec::new();
                if kind == "user_message" {
                    for attachment in array(item, "attachments") {
                        let attachment = as_object(attachment);
                        if text(attachment, "type") != "image" {
                            continue;
                        }
                        let id = text(attachment, "id");
                        let url = self
                            .attachment_urls
                            .get(id)
                            .filter(|known| known.expires_at.is_some_and(|e| e > self.clock.now()))
                            .map_or("", |known| known.url.as_str());
                        let mut image = serde_json::json!({
                            "id": id,
                            "name": text(attachment, "name"),
                            "url": url,
                        });
                        // A Snap Shot's capture: its tree as JSON, or its flat text.
                        let source = as_object(attachment.get("source").unwrap_or(&Json::Null));
                        let tree = source.get("accessibility").and_then(Json::as_object);
                        let flat_tree = tree.is_some_and(|t| text(t, "format") == "flat-text");
                        let access = match tree {
                            Some(tree) if !tree.is_empty() && !flat_tree => Some((
                                "json",
                                serde_json::to_string_pretty(tree).unwrap_or_default(),
                            )),
                            _ => {
                                let flat = match tree {
                                    Some(tree) if flat_tree => text(tree, "text"),
                                    _ => text(source, "accessibleText"),
                                };
                                (!flat.is_empty()).then(|| ("text", flat.to_owned()))
                            }
                        };
                        if let Some((format, access_text)) = access {
                            image["accessFormat"] = Json::from(format);
                            image["accessText"] = Json::from(access_text);
                        }
                        images.push(image);
                    }
                }
                Json::Array(images)
            }
            Role::SentFiles => {
                let mut files = Vec::new();
                if kind == "user_message" {
                    for attachment in array(item, "attachments") {
                        let attachment = as_object(attachment);
                        let kind = text(attachment, "type");
                        if kind == "image" {
                            continue;
                        }
                        let name = text(attachment, "name");
                        let detail = if kind == "file" {
                            let size = data_size(int(attachment, "sizeBytes"));
                            match extension_of(name).to_uppercase() {
                                suffix if suffix.is_empty() => size,
                                suffix => format!("{suffix} · {size}"),
                            }
                        } else {
                            String::new()
                        };
                        files.push(serde_json::json!({
                            "id": text(attachment, "id"),
                            "name": name,
                            "detail": detail,
                        }));
                    }
                }
                Json::Array(files)
            }
            Role::Files => {
                let checkpoint = self.entity("turn-item", &row.checkpoint);
                Json::Array(
                    array(checkpoint, "files")
                        .iter()
                        .map(|file| {
                            let file = as_object(file);
                            serde_json::json!({
                                "path": text(file, "path"),
                                "additions": int(file, "additions"),
                                "deletions": int(file, "deletions"),
                            })
                        })
                        .collect(),
                )
            }
            Role::FilesTotal => {
                let checkpoint = self.entity("turn-item", &row.checkpoint);
                match checkpoint.get("filesTotal") {
                    Some(total) => total.clone(),
                    None => {
                        let files = array(checkpoint, "files");
                        let sum = |key| -> i64 {
                            files.iter().map(|file| int(as_object(file), key)).sum()
                        };
                        serde_json::json!({
                            "count": files.len(),
                            "additions": sum("additions"),
                            "deletions": sum("deletions"),
                        })
                    }
                }
            }
            Role::Expanded => {
                return Some(Json::from(match row.kind {
                    "subagents" => self.open_subagent_groups.contains(&row.id),
                    // A long plan opens from its preview.
                    "plan" => self.expanded_groups.contains(&row.id),
                    _ => return None,
                }));
            }
            Role::HiddenCount
            | Role::Entries
            | Role::Summary
            | Role::SummaryFailed
            | Role::Id
            | Role::Kind => return None,
        };
        Some(value)
    }
}
