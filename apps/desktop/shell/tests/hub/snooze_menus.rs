//! Snoozing from a thread's menus (ThreadMenu, the sidebar's snooze menu;
//! features/threads/snooze.feature): a choice is the wake time the menu
//! showed, whatever another device does to the options while it is open,
//! and a time that has passed by the click is not sent.

use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::json::Json;
use hal_c2_shell::sidebar_model::parse_iso;
use proptest::prelude::*;
use serde_json::json;

use crate::Hub;
use crate::page::toasts;

/// The wall clock: 2026-09-21T14:13:20Z.
const NOW_MS: f64 = 1_790_000_000_000.0;
const MINUTE_MS: f64 = 60_000.0;
const READ: &str = "hal-c2.readSettings";
const IN_TWO_HOURS: &str = "snooze:after:120";
const PASSED: &str = "That snooze time has passed";

/// Threads t1 and t2 on env-1, which snoozes, with the options "In 1 hour"
/// and "In 2 hours".
fn hub() -> Hub {
    let hub = Hub::clustered();
    hub.engine.set_wall_clock_origin(Some(NOW_MS));
    hub.mc.set_ready(&hub.engine, true);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Here",
                            "capabilities": {"threadSnooze": true}}}],
        "rows": [
            ["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}],
            ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "T1"}],
            ["a", "t2", "thread", {"id": "t2", "projectId": "p1", "title": "T2"}],
        ]}),
    );
    options(&hub, 1, &[60, 120]);
    hub
}

/// The environment's options become spans of `minutes`, as a save on
/// another device brings them: the MC pushes the settings, and the shell
/// reads them at `version`.
fn options(hub: &Hub, version: i64, minutes: &[u32]) {
    let list: Vec<Json> = minutes
        .iter()
        .map(|m| json!({"kind": "after", "minutes": m}))
        .collect();
    let settings = json!({"snoozeOptions": list});
    hub.mc.frame_where(
        &hub.engine,
        |shape| shape.get("type").and_then(Json::as_str) == Some("config"),
        json!({"t": "config.settings", "settings": settings}),
    );
    while let Some(index) = hub.mc.pending(READ) {
        hub.mc.reply(
            &hub.engine,
            index,
            Ok(json!({"settings": settings, "version": version})),
        );
    }
    assert_eq!(
        Settings::of(&hub.engine).value("snoozeOptions"),
        Some(Json::Array(list))
    );
}

/// The menus a snooze is chosen in.
#[derive(Clone, Copy, Debug)]
enum Menu {
    /// t1's menu.
    Thread,
    /// The menu of t1 and t2, selected.
    Selection,
    /// The sidebar row's snooze button for t1.
    Sidebar,
}

impl Menu {
    fn open(self, hub: &Hub) {
        let at = json!({"key": "env-1:t1", "x": 1.0, "y": 2.0});
        match self {
            Menu::Thread => hub.dispatch("thread.menu", at),
            Menu::Selection => {
                for key in ["env-1:t1", "env-1:t2"] {
                    hub.dispatch("thread.select.toggle", json!({"key": key}));
                }
                hub.dispatch("thread.menu", at);
            }
            Menu::Sidebar => hub.dispatch("thread.snoozeMenu", at),
        }
    }

    fn threads(self) -> Vec<String> {
        match self {
            Menu::Selection => vec!["t1".into(), "t2".into()],
            Menu::Thread | Menu::Sidebar => vec!["t1".into()],
        }
    }
}

/// The snooze times the menu open now offers, by id (without "Custom…").
fn offered(hub: &Hub) -> Vec<String> {
    let menu = hub.published("menu");
    let items = menu["items"].as_array().expect("a menu");
    let items = match items.iter().find(|item| item["id"] == "snooze") {
        Some(submenu) => submenu["children"].as_array().unwrap(),
        None => items,
    };
    items
        .iter()
        .filter_map(|item| item["id"].as_str())
        .filter(|id| id.starts_with("snooze:after:"))
        .map(str::to_owned)
        .collect()
}

fn choose(hub: &Hub, id: &str) {
    let request = hub.published("menu")["requestId"].clone();
    hub.dispatch("menu.select", json!({"requestId": request, "id": id}));
}

/// Each snooze sent: the thread, and its wake time in ms.
fn snoozed(hub: &Hub) -> Vec<(String, i64)> {
    let mut sent: Vec<(String, i64)> = hub
        .mc
        .calls
        .borrow()
        .iter()
        .filter(|(_, m, p)| m == "orchestration.dispatchCommand" && p["type"] == "thread.snooze")
        .map(|(e, _, p)| {
            assert_eq!(e, "env-1");
            let until = p["snoozedUntil"].as_str().unwrap();
            (
                p["threadId"].as_str().unwrap().to_owned(),
                parse_iso(Some(until)).expect("a wake time"),
            )
        })
        .collect();
    sent.sort();
    sent
}

