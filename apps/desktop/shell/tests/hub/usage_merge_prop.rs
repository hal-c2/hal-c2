//! Usage merged across environments, whatever order they answer in: the
//! newest read (the lower id on a tie) owns each transcript directory, so a
//! directory several environments read counts once, its cost and the records
//! it skipped alike (features/settings/usage.feature, "Skipped session
//! records are reported once, with the total"). Three environments read some
//! of three directories, at one of two times, and answer one by one; after
//! each answer the page shows what the answers so far add up to.
//!
//! And whatever the user does meanwhile: they choose a window, an environment
//! and the providers that count, while environments answer with what they last
//! saved, exactly, late or not at all. The page shows the window chosen once
//! it has figures, or none are to come, and the one before until then; a
//! hidden provider counts nowhere; and what is still being read is said of
//! nothing else ("Switching the period keeps the previous one on screen until
//! the new one answers", "Only the figures still being read are dimmed").

use std::cell::Cell;
use std::collections::BTreeMap;
use std::rc::Rc;

use chrono::{DateTime, Utc};
use hal_c2_shell::controllers::usage::{Usage, Zone};
use hal_c2_shell::controllers::usage_prices::{Environment, set_environments};
use hal_c2_shell::json::Json;
use hal_c2_shell::mc::McError;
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
    /// Whether the MC says what the cost is made of.
    split: bool,
}

/// One environment's answer: when it read, and each directory it read.
#[derive(Clone, Debug)]
struct Answer {
    time: usize,
    reads: [Option<Read>; 3],
}

fn read() -> impl Strategy<Value = Option<Read>> {
    proptest::option::of(
        (1u8..5, 0u8..4, any::<bool>()).prop_map(|(cost, skipped, split)| Read {
            cost,
            skipped,
            split,
        }),
    )
}

fn answer() -> impl Strategy<Value = Answer> {
    (0..TIMES.len(), [read(), read(), read()]).prop_map(|(time, reads)| Answer { time, reads })
}

