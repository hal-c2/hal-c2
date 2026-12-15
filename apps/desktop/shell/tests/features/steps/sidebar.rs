//! The native sidebar: row actions, its scope and snooze menu, and the
//! sections it shows (features/threads/thread-list.feature,
//! desktop/native-sidebar.feature): desktop-qt's SidebarSteps.cpp. And
//! Sidebar.qml's More menu (navigation/layout.feature), shown as a brick.

use ljos::prelude::Value as Lv;
use serde_json::{Value, json};

use super::add_project::{self, id_at, invoke, is_open, role_text};
use super::desktop_update;
use super::thread_menu::key_of;
use super::turn::pick_answer;
use crate::brick::{self, Brick, Shown};
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::world::World;
use crate::{expect, fail};

fn keyed(key: &str) -> Value {
    json!({ "key": key })
}

fn section_titles(world: &World, section: &str) -> String {
    world.state("sidebar")[section]
        .as_array()
        .into_iter()
        .flatten()
        .map(|row| text(&row["title"]))
        .collect::<Vec<_>>()
        .join(", ")
}

fn choose(world: &mut World, id: Value) -> Outcome {
    let menu = world.state("menu");
    expect!(menu.is_object(), "no menu is open");
    world.dispatch(
        "menu.select",
        json!({"requestId": menu["requestId"], "id": id}),
    )
}

/// The More menu's entries for the app's pages and settings, by object
/// name, with the label each shows.
const MORE_MENU: [(&str, &str); 6] = [
    ("spaceMenuItem", "Space"),
    ("flowsMenuItem", "Flows"),
    ("pullRequestsMenuItem", "Pull requests"),
    ("usageMenuItem", "Usage"),
    ("addProjectMenuItem", "Add project…"),
    ("settingsMenuItem", "Settings…"),
];

const FOOTER: [(&str, &str); 5] = [
    ("footerSettingsButton", "Settings"),
    ("footerPullRequestsButton", "Pull requests"),
    ("footerUsageButton", "Usage"),
    ("spaceButton", "Space"),
    ("flowsButton", "Flows"),
];

/// Shows the sidebar and opens its More menu from its button.
fn open_more_menu(world: &mut World) -> Outcome<Brick> {
    let brick = Brick::new(
        world,
        "import QtQuick\nimport HalC2.Bricks\nSidebar { height: 600 }\n",
        256.0,
        600.0,
    )?;
    world.part::<Shown>().0 = Some(brick);
    brick.click(world, "sidebarMenuButton")?;
    let menu = brick.item(world, "sidebarMenu")?;
    world.wait_for_with(
        |w| brick.flag(w, menu, "opened"),
        |_| "the More menu to open".to_owned(),
    )?;
    Ok(brick)
}

/// Whether the open More menu shows its desktop update entry, once the
/// app's updater has said whether it shows one.
fn more_menu_offers_update(world: &mut World, shown: bool) -> Outcome {
    world.wait_for_with(
        |w| w.state("desktopUpdate")["shown"] == shown,
        |w| format!("the desktop update is {}", show(&w.state("desktopUpdate"))),
    )?;
    world.sync()?;
    let brick = brick::shown(world)?;
    let item = brick.item(world, "checkUpdatesMenuItem")?;
    let visible = brick.flag(world, item, "visible");
    expect!(
        visible == shown,
        "the update entry is {}visible while the update is {}shown",
        if visible { "" } else { "not " },
        if shown { "" } else { "not " }
    );
    if shown {
        let label = text(&world.state("desktopUpdate")["label"]);
        let shows = brick.text_of(world, item, "text");
        expect!(
            shows == label,
            "the update entry says \"{shows}\", not \"{label}\""
        );
    }
    Ok(())
}

