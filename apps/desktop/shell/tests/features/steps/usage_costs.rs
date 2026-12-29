//! What the usage page makes of the MC's figures (features/settings/usage.feature
//! and features/providers/usage.feature): what a cost is made of, the order
//! the metric ranks by, the providers that count, and which figures are the
//! last ones while newer are read. Read from the page itself, which the
//! phone's runner shows in its own screen (`shown_by`).

use std::sync::OnceLock;

use chrono::Duration;
use ljos::prelude::{ObjectId, Value as Js};
use serde_json::{Value, json};

use super::usage::{
    codex, ensure_connected, environment_row, expect_shown, fake, join, limits_now, prices,
    release, set_providers, usage,
};
use crate::brick::{Brick, Shown};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

type Opener = fn(&mut World) -> Outcome<Brick>;

/// How the surface under test shows the page, when not as a brick.
static OPENER: OnceLock<Opener> = OnceLock::new();

pub fn shown_by(opener: Opener) {
    let _ = OPENER.set(opener);
}

/// The desktop's page, tall enough for all of it.
fn as_brick(world: &mut World) -> Outcome<Brick> {
    ensure_connected(world)?;
    world.dispatch("usage.open", Value::Null)?;
    Brick::new(
        world,
        "import QtQuick\nimport HalC2.Bricks\nUsagePage { width: 900; height: 4000 }\n",
        900.0,
        4000.0,
    )
}

/// The page on screen, opened unless it is.
fn page(world: &mut World) -> Outcome<Brick> {
    if let Some(brick) = world.part::<Shown>().0 {
        return Ok(brick);
    }
    let brick = OPENER.get().unwrap_or(&(as_brick as Opener))(world)?;
    world.part::<Shown>().0 = Some(brick);
    Ok(brick)
}

fn on_page(world: &World) -> Option<Brick> {
    world.peek_part::<Shown>().and_then(|shown| shown.0)
}

/// What shows at or under `item`, depth first.
fn visible(world: &World, item: ObjectId, found: &mut Vec<ObjectId>) {
    if world.engine().read_by_name(item, "visible") == Js::Bool(false) {
        return;
    }
    found.push(item);
    for child in world.engine().children(item) {
        visible(world, child, found);
    }
}

fn string(world: &World, item: ObjectId, name: &str) -> String {
    match world.engine().read_by_name(item, name) {
        Js::String(s) => s.as_str().to_owned(),
        _ => String::new(),
    }
}

/// The items on screen under `from` whose name starts with `name`.
fn named(world: &World, from: ObjectId, name: &str) -> Vec<ObjectId> {
    let mut found = Vec::new();
    visible(world, from, &mut found);
    found.retain(|item| string(world, *item, "objectName").starts_with(name));
    found
}

fn lines(world: &World, from: ObjectId) -> Vec<String> {
    let mut found = Vec::new();
    visible(world, from, &mut found);
    found
        .into_iter()
        .map(|item| string(world, item, "text"))
        .filter(|line| !line.is_empty())
        .collect()
}

fn root(world: &World) -> Option<ObjectId> {
    on_page(world)?.root(world)
}

/// Everything the page says.
fn said(world: &World) -> Vec<String> {
    root(world).map_or_else(Vec::new, |page| lines(world, page))
}

fn says(world: &World, line: &str) -> bool {
    said(world).iter().any(|each| each == line)
}

fn await_line(world: &mut World, line: &str) -> Outcome {
    page(world)?;
    world.wait_for_with(
        |w| says(w, line),
        |w| {
            format!(
                "the page to say \"{line}\"; it says: {}",
                said(w).join(" | ")
            )
        },
    )
}

/// The user presses the control named `name`.
fn press(world: &mut World, name: &str) -> Outcome {
    page(world)?.click(world, name)?;
    world.sync()
}

fn choose_metric(world: &mut World, metric: &str) -> Outcome {
    press(world, &format!("usageMetric_{metric}"))?;
    world.wait_for_with(
        |w| usage(w)["metric"] == json!(metric),
        |w| format!("usage by {metric}; it is {}", show(&usage(w))),
    )
}

/// The page by `metric`, once every environment has answered.
fn view(world: &mut World, metric: &str) -> Outcome {
    page(world)?;
    choose_metric(world, metric)?;
    settled(world)
}

fn settled(world: &mut World) -> Outcome {
    world.wait_for_with(
        |w| {
            let page = usage(w);
            page["scanning"] == json!(false) && !page["summary"].is_null()
        },
        |w| format!("every answer; the page is {}", show(&usage(w))),
    )
}

/// Each model's row as it reads: its name, its share when it has one, its
/// amount and its note.
fn models(world: &World) -> Vec<Vec<String>> {
    let rows = root(world).map_or_else(Vec::new, |page| named(world, page, "usageModelRow"));
    rows.into_iter().map(|row| lines(world, row)).collect()
}

