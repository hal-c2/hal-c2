//! The native sidebar's rules, ported from desktop-qt's SidebarModel: the
//! MC's thread rows in, the `sidebar` view model out. Pure: every clock is
//! passed in.

use std::cell::RefCell;
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use chrono::{
    DateTime, Datelike, Duration, FixedOffset, Local, NaiveDate, NaiveDateTime, NaiveTime, Offset,
    SecondsFormat, TimeZone, Timelike, Utc,
};
use ljos::locale::{DateTime as LocalFields, FormatType, Locale};
use serde_json::{Map, Value, json};

pub mod snooze_options;
pub use snooze_options::SnoozeOption;

const MINUTE_MS: i64 = 60 * 1000;
const HOUR_MS: i64 = 60 * MINUTE_MS;
const DAY_MS: i64 = 24 * HOUR_MS;
const QUEUED_TURN_START_GRACE_MS: i64 = 2 * MINUTE_MS;

/// The settled rows the shelf lists at a time.
pub const SETTLED_PAGE: usize = 50;

pub type Nullable = Option<String>;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct RunSummary {
    pub run_id: String,
    pub status: String,
    pub requested_at: Nullable,
    pub started_at: Nullable,
    pub completed_at: Nullable,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct RuntimeSummary {
    pub status: String,
    pub active_run_id: Nullable,
    pub last_error_class: Nullable,
    pub updated_at: String,
}

/// One thread row of the MC's shell shape, as the sidebar and composer read it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Thread {
    pub environment_id: String,
    pub id: String,
    pub project_id: String,
    pub title: String,
    pub branch: Nullable,
    pub created_at: String,
    pub updated_at: String,
    pub latest_user_message_at: Nullable,
    /// When the user last typed in the thread, as opposed to a wake the
    /// agent's side wrote as the user; the outer None is an MC row that
    /// does not say which messages the user typed.
    pub latest_user_authored_message_at: Option<Nullable>,
    pub archived_at: Nullable,
    pub subagent: bool,
    /// A side chat: a fork that opens beside the thread it asks about.
    pub side_chat: bool,
    pub interaction_mode: String,
    pub runtime_mode: String,
    pub model_selection: Map<String, Value>,
    /// Counts the changes to the thread's model, access and mode; None from
    /// an MC that keeps no count.
    pub selection_revision: Option<i64>,
    pub settled_override: Nullable,
    pub settled_at: Nullable,
    pub unsettled_at: Nullable,
    pub snoozed_until: Nullable,
    pub snoozed_at: Nullable,
    /// The row's own status, and the two times the MC's snooze rule reads,
    /// kept beside the shapes the rest of the sidebar uses: those round
    /// their inputs off (a run the MC never stamped an end on borrows the
    /// row's `updatedAt`, a pending request becomes a pair of flags), and
    /// the rule has to answer what the MC answers for the same row.
    pub status: String,
    pub latest_run_completed_at: Nullable,
    pub pending_user_input_at: Nullable,
    pub pinned_at: Nullable,
    pub pin_order_key: Nullable,
    pub active_order_key: Nullable,
    pub last_visited_at: Nullable,
    /// The machine the thread is on its way to, while a move is under way.
    pub moving_to: Nullable,
    pub latest_run_id: Nullable,
    pub active_run_id: Nullable,
    pub activity_run_status: Nullable,
    pub latest_run: Option<RunSummary>,
    pub runtime: Option<RuntimeSummary>,
    pub has_pending_approvals: bool,
    pub has_pending_user_input: bool,
    pub has_actionable_proposed_plan: bool,
    pub pending_background_tasks: usize,
    /// The plugin that started it and what kind of thread it is to that
    /// plugin; one it keeps unlisted opens by id but is not in the list.
    pub plugin_id: String,
    pub plugin_kind: String,
    pub listed: bool,
}

impl Thread {
    /// `environmentId:threadId`.
    pub fn key(&self) -> String {
        format!("{}:{}", self.environment_id, self.id)
    }

    pub fn project_key(&self) -> String {
        format!("{}:{}", self.environment_id, self.project_id)
    }

    /// [`Thread::key`] into `key`, reusing its allocation.
    pub fn write_key(&self, key: &mut String) {
        key.clear();
        key.push_str(&self.environment_id);
        key.push(':');
        key.push_str(&self.id);
    }

    /// [`Thread::project_key`] into `key`, reusing its allocation.
    pub fn write_project_key(&self, key: &mut String) {
        key.clear();
        key.push_str(&self.environment_id);
        key.push(':');
        key.push_str(&self.project_id);
    }
}

fn string_field(row: &Map<String, Value>, key: &str) -> Nullable {
    row.get(key).and_then(Value::as_str).map(str::to_owned)
}

fn text(row: &Map<String, Value>, key: &str) -> String {
    string_field(row, key).unwrap_or_default()
}

fn present(row: &Map<String, Value>, key: &str) -> bool {
    row.get(key).is_some_and(|v| !v.is_null())
}

fn object<'a>(row: &'a Map<String, Value>, key: &str) -> Option<&'a Map<String, Value>> {
    row.get(key).and_then(Value::as_object)
}

fn terminal_run_status(status: &str) -> bool {
    matches!(
        status,
        "completed" | "interrupted" | "failed" | "cancelled" | "rolled_back"
    )
}

fn active_run_status(status: &str) -> bool {
    matches!(
        status,
        "preparing" | "queued" | "starting" | "running" | "waiting"
    )
}

fn nullable(value: &Nullable) -> Value {
    value.clone().map_or(Value::Null, Value::String)
}

/// Epoch milliseconds of an ISO timestamp, or nothing when it does not
/// parse. One without a zone is local time, as Qt reads it.
pub fn parse_iso(iso: Option<&str>) -> Option<i64> {
    let iso = iso.filter(|s| !s.is_empty())?;
    if let Ok(at) = DateTime::parse_from_rfc3339(iso) {
        return Some(at.timestamp_millis());
    }
    let naive = NaiveDateTime::parse_from_str(iso, "%Y-%m-%dT%H:%M:%S%.f")
        .or_else(|_| NaiveDateTime::parse_from_str(iso, "%Y-%m-%dT%H:%M"))
        .ok()
        .or_else(|| {
            NaiveDate::parse_from_str(iso, "%Y-%m-%d")
                .ok()
                .map(|d| d.and_time(NaiveTime::MIN))
        })?;
    Local
        .from_local_datetime(&naive)
        .earliest()
        .map(|at| at.timestamp_millis())
}

fn parse(iso: &Nullable) -> Option<i64> {
    parse_iso(iso.as_deref())
}

/// `2026-01-05T09:00:00.000Z`.
pub fn format_iso<Tz: TimeZone>(time: &DateTime<Tz>) -> String {
    time.with_timezone(&Utc)
        .to_rfc3339_opts(SecondsFormat::Millis, true)
}

pub fn thread_from_row(environment_id: &str, row: &Map<String, Value>) -> Thread {
    let empty = Map::new();
    let plugin = object(row, "plugin").unwrap_or(&empty);
    let mut thread = Thread {
        environment_id: environment_id.to_owned(),
        id: text(row, "id"),
        project_id: text(row, "projectId"),
        title: text(row, "title"),
        branch: string_field(row, "branch"),
        created_at: text(row, "createdAt"),
        updated_at: text(row, "updatedAt"),
        latest_user_message_at: string_field(row, "latestUserMessageAt"),
        latest_user_authored_message_at: row
            .contains_key("latestUserAuthoredMessageAt")
            .then(|| string_field(row, "latestUserAuthoredMessageAt")),
        archived_at: string_field(row, "archivedAt"),
        subagent: object(row, "lineage")
            .and_then(|l| l.get("relationshipToParent"))
            .and_then(Value::as_str)
            == Some("subagent"),
        side_chat: object(row, "lineage")
            .and_then(|l| l.get("sideChat"))
            .and_then(Value::as_bool)
            .unwrap_or(false),
        interaction_mode: string_field(row, "interactionMode").unwrap_or_else(|| "default".into()),
        runtime_mode: text(row, "runtimeMode"),
        selection_revision: row.get("selectionRevision").and_then(Value::as_i64),
        model_selection: object(row, "modelSelection").cloned().unwrap_or_default(),
        settled_override: string_field(row, "settledOverride"),
        settled_at: string_field(row, "settledAt"),
        unsettled_at: string_field(row, "unsettledAt"),
        snoozed_until: string_field(row, "snoozedUntil"),
        snoozed_at: string_field(row, "snoozedAt"),
        pinned_at: string_field(row, "pinnedAt"),
        pin_order_key: string_field(row, "pinOrderKey"),
        active_order_key: string_field(row, "activeOrderKey"),
        last_visited_at: string_field(row, "lastVisitedAt"),
        moving_to: object(row, "moving").and_then(|m| string_field(m, "label")),
        latest_run_id: string_field(row, "latestRunId"),
        active_run_id: string_field(row, "activeRunId"),
        activity_run_status: string_field(row, "activityRunStatus"),
        has_actionable_proposed_plan: row
            .get("hasActionableProposedPlan")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        pending_background_tasks: row
            .get("pendingBackgroundTasks")
            .and_then(Value::as_array)
            .map_or(0, Vec::len),
        plugin_id: text(plugin, "id"),
        plugin_kind: text(plugin, "kind"),
        listed: plugin
            .get("listed")
            .and_then(Value::as_bool)
            .unwrap_or(true),
        ..Thread::default()
    };
    let status = string_field(row, "status").unwrap_or_else(|| "idle".into());
    thread.status = status.clone();
    thread.latest_run_completed_at = string_field(row, "latestRunCompletedAt");
    if let Some(run_id) = &thread.latest_run_id {
        let completed_at = if row.contains_key("latestRunCompletedAt") {
            thread.latest_run_completed_at.clone()
        } else if status == "idle" || terminal_run_status(&status) {
            // Rows from before the MC stamped completion close the run at updatedAt.
            Some(thread.updated_at.clone())
        } else {
            None
        };
        thread.latest_run = Some(RunSummary {
            run_id: run_id.clone(),
            status: if status == "idle" {
                "completed".into()
            } else {
                status.clone()
            },
            requested_at: string_field(row, "latestRunRequestedAt"),
            started_at: string_field(row, "latestRunStartedAt"),
            completed_at,
        });
    }
    if thread.latest_run_id.is_some() || present(row, "activeProviderThreadId") {
        let last_error_class = string_field(row, "lastErrorClass");
        // Background tasks still open after the run park the runtime at idle
        // ("Waiting"), unless the run stopped on a usage limit: the limit is
        // what needs the user (its recovery actions), the tasks are not.
        let limited = status == "failed" && last_error_class.as_deref() == Some("usage_limit");
        thread.runtime = Some(RuntimeSummary {
            status: if thread.pending_background_tasks > 0 && !limited {
                "idle".into()
            } else {
                thread.activity_run_status.clone().unwrap_or(status)
            },
            active_run_id: thread.active_run_id.clone(),
            last_error_class,
            updated_at: thread.updated_at.clone(),
        });
    }
    if let Some(request) = object(row, "pendingRuntimeRequest") {
        let kind = request.get("kind").and_then(Value::as_str).unwrap_or("");
        thread.has_pending_user_input = kind == "user_input";
        thread.has_pending_approvals = kind != "user_input" && kind != "auth_refresh";
        if thread.has_pending_user_input {
            thread.pending_user_input_at = request
                .get("createdAt")
                .and_then(Value::as_str)
                .map(str::to_owned);
        }
    }
    thread
}

/// Missing and malformed timestamps sort as the epoch.
fn sortable_ms(iso: &Nullable) -> i64 {
    parse(iso).unwrap_or(0)
}

fn sortable(iso: &str) -> i64 {
    parse_iso(Some(iso)).unwrap_or(0)
}

fn compare_identity(left: &Thread, right: &Thread) -> Ordering {
    left.id
        .cmp(&right.id)
        .then_with(|| left.environment_id.cmp(&right.environment_id))
}