pub fn register(steps: &mut Steps) {
    // The user in the shell, naming a thread by key or title.
    for (text_, action) in [
        ("settles", "thread.settle"),
        ("un-settles", "thread.unsettle"),
        ("wakes", "thread.unsnooze"),
        ("dismisses the woke pill on", "thread.wokeDismiss"),
    ] {
        steps.step(&format!("the user {text_} {Q}"), move |world, c, _| {
            let key = key_of(world, &c[0])?;
            world.dispatch(action, keyed(&key))
        });
    }
    steps.step(&format!("the user marks {Q} unread"), |world, c, _| {
        let key = key_of(world, &c[0])?;
        world.dispatch("thread.markUnread", keyed(&key))
    });
    steps.step(
        &format!("the user dispatches {Q} for {Q}"),
        |world, c, _| world.dispatch(&c[0], keyed(&c[1])),
    );
    steps.step(
        &format!("the user scopes the sidebar to {Q}"),
        |world, c, _| {
            let key = world.project_key(&c[0]);
            world.dispatch("sidebar.scope", json!({"projectKey": key}))
        },
    );
    steps.step("the user clears the sidebar's scope", |world, _, _| {
        world.dispatch("sidebar.scope", json!({"projectKey": null}))
    });
    steps.step(
        &format!("the user opens the snooze menu for {Q} at (\\d+), (\\d+)"),
        |world, c, _| {
            let x: f64 = c[1].parse().unwrap_or(0.0);
            let y: f64 = c[2].parse().unwrap_or(0.0);
            world.dispatch("thread.snoozeMenu", json!({"key": c[0], "x": x, "y": y}))
        },
    );
    steps.step(&format!("the user picks {Q}"), |world, c, _| {
        // In the Project settings, the default workspace looked at
        // (settings/project-defaults.feature).
        if at(&world.state("projectSettings"), "open") == &Value::Bool(true) {
            return world.dispatch("projectSettings.workspace", json!({"value": c[0]}));
        }
        world.sync()?; // a menu can open on the MC's answer
        // From an open command palette (a file found by name): its entry of
        // that title or path.
        if is_open(world) {
            for row in 0..add_project::count(world) {
                if id_at(world, row) == c[0] || role_text(world, row, "title") == c[0] {
                    invoke(world, "run", &[Lv::Int(row as i32)])?;
                    return world.sync();
                }
            }
            fail!("the command palette does not list \"{}\"", c[0]);
        }
        // With no menu open, the pick is an answer to the agent's question.
        if !world.state("menu").is_object() {
            return pick_answer(world, &c[0]);
        }
        choose(world, json!(c[0]))
    });
    steps.step("the user dismisses the menu", |world, _, _| {
        choose(world, Value::Null)
    });

    // The sidebar and menu the shell shows.
    steps.step(
        &format!("the sidebar's {Q} section lists {Q}"),
        |world, c, _| {
            world.sync()?;
            let titles = section_titles(world, &c[0]);
            expect!(titles == c[1], "{} lists \"{titles}\"", c[0]);
            Ok(())
        },
    );
    steps.step(
        &format!("the sidebar's {Q} section is empty"),
        |world, c, _| {
            world.sync()?;
            let titles = section_titles(world, &c[0]);
            expect!(titles.is_empty(), "{} lists \"{titles}\"", c[0]);
            Ok(())
        },
    );
    steps.step(&format!("the sidebar is scoped to {Q}"), |world, c, _| {
        let want = world.project_key(&c[0]);
        world.wait_for_with(
            |w| text(at(&w.state("sidebar"), "scopeProjectKey")) == want,
            |w| {
                format!(
                    "the sidebar is scoped to {}",
                    text(at(&w.state("sidebar"), "scopeProjectKey"))
                )
            },
        )
    });
    steps.step("the sidebar is not scoped", |world, _, _| {
        let sidebar = world.state("sidebar");
        let scope = at(&sidebar, "scopeProjectKey");
        expect!(scope.is_null(), "the sidebar is scoped to {}", text(scope));
        Ok(())
    });
    steps.step("a menu opens at (\\d+), (\\d+) with:", |world, c, table| {
        world.sync()?;
        let menu = world.state("menu");
        let (x, y) = (
            at(&menu, "x").as_f64().unwrap_or(-1.0) as i64,
            at(&menu, "y").as_f64().unwrap_or(-1.0) as i64,
        );
        expect!(
            x.to_string() == c[0] && y.to_string() == c[1],
            "the menu is {}",
            show(&menu)
        );
        let mut actual = vec![table[0].clone()];
        for item in at(&menu, "items").as_array().into_iter().flatten() {
            actual.push(vec![text(&item["id"]), text(&item["label"])]);
        }
        expect!(&actual == table, "the menu is {}", show(&menu));
        Ok(())
    });
    steps.step("the menu closes", |world, _, _| {
        let menu = world.state("menu");
        expect!(menu.is_null(), "the menu is {}", show(&menu));
        Ok(())
    });

    // Sidebar.qml's More menu, which took over the footer's buttons (#2467).
    steps.step("the user opens the sidebar's More menu", |world, _, _| {
        open_more_menu(world).map(|_| ())
    });
    steps.step(
        "it offers Space, Flows, Pull requests, Usage, Add project and Settings",
        |world, _, _| {
            let brick = brick::shown(world)?;
            for (name, label) in MORE_MENU {
                let item = brick.item(world, name)?;
                let visible = brick.flag(world, item, "visible");
                let shows = brick.text_of(world, item, "text");
                expect!(
                    visible && shows == label,
                    "{name} shows \"{shows}\" (visible {visible}), not \"{label}\""
                );
            }
            Ok(())
        },
    );
    steps.step(
        "the More menu offers the desktop update while one is shown",
        |world, _, _| {
            // A packaged Linux app shows the desktop update; one on Windows
            // does not.
            more_menu_offers_update(world, true)?;
            desktop_update::restart_on(world, "windows")?;
            open_more_menu(world)?;
            more_menu_offers_update(world, false)
        },
    );
    // The footer's buttons, off macOS. On macOS the More menu alone holds
    // them, so these steps find the footer hidden there.
    steps.step("the user looks at the sidebar's footer", |world, _, _| {
        let brick = Brick::new(
            world,
            "import QtQuick\nimport HalC2.Bricks\nSidebar { height: 600 }\n",
            256.0,
            600.0,
        )?;
        world.part::<Shown>().0 = Some(brick);
        Ok(())
    });
    steps.step(
        "its footer offers Settings, Pull requests, Usage, Space and Flows",
        |world, _, _| {
            let brick = brick::shown(world)?;
            let off_mac = cfg!(not(target_os = "macos"));
            let footer = brick.item(world, "sidebarFooterRow")?;
            let shown = brick.flag(world, footer, "visible");
            expect!(shown == off_mac, "the sidebar's footer is shown: {shown}");
            for (name, label) in FOOTER {
                let button = brick.item(world, name)?;
                let shown = brick.flag(world, button, "visible");
                let named = brick.text_of(world, button, "toolTip");
                expect!(
                    shown == off_mac && named == label,
                    "{name} reads \"{named}\" (visible {shown}), not \"{label}\""
                );
            }
            Ok(())
        },
    );
    steps.step(
        "the footer's Settings button opens settings",
        |world, _, _| {
            if cfg!(target_os = "macos") {
                return Ok(());
            }
            let brick = brick::shown(world)?;
            brick.click(world, "footerSettingsButton")?;
            world.wait_for_with(
                |w| at(&w.state("route"), "kind") == "settings",
                |w| format!("the route is {}", show(&w.state("route"))),
            )
        },
    );
}