/// Each of `menu`'s threads, snoozed until `minutes` after NOW_MS.
fn each(menu: Menu, minutes: f64) -> Vec<(String, i64)> {
    let wake = (NOW_MS + minutes * MINUTE_MS) as i64;
    menu.threads().into_iter().map(|t| (t, wake)).collect()
}

fn told_passed(hub: &Hub) -> bool {
    toasts(hub).iter().any(|(title, _)| title == PASSED)
}

/// "In 2 hours" is chosen in `menu` after another device removed it: the
/// time the menu showed is sent.
fn removed_elsewhere(menu: Menu) {
    let hub = hub();
    menu.open(&hub);
    assert!(offered(&hub).contains(&IN_TWO_HOURS.to_owned()));
    options(&hub, 2, &[60]);
    choose(&hub, IN_TWO_HOURS);
    assert_eq!(snoozed(&hub), each(menu, 120.0));
}

/// "In 2 hours" is chosen in `menu` three hours after it opened: nothing is
/// sent, and the user is told.
fn passed(menu: Menu) {
    let hub = hub();
    menu.open(&hub);
    assert!(offered(&hub).contains(&IN_TWO_HOURS.to_owned()));
    hub.engine
        .set_wall_clock_origin(Some(NOW_MS + 180.0 * MINUTE_MS));
    choose(&hub, IN_TWO_HOURS);
    let sent = snoozed(&hub);
    assert!(sent.is_empty(), "{sent:?}");
    let (title, description) = toasts(&hub).last().cloned().expect("a toast");
    assert_eq!(title, PASSED);
    assert!(description.starts_with("In 2 hours"), "{description}");
}

#[test]
fn the_thread_menu_snoozes_until_the_time_it_showed_when_another_device_removed_it() {
    removed_elsewhere(Menu::Thread);
}

#[test]
fn the_selection_menu_snoozes_until_the_time_it_showed_when_another_device_removed_it() {
    removed_elsewhere(Menu::Selection);
}

#[test]
fn the_sidebar_snooze_menu_snoozes_until_the_time_it_showed_when_another_device_removed_it() {
    removed_elsewhere(Menu::Sidebar);
}

#[test]
fn a_time_the_thread_menu_showed_is_not_sent_once_it_has_passed() {
    passed(Menu::Thread);
}

#[test]
fn a_time_the_selection_menu_showed_is_not_sent_once_it_has_passed() {
    passed(Menu::Selection);
}

#[test]
fn a_time_the_sidebar_snooze_menu_showed_is_not_sent_once_it_has_passed() {
    passed(Menu::Sidebar);
}

/// What happens while a menu is open.
#[derive(Clone, Debug)]
enum Change {
    /// Another device saves these spans as the options.
    Options(Vec<u32>),
    /// The clock moves on this many minutes.
    Later(u32),
}

fn change() -> impl Strategy<Value = Change> {
    prop_oneof![
        prop::sample::subsequence(vec![30u32, 60, 120, 180], 1..=4).prop_map(Change::Options),
        (1u32..=240).prop_map(Change::Later),
    ]
}

fn menu() -> impl Strategy<Value = Menu> {
    prop_oneof![
        Just(Menu::Thread),
        Just(Menu::Selection),
        Just(Menu::Sidebar)
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 48, ..ProptestConfig::default() })]

    /// Whatever the options and the clock do while a menu is open, a choice
    /// sends the time the menu showed while it is still ahead, and nothing
    /// (but a toast) once it has passed.
    #[test]
    fn a_snooze_choice_is_the_time_its_menu_showed(
        menu in menu(),
        pick in any::<prop::sample::Index>(),
        changes in prop::collection::vec(change(), 0..5),
    ) {
        let hub = hub();
        menu.open(&hub);
        let shown = offered(&hub);
        prop_assert_eq!(shown.len(), 2, "{:?}", shown);
        let id = pick.get(&shown).clone();
        let minutes: f64 = id.trim_start_matches("snooze:after:").parse().unwrap();
        let (mut later, mut version) = (0.0, 1);
        for change in changes {
            match change {
                Change::Options(spans) => {
                    version += 1;
                    options(&hub, version, &spans);
                }
                Change::Later(by) => {
                    later += f64::from(by);
                    hub.engine.set_wall_clock_origin(Some(NOW_MS + later * MINUTE_MS));
                }
            }
        }
        choose(&hub, &id);
        if minutes > later {
            prop_assert_eq!(snoozed(&hub), each(menu, minutes));
            prop_assert!(!told_passed(&hub));
        } else {
            let sent = snoozed(&hub);
            prop_assert!(sent.is_empty(), "{:?}", sent);
            prop_assert!(told_passed(&hub));
        }
    }
}