/// Orders `threads` by `before(left_ms, right_ms, left, right)`, reading
/// each thread's `ms_of` once rather than at every comparison: desktop-qt's
/// `sortByMs`. Stable.
fn sort_by_ms(
    threads: &mut [&Thread],
    ms_of: impl Fn(&Thread) -> i64,
    before: impl Fn(i64, i64, &Thread, &Thread) -> Ordering,
) {
    let mut order: Vec<(i64, &Thread)> = threads.iter().map(|t| (ms_of(t), *t)).collect();
    order.sort_by(|(left_ms, left), (right_ms, right)| before(*left_ms, *right_ms, left, right));
    for (slot, (_, thread)) in threads.iter_mut().zip(order) {
        *slot = thread;
    }
}

fn sort_pinned(threads: &mut [&Thread]) {
    sort_by_ms(
        threads,
        |t| sortable(&t.created_at),
        |left_ms, right_ms, left, right| {
            // User-arranged keys first, keyless pins newest-created below.
            match (&left.pin_order_key, &right.pin_order_key) {
                (Some(_), None) => return Ordering::Less,
                (None, Some(_)) => return Ordering::Greater,
                (Some(l), Some(r)) if l != r => return l.cmp(r),
                (None, None) if left_ms != right_ms => return right_ms.cmp(&left_ms),
                _ => {}
            }
            compare_identity(left, right)
        },
    );
}

fn sort_active(threads: &mut [&Thread]) {
    sort_by_ms(
        threads,
        |t| sortable(&t.created_at).max(sortable_ms(&t.unsettled_at)),
        |left_ms, right_ms, left, right| {
            // New and reopened threads lead; arranged threads follow their keys.
            match (&left.active_order_key, &right.active_order_key) {
                (None, Some(_)) => return Ordering::Less,
                (Some(_), None) => return Ordering::Greater,
                (Some(l), Some(r)) if l != r => return l.cmp(r),
                (None, None) if left_ms != right_ms => return right_ms.cmp(&left_ms),
                _ => {}
            }
            compare_identity(left, right)
        },
    );
}

/// Settled rows are history: they order by when the work ended.
fn settled_timestamp(thread: &Thread) -> Option<&str> {
    if parse(&thread.settled_at).is_some() {
        return thread.settled_at.as_deref();
    }
    let run = thread.latest_run.as_ref();
    let candidates = [
        thread.latest_user_message_at.as_deref(),
        run.and_then(|r| r.requested_at.as_deref()),
        run.and_then(|r| r.started_at.as_deref()),
        run.and_then(|r| r.completed_at.as_deref()),
    ];
    let mut latest: Option<(i64, &str)> = None;
    for candidate in candidates.into_iter().flatten() {
        if let Some(at) = parse_iso(Some(candidate))
            && latest.is_none_or(|(ms, _)| at > ms)
        {
            latest = Some((at, candidate));
        }
    }
    if let Some((_, latest)) = latest {
        return Some(latest);
    }
    parse_iso(Some(&thread.updated_at)).map(|_| thread.updated_at.as_str())
}

fn sort_settled(threads: &mut [&Thread]) {
    sort_by_ms(
        threads,
        |t| parse_iso(settled_timestamp(t)).unwrap_or(0),
        |left_ms, right_ms, left, right| {
            right_ms.cmp(&left_ms).then_with(|| left.id.cmp(&right.id))
        },
    );
}

fn latest_run_settled(thread: &Thread) -> bool {
    let Some(run) = &thread.latest_run else {
        return false;
    };
    if active_run_status(&run.status) {
        return false;
    }
    !thread
        .runtime
        .as_ref()
        .is_some_and(|r| r.active_run_id.as_deref() == Some(run.run_id.as_str()))
}

/// Whether the thread is busy for the Working section: its run is going or
/// connecting, or it waits on background work it resumes from. Not while it
/// asks for an approval or an answer, nor with a plan to review, nor when
/// its run stopped on a usage limit.
pub fn working(thread: &Thread) -> bool {
    if thread.has_pending_approvals || thread.has_pending_user_input {
        return false;
    }
    // A thread returns to the inbox when its run fails on a usage limit,
    // even with background work it still waits on.
    if status(thread) == "limited" {
        return false;
    }
    let busy = thread
        .runtime
        .as_ref()
        .is_some_and(|r| active_run_status(&r.status))
        || thread.pending_background_tasks > 0;
    if !busy {
        return false;
    }
    !(thread.interaction_mode == "plan"
        && thread.has_actionable_proposed_plan
        && latest_run_settled(thread))
}

/// How long a thread that stopped working stays in the Working section: a
/// run can end moments before its continuation starts, or before the MC
/// settles it.
pub const WORKING_EXIT_GRACE_MS: i64 = 2000;

/// A run last seen going that ended this long ago ended while the app was
/// not looking, so its thread leaves the section at once. Well over the
/// grace, as the time is the MC's clock and not this machine's.
const WORKING_EXIT_STALE_MS: i64 = 60_000;

/// The Working section's placement on this device (upstream's
/// createInboxReturnTracker): observe() every list of threads the sidebar
/// is built from. A thread that stops working stays in the section for
/// [`WORKING_EXIT_GRACE_MS`], unless it asks for something, fails, or the
/// user or the MC moves it (pins, snoozes, settles, archives), or its run
/// ended over a minute ago, while the app was closed or cut off; when it
/// leaves, the time is its return to the inbox. Threads not observed
/// since are forgotten.
#[derive(Clone, Debug, Default)]
pub struct WorkingTracker {
    /// The threads in the section; one out of it is as its row says.
    states: HashMap<String, WorkingState>,
    returns: HashMap<String, i64>,
    /// A thread's key, looked up without making one for each thread.
    key: RefCell<String>,
}

#[derive(Clone, Debug, Default)]
struct WorkingState {
    working: bool,
    /// Its run was going, rather than background work a run left behind.
    running: bool,
    deadline: Option<i64>,
    /// Where the thread was placed while it worked; a change is a move.
    placement: Option<String>,
}

impl WorkingTracker {
    pub fn observe(&mut self, threads: &[Thread], now_ms: i64) {
        let mut states = HashMap::new();
        let mut returns = HashMap::new();
        let mut key = self.key.take();
        for thread in threads {
            thread.write_key(&mut key);
            if let Some((k, at)) = self.returns.remove_entry(key.as_str()) {
                returns.insert(k, at);
            }
            let previous = self.states.remove(key.as_str());
            let was_working = previous.as_ref().is_some_and(|p| p.working);
            let actual = working(thread);
            if !actual && !was_working {
                continue;
            }
            let placement = [
                &thread.archived_at,
                &thread.pinned_at,
                &thread.settled_override,
                &thread.settled_at,
                &thread.snoozed_at,
                &thread.snoozed_until,
                &thread.active_order_key,
            ]
            .iter()
            .map(|field| field.as_ref().map_or("-".to_owned(), |v| format!("={v}")))
            .collect::<Vec<_>>()
            .join("\u{1f}");
            // Asking for something or failing is news: it is never held back.
            let actionable = thread.has_pending_approvals
                || thread.has_pending_user_input
                || (thread.interaction_mode == "plan" && thread.has_actionable_proposed_plan)
                || thread
                    .runtime
                    .as_ref()
                    .is_some_and(|r| r.last_error_class.is_some())
                || thread
                    .latest_run
                    .as_ref()
                    .is_some_and(|r| r.status == "failed");
            let moved = previous
                .as_ref()
                .is_some_and(|p| p.placement.as_ref() != Some(&placement));
            let excluded = thread.archived_at.is_some()
                || thread.pinned_at.is_some()
                || thread.settled_override.as_deref() == Some("settled")
                || effective_snoozed(thread, now_ms);
            let stale = previous.as_ref().is_some_and(|p| p.running)
                && thread
                    .latest_run
                    .as_ref()
                    .and_then(|r| parse(&r.completed_at))
                    .is_some_and(|at| now_ms - at > WORKING_EXIT_STALE_MS);
            let held = !actionable && !moved && !excluded && !stale;
            let deadline = if !actual && was_working && held {
                Some(
                    previous
                        .as_ref()
                        .and_then(|p| p.deadline)
                        .unwrap_or(now_ms + WORKING_EXIT_GRACE_MS),
                )
            } else {
                None
            };
            let still_working = actual || deadline.is_some_and(|d| d > now_ms);
            if was_working && !still_working {
                returns.insert(key.clone(), now_ms);
            }
            // One that stopped is as its row says: not working.
            if still_working {
                states.insert(
                    key.clone(),
                    WorkingState {
                        working: true,
                        running: thread
                            .runtime
                            .as_ref()
                            .is_some_and(|r| active_run_status(&r.status)),
                        deadline,
                        placement: Some(placement),
                    },
                );
            }
        }
        *self.key.get_mut() = key;
        self.states = states;
        self.returns = returns;
    }

    /// Forgets everything, as when the section is turned off.
    pub fn clear(&mut self) {
        self.states.clear();
        self.returns.clear();
    }

    pub fn is_working(&self, thread: &Thread) -> bool {
        if self.states.is_empty() {
            return working(thread);
        }
        let mut key = self.key.borrow_mut();
        thread.write_key(&mut key);
        self.states
            .get(key.as_str())
            .map_or_else(|| working(thread), |s| s.working)
    }

    /// When `thread` last left the section, as this device saw it.
    fn returned(&self, thread: &Thread) -> Option<i64> {
        if self.returns.is_empty() {
            return None;
        }
        let mut key = self.key.borrow_mut();
        thread.write_key(&mut key);
        self.returns.get(key.as_str()).copied()
    }

    /// The soonest grace that runs out, to observe again then.
    pub fn next_deadline(&self) -> Option<i64> {
        self.states.values().filter_map(|s| s.deadline).min()
    }
}

/// The inbox while the Working section is on: newest return first, a return
/// being a new thread, an un-settle, a run asked for or ended, or this
/// device seeing the thread leave the section.
fn sort_by_return(threads: &mut [&Thread], tracker: &WorkingTracker) {
    let returned = |thread: &Thread| {
        let mut at = sortable(&thread.created_at).max(sortable_ms(&thread.unsettled_at));
        if let Some(run) = &thread.latest_run {
            at = at
                .max(sortable_ms(&run.requested_at))
                .max(sortable_ms(&run.completed_at));
        }
        at.max(tracker.returned(thread).unwrap_or(0))
    };
    sort_by_ms(threads, returned, |left_ms, right_ms, left, right| {
        right_ms
            .cmp(&left_ms)
            .then_with(|| compare_identity(left, right))
    });
}

/// The Working section: the thread the user last sent work to first. A wake
/// or an agent's message is not the user's, so it moves no row; an MC that
/// does not say which messages the user typed leaves the latest run's
/// request.
fn sort_by_send(threads: &mut [&Thread]) {
    let sent = |thread: &Thread| {
        let at = match &thread.latest_user_authored_message_at {
            Some(at) => at.as_deref(),
            None => thread
                .latest_run
                .as_ref()
                .and_then(|r| r.requested_at.as_deref()),
        };
        sortable(&thread.created_at).max(parse_iso(at).unwrap_or(0))
    };
    sort_by_ms(threads, sent, |left_ms, right_ms, left, right| {
        right_ms
            .cmp(&left_ms)
            .then_with(|| compare_identity(left, right))
    });
}

pub fn has_queued_turn_start(thread: &Thread, now_ms: i64) -> bool {
    let runtime = thread.runtime.as_ref().map(|r| r.status.as_str());
    if matches!(runtime, Some("preparing" | "queued" | "starting")) {
        return true;
    }
    let Some(message_at) = parse(&thread.latest_user_message_at) else {
        return false;
    };
    if runtime == Some("error") {
        return false;
    }
    // Bounded both ways: the message clock may run ahead of this one.
    if (now_ms - message_at).abs() > QUEUED_TURN_START_GRACE_MS {
        return false;
    }
    let Some(run) = &thread.latest_run else {
        return true;
    };
    for candidate in [&run.requested_at, &run.started_at, &run.completed_at] {
        if candidate.is_none() {
            continue;
        }
        match parse(candidate) {
            Some(at) if at < message_at => {}
            _ => return false,
        }
    }
    true
}

