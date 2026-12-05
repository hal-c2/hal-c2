//! `mermaid` as a state machine over what reaches it (port of mobile-qt's
//! tst_MermaidProp): a diagram shown (by any block, in any window, as often
//! as it is laid out), the MC's answer, the call failing because the MC is
//! away, the MC coming back, and the user asking again. A diagram is drawn
//! once, not over and over, per theme and source; while it is asked for it
//! says so, and once answered it shows the answer; only one that failed is
//! asked for again. A second property holds a screen with more diagrams
//! than are kept: a diagram on screen is asked for once.

use std::collections::{BTreeMap, HashMap};

use hal_c2_shell::controllers::mermaid::Mermaid;
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::failure;

const SOURCES: [&str; 3] = [
    "flowchart LR\n  A --> B",
    "sequenceDiagram\n  A->>B: hi",
    "flowchart LR\n  A[open --> B",
];
const THEMES: [&str; 2] = ["light", "dark"];

fn key_of(source: &str, theme: &str) -> String {
    format!("{theme}\n{source}")
}

fn split(key: &str) -> (&str, &str) {
    let (theme, source) = key.split_once('\n').unwrap();
    (source, theme)
}

#[derive(Clone, Copy, Debug)]
enum Outcome {
    Drawn,
    Unsupported,
    Invalid,
    Failed,
    Away,
}

fn status_of(outcome: Outcome) -> &'static str {
    match outcome {
        Outcome::Drawn => "drawn",
        Outcome::Unsupported => "unsupported",
        Outcome::Invalid => "invalid",
        Outcome::Failed | Outcome::Away => "failed",
    }
}

fn outcome() -> impl Strategy<Value = Outcome> {
    prop_oneof![
        Just(Outcome::Drawn),
        Just(Outcome::Unsupported),
        Just(Outcome::Invalid),
        Just(Outcome::Failed),
        Just(Outcome::Away),
    ]
}

#[derive(Clone, Debug)]
enum Op {
    /// A block shows the diagram: laid out, scrolled back, or drawn in
    /// another window.
    Show(usize, usize),
    /// The MC answers one of the calls out (by position in them).
    Answer(usize, Outcome),
    /// The user asks for a diagram that could not be drawn again.
    Retry(usize, usize),
    /// The MC is back: what failed is asked for again, nothing else.
    Reconnect,
}

fn op() -> impl Strategy<Value = Op> {
    prop_oneof![
        2 => (0..SOURCES.len(), 0..THEMES.len()).prop_map(|(s, t)| Op::Show(s, t)),
        2 => (any::<usize>(), outcome()).prop_map(|(at, o)| Op::Answer(at, o)),
        1 => (0..SOURCES.len(), 0..THEMES.len()).prop_map(|(s, t)| Op::Retry(s, t)),
        1 => Just(Op::Reconnect),
    ]
}

#[derive(Clone, Debug, Default)]
struct Model {
    /// key → what it shows: "drawing" while asked for, else the answer's status.
    shown: BTreeMap<String, String>,
    asked: usize,
}

impl Model {
    fn with(&self, status: &str) -> Vec<String> {
        self.shown
            .iter()
            .filter(|(_, shown)| shown.as_str() == status)
            .map(|(key, _)| key.clone())
            .collect()
    }
}

fn hub() -> Hub {
    let hub = Hub::new();
    hub.with_controller::<Mermaid, _>(|_, _| ());
    hub
}

/// The calls to the MC's renderer: (index in its calls, key, payload).
fn renders(hub: &Hub) -> Vec<(usize, String, Json)> {
    hub.mc
        .calls
        .borrow()
        .iter()
        .enumerate()
        .filter(|(_, (_, method, _))| method == "mermaid.render")
        .map(|(i, (_, _, payload))| {
            let key = key_of(
                payload["source"].as_str().unwrap(),
                payload["theme"].as_str().unwrap(),
            );
            (i, key, payload.clone())
        })
        .collect()
}

/// The calls not answered yet.
fn out(hub: &Hub) -> Vec<(usize, String, Json)> {
    renders(hub)
        .into_iter()
        .filter(|(i, _, _)| hub.mc.is_pending(*i))
        .collect()
}

fn read(hub: &Hub, key: &str) -> Json {
    let (source, theme) = split(key);
    hub.with_controller::<Mermaid, _>(|m, _| m.diagram(source, theme))
}

fn revision(hub: &Hub) -> i32 {
    hub.with_controller::<Mermaid, _>(|m, _| m.revision())
}

