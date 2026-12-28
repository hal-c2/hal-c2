//! A Claude thread's approvals on the composer's request card
//! (providers/claude.feature): the command it would run, a request Claude
//! withdraws, an MCP tool's confirmation, why Full access still asked and an
//! approval that may not be remembered, and what the thread says when
//! Claude's settings limit Full access or Claude refuses it as root, and a
//! decline with a reply typed on the card. The fake
//! MC sends the items the MC's Claude runtime writes
//! (apps/server-ex/lib/hal_c2/claude/thread_runtime.ex); the TUI's halves are
//! apps/tui/features/support/steps/claude.steps.ts.

use ljos::prelude::{ObjectId, Value as Qml};
use serde_json::{Value, json};

use super::questions::click_part;
use super::{
    commands_of, expect_question_shown, first, listed, request, start_working, turn, update_row,
};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::steps::composer_brick::{
    composer_brick, composer_brick_now, composer_part, type_in_composer,
};
use crate::steps::project_settings::expect_toast;
use crate::steps::stream::{self, FakeStreams, describe, role, row_count};
use crate::steps::timeline::{last_row_of, toggle};
use crate::steps::timeline_activity::timeline_brick;
use crate::world::World;
use crate::{expect, fail};

/// What `claude` prints when it is run as root in Full access, as the MC
/// records it (apps/server-ex/test/steps/providers/claude_steps.exs).
const ROOT_REFUSAL: &str =
    "--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons";

/// The notice the MC writes when Claude's settings turn bypassing off
/// (thread_runtime.ex's `@bypass_notices`).
const BYPASS_LIMITED: &str = "Claude's settings turn off bypassing permissions here, so this Full access thread runs in Auto mode and asks before the tools they guard run.";

/// The scenario's requests, oldest first, and what Claude said a command does.
#[derive(Default)]
struct Asked {
    requests: Vec<(String, String)>,
    description: String,
}

fn claude_thread(world: &mut World, runtime_mode: &str) -> Outcome {
    start_working(world)?;
    update_row(world, json!({"runtimeMode": runtime_mode}))
}

/// An approval of `kind` waiting on a live request; `extra` adds the
/// item's other fields.
fn ask(world: &mut World, kind: &str, prompt: &str, extra: Value) -> Outcome {
    let mut fields = json!({"requestKind": kind, "prompt": prompt});
    for (key, value) in extra.as_object().into_iter().flatten() {
        fields[key] = value.clone();
    }
    let request = request(world, "approval_request", fields, "live")?;
    let item = format!(
        "approval_request:{}",
        world.mc.part::<FakeStreams>().ordinal
    );
    world.part::<Asked>().requests.push((request, item));
    Ok(())
}

/// The card's text `name` as drawn; None while it is hidden.
fn drawn(world: &World, name: &str) -> Option<String> {
    let brick = composer_brick_now(world)?;
    let item = brick.find(world, name).ok()??;
    brick
        .flag(world, item, "visible")
        .then(|| brick.text_of(world, item, "text"))
}

fn expect_drawn(world: &mut World, name: &str, wanted: Option<&str>) -> Outcome {
    composer_brick(world)?;
    let wanted = wanted.map(str::to_owned);
    let (name, shown) = (name.to_owned(), wanted.clone());
    world.wait_for_with(
        {
            let name = name.clone();
            move |w| drawn(w, &name) == wanted
        },
        move |w| format!("{name} to be {shown:?}; it is {:?}", drawn(w, &name)),
    )
}

fn decisions(world: &World) -> Outcome<Vec<String>> {
    let options = first(world, "approvals")?["options"].clone();
    Ok(options
        .as_array()
        .into_iter()
        .flatten()
        .map(|option| text(&option["decision"]))
        .collect())
}

/// Some entry of the timeline is labelled `label`.
fn timeline_says(world: &mut World, label: &str) -> Outcome {
    world.sync()?;
    for row in 0..row_count(world)? {
        let entries = role(world, row, "entries");
        if entries
            .as_array()
            .into_iter()
            .flatten()
            .any(|entry| text(&entry["label"]) == label)
        {
            return Ok(());
        }
    }
    fail!("no entry reads \"{label}\"; {}", describe(world))
}

/// What the MC says when a provider cannot take a reply
/// (orchestration.ex's `feedback_answerable`).
const NO_FEEDBACK: &str = "This approval cannot take feedback.";

