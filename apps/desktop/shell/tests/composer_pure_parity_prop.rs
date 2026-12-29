//! The composer's pure parts (mobile-qt's tst_ComposerPureProp.cpp): what the
//! text before the caret asks for, starring models, what waits behind the
//! running turn, the rich text drawing, "/usage-limits", and stepping,
//! drawing and finding the effort.

use std::collections::{HashMap, HashSet};

use hal_c2_shell::composer_model::{
    Instance, effort_bars, effort_index, fallback_model_slug, model_prefs, no_provider_stand_in,
    pick_matches_thread, queued, shown_runtime_mode, stepped_choice, toggle_favorite, trigger,
    usage_limits_report,
};
use hal_c2_shell::highlighter::spans;
use hal_c2_shell::thread_view::summary::Obj;
use proptest::prelude::*;
use serde_json::{Value, json};

fn obj(value: Value) -> Obj {
    value.as_object().cloned().unwrap_or_default()
}

fn pick<'a, T>(items: &'a [T]) -> impl Strategy<Value = T> + 'a
where
    T: Clone + std::fmt::Debug + 'static,
{
    prop::sample::select(items.to_vec())
}

/// Text made of the characters the triggers and the Markdown care about.
fn composer_text() -> impl Strategy<Value = String> {
    prop::collection::vec(
        prop::sample::select(vec![
            'a', 'b', ' ', '\n', '/', '@', '#', '$', '*', '_', '`', '~', '-',
        ]),
        0..24,
    )
    .prop_map(|chars| chars.into_iter().collect())
}

/// A queued run as the MC streams it: the run, and its message, which can
/// come before it, after it, or not yet.
#[derive(Clone, Debug)]
struct QueuedRun {
    id: &'static str,
    position: u32,
    status: &'static str,
    /// 0 the user's, 1 a task's result, 2 one stored as its envelope, 3 a
    /// wake-up.
    kind: u8,
    message_here: bool,
    /// The mode its message was sent in, when it named one.
    mode: Option<&'static str>,
}

fn message_of(run: &QueuedRun) -> Value {
    let id = format!("message-{}", run.id);
    let completion = json!({"taskId": run.id, "status": "failed"});
    match run.kind {
        0 => json!({"id": id, "role": "user", "text": format!("follow up {}", run.id)}),
        1 => json!({
            "id": id, "role": "user", "text": "<delegated_task_result>",
            "createdBy": "system", "delegatedCompletion": completion,
            "notification": {"summary": format!("Task {} failed", run.id), "outcome": "failed"},
        }),
        2 => json!({
            "id": id, "role": "user",
            "text": format!("<delegated_task_result taskId=\"{0}\" title=\"Task {0}\" status=\"failed\" childThreadId=\"c\">\nno\n</delegated_task_result>", run.id),
            "createdBy": "system", "delegatedCompletion": completion,
        }),
        _ => json!({
            "id": id, "role": "user", "text": "Background task completed.",
            "createdBy": "agent", "creationSource": "provider", "providerWake": true,
        }),
    }
}

