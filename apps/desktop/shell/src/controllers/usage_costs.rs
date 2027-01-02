//! What usage adds up to ([`usage`](super::usage)): the tokens and cost of the
//! MC's buckets, and what a cost is made of. The MC sends a cost's parts with
//! each bucket (`costParts`, packages/contracts/src/usage.ts); a cost known
//! only as a total stays named as not split, and its parts are never
//! estimated. The parts listed add up to the total beside them, as written.

use std::ops::AddAssign;

use serde_json::json;

use crate::json::Json;

const TOKEN_TYPES: [(&str, &str); 4] = [
    ("uncachedInputUsd", "Input"),
    ("cachedInputUsd", "Cached input"),
    ("cacheCreationUsd", "Cache writes"),
    ("outputUsd", "Output"),
];
const SPEEDS: [(&str, &str); 3] = [
    ("standard", "Standard speed"),
    ("fast", "Fast"),
    ("ultrafast", "Ultrafast"),
];
const NOT_SPLIT: &str = "Not split";

fn number(object: &Json, field: &str) -> f64 {
    object.get(field).and_then(Json::as_f64).unwrap_or(0.0)
}

/// Buckets added up.
#[derive(Clone, Copy, Debug, Default)]
pub struct Spent {
    pub cost: f64,
    pub tokens: f64,
    /// The usage source's own count: buckets would count a session once a day.
    pub sessions: f64,
    pub records: f64,
    pub unpriced: f64,
    /// The tokens `cost` leaves out: their model has no known price.
    pub unpriced_tokens: f64,
    pub savings: f64,
    pub uncached: f64,
    pub cached: f64,
    pub creation: f64,
    pub output: f64,
    /// A part of `output`.
    pub reasoning: f64,
    /// `cost` by [`TOKEN_TYPES`] and again by [`SPEEDS`]; either makes up all
    /// of it with `unsplit`.
    types: [f64; 4],
    speeds: [f64; 3],
    unsplit: f64,
}

impl AddAssign<&Spent> for Spent {
    fn add_assign(&mut self, other: &Spent) {
        self.cost += other.cost;
        self.tokens += other.tokens;
        self.sessions += other.sessions;
        self.records += other.records;
        self.unpriced += other.unpriced;
        self.unpriced_tokens += other.unpriced_tokens;
        self.savings += other.savings;
        self.uncached += other.uncached;
        self.cached += other.cached;
        self.creation += other.creation;
        self.output += other.output;
        self.reasoning += other.reasoning;
        self.unsplit += other.unsplit;
        for (sum, part) in self.types.iter_mut().zip(other.types) {
            *sum += part;
        }
        for (sum, part) in self.speeds.iter_mut().zip(other.speeds) {
            *sum += part;
        }
    }
}

impl Spent {
    /// Figures summed elsewhere, with nothing said of what they are made of.
    pub fn known(cost: f64, tokens: f64, records: f64) -> Spent {
        Spent {
            cost,
            tokens,
            records,
            ..Spent::default()
        }
    }

    /// What one of the MC's buckets holds.
    pub fn of(bucket: &Json) -> Spent {
        let totals = bucket.get("totals").unwrap_or(&Json::Null);
        let mut spent = Spent {
            cost: number(bucket, "costUsd"),
            records: number(bucket, "records"),
            unpriced: number(bucket, "unpricedRecords"),
            savings: number(bucket, "cacheSavingsUsd"),
            uncached: number(totals, "uncachedInputTokens"),
            cached: number(totals, "cachedInputTokens"),
            creation: number(totals, "cacheCreationTokens"),
            output: number(totals, "outputTokens"),
            reasoning: number(totals, "reasoningTokens"),
            ..Spent::default()
        };
        spent.tokens = spent.input() + spent.output;
        // An older MC counts only the records without a price.
        spent.unpriced_tokens = match bucket.get("unpricedTokens").and_then(Json::as_f64) {
            Some(tokens) => tokens,
            None if spent.records > 0.0 => spent.tokens * spent.unpriced / spent.records,
            None => 0.0,
        };
        spent.split(bucket.get("costParts").unwrap_or(&Json::Null));
        spent
    }

    /// Takes the cost apart as `parts` says. What they leave of it is not
    /// split, and all of it is when they are more than it.
    fn split(&mut self, parts: &Json) {
        let (mut types, mut speeds) = ([0.0; 4], [0.0; 3]);
        for (speed, (name, _)) in SPEEDS.iter().enumerate() {
            let Some(costs) = parts.get(name) else {
                continue;
            };
            for (kind, (field, _)) in TOKEN_TYPES.iter().enumerate() {
                let usd = number(costs, field);
                types[kind] += usd;
                speeds[speed] += usd;
            }
        }
        let rest = self.cost - types.iter().sum::<f64>();
        // Sums of the same amounts in another order differ in their last digits.
        let same = self.cost.max(1.0) * 1e-6;
        if rest < -same {
            self.unsplit = self.cost;
            return;
        }
        (self.types, self.speeds) = (types, speeds);
        if rest > same {
            self.unsplit = rest;
        }
    }