/// The user types `reply` in the card's reply box and declines with it.
fn decline_with_reply(world: &mut World, reply: &str) -> Outcome {
    let brick = composer_brick(world)?;
    let Some(field) = composer_part(world, "approvalReply")? else {
        fail!("the approval card has no reply box");
    };
    expect!(
        brick.flag(world, field, "visible") && brick.flag(world, field, "enabled"),
        "the reply box cannot be typed in"
    );
    let (x, y) = brick.at(world, field, 0.5, 0.5)?;
    world.click_at(x, y)?;
    type_in_composer(world, reply)?;
    world.sync()?;
    let typed = brick.text_of(world, field, "text");
    expect!(typed == reply, "the reply box reads \"{typed}\"");
    click_part(world, "approvalReplySend")
}

/// The reply box's text, and the reply the shell keeps for the approval.
fn reply_held(world: &mut World) -> Outcome<(String, String)> {
    world.sync()?;
    let brick = composer_brick(world)?;
    let Some(field) = composer_part(world, "approvalReply")? else {
        fail!("the approval card has no reply box");
    };
    let drawn = brick.text_of(world, field, "text");
    Ok((drawn, text(&first(world, "approvals")?["reply"])))
}

fn no_answer_sent(world: &mut World) -> Outcome {
    let sent = commands_of(world, "runtime-request.respond")?;
    expect!(sent.is_empty(), "the MC was told {}", show(&json!(sent)));
    Ok(())
}

/// The Markdown draft Claude sends with send_to_user, and what it asks
/// afterwards (providers/claude.feature, upstream #36384).
const DRAFT: &str = "## Draft plan\n\nShip the fix on Friday.";
const DRAFT_QUESTION: &str = "Is this plan right?";

/// Every rich-text segment the timeline draws, as the reader sees it; a
/// Markdown reply is a TextEdit of its own (Markdown.qml's markdownProse).
fn prose(world: &World, item: ObjectId) -> String {
    let engine = world.engine();
    let mut out = String::new();
    if engine.read_by_name(item, "objectName") == Qml::from("markdownProse") {
        let length = match engine.read_by_name(item, "length") {
            Qml::Int(n) => n,
            _ => 0,
        };
        if let Ok(Qml::String(s)) =
            engine.invoke_by_name(item, "getText", &[Qml::Int(0), Qml::Int(length)])
        {
            out.push_str(&s.as_str().replace('\u{2028}', "\n"));
            out.push('\n');
        }
    }
    for child in engine.children(item) {
        out.push_str(&prose(world, child));
    }
    out
}

/// Claude's draft reaches the user whole, before it asks about it.
fn register_draft(steps: &mut Steps) {
    steps.step(
        "Claude has a Markdown draft the user needs to review during a turn",
        |world, _, _| claude_thread(world, "full-access"),
    );

    steps.step(
        "Claude sends it with send_to_user before asking a question",
        |world, _, _| {
            // send_to_user writes the draft as Claude's own message, so it
            // lands on the thread ahead of the question's item.
            stream::add_item(world, "assistant_message", json!({"text": DRAFT}))?;
            request(
                world,
                "user_input_request",
                json!({"questions": [{"id": "q1", "header": "Plan", "question": DRAFT_QUESTION,
                                      "multiSelect": false, "allowCustomAnswer": true,
                                      "options": [{"label": "Yes", "description": "Ship it"},
                                                  {"label": "No", "description": "Change it"}]}]}),
                "live",
            )?;
            world.sync()
        },
    );

    steps.step(
        "the user sees the complete draft above the question",
        |world, _, _| {
            let rows = row_count(world)?;
            let draft = (0..rows).find(|&row| text(&role(world, row, "text")) == DRAFT);
            let asked = (0..rows).find(|&row| {
                role(world, row, "entries")
                    .as_array()
                    .is_some_and(|entries| {
                        entries
                            .iter()
                            .any(|entry| text(&entry["detail"]).contains(DRAFT_QUESTION))
                    })
            });
            let (Some(draft), Some(asked)) = (draft, asked) else {
                fail!(
                    "the draft and the question are not both shown; {}",
                    describe(world)
                );
            };
            expect!(
                draft < asked,
                "the draft is row {draft} and the question row {asked}; {}",
                describe(world)
            );
            // The whole draft is drawn, not a first line or a summary.
            let brick = timeline_brick(world)?;
            let Some(root) = brick.root(world) else {
                fail!("the timeline brick has no root");
            };
            let drawn = prose(world, root);
            expect!(
                drawn.contains("Draft plan") && drawn.contains("Ship the fix on Friday."),
                "the timeline draws {drawn:?}, not the whole draft"
            );
            expect_question_shown(world, DRAFT_QUESTION)
        },
    );
}

