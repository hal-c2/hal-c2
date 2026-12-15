//! A Codex turn stopped on a limit, as the open thread shows it
//! (features/providers/codex.feature): a ChatGPT plan's limit for other
//! apps and its plan's recovery, a turn a managed access policy refused,
//! and a proxied limit's reset. The MC classifies each stop (its own
//! scenarios prove it, test/steps/providers/codex_steps.exs); the fake
//! MC's thread row says what it publishes, and the client reads that:
//! LimitRecovery's banner above the composer, ThreadError's banner.
//! The phone draws the same states on its own thread screen (its
//! surface.rs opens the thread and gives the screen).

use chrono::Duration;
use hal_c2_shell::controllers::limit_recovery::{
    CHATGPT_USAGE_LIMIT_CODE, CHATGPT_WORKSPACE_ADMIN_REQUEST, CHATGPT_WORKSPACE_USAGE_LIMIT_CODE,
};
use hal_c2_shell::{sidebar_model, store};
use serde_json::{Value, json};

use super::run_notice::thread_view;
use super::settings::publish_providers;
use super::stream::{FakeStreams, PROJECT, iso, look_at_thread};
use super::thread_menu::update_row;
use crate::brick::Brick;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

/// The MC's failure message for a ChatGPT limit, as HalC2.Codex.SharingLimit
/// words it whatever Codex said.
fn sharing_message(code: &str) -> &'static str {
    if code == CHATGPT_WORKSPACE_USAGE_LIMIT_CODE {
        "You reached your workspace's limit for using ChatGPT in other apps. Ask your workspace \
         admin to increase it."
    } else {
        "Your ChatGPT usage limit was reached. Check ChatGPT Usage settings for your available \
         allowance."
    }
}

/// What the scenario's MC reports of the thread (a World part).
#[derive(Default)]
pub struct CodexLimit {
    /// The ChatGPT error code the plan's limit stops a turn with.
    pub code: &'static str,
    /// The reset the MC resolved from Codex's local retry time.
    pub reset_at: String,
}

/// The ChatGPT code a plan's limit for other apps stops a turn with.
pub fn code_of(plan: &str) -> &'static str {
    if plan.contains("Business") || plan.contains("workspace") {
        CHATGPT_WORKSPACE_USAGE_LIMIT_CODE
    } else {
        CHATGPT_USAGE_LIMIT_CODE
    }
}

/// The thread the scenario's limit stops: the stream's thread, opened.
fn open(world: &mut World) -> Outcome {
    if crate::surface::open_limited_thread(world)? {
        return Ok(());
    }
    if world.mc.part::<FakeStreams>().thread.is_empty() {
        look_at_thread(world, PROJECT)?;
    }
    Ok(())
}

fn thread_key(world: &mut World) -> String {
    let fake = world.mc.part::<FakeStreams>();
    format!("{}:{}", fake.environment, fake.thread)
}

/// The MC's row once the thread's latest run stopped five minutes ago,
/// saying `message`: on a usage limit when `limited` (`code` the ChatGPT
/// limit's, if one; `reset_at` its reset, if known), else failed.
pub fn stop(
    world: &mut World,
    limited: bool,
    code: &str,
    message: &str,
    reset_at: &str,
) -> Outcome {
    let id = world.mc.part::<FakeStreams>().thread.clone();
    let (started, stopped) = (
        iso(world.now() - Duration::seconds(900)),
        iso(world.now() - Duration::seconds(300)),
    );
    let (code, message, reset_at) = (code.to_owned(), message.to_owned(), reset_at.to_owned());
    update_row(world, &id, move |row| {
        row.insert("latestRunId".into(), json!("r1"));
        row.insert("activeRunId".into(), Value::Null);
        row.insert("status".into(), json!("failed"));
        row.insert("lastError".into(), json!(message));
        row.insert("latestRunStartedAt".into(), json!(started));
        row.insert("latestRunCompletedAt".into(), json!(stopped));
        row.insert("updatedAt".into(), json!(stopped));
        if limited {
            row.insert("lastErrorClass".into(), json!("usage_limit"));
        } else {
            row.remove("lastErrorClass");
        }
        if code.is_empty() {
            row.remove("lastErrorCode");
        } else {
            row.insert("lastErrorCode".into(), json!(code));
        }
        if reset_at.is_empty() {
            row.remove("usageLimitResetAt");
        } else {
            row.insert("usageLimitResetAt".into(), json!(reset_at));
        }
    })
}