/// Whether a snoozed thread needs the user now: the MC's
/// `HalC2.Orchestration.Settlement.snoozed?/2` read on the client's copy of
/// the row. The two have to answer the same for the same row, or the thread
/// reads active here while the MC keeps it shelved.
pub fn raised_hand_while_snoozed(thread: &Thread) -> bool {
    let snoozed_at = parse(&thread.snoozed_at);
    // A question the user snoozed over waits in the thread; one asked since
    // wakes it. An `auth_refresh` is the runtime's own errand, and is in
    // neither flag.
    let snoozed_over = thread.has_pending_user_input
        && matches!(
            (snoozed_at, parse(&thread.pending_user_input_at)),
            (Some(snoozed), Some(asked)) if asked <= snoozed
        );
    if (thread.has_pending_approvals || thread.has_pending_user_input) && !snoozed_over {
        return true;
    }
    // A run that finished, was interrupted or cancelled is not news the
    // snooze has to end for (upstream #22202).
    if thread.status != "failed" {
        return false;
    }
    let Some(snoozed) = snoozed_at else {
        // A failure the user never snoozed over.
        return true;
    };
    // Only the failure a run ended on after the snooze, and only from a run
    // that was not already going before it: the user snoozed on whatever
    // that older run was doing. The row's `updatedAt` moves with every
    // metadata update, so by it a rename reads as a fresh failure (upstream
    // #30063); the run's own times are the ones that say when.
    let ended = parse(&thread.latest_run_completed_at);
    let began = thread
        .latest_run
        .as_ref()
        .and_then(|run| parse(&run.started_at).or_else(|| parse(&run.requested_at)));
    ended.is_some_and(|at| at > snoozed) && began.is_none_or(|at| at > snoozed)
}

pub fn can_snooze(thread: &Thread, now_ms: i64) -> bool {
    !(thread.has_pending_approvals || thread.has_pending_user_input)
        && !has_queued_turn_start(thread, now_ms)
}

pub fn effective_snoozed(thread: &Thread, now_ms: i64) -> bool {
    // Malformed data never hides a thread.
    match parse(&thread.snoozed_until) {
        Some(wake) if wake > now_ms => !raised_hand_while_snoozed(thread),
        _ => false,
    }
}

pub fn woke_at(thread: &Thread, now_ms: i64) -> Nullable {
    let wake = parse(&thread.snoozed_until)?;
    if raised_hand_while_snoozed(thread) {
        // What woke it, rather than when the row last changed: a visit made
        // before the early wake must not read as having seen it. The run's
        // failure comes first, since a question the user snoozed over is
        // older than the snooze and would read as already seen.
        let since_the_snooze = |at: &Nullable| {
            parse(at).filter(|at| parse(&thread.snoozed_at).is_none_or(|from| *at > from))
        };
        if thread.status == "failed" && since_the_snooze(&thread.latest_run_completed_at).is_some()
        {
            return thread.latest_run_completed_at.clone();
        }
        if thread.has_pending_user_input
            && since_the_snooze(&thread.pending_user_input_at).is_some()
        {
            return thread.pending_user_input_at.clone();
        }
        if let Some(runtime) = &thread.runtime {
            return Some(runtime.updated_at.clone());
        }
        return thread.snoozed_at.clone();
    }
    if wake <= now_ms {
        thread.snoozed_until.clone()
    } else {
        None
    }
}

pub fn wake_label(snoozed_until: &str, now_ms: i64) -> String {
    match parse_iso(Some(snoozed_until)) {
        Some(wake) => wake_label_at(wake, now_ms),
        None => "now".into(),
    }
}

fn wake_label_at(wake: i64, now_ms: i64) -> String {
    let remaining = wake - now_ms;
    let ceil = |value: i64, unit: i64| (value + unit - 1) / unit;
    if remaining <= 0 {
        "now".into()
    } else if remaining < HOUR_MS {
        format!("{}m", ceil(remaining, MINUTE_MS).max(1))
    } else if remaining < DAY_MS {
        format!("{}h", ceil(remaining, HOUR_MS))
    } else {
        format!("{}d", ceil(remaining, DAY_MS))
    }
}

pub fn status(thread: &Thread) -> &'static str {
    if thread.has_pending_approvals {
        return "approval";
    }
    if thread.has_pending_user_input {
        return "input";
    }
    let Some(runtime) = &thread.runtime else {
        return "ready";
    };
    match runtime.status.as_str() {
        s if active_run_status(s) => "working",
        "idle" => "waiting",
        "failed" if runtime.last_error_class.as_deref() == Some("usage_limit") => "limited",
        "failed" => "failed",
        _ => "ready",
    }
}

/// The most urgent of `statuses` (approval, input, working, waiting, then
/// the rest); "ready" when none is.
pub fn most_urgent_status(statuses: &[&str]) -> &'static str {
    [
        "approval", "input", "working", "waiting", "limited", "failed",
    ]
    .into_iter()
    .find(|candidate| statuses.contains(candidate))
    .unwrap_or("ready")
}

/// How long a working thread's run has been going ("3m", "1h 5m"); empty
/// under a minute and for a thread that is not working.
pub fn working_label(thread: &Thread, now_ms: i64) -> String {
    let Some(run) = &thread.latest_run else {
        return String::new();
    };
    if status(thread) != "working" {
        return String::new();
    }
    let started = run.started_at.as_ref().or(run.requested_at.as_ref());
    let Some(started) = parse_iso(started.map(String::as_str)) else {
        return String::new();
    };
    let minutes = (now_ms - started).max(0) / MINUTE_MS;
    match minutes {
        0 => String::new(),
        1..60 => format!("{minutes}m"),
        _ => format!("{}h {}m", minutes / 60, minutes % 60),
    }
}

pub fn unread(thread: &Thread) -> bool {
    let Some(completed) = thread
        .latest_run
        .as_ref()
        .and_then(|r| parse(&r.completed_at))
    else {
        return false;
    };
    if thread.last_visited_at.as_deref().unwrap_or("").is_empty() {
        return false;
    }
    match parse(&thread.last_visited_at) {
        None => true,
        Some(visited) => completed > visited,
    }
}

/// The row's key in `AgentState.qml`, which names its word, icon, tone and
/// motion: "offline" and "moving" first (nothing else the row says can be
/// acted on then), next what [`status`] says with a run that has not started
/// split into "preparing", "queued" and "starting", then "plan", "woke",
/// and "stopped" or "done" for an end the user has not seen. Empty at rest.
/// A `parked` thread (snoozed or settled) no longer offers its plan.
pub fn state(thread: &Thread, offline: bool, parked: bool, now_ms: i64) -> &'static str {
    if offline {
        return "offline";
    }
    if thread.moving_to.as_deref().is_some_and(|to| !to.is_empty()) {
        return "moving";
    }
    let runtime = thread.runtime.as_ref().map_or("", |r| r.status.as_str());
    match status(thread) {
        "working" => {
            return match runtime {
                "preparing" => "preparing",
                "queued" => "queued",
                "starting" => "starting",
                _ => "working",
            };
        }
        // An older MC's "idle" run with nothing left open is a finished one.
        "waiting" if thread.pending_background_tasks == 0 => {}
        "ready" => {}
        status => return status,
    }
    if !parked
        && thread.interaction_mode == "plan"
        && thread.has_actionable_proposed_plan
        && latest_run_settled(thread)
    {
        return "plan";
    }
    if visible_woke_at(thread, now_ms).is_some() {
        return "woke";
    }
    match (unread(thread), runtime) {
        (true, "interrupted" | "cancelled") => "stopped",
        (true, _) => "done",
        _ => "",
    }
}

pub fn visible_woke_at(thread: &Thread, now_ms: i64) -> Nullable {
    // A thread settled by hand has nothing left to wake for.
    if thread.settled_override.as_deref() == Some("settled") {
        return None;
    }
    let woke = woke_at(thread, now_ms)?;
    if thread.last_visited_at.is_none() {
        return Some(woke);
    }
    match (parse(&thread.last_visited_at), parse_iso(Some(&woke))) {
        (None, _) => Some(woke),
        (Some(visited), Some(woke_ms)) if visited < woke_ms => Some(woke),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Capabilities {
    pub settlement: bool,
    pub snooze: bool,
    /// The MC keeps the visited watermark; without it there are no unread markers.
    pub visited_tracking: bool,
    pub pinning: bool,
    pub title_regeneration: bool,
}

impl Capabilities {
    /// From an environment descriptor's `capabilities` object.
    pub fn from_descriptor(environment: &Map<String, Value>) -> Capabilities {
        let empty = Map::new();
        let caps = object(environment, "capabilities").unwrap_or(&empty);
        let flag = |name: &str| caps.get(name).and_then(Value::as_bool).unwrap_or(false);
        Capabilities {
            settlement: flag("threadSettlement"),
            snooze: flag("threadSnooze"),
            visited_tracking: flag("threadVisitedTracking"),
            pinning: flag("threadPinning"),
            title_regeneration: flag("threadTitleRegeneration"),
        }
    }
}

pub type CapabilitiesFor<'a> = &'a dyn Fn(&str) -> Capabilities;

/// The listed threads by section, in each section's order; they borrow the
/// list they came from.
#[derive(Clone, Debug, Default)]
pub struct Partition<'a> {
    pub pinned: Vec<&'a Thread>,
    pub active: Vec<&'a Thread>,
    pub snoozed: Vec<&'a Thread>,
    pub settled: Vec<&'a Thread>,
}

/// `scoped_project_keys` holds `<environmentId>:<projectId>` keys; none
/// means every project.
pub fn partition<'a>(
    threads: &'a [Thread],
    scoped_project_keys: Option<&HashSet<String>>,
    capabilities_for: CapabilitiesFor,
    now_ms: i64,
) -> Partition<'a> {
    let mut result = Partition::default();
    let mut project_key = String::new();
    for thread in threads {
        // Archived threads are hidden; subagents live in their parent's
        // Agents surface, and a plugin's unlisted threads in what the plugin
        // shows.
        if !lists(thread) {
            continue;
        }
        if let Some(keys) = scoped_project_keys {
            thread.write_project_key(&mut project_key);
            if !keys.contains(&project_key) {
                continue;
            }
        }
        // Environments without the capability never shelve a thread the user
        // could not bring back.
        let capabilities = capabilities_for(&thread.environment_id);
        let section = if capabilities.snooze && effective_snoozed(thread, now_ms) {
            &mut result.snoozed
        } else if capabilities.settlement && thread.settled_override.as_deref() == Some("settled") {
            &mut result.settled
        } else if thread.pinned_at.is_some() {
            &mut result.pinned
        } else {
            &mut result.active
        };
        section.push(thread);
    }
    sort_pinned(&mut result.pinned);
    sort_active(&mut result.active);
    // Soonest wake first; a tie reads the same whichever MC sent its rows first.
    sort_by_ms(
        &mut result.snoozed,
        |t| sortable_ms(&t.snoozed_until),
        |left_ms, right_ms, left, right| {
            left_ms
                .cmp(&right_ms)
                .then_with(|| compare_identity(left, right))
        },
    );
    sort_settled(&mut result.settled);
    result
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct RepositoryIdentity {
    pub canonical_key: String,
    pub root_path: Nullable,
    pub display_name: Nullable,
    pub name: Nullable,
}

/// One project row of the MC's shell shape.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Project {
    pub environment_id: String,
    pub id: String,
    pub title: String,
    pub workspace_root: String,
    pub created_at: String,
    pub updated_at: String,
    pub repository_identity: Option<RepositoryIdentity>,
}

impl Project {
    pub fn key(&self) -> String {
        format!("{}:{}", self.environment_id, self.id)
    }
}

pub fn project_from_row(environment_id: &str, row: &Map<String, Value>) -> Project {
    Project {
        environment_id: environment_id.to_owned(),
        id: text(row, "id"),
        title: text(row, "title"),
        workspace_root: text(row, "workspaceRoot"),
        created_at: text(row, "createdAt"),
        updated_at: text(row, "updatedAt"),
        repository_identity: object(row, "repositoryIdentity").map(|fields| RepositoryIdentity {
            canonical_key: text(fields, "canonicalKey"),
            root_path: string_field(fields, "rootPath"),
            display_name: string_field(fields, "displayName"),
            name: string_field(fields, "name"),
        }),
    }
}

