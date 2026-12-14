//! The right panel's floating device and its stage, in any order
//! (mobile-qt's tst_RightPanelProp `floatingDevice` and `stage` machines,
//! its `stageLaws` unknown-tab law, and tst_RightPanelRegression, ported).
//! Every tab is docked in exactly one place, the panel or the stage; the
//! active tab is a panel tab; the panel shows its active tab when open; the
//! stage keeps its layout, its panes and its focus in range; a floating
//! device is a panel tab with the panel closed. A restart brings the stage
//! back as it was.
//!
//! Browser tabs (`browser:<tab>`, listed by the MC while the in-app browser
//! is supported) are not driven here: whether the browser is supported is a
//! process-wide switch, which would change every other test of this binary.
//! `a_stage_restored_drops_the_tabs_it_does_not_know` holds their rule at
//! the stage, and the controller's own keeping of them is left to a client
//! run with the browser (see the PR).

use std::path::Path;

use hal_c2_shell::Launch;
use hal_c2_shell::controllers::panel::RightPanel;
use hal_c2_shell::controllers::panel::panel_stage::{LAYOUTS, PanelStage, pane_count};
use hal_c2_shell::json::Json;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;

const DEVICES: [&str; 2] = ["device:h:phone", "device:h:tablet"];
const KINDS: [&str; 3] = ["diff", "files", "agents"];
const ZONES: [&str; 5] = ["center", "left", "right", "top", "bottom"];

fn launch(dir: &Path) -> Launch {
    Launch {
        state_dir: Some(dir.to_owned()),
        mc_origin: Some("http://127.0.0.1:1".into()),
        ..Launch::default()
    }
}

fn hub_in(dir: &Path) -> Hub {
    let hub = Hub::with(launch(dir));
    hub.mc.set_ready(&hub.engine, true);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
        "environment": {"environmentId": "env-1", "label": "Here", "capabilities": {}}}],
        "rows": [
            ["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}],
            ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "T1"}],
        ]}),
    );
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    hub
}

fn panel(hub: &Hub) -> Json {
    hub.published("panel")
}

fn ids(list: &Json) -> Vec<String> {
    list.as_array()
        .unwrap()
        .iter()
        .map(|t| t["id"].as_str().unwrap().to_owned())
        .collect()
}

fn staged(p: &Json) -> Vec<String> {
    ids(&p["stage"]["tabs"])
}

fn panes(p: &Json) -> Vec<String> {
    p["stage"]["panes"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_owned())
        .collect()
}

fn focused_tab(p: &Json) -> String {
    let n = p["stage"]["focusedPane"].as_i64().unwrap() as usize;
    panes(p).get(n).cloned().unwrap_or_default()
}

fn open_device(hub: &Hub, id: &str) {
    hub.dispatch("rightPanel.add", json!({"kind": "device"}));
    hub.with_controller::<RightPanel, _>(|p, e| p.open_device(e, id, false));
}

#[derive(Clone, Debug)]
enum Op {
    Add(usize),
    OpenDevice(usize),
    Show(usize),
    Close(usize),
    Toggle,
    MoveToStage(usize, i32, usize),
    MoveToPanel(usize),
    SetLayout(usize),
    FocusPane(i32),
    ToggleFocus,
    OpenInCentre(usize),
    Dismiss,
    ChatWidth(i32),
    Float(usize),
    Unfloat,
    Restart,
}

const UNIVERSE: [&str; 5] = [
    "diff",
    "files",
    "agents",
    "device:h:phone",
    "device:h:tablet",
];

fn op() -> impl Strategy<Value = Op> {
    let tab = 0..UNIVERSE.len();
    prop_oneof![
        3 => (0..KINDS.len()).prop_map(Op::Add),
        2 => (0..DEVICES.len()).prop_map(Op::OpenDevice),
        2 => tab.clone().prop_map(Op::Show),
        2 => tab.clone().prop_map(Op::Close),
        1 => Just(Op::Toggle),
        4 => (tab.clone(), -1..4i32, 0..ZONES.len()).prop_map(|(t, p, z)| Op::MoveToStage(t, p, z)),
        2 => tab.clone().prop_map(Op::MoveToPanel),
        2 => (0..LAYOUTS.len()).prop_map(Op::SetLayout),
        2 => (-1..5i32).prop_map(Op::FocusPane),
        1 => Just(Op::ToggleFocus),
        1 => tab.clone().prop_map(Op::OpenInCentre),
        1 => Just(Op::Dismiss),
        1 => (-50..900i32).prop_map(Op::ChatWidth),
        2 => tab.prop_map(Op::Float),
        1 => Just(Op::Unfloat),
        1 => Just(Op::Restart),
    ]
}