/// A turn of the open thread stopped at `plan`'s ChatGPT limit.
pub fn stopped_at(world: &mut World, plan: &str) -> Outcome {
    open(world)?;
    let code = code_of(plan);
    world.mc.part::<CodexLimit>().code = code;
    stop(world, true, code, sharing_message(code), "")
}

/// Where the open thread is drawn: the surface's own screen, or the
/// ThreadView brick.
fn view(world: &mut World) -> Outcome<Brick> {
    match crate::surface::thread_screen(world)? {
        Some(screen) => Ok(screen),
        None => thread_view(world),
    }
}

fn recovery(world: &World) -> Value {
    world.state("limitRecovery")
}

fn seen(world: &World) -> String {
    format!(
        "limitRecovery is {}; threadError is {}; noticeStack is {}",
        show(&world.state("limitRecovery")),
        show(&world.state("threadError")),
        show(&world.state("noticeStack"))
    )
}

/// The banner says the limit is ChatGPT's, and offers `action` in it.
fn shows_chatgpt_limit(world: &mut World, action: &str) -> Outcome {
    let view = view(world)?;
    let wanted = action.to_owned();
    world.wait_for_with(
        move |w| {
            let Ok(Some(banner)) = view.find_visible(w, "limitRecovery") else {
                return false;
            };
            text(&recovery(w)["title"]) == "ChatGPT usage limit reached"
                && view
                    .find_under(w, banner, "limitRecoveryChatGpt")
                    .ok()
                    .flatten()
                    .is_some_and(|b| {
                        view.flag(w, b, "visible") && view.text_of(w, b, "text") == wanted
                    })
        },
        move |w| format!("the ChatGPT limit with \"{action}\"; {}", seen(w)),
    )
}

/// The thread's sidebar status, as the store reads its row.
fn status(world: &World, key: &str) -> String {
    store::with(world.engine(), |s| {
        s.thread(key)
            .map(|thread| sidebar_model::status(&thread).to_owned())
            .unwrap_or_default()
    })
}

/// The desktop's choice of the banner's ChatGPT action, when the banner
/// offers `choice` ("the user chooses {Q}").
pub fn limit_recovery_chooses(world: &mut World, choice: &str) -> Outcome<bool> {
    if text(&recovery(world)["action"]) != choice {
        return Ok(false);
    }
    let view = view(world)?;
    view.click(world, "limitRecoveryChatGpt")?;
    world.sync()?;
    Ok(true)
}