pub fn register(steps: &mut Steps) {
    register_draft(steps);
    steps.step(
        "a Claude thread in (supervised|Supervised mode|Full access)",
        |world, c, _| {
            let mode = if c[0] == "Full access" {
                "full-access"
            } else {
                "approval-required"
            };
            claude_thread(world, mode)
        },
    );
    steps.step("a Claude thread is running", |world, _, _| {
        claude_thread(world, "full-access")
    });
    steps.step(
        "a Claude thread waiting on a command approval",
        |world, _, _| {
            claude_thread(world, "approval-required")?;
            ask(world, "command", "Bash: rm -rf build", json!({}))
        },
    );

    // The command, not Claude's description of it: the MC puts the command
    // in the prompt and keeps the description for a request with none.
    steps.step(
        &format!("Claude asks to run {Q} and describes it as {Q}"),
        |world, c, _| {
            world.part::<Asked>().description = c[1].clone();
            ask(world, "command", &format!("Bash: {}", c[0]), json!({}))
        },
    );
    steps.step(
        &format!("the approval shows the command {Q} in full"),
        |world, c, _| {
            let wanted = format!("Bash: {}", c[0]);
            expect_drawn(world, "approvalDetail", Some(&wanted))?;
            let brick = composer_brick(world)?;
            let Some(detail) = brick.find(world, "approvalDetail")? else {
                fail!("the card draws no detail");
            };
            expect!(
                !brick.flag(world, detail, "truncated"),
                "the command is cut short"
            );
            Ok(())
        },
    );
    steps.step(
        "Claude's description is shown only for a request that carries no command",
        |world, _, _| {
            let description = world.part::<Asked>().description.clone();
            let brick = composer_brick(world)?;
            expect!(
                !brick.shows(world, &description)?,
                "the card shows \"{description}\""
            );
            // A file read carries no command: its prompt is the description.
            ask(world, "file-read", "Read the triage notes", json!({}))?;
            let details: Vec<String> = listed(world, "approvals")
                .iter()
                .map(|approval| text(&approval["detail"]))
                .collect();
            expect!(
                details == ["Bash: printf done > marker.txt", "Read the triage notes"],
                "the approvals read {details:?}"
            );
            Ok(())
        },
    );

    // A request Claude withdraws (thread_runtime.ex's :permission_cancelled).
    steps.step(
        "Claude withdraws the request before the user answers",
        |world, _, _| {
            composer_brick(world)?;
            let Some((request, item)) = world.part::<Asked>().requests.last().cloned() else {
                fail!("Claude asked for nothing");
            };
            let at = stream::iso(stream::now());
            stream::set(
                world,
                "runtime-request",
                &request,
                json!({"status": "cancelled", "resolvedAt": at}),
            )?;
            stream::set(
                world,
                "turn-item",
                &item,
                json!({"status": "cancelled", "completedAt": at}),
            )
        },
    );
    steps.step("the approval is closed as cancelled", |world, _, _| {
        expect!(
            listed(world, "approvals").is_empty(),
            "the turn is {}",
            show(&turn(world))
        );
        no_answer_sent(world)
    });
    steps.step(
        "the thread no longer says it needs approval",
        |world, _, _| {
            let composer = world.state("composer");
            expect!(
                composer["pendingApprovalCount"] == json!(0)
                    && composer["editorDisabled"] != json!(true)
                    && !text(&composer["placeholder"]).contains("approval"),
                "the composer is {}",
                show(&composer)
            );
            expect_drawn(world, "approvalDetail", None)
        },
    );

    // An MCP tool's confirmation (HalC2.Codex.Elicitation's options).
    steps.step(
        "an MCP tool asks the user to confirm what it is about to do",
        |world, _, _| {
            ask(
                world,
                "mcp-elicitation",
                "Delete the staging database?",
                json!({"appName": "ops", "options": [
                    {"decision": "accept", "label": "Approve"},
                    {"decision": "decline", "label": "Decline"},
                    {"decision": "cancel", "label": "Cancel"},
                ]}),
            )
        },
    );
    steps.step(
        "the user is asked to approve, decline or cancel",
        |world, _, _| {
            let title = text(&first(world, "approvals")?["title"]);
            expect!(
                title == "App access approval",
                "the approval is titled {title}"
            );
            let offered = decisions(world)?;
            expect!(
                offered == ["accept", "decline", "cancel"],
                "the approval offers {offered:?}"
            );
            let brick = composer_brick(world)?;
            for decision in ["accept", "decline", "cancel"] {
                let name = format!("approvalOption-{decision}");
                world.wait_for_with(
                    |w| brick.find_visible(w, &name).ok().flatten().is_some(),
                    |_| format!("the card to offer {decision}"),
                )?;
            }
            Ok(())
        },
    );
    steps.step("the tool waits for the user's answer", |world, _, _| {
        no_answer_sent(world)?;
        let shown = first(world, "approvals")?;
        expect!(
            shown["canRespond"] == json!(true),
            "the approval is {}",
            show(&shown)
        );
        Ok(())
    });

    // Why Full access still asked (thread_runtime.ex's request_reason).
    steps.step(
        "(Claude's own safety check on a recursive delete|an ask rule in the user's Claude permissions) makes Claude ask to run a command",
        |world, c, _| {
            let check = if c[0].starts_with("Claude's") {
                "provider_check"
            } else {
                "ask_rule"
            };
            ask(
                world,
                "command",
                "Bash: rm -rf build",
                json!({"reason": "Claude flagged this command", "fullAccessOverride": check}),
            )
        },
    );
    steps.step("the approval shows Claude's reason", |world, _, _| {
        expect_drawn(world, "approvalReason", Some("Claude flagged this command"))
    });
    steps.step(
        "the user can find out why Full access still asks, explained as (Claude's own safety check|the user's ask rule)",
        |world, c, _| {
            let said = if c[0] == "the user's ask rule" {
                "your ask rule"
            } else {
                "Claude's own safety check"
            };
            let wanted = format!("Full access still asks: {said}");
            expect_drawn(world, "approvalWhy", Some(&wanted))
        },
    );
    steps.step(
        "Claude's safety check asks to run a command and forbids an always-allow rule",
        |world, _, _| {
            ask(
                world,
                "command",
                "Bash: rm -rf build",
                json!({"reason": "Claude flagged this command",
                       "fullAccessOverride": "provider_check",
                       "options": [{"decision": "decline", "label": "Decline"},
                                   {"decision": "accept", "label": "Approve"}]}),
            )
        },
    );
    steps.step("the user can only decline or approve it", |world, _, _| {
        let offered = decisions(world)?;
        expect!(
            offered == ["decline", "accept"],
            "the approval offers {offered:?}"
        );
        Ok(())
    });
    steps.step(
        "there is no way to always allow it for the session",
        |world, _, _| {
            let brick = composer_brick(world)?;
            world.wait_for("the card to offer Approve", |w| {
                brick
                    .find_visible(w, "approvalOption-accept")
                    .ok()
                    .flatten()
                    .is_some()
            })?;
            expect!(
                brick
                    .find_visible(world, "approvalOption-acceptForSession")?
                    .is_none()
                    && !brick.shows(world, "Always allow this session")?,
                "the card offers to always allow it"
            );
            Ok(())
        },
    );
    steps.step(&format!("Claude asks to run {Q}"), |world, c, _| {
        ask(world, "command", &format!("Bash: {}", c[0]), json!({}))
    });
    steps.step(
        "the approval reads as an ordinary approval with no explanation of why Full access asked",
        |world, _, _| {
            let shown = first(world, "approvals")?;
            expect!(
                text(&shown["reason"]).is_empty() && text(&shown["why"]).is_empty(),
                "the approval is {}",
                show(&shown)
            );
            expect_drawn(world, "approvalDetail", Some("Bash: touch notes.txt"))?;
            expect_drawn(world, "approvalWhy", None)?;
            expect_drawn(world, "approvalReason", None)
        },
    );

    // Claude's settings limit Full access (thread_runtime.ex's announce_bypass).
    steps.step(
        "the project's or the managed Claude settings restrict bypassing permissions",
        |_, _, _| Ok(()),
    );
    steps.step(
        "a Claude thread in Full access wants to run a tool those settings guard",
        |world, _, _| {
            claude_thread(world, "full-access")?;
            stream::add_item(
                world,
                "system_notice",
                json!({"title": BYPASS_LIMITED, "message": BYPASS_LIMITED}),
            )?;
            ask(world, "command", "Bash: rm -rf build", json!({}))
        },
    );
    steps.step("the user is asked for permission", |world, _, _| {
        let shown = first(world, "approvals")?;
        expect!(
            shown["canRespond"] == json!(true),
            "the approval is {}",
            show(&shown)
        );
        expect_drawn(world, "approvalDetail", Some("Bash: rm -rf build"))
    });
    steps.step(
        "the thread says Claude's settings limited Full access",
        |world, _, _| {
            // The approval after it leads the turn's work: the notice is the
            // one previous entry, shown once the group is opened.
            toggle(world, "work")?;
            timeline_says(world, BYPASS_LIMITED)
        },
    );

    // Claude refuses to bypass permissions as root: the failed run's error.
    steps.step(
        "Claude exits before starting a turn because it refuses to bypass permissions as root",
        |world, _, _| {
            claude_thread(world, "full-access")?;
            stream::add_item(
                world,
                "error",
                json!({"status": "failed",
                       "failure": {"class": "provider_error", "code": "turn_failed",
                                   "message": ROOT_REFUSAL, "retryable": false}}),
            )?;
            stream::settle_run(world, "failed", 1)?;
            update_row(world, json!({"activeRunId": null}))
        },
    );
    steps.step(
        "the user sees Claude's explanation of the refusal",
        |world, _, _| {
            let row = last_row_of(world, "error")?;
            expect!(
                text(&role(world, row, "text")) == ROOT_REFUSAL,
                "the error row is {}",
                describe(world)
            );
            let brick = timeline_brick(world)?;
            world.wait_for("the timeline to draw the refusal", |w| {
                brick.shows(w, ROOT_REFUSAL).unwrap_or(false)
            })
        },
    );

    // Declining with a reply (#2941's MC, #2942): a subagent's approval and
    // the parent's wait side by side; the reply goes to the one on the card.
    steps.step(
        "a Claude subagent waits on approval to run a command",
        |world, _, _| {
            claude_thread(world, "approval-required")?;
            ask(world, "command", "Bash: npm test", json!({}))
        },
    );
    steps.step(
        "the parent thread waits on an approval of its own",
        |world, _, _| {
            ask(world, "command", "Bash: git push", json!({}))?;
            let waiting = listed(world, "approvals").len();
            expect!(waiting == 2, "{waiting} approvals wait");
            Ok(())
        },
    );
    steps.step(
        &format!("the user types {Q} and sends it as the answer to the subagent's approval"),
        |world, c, _| {
            let Some((subagent, item)) = world.part::<Asked>().requests.first().cloned() else {
                fail!("Claude asked for nothing");
            };
            // The card shows the subagent's approval, the older of the two.
            let shown = text(&first(world, "approvals")?["requestId"]);
            expect!(shown == subagent, "the card shows {shown}");
            decline_with_reply(world, &c[0])?;
            // The MC declines it and keeps the reply on the request and its item.
            let sent = commands_of(world, "runtime-request.respond")?;
            let Some(command) = sent.last() else {
                fail!("no answer reached the MC");
            };
            let feedback = command["feedback"].clone();
            let at = stream::iso(stream::now());
            stream::set(
                world,
                "runtime-request",
                &subagent,
                json!({"status": "resolved", "decision": "decline", "feedback": feedback,
                       "resolvedAt": at}),
            )?;
            stream::set(
                world,
                "turn-item",
                &item,
                json!({"status": "completed", "feedback": feedback, "completedAt": at}),
            )
        },
    );
    steps.step(
        "the subagent's command is declined with that feedback",
        |world, _, _| {
            let subagent = world.part::<Asked>().requests[0].0.clone();
            let sent = commands_of(world, "runtime-request.respond")?;
            expect!(
                sent.len() == 1
                    && text(&sent[0]["requestId"]) == subagent
                    && text(&sent[0]["threadId"]) == stream::THREAD
                    && text(&sent[0]["decision"]) == "decline"
                    && text(&sent[0]["feedback"]) == "run it in a safer manner",
                "the MC was told {}",
                show(&json!(sent))
            );
            Ok(())
        },
    );
    steps.step(
        "the parent's approval still waits for an answer",
        |world, _, _| {
            let parent = world.part::<Asked>().requests[1].0.clone();
            let waiting: Vec<String> = listed(world, "approvals")
                .iter()
                .map(|approval| text(&approval["requestId"]))
                .collect();
            expect!(waiting == [parent], "the approvals waiting are {waiting:?}");
            expect_drawn(world, "approvalDetail", Some("Bash: git push"))
        },
    );
    steps.step(
        "the reply is shown in the thread without starting a parent turn",
        |world, _, _| {
            // The reply left the card, which now holds the parent's approval.
            let (drawn, kept) = reply_held(world)?;
            expect!(
                drawn.is_empty() && kept.is_empty(),
                "the reply box still reads \"{drawn}\" (kept \"{kept}\")"
            );
            // The answered approval is behind the parent's in the turn's work.
            const SAID: &str = "You said: run it in a safer manner";
            let work = last_row_of(world, "work")?;
            if role(world, work, "hiddenCount").as_i64().unwrap_or(0) > 0
                && role(world, work, "expanded") != json!(true)
            {
                toggle(world, "work")?;
            }
            world.sync()?;
            let mut previews = Vec::new();
            for row in 0..row_count(world)? {
                for entry in role(world, row, "entries").as_array().into_iter().flatten() {
                    previews.push(text(&entry["preview"]));
                }
            }
            expect!(
                previews.iter().any(|preview| preview == SAID),
                "the timeline's entries say {previews:?}"
            );
            // The desktop's composer brick has the window; the timeline
            // gets one of its own (the phone's screen holds both).
            if crate::surface::composer_now(world).is_none()
                && crate::steps::composer_brick::composer_brick_shown(world)
            {
                world.part::<crate::brick::Shown>().0 = None;
            }
            let brick = timeline_brick(world)?;
            world.wait_for_with(
                |w| brick.shows(w, SAID).unwrap_or(false),
                |w| {
                    format!(
                        "the timeline to draw the reply; its work row is expanded {} with {} hidden",
                        role(w, work, "expanded"),
                        role(w, work, "hiddenCount")
                    )
                },
            )?;
            let started = commands_of(world, "message.dispatch")?;
            expect!(
                started.is_empty(),
                "a turn was started: {}",
                show(&json!(started))
            );
            Ok(())
        },
    );

    // A provider that cannot take a reply: the MC refuses it.
    steps.step(
        "the user's feedback for the approval cannot be delivered",
        |world, _, _| {
            world.dispatch(
                "composer.attach",
                json!({"files": [{"name": "shot.png", "mimeType": "image/png",
                                  "base64": "iVBORw0KGgo="}]}),
            )?;
            world.sync()?;
            let attached = world.state("composer")["attachments"]
                .as_array()
                .map_or(0, Vec::len);
            expect!(attached == 1, "the draft holds {attached} attachments");
            world
                .mc
                .refusals
                .insert("runtime-request.respond".into(), NO_FEEDBACK.into());
            decline_with_reply(world, "run it in a safer manner")
        },
    );
    steps.step("the composer still holds the reply", |world, _, _| {
        let (drawn, kept) = reply_held(world)?;
        expect!(
            drawn == "run it in a safer manner" && kept == drawn,
            "the reply box reads \"{drawn}\" (kept \"{kept}\")"
        );
        // The user is told why, and the approval still waits for an answer.
        expect_toast(world, "Decline failed", NO_FEEDBACK)?;
        let shown = first(world, "approvals")?;
        expect!(
            shown["canRespond"] == json!(true) && shown["responding"] == json!(false),
            "the approval is {}",
            show(&shown)
        );
        // Declining without the reply still works.
        world.mc.refusals.remove("runtime-request.respond");
        click_part(world, "approvalOption-decline")?;
        let sent = commands_of(world, "runtime-request.respond")?;
        expect!(
            sent.len() == 2
                && text(&sent[0]["feedback"]) == "run it in a safer manner"
                && text(&sent[1]["decision"]) == "decline"
                && sent[1].get("feedback").is_none(),
            "the MC was told {}",
            show(&json!(sent))
        );
        Ok(())
    });
    steps.step(
        "attachments in the draft stay there, since feedback is text only",
        |world, _, _| {
            let attachments = world.state("composer")["attachments"].clone();
            let names: Vec<String> = attachments
                .as_array()
                .into_iter()
                .flatten()
                .map(|a| text(&a["name"]))
                .collect();
            expect!(names == ["shot.png"], "the draft holds {names:?}");
            let sent = commands_of(world, "runtime-request.respond")?;
            expect!(
                sent.iter()
                    .all(|command| command.get("attachments").is_none()
                        && command.get("attachmentsByQuestionId").is_none()),
                "an answer carried files: {}",
                show(&json!(sent))
            );
            Ok(())
        },
    );
}