fn is_windows_drive_path(value: &str) -> bool {
    let b = value.as_bytes();
    b.len() >= 2
        && b[0].is_ascii_alphabetic()
        && b[1] == b':'
        && (b.len() == 2 || matches!(b[2], b'/' | b'\\'))
}

fn trim_trailing_separators(value: &str) -> String {
    let b = value.as_bytes();
    let is_root = value == "/"
        || value == "\\"
        || (b.len() == 3
            && b[0].is_ascii_alphabetic()
            && b[1] == b':'
            && matches!(b[2], b'/' | b'\\'));
    if value.is_empty() || is_root {
        return value.to_owned();
    }
    let trimmed = if value.starts_with('/') {
        value.trim_end_matches('/')
    } else {
        value.trim_end_matches(['/', '\\'])
    };
    if trimmed.is_empty() {
        return value.to_owned();
    }
    let t = trimmed.as_bytes();
    if t.len() == 2 && t[0].is_ascii_alphabetic() && t[1] == b':' {
        format!("{trimmed}\\")
    } else {
        trimmed.to_owned()
    }
}

/// A workspace path in the form two paths compare in: without trailing
/// separators, and Windows paths case- and separator-folded. The spaces after
/// it are the folder's own, but on Windows, where no name ends in one.
pub fn normalize_path(path: &str) -> String {
    let path = path.trim_start();
    if is_windows_drive_path(path) || path.starts_with("\\\\") {
        trim_trailing_separators(path.trim_end())
            .replace('/', "\\")
            .to_lowercase()
    } else {
        trim_trailing_separators(path)
    }
}

/// `<environmentId>:<normalized workspace root>`: one folder on one machine.
pub fn physical_key(project: &Project) -> String {
    format!(
        "{}:{}",
        project.environment_id,
        normalize_path(&project.workspace_root)
    )
}

/// Where a project sits under its repository root, "" at the root itself,
/// or nothing when it is outside it.
fn repository_relative_path(project: &Project) -> Nullable {
    let identity = project.repository_identity.as_ref()?;
    let root_path = identity.root_path.as_deref().unwrap_or("");
    if root_path.is_empty() {
        return None;
    }
    let project_path = normalize_path(&project.workspace_root);
    let root = normalize_path(root_path);
    if project_path.is_empty() || root.is_empty() {
        return None;
    }
    if project_path == root {
        return Some(String::new());
    }
    let prefix = format!("{root}{}", if root.contains('\\') { '\\' } else { '/' });
    project_path
        .strip_prefix(&prefix)
        .map(|rest| rest.replace('\\', "/"))
}

fn logical_key(project: &Project, mode: &str) -> String {
    let Some(identity) = project
        .repository_identity
        .as_ref()
        .filter(|i| mode != "separate" && !i.canonical_key.is_empty())
    else {
        return physical_key(project);
    };
    if mode == "repository" {
        return identity.canonical_key.clone();
    }
    match repository_relative_path(project) {
        Some(relative) if !relative.is_empty() => {
            format!("{}::{relative}", identity.canonical_key)
        }
        _ => identity.canonical_key.clone(),
    }
}

fn freshness(project: &Project) -> i64 {
    parse_iso(Some(&project.updated_at))
        .or_else(|| parse_iso(Some(&project.created_at)))
        .unwrap_or(0)
}

fn fresher(candidate: &Project, existing: &Project) -> bool {
    let delta = freshness(candidate) - freshness(existing);
    delta > 0 || (delta == 0 && candidate.id > existing.id)
}

fn unique_non_empty<'a>(values: impl Iterator<Item = &'a str>) -> Vec<&'a str> {
    let mut unique = Vec::new();
    for value in values.map(str::trim) {
        if !value.is_empty() && !unique.contains(&value) {
            unique.push(value);
        }
    }
    unique
}

fn group_label(representative: &Project, members: &[Project]) -> String {
    let titles = unique_non_empty(members.iter().map(|m| m.title.as_str()));
    let identities = || {
        members
            .iter()
            .filter_map(|m| m.repository_identity.as_ref())
    };
    let display_names =
        unique_non_empty(identities().map(|i| i.display_name.as_deref().unwrap_or("")));
    let names = unique_non_empty(identities().map(|i| i.name.as_deref().unwrap_or("")));
    if titles.len() == 1 && !display_names.contains(&titles[0]) && !names.contains(&titles[0]) {
        return titles[0].to_owned();
    }
    if display_names.len() == 1 {
        return display_names[0].to_owned();
    }
    if names.len() == 1 {
        return names[0].to_owned();
    }
    representative.title.clone()
}

const NEVER: f64 = f64::NEG_INFINITY;

fn timestamp(iso: &str) -> f64 {
    parse_iso(Some(iso)).map_or(NEVER, |ms| ms as f64)
}

fn first_timestamp(first: Option<&str>, second: &str) -> f64 {
    parse_iso(first).map_or_else(|| timestamp(second), |ms| ms as f64)
}

/// When the user last wrote in the thread, or when it was made if they never
/// did. A message an agent posts moves no thread; an MC that does not say
/// which messages the user typed leaves the latest one.
fn thread_sort_timestamp(thread: &Thread, sort_order: &str) -> f64 {
    if sort_order == "created_at" {
        return first_timestamp(Some(&thread.created_at), &thread.updated_at);
    }
    match &thread.latest_user_authored_message_at {
        Some(Some(at)) => return first_timestamp(Some(at), &thread.created_at),
        // The MC says the user typed nothing here, whatever agents posted.
        Some(None) => return first_timestamp(Some(&thread.created_at), &thread.updated_at),
        None => {}
    }
    if let Some(ms) = parse(&thread.latest_user_message_at) {
        return ms as f64;
    }
    first_timestamp(Some(&thread.updated_at), &thread.created_at)
}

/// QString::localeAwareCompare: by the system locale's collation
/// (`LC_COLLATE`), so `a ä b B z` in English. The `C` locale orders by
/// UTF-16 code units, as Qt's does.
pub(crate) fn locale_compare(left: &str, right: &str) -> Ordering {
    thread_local! {
        static COLLATOR: ljos::locale::Collator = ljos::locale::Locale::system().collator();
    }
    COLLATOR.with(|collator| collator.compare(left, right))
}

/// The client settings grouping and ordering read: sidebarProjectGroupingMode
/// ("repository", "repository_path" or "separate"), its per-folder overrides
/// keyed by physical key, and sidebarProjectSortOrder ("updated_at",
/// "created_at" or "manual").
#[derive(Clone, Debug, PartialEq)]
pub struct GroupingSettings {
    pub mode: String,
    pub overrides: HashMap<String, String>,
    pub sort_order: String,
    /// The order the user arranged the folders in by hand
    /// (`sidebarProjectOrder`, physical keys), which "manual" lists first;
    /// folders it does not name follow in the order given.
    pub manual_order: Vec<String>,
}

impl Default for GroupingSettings {
    fn default() -> Self {
        GroupingSettings {
            mode: "repository".into(),
            overrides: HashMap::new(),
            sort_order: "updated_at".into(),
            manual_order: Vec::new(),
        }
    }
}

/// A logical project: the folders grouped as one, across environments.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ProjectGroup {
    pub key: String,
    /// key, displayName, environmentId, projectId, workspaceRoot
    pub summary: Map<String, Value>,
    /// Every `<environmentId>:<projectId>` the group covers.
    pub member_keys: Vec<String>,
    /// One winning project per folder, the navigation and creation targets.
    pub members: Vec<Project>,
}

/// The logical grouping and sidebar order of every project the shell sees.
pub fn group_projects(
    projects: &[Project],
    settings: &GroupingSettings,
    preferred_environment_id: &str,
    threads: &[Thread],
) -> Vec<ProjectGroup> {
    // By hand, the folders the user arranged lead in that order; the rest
    // keep theirs.
    let by_hand = settings.sort_order == "manual" && !settings.manual_order.is_empty();
    let mut arranged: Vec<Project> = Vec::new();
    if by_hand {
        arranged = projects.to_vec();
        let place: HashMap<&str, usize> = settings
            .manual_order
            .iter()
            .enumerate()
            .map(|(i, k)| (k.as_str(), i))
            .collect();
        let rank = |project: &Project| {
            place
                .get(physical_key(project).as_str())
                .copied()
                .unwrap_or(place.len())
        };
        arranged.sort_by_key(rank);
    }
    let projects: &[Project] = if by_hand { &arranged } else { projects };
    // Folders in first-seen order, each with every project row claiming it.
    let mut folder_order: Vec<String> = Vec::new();
    let mut by_folder: HashMap<String, Vec<&Project>> = HashMap::new();
    for project in projects {
        let folder = physical_key(project);
        by_folder
            .entry(folder.clone())
            .or_insert_with(|| {
                folder_order.push(folder);
                Vec::new()
            })
            .push(project);
    }

    let mut group_order: Vec<String> = Vec::new();
    let mut members: HashMap<String, Vec<Project>> = HashMap::new();
    let mut logical_by_folder: HashMap<String, String> = HashMap::new();
    for folder in &folder_order {
        let claims = &by_folder[folder];
        let mut winner = claims[0];
        for candidate in claims {
            if fresher(candidate, winner) {
                winner = candidate;
            }
        }
        // The winner names the repository unless only an older row knows it.
        let mut identity_source = winner;
        if winner.repository_identity.is_none() {
            let mut identified: Option<&Project> = None;
            for candidate in claims {
                if candidate.repository_identity.is_some()
                    && identified.is_none_or(|i| fresher(candidate, i))
                {
                    identified = Some(candidate);
                }
            }
            if let Some(identified) = identified {
                identity_source = identified;
            }
        }
        let mode = settings.overrides.get(folder).unwrap_or(&settings.mode);
        let key = logical_key(identity_source, mode);
        logical_by_folder.insert(folder.clone(), key.clone());
        members
            .entry(key.clone())
            .or_insert_with(|| {
                group_order.push(key);
                Vec::new()
            })
            .push(winner.clone());
    }

    let mut member_keys: HashMap<String, Vec<String>> = HashMap::new();
    let mut seen = HashSet::new();
    for project in projects {
        if !seen.insert(project.key()) {
            continue;
        }
        let logical = logical_by_folder
            .get(&physical_key(project))
            .cloned()
            .unwrap_or_default();
        member_keys.entry(logical).or_default().push(project.key());
    }

    struct Sorted {
        group: ProjectGroup,
        title: String,
        at: f64,
    }
    let mut sorted: Vec<Sorted> = Vec::new();
    let mut index_by_project_key: HashMap<String, usize> = HashMap::new();
    for key in &group_order {
        let grouped = &members[key];
        let representative = grouped
            .iter()
            .find(|m| {
                !preferred_environment_id.is_empty() && m.environment_id == preferred_environment_id
            })
            .unwrap_or(&grouped[0]);
        let keys = member_keys.get(key).cloned().unwrap_or_default();
        for member in &keys {
            index_by_project_key.insert(member.clone(), sorted.len());
        }
        let display_name = if grouped.len() > 1 {
            group_label(representative, grouped)
        } else {
            representative.title.clone()
        };
        sorted.push(Sorted {
            group: ProjectGroup {
                key: key.clone(),
                summary: json!({
                    "key": key,
                    "displayName": display_name,
                    "environmentId": representative.environment_id,
                    "projectId": representative.id,
                    "workspaceRoot": representative.workspace_root,
                })
                .as_object()
                .cloned()
                .unwrap_or_default(),
                member_keys: keys,
                members: grouped.clone(),
            },
            title: representative.title.clone(),
            // A group without threads sorts by the representative's own stamps.
            at: if settings.sort_order == "created_at" {
                timestamp(&representative.created_at)
            } else {
                first_timestamp(Some(&representative.updated_at), &representative.created_at)
            },
        });
    }

    // "manual" keeps the given order.
    if settings.sort_order != "manual" {
        let mut with_threads = HashSet::new();
        for thread in threads {
            if thread.archived_at.is_some() || thread.subagent {
                continue;
            }
            let Some(&index) = index_by_project_key.get(&thread.project_key()) else {
                continue;
            };
            let at = thread_sort_timestamp(thread, &settings.sort_order);
            let entry = &mut sorted[index];
            entry.at = if with_threads.insert(index) {
                at
            } else {
                entry.at.max(at)
            };
        }
        sorted.sort_by(|left, right| {
            right
                .at
                .partial_cmp(&left.at)
                .unwrap_or(Ordering::Equal)
                .then_with(|| locale_compare(&left.title, &right.title))
                .then_with(|| locale_compare(&left.group.key, &right.group.key))
        });
    }
    sorted.into_iter().map(|s| s.group).collect()
}