/// Opens the figures of the model whose row says `line`, or closes them.
fn press_model(world: &mut World, line: &str) -> Outcome<ObjectId> {
    let brick = page(world)?;
    let Some(row) = brick.find_holding(world, "usageModelRow", line)? else {
        fail!("no model says \"{line}\"; they are {:?}", models(world));
    };
    let Some(button) = brick.find_in(world, row, "usageModelButton")? else {
        fail!("the model of \"{line}\" cannot be pressed");
    };
    let (x, y) = brick.at(world, button, 0.5, 0.5)?;
    world.click_at(x, y)?;
    world.sync()?;
    Ok(row)
}

/// The figures opened under `row`, one line each.
fn figures(world: &World, row: ObjectId) -> Vec<String> {
    named(world, row, "usageModelFigures")
        .into_iter()
        .flat_map(|figures| lines(world, figures))
        .collect()
}

fn cents(amount: &str) -> i64 {
    if amount == "<$0.01" {
        return 0;
    }
    amount.replace(['$', ',', '.'], "").parse().unwrap_or(-1)
}

/// A cost taken apart, as it reads under `from`: the total its heading
/// names, and each part's label and cents.
fn cost_by(world: &World, from: ObjectId, by: &str) -> Option<(i64, Vec<(String, i64)>)> {
    let block = *named(world, from, by).first()?;
    let heading = lines(world, block).first()?.clone();
    let total = cents(heading.rsplit(" · ").next()?);
    let parts = named(world, block, "usageCostPart")
        .into_iter()
        .map(|part| {
            (
                string(world, part, "label"),
                cents(&string(world, part, "value")),
            )
        })
        .collect();
    Some((total, parts))
}

const BY_TYPE: &str = "usageCostByType";
const BY_SPEED: &str = "usageCostBySpeed";
const NOT_SPLIT: &str = "Not split · known only as a total";

/// One model's use on a day, `ago` days before the window's last, as
/// {uncached, cached, output} tokens.
fn turn(provider: &str, model: &str, ago: i64, tokens: [u64; 3], cost: f64) -> Value {
    json!({
        "daysAgo": ago,
        "provider": provider,
        "model": model,
        "totals": {
            "uncachedInputTokens": tokens[0],
            "cachedInputTokens": tokens[1],
            "cacheCreationTokens": 0,
            "outputTokens": tokens[2],
            "reasoningTokens": 0,
        },
        "costUsd": cost,
        "cacheSavingsUsd": 0,
        "costSource": "modelPriced",
        "records": 10,
        "unpricedRecords": 0,
        "sessions": 1,
    })
}

fn unpriced(mut turn: Value, records: u64, tokens: u64) -> Value {
    turn["unpricedRecords"] = json!(records);
    turn["unpricedTokens"] = json!(tokens);
    turn
}

/// This environment's history holds `turns` alone.
fn holds(world: &mut World, turns: Vec<Value>) {
    let own = world.mc.environment_id.clone();
    fake(world).history.insert(own, turns);
}

/// What is drawn in the muted ink, and what is not.
fn expect_ink(world: &World, name: &str, muted: bool) -> Outcome {
    let Some(page) = root(world) else {
        fail!("the page is not shown");
    };
    let inks = (
        world.engine().read_by_name(page, "muted"),
        world.engine().read_by_name(page, "foreground"),
    );
    expect!(inks.0 != inks.1, "the theme to have two inks");
    let items = named(world, page, name);
    expect!(!items.is_empty(), "the page to show {name}");
    for item in items {
        for each in named(world, item, "") {
            // Texts that are always muted say nothing of it.
            if string(world, each, "text").contains('$') && muted {
                let ink = world.engine().read_by_name(each, "color");
                expect!(
                    ink == inks.0,
                    "\"{}\" of {name} to be dimmed",
                    string(world, each, "text")
                );
            }
        }
        if !muted {
            let bright = named(world, item, "").into_iter().any(|each| {
                string(world, each, "text").contains('$')
                    && world.engine().read_by_name(each, "color") == inks.1
            });
            expect!(bright, "{name} not to be dimmed");
        }
    }
    Ok(())
}

/// The names of the provider rows, in the order shown.
fn ranked(world: &World) -> Vec<String> {
    root(world)
        .map_or_else(Vec::new, |page| named(world, page, "usageProviderRow_"))
        .into_iter()
        .map(|row| string(world, row, "objectName").replace("usageProviderRow_", ""))
        .collect()
}

/// The names the chart draws its lines by, in their places.
fn charted(world: &World) -> Vec<String> {
    let series = &usage(world)["summary"]["series"];
    series
        .as_array()
        .into_iter()
        .flatten()
        .map(|line| text(&line["label"]))
        .collect()
}