fn queued_runs() -> impl Strategy<Value = (Vec<QueuedRun>, bool)> {
    let ids = ["run-a", "run-b", "run-c", "run-d", "run-e"];
    let run = (
        0u32..3,
        pick(&["queued", "queued", "running", "completed"]),
        0u8..4,
        any::<bool>(),
        pick(&[None, Some("default"), Some("plan")]),
    );
    (
        prop::collection::vec(prop::option::of(run), ids.len()),
        any::<bool>(),
    )
        .prop_map(move |(runs, reversed)| {
            let runs = runs
                .into_iter()
                .enumerate()
                .filter_map(|(i, run)| {
                    let (position, status, kind, message_here, mode) = run?;
                    Some(QueuedRun {
                        id: ids[i],
                        position,
                        status,
                        kind,
                        message_here,
                        mode,
                    })
                })
                .collect();
            (runs, reversed)
        })
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    /// What waits behind the turn is the queued runs whose message is here,
    /// the user's apart from the agent's.
    #[test]
    fn queued_runs_are_listed_once_their_message_is_here((runs, reversed) in queued_runs()) {
        let mut arrived = runs.clone();
        if reversed {
            arrived.reverse();
        }
        let entities: Vec<Obj> = arrived
            .iter()
            .map(|run| {
                let mut entity = obj(json!({
                    "id": run.id, "status": run.status, "queuePosition": run.position,
                    "userMessageId": format!("message-{}", run.id),
                }));
                if let Some(mode) = run.mode {
                    entity.insert("interactionMode".into(), json!(mode));
                }
                entity
            })
            .collect();
        let messages: HashMap<String, Obj> = arrived
            .iter()
            .filter(|run| run.message_here)
            .map(|run| (format!("message-{}", run.id), obj(message_of(run))))
            .collect();

        let mut expected: Vec<&QueuedRun> = runs
            .iter()
            .filter(|run| run.status == "queued" && run.message_here)
            .collect();
        expected.sort_by(|a, b| a.position.cmp(&b.position).then(a.id.cmp(b.id)));
        let mut queue = Vec::new();
        let mut waiting = Vec::new();
        for run in expected {
            match run.kind {
                0 => queue.push(json!({
                    "runId": run.id, "messageId": format!("message-{}", run.id),
                    "text": format!("follow up {}", run.id), "attachments": [],
                    "interactionMode": run.mode.unwrap_or_default(),
                })),
                3 => waiting.push(json!({
                    "runId": run.id, "summary": "Background activity updated",
                    "outcome": "updated", "workerThreadId": "",
                })),
                _ => waiting.push(json!({
                    "runId": run.id, "summary": format!("Task {} failed", run.id),
                    "outcome": "failed", "workerThreadId": "",
                })),
            }
        }
        let got = queued(entities.iter(), |id| messages.get(id));
        prop_assert_eq!(got.queue, queue);
        prop_assert_eq!(got.waiting, waiting);
    }

    /// A trigger spans the text it was read from, ending at the caret.
    #[test]
    fn a_trigger_stays_before_the_caret(
        text in composer_text(),
        at in prop_oneof![1 => Just(None), 3 => any::<prop::sample::Index>().prop_map(Some)],
    ) {
        // The caret at the start is a case of its own. The alphabet is
        // ASCII, so units are bytes.
        let cursor = at.map_or(0, |at| at.index(text.len() + 1));
        let Some(found) = trigger(&text, cursor as i64) else {
            return Ok(());
        };
        prop_assert!(found.start < found.end);
        prop_assert_eq!(found.end, cursor);
        // The marker, then the query; a line's command takes the spaces
        // before its slash along.
        let span = text[found.start..found.end].trim_start();
        prop_assert_eq!(&span[1..], found.query.as_str());
    }

    /// Starring a model stars or unstars it alone.
    #[test]
    fn starring_toggles_one_model(
        toggles in prop::collection::vec(
            (pick(&["codex", "claude"]), pick(&["gpt-a", "gpt-b", "opus"])),
            0..12,
        ),
    ) {
        let mut favorites = json!([]);
        let mut expected = HashSet::new();
        for (instance, model) in toggles {
            favorites = toggle_favorite(&favorites, instance, model);
            let key = format!("{instance}\n{model}");
            if !expected.remove(&key) {
                expected.insert(key);
            }
            prop_assert_eq!(&model_prefs(&favorites, &Value::Null).favorites, &expected);
            prop_assert_eq!(favorites.as_array().map(Vec::len), Some(expected.len()));
        }
    }

    /// The shown permissions are always one the provider offers.
    #[test]
    fn the_shown_permissions_are_one_the_provider_offers(
        supported in prop::collection::vec(
            pick(&["approval-required", "auto-accept-edits", "auto", "full-access"]),
            0..5,
        ),
        saved in pick(&["approval-required", "auto-accept-edits", "auto", "full-access"]),
    ) {
        let mut instance = Instance::default();
        for mode in supported {
            if !instance.runtime_modes.iter().any(|m| m == mode) {
                instance.runtime_modes.push(mode.to_owned());
            }
        }
        let shown = shown_runtime_mode(Some(&instance), saved);
        // Every mode is offered when the provider names none.
        prop_assert!(instance.runtime_modes.is_empty() || instance.runtime_modes.contains(&shown));
        if instance.runtime_modes.is_empty() || instance.runtime_modes.iter().any(|m| m == saved) {
            prop_assert_eq!(shown, saved);
        } else if instance.runtime_modes.iter().any(|m| m == "approval-required") {
            prop_assert_eq!(shown, "approval-required");
        }
    }

    /// With no ready provider, its stand-in names setup only when one can be
    /// set up.
    #[test]
    fn the_no_provider_stand_in_names_setup_only_when_one_can_be_set_up(
        flags in prop::collection::vec(
            (any::<bool>(), any::<bool>(), any::<bool>(), any::<bool>()),
            0..5,
        ),
    ) {
        let mut ready = false;
        let mut set_up = false;
        let mut list = Vec::new();
        for (enabled, available, is_ready, can_set_up) in flags {
            let instance = Instance {
                enabled,
                available,
                status: if is_ready { "ready" } else { "error" }.into(),
                can_set_up,
                ..Instance::default()
            };
            ready = ready || instance.ready();
            set_up = set_up || can_set_up;
            list.push(instance);
        }
        let label = no_provider_stand_in(&list);
        if ready || list.is_empty() {
            prop_assert_eq!(label, "");
        } else {
            prop_assert_eq!(label, if set_up { "open-provider-settings" } else { "no-provider-available" });
        }
    }

    /// A fallback account's slug is exact, or a built-in's alias, never a
    /// custom model's alias.
    #[test]
    fn fallback_slugs_stay_exact_for_custom_models(custom in any::<bool>(), exact in any::<bool>()) {
        let instance = Instance {
            models: vec![json!({
                "slug": "gpt-5.4", "name": "GPT-5.4", "isCustom": custom, "aliases": ["5.4"],
            })],
            ..Instance::default()
        };
        let slug = fallback_model_slug(&instance, if exact { "gpt-5.4" } else { "5.4" });
        if exact {
            prop_assert_eq!(slug, "gpt-5.4");
        } else {
            prop_assert_eq!(slug, if custom { "" } else { "gpt-5.4" });
        }
        prop_assert_eq!(fallback_model_slug(&instance, "other"), "");
    }

    /// Rich text draws the draft inside each line, and typed underscores
    /// (snake_case, _private_) are never drawn italic.
    #[test]
    fn rich_text_stays_inside_each_line(text in composer_text()) {
        let drawn = spans(&text, None, "");
        for span in drawn {
            prop_assert!(span.range.start < span.range.end);
            // Ranges count bytes; the alphabet is ASCII.
            let line_end = text[span.range.start..]
                .find('\n')
                .map_or(text.len(), |at| span.range.start + at);
            prop_assert!(span.range.end <= line_end, "{:?} in {:?}", span.range, text);
        }
    }

    #[test]
    fn underscores_never_italicise(
        typed in prop::collection::vec(prop::sample::select(vec!['_', '_', 'a', 'b', ' ', '\n']), 0..16),
    ) {
        let typed: String = typed.into_iter().collect();
        for span in spans(&typed, None, "") {
            prop_assert!(!span.italic, "{:?} in {:?}", span.range, typed);
        }
    }
}

