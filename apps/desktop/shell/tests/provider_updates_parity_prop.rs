//! The provider-update state machines on a pinned clock (port of mobile-qt's
//! tst_ProviderUpdateRowsProp). Rows: updates started on two environments,
//! answered (to the current request or a stale one, with an error or a view),
//! refused, and timing out; after every step each row says what the model
//! expects, the next deadline is the earliest running one, an answer to a
//! request started again is dropped, and an answer to the current one
//! replaces its timeout however late. Sidebar: providers whose update states
//! change, the notice dismissed and expiring; it never shows a key once
//! dismissed or timed out, and a success alone carries a deadline.

use std::collections::{BTreeMap, HashSet};

use chrono::{DateTime, TimeDelta, Utc};
use hal_c2_shell::json::Json;
use hal_c2_shell::provider_updates::{
    Group, Notice, RowStatus, Rows, Sidebar, View, group, latest_checked_at, notice,
};
use proptest::prelude::*;
use serde_json::json;

const ENVIRONMENTS: [&str; 2] = ["windows", "wsl"];
const ERRORS: [&str; 3] = ["", "npm is not installed", "boom"];
const PHASES: [&str; 4] = ["succeeded", "failed", "unchanged", "running"];
const TIMED_OUT: &str = "Update timed out — try again.";

fn epoch() -> DateTime<Utc> {
    "2026-09-23T09:00:00Z".parse().unwrap()
}

fn at(ms: i64) -> DateTime<Utc> {
    epoch() + TimeDelta::milliseconds(ms)
}

/// An outdated Codex that has not been updated: its row names it while idle.
fn codex_group(environment: &str) -> Group {
    let codex = json!({
        "instanceId": "codex",
        "driver": "codex",
        "enabled": true,
        "checkedAt": "2026-09-23T09:00:00.000Z",
        "versionAdvisory": {
            "status": "behind_latest",
            "currentVersion": "0.50.0",
            "latestVersion": "0.51.0",
            "updateCommand": "npm i -g codex",
            "canUpdate": true,
        },
    });
    group(environment, environment, &[codex], false)
}

// ---- Rows ----

#[derive(Clone, Debug, Default)]
struct RowModel {
    version: i32,
    running: bool,
    deadline: Option<i64>,
    error: String,
    /// The kept terminal phase and its description.
    result: Option<(String, String)>,
}

#[derive(Clone, Debug, Default)]
struct RowsModel {
    now: i64,
    rows: BTreeMap<&'static str, RowModel>,
}

impl RowsModel {
    fn row(&self, id: &str) -> RowModel {
        self.rows.get(id).cloned().unwrap_or_default()
    }
}

#[derive(Default)]
struct RowsSut {
    rows: Rows,
    now: i64,
}

fn check_rows(expected: &RowsModel, sut: &RowsSut) -> Result<(), TestCaseError> {
    let mut next: Option<i64> = None;
    for id in ENVIRONMENTS {
        let row = expected.row(id);
        let status = sut.rows.status(&codex_group(id), "");
        let want = if !row.error.is_empty() {
            ("failed".to_owned(), row.error.clone())
        } else if let Some((phase, text)) = &row.result {
            if phase == "succeeded" {
                ("success".to_owned(), "Updated".to_owned())
            } else {
                (phase.clone(), text.clone())
            }
        } else if row.running {
            ("loading".to_owned(), "Updating…".to_owned())
        } else {
            ("idle".to_owned(), "Codex".to_owned())
        };
        let RowStatus { kind, text } = status;
        prop_assert_eq!((kind, text), want);
        prop_assert_eq!(sut.rows.running(id), row.running);
        // Only a running row waits on a deadline.
        prop_assert_eq!(row.deadline.is_some(), row.running);
        if let Some(deadline) = row.deadline
            && next.is_none_or(|n| deadline < n)
        {
            next = Some(deadline);
        }
    }
    prop_assert_eq!(sut.rows.deadline(), next.map(at));
    Ok(())
}

#[derive(Clone, Debug)]
enum RowStep {
    Start(&'static str),
    Settle {
        id: &'static str,
        current: bool,
        other: i32,
        error: &'static str,
        phase: Option<&'static str>,
    },
    Refuse(&'static str, &'static str),
    Advance(i64),
}

fn environment() -> impl Strategy<Value = &'static str> {
    proptest::sample::select(ENVIRONMENTS.to_vec())
}