fn summary(answer: &Answer, saved: bool) -> Json {
    let mut sources = Vec::new();
    let mut buckets = Vec::new();
    for ((provider, home), read) in DIRECTORIES.iter().zip(&answer.reads) {
        let Some(read) = read else { continue };
        sources.push(json!({
            "status": "ok", "distinctSessions": 1, "malformedRecords": read.skipped,
            "fingerprint": {"hostId": "h", "provider": provider, "resolvedHomePath": home, "volumeId": "v"},
        }));
        let parts = if read.split {
            json!({"fast": {"outputUsd": read.cost}})
        } else {
            json!({"unsplitUsd": read.cost})
        };
        if saved {
            sources.last_mut().unwrap()["refreshing"] = json!(true);
        }
        buckets.push(json!({
            "costParts": parts,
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
                Ok(summary(&answers[index], false)),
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

/// What the user and the environments do.
#[derive(Clone, Debug)]
enum Step {
    Window(i64),
    Scope(Option<usize>),
    Toggle(usize),
    /// Answers the environment's last ask; saved figures only where asked for.
    Answer {
        environment: usize,
        saved: bool,
        answer: Option<Answer>,
    },
    /// Answers an ask of a read since replaced.
    Late(usize, Answer),
}

fn step() -> impl Strategy<Value = Step> {
    let environment = 0..ENVIRONMENTS.len();
    prop_oneof![
        2 => prop_oneof![Just(7i64), Just(30), Just(90)].prop_map(Step::Window),
        1 => proptest::option::of(environment.clone()).prop_map(Step::Scope),
        1 => (0..DIRECTORIES.len()).prop_map(Step::Toggle),
        6 => (environment.clone(), any::<bool>(), proptest::option::weighted(0.8, answer()))
            .prop_map(|(environment, saved, answer)| Step::Answer { environment, saved, answer }),
        1 => (environment, answer()).prop_map(|(environment, answer)| Step::Late(environment, answer)),
    ]
}

/// What is held of an environment: its figures, whether they are only saved
/// ones, and the ask it has yet to answer, by its place among the calls.
#[derive(Clone, Debug, Default)]
struct Held {
    figures: Option<(Answer, bool)>,
    asked: Option<usize>,
}

type Holds = BTreeMap<usize, Held>;

#[derive(Debug)]
struct Model {
    window: i64,
    scope: Option<usize>,
    hidden: [bool; 3],
    held: Holds,
    before: Option<(i64, Holds)>,
}

impl Model {
    /// Every environment chosen was asked again, in turn: the last calls.
    fn read(&mut self, hub: &Hub) {
        let chosen: Vec<usize> = (0..ENVIRONMENTS.len())
            .filter(|at| self.scope.is_none_or(|only| only == *at))
            .collect();
        let first = hub.mc.calls.borrow().len() - chosen.len();
        self.held = chosen
            .into_iter()
            .zip(first..)
            .map(|(at, asked)| {
                let figures = self.held.get(&at).and_then(|held| held.figures.clone());
                (
                    at,
                    Held {
                        figures,
                        asked: Some(asked),
                    },
                )
            })
            .collect();
        self.settle();
    }

    fn settle(&mut self) {
        let mut held = self.held.values();
        if held.clone().any(|h| h.figures.is_some()) || held.all(|h| h.asked.is_none()) {
            self.before = None;
        }
    }

    fn apply(&mut self, hub: &Hub, step: &Step) {
        match step {
            Step::Window(days) => {
                hub.dispatch("usage.window", json!({"days": days}));
                if *days == self.window {
                    return;
                }
                let held = std::mem::take(&mut self.held);
                if self.before.is_none() && held.values().any(|h| h.figures.is_some()) {
                    self.before = Some((self.window, held));
                }
                self.window = *days;
                if let Some((_, held)) = self.before.take_if(|(before, _)| before == days) {
                    self.held = held;
                }
                self.read(hub);
            }
            Step::Scope(only) => {
                let id = only.map_or("", |at| ENVIRONMENTS[at]);
                hub.dispatch("usage.environment", json!({"id": id}));
                if *only != self.scope {
                    self.scope = *only;
                    self.read(hub);
                }
            }
            Step::Toggle(provider) => {
                hub.dispatch("usage.provider", json!({"id": DIRECTORIES[*provider].0}));
                self.hidden[*provider] ^= true;
            }
            Step::Answer {
                environment,
                saved,
                answer,
            } => {
                let Some(held) = self.held.get_mut(environment) else {
                    return;
                };
                let Some(asked) = held.asked.take() else {
                    return;
                };
                let provisional = hub.mc.calls.borrow()[asked].2["provisional"] == json!(true);
                // Of nothing, no source is still being read.
                let any = answer
                    .as_ref()
                    .is_some_and(|a| a.reads.iter().any(Option::is_some));
                let saved = *saved && provisional && any;
                let result = answer
                    .as_ref()
                    .map(|answer| summary(answer, saved))
                    .ok_or_else(|| McError::new("boom"));
                hub.mc.reply(&hub.engine, asked, result);
                held.figures = answer.clone().map(|answer| (answer, saved));
                if saved {
                    // The exact ones are asked for at once.
                    held.asked = Some(hub.mc.calls.borrow().len() - 1);
                }
                self.settle();
            }
            Step::Late(environment, answer) => {
                let live: Vec<usize> = self.held.values().filter_map(|h| h.asked).collect();
                let calls = hub.mc.calls.borrow().len();
                // `reply` says whether that call was still open.
                for asked in (0..calls).filter(|at| !live.contains(at)) {
                    let (id, method, _) = hub.mc.calls.borrow()[asked].clone();
                    if id == ENVIRONMENTS[*environment]
                        && method == "server.getUsageSummary"
                        && hub.mc.reply(&hub.engine, asked, Ok(summary(answer, false)))
                    {
                        return;
                    }
                }
            }
        }
    }

    /// {cost, what of it is not split, whether any is still being read} of
    /// what shows, or none.
    fn shown(&self) -> (i64, Option<(f64, f64, bool)>) {
        let (days, held) = match &self.before {
            Some((days, held)) => (*days, held),
            None => (self.window, &self.held),
        };
        let figures: Vec<&(Answer, bool)> = held
            .iter()
            .filter(|(at, _)| self.scope.is_none_or(|only| only == **at))
            .filter_map(|(_, held)| held.figures.as_ref())
            .collect();
        if figures.is_empty() {
            return (days, None);
        }
        let (mut cost, mut unsplit, mut refreshing) = (0.0, 0.0, false);
        for directory in (0..DIRECTORIES.len()).filter(|at| !self.hidden[*at]) {
            let owner = figures
                .iter()
                .filter_map(|(answer, saved)| {
                    let read = answer.reads[directory].as_ref()?;
                    Some((answer.time, read, *saved))
                })
                .reduce(|best, next| if next.0 > best.0 { next } else { best });
            if let Some((_, read, saved)) = owner {
                cost += f64::from(read.cost);
                refreshing |= saved;
                if !read.split {
                    unsplit += f64::from(read.cost);
                }
            }
        }
        (days, Some((cost, unsplit, refreshing)))
    }
}

/// The parts of `list`: all of them, and those not split.
fn parts(list: &Json) -> (f64, f64) {
    let rows = list.as_array().into_iter().flatten();
    rows.fold((0.0, 0.0), |(all, unsplit), row| {
        let usd = row["usd"].as_f64().unwrap_or(0.0);
        let not = if row["unsplit"] == json!(true) {
            usd
        } else {
            0.0
        };
        (all + usd, unsplit + not)
    })
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(96))]

    #[test]
    fn the_page_shows_the_window_it_names_whatever_the_order(
        steps in proptest::collection::vec(step(), 1..24),
    ) {
        let hub = rig();
        let mut model = Model {
            window: 30,
            scope: None,
            hidden: [false; 3],
            held: Holds::new(),
            before: None,
        };
        model.read(&hub);
        for step in &steps {
            model.apply(&hub, step);
            let page = hub.published("usage");
            let (days, shown) = model.shown();
            prop_assert_eq!(&page["windowDays"], &json!(model.window));
            prop_assert_eq!(&page["shownDays"], &json!(days), "{:?}: {}", step, page);
            prop_assert_eq!(page["waiting"] != json!(""), days != model.window);
            let summary = &page["summary"];
            let Some((cost, unsplit, refreshing)) = shown else {
                prop_assert_eq!(summary, &Json::Null, "{:?}", step);
                continue;
            };
            prop_assert_eq!(summary["costUsd"].as_f64(), Some(cost), "{:?}: {}", step, page);
            prop_assert_eq!(&summary["refreshing"], &json!(refreshing), "{:?}: {}", step, page);
            if summary["costs"].is_null() {
                prop_assert_eq!(cost, unsplit);
            } else {
                for by in ["byType", "bySpeed"] {
                    prop_assert_eq!(parts(&summary["costs"][by]), (cost, unsplit));
                }
            }
            for row in page["providers"].as_array().unwrap() {
                let at = DIRECTORIES.iter().position(|(id, _)| row["id"] == json!(id)).unwrap();
                prop_assert_eq!(&row["shown"], &json!(!model.hidden[at]));
            }
        }
    }
}