fn limits_windows() -> Value {
    json!({"checkedAt": "2026-01-01T00:00:00.000Z",
           "windows": [{"label": "5-hour", "usedPercent": 40}]})
}

fn limits_failed() -> Value {
    json!({"windows": [], "unavailable": {"reason": "probeFailed"}})
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(128))]

    /// /usage-limits lists each account of the driver once, and its summary
    /// names the one or counts them.
    #[test]
    fn usage_limits_count_each_account_once(
        // Per instance: its driver, email, and limits (none, read, failed).
        instances in prop::collection::vec(
            (pick(&["codex", "claudeAgent"]), pick(&["", "sam@example.com", "ada@example.com"]), 0u8..3),
            1..4,
        ),
        hub in prop::collection::vec(
            (pick(&["codex", "claudeAgent"]), pick(&["", "sam@example.com", "ada@example.com"])),
            0..4,
        ),
    ) {
        let mut providers = Vec::new();
        let mut signed_in = HashSet::new();
        let mut native = 0;
        for (i, (driver, email, read)) in instances.iter().enumerate() {
            let driver = if i == 0 { "codex" } else { driver };
            let mut provider = json!({
                "instanceId": format!("{driver}{i}"), "driver": driver, "enabled": true,
                "auth": {"email": email},
            });
            if *read > 0 {
                provider["usageLimits"] = if *read == 1 { limits_windows() } else { limits_failed() };
            }
            if driver == "codex" && *read > 0 {
                native += 1;
                if *read == 1 && !email.is_empty() {
                    signed_in.insert(*email);
                }
            }
            providers.push(provider);
        }
        let mut from_hub = 0;
        let mut accounts = Vec::new();
        for (i, (driver, email)) in hub.iter().enumerate() {
            accounts.push(json!({
                "id": if email.is_empty() { format!("account-{i}") } else { (*email).to_owned() },
                "driver": driver, "email": email, "usageLimits": limits_windows(),
            }));
            if *driver == "codex" && !signed_in.contains(email) {
                from_hub += 1;
            }
        }
        let sources = vec![json!({"id": "hub", "label": "Hub", "accounts": accounts})];

        let report = usage_limits_report("codex0", &providers, &sources);
        let listed = report["accounts"].as_array().cloned().unwrap_or_default();
        prop_assert_eq!(listed.len(), native + from_hub);
        let summary = &report["summary"];
        match listed.len() {
            1 => prop_assert_eq!(summary, &listed[0]),
            0 => prop_assert_eq!(summary["label"].as_str(), Some("")),
            n => {
                let label = format!("{n} accounts");
                prop_assert_eq!(summary["label"].as_str(), Some(label.as_str()));
            }
        }
        // The hub is named apart from the account, so scrambling one leaves
        // the other.
        let hub_listed = listed.iter().filter(|a| a["source"] == "Hub").count();
        prop_assert_eq!(hub_listed, from_hub);
        for account in &listed {
            // Either windows or the reason there are none.
            let no_windows = account["windows"].as_array().is_some_and(Vec::is_empty);
            let no_notice = account["notice"].as_str() == Some("");
            prop_assert!(no_windows != no_notice);
            prop_assert_eq!(
                account["sensitive"].as_bool(),
                Some(account["label"].as_str().is_some_and(|l| l.contains('@'))),
            );
        }
    }

    /// Stepping the effort lands on a level the model lists, one along, and
    /// back undoes it.
    #[test]
    fn effort_steps_around_the_models_levels(
        listed in prop::collection::vec(any::<bool>(), 5),
        injects in any::<bool>(),
        defaults in prop::collection::vec(any::<bool>(), 5),
        current in pick(&["low", "high", "ultrathink", "default"]),
        up in any::<bool>(),
    ) {
        let pool = ["low", "medium", "high", "xhigh", "ultrathink"];
        let mut options = Vec::new();
        let mut levels: Vec<&str> = Vec::new();
        for (i, id) in pool.iter().enumerate() {
            if !listed[i] {
                continue;
            }
            options.push(json!({"id": id, "label": id, "isDefault": defaults[i]}));
            if !(injects && *id == "ultrathink") {
                levels.push(id);
            }
        }
        let mut descriptor = obj(json!({
            "id": "effort", "type": "select", "options": options, "currentValue": current,
        }));
        if injects {
            descriptor.insert("promptInjectedValues".into(), json!(["ultrathink"]));
        }
        let direction = if up { 1 } else { -1 };
        prop_assert_eq!(stepped_choice(&descriptor, 0), None);

        let stepped = stepped_choice(&descriptor, direction);
        if levels.len() < 2 {
            prop_assert_eq!(stepped, None);
            return Ok(());
        }
        let stepped = stepped.expect("a level");
        prop_assert!(levels.contains(&stepped.as_str()));
        let n = levels.len() as i64;
        // Ultrathink, the prompt's, sits above the top: up wraps to the
        // lowest, down comes to the highest.
        if injects && current == "ultrathink" {
            let end = if up { levels[0] } else { levels[levels.len() - 1] };
            prop_assert_eq!(stepped.as_str(), end);
        }
        if let Some(at) = levels.iter().position(|l| *l == current) {
            let to = levels.iter().position(|l| *l == stepped).expect("listed") as i64;
            prop_assert_eq!(to, (at as i64 + direction).rem_euclid(n));
            // From a listed level, the other way comes back.
            descriptor.insert("currentValue".into(), json!(stepped));
            let back = stepped_choice(&descriptor, -direction);
            prop_assert_eq!(back.as_deref(), Some(current));
        }
    }

    /// Bars are one per ordinary level, filled to the current one; named
    /// levels keep their names.
    #[test]
    fn effort_bars_count_the_ordinary_levels(
        listed in prop::collection::vec(any::<bool>(), 8),
        descriptor_id in pick(&["effort", "reasoningEffort", "contextWindow", "thought_level"]),
        marked in any::<bool>(),
        current_at in 0usize..8,
    ) {
        let pool = ["off", "low", "medium", "high", "xhigh", "max", "ultracode", "ultrathink"];
        let ids: Vec<&str> = pool.iter().zip(&listed).filter(|(_, l)| **l).map(|(id, _)| *id).collect();
        let options: Vec<Value> = ids
            .iter()
            .map(|id| json!({"id": id, "label": id.to_uppercase()}))
            .collect();
        // An agent's own id is the effort once the agent marks it as
        // reasoning.
        let mut descriptor = obj(json!({
            "id": descriptor_id, "type": "select", "options": options,
            "promptInjectedValues": ["ultrathink"],
        }));
        if marked {
            descriptor.insert("role".into(), json!("reasoning"));
        }
        let reasoning = marked || descriptor_id == "effort" || descriptor_id == "reasoningEffort";
        let current = pool[current_at];
        let bars = effort_bars(&descriptor, current);

        let named = |id: &str| matches!(id, "max" | "ultracode" | "ultrathink");
        let levels: Vec<&str> = ids.iter().copied().filter(|id| !named(id)).collect();
        if !reasoning || levels.len() < 2 || (!levels.contains(&current) && !named(current)) {
            prop_assert_eq!(bars, None);
            return Ok(());
        }
        let bars = bars.expect("bars");
        let starts_at_off = levels[0] == "off";
        let count = levels.len() - usize::from(starts_at_off);
        prop_assert_eq!(bars["count"].as_u64(), Some(count as u64));
        if let Some(at) = levels.iter().position(|l| *l == current) {
            let filled = at + usize::from(!starts_at_off);
            prop_assert_eq!(bars["filled"].as_u64(), Some(filled as u64));
            prop_assert_eq!(bars["special"].as_str(), Some(""));
        } else {
            // Max, Ultracode and Ultrathink: every bar, and their name.
            prop_assert_eq!(bars["filled"].as_u64(), Some(count as u64));
            let name = if ids.contains(&current) { current.to_uppercase() } else { current.to_owned() };
            prop_assert_eq!(bars["special"].as_str(), Some(name.as_str()));
        }
    }

    /// A pick matches the thread only on its account, model and options, in
    /// any order, fast mode off as unset.
    #[test]
    fn a_pick_matches_the_thread_that_runs_it(
        pick_of in selection(),
        thread_of in selection(),
    ) {
        let (pick, picked) = pick_of;
        let (thread, runs) = thread_of;
        let without_fast_off = |mut by_id: HashMap<String, Value>| {
            if by_id.get("fastMode") == Some(&json!(false)) {
                by_id.remove("fastMode");
            }
            by_id
        };
        let same = pick["instanceId"] == thread["instanceId"]
            && pick["model"] == thread["model"]
            && without_fast_off(picked) == without_fast_off(runs);
        let (pick, thread) = (obj(pick), obj(thread));
        prop_assert_eq!(pick_matches_thread(&pick, &thread), same);
        prop_assert_eq!(pick_matches_thread(&thread, &pick), same);
        prop_assert!(pick_matches_thread(&pick, &pick));
    }

    /// The effort is the first reasoning select, else the first select, and
    /// never a switch.
    #[test]
    fn the_effort_is_the_marked_reasoning_select(
        picked in prop::collection::vec((0usize..5, any::<bool>()), 0..6),
    ) {
        let pool = ["mode", "contextWindow", "effort", "thought_level", "fastMode"];
        let descriptors: Vec<Value> = picked
            .iter()
            .map(|(at, marked)| {
                let id = pool[*at];
                let mut descriptor = json!({
                    "id": id, "type": if id == "fastMode" { "boolean" } else { "select" },
                });
                if id == "thought_level" && *marked {
                    descriptor["role"] = json!("reasoning");
                }
                descriptor
            })
            .collect();
        let is_select = |d: &Value| d["type"] == "select";
        let is_reasoning = |d: &Value| is_select(d) && (d["id"] == "effort" || d["role"] == "reasoning");
        let expected = descriptors
            .iter()
            .position(is_reasoning)
            .or_else(|| descriptors.iter().position(is_select));
        prop_assert_eq!(effort_index(&descriptors), expected);
    }
}

/// One value per option id, so a selection reads as a map, in either order.
fn selection() -> impl Strategy<Value = (Value, HashMap<String, Value>)> {
    let pool = [
        ("effort", json!("low")),
        ("effort", json!("high")),
        ("fastMode", json!(true)),
        ("fastMode", json!(false)),
        ("contextWindow", json!("1m")),
    ];
    (
        pick(&["codex", "claudeAgent"]),
        pick(&["gpt-5", "claude-opus"]),
        prop::collection::vec(any::<bool>(), pool.len()),
        any::<bool>(),
    )
        .prop_map(move |(instance, model, taken, reverse)| {
            let mut by_id = HashMap::new();
            let mut chosen = Vec::new();
            for (i, (id, value)) in pool.iter().enumerate() {
                if by_id.contains_key(*id) || !taken[i] {
                    continue;
                }
                by_id.insert((*id).to_owned(), value.clone());
                chosen.push(json!({"id": id, "value": value}));
            }
            if reverse {
                chosen.reverse();
            }
            (
                json!({"instanceId": instance, "model": model, "options": chosen}),
                by_id,
            )
        })
}