/// The project a window with no thread lands in: the first of every project
/// the shell sees in "updated_at" order, whatever order the sidebar is set to.
pub fn most_recent_project(projects: &[Project], threads: &[Thread]) -> Option<Project> {
    let mut latest: HashMap<String, f64> = HashMap::new();
    for thread in threads
        .iter()
        .filter(|t| t.archived_at.is_none() && !t.subagent)
    {
        let at = thread_sort_timestamp(thread, "updated_at");
        latest
            .entry(thread.project_key())
            .and_modify(|v| *v = v.max(at))
            .or_insert(at);
    }
    let stamp = |p: &Project| {
        latest
            .get(&p.key())
            .copied()
            .unwrap_or_else(|| first_timestamp(Some(&p.updated_at), &p.created_at))
    };
    // Ties go by title, then environment, then id.
    let before = |l: &Project, r: &Project| {
        locale_compare(&l.title, &r.title)
            .then_with(|| l.environment_id.cmp(&r.environment_id))
            .then_with(|| l.id.cmp(&r.id))
            == Ordering::Less
    };
    let mut best: Option<(&Project, f64)> = None;
    for project in projects {
        let at = stamp(project);
        if best.is_none_or(|(b, best_at)| at > best_at || (at == best_at && before(project, b))) {
            best = Some((project, at));
        }
    }
    best.map(|(p, _)| p.clone())
}

/// When the user last wrote in the thread, else when it last changed.
pub fn last_written(thread: &Thread) -> i64 {
    parse(&thread.latest_user_message_at)
        .or_else(|| parse_iso(Some(&thread.updated_at)))
        .or_else(|| parse_iso(Some(&thread.created_at)))
        .unwrap_or(0)
}

/// Whether opening a project may land on `thread`: a main thread (no
/// subagent's, no side chat) the sidebar lists as pinned or active, so
/// neither settled nor snoozed ([`partition`]).
fn in_play(thread: &Thread, capabilities_for: CapabilitiesFor, now_ms: i64) -> bool {
    if !lists(thread) || thread.side_chat {
        return false;
    }
    let capabilities = capabilities_for(&thread.environment_id);
    !(capabilities.snooze && effective_snoozed(thread, now_ms)
        || capabilities.settlement && thread.settled_override.as_deref() == Some("settled"))
}

/// The thread a project opens at, wherever the user opens one: the last
/// written to of those [`in_play`]. None is for its draft. `of_project`
/// takes `<environmentId>:<projectId>`: a logical project has one on each
/// machine.
pub fn latest_in_play<'a>(
    threads: &'a [Thread],
    of_project: impl Fn(&str) -> bool,
    capabilities_for: CapabilitiesFor,
    now_ms: i64,
) -> Option<&'a Thread> {
    let mut latest: Option<(i64, &Thread)> = None;
    let mut project_key = String::new();
    for thread in threads {
        thread.write_project_key(&mut project_key);
        if !of_project(&project_key) || !in_play(thread, capabilities_for, now_ms) {
            continue;
        }
        let at = last_written(thread);
        if latest.is_none_or(|(was, _)| at > was) {
            latest = Some((at, thread));
        }
    }
    latest.map(|(_, thread)| thread)
}

/// Where a window that showed the deleted thread `key` goes: the first other
/// thread of its project on its environment in `sort_order` that is
/// [`in_play`].
pub fn fallback_after_delete(
    threads: &[Thread],
    key: &str,
    sort_order: &str,
    capabilities_for: CapabilitiesFor,
    now_ms: i64,
) -> Option<String> {
    let deleted = threads.iter().find(|t| t.key() == key)?;
    let mut best: Option<(&Thread, f64)> = None;
    for thread in threads {
        if thread.environment_id != deleted.environment_id
            || thread.project_id != deleted.project_id
            || thread.id == deleted.id
            || !in_play(thread, capabilities_for, now_ms)
        {
            continue;
        }
        // Ties go to the greater id, as sortThreads.
        let at = thread_sort_timestamp(thread, sort_order);
        if best.is_none_or(|(b, best_at)| at > best_at || (at == best_at && thread.id > b.id)) {
            best = Some((thread, at));
        }
    }
    best.map(|(t, _)| t.key())
}

/// The legacy sidebar (legacySidebarEnabled): one tree of threads per
/// project instead of the sections. A project lists its threads in
/// `thread_sort_order` ("updated_at" is the last message the user sent, or
/// "created_at"), the first `preview_count` of them unless the user asked
/// for all; a folded one lists only the open thread, when it is one of
/// its own.
#[derive(Clone, Debug, PartialEq)]
pub struct Tree {
    pub preview_count: i64,
    pub thread_sort_order: String,
    /// Logical project keys.
    pub folded: HashSet<String>,
    pub showing_all: HashSet<String>,
    /// Projects are sorted by hand, so their headers can be dragged.
    pub manual: bool,
}

impl Default for Tree {
    fn default() -> Self {
        Tree {
            preview_count: DEFAULT_THREAD_PREVIEW_COUNT,
            thread_sort_order: "updated_at".into(),
            folded: HashSet::new(),
            showing_all: HashSet::new(),
            manual: false,
        }
    }
}

/// sidebarThreadPreviewCount as the tree reads it: 1 to 15, 6 when unset
/// (packages/contracts settings.ts).
pub const MIN_THREAD_PREVIEW_COUNT: i64 = 1;
pub const MAX_THREAD_PREVIEW_COUNT: i64 = 15;
pub const DEFAULT_THREAD_PREVIEW_COUNT: i64 = 6;

pub fn clamp_thread_preview_count(count: i64) -> i64 {
    count.clamp(MIN_THREAD_PREVIEW_COUNT, MAX_THREAD_PREVIEW_COUNT)
}

/// The folder order after the user dropped the folders `dragged` on the
/// project of the folders `target` (physical keys): dragged up it lands
/// above the target, dragged down below it. `order` unchanged when the
/// drop moves nothing.
pub fn reorder_projects(order: &[String], dragged: &[String], target: &[String]) -> Vec<String> {
    // As the web's uiStateStore reorderProjects, which dnd-kit's drop over
    // a project feeds.
    let dragged_set: HashSet<&str> = dragged.iter().map(String::as_str).collect();
    let target_set: HashSet<&str> = target.iter().map(String::as_str).collect();
    if dragged.is_empty() || target_set.is_superset(&dragged_set) {
        return order.to_vec();
    }
    let Some(target_index) = order.iter().position(|k| target_set.contains(k.as_str())) else {
        return order.to_vec();
    };
    let mut next: Vec<String> = Vec::new();
    let mut removed: Vec<String> = Vec::new();
    let mut dragged_before_target = 0usize;
    for (i, key) in order.iter().enumerate() {
        if !dragged_set.contains(key.as_str()) {
            next.push(key.clone());
            continue;
        }
        removed.push(key.clone());
        if i < target_index {
            dragged_before_target += 1;
        }
    }
    if removed.is_empty() {
        return order.to_vec();
    }
    // Past the end appends, as the web's splice: a dragged folder can be
    // the target's first.
    let insert_at = (target_index - dragged_before_target.saturating_sub(1)).min(next.len());
    for (i, key) in removed.into_iter().enumerate() {
        next.insert(insert_at + i, key);
    }
    next
}

pub type DescribeWake<'a> = Box<dyn Fn(&str) -> String + 'a>;

/// What `build` reads besides the threads.
pub struct Input<'a> {
    pub projects: Vec<ProjectGroup>,
    /// The environment of the MC the shell runs against; its folders are the
    /// ones the folder explorer lists.
    pub local_environment_id: Nullable,
    /// Whether that MC runs on this machine (`this_machine::hosts`), so a
    /// folder picked here is one of its folders.
    pub local_folders: bool,
    /// Environments that are listed but unreachable; their rows stay, marked
    /// offline, with the actions that need the environment off.
    pub offline_environments: HashSet<String>,
    /// Drafts as the sidebar lists them: draftId, projectKey (logical), label.
    pub drafts: Vec<Value>,
    pub active_thread_key: Nullable,
    pub active_draft_id: Value,
    /// The threads whose composer holds something unsent; their rows, but
    /// the open one's, are marked `unsentDraft`.
    pub unsent_draft_keys: HashSet<String>,
    /// The shortcut labels of the first rows' jump commands (thread.jump.1..9),
    /// in order; each row carries its own while `show_jump_hints`.
    pub jump_labels: Vec<String>,
    pub show_jump_hints: bool,
    /// The rows selected for a bulk action.
    pub selected_keys: HashSet<String>,
    /// A snoozed row's wake time in the user's clock format ("tomorrow
    /// 9:00"); the row has none when unset.
    pub describe_wake: Option<DescribeWake<'a>>,
    /// How many settled rows are listed, and how many more `sidebar.more`
    /// lists (`settledPage` in the view); the open thread is listed past them
    /// besides.
    pub settled_limit: usize,
    pub settled_page: usize,
    /// Whether Settled lists the settled threads a plugin started, such as
    /// code reviews (`sidebarShowSettledPluginThreads`); the open one is
    /// listed either way.
    pub show_settled_plugin_threads: bool,
    /// Set, the view is the legacy tree: `mode` "tree" and `tree` in place
    /// of the sections, which are empty.
    pub tree: Option<Tree>,
    /// The Working section (sidebarWorkingShelfEnabled), off without one:
    /// busy inbox threads list in `working`, ordered by when the user last
    /// sent work, and the inbox orders by when each came back, so it
    /// cannot be arranged.
    pub working: Option<&'a WorkingTracker>,
}

impl Default for Input<'_> {
    fn default() -> Self {
        Input {
            projects: Vec::new(),
            local_environment_id: None,
            local_folders: false,
            offline_environments: HashSet::new(),
            drafts: Vec::new(),
            active_thread_key: None,
            active_draft_id: Value::Null,
            unsent_draft_keys: HashSet::new(),
            jump_labels: Vec::new(),
            show_jump_hints: false,
            selected_keys: HashSet::new(),
            describe_wake: None,
            settled_limit: SETTLED_PAGE,
            settled_page: SETTLED_PAGE,
            show_settled_plugin_threads: false,
            tree: None,
            working: None,
        }
    }
}

impl Input<'_> {
    pub fn group(&self, key: &str) -> Option<&ProjectGroup> {
        self.projects.iter().find(|g| g.key == key)
    }
}

#[derive(Clone, Debug, Default)]
pub struct View {
    /// Shared with what it was published to.
    pub state: Rc<Value>,
    /// Rows in the order they render (pinned, active, snoozed, settled), and
    /// which of them are parked (snoozed or settled).
    pub ordered_keys: Vec<String>,
    pub parked_keys: HashSet<String>,
}

/// The first moment after `now_ms` at which a row of `threads` reads
/// otherwise with nothing else changed: its age ("5m ago") or its wake
/// countdown turning over, its snooze running out, its run's minutes going
/// up, a message it sent leaving its grace. When to build the rows again
/// instead of ticking. The day a wake falls on ("tomorrow 9:00") turns at
/// midnight, which is [`next_midnight`]'s.
///
/// Only threads the sidebar lists count: an archived thread's age turning
/// shows nowhere, and bringing it back is a change that builds the rows
/// again by itself.
pub fn next_turn(threads: &[Thread], now_ms: i64) -> Option<i64> {
    threads
        .iter()
        .filter(|thread| lists(thread))
        .filter_map(|thread| thread_turn(thread, now_ms))
        .min()
}