    /// All input; output, which holds the reasoning, is beside it.
    pub fn input(&self) -> f64 {
        self.uncached + self.cached + self.creation
    }

    /// Whether none of it has a price.
    pub fn unpriced_whole(&self) -> bool {
        self.records > 0.0 && self.unpriced >= self.records
    }

    /// What a million of the tokens that have a price cost.
    pub fn per_million(&self) -> Option<f64> {
        let priced = self.tokens - self.unpriced_tokens;
        (!self.unpriced_whole() && priced > 0.0).then(|| self.cost / priced * 1e6)
    }

    /// What the cost is made of: {total (as written), byType, bySpeed}, each
    /// a list of {label, usd, text, share, unsplit}, `bySpeed` empty when
    /// nothing ran faster than standard; null when none of it is split.
    pub fn costs(&self) -> Json {
        if self.types.iter().all(|usd| *usd <= 0.0) {
            return Json::Null;
        }
        let by_speed = if self.speeds[1] + self.speeds[2] > 0.0 {
            self.listed(&SPEEDS, &self.speeds)
        } else {
            Vec::new()
        };
        json!({
            "total": usd_text(self.cost),
            "byType": self.listed(&TOKEN_TYPES, &self.types),
            "bySpeed": by_speed,
        })
    }

    fn listed(&self, names: &[(&str, &str)], amounts: &[f64]) -> Vec<Json> {
        let parts: Vec<(&str, f64)> = names
            .iter()
            .map(|(_, label)| *label)
            .zip(amounts.iter().copied())
            .chain([(NOT_SPLIT, self.unsplit)])
            .filter(|(_, usd)| *usd > 0.0)
            .collect();
        let amounts: Vec<f64> = parts.iter().map(|(_, usd)| *usd).collect();
        let texts = part_texts(self.cost, &amounts);
        parts
            .iter()
            .zip(texts)
            .map(|((label, usd), text)| {
                json!({
                    "label": label,
                    "usd": usd,
                    "text": text,
                    "share": usd / self.cost,
                    "unsplit": *label == NOT_SPLIT,
                })
            })
            .collect()
    }

    /// The tokens by type, those there are: [{label, tokens, share}].
    pub fn token_types(&self) -> Vec<Json> {
        [self.uncached, self.cached, self.creation, self.output]
            .iter()
            .zip(TOKEN_TYPES)
            .filter(|(tokens, _)| **tokens > 0.0)
            .map(|(tokens, (_, label))| {
                json!({"label": label, "tokens": tokens, "share": tokens / self.tokens})
            })
            .collect()
    }
}

/// An amount rounded to whole cents as it is written.
fn cents(usd: f64) -> i64 {
    format!("{usd:.2}").replace('.', "").parse().unwrap_or(0)
}

/// `$1,234.50`, as UsagePage.qml writes an amount.
fn cents_text(cents: i64) -> String {
    let whole = (cents / 100).to_string();
    let mut dollars = String::new();
    for (at, digit) in whole.chars().enumerate() {
        if at > 0 && (whole.len() - at).is_multiple_of(3) {
            dollars.push(',');
        }
        dollars.push(digit);
    }
    format!("${dollars}.{:02}", cents % 100)
}

fn usd_text(usd: f64) -> String {
    cents_text(cents(usd))
}