fn row_step() -> impl Strategy<Value = RowStep> {
    prop_oneof![
        2 => environment().prop_map(RowStep::Start),
        2 => (
            environment(),
            any::<bool>(),
            1i32..6,
            proptest::sample::select(ERRORS.to_vec()),
            proptest::option::of(proptest::sample::select(PHASES.to_vec())),
        )
            .prop_map(|(id, current, other, error, phase)| RowStep::Settle { id, current, other, error, phase }),
        1 => (environment(), proptest::sample::select(ERRORS[1..].to_vec())).prop_map(|(i, e)| RowStep::Refuse(i, e)),
        1 => proptest::sample::select(vec![
            1_000,
            Rows::EXPIRY_MS / 2,
            Rows::EXPIRY_MS,
            Rows::EXPIRY_MS + 1,
        ])
        .prop_map(RowStep::Advance),
    ]
}

fn run_row(step: &RowStep, model: &mut RowsModel, sut: &mut RowsSut) -> Result<(), TestCaseError> {
    match step {
        RowStep::Start(id) => {
            let was_running = model.row(id).running;
            let now = model.now;
            let row = model.rows.entry(id).or_default();
            if !row.running {
                row.version += 1;
                row.running = true;
                row.deadline = Some(now + Rows::EXPIRY_MS);
                row.error.clear();
                row.result = None;
            }
            let version = sut.rows.start(id, at(sut.now));
            if was_running {
                prop_assert_eq!(version, None);
            } else {
                prop_assert_eq!(version, Some(model.row(id).version));
            }
        }
        RowStep::Settle {
            id,
            current,
            other,
            error,
            phase,
        } => {
            let now_version = model.row(id).version;
            // The current request, else a stale or never-made one.
            if *current && now_version == 0 {
                return Ok(());
            }
            let version = if *current {
                now_version
            } else if *other == now_version {
                now_version + 1
            } else {
                *other
            };
            if let Some(row) = model.rows.get_mut(id)
                && row.version == version
            {
                row.running = false;
                row.deadline = None;
                row.error = (*error).to_owned();
                row.result = None;
                if error.is_empty()
                    && let Some(phase) = phase
                    && *phase != "running"
                {
                    row.result = Some(((*phase).to_owned(), format!("said {phase}")));
                }
            }
            let view = phase.map(|phase| View {
                phase: phase.to_owned(),
                kind: "info".into(),
                title: phase.to_owned(),
                description: format!("said {phase}"),
            });
            sut.rows.settle(id, version, error, view);
        }
        RowStep::Refuse(id, error) => {
            let row = model.rows.entry(id).or_default();
            if !row.running {
                row.error = (*error).to_owned();
                row.result = None;
            }
            sut.rows.refuse(id, error);
        }
        RowStep::Advance(ms) => {
            let timed_out = model
                .rows
                .values()
                .any(|row| row.deadline.is_some_and(|d| d <= model.now + ms));
            model.now += ms;
            let now = model.now;
            for row in model.rows.values_mut() {
                let Some(deadline) = row.deadline else {
                    continue;
                };
                if deadline > now {
                    continue;
                }
                row.deadline = None;
                row.running = false;
                row.error = TIMED_OUT.to_owned();
            }
            sut.now += ms;
            prop_assert_eq!(sut.rows.expire(at(sut.now)), timed_out);
        }
    }
    check_rows(model, sut)
}

// ---- Sidebar ----

const DRIVERS: [&str; 2] = ["codex", "claudeAgent"];
const STATUSES: [&str; 5] = ["", "running", "succeeded", "failed", "unchanged"];
const FINISHED: [&str; 3] = [
    "2026-09-23T08:00:00.000Z",
    "2026-09-23T09:30:00.000Z",
    "2026-09-23T10:00:00.000Z",
];
const CHECKED: [&str; 2] = ["2026-09-23T09:00:00.000Z", "2026-09-23T09:15:00.000Z"];
const MESSAGES: [&str; 2] = ["", "boom"];