/// Whether the sidebar has a row for `thread`: not archived, not a
/// subagent (those live in their parent's Agents surface), and not one a
/// plugin keeps unlisted.
pub fn lists(thread: &Thread) -> bool {
    thread.archived_at.is_none() && !thread.subagent && thread.listed
}

fn thread_turn(thread: &Thread, now_ms: i64) -> Option<i64> {
    let mut turns: Vec<i64> = Vec::new();
    if let Some(at) = parse_iso(Some(&thread.updated_at)) {
        turns.push(age_turn(at, now_ms));
    }
    if let Some(wake) = parse(&thread.snoozed_until).filter(|wake| *wake > now_ms) {
        // The countdown turns at least daily, and reads "now" from the wake.
        let until = (wake + 1).min(now_ms + DAY_MS + MINUTE_MS);
        turns.extend(crate::schedule::next_change(now_ms, until, |t| {
            wake_label_at(wake, t)
        }));
        turns.push(wake);
    }
    if status(thread) == "working"
        && let Some(run) = &thread.latest_run
        && let Some(started) = parse_iso(
            run.started_at
                .as_ref()
                .or(run.requested_at.as_ref())
                .map(String::as_str),
        )
    {
        let minutes = (now_ms - started).max(0) / MINUTE_MS;
        turns.push(started + (minutes + 1) * MINUTE_MS);
    }
    let runtime = thread.runtime.as_ref().map(|r| r.status.as_str());
    if !matches!(runtime, Some("preparing" | "queued" | "starting" | "error"))
        && let Some(message_at) = parse(&thread.latest_user_message_at)
    {
        // Where has_queued_turn_start's window opens and closes.
        let edges = [
            message_at - QUEUED_TURN_START_GRACE_MS,
            message_at + QUEUED_TURN_START_GRACE_MS + 1,
        ];
        turns.extend(edges.into_iter().filter(|edge| *edge > now_ms));
    }
    turns.into_iter().min()
}

/// When [`ago`] for a moment `at` next reads otherwise than at `now_ms`.
fn age_turn(at: i64, now_ms: i64) -> i64 {
    let age = (now_ms - at).max(0);
    let unit = match age / 1000 {
        0..3600 => MINUTE_MS,
        3600..86400 => HOUR_MS,
        _ => DAY_MS,
    };
    at + (age / unit + 1) * unit
}

/// The next midnight after `now`, in its zone: when a wake's day
/// ("tomorrow 9:00") reads otherwise.
pub fn next_midnight<Tz: TimeZone>(now: &DateTime<Tz>) -> Option<i64> {
    let tomorrow = now.date_naive().succ_opt()?;
    local_at(&now.timezone(), tomorrow, 0).map(|at| at.timestamp_millis())
}

/// "5m ago", as the rows' own ages.
fn ago(iso: &str, now_ms: i64) -> String {
    let Some(at) = parse_iso(Some(iso)) else {
        return String::new();
    };
    let seconds = (now_ms - at).max(0) / 1000;
    match seconds {
        0..60 => "just now".into(),
        60..3600 => format!("{}m ago", seconds / 60),
        3600..86400 => format!("{}h ago", seconds / 3600),
        _ => format!("{}d ago", seconds / 86400),
    }
}

/// How many threads are working, how many need the user (an approval or an
/// answer) and how many failed or hit a usage limit and were not put away,
/// for a shell's status line. One that neither needs the user nor failed is
/// working for as long as the Working section (`shelf`) keeps it, the moment
/// after it stops included, so a shell showing both agrees with itself. Over
/// every project, whichever the list is scoped to and however it
/// is laid out; a thread on a machine that is out of reach counts for none,
/// since what it last said may no longer hold.
///
/// `needsYouNext` and `failedNext` are the threads to go to from those two
/// counts: the longest waiting, or the one after the open thread when that is
/// among them, so going there again and again visits each. Null when the open
/// thread is the only one.
fn tally(
    threads: &[Thread],
    shelf: Option<&WorkingTracker>,
    offline: &HashSet<String>,
    open: &Nullable,
    now_ms: i64,
) -> Value {
    let is_working =
        |thread: &Thread| shelf.map_or_else(|| working(thread), |s| s.is_working(thread));
    let mut at_work = 0;
    let (mut needs_you, mut failed) = (Vec::new(), Vec::new());
    for thread in threads
        .iter()
        .filter(|t| lists(t) && !offline.contains(&t.environment_id))
    {
        let entry = || (thread.updated_at.as_str(), thread.key());
        match status(thread) {
            "approval" | "input" => needs_you.push(entry()),
            "failed" | "limited"
                if thread.settled_override.as_deref() != Some("settled")
                    && !effective_snoozed(thread, now_ms) =>
            {
                failed.push(entry());
            }
            _ if is_working(thread) => at_work += 1,
            _ => {}
        }
    }
    let next = |waiting: &mut Vec<(&str, String)>| {
        waiting.sort();
        let at = waiting
            .iter()
            .position(|(_, key)| Some(key.as_str()) == open.as_deref());
        match at {
            Some(_) if waiting.len() == 1 => None,
            Some(at) => Some(waiting[(at + 1) % waiting.len()].1.clone()),
            None => waiting.first().map(|(_, key)| key.clone()),
        }
    };
    json!({
        "working": at_work,
        "needsYou": needs_you.len(),
        "needsYouNext": next(&mut needs_you),
        "failed": failed.len(),
        "failedNext": next(&mut failed),
    })
}