/// The ThreadError banner shows the managed policy's refusal, whole.
fn refusal_shown(world: &mut World) -> Outcome<String> {
    let view = view(world)?;
    world.wait_for_with(
        move |w| {
            view.find_visible(w, "threadError").ok().flatten().is_some()
                && view
                    .find(w, "threadErrorMessage")
                    .ok()
                    .flatten()
                    .is_some_and(|m| view.text_of(w, m, "text").contains("managed requirements"))
        },
        seen,
    )?;
    let message = view.item(world, "threadErrorMessage")?;
    Ok(view.text_of(world, message, "text"))
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "Codex is signed in with (a personal ChatGPT plan|a ChatGPT Business workspace)",
        |world, c, _| {
            open(world)?;
            world.mc.part::<CodexLimit>().code = code_of(&c[0]);
            Ok(())
        },
    );
    steps.step(
        "a turn stops because the plan's limit for other apps is reached",
        |world, _, _| {
            let code = world.mc.part::<CodexLimit>().code;
            expect!(!code.is_empty(), "no ChatGPT plan is signed in");
            stop(world, true, code, sharing_message(code), "")
        },
    );
    steps.step(
        &format!("the thread shows the ChatGPT limit with {Q}"),
        |world, c, _| shows_chatgpt_limit(world, &c[0]),
    );

    // Codex says a used-up sharing allowance as a stream disconnect; the
    // MC classifies it as the plan's limit, with no reset of its own.
    steps.step(&format!("a turn stops with {Q}"), |world, c, _| {
        let code = world.mc.part::<CodexLimit>().code;
        expect!(!code.is_empty(), "no ChatGPT plan is signed in");
        // The MC keeps its own words for the limit, not the disconnect's.
        expect!(
            c[0].contains("Subscription Sharing usage limit"),
            "{}",
            c[0]
        );
        stop(world, true, code, sharing_message(code), "")
    });
    steps.step("the thread is marked limited, not failed", |world, _, _| {
        let key = thread_key(world);
        let said = key.clone();
        world.wait_for_with(
            move |w| status(w, &key) == "limited" && !recovery(w).is_null(),
            move |w| {
                format!(
                    "the thread limited; it is \"{}\"; {}",
                    status(w, &said),
                    seen(w)
                )
            },
        )
    });
    steps.step(
        "without a reset time from the sharing limit, the user is offered a manual retry",
        |world, _, _| {
            world.wait_for_with(
                |w| {
                    let now = recovery(w);
                    text(&now["description"]) == "Reset time unavailable; retry manually"
                        && now["canSchedule"] == json!(false)
                },
                seen,
            )
        },
    );
    steps.step(
        "an ordinary Codex usage reset is not taken as the sharing limit's reset",
        |world, _, _| {
            // Codex's own windows report a reset; the limit's notice keeps none.
            let resets = iso(world.now() + Duration::seconds(2 * 3600));
            let limits = json!({"checkedAt": iso(world.now()),
                                "windows": [{"id": "weekly", "kind": "weekly", "label": "Weekly",
                                             "usedPercent": 100.0, "resetsAt": resets,
                                             "windowDurationMins": 10080}]});
            let codex = json!({"instanceId": "codex", "driver": "codex", "displayName": "Codex",
                               "enabled": true, "installed": true, "status": "ready",
                               "models": [{"slug": "gpt-5", "name": "gpt-5"}],
                               "usageLimits": limits});
            publish_providers(&mut world.mc, vec![codex]);
            world.sync()?;
            let now = recovery(world);
            expect!(
                text(&now["description"]) == "Reset time unavailable; retry manually"
                    && now["canSchedule"] == json!(false),
                "{}",
                seen(world)
            );
            Ok(())
        },
    );

    steps.step(
        "a turn stopped at a ChatGPT (sharing|Business workspace) limit",
        |world, c, _| stopped_at(world, &c[0]),
    );
    steps.step(
        "one usage-limit notice shows above the composer",
        |world, _, _| {
            let view = view(world)?;
            world.wait_for_with(
                move |w| {
                    let stack = w.state("noticeStack");
                    view.find_visible(w, "limitRecovery")
                        .ok()
                        .flatten()
                        .is_some()
                        && view.find_visible(w, "threadError").ok().flatten().is_none()
                        && text(&stack["front"]) == "limit"
                        && stack["behind"] == json!(0)
                },
                seen,
            )?;
            // The banner ends where the composer starts: the phone's composer
            // follows it on its screen; ThreadView ends where the desktop's does.
            let banner = view.item(world, "limitRecovery")?;
            let (_, banner_bottom) = view.at(world, banner, 0.0, 1.0)?;
            let composer_top = match view.find_visible(world, "composer")? {
                Some(composer) => view.at(world, composer, 0.0, 0.0)?.1,
                None => match view.root(world) {
                    Some(root) => view.at(world, root, 0.0, 1.0)?.1,
                    None => fail!("the thread is not drawn"),
                },
            };
            expect!(
                banner_bottom <= composer_top + 1.0 && composer_top - banner_bottom < 24.0,
                "the notice ends at {banner_bottom}, the composer starts at {composer_top}"
            );
            Ok(())
        },
    );
    steps.step(
        "its \"Manage usage\" or \"Copy request for admin\" action sits inside that notice",
        |world, _, _| {
            let action = if world.mc.part::<CodexLimit>().code == CHATGPT_WORKSPACE_USAGE_LIMIT_CODE
            {
                "Copy request for admin"
            } else {
                "Manage usage"
            };
            shows_chatgpt_limit(world, action)
        },
    );
    steps.step("screen readers announce the notice", |world, _, _| {
        let Some(node) = world.accessible_node("limitRecovery")? else {
            fail!("screen readers are given no limit notice");
        };
        expect!(
            node.states.iter().any(|s| s == "live")
                && node.states.iter().any(|s| s == "assertive")
                && node.name.starts_with("ChatGPT usage limit reached. "),
            "screen readers are given {} \"{}\" ({:?})",
            node.role,
            node.name,
            node.states
        );
        Ok(())
    });
    steps.step("the request for the admin is copied", |world, _, _| {
        world.wait_for_with(
            |w| w.clipboard() == CHATGPT_WORKSPACE_ADMIN_REQUEST,
            |w| {
                format!(
                    "the admin request copied; the clipboard has {:?}",
                    w.clipboard()
                )
            },
        )
    });

    // A managed requirements policy refused the turn's access mode
    // (HalC2.Codex.ThreadRuntime's managed refusal); the thread fails with it.
    steps.step(
        "a managed Codex policy forbids the thread's approval policy or sandbox mode",
        |world, _, _| open(world),
    );
    steps.step(
        "Codex refuses to start a turn with a constraint error for that setting",
        |world, _, _| {
            stop(
                world,
                false,
                "",
                "Codex's managed requirements do not allow `sandbox_mode` `DangerFullAccess`, which \
                 this thread's access mode uses. Switch the thread to an access mode the policy \
                 allows.",
                "",
            )
        },
    );
    steps.step(
        "the turn fails naming the managed policy, the rejected setting and value, and advising another access mode",
        |world, _, _| {
            let shown = refusal_shown(world)?;
            let key = thread_key(world);
            expect!(
                shown.contains("`sandbox_mode` `DangerFullAccess`")
                    && shown.contains("Switch the thread to an access mode the policy allows.")
                    && !shown.to_lowercase().contains("retry")
                    && status(world, &key) == "failed"
                    && recovery(world).is_null(),
                "the thread says \"{shown}\" and is \"{}\"; {}",
                status(world, &key),
                seen(world)
            );
            Ok(())
        },
    );
    steps.step(
        "the error hides the requirement file path and the allowed-values list",
        |world, _, _| {
            let shown = refusal_shown(world)?;
            expect!(
                !shown.contains("requirements.toml")
                    && !shown.contains("ReadOnly")
                    && !shown.contains("allowed set"),
                "the thread says \"{shown}\""
            );
            Ok(())
        },
    );

    // A proxied limit (CLIProxyAPI) without a reset of its own: the MC
    // reads Codex's local retry time in Codex's time zone and reports the
    // instant as the failure's reset.
    steps.step(
        "the proxy omits the reset from its limits but Codex reports a local retry time",
        |world, _, _| {
            open(world)?;
            let reset = iso(world.now() + Duration::seconds(3 * 3600));
            world.mc.part::<CodexLimit>().reset_at = reset;
            Ok(())
        },
    );
    steps.step("the thread reaches that limit", |world, _, _| {
        let reset = world.mc.part::<CodexLimit>().reset_at.clone();
        expect!(!reset.is_empty(), "no retry time was reported");
        stop(world, true, "", "You've hit your usage limit.", &reset)
    });
    steps.step(
        "the user can resume at the reported time interpreted in Codex's time zone",
        |world, _, _| {
            let view = view(world)?;
            world.wait_for_with(
                move |w| {
                    let now = recovery(w);
                    now["canSchedule"] == json!(true)
                        && text(&now["description"]).starts_with("Resets ")
                        && view
                            .find_visible(w, "limitRecoveryResume")
                            .ok()
                            .flatten()
                            .is_some()
                },
                seen,
            )?;
            let before = world.mc.commands.len();
            view.click(world, "limitRecoveryResume")?;
            let reset = world.mc.part::<CodexLimit>().reset_at.clone();
            world.wait_for_with(
                move |w| {
                    w.mc.commands[before..].iter().any(|c| {
                        c["type"] == json!("thread.metadata.update")
                            && text(&c["limitRecovery"]["resetAt"]) == reset
                            && c["limitRecovery"]["autoResume"] == json!(true)
                    })
                },
                |w| format!("the MC asked to resume at the reset; {}", seen(w)),
            )
        },
    );
}
