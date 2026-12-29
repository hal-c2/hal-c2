//! The phone's Usage screen (features/settings/usage.feature): reached from
//! home's More, worked by touch, and read back from what it shows.

use ljos::prelude::{ObjectId, Value as Js};
use serde_json::json;

use crate::brick::Brick;
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::phone::home::home_more;
use crate::phone::{PhoneWorld, set_size};
use crate::steps::usage::{
    before_limits, before_refresh, covers_window, ensure_connected, environment_row, expect_shown,
    provider_of, recorded, release, usage,
};
use crate::steps::usage_costs;
use crate::world::World;
use crate::{expect, fail};

fn said(world: &World) -> String {
    world.texts().join(" | ")
}

/// Whether some text on screen is `wanted`.
fn says(world: &World, wanted: &str) -> bool {
    world.texts().iter().any(|line| line == wanted)
}

fn await_text(world: &mut World, wanted: &str) -> Outcome {
    let wanted = wanted.to_owned();
    world.wait_until(
        |w| says(w, &wanted),
        |w| {
            format!(
                "the screen to say \"{wanted}\"; it says: {}; the page is {}",
                said(w),
                show(&usage(w))
            )
        },
    )
}

fn ready(world: &World, name: &str) -> bool {
    world
        .find(name)
        .is_some_and(|item| world.flag(item, "visible") && world.flag(item, "enabled"))
}

/// A tap on the control named `name`, once the screen offers it.
fn tap(world: &mut World, name: &str) -> Outcome {
    world.wait_until(
        |w| ready(w, name),
        |w| format!("{name} to be offered; the screen says: {}", said(w)),
    )?;
    world.touch(name)?;
    world.sync()
}

/// The system's Back until home is on screen.
fn back_home(world: &mut World) -> Outcome {
    for _ in 0..4 {
        if world.find("homeScreen").is_some() {
            break;
        }
        world.back()?;
        world.sync()?;
    }
    world.wait_until(
        |w| w.find("homeScreen").is_some(),
        |w| format!("home; the screen says: {}", said(w)),
    )
}

/// Home's More, then Usage, unless the screen is already up.
fn open_usage(world: &mut World) -> Outcome {
    ensure_connected(world)?;
    world.open()?;
    if world.find("usageRefresh").is_none() {
        if ready(world, "footerUsageButton") {
            tap(world, "footerUsageButton")?;
        } else {
            back_home(world)?;
            home_more(world, "usage")?;
        }
    }
    world.wait_until(
        |w| w.find("usageRefresh").is_some() && usage(w)["open"] == json!(true),
        |w| format!("the Usage screen; the screen says: {}", said(w)),
    )?;
    world.let_popups_settle()
}

fn selected(world: &World, name: &str) -> bool {
    world
        .find(name)
        .is_some_and(|item| world.flag(item, "selected"))
}

fn pick_metric(world: &mut World, metric: &str) -> Outcome {
    let name = format!("usageMetric_{metric}");
    tap(world, &name)?;
    world.wait_until(
        |w| selected(w, &name) && usage(w)["metric"] == json!(metric),
        |w| format!("{metric} to be chosen; the screen says: {}", said(w)),
    )
}

/// The Usage screen showing `metric`, over `days` unless zero.
fn view(world: &mut World, metric: &str, days: i64) -> Outcome {
    open_usage(world)?;
    pick_metric(world, metric)?;
    if days > 0 {
        let name = format!("usageWindow_{days}");
        tap(world, &name)?;
        world.wait_until(
            |w| selected(w, &name) && usage(w)["windowDays"].as_i64() == Some(days),
            |w| format!("{days} days to be chosen; the screen says: {}", said(w)),
        )?;
    }
    Ok(())
}