/// Each part of `total` in dollars and cents, so that they add up to `total`
/// as it is written: the cents rounding leaves over go to the parts that lost
/// the most to it.
fn part_texts(total: f64, parts: &[f64]) -> Vec<String> {
    let mut whole: Vec<i64> = parts
        .iter()
        .map(|usd| (usd * 100.0).floor() as i64)
        .collect();
    let left = (cents(total) - whole.iter().sum::<i64>()).max(0) as usize;
    let lost = |at: usize| parts[at] * 100.0 - (parts[at] * 100.0).floor();
    let mut most: Vec<usize> = (0..parts.len()).collect();
    most.sort_by(|a, b| lost(*b).total_cmp(&lost(*a)));
    for at in most.into_iter().take(left) {
        whole[at] += 1;
    }
    whole
        .into_iter()
        .map(|cents| {
            if cents == 0 {
                "<$0.01".into()
            } else {
                cents_text(cents)
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use proptest::prelude::*;

    use super::*;

    fn bucket(cost: f64, parts: Json) -> Spent {
        Spent::of(&json!({"costUsd": cost, "costParts": parts}))
    }

    fn sum(buckets: &[Spent]) -> Spent {
        let mut all = Spent::default();
        for spent in buckets {
            all += spent;
        }
        all
    }

    fn amounts(parts: &Json) -> Vec<(&str, f64)> {
        parts
            .as_array()
            .into_iter()
            .flatten()
            .map(|part| {
                let usd = number(part, "usd");
                (
                    part["label"].as_str().unwrap_or_default(),
                    (usd * 1e6).round() / 1e6,
                )
            })
            .collect()
    }

    fn written(text: &str) -> i64 {
        if text == "<$0.01" {
            return 0;
        }
        text.replace(['$', ',', '.'], "").parse().unwrap()
    }

    #[test]
    fn parts_are_summed_over_buckets_and_what_is_only_a_total_is_named() {
        let costs = sum(&[
            bucket(
                3.0,
                json!({"standard": {"uncachedInputUsd": 1, "outputUsd": 1}, "unsplitUsd": 1}),
            ),
            bucket(
                2.0,
                json!({"ultrafast": {"outputUsd": 1.5, "cacheCreationUsd": 0.5}}),
            ),
            bucket(4.0, Json::Null),
        ])
        .costs();
        assert_eq!(
            amounts(&costs["byType"]),
            [
                ("Input", 1.0),
                ("Cache writes", 0.5),
                ("Output", 2.5),
                ("Not split", 5.0)
            ]
        );
        assert_eq!(
            amounts(&costs["bySpeed"]),
            [
                ("Standard speed", 2.0),
                ("Ultrafast", 2.0),
                ("Not split", 5.0)
            ]
        );
        assert_eq!(costs["total"], "$9.00");
    }

    #[test]
    fn no_speeds_while_nothing_ran_faster_than_standard() {
        let costs = bucket(1.0, json!({"standard": {"outputUsd": 1}})).costs();
        assert_eq!(amounts(&costs["byType"]), [("Output", 1.0)]);
        assert_eq!(costs["bySpeed"], json!([]));
    }

    #[test]
    fn nothing_is_split_when_no_environment_split_any_of_it() {
        let all = sum(&[
            bucket(4.0, Json::Null),
            bucket(1.0, json!({"unsplitUsd": 1})),
            bucket(0.0, Json::Null),
        ]);
        assert_eq!(all.costs(), Json::Null);
    }

    #[test]
    fn parts_that_are_not_the_cost_leave_the_rest_or_all_of_it_not_split() {
        let less = bucket(3.0, json!({"standard": {"outputUsd": 1}})).costs();
        assert_eq!(
            amounts(&less["byType"]),
            [("Output", 1.0), ("Not split", 2.0)]
        );
        let more = sum(&[
            bucket(1.0, json!({"fast": {"outputUsd": 5}})),
            bucket(1.0, json!({"fast": {"outputUsd": 1}})),
        ])
        .costs();
        assert_eq!(
            amounts(&more["byType"]),
            [("Output", 1.0), ("Not split", 1.0)]
        );
    }

    #[test]
    fn a_million_tokens_cost_what_the_priced_ones_do() {
        let turns = |extra: Json| {
            let mut bucket = json!({
                "costUsd": 0.0005, "records": 2, "unpricedRecords": 1,
                "totals": {"uncachedInputTokens": 960, "cachedInputTokens": 8000, "outputTokens": 1040},
            });
            if !extra.is_null() {
                bucket["unpricedTokens"] = extra;
            }
            Spent::of(&bucket)
        };
        let counted = turns(json!(9900));
        assert_eq!(counted.unpriced_tokens, 9900.0);
        assert!((counted.per_million().unwrap() - 5.0).abs() < 1e-9);
        // An older MC counts only the records: half of them, half the tokens.
        assert_eq!(turns(Json::Null).unpriced_tokens, 5000.0);
        // With no price at all there is no rate to give.
        let none = json!({"records": 1, "unpricedRecords": 1, "totals": {"outputTokens": 5}});
        assert_eq!(Spent::of(&none).per_million(), None);
    }

    #[test]
    fn amounts_are_written_as_the_page_writes_them() {
        assert_eq!(usd_text(1_234_567.891), "$1,234,567.89");
        assert_eq!(usd_text(999.999), "$1,000.00");
        assert_eq!(usd_text(0.0), "$0.00");
    }

    proptest! {
        #[test]
        fn parts_as_written_add_up_to_the_total_as_written(
            parts in proptest::collection::vec((1e-6f64..1.0, 0i32..5), 1..6),
        ) {
            let parts: Vec<f64> = parts.iter().map(|(usd, size)| usd * 10f64.powi(*size)).collect();
            let total: f64 = parts.iter().sum();
            let texts = part_texts(total, &parts);
            prop_assert_eq!(
                texts.iter().map(|text| written(text)).sum::<i64>(),
                written(&usd_text(total)).max(0)
            );
            for (text, usd) in texts.iter().zip(&parts) {
                prop_assert!((written(text) as f64 - usd * 100.0).abs() < 1.000_001);
            }
        }
    }
}