/// Usage of Claude's $3.33 alone: nothing of Codex but what shows it again.
fn expect_claude_alone(world: &mut World) -> Outcome {
    settled(world)?;
    await_line(world, "$3.33")?;
    let all = said(world);
    expect!(
        all.contains(&"1 session · API estimate".to_owned()),
        "Claude's one session; the page says: {}",
        all.join(" | ")
    );
    expect!(
        ranked(world) == ["claude"] && charted(world) == ["Claude Code"],
        "Claude alone; the page is {}",
        show(&usage(world))
    );
    let listed = models(world);
    expect!(
        listed.len() == 1 && listed[0][0] == "opus",
        "Claude's model alone; they are {listed:?}"
    );
    expect!(
        !all.iter()
            .any(|line| line.contains("$1.11") || line.contains("$4.44")),
        "nothing of Codex's cost; the page says: {}",
        all.join(" | ")
    );
    Ok(())
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "(?:the user opens the Usage tab|the user views usage|the user opens Usage during a history scan)",
        |world, _, _| {
            page(world)?;
            choose_metric(world, "cost")?;
            world.wait_for_with(
                |w| !usage(w)["summary"].is_null(),
                |w| format!("usage; the page is {}", show(&usage(w))),
            )
        },
    );

    // What a cost is made of.
    steps.step(
        &format!("Claude ran at standard and Fast speed, Codex at standard, and {Q} does not split its costs"),
        |world, c, _| {
            let mut opus = turn("claude", "opus", 0, [1000, 500, 200], 4.44);
            // Thirds of a cent: each amount rounded alone would not add up.
            opus["costParts"] = json!({
                "standard": {"uncachedInputUsd": 1.114, "cachedInputUsd": 0.114, "outputUsd": 1.112},
                "fast": {"uncachedInputUsd": 0.8, "outputUsd": 1},
                "unsplitUsd": 0.3,
            });
            let mut gpt = turn("codex", "gpt-5", 0, [1000, 500, 200], 1.01);
            gpt["costParts"] = json!({"standard": {"cacheCreationUsd": 0.004, "outputUsd": 1.006}});
            holds(world, vec![opus, gpt]);
            join(world, &c[0], "grok");
            let older = turn("grok", "grok-code", 0, [1000, 500, 200], 2.225);
            fake(world).history.insert(c[0].clone(), vec![older]);
            Ok(())
        },
    );
    steps.step(
        "cost is split by token type, and by speed when Fast or Ultrafast was used",
        |world, _, _| {
            settled(world)?;
            let Some(page) = root(world) else {
                fail!("the page is not shown");
            };
            let labels = |w: &World, by| -> Vec<String> {
                let parts = cost_by(w, page, by).map(|(_, parts)| parts);
                parts
                    .into_iter()
                    .flatten()
                    .map(|(label, _)| label)
                    .collect()
            };
            world.wait_for_with(
                |w| {
                    labels(w, BY_TYPE)
                        == ["Input", "Cached input", "Cache writes", "Output", NOT_SPLIT]
                },
                |w| format!("every token type; the page says: {}", said(w).join(" | ")),
            )?;
            let speeds = labels(world, BY_SPEED);
            expect!(
                speeds == ["Standard speed", "Fast", NOT_SPLIT],
                "the speeds used; they are {speeds:?}"
            );
            let fast = cost_by(world, page, BY_SPEED).map(|(_, parts)| parts[1].1);
            expect!(fast == Some(180), "$1.80 at Fast, not {fast:?}");
            // A model's own cost comes apart too.
            let row = press_model(world, "opus")?;
            let own = cost_by(world, row, BY_TYPE);
            expect!(
                own.as_ref().is_some_and(
                    |(total, parts)| *total == 444 && parts.contains(&(NOT_SPLIT.into(), 30))
                ),
                "opus's $4.44 taken apart; it says {own:?}"
            );
            press_model(world, "opus")?;
            // Without Claude nothing ran faster than standard.
            press(world, "usageProvider_claude")?;
            world.wait_for_with(
                |w| cost_by(w, page, BY_SPEED).is_none() && cost_by(w, page, BY_TYPE).is_some(),
                |w| format!("no speeds; the page says: {}", said(w).join(" | ")),
            )?;
            press(world, "usageProvider_claude")
        },
    );
    steps.step(
        "what is only known as a total is named as not split, and the parts add up to the total",
        |world, _, _| {
            let brick = page(world)?;
            let Some(page) = brick.root(world) else {
                fail!("the page is not shown");
            };
            world.wait_for_with(
                |w| cost_by(w, page, BY_SPEED).is_some(),
                |w| {
                    format!(
                        "Claude's speeds again; the page says: {}",
                        said(w).join(" | ")
                    )
                },
            )?;
            let total = brick.item(world, "usageTotal")?;
            let whole = cents(&brick.text_of(world, total, "text"));
            for by in [BY_TYPE, BY_SPEED] {
                let Some((total, parts)) = cost_by(world, page, by) else {
                    fail!("the page has no {by}");
                };
                let sum: i64 = parts.iter().map(|(_, cents)| cents).sum();
                expect!(
                    total == whole && sum == whole,
                    "{by}'s parts to add up to {whole}; it says {total}: {parts:?}"
                );
                // Claude's own $0.30 and the older MC's whole $2.225.
                let rest = parts.last().map(|(_, cents)| *cents);
                expect!(
                    matches!(rest, Some(252 | 253)),
                    "$2.525 not split, not {rest:?}"
                );
            }
            // Where no environment splits anything, nothing is said of parts.
            press(world, "usageProvider_claude")?;
            press(world, "usageProvider_codex")?;
            world.wait_for_with(
                |w| cost_by(w, page, BY_TYPE).is_none() && ranked(w) == ["grok"],
                |w| format!("Grok's cost alone; the page says: {}", said(w).join(" | ")),
            )?;
            press_model(world, "grok-code")?;
            await_line(
                world,
                "The cost of each token type and speed is not counted.",
            )
        },
    );
    steps.step(
        "a model with priced usage on two days, and one without a known price",
        |world, _, _| {
            let used = |ago, times: u64| {
                let mut each = turn(
                    "claude",
                    "orbit-1",
                    ago,
                    [1000 * times, 3000 * times, 500 * times],
                    0.55 * times as f64,
                );
                each["totals"]["cacheCreationTokens"] = json!(1000 * times);
                each["totals"]["reasoningTokens"] = json!(200 * times);
                each
            };
            holds(
                world,
                vec![
                    used(1, 1),
                    used(0, 2),
                    // Another agent's use of the same model is not this one's.
                    turn("codex", "orbit-1", 0, [7000, 0, 0], 7.0),
                    unpriced(turn("claude", "drift-9", 0, [400, 0, 100], 0.0), 10, 500),
                ],
            );
            Ok(())
        },
    );
    steps.step(
        "opening a model shows its cost, tokens, cost per million tokens, cache hit rate and trend",
        |world, _, _| {
            settled(world)?;
            let row = press_model(world, "Claude Code · 16.5K tokens")?;
            let shown = figures(world, row);
            for line in [
                "$1.65",
                "Cost per million tokens",
                "$100.00",
                "16.5K",
                "Output · 600 reasoning",
                "Cache hit rate, of input tokens",
                "60.0%",
            ] {
                expect!(
                    shown.contains(&line.to_owned()),
                    "\"{line}\" among {shown:?}"
                );
            }
            expect!(
                !named(world, row, "usageModelTrend").is_empty(),
                "the model's trend to be drawn"
            );
            let chart = world.state("usageModel")["chart"].clone();
            let days: Vec<f64> = chart
                .as_array()
                .into_iter()
                .flatten()
                .rev()
                .map(|day| day["costUsd"][0].as_f64().unwrap_or(-1.0))
                .collect();
            expect!(
                days.len() > 2
                    && (days[0] - 1.1).abs() < 1e-9
                    && (days[1] - 0.55).abs() < 1e-9
                    && days[2] == 0.0,
                "two days of use; the trend is {}",
                show(&chart)
            );
            // A priced model has nothing to set.
            expect!(
                named(world, row, "usageSetPrice").is_empty(),
                "no price to set for a priced model"
            );
            Ok(())
        },
    );
    steps.step(
        "what is not counted by token type or speed is named, not estimated",
        |world, _, _| {
            await_line(
                world,
                "The cost of each token type and speed is not counted.",
            )?;
            let Some(page) = root(world) else {
                fail!("the page is not shown");
            };
            expect!(
                cost_by(world, page, BY_TYPE).is_none() && cost_by(world, page, BY_SPEED).is_none(),
                "no part to be given; the page says: {}",
                said(world).join(" | ")
            );
            Ok(())
        },
    );
    steps.step("an unpriced model offers Set price", |world, _, _| {
        let row = press_model(world, "drift-9")?;
        let shown = figures(world, row);
        expect!(
            shown.contains(&"No known price".to_owned()),
            "drift-9 to have no price; it says {shown:?}"
        );
        press(world, "usageSetPrice")?;
        // The rates of that very model, in the price editor.
        world.wait_for_with(
            |w| {
                let dialog = prices(w);
                dialog["open"] == json!(true)
                    && dialog["error"] == json!("")
                    && dialog["rows"]
                        .as_array()
                        .is_some_and(|rows| rows.iter().any(|row| row["model"] == json!("drift-9")))
            },
            |w| format!("drift-9's prices; the dialog is {}", show(&prices(w))),
        )
    });
    steps.step(
        "the user breaks usage down by (model|day)",
        |world, c, _| {
            if c[0] == "model" {
                holds(
                    world,
                    vec![
                        turn("codex", "gpt-5-mini", 1, [100, 0, 0], 0.25),
                        turn("codex", "gpt-5", 0, [1000, 500, 200], 1.5),
                        turn("codex", "gpt-5", 1, [300, 0, 0], 0.5),
                    ],
                );
                press(world, "usageRefresh")?;
                world.wait_for_with(
                    |w| usage(w)["summary"]["models"].as_array().map(Vec::len) == Some(2),
                    |w| format!("both models; the page is {}", show(&usage(w))),
                )?;
                return press(world, "usageBreakdown_model");
            }
            press(world, "usageBreakdown_period")
        },
    );
    steps.step(
        "each model lists its tokens and estimated cost, largest first",
        |world, _, _| {
            let listed = models(world);
            expect!(
                listed
                    == [
                        vec!["gpt-5", "88.9%", "$2.00", "2K tokens"],
                        vec!["gpt-5-mini", "11.1%", "$0.25", "100 tokens"],
                    ],
                "both models with tokens and cost; they are {listed:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "each day lists its tokens and estimated cost",
        |world, _, _| {
            let Some(page) = root(world) else {
                fail!("the page is not shown");
            };
            let days: Vec<Vec<String>> = named(world, page, "usagePeriodRow")
                .into_iter()
                .map(|row| lines(world, row).split_off(1))
                .collect();
            expect!(
                days == [vec!["$1.50", "1.7K tokens"], vec!["$0.75", "400 tokens"]],
                "today, then yesterday; they are {days:?}"
            );
            Ok(())
        },
    );

    // Ranked by the metric.
    steps.step("the Usage page shows model shares", |world, _, _| {
        holds(
            world,
            vec![
                turn("claude", "orbit-1", 0, [90_000, 0, 10_000], 9.0),
                turn("claude", "drift-9", 0, [290_000, 0, 10_000], 1.0),
                unpriced(
                    turn("claude", "mystery-3", 0, [590_000, 0, 10_000], 0.0),
                    10,
                    600_000,
                ),
            ],
        );
        view(world, "cost")?;
        let listed = models(world);
        expect!(
            listed
                == [
                    vec!["orbit-1", "90.0%", "$9.00", "100K tokens"],
                    vec!["drift-9", "10.0%", "$1.00", "300K tokens"],
                    vec!["mystery-3", "Unpriced", "600K tokens"],
                ],
            "shares of the cost; they are {listed:?}"
        );
        Ok(())
    });
    steps.step(
        "the user switches the metric from cost to tokens",
        |world, _, _| choose_metric(world, "tokens"),
    );
    steps.step(
        "each model's share and the order of the list are by tokens",
        |world, _, _| {
            let listed = models(world);
            expect!(
                listed.len() == 3
                    && listed[1..]
                        == [
                            vec!["drift-9", "30.0%", "300K", "$1.00"],
                            vec!["orbit-1", "10.0%", "100K", "$9.00"],
                        ],
                "shares of the tokens; they are {listed:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "a model with an unknown price shows its real token share",
        |world, _, _| {
            let listed = models(world);
            expect!(
                listed[0] == ["mystery-3", "60.0%", "600K", "no known price"],
                "mystery-3's 60% first; they are {listed:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the usage shows Claude at \\$15 and 1M tokens and Codex at \\$5 and 2M tokens",
        |world, _, _| {
            holds(
                world,
                vec![
                    turn("codex", "gpt-5", 1, [500_000, 0, 0], 4.0),
                    turn("codex", "gpt-5", 0, [1_400_000, 0, 100_000], 1.0),
                    turn("claude", "opus", 0, [900_000, 0, 100_000], 15.0),
                ],
            );
            Ok(())
        },
    );
    steps.step("the user views it by cost", |world, _, _| {
        view(world, "cost")
    });
    steps.step("Claude's summary comes before Codex's", |world, _, _| {
        let order = ranked(world);
        expect!(
            order == ["claude", "codex"],
            "Claude first; they are {order:?}"
        );
        Ok(())
    });
    steps.step(
        "by tokens Codex's summary comes before Claude's",
        |world, _, _| {
            choose_metric(world, "tokens")?;
            let order = ranked(world);
            expect!(
                order == ["codex", "claude"],
                "Codex first; they are {order:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "the chart and the per-day table keep each provider in the same place",
        |world, _, _| {
            press(world, "usageBreakdown_period")?;
            for (metric, today) in [
                ("tokens", "$16.00 · Codex 1.5M · Claude Code 1M"),
                ("cost", "2.5M tokens · Codex $1.00 · Claude Code $15.00"),
            ] {
                choose_metric(world, metric)?;
                await_line(world, today)?;
                let lines = charted(world);
                expect!(
                    lines == ["Codex", "Claude Code"],
                    "Codex's line first by {metric}; they are {lines:?}"
                );
                let chart = &usage(world)["summary"]["chart"];
                let last = chart.as_array().and_then(|days| days.last()).cloned();
                let last = last.unwrap_or(Value::Null);
                expect!(
                    last["costUsd"] == json!([1.0, 15.0])
                        && last["totalTokens"] == json!([1_500_000.0, 1_000_000.0]),
                    "each line its own provider's; today is {}",
                    show(&last)
                );
            }
            Ok(())
        },
    );

    // Usage without a price.
    steps.step(
        "some usage in the past 90 days has no price",
        |world, _, _| {
            holds(
                world,
                vec![
                    turn("codex", "gpt-5", 0, [1000, 300, 200], 1.11),
                    // Half of the responses, a quarter of the tokens.
                    unpriced(turn("codex", "mystery-3", 60, [500, 0, 0], 0.0), 10, 500),
                ],
            );
            Ok(())
        },
    );
    steps.step("the cost is labelled as an API estimate", |world, _, _| {
        page(world)?;
        settled(world)?;
        expect!(
            said(world)
                .iter()
                .any(|line| line.contains(" · API estimate")),
            "an API estimate; the page says: {}",
            said(world).join(" | ")
        );
        Ok(())
    });
    steps.step(
        "the estimate says what share of the usage it leaves out",
        |world, _, _| {
            await_line(
                world,
                "1 session · API estimate · leaves out 25.0% of the tokens, which have no known price",
            )
        },
    );
    steps.step(
        "a model has a small priced turn of 100 tokens and a large unpriced turn of 9,900 tokens",
        |world, _, _| {
            let mut both = turn("claude", "claude-mystery-9", 0, [960, 8000, 1040], 0.0005);
            both["records"] = json!(2);
            holds(world, vec![unpriced(both, 1, 9900)]);
            Ok(())
        },
    );
    steps.step(
        "the user opens Usage and inspects that model's details",
        |world, _, _| {
            view(world, "cost")?;
            press_model(world, "claude-mystery-9").map(|_| ())
        },
    );
    steps.step(
        "the unpriced token count is 9,900 rather than a record-share estimate",
        |world, _, _| {
            // Half of the two turns would be 5K.
            await_line(world, "Tokens without a known price")?;
            await_line(world, "9.9K")?;
            await_line(world, "10K tokens · 9.9K without a known price")
        },
    );
    steps.step(
        "the cost per million tokens reflects only the 100 priced tokens",
        // Over all 10,000 it would be five cents.
        |world, _, _| await_line(world, "$5.00"),
    );

    // The providers that count.
    steps.step("usage has Codex and Claude sessions", |world, _, _| {
        ensure_connected(world)?;
        holds(
            world,
            vec![
                turn("codex", "gpt-5", 0, [1000, 0, 500], 1.11),
                turn("claude", "opus", 0, [1000, 0, 500], 3.33),
            ],
        );
        let mut claude = codex(
            "claudeAgent",
            "Claude",
            "sam@example.com",
            limits_now(world, 40.0, Duration::hours(1)),
        );
        claude["driver"] = json!("claudeAgent");
        let limits = limits_now(world, 10.0, Duration::hours(1));
        set_providers(
            world,
            vec![codex("codex", "Codex", "sam@example.com", limits), claude],
        );
        Ok(())
    });
    steps.step("the user filters usage to Claude only", |world, _, _| {
        view(world, "cost")?;
        await_line(world, "$4.44")?;
        await_line(world, "75.0%")?;
        press(world, "usageProvider_codex")
    });
    steps.step(
        "the totals, sessions, shares, chart, tables and limits count Claude alone",
        |world, _, _| {
            expect_claude_alone(world)?;
            press(world, "usageBreakdown_period")?;
            await_line(world, "1.5K tokens")?;
            press(world, "usageBreakdown_model")?;
            choose_metric(world, "limits")?;
            await_line(world, "60% left")?;
            expect!(
                !says(world, "90% left"),
                "none of Codex's limits; the page says: {}",
                said(world).join(" | ")
            );
            choose_metric(world, "cost")
        },
    );
    steps.step(
        "the shares are worked out again among what is shown",
        |world, _, _| await_line(world, "100.0%"),
    );
    steps.step(
        "the choice is kept after usage is opened again",
        |world, _, _| {
            world.restart()?;
            world.connect()?;
            world.part::<Shown>().0 = None;
            page(world)?;
            expect_claude_alone(world)?;
            // Chosen again, it counts again.
            press(world, "usageProvider_codex")?;
            await_line(world, "$4.44")
        },
    );
    steps.step("the user hid Codex from usage", |world, _, _| {
        holds(
            world,
            vec![
                turn("codex", "gpt-5", 0, [1000, 0, 500], 1.11),
                turn("claude", "opus", 0, [1000, 0, 500], 3.33),
            ],
        );
        view(world, "cost")?;
        press(world, "usageProvider_codex")
    });
    steps.step(
        "OpenCode reports usage for the first time",
        |world, _, _| {
            let own = world.mc.environment_id.clone();
            let more = turn("opencode", "big-pickle", 0, [1000, 0, 500], 4.44);
            if let Some(turns) = fake(world).history.get_mut(&own) {
                turns.push(more);
            }
            press(world, "usageRefresh")
        },
    );
    steps.step(
        "OpenCode is shown alongside the other providers the user did not hide",
        |world, _, _| {
            await_line(world, "$7.77")?;
            let order = ranked(world);
            expect!(
                order == ["opencode", "claude"] && says(world, "OpenCode  1 session"),
                "OpenCode beside Claude; they are {order:?}"
            );
            expect!(
                !said(world).iter().any(|line| line.contains("$1.11")),
                "Codex still hidden; the page says: {}",
                said(world).join(" | ")
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} reports usage for a provider this app does not know, alongside Claude"),
        |world, c, _| {
            join(world, &c[0], "claude");
            let turns = vec![
                turn("claude", "opus", 0, [1000, 0, 500], 5.55),
                turn("futurebot", "future-1", 0, [1000, 0, 500], 9.99),
            ];
            fake(world).history.insert(c[0].clone(), turns);
            Ok(())
        },
    );
    steps.step(
        &format!("the Claude usage of {Q} is shown"),
        |world, c, _| {
            expect_shown(world, &c[0])?;
            await_line(world, "$5.55")
        },
    );
    steps.step("the unknown provider's usage is left out", |world, _, _| {
        await_line(
            world,
            "Usage of a provider this app does not know is left out. Update this app to show it.",
        )?;
        settled(world)?;
        // $1.50 of this machine's Codex and $5.55 of the server's Claude.
        await_line(world, "$7.05")?;
        expect!(
            !said(world)
                .iter()
                .any(|line| line.contains("future") || line.contains("$9.99")),
            "nothing of it; the page says: {}",
            said(world).join(" | ")
        );
        Ok(())
    });

    // Figures still being read.
    steps.step(
        "Cursor's usage is refreshing and the other providers have answered",
        |world, _, _| {
            holds(
                world,
                vec![
                    turn("codex", "gpt-5", 0, [1000, 0, 500], 1.11),
                    turn("cursor", "composer-2", 0, [1000, 0, 500], 3.33),
                ],
            );
            fake(world).refreshing = vec!["cursor".into()];
            Ok(())
        },
    );
    steps.step(
        "Cursor's row, its models and the totals are dimmed",
        |world, _, _| {
            // In words too.
            await_line(world, "Cursor  1 session · refreshing")?;
            await_line(world, "Cursor · 1.5K tokens · refreshing")?;
            await_line(world, "2 sessions · API estimate · refreshing")?;
            for name in ["usageProviderRow_cursor", "usageTotal"] {
                expect_ink(world, name, true)?;
            }
            let Some(row) = page(world)?.find_holding(world, "usageModelRow", "composer-2")? else {
                fail!("Cursor's model is not listed");
            };
            let amount = page(world)?.find_in(world, row, "modelAmount")?;
            let muted = root(world).map(|page| world.engine().read_by_name(page, "muted"));
            expect!(
                amount.map(|amount| world.engine().read_by_name(amount, "color")) == muted,
                "Cursor's model to be dimmed"
            );
            Ok(())
        },
    );
    steps.step("the other providers' rows are not", |world, _, _| {
        expect_ink(world, "usageProviderRow_codex", false)?;
        expect!(
            says(world, "Codex  1 session") && says(world, "Codex · 1.5K tokens"),
            "Codex not to be refreshing; the page says: {}",
            said(world).join(" | ")
        );
        Ok(())
    });
    steps.step(
        "a hidden provider that is refreshing dims nothing",
        |world, _, _| {
            press(world, "usageProvider_cursor")?;
            await_line(world, "1 session · API estimate")?;
            expect_ink(world, "usageTotal", false)?;
            expect_ink(world, "usageProviderRow_codex", false)?;
            expect!(
                !said(world).iter().any(|line| line.contains("refreshing")),
                "nothing refreshing; the page says: {}",
                said(world).join(" | ")
            );
            Ok(())
        },
    );
    steps.step("the user switches to the past 30 days", |world, _, _| {
        page(world)?;
        settled(world)?;
        let own = world.mc.environment_id.clone();
        fake(world).scanning.insert(own);
        holds(
            world,
            vec![turn("codex", "gpt-5", 20, [1000, 0, 500], 6.66)],
        );
        press(world, "usageWindow_30")
    });
    steps.step(
        "the past 7 days stay on screen, dimmed and labelled as the past 7 days",
        |world, _, _| {
            await_line(
                world,
                "Reading the past 30 days… The past 7 days stay until then.",
            )?;
            await_line(world, "$1.50")?;
            for name in ["usageTotal", "usageProviderRow_codex", "modelAmount"] {
                expect_ink(world, name, true)?;
            }
            let label = text(&usage(world)["windowLabel"]);
            let week = (world.now() - Duration::days(6)).with_timezone(&chrono::Local);
            expect!(
                label.starts_with(&week.format("%b %-d to ").to_string()) && says(world, &label),
                "the past 7 days' dates; the page is of {label}"
            );
            Ok(())
        },
    );
    steps.step(
        "the past 30 days replace them when they answer",
        |world, _, _| {
            {
                let own = world.mc.environment_id.clone();
                release(world, &own);
            }
            await_line(world, "$6.66")?;
            expect!(
                !said(world)
                    .iter()
                    .any(|line| line.contains("$1.50") || line.starts_with("Reading")),
                "nothing of the past 7 days; the page says: {}",
                said(world).join(" | ")
            );
            expect_ink(world, "usageTotal", false)
        },
    );
    steps.step(
        "the first scan of session history is still running",
        |world, _, _| {
            ensure_connected(world)?;
            let own = world.mc.environment_id.clone();
            fake(world).scanning.insert(own);
            Ok(())
        },
    );
    steps.step("the user views usage for the cost metric", |world, _, _| {
        page(world)?;
        choose_metric(world, "cost")
    });
    steps.step(
        &format!("{Q} is the only thing shown, with no empty breakdown headings"),
        |world, c, _| {
            await_line(world, &c[0])?;
            let all = said(world);
            for part in [
                "usageTotal",
                "usageChart",
                "usageCostBy",
                "usageBreakdown_",
                "usageModelRow",
                "usagePeriodRow",
            ] {
                let Some(page) = root(world) else {
                    fail!("the page is not shown");
                };
                expect!(
                    named(world, page, part).is_empty(),
                    "no {part}; the page says: {}",
                    all.join(" | ")
                );
            }
            expect!(
                !all.iter()
                    .any(|line| line == "Totals" || line == "Breakdown"),
                "no empty heading; the page says: {}",
                all.join(" | ")
            );
            Ok(())
        },
    );

    // What the MC last saved, while it reads the history again.
    steps.step(
        "the MC has (?:a completed usage scan saved from earlier|saved usage records and prices)",
        |world, _, _| {
            holds(world, vec![turn("codex", "gpt-5", 0, [1000, 0, 500], 0.88)]);
            fake(world).refreshing = vec!["codex".into()];
            Ok(())
        },
    );
    steps.step(
        "the user opens the Usage page or switches the time period",
        |world, _, _| {
            page(world)?;
            choose_metric(world, "cost")?;
            await_line(world, "$0.88")?;
            await_line(world, "Codex  1 session · refreshing")?;
            press(world, "usageWindow_7")
        },
    );
    steps.step(
        "the saved (?:cost and token totals appear immediately while sources are marked|totals appear marked as) refreshing",
        |world, _, _| {
            await_line(world, "$0.88")?;
            await_line(world, "Codex  1 session · refreshing")?;
            await_line(world, "1 session · API estimate · refreshing")?;
            expect!(
                says(world, "1.5K tokens · refreshing"),
                "the saved tokens too; the page says: {}",
                said(world).join(" | ")
            );
            Ok(())
        },
    );
    steps.step(
        "(?:the figures update to exact totals once the background scan finishes|current totals replace them when the scan finishes)",
        |world, _, _| {
            holds(world, vec![turn("codex", "gpt-5", 0, [2000, 0, 500], 1.99)]);
            {
                let own = world.mc.environment_id.clone();
                release(world, &own);
            }
            await_line(world, "$1.99")?;
            expect!(
                !said(world).iter().any(|line| line.contains("refreshing") || line.contains("$0.88")),
                "the exact totals alone; the page says: {}",
                said(world).join(" | ")
            );
            let own = world.mc.environment_id.clone();
            let status = environment_row(world, &own)["status"].clone();
            expect!(status == json!("ready"), "the scan to have ended, not {status}");
            Ok(())
        },
    );
}