fn drawn() -> Json {
    json!({"status": "drawn", "kind": "flowchart",
           "svg": "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"5\"/>",
           "width": 10, "height": 5})
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    #[test]
    fn a_diagram_is_asked_for_once_per_theme_and_source_and_again_only_after_it_failed(
        ops in proptest::collection::vec(op(), 1..40)
    ) {
        let hub = hub();
        let mut model = Model::default();
        let check = |model: &Model| -> Result<(), TestCaseError> {
            hub.advance(0);
            prop_assert_eq!(renders(&hub).len(), model.asked);
            let calls = out(&hub);
            prop_assert_eq!(calls.len(), model.with("drawing").len());
            for (key, status) in &model.shown {
                let shown = read(&hub, key);
                prop_assert_eq!(shown["status"].as_str(), Some(status.as_str()));
                prop_assert_eq!(
                    calls.iter().any(|(_, asked, _)| asked == key),
                    status == "drawing"
                );
            }
            for (_, _, payload) in &calls {
                prop_assert_eq!(&payload["format"], "svg");
            }
            Ok(())
        };
        for op in ops {
            match op {
                Op::Show(source, theme) => {
                    let key = key_of(SOURCES[source], THEMES[theme]);
                    if !model.shown.contains_key(&key) {
                        model.shown.insert(key.clone(), "drawing".into());
                        model.asked += 1;
                    }
                    let status = read(&hub, &key)["status"].as_str().map(str::to_owned);
                    prop_assert_eq!(status.as_deref(), Some(model.shown[&key].as_str()));
                }
                Op::Answer(at, outcome) => {
                    let pending = model.with("drawing");
                    if pending.is_empty() {
                        continue;
                    }
                    let key = pending[at % pending.len()].clone();
                    model.shown.insert(key.clone(), status_of(outcome).into());
                    let (index, _, _) = out(&hub)
                        .into_iter()
                        .find(|(_, asked, _)| *asked == key)
                        .expect("a call is out for it");
                    let before = revision(&hub);
                    let result = match outcome {
                        Outcome::Drawn => Ok(drawn()),
                        Outcome::Unsupported | Outcome::Invalid | Outcome::Failed => Ok(json!({
                            "status": status_of(outcome), "kind": Json::Null,
                            "reason": "no", "line": 2})),
                        Outcome::Away => Err(failure("disconnected")),
                    };
                    hub.mc.reply(&hub.engine, index, result);
                    hub.advance(0);
                    // Every answer is seen.
                    prop_assert!(revision(&hub) > before);
                    let shown = read(&hub, &key);
                    if matches!(outcome, Outcome::Drawn) {
                        prop_assert!(shown["url"]
                            .as_str()
                            .is_some_and(|url| url.starts_with("data:image/svg+xml;base64,")));
                        prop_assert_eq!(shown["width"].as_f64(), Some(10.0));
                    } else {
                        prop_assert!(shown["reason"].as_str().is_some_and(|r| !r.is_empty()));
                    }
                }
                Op::Retry(source, theme) => {
                    let key = key_of(SOURCES[source], THEMES[theme]);
                    if model.shown.get(&key).map(String::as_str) == Some("failed") {
                        model.shown.insert(key, "drawing".into());
                        model.asked += 1;
                    }
                    let (source, theme) = (SOURCES[source], THEMES[theme]);
                    hub.with_controller::<Mermaid, _>(|m, engine| m.retry(engine, source, theme));
                }
                Op::Reconnect => {
                    for key in model.with("failed") {
                        model.shown.insert(key, "drawing".into());
                        model.asked += 1;
                    }
                    hub.mc.set_ready(&hub.engine, true);
                }
            }
            check(&model)?;
        }
    }

    /// More diagrams on screen than are kept, every block reading its own
    /// again whenever `revision` changes as a QML binding does: blocks come
    /// and go, and the MC answers in any order.
    #[test]
    fn a_diagram_on_screen_is_asked_for_once_however_many_more_are_shown_than_are_kept(
        steps in proptest::collection::vec((0u8..3, 0usize..8), 0..40)
    ) {
        let hub = hub();
        hub.with_controller::<Mermaid, _>(|m, _| m.set_kept(2));
        let mut shown: Vec<String> = Vec::new();
        // Calls per key since its block came.
        let mut asked_for: HashMap<String, usize> = HashMap::new();
        let mut counted = 0;
        let mut last_revision = revision(&hub);
        for (what, which) in steps {
            let key = key_of(
                &format!("flowchart LR\n  A --> N{}", which / 2),
                THEMES[which % 2],
            );
            match what {
                0 if !shown.contains(&key) => {
                    asked_for.remove(&key);
                    shown.push(key.clone());
                    read(&hub, &key);
                }
                1 => shown.retain(|on| *on != key),
                2 => {
                    let calls = out(&hub);
                    if !calls.is_empty() {
                        let (index, _, _) = calls[which % calls.len()].clone();
                        hub.mc.reply(&hub.engine, index, Ok(drawn()));
                    }
                }
                _ => {}
            }
            hub.advance(0);
            // Blocks read again when the revision changes, as bindings do.
            while revision(&hub) != last_revision {
                last_revision = revision(&hub);
                for on in &shown {
                    read(&hub, on);
                }
                hub.advance(0);
            }
            let all = renders(&hub);
            for (_, asked, _) in &all[counted..] {
                *asked_for.entry(asked.clone()).or_default() += 1;
            }
            counted = all.len();
            let calls = out(&hub);
            for on in &shown {
                prop_assert!(asked_for.get(on).copied().unwrap_or(0) <= 1, "{on} asked twice");
                // Drawn, or being drawn with its call out.
                let status = read(&hub, on)["status"].as_str().map(str::to_owned);
                let status = status.unwrap();
                prop_assert!(
                    status == "drawn"
                        || (status == "drawing" && calls.iter().any(|(_, asked, _)| asked == on)),
                    "{on} is {status}"
                );
            }
        }
    }
}