/// What every panel holds to.
fn check(p: &Json) -> Result<(), TestCaseError> {
    let tabs = ids(&p["tabs"]);
    let stage = staged(p);
    let active = p["activeId"].as_str().unwrap();
    for t in p["tabs"].as_array().unwrap() {
        let id = t["id"].as_str().unwrap();
        let on_stage = stage.iter().any(|s| s == id);
        prop_assert_eq!(
            t["dock"] == "stage",
            on_stage,
            "{} is docked in one place: {}",
            id,
            p
        );
    }
    for id in &stage {
        prop_assert!(tabs.contains(id), "a staged tab is a tab: {}", p);
    }
    if !active.is_empty() {
        prop_assert!(
            tabs.contains(&active.to_owned()) && !stage.iter().any(|s| s == active),
            "the active tab is a panel tab: {}",
            p
        );
    }
    if p["isOpen"] == true {
        prop_assert!(!active.is_empty(), "an open panel has an active tab: {}", p);
    }
    // What shows: the stage's panes (the focused first), and the panel.
    let mut shown: Vec<String> = Vec::new();
    let pane_list = panes(p);
    let focus = p["stage"]["focusedPane"].as_i64().unwrap();
    if let Some(f) = pane_list.get(focus as usize).filter(|s| !s.is_empty()) {
        shown.push(f.clone());
    }
    for (n, id) in pane_list.iter().enumerate() {
        if n as i64 != focus && !id.is_empty() {
            shown.push(id.clone());
        }
    }
    if p["isOpen"] == true {
        shown.push(active.to_owned());
    }
    let reported: Vec<String> = p["shownTabs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_owned())
        .collect();
    prop_assert_eq!(reported, shown, "what shows: {}", p);
    // The stage.
    let layout = p["stage"]["layout"].as_str().unwrap();
    prop_assert!(LAYOUTS.contains(&layout), "a known layout: {}", p);
    prop_assert_eq!(
        pane_list.len(),
        pane_count(layout),
        "a pane per cell: {}",
        p
    );
    prop_assert!(
        (0..pane_list.len() as i64).contains(&focus),
        "the focused pane is a pane: {}",
        p
    );
    let mut in_panes: Vec<String> = pane_list
        .iter()
        .filter(|s| !s.is_empty())
        .cloned()
        .collect();
    in_panes.sort();
    let mut distinct = in_panes.clone();
    distinct.dedup();
    prop_assert_eq!(&in_panes, &distinct, "a tab in one pane: {}", p);
    for id in &in_panes {
        prop_assert!(stage.contains(id), "a pane shows a staged tab: {}", p);
    }
    let mut stage_sorted = stage.clone();
    stage_sorted.sort();
    stage_sorted.dedup();
    prop_assert_eq!(stage_sorted.len(), stage.len(), "no tab twice: {}", p);
    if stage.is_empty() {
        prop_assert_eq!(layout, "single");
        prop_assert!(
            p["stage"]["focus"] == false,
            "an empty stage is not focused"
        );
        prop_assert_eq!(pane_list, vec![String::new()]);
    } else {
        prop_assert!(!in_panes.is_empty(), "a stage shows a tab: {}", p);
    }
    // A floating device is a panel tab with the panel closed.
    if let Some(f) = p["floatingDevice"].as_str() {
        prop_assert!(
            p["isOpen"] == false,
            "the panel is closed while floating: {}",
            p
        );
        prop_assert!(
            tabs.contains(&f.to_owned()),
            "a floating tab is a tab: {}",
            p
        );
        prop_assert!(
            !stage.contains(&f.to_owned()),
            "floating is off the stage: {}",
            p
        );
    }
    Ok(())
}

fn apply(hub: &Hub, op: &Op) -> Result<(), TestCaseError> {
    let before = panel(hub);
    let has = |id: &str| ids(&before["tabs"]).iter().any(|t| t == id);
    match op {
        Op::Add(k) => hub.dispatch("rightPanel.add", json!({"kind": KINDS[*k]})),
        Op::OpenDevice(d) => open_device(hub, DEVICES[*d]),
        Op::Show(t) => {
            let id = UNIVERSE[*t];
            hub.dispatch("rightPanel.activate", json!({"id": id}));
            let after = panel(hub);
            prop_assert!(
                after["shownTabs"].as_array().unwrap().contains(&json!(id)),
                "{} shows where it is docked: {}",
                id,
                after
            );
        }
        Op::Close(t) => {
            hub.dispatch("rightPanel.close", json!({"id": UNIVERSE[*t]}));
            prop_assert!(!has_in(&panel(hub), UNIVERSE[*t]));
        }
        Op::Toggle => hub.dispatch("rightPanel.toggle", json!({})),
        Op::MoveToStage(t, pane, z) => {
            let id = UNIVERSE[*t];
            hub.dispatch(
                "rightPanel.dock",
                json!({"id": id, "dock": "stage", "pane": pane, "zone": ZONES[*z]}),
            );
            let after = panel(hub);
            if has(id) {
                prop_assert!(
                    staged(&after).contains(&id.to_owned()),
                    "{} staged: {}",
                    id,
                    after
                );
                prop_assert!(
                    panes(&after).contains(&id.to_owned()),
                    "a staged tab is in a pane: {}",
                    after
                );
            }
        }
        Op::MoveToPanel(t) => {
            let id = UNIVERSE[*t];
            hub.dispatch("rightPanel.dock", json!({"id": id, "dock": "panel"}));
            let after = panel(hub);
            prop_assert!(!staged(&after).contains(&id.to_owned()));
            prop_assert_eq!(ids(&after["tabs"]), ids(&before["tabs"]));
            if staged(&before).contains(&id.to_owned()) {
                prop_assert!(after["isOpen"] == true, "{}", after);
                prop_assert_eq!(after["activeId"].as_str(), Some(id));
            } else {
                prop_assert_eq!(&after["stage"], &before["stage"]);
            }
        }
        Op::SetLayout(l) => {
            let kept = focused_tab(&before);
            hub.dispatch("stage.layout", json!({"layout": LAYOUTS[*l]}));
            let after = panel(hub);
            if !kept.is_empty() && !staged(&before).is_empty() {
                prop_assert_eq!(
                    focused_tab(&after),
                    kept,
                    "the layout keeps the focus: {}",
                    after
                );
            }
        }
        Op::FocusPane(n) => {
            hub.dispatch("stage.focusPane", json!({"pane": n}));
            prop_assert_eq!(panes(&panel(hub)), panes(&before));
        }
        Op::ToggleFocus => {
            hub.dispatch("stage.toggleFocus", json!({}));
            let after = panel(hub);
            prop_assert_eq!(
                after["stage"]["focus"] == true,
                !staged(&before).is_empty() && before["stage"]["focus"] != true,
                "{}",
                after
            );
        }
        Op::OpenInCentre(t) => {
            let id = UNIVERSE[*t];
            hub.dispatch(
                "rightPanel.dock",
                json!({"id": id, "dock": "stage", "focus": true}),
            );
            let after = panel(hub);
            if has(id) {
                prop_assert!(staged(&after).contains(&id.to_owned()));
                prop_assert!(after["stage"]["focus"] == true, "{}", after);
            }
        }
        Op::Dismiss => {
            hub.dispatch("stage.dismiss", json!({}));
            let after = panel(hub);
            prop_assert!(staged(&after).is_empty(), "{}", after);
            prop_assert_eq!(&after["stage"]["chatWidth"], &before["stage"]["chatWidth"]);
        }
        Op::ChatWidth(w) => {
            hub.dispatch("stage.resize", json!({"width": w}));
            let after = panel(hub);
            if !staged(&before).is_empty()
                || before["stage"]["chatWidth"] != after["stage"]["chatWidth"]
            {
                prop_assert_eq!(
                    after["stage"]["chatWidth"].as_i64(),
                    Some((*w).max(0) as i64)
                );
            }
        }
        Op::Float(t) => {
            let id = UNIVERSE[*t];
            if DEVICES.contains(&id) {
                hub.with_controller::<RightPanel, _>(|p, e| p.float_device(e, id));
                let after = panel(hub);
                if has(id) {
                    prop_assert_eq!(after["floatingDevice"].as_str(), Some(id), "{}", after);
                    prop_assert!(after["isOpen"] == false);
                }
            }
        }
        Op::Unfloat => {
            let was = before["floatingDevice"].as_str().map(str::to_owned);
            hub.dispatch("rightPanel.unfloat", json!({}));
            let after = panel(hub);
            prop_assert!(after["floatingDevice"].is_null(), "{}", after);
            if let Some(id) = was {
                prop_assert!(
                    after["shownTabs"].as_array().unwrap().contains(&json!(id)),
                    "an unfloated device shows: {}",
                    after
                );
            }
        }
        Op::Restart => unreachable!("a restart replaces the hub"),
    }
    Ok(())
}

fn has_in(p: &Json, id: &str) -> bool {
    ids(&p["tabs"]).iter().any(|t| t == id)
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    /// Any moves between the panel, the stage and the float keep every tab
    /// docked once and the stage normal, and a restart brings the stage back.
    #[test]
    fn the_panel_and_its_stage_keep_their_laws(ops in proptest::collection::vec(op(), 1..40)) {
        let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let mut hub = Some(hub_in(dir.path()));
        for op in &ops {
            if let Op::Restart = op {
                let before = panel(hub.as_ref().unwrap());
                // The old hub is gone before the new one reads what it kept.
                drop(hub.take());
                let next = hub_in(dir.path());
                let after = panel(&next);
                prop_assert_eq!(&after["stage"], &before["stage"], "the stage comes back");
                let mut was = ids(&before["tabs"]);
                let mut is = ids(&after["tabs"]);
                was.sort();
                is.sort();
                prop_assert_eq!(is, was, "the tabs come back");
                hub = Some(next);
            } else {
                apply(hub.as_ref().unwrap(), op)?;
            }
            check(&panel(hub.as_ref().unwrap()))?;
        }
    }

    /// A stage restored keeps the tabs the app still knows, and no others:
    /// the stage less the unknown tabs.
    #[test]
    fn a_stage_restored_drops_the_tabs_it_does_not_know(
        moves in proptest::collection::vec((0..6usize, 0..4usize), 0..12),
        gone in proptest::collection::vec(0..6usize, 0..4),
    ) {
        const TABS: [&str; 6] = ["diff", "files", "agents", "browser:tab-1", "browser:tab-2", "device:h:phone"];
        let mut stage = PanelStage::default();
        for (t, cell) in &moves {
            if stage.tabs.iter().any(|x| x == TABS[*t]) {
                stage.place(TABS[*t], *cell as i32 - 1, ZONES[*cell % ZONES.len()]);
            } else {
                stage.add(TABS[*t], *cell as i32 - 1, ZONES[*cell % ZONES.len()]);
            }
        }
        let unknown: Vec<&str> = gone.iter().map(|g| TABS[*g]).collect();
        let restored = PanelStage::from_json(&stage.to_json(), |id| !unknown.contains(&id));
        let mut expected = stage.clone();
        for id in &unknown {
            expected.remove(id);
        }
        prop_assert_eq!(&restored.tabs, &expected.tabs);
        // Every tab known, it comes back as it was saved.
        let mut focused = stage.clone();
        focused.focus = !focused.tabs.is_empty() && moves.len() % 2 == 0;
        prop_assert_eq!(PanelStage::from_json(&focused.to_json(), |_| true), focused);
        prop_assert_eq!(restored.shown().len() <= stage.shown().len(), true);
    }
}

/// Dismissing a stage whose focused pane is empty opened no tab and left the
/// panel closed on nothing.
#[test]
fn dismissing_the_stage_from_an_empty_pane_opens_a_tab() {
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let hub = hub_in(dir.path());
    hub.dispatch("rightPanel.add", json!({"kind": "files"}));
    hub.dispatch("rightPanel.add", json!({"kind": "diff"}));
    hub.dispatch("rightPanel.activate", json!({"id": "diff"}));
    hub.dispatch("rightPanel.dock", json!({"id": "diff", "dock": "stage"}));
    hub.dispatch("stage.layout", json!({"layout": "columns"}));
    // The second pane has nothing in it, and the focus is there.
    hub.dispatch("stage.focusPane", json!({"pane": 1}));
    assert_eq!(focused_tab(&panel(&hub)), "");
    hub.dispatch("stage.dismiss", json!({}));
    let p = panel(&hub);
    assert!(staged(&p).is_empty(), "{p}");
    assert_eq!(p["isOpen"], true, "{p}");
    assert_eq!(p["activeId"], "diff", "{p}");
    assert_eq!(p["shownTabs"], json!(["diff"]), "{p}");
}

/// A stage tab with the focus came back from a restart as it was.
#[test]
fn a_staged_tab_with_the_focus_comes_back() {
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    {
        let hub = hub_in(dir.path());
        hub.dispatch("rightPanel.add", json!({"kind": "diff"}));
        hub.dispatch(
            "rightPanel.dock",
            json!({"id": "diff", "dock": "stage", "focus": true}),
        );
        let p = panel(&hub);
        assert_eq!(staged(&p), ["diff"]);
        assert_eq!(p["stage"]["focus"], true);
    }
    let hub = hub_in(dir.path());
    let p = panel(&hub);
    assert_eq!(staged(&p), ["diff"], "{p}");
    assert_eq!(p["stage"]["focus"], true, "{p}");
    assert_eq!(focused_tab(&p), "diff", "{p}");
    assert_eq!(p["isOpen"], false, "{p}");
    assert!(has_in(&p, "diff"));
}
