//! A Claude turn stopped by a proxy whose credentials are all cooling down
//! (providers/claude.feature, Upstream #36642). The MC reads only the
//! proxy's own cooldown, never the one nested in "(last error: …)", and
//! sends the reset it read, or none (HalC2.Claude.ThreadRuntime's
//! `gateway_cooldown`). The fake sends what the MC does, with Claude's
//! words as the failure's message, nested reset and all: the client shows
//! the reset the MC sent and nothing it could read from those words.

use chrono::{DateTime, Duration, Local, Utc};
use serde_json::{Value, json};

use super::stream::{
    THREAD, add_item, describe, iso, look_at_thread, now, role, settle_run, start_run,
};
use super::timeline::last_row_of;
use super::timeline_activity::{draws, timeline_brick};
use crate::harness::{Outcome, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

/// Claude's words for a pool whose credentials all cool down, then `outer`.
fn proxy_said(outer: &str) -> String {
    format!(
        "API Error: Request rejected (429) · All credentials for model claude-opus-5-5 \
         are cooling down{outer}"
    )
}

/// What the scenario's proxy said, until Claude reports it.
#[derive(Default)]
struct Proxy(String);

/// The turn ends on the proxy's 429 now; the MC read `reset` from it.
fn report(world: &mut World, said: &str, reset: Option<DateTime<Utc>>) -> Outcome {
    look_at_thread(world, "shop")?;
    let run = start_run(world, 30, "running")?;
    let mut failure = json!({"class": "usage_limit", "message": said, "code": "api_error_429",
                             "retryable": true});
    if let Some(reset) = reset {
        failure["resetAt"] = json!(iso(reset));
    }
    add_item(
        world,
        "error",
        json!({"status": "failed", "failure": failure}),
    )?;
    settle_run(world, "failed", 30)?;
    let stopped = iso(now());
    let mut row = world.mc.threads.get(THREAD).cloned().unwrap_or(json!({}));
    row["latestRunId"] = json!(run);
    row["status"] = json!("failed");
    row["lastErrorClass"] = json!("usage_limit");
    row["latestRunStartedAt"] = json!(iso(now() - Duration::seconds(30)));
    row["latestRunCompletedAt"] = json!(stopped);
    row["updatedAt"] = json!(stopped);
    if let Some(reset) = reset {
        row["usageLimitResetAt"] = json!(iso(reset));
    }
    world.mc.threads.insert(THREAD.into(), row.clone());
    world.mc.send_row(THREAD, &row);
    world.sync()
}

/// How a clock could read `at`: its time of day in UTC or here, in 24 or
/// 12 hours.
fn readings(at: DateTime<Utc>) -> Vec<String> {
    let local = at.with_timezone(&Local);
    vec![
        at.format("%H:%M").to_string(),
        at.format("%-I:%M").to_string(),
        local.format("%H:%M").to_string(),
        local.format("%-I:%M").to_string(),
    ]
}

/// The usage limit's line in the conversation, once it is drawn.
fn limit_line(world: &mut World) -> Outcome<String> {
    world.wait_for_with(
        |w| {
            last_row_of(w, "error")
                .is_ok_and(|row| text(&role(w, row, "title")).starts_with("Usage limit reached"))
        },
        |w| format!("the usage limit line; {}", describe(w)),
    )?;
    let row = last_row_of(world, "error")?;
    let title = text(&role(world, row, "title"));
    draws(world, &title)?;
    Ok(title)
}

/// The desktop's limit banner over the thread; the phone has none.
fn banner(world: &mut World) -> Outcome<Option<Value>> {
    if crate::surface::NAME != "desktop" {
        return Ok(None);
    }
    world.wait_for_with(
        |w| w.state("limitRecovery").is_object(),
        |w| {
            format!(
                "the usage limit banner; it is {}",
                show(&w.state("limitRecovery"))
            )
        },
    )?;
    Ok(Some(world.state("limitRecovery")))
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "a proxy reports that all credentials are cooling down with a reset only inside the last credential error",
        |world, _, _| {
            world.part::<Proxy>().0 =
                proxy_said(" (last error: rate_limit_error (reset after 1h))");
            Ok(())
        },
    );
    steps.step("Claude reports that limit", |world, _, _| {
        let said = world.part::<Proxy>().0.clone();
        if said.is_empty() {
            fail!("no proxy said anything");
        }
        // The MC reads no reset from a cooldown only the last error names.
        report(world, &said, None)
    });
    steps.step(
        "Claude reports that all credentials are cooling down for 5 minutes with a nested last error resetting in an hour",
        |world, _, _| {
            let said = proxy_said(
                " (reset after 5m) (last error: All credentials for model upstream are cooling \
                 down (reset after 1h))",
            );
            report(world, &said, Some(now() + Duration::seconds(300)))
        },
    );

    steps.step("the pool's reset time remains unknown", |world, _, _| {
        let title = limit_line(world)?;
        expect!(
            title == "Usage limit reached.",
            "the usage limit line reads \"{title}\""
        );
        // Nor does it pass on Claude's words, which name the last error's hour.
        let row = last_row_of(world, "error")?;
        let said = world.part::<Proxy>().0.clone();
        let brick = timeline_brick(world)?;
        expect!(
            text(&role(world, row, "text")).is_empty() && !brick.shows(world, &said)?,
            "the usage limit shows Claude's words; {}",
            describe(world)
        );
        if let Some(banner) = banner(world)? {
            expect!(
                text(&banner["description"]) == "Reset time unavailable; retry manually"
                    && banner["canSchedule"] == json!(false)
                    && banner["canSnooze"] == json!(false),
                "the banner is {}",
                show(&banner)
            );
        }
        Ok(())
    });
    steps.step("the pool's cooldown ends in 5 minutes", |world, _, _| {
        let title = limit_line(world)?;
        let Some(at) = title
            .strip_prefix("Usage limit reached. Retry after ")
            .and_then(|rest| rest.strip_suffix('.'))
        else {
            fail!("the usage limit line reads \"{title}\", naming no time to retry");
        };
        let at = at.to_owned();
        let names = |when: DateTime<Utc>, said: &str| {
            readings(when)
                .iter()
                .any(|time| said.split(' ').any(|word| word == time.as_str()))
        };
        expect!(
            names(now() + Duration::seconds(300), &at)
                && !names(now() + Duration::seconds(3600), &at),
            "the usage limit line retries at \"{at}\", not 5 minutes after the limit"
        );
        if let Some(banner) = banner(world)? {
            expect!(
                text(&banner["description"]) == format!("Resets {at}")
                    && banner["canSnooze"] == json!(true),
                "the banner is {}",
                show(&banner)
            );
        }
        Ok(())
    });
}