/// Opens the environment choice and hands its row reading `label`, or
/// `label · a status`, to `act`.
fn with_environment_row(
    world: &mut World,
    label: &str,
    act: impl FnOnce(&mut World, ObjectId) -> Outcome,
) -> Outcome {
    tap(world, "usageEnvironment")?;
    let picker = world.item("usageEnvironment")?;
    let Js::Object(popup) = world.read(picker, "popup") else {
        fail!("the environment choice has no list");
    };
    let row = move |w: &World| match w.read(popup, "contentItem") {
        Js::Object(list) => w.find_under(list, |engine, item| {
            let text = engine
                .to_js_string(&engine.read_by_name(item, "text"))
                .to_string();
            text == label || text.starts_with(&format!("{label} · "))
        }),
        _ => None,
    };
    world.wait_until(
        |w| w.flag(popup, "opened") && row(w).is_some(),
        |w| {
            format!(
                "{label} to be offered; the page is {}; the screen says: {}",
                show(&usage(w)),
                said(w)
            )
        },
    )?;
    let Some(item) = row(world) else {
        fail!("{label} went away");
    };
    act(world, item)
}

/// The user chooses the environment the list calls `label`.
fn choose_environment(world: &mut World, label: &str, id: &str) -> Outcome {
    with_environment_row(world, label, |world, item| {
        world.touch_item(item)?;
        world.sync()
    })?;
    world.wait_until(
        |w| usage(w)["environmentId"] == json!(id),
        |w| format!("{label} to be chosen; the page is {}", show(&usage(w))),
    )
}

/// The row of `provider` in the totals, as the page words it.
fn provider_line(world: &World, provider: &str) -> Option<String> {
    let row = at(&usage(world), "summary.providers")
        .as_array()?
        .iter()
        .find(|row| row["id"] == json!(provider))?
        .clone();
    let sessions = row["sessions"].as_f64()? as i64;
    let count = if sessions == 1 {
        "1 session".into()
    } else {
        format!("{sessions} sessions")
    };
    Some(format!("{}  {count}", text(&row["label"])))
}

/// What `environment` spent is on screen.
fn screen_counts(world: &mut World, environment: &str) -> Outcome {
    expect_shown(world, environment)?;
    let provider = provider_of(&world.mc, environment);
    world.wait_until(
        |w| {
            provider_line(w, &provider).is_some_and(|line| says(w, &line))
                && w.find("usageTotal")
                    .is_some_and(|total| !w.text_of(total, "text").is_empty())
        },
        |w| {
            format!(
                "{provider}'s row and a total; the screen says: {}; the page is {}",
                said(w),
                show(&usage(w))
            )
        },
    )
}

/// The first line of the screen that starts with `start`.
fn line_at(world: &World, start: &str) -> Option<usize> {
    world
        .texts()
        .iter()
        .position(|line| line.starts_with(start))
}

fn open_limits(world: &mut World) -> Outcome {
    open_usage(world)?;
    pick_metric(world, "limits")
}

/// The phone's own Usage screen, on a window tall enough for all of it: what
/// is under the fold is there to be read and pressed.
fn whole_screen(world: &mut World) -> Outcome<Brick> {
    set_size(world, 390.0, 4000.0)?;
    open_usage(world)?;
    Ok(Brick::over(world.item("usagePage")?))
}

fn total(world: &World) -> String {
    world
        .find("usageTotal")
        .map(|total| world.text_of(total, "text"))
        .unwrap_or_default()
}

