//! A Stop the agent has not finished, from a thread's runs and turn items:
//! upstream's `presentRunStop` (pingdotgg/t3code#27252). The MC records the
//! user's Stop as `turn-item:run:<runId>:signal:interrupt-request`; while
//! its run is still active the thread is stopping, and once the MC gave up
//! waiting for the agent (`unresponsiveAt`) Force stop is offered. The run's
//! `run_interrupt_result` ends it.

use std::collections::BTreeMap;

use super::summary::{Obj, text};

/// Run statuses whose turn may still be running.
const ACTIVE: [&str; 4] = ["preparing", "starting", "running", "waiting"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RunStop {
    /// The agent did not answer Stop in time: Force stop is offered.
    pub unresponsive: bool,
    /// The run Stop went to, the one Force stop ends.
    pub run_id: String,
    /// The run already ended; the Stop went to its background work.
    pub background: bool,
}

fn ordinal(run: &Obj) -> i64 {
    run.get("ordinal").and_then(|v| v.as_i64()).unwrap_or(0)
}

/// The Stop of the thread's active run, else of its latest started one.
pub fn present(runs: &BTreeMap<String, Obj>, items: &BTreeMap<String, Obj>) -> Option<RunStop> {
    let mut active: Option<(&str, &Obj)> = None;
    let mut latest: Option<(&str, &Obj)> = None;
    for (id, run) in runs {
        let status = text(run, "status");
        // Queued follow-ups never ran, so they hold no Stop of their own.
        if status != "queued" && latest.is_none_or(|(_, l)| ordinal(run) > ordinal(l)) {
            latest = Some((id, run));
        }
        if ACTIVE.contains(&status) && active.is_none_or(|(_, a)| ordinal(run) > ordinal(a)) {
            active = Some((id, run));
        }
    }
    let (run_id, _) = active.or(latest)?;
    let mut request: Option<&Obj> = None;
    for item in items.values() {
        if text(item, "runId") != run_id {
            continue;
        }
        match text(item, "type") {
            "run_interrupt_result" => return None,
            "run_interrupt_request" => request = Some(item),
            _ => {}
        }
    }
    let request = request?;
    let unresponsive = !text(request, "unresponsiveAt").is_empty();
    if active.is_none() && !unresponsive {
        return None;
    }
    Some(RunStop {
        unresponsive,
        run_id: run_id.to_owned(),
        background: active.is_none(),
    })
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::thread_view::summary::as_object;

    fn map(entries: &[(&str, serde_json::Value)]) -> BTreeMap<String, Obj> {
        entries
            .iter()
            .map(|(id, value)| ((*id).to_owned(), as_object(value).clone()))
            .collect()
    }

    fn request(run: &str, unresponsive: bool) -> (&'static str, serde_json::Value) {
        let mut item = json!({"type": "run_interrupt_request", "runId": run});
        if unresponsive {
            item["unresponsiveAt"] = json!("2026-12-15T10:00:15Z");
        }
        ("turn-item:run:r1:signal:interrupt-request", item)
    }

    fn state(
        runs: &[(&str, serde_json::Value)],
        items: &[(&str, serde_json::Value)],
    ) -> Option<bool> {
        present(&map(runs), &map(items)).map(|stop| stop.unresponsive)
    }

    #[test]
    fn presents_a_stop_until_the_run_really_ends() {
        let running = [("r1", json!({"status": "running", "ordinal": 1}))];
        let completed = [("r1", json!({"status": "completed", "ordinal": 1}))];
        let result = (
            "turn-item:run:r1:signal:interrupt-result",
            json!({"type": "run_interrupt_result", "runId": "r1"}),
        );
        assert_eq!(state(&running, &[]), None);
        assert_eq!(state(&running, &[request("r1", false)]), Some(false));
        assert_eq!(state(&running, &[request("r1", true)]), Some(true));
        assert_eq!(state(&running, &[request("r1", true), result]), None);
        // A settled run's background work stopping is the background notice's.
        assert_eq!(state(&completed, &[request("r1", false)]), None);
        assert_eq!(state(&completed, &[request("r1", true)]), Some(true));
        let queued = [
            ("r1", json!({"status": "completed", "ordinal": 1})),
            ("r2", json!({"status": "queued", "ordinal": 2})),
        ];
        assert_eq!(state(&queued, &[request("r1", true)]), Some(true));
    }

    #[test]
    fn a_newer_run_has_no_stop_of_an_older_one() {
        let runs = [
            ("r1", json!({"status": "running", "ordinal": 1})),
            ("r2", json!({"status": "running", "ordinal": 2})),
        ];
        assert_eq!(state(&runs, &[request("r1", true)]), None);
    }
}