pub fn build(
    threads: &[Thread],
    input: &Input,
    scope_project_key: &Nullable,
    capabilities_for: CapabilitiesFor,
    now_ms: i64,
) -> View {
    let mut logical_by_physical: HashMap<&str, &str> = HashMap::new();
    for group in &input.projects {
        for member in &group.member_keys {
            logical_by_physical.insert(member, &group.key);
        }
    }
    let mut thread_counts: HashMap<&str, i64> = HashMap::new();
    let mut thread_statuses: HashMap<&str, Vec<&str>> = HashMap::new();
    let mut physical = String::new();
    for thread in threads.iter().filter(|t| t.archived_at.is_none()) {
        thread.write_project_key(&mut physical);
        let Some(&logical) = logical_by_physical.get(physical.as_str()) else {
            continue;
        };
        *thread_counts.entry(logical).or_default() += 1;
        if !thread.subagent && thread.listed {
            thread_statuses
                .entry(logical)
                .or_default()
                .push(status(thread));
        }
    }

    let scoped = scope_project_key.as_deref().and_then(|k| input.group(k));
    let scoped_keys: Option<HashSet<String>> =
        scoped.map(|g| g.member_keys.iter().cloned().collect());
    let mut sections = partition(threads, scoped_keys.as_ref(), capabilities_for, now_ms);
    // Hidden before the shelf pages and counts; search and the plugin's page
    // still find them.
    if !input.show_settled_plugin_threads {
        let open = input.active_thread_key.clone().unwrap_or_default();
        sections
            .settled
            .retain(|thread| thread.plugin_id.is_empty() || thread.key() == open);
    }
    // The tree lists every thread under its project, so it has no Working
    // section.
    let working_shelf = if input.tree.is_some() {
        None
    } else {
        input.working
    };
    let mut working_threads: Vec<&Thread> = Vec::new();
    if let Some(shelf) = working_shelf {
        let mut inbox = Vec::new();
        for thread in std::mem::take(&mut sections.active) {
            if shelf.is_working(thread) {
                working_threads.push(thread);
            } else {
                inbox.push(thread);
            }
        }
        sections.active = inbox;
        sort_by_return(&mut sections.active, shelf);
        sort_by_send(&mut working_threads);
    }

    let project_names: HashMap<&str, &str> = input
        .projects
        .iter()
        .map(|g| {
            (
                g.key.as_str(),
                g.summary
                    .get("displayName")
                    .and_then(Value::as_str)
                    .unwrap_or(""),
            )
        })
        .collect();
    let active_key = input.active_thread_key.clone().unwrap_or_default();
    let mut view = View::default();
    let mut convert = |section: &[&Thread], snoozed: bool, parked: bool, limit: usize| {
        let mut rows = Vec::new();
        for thread in section {
            let key = thread.key();
            let place = view.ordered_keys.len();
            view.ordered_keys.push(key.clone());
            if parked {
                view.parked_keys.insert(key.clone());
            }
            // The open thread keeps its row past the cap, so opening one
            // from search shows it.
            if rows.len() >= limit && key != active_key {
                continue;
            }
            let physical = thread.project_key();
            let project_key = logical_by_physical
                .get(physical.as_str())
                .map_or(physical.clone(), |k| (*k).to_owned());
            let capabilities = capabilities_for(&thread.environment_id);
            let offline = input.offline_environments.contains(&thread.environment_id);
            let time_at = if parked && !snoozed {
                settled_timestamp(thread).map_or(Value::Null, Value::from)
            } else {
                Value::String(
                    thread
                        .latest_user_message_at
                        .clone()
                        .unwrap_or_else(|| thread.updated_at.clone()),
                )
            };
            let snoozed_until = thread.snoozed_until.as_deref().filter(|_| snoozed);
            rows.push(json!({
                "key": key,
                "threadId": thread.id,
                "environmentId": thread.environment_id,
                "projectKey": project_key,
                "title": thread.title,
                "status": status(thread),
                "state": state(thread, offline, parked, now_ms),
                "unread": unread(thread),
                "branch": nullable(&thread.branch),
                "createdAt": thread.created_at,
                "latestUserMessageAt": nullable(&thread.latest_user_message_at),
                "updatedAt": thread.updated_at,
                // The time the row's age counts from: a settled row's is the
                // one that orders its shelf, any other's its last message.
                // Never just `updatedAt`, which pinning, snoozing and settling
                // also move.
                "timeAt": time_at,
                "pinned": thread.pinned_at.is_some(),
                "snoozedUntil": nullable(&thread.snoozed_until),
                "wakeLabel": snoozed_until.map_or(Value::Null, |u| wake_label(u, now_ms).into()),
                "wakeDescription": snoozed_until
                    .and_then(|u| input.describe_wake.as_ref().map(|d| d(u)))
                    .map_or(Value::Null, Value::String),
                "workingLabel": working_label(thread, now_ms),
                "selected": input.selected_keys.contains(&key),
                "jumpLabel": if input.show_jump_hints {
                    input.jump_labels.get(place).map_or(Value::Null, |l| l.clone().into())
                } else {
                    Value::Null
                },
                // What resting the pointer on the row shows: its project,
                // branch and latest activity.
                "preview": {
                    "project": project_names.get(project_key.as_str()).copied().unwrap_or(""),
                    "branch": nullable(&thread.branch),
                    "activity": format!("Active {}", ago(&thread.updated_at, now_ms)),
                },
                "wokeAt": nullable(&visible_woke_at(thread, now_ms)),
                "offline": offline,
                "unsentDraft": input.unsent_draft_keys.contains(&key) && key != active_key,
                "movingTo": nullable(&thread.moving_to),
                "canSettle": !offline && capabilities.settlement,
                "canSnooze": !offline && capabilities.snooze && can_snooze(thread, now_ms),
                "plugin": if thread.plugin_id.is_empty() {
                    Value::Null
                } else {
                    json!({"id": thread.plugin_id, "kind": thread.plugin_kind})
                },
            }));
        }
        Value::Array(rows)
    };
    let (pinned, active, working_rows, snoozed, settled, tree_rows);
    if let Some(tree) = &input.tree {
        // The legacy tree's projects (Tree), each {key, displayName,
        // environmentId, projectId, workspaceRoot, memberKeys,
        // threadCount, status, expanded, threads, more ("more", "less",
        // or null when every thread shows)}.
        let mut by_project: HashMap<&str, Vec<&Thread>> = HashMap::new();
        let mut snoozed_keys: HashSet<String> = HashSet::new();
        let mut parked_keys: HashSet<String> = HashSet::new();
        let mut physical = String::new();
        for (section, is_snoozed, is_parked) in [
            (&sections.pinned, false, false),
            (&sections.active, false, false),
            (&sections.snoozed, true, true),
            (&sections.settled, false, true),
        ] {
            for &thread in section {
                thread.write_project_key(&mut physical);
                let Some(&logical) = logical_by_physical.get(physical.as_str()) else {
                    continue;
                };
                if is_snoozed {
                    snoozed_keys.insert(thread.key());
                }
                if is_parked {
                    parked_keys.insert(thread.key());
                }
                by_project.entry(logical).or_default().push(thread);
            }
        }
        let open = active_key.clone();
        let limit = clamp_thread_preview_count(tree.preview_count) as usize;
        let mut projects_out: Vec<Value> = Vec::new();
        for group in &input.projects {
            if scoped.is_some_and(|g| g.key != group.key) {
                continue;
            }
            let mut listed = by_project
                .get(group.key.as_str())
                .cloned()
                .unwrap_or_default();
            // Newest first; ties go to the greater id, as the web's
            // sortThreads. Each thread's time is read once.
            let mut order: Vec<(f64, &Thread)> = listed
                .iter()
                .map(|t| (thread_sort_timestamp(t, &tree.thread_sort_order), *t))
                .collect();
            order.sort_by(|(left_at, left), (right_at, right)| {
                right_at
                    .partial_cmp(left_at)
                    .unwrap_or(Ordering::Equal)
                    .then_with(|| right.id.cmp(&left.id))
            });
            listed = order.into_iter().map(|(_, t)| t).collect();
            let expanded = !tree.folded.contains(&group.key);
            let all = tree.showing_all.contains(&group.key);
            let overflowing = listed.len() > limit;
            let mut rows: Vec<Value> = Vec::new();
            for (i, thread) in listed.iter().enumerate() {
                // Folded, the open thread still shows under its project.
                let shown = if expanded {
                    all || i < limit
                } else {
                    thread.key() == open
                };
                if !shown {
                    continue;
                }
                let is_snoozed = snoozed_keys.contains(&thread.key());
                let is_parked = parked_keys.contains(&thread.key());
                let mut made = convert(
                    std::slice::from_ref(thread),
                    is_snoozed,
                    is_parked,
                    usize::MAX,
                );
                let mut row = made
                    .as_array_mut()
                    .and_then(|rows| rows.pop())
                    .unwrap_or(Value::Null);
                // The section it would sit in, for the row's actions.
                if let Some(map) = row.as_object_mut() {
                    map.insert(
                        "section".into(),
                        if is_snoozed {
                            "snoozed"
                        } else if is_parked {
                            "settled"
                        } else if thread.pinned_at.is_some() {
                            "pinned"
                        } else {
                            "active"
                        }
                        .into(),
                    );
                }
                rows.push(row);
            }
            let mut project = group.summary.clone();
            project.insert(
                "memberKeys".into(),
                Value::Array(
                    group
                        .member_keys
                        .iter()
                        .cloned()
                        .map(Value::String)
                        .collect(),
                ),
            );
            project.insert(
                "threadCount".into(),
                thread_counts
                    .get(group.key.as_str())
                    .copied()
                    .unwrap_or(0)
                    .into(),
            );
            let statuses = thread_statuses
                .get(group.key.as_str())
                .map_or(&[][..], Vec::as_slice);
            project.insert("status".into(), most_urgent_status(statuses).into());
            project.insert("expanded".into(), expanded.into());
            project.insert("draggable".into(), tree.manual.into());
            project.insert("threads".into(), Value::Array(rows));
            project.insert(
                "more".into(),
                if !expanded || !overflowing {
                    Value::Null
                } else if all {
                    "less".into()
                } else {
                    "more".into()
                },
            );
            projects_out.push(Value::Object(project));
        }
        tree_rows = Value::Array(projects_out);
        sections = Partition::default();
        pinned = Value::Array(Vec::new());
        active = Value::Array(Vec::new());
        working_rows = Value::Array(Vec::new());
        snoozed = Value::Array(Vec::new());
        settled = Value::Array(Vec::new());
    } else {
        tree_rows = Value::Array(Vec::new());
        pinned = convert(&sections.pinned, false, false, usize::MAX);
        active = convert(&sections.active, false, false, usize::MAX);
        working_rows = convert(&working_threads, false, false, usize::MAX);
        snoozed = convert(&sections.snoozed, true, true, usize::MAX);
        settled = convert(&sections.settled, false, true, input.settled_limit);
    }

    let projects: Vec<Value> = input
        .projects
        .iter()
        .map(|group| {
            let mut project = group.summary.clone();
            project.insert(
                "memberKeys".into(),
                Value::Array(
                    group
                        .member_keys
                        .iter()
                        .cloned()
                        .map(Value::String)
                        .collect(),
                ),
            );
            project.insert(
                "threadCount".into(),
                thread_counts
                    .get(group.key.as_str())
                    .copied()
                    .unwrap_or(0)
                    .into(),
            );
            let statuses = thread_statuses
                .get(group.key.as_str())
                .map_or(&[][..], Vec::as_slice);
            project.insert("status".into(), most_urgent_status(statuses).into());
            Value::Object(project)
        })
        .collect();
    let drafts: Vec<Value> = input
        .drafts
        .iter()
        .filter(|draft| {
            scoped.is_none_or(|g| draft.get("projectKey").and_then(Value::as_str) == Some(&g.key))
        })
        .cloned()
        .collect();
    let mut local_projects = Vec::new();
    if let Some(local) = &input.local_environment_id {
        for group in &input.projects {
            for member in group.members.iter().filter(|m| &m.environment_id == local) {
                local_projects.push(json!({
                    "key": member.key(),
                    "logicalProjectKey": group.key,
                    "displayName": member.title,
                    "environmentId": member.environment_id,
                    "projectId": member.id,
                    "workspaceRoot": member.workspace_root,
                }));
            }
        }
    }
    // In the order the rows render.
    let selected: Vec<&String> = view
        .ordered_keys
        .iter()
        .filter(|k| input.selected_keys.contains(*k))
        .collect();
    // Built field by field: `json!` would copy each section's rows.
    let mut state = Map::new();
    let mut field = |key: &str, value: Value| {
        state.insert(key.to_owned(), value);
    };
    field("localEnvironmentId", nullable(&input.local_environment_id));
    field("localProjects", Value::Array(local_projects));
    field("localFolders", input.local_folders.into());
    field("projects", Value::Array(projects));
    field("scopeProjectKey", nullable(scope_project_key));
    field("pinned", pinned);
    field("active", active);
    field("working", working_rows);
    // While the Working section is on the inbox keeps its own order: no
    // arranging.
    field("workingShelf", working_shelf.is_some().into());
    let open = &input.active_thread_key;
    field(
        "tally",
        tally(
            threads,
            working_shelf,
            &input.offline_environments,
            open,
            now_ms,
        ),
    );
    field("snoozed", snoozed);
    field("settled", settled);
    field("settledTotal", sections.settled.len().into());
    field("settledPage", input.settled_page.into());
    field("drafts", Value::Array(drafts));
    field("activeThreadKey", nullable(&input.active_thread_key));
    field("activeDraftId", input.active_draft_id.clone());
    field(
        "mode",
        if input.tree.is_some() {
            "tree"
        } else {
            "attention"
        }
        .into(),
    );
    field("tree", tree_rows);
    field("selectedKeys", json!(selected));
    view.state = Rc::new(Value::Object(state));
    view
}

// The order of the pinned and the active threads is kept as one key per
// thread (pinOrderKey, activeOrderKey): base-26 strings that sort as text,
// so moving a thread writes its own key only.

const ORDER_DIGITS: &[u8] = b"abcdefghijklmnopqrstuvwxyz";

fn valid_order_key(key: &str) -> bool {
    // A trailing lowest digit leaves no room for a key just before this one.
    !key.is_empty()
        && key.bytes().all(|c| c.is_ascii_lowercase())
        && !key.ends_with(ORDER_DIGITS[0] as char)
}

fn digit(c: u8) -> usize {
    (c - b'a') as usize
}

/// The midpoint of two digit strings read as fractions; "" is the open bound.
fn order_midpoint(a: &[u8], b: &[u8]) -> String {
    if !b.is_empty() {
        let mut n = 0;
        while n < b.len() && a.get(n).copied().unwrap_or(ORDER_DIGITS[0]) == b[n] {
            n += 1;
        }
        if n > 0 {
            let head = String::from_utf8_lossy(&b[..n]).into_owned();
            return head + &order_midpoint(a.get(n..).unwrap_or(&[]), &b[n..]);
        }
    }
    let digit_a = a.first().map_or(0, |&c| digit(c));
    let digit_b = b.first().map_or(ORDER_DIGITS.len(), |&c| digit(c));
    if digit_b - digit_a > 1 {
        return (ORDER_DIGITS[(digit_a + digit_b).div_ceil(2)] as char).to_string();
    }
    if b.len() > 1 {
        return (b[0] as char).to_string();
    }
    (ORDER_DIGITS[digit_a] as char).to_string() + &order_midpoint(a.get(1..).unwrap_or(&[]), &[])
}

/// A key strictly between two neighbours; no bound is the section's edge.
/// Nothing when the bounds are corrupt or out of order.
pub fn order_key_between(before: Option<&str>, after: Option<&str>) -> Nullable {
    let a = before.unwrap_or("");
    let b = after.unwrap_or("");
    if (!a.is_empty() && !valid_order_key(a))
        || (!b.is_empty() && !valid_order_key(b))
        || (!b.is_empty() && a >= b)
    {
        return None;
    }
    Some(order_midpoint(a.as_bytes(), b.as_bytes()))
}