pub fn register(steps: &mut Steps) {
    usage_costs::shown_by(whole_screen);
    steps.surface_step(
        "the user selects only one environment in Usage",
        |world, _, _| {
            view(world, "cost", 0)?;
            choose_environment(world, "Studio", "Studio")
        },
    );
    steps.surface_step(
        "costs, tokens and limits are shown for that environment only",
        |world, _, _| {
            // Studio's history is Claude's alone: 1.5 dollars and 1700 tokens.
            for (metric, amount) in [("cost", "$1.50"), ("tokens", "1.7K")] {
                pick_metric(world, metric)?;
                screen_counts(world, "Studio")?;
                expect!(
                    total(world) == amount && !said(world).contains("Codex"),
                    "only Studio's {amount}; the screen says: {}",
                    said(world)
                );
            }
            pick_metric(world, "limits")?;
            await_text(world, "60% left")?;
            let numbers = said(world).matches("% left").count();
            expect!(
                numbers == 1 && says(world, "Claude Code") && !said(world).contains("Codex"),
                "only Studio's limits; the screen says: {}",
                said(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the fast environment's results appear first",
        |world, _, _| {
            let own = world.mc.environment_id.clone();
            screen_counts(world, &own)?;
            expect!(
                total(world) == "$1.50" && !said(world).contains("Claude"),
                "Studio's usage not to be counted yet; the screen says: {}",
                said(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the slow environment is shown as still scanning until it responds",
        |world, _, _| {
            with_environment_row(world, "Studio", |world, item| {
                let offered = world.text_of(item, "text");
                expect!(
                    offered == "Studio · Scanning…",
                    "the list calls it \"{offered}\""
                );
                world.touch_item(item)?;
                world.sync()
            })?;
            release(world, "Studio");
            choose_environment(world, "All environments", "")?;
            screen_counts(world, "Studio")?;
            world.wait_until(
                |w| total(w) == "$3.00" && environment_row(w, "Studio")["status"] == json!("ready"),
                |w| format!("both environments' cost; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        "the proxy's (\\d+) requests show beside the totals, not in them",
        |world, c, _| {
            let beside = format!("CLIProxyAPI  {} requests · not in the total", c[0]);
            await_text(world, &beside)?;
            // This environment's own Codex history alone.
            expect!(
                total(world) == "$1.50",
                "the proxy out of the total; the screen says: {}",
                said(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the proxy's accounts show under it, the most used first:",
        |world, _, table| {
            let mut after = "CLIProxyAPI  ".to_owned();
            for row in table.iter().skip(1) {
                let unit = if row[1] == "1" { "request" } else { "requests" };
                let line = format!("{}  {} {unit}", row[0], row[1]);
                await_text(world, &line)?;
                expect!(
                    line_at(world, &after) < line_at(world, &line),
                    "{line} under {after}; the screen says: {}",
                    said(world)
                );
                after = line;
            }
            Ok(())
        },
    );
    steps.surface_step("the user opens Usage", |world, _, _| view(world, "cost", 0));
    steps.surface_step(
        "the user views (cost|tokens) for the past (24 hours|7 days|30 days|90 days)",
        |world, c, _| {
            let days = match c[1].as_str() {
                "24 hours" => 1,
                "7 days" => 7,
                "30 days" => 30,
                _ => 90,
            };
            view(world, &c[0], days)
        },
    );
    steps.surface_step("the numbers cover that window", |world, _, _| {
        covers_window(world)?;
        let days = usage(world)["windowDays"].as_i64().unwrap_or(0);
        expect!(
            selected(world, &format!("usageWindow_{days}")) && ready(world, "usageChart"),
            "the past {days} days chosen over their chart; the screen says: {}",
            said(world)
        );
        let own = world.mc.environment_id.clone();
        screen_counts(world, &own)
    });
    steps.surface_step(
        "the user views usage for all environments",
        |world, _, _| {
            view(world, "cost", 0)?;
            world.wait_until(
                |w| ready(w, "usageEnvironment"),
                |w| format!("a choice of environments; the screen says: {}", said(w)),
            )?;
            choose_environment(world, "All environments", "")
        },
    );
    steps.surface_step(&format!("the user views usage for {Q}"), |world, c, _| {
        view(world, "cost", 0)?;
        world.wait_until(
            |w| !environment_row(w, &c[0]).is_null(),
            |w| format!("{} to be offered; the page is {}", c[0], show(&usage(w))),
        )?;
        choose_environment(world, &c[0], &c[0])
    });
    steps.surface_step(
        &format!("(?:the usage of {Q}|{Q} usage) is shown"),
        |world, c, _| {
            let environment = if c[0].is_empty() { &c[1] } else { &c[0] };
            screen_counts(world, environment)
        },
    );
    steps.surface_step("the usage of this environment is shown", |world, _, _| {
        let own = world.mc.environment_id.clone();
        screen_counts(world, &own)
    });
    steps.surface_step(&format!("{Q} is shown as still scanning"), |world, c, _| {
        world.wait_until(
            |w| environment_row(w, &c[0])["status"] == json!("scanning"),
            |w| format!("{} to be scanning; the page is {}", c[0], show(&usage(w))),
        )?;
        let wanted = format!("{} · Scanning…", c[0]);
        with_environment_row(world, &c[0], |world, item| {
            let offered = world.text_of(item, "text");
            expect!(offered == wanted, "the list calls it \"{offered}\"");
            world.touch_item(item)?;
            world.sync()
        })
    });
    steps.surface_step(
        &format!("the usage of (this environment|{Q}) is not counted"),
        |world, c, _| {
            let environment = if c.len() < 2 || c[1].is_empty() {
                world.mc.environment_id.clone()
            } else {
                c[1].clone()
            };
            let provider = provider_of(&world.mc, &environment);
            world.sync()?;
            // What is counted has landed on screen, without this one's row.
            world.wait_until(
                |w| {
                    w.find("usageTotal")
                        .is_some_and(|total| !w.text_of(total, "text").is_empty())
                        && provider_line(w, &provider).is_none()
                },
                |w| {
                    format!(
                        "{environment}'s usage left out of a total; the screen says: {}",
                        said(w)
                    )
                },
            )
        },
    );
    steps.surface_step(
        "the user is told some environments could not report usage",
        |world, _, _| {
            world.wait_until(
                |w| {
                    w.texts()
                        .iter()
                        .any(|line| line.ends_with("could not report usage."))
                },
                |w| format!("usage to say so; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(&format!("usage says {Q}"), |world, c, _| {
        await_text(world, &c[0])
    });
    steps.surface_step("the user refreshes usage", |world, _, _| {
        open_usage(world)?;
        before_refresh(world)?;
        tap(world, "usageRefresh")
    });
    steps.surface_step("the user switched usage to tokens", |world, _, _| {
        view(world, "tokens", 0)
    });
    steps.surface_step("the user opens usage again", |world, _, _| {
        world.restart()?;
        world.connect()?;
        open_usage(world)
    });
    steps.surface_step("it shows tokens", |world, _, _| {
        world.wait_until(
            |w| {
                selected(w, "usageMetric_tokens")
                    && w.find("usageTotal").is_some_and(|total| {
                        let total = w.text_of(total, "text");
                        !total.is_empty() && !total.contains('$')
                    })
            },
            |w| format!("usage in tokens; the screen says: {}", said(w)),
        )
    });

    // Limits.
    steps.surface_step("the user views limits", |world, _, _| {
        ensure_connected(world)?;
        let followed = before_limits(world);
        open_limits(world)?;
        world.wait_for("limits to be followed", |w| {
            w.mc.subscribers("config").len() > followed
        })
    });
    steps.surface_step(
        "Codex shows one 5-hour number made up of both accounts",
        |world, _, _| {
            for line in [
                "Codex",
                "5-hour",
                "70% left",
                "Codex · 60%",
                "Codex Work · 80%",
            ] {
                await_text(world, line)?;
            }
            let numbers = world
                .texts()
                .iter()
                .filter(|line| line.ends_with("% left"))
                .count();
            expect!(numbers == 1, "one number; the screen says: {}", said(world));
            Ok(())
        },
    );
    steps.surface_step(
        "the account that resets soonest comes first",
        |world, _, _| {
            let (first, second) = (line_at(world, "Codex Work · "), line_at(world, "Codex · "));
            expect!(
                first.is_some() && first < second,
                "Codex Work first; the screen says: {}",
                said(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "(?:limits were checked|the user opened Limits) two minutes ago",
        |world, _, _| {
            open_limits(world)?;
            world.wait_for("limits to be checked", |w| recorded(w).limit_checks() == 1)?;
            back_home(world)?;
            world.set_time(world.now() + chrono::Duration::minutes(2));
            Ok(())
        },
    );
    steps.surface_step("the user opens limits", |world, _, _| open_limits(world));
    steps.surface_step("the user leaves usage", |world, _, _| back_home(world));
    steps.surface_step(
        "limits show (\\d+) reset credits? banked for Codex",
        |world, c, _| {
            let wanted = match c[0].as_str() {
                "0" => "No reset credits banked".to_owned(),
                "1" => "1 reset credit banked".to_owned(),
                n => format!("{n} reset credits banked"),
            };
            world.wait_until(
                // With the time the next one expires after it.
                |w| w.texts().iter().any(|line| line.starts_with(&wanted)),
                |w| format!("\"{wanted}\"; the screen says: {}", said(w)),
            )
        },
    );
    steps.surface_step(
        "the user uses the reset credit and confirms",
        |world, _, _| {
            ask_for_reset(world)?;
            tap(world, "confirm")
        },
    );
    steps.surface_step(
        "the user starts to use the reset credit but cancels",
        |world, _, _| {
            // Back answers the question first, and stays on Usage.
            ask_for_reset(world)?;
            world.back()?;
            world.sync()?;
            world.let_popups_settle()?;
            expect!(
                !ready(world, "confirm") && world.find("usageScreen").is_some(),
                "Back to close only the question; the screen says: {}",
                said(world)
            );
            ask_for_reset(world)?;
            tap(world, "cancel")?;
            expect!(
                !ready(world, "confirm"),
                "the question to close; the screen says: {}",
                said(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the user starts to use the reset credit on a tablet and presses Back",
        |world, _, _| {
            // Wide enough for the desktop's layout, whose sidebar leads to Usage.
            set_size(world, 960.0, 600.0)?;
            ensure_connected(world)?;
            world.open()?;
            world.wait_until(
                |w| text(&w.state("onboarding")["gate"]) != "pending",
                |w| format!("the first-run gate; the screen says: {}", said(w)),
            )?;
            // The Background's environment has nothing to set up.
            if text(&world.state("onboarding")["gate"]) == "wizard" {
                world.dispatch("onboarding.skip", json!({}))?;
                world.sync()?;
            }
            // Usage reached from somewhere else, so the shell has a step back
            // that competes with the question's.
            world.dispatch("settings.navigate", json!({"to": "/settings/general"}))?;
            world.dispatch("usage.open", json!({}))?;
            world.wait_until(
                |w| w.state("route")["canGoBack"] == json!(true),
                |w| format!("a step back; the route is {}", show(&w.state("route"))),
            )?;
            ask_for_reset(world)?;
            expect!(
                world.find("usageScreen").is_none(),
                "the desktop's layout; the screen says: {}",
                said(world)
            );
            world.back()?;
            world.sync()?;
            world.let_popups_settle()?;
            expect!(
                !ready(world, "confirm") && world.find("usageRefresh").is_some(),
                "Back to close only the question; the screen says: {}",
                said(world)
            );
            Ok(())
        },
    );
    steps.surface_step(
        "the user is told \"(Reset applied. Your windows have cleared.|Nothing to reset right now.|No reset credit left.|That credit was already redeemed.)\"",
        |world, c, _| {
            world.wait_until(
                |w| {
                    w.find("resetStatus")
                        .is_some_and(|status| w.text_of(status, "text") == c[0])
                },
                |w| {
                    format!(
                        "\"{}\" beside the credit; the screen says: {}",
                        c[0],
                        said(w)
                    )
                },
            )
        },
    );
}

/// The user's tap on "Use reset", up to the question it asks.
fn ask_for_reset(world: &mut World) -> Outcome {
    open_limits(world)?;
    // A hub's report follows the snapshot that brought the credit; it says
    // where the credit is spent.
    world.sync()?;
    tap(world, "useReset")?;
    world.wait_until(
        |w| {
            ready(w, "confirm")
                && w.texts()
                    .iter()
                    .any(|line| line.ends_with("It cannot be undone."))
        },
        |w| format!("to be asked first; the screen says: {}", said(w)),
    )?;
    let sent = recorded(world).redeemed();
    expect!(
        sent.is_empty(),
        "nothing to be spent before the answer; the MC was sent {sent:?}"
    );
    world.let_popups_settle()
}