#[derive(Clone, Debug)]
struct ProviderSpec {
    status: &'static str,
    finished_at: &'static str,
    checked_at: &'static str,
    message: &'static str,
}

fn providers(specs: &BTreeMap<&'static str, ProviderSpec>) -> Vec<Json> {
    specs
        .iter()
        .map(|(driver, spec)| {
            let mut state = serde_json::Map::new();
            if !spec.status.is_empty() {
                state.insert("status".into(), json!(spec.status));
            }
            if !spec.status.is_empty() && spec.status != "running" {
                state.insert("finishedAt".into(), json!(spec.finished_at));
            }
            if !spec.message.is_empty() {
                state.insert("message".into(), json!(spec.message));
            }
            json!({
                "instanceId": driver,
                "driver": driver,
                "enabled": true,
                "checkedAt": spec.checked_at,
                "updateState": state,
            })
        })
        .collect()
}

#[derive(Clone, Debug, Default)]
struct SidebarModel {
    now: i64,
    specs: BTreeMap<&'static str, ProviderSpec>,
    visible_after: Option<String>,
    dismissed: HashSet<String>,
    notice: Option<Notice>,
    deadline: Option<i64>,
    /// Worked out without `notice`, for the success notice: the first
    /// providers' latest check, and every set of succeeded updates past it
    /// seen so far.
    cutoff: Option<&'static str>,
    successes: HashSet<Vec<(&'static str, &'static str, &'static str)>>,
}

impl SidebarModel {
    /// Sidebar::refresh: a new notice starts its own time, the same one keeps
    /// it.
    fn refresh(&mut self) {
        let next = notice(
            &providers(&self.specs),
            self.visible_after.as_deref().unwrap_or_default(),
            &self.dismissed,
        );
        let same = next.is_some() == self.notice.is_some()
            && next
                .as_ref()
                .zip(self.notice.as_ref())
                .is_none_or(|(a, b)| a.key == b.key);
        if !same {
            self.deadline = None;
            if let Some(next) = &next
                && next.dismiss_after_ms > 0
            {
                self.deadline = Some(self.now + next.dismiss_after_ms);
            }
        }
        self.notice = next;
    }
}

#[derive(Default)]
struct SidebarSut {
    sidebar: Sidebar,
    now: i64,
}

/// The success notice by its own rules, not `notice`'s: none while an
/// update runs or for a success finished before the providers were first
/// checked; and a new set of successes past that, with nothing else past it
/// to announce, shows at once with its own few seconds.
fn check_success(model: &mut SidebarModel, sut: &SidebarSut) -> Result<(), TestCaseError> {
    if model.cutoff.is_none() {
        model.cutoff = model.specs.values().map(|spec| spec.checked_at).max();
    }
    let cutoff = model.cutoff.unwrap_or_default();
    let past = |spec: &ProviderSpec| spec.finished_at >= cutoff;
    let running = model.specs.values().any(|spec| spec.status == "running");
    let succeeded: Vec<_> = model
        .specs
        .iter()
        .filter(|(_, spec)| spec.status == "succeeded" && past(spec))
        .map(|(driver, spec)| (*driver, spec.finished_at, spec.message))
        .collect();
    let others = model
        .specs
        .values()
        .any(|spec| matches!(spec.status, "failed" | "unchanged") && past(spec));
    let shown = sut.sidebar.current().as_ref();
    let success = shown.is_some_and(|notice| notice.tone == "success");
    if running || succeeded.is_empty() {
        prop_assert!(!success, "a success shown with none to show: {:?}", shown);
        prop_assert_eq!(sut.sidebar.deadline(), None);
    }
    let fresh = !succeeded.is_empty() && model.successes.insert(succeeded.clone());
    if fresh && !running && !others {
        let shown = shown.expect("a new success is shown");
        prop_assert_eq!(shown.tone.as_str(), "success");
        prop_assert_eq!(
            shown.title.clone(),
            match succeeded.len() {
                1 if succeeded[0].0 == "codex" => "Codex updated".to_owned(),
                1 => "Claude updated".to_owned(),
                n => format!("{n} providers updated"),
            }
        );
        prop_assert!(!shown.dismissible);
        prop_assert_eq!(sut.sidebar.deadline(), Some(at(model.now + 3_000)));
    }
    Ok(())
}

fn check_sidebar(expected: &SidebarModel, sut: &SidebarSut) -> Result<(), TestCaseError> {
    let shown = sut.sidebar.current();
    prop_assert_eq!(shown.is_some(), expected.notice.is_some());
    if let (Some(shown), Some(want)) = (shown, &expected.notice) {
        prop_assert_eq!(&shown.key, &want.key);
        prop_assert_eq!(&shown.title, &want.title);
        prop_assert_eq!(&shown.description, &want.description);
        // Gone once dismissed or timed out, until its key changes.
        prop_assert!(!expected.dismissed.contains(&shown.key));
    }
    let deadline = sut.sidebar.deadline();
    prop_assert_eq!(deadline.is_some(), expected.deadline.is_some());
    if let Some(deadline) = deadline {
        prop_assert_eq!(Some(deadline), expected.deadline.map(at));
        prop_assert_eq!(shown.as_ref().map(|n| n.tone.as_str()), Some("success"));
    }
    Ok(())
}

#[derive(Clone, Debug)]
enum SidebarStep {
    SetProvider(&'static str, Option<ProviderSpec>),
    Dismiss,
    Advance(i64),
}

fn spec() -> impl Strategy<Value = ProviderSpec> {
    (
        proptest::sample::select(STATUSES.to_vec()),
        proptest::sample::select(FINISHED.to_vec()),
        proptest::sample::select(CHECKED.to_vec()),
        proptest::sample::select(MESSAGES.to_vec()),
    )
        .prop_map(|(status, finished_at, checked_at, message)| ProviderSpec {
            status,
            finished_at,
            checked_at,
            message,
        })
}

fn sidebar_step() -> impl Strategy<Value = SidebarStep> {
    prop_oneof![
        3 => (proptest::sample::select(DRIVERS.to_vec()), proptest::option::of(spec()))
            .prop_map(|(d, s)| SidebarStep::SetProvider(d, s)),
        1 => Just(SidebarStep::Dismiss),
        1 => proptest::sample::select(vec![1_000i64, 2_999, 3_000, 60_000]).prop_map(SidebarStep::Advance),
    ]
}

fn run_sidebar(
    step: &SidebarStep,
    model: &mut SidebarModel,
    sut: &mut SidebarSut,
) -> Result<(), TestCaseError> {
    match step {
        SidebarStep::SetProvider(driver, spec) => {
            match spec {
                Some(spec) => {
                    model.specs.insert(driver, spec.clone());
                }
                None => {
                    model.specs.remove(driver);
                }
            }
            let list = providers(&model.specs);
            if model.visible_after.is_none() && !list.is_empty() {
                model.visible_after = Some(latest_checked_at(&list));
            }
            model.refresh();
            sut.sidebar.set_providers(&list, at(sut.now));
        }
        SidebarStep::Dismiss => {
            if let Some(shown) = &model.notice
                && shown.dismissible
            {
                model.dismissed.insert(shown.key.clone());
                model.refresh();
            }
            sut.sidebar.dismiss(at(sut.now));
        }
        SidebarStep::Advance(ms) => {
            model.now += ms;
            if let (Some(deadline), Some(shown)) = (model.deadline, &model.notice)
                && deadline <= model.now
            {
                model.dismissed.insert(shown.key.clone());
                model.refresh();
            }
            sut.now += ms;
            sut.sidebar.expire(at(sut.now));
        }
    }
    check_success(model, sut)?;
    check_sidebar(model, sut)
}

proptest! {
    /// Each environment's row says how its latest update went.
    #[test]
    fn each_environments_row_says_how_its_latest_update_went(steps in proptest::collection::vec(row_step(), 1..40)) {
        let mut model = RowsModel::default();
        let mut sut = RowsSut::default();
        for step in &steps {
            run_row(step, &mut model, &mut sut)?;
        }
    }

    /// The sidebar notice never returns once dismissed or timed out.
    #[test]
    fn the_sidebar_notice_never_returns_once_dismissed_or_timed_out(steps in proptest::collection::vec(sidebar_step(), 1..40)) {
        let mut model = SidebarModel::default();
        let mut sut = SidebarSut::default();
        for step in &steps {
            run_sidebar(step, &mut model, &mut sut)?;
        }
    }
}
