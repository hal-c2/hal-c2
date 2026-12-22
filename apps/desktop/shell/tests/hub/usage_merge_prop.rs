//! Usage merged across environments, whatever order they answer in: the
//! newest read (the lower id on a tie) owns each transcript directory, so a
//! directory several environments read counts once, its cost and the records
//! it skipped alike (features/settings/usage.feature, "Skipped session
//! records are reported once, with the total"). Three environments read some
//! of three directories, at one of two times, and answer one by one; after
//! each answer the page shows what the answers so far add up to.

use std::cell::Cell;
use std::collections::BTreeMap;
use std::rc::Rc;

use chrono::{DateTime, Utc};
use hal_c2_shell::controllers::usage::{Usage, Zone};
use hal_c2_shell::controllers::usage_prices::{Environment, set_environments};
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const ENVIRONMENTS: [&str; 3] = ["env-a", "env-b", "env-c"];
/// The directories, by provider: each provider reads one.
const DIRECTORIES: [(&str, &str); 3] = [
    ("codex", "/home/sam/.codex"),
    ("claude", "/srv/shared/.claude"),
    ("grok", "/home/sam/.grok"),
];
const TIMES: [&str; 2] = ["2026-03-10T11:00:00Z", "2026-03-10T11:30:00Z"];

/// What one environment read of one directory.
#[derive(Clone, Debug)]
struct Read {
    cost: u8,
    skipped: u8,
}

/// One environment's answer: when it read, and each directory it read.
#[derive(Clone, Debug)]
struct Answer {
    time: usize,
    reads: [Option<Read>; 3],
}

fn read() -> impl Strategy<Value = Option<Read>> {
    proptest::option::of((1u8..5, 0u8..4).prop_map(|(cost, skipped)| Read { cost, skipped }))
}

fn answer() -> impl Strategy<Value = Answer> {
    (0..TIMES.len(), [read(), read(), read()]).prop_map(|(time, reads)| Answer { time, reads })
}

fn summary(answer: &Answer) -> Json {
    let mut sources = Vec::new();
    let mut buckets = Vec::new();
    for ((provider, home), read) in DIRECTORIES.iter().zip(&answer.reads) {
        let Some(read) = read else { continue };
        sources.push(json!({
            "status": "ok", "distinctSessions": 1, "malformedRecords": read.skipped,
            "fingerprint": {"hostId": "h", "provider": provider, "resolvedHomePath": home, "volumeId": "v"},
        }));
        buckets.push(json!({
            "provider": provider, "model": "m", "day": "2026-03-10", "costUsd": read.cost,
            "records": 1, "unpricedRecords": 0,
            "totals": {"uncachedInputTokens": 10, "cachedInputTokens": 0, "outputTokens": 0, "cacheCreationTokens": 0},
        }));
    }
    json!({
        "contractVersion": 6, "readAt": TIMES[answer.time],
        "sources": sources, "buckets": buckets,
    })
}

/// What the answers so far add up to: per directory, its newest reader's
/// cost and skipped records.
fn model(answered: &BTreeMap<usize, Answer>) -> (u64, u64) {
    let (mut cost, mut skipped) = (0, 0);
    for directory in 0..DIRECTORIES.len() {
        // The newest read; on a tie the lower id, which comes first.
        let owner = answered
            .values()
            .filter_map(|answer| answer.reads[directory].as_ref().map(|r| (answer.time, r)))
            .reduce(|best, next| if next.0 > best.0 { next } else { best });
        if let Some((_, read)) = owner {
            cost += u64::from(read.cost);
            skipped += u64::from(read.skipped);
        }
    }
    (cost, skipped)
}

fn rig() -> Hub {
    let hub = Hub::new();
    set_environments(
        &hub.engine,
        ENVIRONMENTS
            .iter()
            .map(|id| Environment {
                id: (*id).into(),
                label: (*id).into(),
                online: true,
            })
            .collect(),
    );
    let now = Rc::new(Cell::new(
        DateTime::parse_from_rfc3339("2026-03-10T12:00:00Z")
            .unwrap()
            .timestamp(),
    ));
    hub.with_controller::<Usage, _>(|u, _| {
        u.set_clock(move || DateTime::<Utc>::from_timestamp(now.get(), 0).unwrap());
        u.set_zone(Zone::fixed("UTC", 0));
    });
    hub.dispatch("usage.metric", json!({"metric": "cost"}));
    hub.dispatch("usage.open", json!({}));
    hub
}

fn skipped_notices(page: &Json) -> Vec<String> {
    page["notices"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Json::as_str)
        .filter(|notice| notice.starts_with("Skipped"))
        .map(str::to_owned)
        .collect()
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(64))]

    #[test]
    fn each_directory_counts_once_by_its_newest_read_whatever_the_order(
        answers in [answer(), answer(), answer()],
        order in Just(vec![0usize, 1, 2]).prop_shuffle(),
    ) {
        let hub = rig();
        let mut answered = BTreeMap::new();
        for index in order {
            hub.mc.answer_on(
                &hub.engine,
                ENVIRONMENTS[index],
                "server.getUsageSummary",
                Ok(summary(&answers[index])),
            );
            answered.insert(index, answers[index].clone());
            let (cost, skipped) = model(&answered);
            let page = hub.published("usage");
            prop_assert_eq!(
                page["summary"]["costUsd"].as_f64(),
                Some(cost as f64),
                "after {:?} the page is {}", answered, page
            );
            let expected: Vec<String> = match skipped {
                0 => vec![],
                1 => vec!["Skipped 1 session record that could not be read.".into()],
                n => vec![format!("Skipped {n} session records that could not be read.")],
            };
            prop_assert_eq!(skipped_notices(&page), expected, "after {:?}", answered);
        }
    }
}