/// `count` evenly spaced keys, for a section whose threads have none yet.
pub fn spread_order_keys(count: usize) -> Vec<String> {
    let base = ORDER_DIGITS.len() as f64;
    let mut width = 2;
    let mut space = base * base;
    while space <= ((count + 1) * 2) as f64 {
        width += 1;
        space *= base;
    }
    let step = space / (count + 1) as f64;
    (0..count)
        .map(|index| {
            let mut value = (step * (index + 1) as f64).round() as i64;
            if value % ORDER_DIGITS.len() as i64 == 0 {
                value += 1;
            }
            let mut key = Vec::with_capacity(width);
            for _ in 0..width {
                key.push(ORDER_DIGITS[(value % ORDER_DIGITS.len() as i64) as usize]);
                value /= ORDER_DIGITS.len() as i64;
            }
            key.reverse();
            String::from_utf8_lossy(&key).into_owned()
        })
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OrderAssignment {
    /// The thread's key.
    pub key: String,
    pub order_key: String,
}

/// [`plan_reorder`] for a list that shows threads of environments this
/// device cannot write to (offline, asleep, or read-only): the frozen ones
/// take no order key, so the writable ones are ordered among themselves and
/// keyless ones keep floating, unless putting the moved thread where it
/// should read would have to move a frozen keyless thread across a keyed
/// one (`keyless_first`, as in Active) or a keyed one across a frozen
/// keyless one (Pinned), where the write could not hold. None then.
pub fn plan_writable_reorder(
    ordered_keys: &[String],
    order_keys: &HashMap<String, Nullable>,
    moved_key: &str,
    writable: &HashSet<String>,
    keyless_first: bool,
) -> Option<Vec<OrderAssignment>> {
    if !writable.contains(moved_key) {
        return None;
    }
    let frozen_keyless =
        |key: &String| !writable.contains(key) && !matches!(order_keys.get(key), Some(Some(_)));
    let planned: Vec<String> = ordered_keys
        .iter()
        .filter(|key| !frozen_keyless(key))
        .cloned()
        .collect();
    let assignments = plan_reorder(&planned, order_keys, moved_key);
    let mut assigned = HashSet::new();
    for assignment in &assignments {
        if !writable.contains(&assignment.key) {
            return None;
        }
        assigned.insert(assignment.key.clone());
    }
    // Keyless rows sort before keyed ones in Active and after them in
    // Pinned, so a key written on the wrong side of a frozen keyless row
    // cannot hold.
    let mut frozen_before = false;
    let mut assigned_before = false;
    for key in ordered_keys {
        let frozen = frozen_keyless(key);
        let written = assigned.contains(key);
        if (keyless_first && frozen && assigned_before)
            || (!keyless_first && written && frozen_before)
        {
            return None;
        }
        frozen_before = frozen_before || frozen;
        assigned_before = assigned_before || written;
    }
    Some(assignments)
}

/// The writes that put `moved_key` where `ordered_keys` (the section as it
/// should read) has it: one for the moved thread between keyed neighbours,
/// or fresh keys for the whole section when a neighbour has none.
/// `order_keys` holds every thread of the section, the ones not shown too,
/// whose keys stay.
pub fn plan_reorder(
    ordered_keys: &[String],
    order_keys: &HashMap<String, Nullable>,
    moved_key: &str,
) -> Vec<OrderAssignment> {
    let Some(moved) = ordered_keys.iter().position(|k| k == moved_key) else {
        return Vec::new();
    };
    let reserved: HashSet<&str> = order_keys
        .iter()
        .filter(|(k, _)| !ordered_keys.contains(k))
        .filter_map(|(_, v)| v.as_deref())
        .collect();
    let key_of = |k: &String| order_keys.get(k).cloned().flatten();
    let has_before = moved > 0;
    let has_after = moved + 1 < ordered_keys.len();
    let before = has_before
        .then(|| key_of(&ordered_keys[moved - 1]))
        .flatten();
    let after = has_after
        .then(|| key_of(&ordered_keys[moved + 1]))
        .flatten();
    if (!has_before || before.is_some()) && (!has_after || after.is_some()) {
        let mut key = order_key_between(before.as_deref(), after.as_deref());
        while let Some(k) = key.as_deref().filter(|k| reserved.contains(k)) {
            key = order_key_between(Some(k), after.as_deref());
        }
        if let Some(key) = key {
            return vec![OrderAssignment {
                key: moved_key.to_owned(),
                order_key: key,
            }];
        }
    }
    // A neighbour without a key (or corrupt ones): the section gets fresh
    // keys in the new order.
    let fresh: Vec<String> = spread_order_keys(ordered_keys.len() + reserved.len())
        .into_iter()
        .filter(|k| !reserved.contains(k.as_str()))
        .collect();
    ordered_keys
        .iter()
        .zip(fresh)
        .filter(|(key, fresh)| key_of(key).as_deref() != Some(fresh.as_str()))
        .map(|(key, fresh)| OrderAssignment {
            key: key.clone(),
            order_key: fresh,
        })
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SnoozePreset {
    pub id: String,
    pub label: String,
    pub when_label: String,
    pub snoozed_until: String,
}

/// A wake time the user wrote: a date and a time of day in a zone
/// ("2026-09-25", "08:30"), or an amount of minutes, hours or days from now.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CustomSnooze {
    /// "date" or "duration"
    pub mode: String,
    pub date: String,
    pub time: String,
    pub amount: String,
    /// "minutes", "hours" or "days"
    pub unit: String,
}

/// Nothing for what cannot be read, is not in the future, or is a time of
/// day the zone skips (a daylight saving change).
pub fn resolve_custom_snooze<Tz: TimeZone>(
    input: &CustomSnooze,
    now: DateTime<Utc>,
    zone: &Tz,
) -> Nullable {
    let wake: DateTime<Utc> = if input.mode == "duration" {
        let amount: f64 = input.amount.trim().parse().ok()?;
        if !amount.is_finite() || amount <= 0.0 {
            return None;
        }
        let unit = match input.unit.as_str() {
            "minutes" => MINUTE_MS,
            "days" => DAY_MS,
            _ => HOUR_MS,
        };
        now + Duration::milliseconds((amount * unit as f64).round() as i64)
    } else {
        let digits = |s: &str, shape: &str| {
            s.len() == shape.len()
                && s.bytes().zip(shape.bytes()).all(|(c, p)| {
                    if p == b'9' {
                        c.is_ascii_digit()
                    } else {
                        c == p
                    }
                })
        };
        if !digits(&input.date, "9999-99-99") || !digits(&input.time, "99:99") {
            return None;
        }
        let date = NaiveDate::parse_from_str(&input.date, "%Y-%m-%d").ok()?;
        let time = NaiveTime::parse_from_str(&input.time, "%H:%M").ok()?;
        // A time of day the zone skips resolves to another one: that is not
        // what was asked.
        zone.from_local_datetime(&date.and_time(time))
            .earliest()?
            .with_timezone(&Utc)
    };
    (wake > now).then(|| format_iso(&wake))
}

/// Locale AM/PM separators as plain spaces. Newer CLDR data puts a narrow
/// no-break space (U+202F) before AM and PM, which all but vanishes in the
/// monospace meta lines ("8:46AM"), and some locales use a no-break space
/// (U+00A0) for the same separator. The stamp and the snooze labels built
/// from it are short, so a break at that space costs nothing. The QML stamps
/// that cannot call this (ComposerUsageLimits.qml, ConnectionsSettings.qml)
/// repeat the same character set in a regex; extend both if this set grows.
pub fn plain_spaces(text: &str) -> String {
    text.replace(['\u{202F}', '\u{00A0}'], " ")
}

/// "12-hour", "24-hour" or "locale" (the locale's short time), the
/// timestampFormat setting, in `locale`'s words, with plain spaces.
pub fn time_of_day<Tz: TimeZone>(
    local: &DateTime<Tz>,
    timestamp_format: &str,
    locale: &Locale,
) -> String {
    let at = fields(local);
    let time = match timestamp_format {
        "12-hour" => locale.format_pattern(&at, "h:mm AP"),
        "24-hour" => locale.format_pattern(&at, "HH:mm"),
        _ => locale.format_time(&at, FormatType::Short),
    };
    plain_spaces(&time)
}

/// A zoned time as Ljós's locales read one.
fn fields<Tz: TimeZone>(at: &DateTime<Tz>) -> LocalFields {
    LocalFields::from_unix_ms(at.timestamp_millis(), at.offset().fix().local_minus_utc())
}

/// `date` at `hour`:00 in `zone`; an hour a daylight saving change skips
/// lands on the next one, as QDateTime moves it.
fn local_at<Tz: TimeZone>(zone: &Tz, date: NaiveDate, hour: u32) -> Option<DateTime<Tz>> {
    (hour..24).find_map(|h| {
        zone.from_local_datetime(&date.and_hms_opt(h, 0, 0)?)
            .earliest()
    })
}

/// `date` at `hour`:`minute` in `zone`. A time a daylight saving change
/// skips moves on by the change, as JavaScript's `setHours` moves it (the
/// TUI's resolveSnoozePresets): read at the offset before the change, so on
/// Lord Howe's half-hour jump 02:15 is 02:45, and on a one-hour jump 03:15.
fn local_at_time<Tz: TimeZone>(
    zone: &Tz,
    date: NaiveDate,
    hour: u32,
    minute: u32,
) -> Option<DateTime<Tz>> {
    let local = date.and_hms_opt(hour, minute, 0)?;
    zone.from_local_datetime(&local).earliest().or_else(|| {
        let before = zone
            .offset_from_utc_datetime(&(local - Duration::days(1)))
            .fix();
        let utc = local - Duration::seconds(i64::from(before.local_minus_utc()));
        Some(zone.from_utc_datetime(&utc))
    })
}

/// What a set-time option is called by the day it wakes on, not the day it
/// names: "Monday" on a Sunday is "Tomorrow".
fn at_label(day: &str, days_ahead: i64, hour: u32) -> String {
    match days_ahead {
        0 if hour < 12 => "This morning".into(),
        0 if hour < 17 => "This afternoon".into(),
        0 => "This evening".into(),
        1 => "Tomorrow".into(),
        _ if day == "monday" => "Next week".into(),
        _ => {
            let weekday = snooze_options::capitalize(day);
            if days_ahead == 7 {
                format!("Next {weekday}")
            } else {
                weekday
            }
        }
    }
}

/// The snooze choices `options` offer at `now` (resolveSnoozePresets in
/// client-runtime), soonest first. A time later today is offered only while
/// it is more than an hour away, "In 1 hour" covering anything sooner.
/// Options that wake at the same minute are offered once, as the first of
/// them in the user's list: on Sundays "Tomorrow" and "Next week" are both
/// Monday morning. A choice waking on another day whose label does not say
/// so shows the weekday beside its time.
pub fn snooze_presets<Tz: TimeZone>(
    now: &DateTime<Tz>,
    options: &[SnoozeOption],
    timestamp_format: &str,
    locale: &Locale,
) -> Vec<SnoozePreset> {
    let zone = now.timezone();
    let today = now.date_naive();
    let weekday = today.weekday().num_days_from_sunday() as i64; // Sunday = 0, as JavaScript counts
    let mut resolved: Vec<(DateTime<Tz>, String, String, bool)> = options
        .iter()
        .filter_map(|option| match option {
            SnoozeOption::After { minutes } => {
                let wake = now.clone() + Duration::minutes(i64::from(*minutes));
                Some((
                    wake,
                    snooze_options::id(option),
                    snooze_options::after_label(*minutes),
                    false,
                ))
            }
            SnoozeOption::At { day, hour, minute } => {
                let days_ahead = match day.as_str() {
                    "today" => 0,
                    "tomorrow" => 1,
                    named => {
                        let index = [
                            "sunday",
                            "monday",
                            "tuesday",
                            "wednesday",
                            "thursday",
                            "friday",
                            "saturday",
                        ]
                        .iter()
                        .position(|d| *d == named)? as i64;
                        match (index - weekday + 7) % 7 {
                            0 => 7,
                            days => days,
                        }
                    }
                };
                // Calendar-day steps, not 24h offsets, so DST days land on the right date.
                let date = today.checked_add_signed(Duration::days(days_ahead))?;
                let wake = local_at_time(&zone, date, *hour, *minute)?;
                if days_ahead == 0 && (wake.clone() - now.clone()).num_milliseconds() <= HOUR_MS {
                    return None;
                }
                let label = at_label(day, days_ahead, wake.hour());
                let names_day = label != "Next week";
                Some((wake, snooze_options::id(option), label, names_day))
            }
        })
        .collect();
    // Duplicates go in the user's order, before the sort: within a minute the
    // seconds would otherwise pick the one kept.
    let mut minutes = HashSet::new();
    resolved.retain(|(wake, ..)| minutes.insert(wake.timestamp_millis().div_euclid(MINUTE_MS)));
    resolved.sort_by_key(|(wake, ..)| wake.timestamp_millis());
    let mut presets: Vec<SnoozePreset> = Vec::new();
    for (wake, id, label, names_day) in resolved {
        let time = time_of_day(&wake, timestamp_format, locale);
        let when_label = if wake.date_naive() == today || names_day {
            time
        } else {
            format!("{} {time}", locale.format_pattern(&fields(&wake), "ddd"))
        };
        presets.push(SnoozePreset {
            id,
            label,
            when_label,
            snoozed_until: format_iso(&wake),
        });
    }
    presets
}

/// "17:30" today, "tomorrow 9:00", "Mon 9:00", "Jan 5, 9:00".
pub fn wake_description<Tz: TimeZone>(
    snoozed_until: &str,
    now: &DateTime<Tz>,
    timestamp_format: &str,
    locale: &Locale,
) -> String {
    let Some(wake_ms) = parse_iso(Some(snoozed_until)) else {
        return String::new();
    };
    let zone = now.timezone();
    let Some(wake) = zone.timestamp_millis_opt(wake_ms).single() else {
        return String::new();
    };
    let time = time_of_day(&wake, timestamp_format, locale);
    let Some(start_of_today) = local_at(&zone, now.date_naive(), 0) else {
        return time;
    };
    let since = (wake.clone() - start_of_today).num_milliseconds();
    let day_delta = since.div_euclid(DAY_MS);
    let date = |pattern: &str| locale.format_pattern(&fields(&wake), pattern);
    match day_delta {
        0 => time,
        1 => format!("tomorrow {time}"),
        d if d < 7 => format!("{} {time}", date("ddd")),
        _ => format!("{}, {time}", date("MMM d")),
    }
}

/// The local zone's offset now, for callers that hold a UTC clock.
pub fn local_now(now_ms: i64) -> DateTime<FixedOffset> {
    Local
        .timestamp_millis_opt(now_ms)
        .single()
        .map(|t| t.fixed_offset())
        .unwrap_or_else(|| Utc.timestamp_millis_opt(now_ms).unwrap().fixed_offset())
}

#[cfg(test)]
mod tests;
