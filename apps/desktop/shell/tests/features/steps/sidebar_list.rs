//! The thread list as the window draws it: its shelves folding, what an
//! empty list says, the scope menu's entries, project icons, what a screen
//! reader hears, and where the list stands as threads settle and open
//! (threads/sidebar-list.feature).

use chrono::Duration;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::palette::Palette;
use hal_c2_shell::controllers::sidebar::Sidebar;
use hal_c2_shell::controllers::{navigation, threads};
use ljos::ObjectId;
use ljos::prelude::Value as QmlValue;
use serde_json::{Value, json};

use super::files_identity::add_favicon;
use super::legacy_tree::{titles as tree_titles, tree_project, write_device};
use super::project::add_project;
use super::qt_scenarios::{focus_list, row_of, show_sidebar};
use super::stream::iso;
use super::thread_list::{
    RowItem, first_project, list_rows, number, put_thread, row_top, set_state, title_id, titles_of,
    wait_for_section, word_of,
};
use super::thread_menu::{key_of, project_thread_commands, update_row, view};
use super::thread_search::{found, search};
use super::thread_working::{advance, end_run, put, running, section_of_title};
use crate::brick::{Brick, Shown, shown};
use crate::harness::{Failure, Outcome, Q, Steps, show, text};
use crate::surface;
use crate::world::World;
use crate::{expect, fail};

/// What the scenario remembers between its steps.
#[derive(Default)]
struct Scene {
    /// The settled threads the shelf held before it folded.
    settled: Vec<String>,
    settled_count: String,
    /// The thread the scenario opened.
    opened: String,
    project_order: Vec<String>,
    /// The width of a row's title at rest.
    title_width: f64,
    /// What a screen reader is given of the list, in order: role and name.
    heard: Vec<(String, String, Vec<String>)>,
    tree_order: Vec<String>,
}

fn scene(world: &mut World) -> &mut Scene {
    world.part::<Scene>()
}

/// The sidebar the scenario already looks at, or a new one.
fn sidebar(world: &mut World) -> Outcome<Brick> {
    if world.part::<Shown>().0.is_some() {
        world.sync()?;
        return shown(world);
    }
    show_sidebar(world)
}

/// The header row of the shelf `section`, as Sidebar.qml's rows have it.
fn header(world: &World, brick: &Brick, section: &str) -> Outcome<(usize, Value)> {
    let row_key = format!("header:{section}");
    let rows = list_rows(brick, world);
    match rows.iter().position(|r| text(&r["rowKey"]) == row_key) {
        Some(at) => Ok((at, rows[at].clone())),
        None => fail!("the thread list has no {section} section"),
    }
}

/// The titles listed under the shelf `section`, whether drawn yet or not.
fn shelved(world: &World, brick: &Brick, section: &str) -> Vec<String> {
    list_rows(brick, world)
        .iter()
        .filter(|row| text(&row["section"]) == section)
        .map(|row| text(&row["item"]["title"]))
        .collect()
}

/// Scrolls to the shelf's header, as the wheel would, and returns it.
fn header_item(world: &mut World, brick: Brick, section: &str) -> Outcome<ObjectId> {
    let (index, _) = header(world, &brick, section)?;
    let list = brick.item(world, "list")?;
    // ListView.Contain
    let _ = world.engine().invoke_by_name(
        list,
        "positionViewAtIndex",
        &[QmlValue::Int(index as i32), QmlValue::Int(4)],
    );
    world.pump()?;
    let name = format!("header:{section}");
    world.wait_for(&format!("the {section} header to be drawn"), |w| {
        brick.find_visible(w, &name).is_ok_and(|i| i.is_some())
    })?;
    match brick.find_visible(world, &name)? {
        Some(item) => Ok(item),
        None => fail!("the {section} header is not drawn"),
    }
}

/// Folds or opens the shelf with a click on its header.
fn fold(world: &mut World, brick: Brick, section: &str, open: bool) -> Outcome {
    let (_, row) = header(world, &brick, section)?;
    if row["open"] == json!(open) {
        return Ok(());
    }
    let item = header_item(world, brick, section)?;
    let (x, y) = brick.at(world, item, 0.5, 0.5)?;
    world.click_at(x, y)?;
    world.sync()?;
    let (_, row) = header(world, &brick, section)?;
    expect!(
        row["open"] == json!(open),
        "the {section} header is {}",
        show(&row)
    );
    Ok(())
}

/// Settled threads for a scenario that only says there are some.
fn some_settled(world: &mut World) -> Outcome {
    if !titles_of(world, "settled").is_empty() {
        return Ok(());
    }
    settle_many(world, 2)
}

/// "Settled 1" to "Settled `count`", each a minute longer settled.
fn settle_many(world: &mut World, count: i64) -> Outcome {
    for index in 1..=count {
        let at = iso(world.now() - Duration::minutes(index));
        let project = first_project(world);
        put_thread(
            world,
            &format!("t-settled-{index}"),
            json!({"projectId": project, "title": format!("Settled {index}"),
                   "settledOverride": "settled", "settledAt": at}),
        )?;
    }
    world.sync()
}

/// An active thread of the first project, `minutes` old.
fn active(world: &mut World, title: &str, minutes: i64) -> Outcome<String> {
    let project = first_project(world);
    active_in(world, title, &project, minutes)
}

fn active_in(world: &mut World, title: &str, project: &str, minutes: i64) -> Outcome<String> {
    let at = iso(world.now() - Duration::minutes(minutes));
    put_thread(
        world,
        &title_id(title),
        json!({"projectId": project, "title": title, "createdAt": at,
               "latestUserMessageAt": at, "latestUserAuthoredMessageAt": at}),
    )?;
    world.sync()?;
    key_of(world, title)
}

/// Waits until the list has the row for `key` wholly in view.
fn in_view(world: &mut World, brick: Brick, key: &str) -> Outcome {
    world.wait_for_with(
        |w| row_top(&brick, w, key).is_ok_and(|top| top >= 0.0),
        |w| {
            format!(
                "{key} to be in view; the list has {}",
                list_rows(&brick, w)
                    .iter()
                    .map(|r| text(&r["rowKey"]))
                    .collect::<Vec<_>>()
                    .join(", ")
            )
        },
    )
}

/// The MC starts over with what is on it now and the app with it, as a
/// thread or project that was never there leaves no trace.
fn start_over(world: &mut World) -> Outcome {
    world.restart()?;
    world.connect()?;
    world.wait_for("the shell to start", |w| w.active())
}

/// Adding a project is under way: the folder dialog of a machine whose
/// folders this one shares, or the palette's own search for one.
fn choosing_a_project(world: &World, brick: &Brick) -> Outcome<bool> {
    let dialog = brick.item(world, "addProjectDialog")?;
    Ok(brick.flag(world, dialog, "visible") || super::add_project::is_open(world))
}

fn wait_to_choose(world: &mut World) -> Outcome {
    let brick = shown(world)?;
    world.wait_for("a project to be chosen", |w| {
        choosing_a_project(w, &brick).unwrap_or(false)
    })
}

/// An entry of the scope menu, its item kept to look closer at.
struct Entry {
    item: ObjectId,
    name: String,
    detail: String,
}

/// The entries of the open scope menu.
fn entries(world: &mut World) -> Outcome<Vec<Entry>> {
    let brick = shown(world)?;
    let menu = brick.item(world, "scopeMenu")?;
    expect!(
        brick.flag(world, menu, "visible"),
        "the scope menu is closed"
    );
    let count = match brick.read(world, menu, "count") {
        QmlValue::Int(n) => n,
        QmlValue::Real(n) => n as i32,
        _ => 0,
    };
    let mut entries = Vec::new();
    for i in 0..count {
        let item = world
            .engine()
            .invoke_by_name(menu, "itemAt", &[QmlValue::Int(i)])
            .map_err(|e| Failure(format!("itemAt: {e:?}")))?;
        if let QmlValue::Object(item) = item {
            entries.push(Entry {
                item,
                name: brick.text_of(world, item, "text"),
                detail: brick.text_of(world, item, "detail"),
            });
        }
    }
    Ok(entries)
}

fn listing(entries: &[Entry]) -> String {
    entries
        .iter()
        .map(|e| format!("\"{}\" ({})", e.name, e.detail))
        .collect::<Vec<_>>()
        .join(", ")
}

fn entry(world: &mut World, name: &str) -> Outcome<Entry> {
    let mut all = entries(world)?;
    match all.iter().position(|e| e.name == name) {
        Some(at) => Ok(all.swap_remove(at)),
        None => fail!("the scope menu lists {}", listing(&all)),
    }
}

/// What the ProjectIcon `icon` draws: its image's address or its letter.
fn mark(world: &World, brick: &Brick, icon: ObjectId) -> Outcome<String> {
    let kind = brick.text_of(world, icon, "kind");
    if kind == "image" {
        let Some(image) = brick.find_in(world, icon, "projectIconImage")? else {
            fail!("the icon has no image");
        };
        return Ok(format!("image {}", brick.text_of(world, image, "source")));
    }
    let Some(letter) = brick.find_in(world, icon, "projectIconMonogramText")? else {
        fail!("the icon has no initial");
    };
    expect!(
        brick.flag(world, letter, "visible"),
        "the initial is not drawn"
    );
    Ok(format!("{kind} {}", brick.text_of(world, letter, "text")))
}

/// Gives the project a favicon in its folder and tells the shell of it.
fn give_icon(world: &mut World, project: &str) -> Outcome {
    let root = format!("/work/{project}");
    add_favicon(&mut world.mc, &root);
    add_project(world, project, project, &root)?;
    // A project's icon is read again when its row changes.
    let mut row = world.mc.projects[project].clone();
    row["repositoryIdentity"] =
        json!({"canonicalKey": format!("github.com/acme/{project}"), "rootPath": root});
    world.mc.projects.insert(project.to_owned(), row.clone());
    world.mc.send_row_of(project, &row, "project");
    world.sync()?;
    let key = format!("{}:{project}", world.mc.environment_id);
    world.wait_for_with(
        |w| w.state("projectIcons")[&key]["kind"] == "image",
        |w| format!("an icon for {key}: {}", show(&w.state("projectIcons"))),
    )
}

/// What a screen reader is given of the shown sidebar.
fn listen(world: &mut World) -> Outcome {
    let brick = shown(world)?;
    let Some(root) = brick.root(world) else {
        fail!("the thread list did not load");
    };
    let heard = world
        .accessible_nodes(root)?
        .into_iter()
        .map(|node| (format!("{:?}", node.role), node.name.clone(), node.states))
        .collect();
    scene(world).heard = heard;
    Ok(())
}

/// The rows a screen reader heard, by title.
fn heard_rows(world: &mut World) -> Vec<(String, Vec<String>)> {
    scene(world)
        .heard
        .iter()
        .filter(|(role, _, _)| role.to_lowercase().contains("listitem"))
        .map(|(_, name, states)| (name.clone(), states.clone()))
        .collect()
}

pub fn register(steps: &mut Steps) {
    // Shelves.
    steps.step(
        "the settled section is (expanded|collapsed)",
        |world, c, _| {
            some_settled(world)?;
            let brick = sidebar(world)?;
            let titles = titles_of(world, "settled");
            scene(world).settled = titles;
            fold(world, brick, "settled", c[0] == "expanded")?;
            let head = header_item(world, brick, "settled")?;
            let count = brick
                .find_in(world, head, "headerCount")?
                .map(|i| brick.text_of(world, i, "text"));
            scene(world).settled_count = count.unwrap_or_default();
            Ok(())
        },
    );
    steps.step(
        "the user (collapses|expands) the settled section",
        |world, c, _| {
            let brick = shown(world)?;
            let open = c[0] == "expands";
            let (_, row) = header(world, &brick, "settled")?;
            expect!(
                row["open"] == json!(!open),
                "the section is {} already",
                if open { "expanded" } else { "collapsed" }
            );
            fold(world, brick, "settled", open)
        },
    );
    steps.step("its threads are hidden", |world, _, _| {
        let brick = shown(world)?;
        let listed = shelved(world, &brick, "settled");
        expect!(listed.is_empty(), "the section lists {}", listed.join(", "));
        for title in scene(world).settled.clone() {
            expect!(!brick.shows(world, &title)?, "\"{title}\" is drawn");
        }
        Ok(())
    });
    steps.step(
        "the section shows how many threads it holds",
        |world, _, _| {
            let brick = shown(world)?;
            let head = header_item(world, brick, "settled")?;
            let held = scene(world).settled.len();
            let Some(count) = brick.visible_in(world, head, "headerCount")? else {
                fail!("the section shows no count");
            };
            let read = brick.text_of(world, count, "text");
            expect!(
                held > 0 && read == held.to_string(),
                "it reads \"{read}\" over {held} threads"
            );
            Ok(())
        },
    );
    steps.step("its threads are shown again", |world, _, _| {
        let brick = shown(world)?;
        let settled = scene(world).settled.clone();
        for title in &settled {
            let key = key_of(world, title)?;
            in_view(world, brick, &key)?;
        }
        let listed = shelved(world, &brick, "settled");
        expect!(
            !settled.is_empty() && listed == settled,
            "the section lists {}",
            listed.join(", ")
        );
        Ok(())
    });
    steps.step("the user is viewing a settled thread", |world, _, _| {
        some_settled(world)?;
        let title = titles_of(world, "settled").remove(0);
        let key = key_of(world, &title)?;
        scene(world).opened = key.clone();
        view(world, &key)
    });
    steps.step(
        "the open thread is still listed under the settled section",
        |world, _, _| {
            let brick = shown(world)?;
            let key = scene(world).opened.clone();
            let (at, row) = header(world, &brick, "settled")?;
            expect!(row["open"] == json!(false), "the section is expanded");
            let under: Vec<String> = list_rows(&brick, world)[at + 1..]
                .iter()
                .map(|r| text(&r["rowKey"]))
                .collect();
            expect!(
                titles_of(world, "settled").len() > 1 && under == [key.clone()],
                "under the header are {}",
                under.join(", ")
            );
            in_view(world, brick, &key)
        },
    );
    steps.step(
        &format!("the user is viewing {Q} and {Q} is active"),
        |world, c, _| {
            project_thread_commands(world);
            // A third thread, to switch to once the second has settled.
            active(world, "Write docs", 30)?;
            active(world, &c[1], 20)?;
            let key = active(world, &c[0], 10)?;
            view(world, &key)
        },
    );
    steps.step(&format!("{Q} leaves the active threads"), |world, c, _| {
        wait_for_section(world, &c[0], "settled")?;
        let brick = shown(world)?;
        let listed = shelved(world, &brick, "active");
        expect!(
            !listed.is_empty() && !listed.contains(&c[0]),
            "the active threads are {}",
            listed.join(", ")
        );
        Ok(())
    });
    steps.step(
        "the collapsed settled section counts one more thread",
        |world, _, _| {
            let brick = shown(world)?;
            let (_, row) = header(world, &brick, "settled")?;
            let head = header_item(world, brick, "settled")?;
            let Some(count) = brick.visible_in(world, head, "headerCount")? else {
                fail!("the section shows no count");
            };
            let before: usize = scene(world).settled_count.parse().unwrap_or(0);
            let read = brick.text_of(world, count, "text");
            expect!(
                before > 0 && row["open"] == json!(false) && read == (before + 1).to_string(),
                "it counted {before} and now reads \"{read}\""
            );
            Ok(())
        },
    );
    steps.step(
        "the user can still open and switch threads from the list",
        |world, _, _| {
            let brick = shown(world)?;
            let keys: Vec<String> = list_rows(&brick, world)
                .iter()
                .filter(|r| text(&r["section"]) == "active")
                .map(|r| text(&r["rowKey"]))
                .collect();
            expect!(keys.len() >= 2, "the active rows are {}", keys.join(", "));
            // With the pointer.
            let row = row_of(world, brick, &keys[1])?;
            let (x, y) = brick.at(world, row, 0.4, 0.5)?;
            world.click_at(x, y)?;
            let second = keys[1].clone();
            world.wait_for("the clicked thread to open", move |w| {
                threads::active(w.engine()) == second
            })?;
            // And with the keyboard.
            focus_list(world, brick)?;
            brick.press(world, "up")?;
            brick.press(world, "enter")?;
            let first = keys[0].clone();
            world.wait_for("the thread above to open", move |w| {
                threads::active(w.engine()) == first
            })
        },
    );
    steps.step(
        "there are (\\d+) settled threads and the settled section is expanded",
        |world, c, _| {
            settle_many(world, c[0].parse().unwrap_or(0))?;
            let brick = sidebar(world)?;
            fold(world, brick, "settled", true)
        },
    );
    steps.step(
        "the user opens the (\\d+)th settled thread from a link",
        |world, c, _| {
            let nth: usize = c[0].parse().unwrap_or(1);
            let Some(title) = titles_of(world, "settled").get(nth - 1).cloned() else {
                fail!("there is no settled thread {nth}");
            };
            let key = key_of(world, &title)?;
            let brick = shown(world)?;
            expect!(
                row_top(&brick, world, &key)? < 0.0,
                "\"{title}\" is in view already"
            );
            scene(world).opened = key.clone();
            surface::open_link(world, &navigation::thread_link(&key))
        },
    );
    steps.step(
        "the settled section lists that thread without the user asking for more",
        |world, _, _| {
            let brick = shown(world)?;
            let key = scene(world).opened.clone();
            in_view(world, brick, &key)?;
            expect!(
                world.actions_of("sidebar.more").is_empty(),
                "the list asked for more"
            );
            Ok(())
        },
    );
    steps.step(
        "more settled threads than the sidebar lists",
        |world, _, _| {
            settle_many(world, 60)?;
            sidebar(world)?;
            let listed = titles_of(world, "settled").len();
            expect!(listed < 60, "the sidebar lists all {listed}");
            Ok(())
        },
    );
    steps.step(
        "the user opens a settled thread past the listed ones from search",
        |world, _, _| {
            let title = "Settled 57";
            expect!(
                !titles_of(world, "settled").contains(&title.to_owned()),
                "\"{title}\" is listed already"
            );
            let key = key_of(world, title)?;
            search(world, title)?;
            let hits = found(world);
            expect!(
                hits.first().is_some_and(|hit| hit == title),
                "search finds {}",
                hits.join(", ")
            );
            world.with::<Palette, _>(|p, engine| p.run_highlighted(engine))?;
            scene(world).opened = key.clone();
            world.wait_for("the found thread to open", move |w| {
                threads::active(w.engine()) == key
            })
        },
    );
    steps.step(
        "the sidebar has a row for it and scrolls it into view",
        |world, _, _| {
            let brick = shown(world)?;
            let key = scene(world).opened.clone();
            in_view(world, brick, &key)
        },
    );
    steps.step("a folded Settled section still shows it", |world, _, _| {
        let brick = shown(world)?;
        let key = scene(world).opened.clone();
        fold(world, brick, "settled", false)?;
        let listed = shelved(world, &brick, "settled");
        expect!(
            listed.len() == 1,
            "the folded section lists {}",
            listed.join(", ")
        );
        in_view(world, brick, &key)
    });
    steps.step(
        &format!("threads {Q} and {Q} settled at the same moment"),
        |world, c, _| {
            let at = iso(world.now() - Duration::hours(1));
            let project = first_project(world);
            for id in [&c[0], &c[1]] {
                put_thread(
                    world,
                    id,
                    json!({"projectId": project, "title": id,
                           "settledOverride": "settled", "settledAt": at}),
                )?;
            }
            Ok(())
        },
    );
    steps.step("the settled shelf is shown", |world, _, _| {
        sidebar(world)?;
        Ok(())
    });
    steps.step(
        &format!("{Q} is listed before {Q} whatever order the MC sent them in"),
        |world, c, _| {
            let brick = shown(world)?;
            let expected = vec![c[0].clone(), c[1].clone()];
            let listed = shelved(world, &brick, "settled");
            expect!(listed == expected, "first, {}", listed.join(", "));
            for order in [[&c[0], &c[1]], [&c[1], &c[0]]] {
                for id in order {
                    let row = world.mc.threads[id].clone();
                    world.mc.send_row(id, &row);
                }
                world.sync()?;
                let listed = shelved(world, &brick, "settled");
                expect!(
                    listed == expected,
                    "sent {} then {}, the shelf lists {}",
                    order[0],
                    order[1],
                    listed.join(", ")
                );
            }
            Ok(())
        },
    );
    steps.step(&format!("{Q} is snoozed until next week"), |world, c, _| {
        active(world, &c[0], 60)?;
        let until = iso(world.now() + Duration::days(7));
        let since = iso(world.now() - Duration::hours(2));
        update_row(world, &title_id(&c[0]), |row| {
            row.insert("snoozedUntil".into(), json!(until));
            row.insert("snoozedAt".into(), json!(since));
        })
    });
    steps.step("the user looks at the snoozed section", |world, _, _| {
        let brick = sidebar(world)?;
        fold(world, brick, "snoozed", true)
    });

    // Empty lists and adding a project.
    steps.step("the environment has no projects", |world, _, _| {
        world.mc.projects.clear();
        world.mc.threads.clear();
        start_over(world)?;
        sidebar(world).map(|_| ())
    });
    steps.step("no project has threads", |world, _, _| {
        expect!(!world.mc.projects.is_empty(), "there are no projects");
        if !world.mc.threads.is_empty() {
            world.mc.threads.clear();
            start_over(world)?;
        }
        sidebar(world).map(|_| ())
    });
    steps.step(&format!("{Q} has no threads"), |world, c, _| {
        let threads: Vec<String> = world
            .mc
            .threads
            .values()
            .filter(|row| text(&row["projectId"]) == c[0])
            .map(|row| text(&row["title"]))
            .collect();
        expect!(threads.is_empty(), "it has {}", threads.join(", "));
        sidebar(world).map(|_| ())
    });
    steps.step("Tab passes over the thread list", |world, _, _| {
        let brick = shown(world)?;
        let list = brick.item(world, "list")?;
        let Some(root) = brick.root(world) else {
            fail!("the thread list did not load");
        };
        let add_project = brick.find(world, "emptyAddProject")?;
        let mut reached: Vec<String> = Vec::new();
        for _ in 0..16 {
            brick.press(world, "tab")?;
            world.pump()?;
            // The list is a focus scope: it also reads active while its own
            // "Add project" button has the keyboard.
            let on_button = match add_project {
                Some(button) => brick.flag(world, button, "activeFocus"),
                None => false,
            };
            expect!(
                on_button || !brick.flag(world, list, "activeFocus"),
                "Tab stopped on the empty list after {}",
                reached.join(", ")
            );
            let focused = world
                .accessible_nodes(root)?
                .into_iter()
                .find(|node| node.focused)
                .map(|node| node.name.clone())
                .unwrap_or_default();
            if !focused.is_empty() && !reached.contains(&focused) {
                reached.push(focused);
            }
        }
        // It went past the list: controls above it and below it had it.
        expect!(
            reached.iter().any(|n| n == "Add project") && reached.iter().any(|n| n == "Settings"),
            "Tab reached {}",
            reached.join(", ")
        );
        Ok(())
    });
    steps.step(
        "the user adds a project from the thread list",
        |world, _, _| {
            let brick = sidebar(world)?;
            expect!(
                !choosing_a_project(world, &brick)?,
                "a project is being chosen already"
            );
            brick.click(world, "addProject")?;
            world.sync()
        },
    );
    steps.step("the user can choose a project to add", |world, _, _| {
        wait_to_choose(world)
    });
    steps.step("the user can add a project from the list", |world, _, _| {
        let brick = shown(world)?;
        expect!(
            !choosing_a_project(world, &brick)?,
            "a project is being chosen already"
        );
        brick.click(world, "emptyAddProject")?;
        world.sync()?;
        wait_to_choose(world)
    });

    // Project icons and the scope menu.
    steps.step(
        &format!("the projects {Q} and {Q} have icons"),
        |world, c, _| {
            for project in [&c[0], &c[1]] {
                give_icon(world, project)?;
            }
            Ok(())
        },
    );
    steps.step(
        "the user looks at the thread list with every project in scope",
        |world, _, _| {
            let projects: Vec<String> = world.mc.projects.keys().cloned().collect();
            for project in projects {
                active_in(world, &format!("{project} card"), &project, 5)?;
                let at = iso(world.now() - Duration::minutes(5));
                put_thread(
                    world,
                    &format!("t-{project}-slim"),
                    json!({"projectId": project, "title": format!("{project} slim"),
                           "settledOverride": "settled", "settledAt": at}),
                )?;
            }
            world.dispatch("sidebar.scope", json!({"projectKey": null}))?;
            sidebar(world)?;
            Ok(())
        },
    );
    steps.step(
        "each slim and card row shows the icon of its project",
        |world, _, _| {
            let brick = shown(world)?;
            let mut seen = Vec::new();
            for row in list_rows(&brick, world) {
                let project = text(&row["item"]["title"])
                    .split(' ')
                    .next()
                    .unwrap_or_default()
                    .to_owned();
                if !["shop", "ops"].contains(&project.as_str()) {
                    continue;
                }
                let key = text(&row["rowKey"]);
                let item = row_of(world, brick, &key)?;
                let Some(icon) = brick.visible_in(world, item, "projectMark")? else {
                    fail!("the row {key} shows no icon");
                };
                let drawn = mark(world, &brick, icon)?;
                let own = world.state("projectIcons")
                    [&format!("{}:{project}", world.mc.environment_id)]
                    .clone();
                expect!(
                    drawn == format!("image {}", text(&own["url"])),
                    "{key} shows {drawn}, its project has {}",
                    show(&own)
                );
                seen.push(format!("{project} {}", text(&row["kind"])));
            }
            seen.sort();
            expect!(
                seen == ["ops slim", "ops thread", "shop slim", "shop thread"],
                "the rows seen are {}",
                seen.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        "a project without an icon shows its monogram",
        |world, _, _| {
            let brick = shown(world)?;
            for thread in ["docs card", "docs slim"] {
                let key = key_of(world, thread)?;
                let item = row_of(world, brick, &key)?;
                let Some(icon) = brick.visible_in(world, item, "projectMark")? else {
                    fail!("the row of \"{thread}\" shows no icon");
                };
                let drawn = mark(world, &brick, icon)?;
                expect!(drawn == "monogram DS", "\"{thread}\" shows {drawn}");
            }
            Ok(())
        },
    );
    steps.step(
        &format!("the projects {Q} at {Q} and {Q}"),
        |world, c, _| {
            for (index, root) in [&c[1], &c[2]].into_iter().enumerate() {
                add_project(world, &format!("p-same-{index}"), &c[0], root)?;
            }
            Ok(())
        },
    );
    steps.step("the user opens the scope menu", |world, _, _| {
        let brick = sidebar(world)?;
        let menu = brick.item(world, "scopeMenu")?;
        let _ = world.engine().invoke_by_name(menu, "open", &[]);
        world.pump()?;
        world.wait_for("the scope menu to open", |w| brick.flag(w, menu, "opened"))
    });
    steps.step(
        &format!("the entries read {Q} with {Q} and {Q} with {Q}"),
        |world, c, _| {
            let all = entries(world)?;
            let mut read: Vec<(String, String)> = all
                .iter()
                .filter(|e| e.name == c[0] || e.name == c[2])
                .map(|e| (e.name.clone(), e.detail.clone()))
                .collect();
            read.sort();
            let mut expected = vec![(c[0].clone(), c[1].clone()), (c[2].clone(), c[3].clone())];
            expected.sort();
            expect!(read == expected, "the menu lists {}", listing(&all));
            Ok(())
        },
    );
    steps.step(
        "a project with a unique name has nothing after its name",
        |world, _, _| {
            for name in ["shop", "docs"] {
                let found = entry(world, name)?;
                expect!(
                    found.detail.is_empty(),
                    "\"{name}\" is followed by \"{}\"",
                    found.detail
                );
            }
            Ok(())
        },
    );
    steps.step(
        &format!("a thread of {Q} stopped on a usage limit"),
        |world, c, _| {
            add_project(world, &c[0], &c[0], &format!("/work/{}", c[0]))?;
            stopped_thread(world, &c[0], "hit a usage limit")
        },
    );
    steps.step(&format!("the entry for {Q} says {Q}"), |world, c, _| {
        let found = entry(world, &c[0])?;
        expect!(found.detail == c[1], "it says \"{}\"", found.detail);
        Ok(())
    });
    steps.step(
        &format!("the project {Q} has an icon and {Q} has none"),
        |world, c, _| {
            give_icon(world, &c[0])?;
            add_project(world, &c[1], &c[1], &format!("/work/{}", c[1]))?;
            stopped_thread(world, &c[1], "had its last run fail")
        },
    );
    steps.step(
        &format!("the entry for {Q} shows its icon"),
        |world, c, _| {
            let brick = shown(world)?;
            let found = entry(world, &c[0])?;
            let Some(icon) = brick.find_in(world, found.item, "menuItemBadge")? else {
                fail!("the entry has no icon");
            };
            let drawn = mark(world, &brick, icon)?;
            expect!(
                brick.flag(world, icon, "visible") && drawn.ends_with("/v1-favicon.svg"),
                "it shows {drawn}"
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the entry for {Q} shows the monogram {Q}"),
        |world, c, _| {
            let brick = shown(world)?;
            let found = entry(world, &c[0])?;
            let Some(icon) = brick.find_in(world, found.item, "menuItemBadge")? else {
                fail!("the entry has no icon");
            };
            let drawn = mark(world, &brick, icon)?;
            expect!(
                brick.flag(world, icon, "visible") && drawn == format!("monogram {}", c[1]),
                "it shows {drawn}"
            );
            Ok(())
        },
    );
    steps.step(&format!("the hint {Q} reads whole"), |world, c, _| {
        let brick = shown(world)?;
        let all = entries(world)?;
        let Some(found) = all.iter().find(|e| e.detail == c[0]) else {
            fail!("the menu lists {}", listing(&all));
        };
        let Some(hint) = brick.find_in(world, found.item, "menuItemDetail")? else {
            fail!("the entry has no hint");
        };
        expect!(
            brick.flag(world, hint, "visible")
                && brick.text_of(world, hint, "text") == c[0]
                && !brick.flag(world, hint, "truncated"),
            "the hint is cut short: {} px for \"{}\"",
            number(&brick, world, hint, "width"),
            brick.text_of(world, hint, "text")
        );
        Ok(())
    });

    // A row at rest and under the pointer.
    steps.step(
        "a thread with a long title that was last active a minute ago",
        |world, _, _| {
            let at = iso(world.now() - Duration::minutes(1));
            world.part::<RowItem>().0 = json!({
                "title": "Carry the cart's discount codes over to the new checkout and its receipts",
                "branch": "main", "status": "ready", "updatedAt": at,
                "canSettle": true, "canSnooze": true, "_project": "shop",
            });
            Ok(())
        },
    );
    steps.step("the title runs up to the row's age", |world, _, _| {
        let brick = shown(world)?;
        let (title, age, slot) = (
            brick.item(world, "cardTitle")?,
            brick.item(world, "rowAge")?,
            brick.item(world, "statusSlot")?,
        );
        // The age sits at the right of a slot as wide as a state's icon, so
        // the title keeps its place when the thread starts or stops.
        let (end, _) = brick.at(world, title, 1.0, 0.0)?;
        let (start, _) = brick.at(world, slot, 0.0, 0.0)?;
        let gap = start - end;
        // That slot is no wider than its age or a state's icon.
        let room = number(&brick, world, slot, "width");
        let needs = number(&brick, world, age, "implicitWidth").max(28.0);
        expect!(
            brick.flag(world, age, "visible")
                && brick.flag(world, title, "truncated")
                && (0.0..=12.0).contains(&gap)
                && room <= needs + 1.0,
            "the title ends {gap} px before a slot of {room} px for the age \"{}\"",
            brick.text_of(world, age, "text")
        );
        scene(world).title_width = number(&brick, world, title, "width");
        Ok(())
    });
    steps.step("the user points at the row", |world, _, _| {
        let brick = shown(world)?;
        let (width, height) = brick.size(world);
        world.hover_at(width * 0.3, height * 0.25)?;
        world.pump()
    });
    steps.step(
        "the title shortens to make room for the row's actions",
        |world, _, _| {
            let brick = shown(world)?;
            let before = scene(world).title_width;
            let title = brick.item(world, "cardTitle")?;
            world.wait_for("the title to shorten", |w| {
                number(&brick, w, title, "width") < before - 8.0
            })?;
            let (end, _) = brick.at(world, title, 1.0, 0.0)?;
            for action in ["snoozeAction", "settleAction"] {
                let Some(item) = brick.find_visible(world, action)? else {
                    fail!("the row shows no {action}");
                };
                let (start, _) = brick.at(world, item, 0.0, 0.0)?;
                expect!(
                    start >= end,
                    "{action} starts {} px inside the title",
                    end - start
                );
            }
            Ok(())
        },
    );

    // What a screen reader hears.
    steps.step("a screen reader reads the thread list", |world, _, _| {
        if world.mc.threads.len() < 3 {
            for (title, project, minutes) in [
                ("Shop one", "shop", 1),
                ("Shop two", "shop", 2),
                ("Docs one", "docs", 3),
                ("Docs two", "docs", 4),
            ] {
                active_in(world, title, project, minutes)?;
            }
        }
        // Drawn with every project first, so rows the scope then hides have
        // been drawn and kept for reuse.
        let scope = world.state("sidebar")["scopeProjectKey"].clone();
        world.dispatch("sidebar.scope", json!({"projectKey": null}))?;
        let brick = sidebar(world)?;
        let all = list_rows(&brick, world);
        for row in all {
            let key = text(&row["rowKey"]);
            if row["item"].is_object() {
                row_of(world, brick, &key)?;
            }
        }
        world.dispatch("sidebar.scope", json!({"projectKey": scope}))?;
        world.sync()?;
        listen(world)
    });
    steps.step("it reads only the rows the list draws", |world, _, _| {
        let drawn = titles_of(world, "active");
        let heard: Vec<String> = heard_rows(world).into_iter().map(|(n, _)| n).collect();
        expect!(
            !drawn.is_empty() && drawn.iter().all(|t| t.starts_with("Shop")) && heard == drawn,
            "it reads {}; the list draws {}",
            heard.join(", "),
            drawn.join(", ")
        );
        Ok(())
    });
    steps.step("each row is announced by its title first", |world, _, _| {
        let drawn = titles_of(world, "active");
        let heard: Vec<String> = heard_rows(world).into_iter().map(|(n, _)| n).collect();
        expect!(
            drawn.len() > 1
                && heard.len() == drawn.len()
                && heard.iter().zip(&drawn).all(|(h, t)| h.starts_with(t)),
            "it reads {}; the list draws {}",
            heard.join(", "),
            drawn.join(", ")
        );
        Ok(())
    });
    steps.step("the open thread is announced as current", |world, _, _| {
        let open = threads::active(world.engine());
        let current: Vec<String> = heard_rows(world)
            .into_iter()
            .filter(|(_, states)| states.iter().any(|s| s == "current"))
            .map(|(name, _)| name)
            .collect();
        let mut keys = Vec::new();
        for title in &current {
            keys.push(key_of(world, title)?);
        }
        expect!(
            !open.is_empty() && keys == [open.clone()],
            "announced as current: {}; {open} is open",
            current.join(", ")
        );
        Ok(())
    });
    steps.step(
        &format!("threads {Q} and {Q} are listed above a settled shelf"),
        |world, c, _| {
            active(world, &c[0], 1)?;
            active(world, &c[1], 2)?;
            some_settled(world)
        },
    );
    steps.step(
        "a screen reader moves through the sidebar from its first thread",
        |world, _, _| {
            sidebar(world)?;
            listen(world)
        },
    );
    steps.step(
        &format!("{Q} and then {Q} are reached before the settled shelf and its footer"),
        |world, c, _| {
            let names: Vec<String> = scene(world)
                .heard
                .iter()
                .map(|(_, name, _)| name.clone())
                .collect();
            let place = |name: &str| names.iter().position(|n| n == name);
            let order = [&c[0], &c[1], "Settled", "Settled 1", "Settings"].map(place);
            expect!(
                order.iter().all(Option::is_some) && order.is_sorted(),
                "it moves through {}",
                names.join(", ")
            );
            Ok(())
        },
    );

    // The Working section.
    steps.step(
        &format!("{Q} is working on an environment that then stops answering"),
        |world, c, _| {
            let environment = "Build box";
            let id = title_id(&c[0]);
            let mut row = running("r1", world.now() - Duration::minutes(5));
            for (name, value) in [
                ("id", json!(id)),
                ("title", json!(c[0])),
                ("projectId", json!("ops")),
                ("createdAt", json!(iso(world.now() - Duration::hours(1)))),
            ] {
                row[name] = value;
            }
            world.mc.join_named(environment);
            world.mc.send_peer_row_of(
                environment,
                "ops",
                &json!({"id": "ops", "title": "ops", "workspaceRoot": "/work/ops", "scripts": []}),
                "project",
            );
            world.mc.send_peer_row(environment, &id, &row);
            world.sync()?;
            let key = format!("{environment}:{id}");
            expect!(
                titles_of(world, "working") == [c[0].clone()],
                "Working lists {}",
                titles_of(world, "working").join(", ")
            );
            world.mc.set_online(environment, false);
            scene(world).opened = key;
            world.sync()
        },
    );
    steps.step(
        &format!("{Q} stays in the Working section while it still says it is working"),
        |world, c, _| {
            for _ in 0..2 {
                let row = world.state("sidebar")["working"][0].clone();
                expect!(
                    row["key"] == json!(scene(world).opened)
                        && row["title"] == json!(c[0])
                        && word_of(&row) == "Working",
                    "Working lists {}, which says \"{}\"",
                    show(&row),
                    word_of(&row)
                );
                expect!(
                    !titles_of(world, "active").contains(&c[0]),
                    "the inbox lists it"
                );
                // Past the moment a thread that stopped is kept there.
                advance(world, 3 * 60_000)?;
            }
            Ok(())
        },
    );
    steps.step(
        &format!(
            "{Q} ended its turn leaving (a background command the agent waits on|a monitor the agent waits on|a subagent|a background command the agent did not mark|a monitor the agent did not mark) running"
        ),
        |world, c, _| {
            let began = world.now() - Duration::minutes(5);
            put(world, &c[0], running("r1", began))?;
            let ended = world.now();
            // The MC lists what the agent waits on, a subagent too, as
            // pending; anything else it left is only running.
            let kind = if c[1].contains("command") {
                "command"
            } else if c[1].contains("monitor") {
                "monitor"
            } else {
                "subagent"
            };
            let list = if c[1].contains("did not mark") {
                "runningBackgroundTasks"
            } else {
                "pendingBackgroundTasks"
            };
            update_row(world, &title_id(&c[0]), |row| {
                end_run(row, ended);
                row.insert("updatedAt".into(), json!(iso(ended)));
                row.insert(list.into(), json!([{"id": "left-1", "kind": kind}]));
            })?;
            world.sync()
        },
    );
    steps.step(
        &format!("{Q} (stays in the Working section|moves to the inbox)"),
        |world, c, _| {
            // Past the moment a thread that stopped is kept there.
            advance(world, 5000)?;
            let section = section_of_title(world, &c[0])?;
            let expected = if c[1].starts_with("stays") {
                "working"
            } else {
                "active"
            };
            expect!(section == expected, "{} is in \"{section}\"", c[0]);
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} finished its run more than a minute ago while the client was closed"),
        |world, c, _| {
            let began = world.now() - Duration::minutes(10);
            put(world, &c[0], running("r1", began))?;
            let section = section_of_title(world, &c[0])?;
            expect!(section == "working", "{} is in \"{section}\"", c[0]);
            world.quit()?;
            let ended = world.now() + Duration::minutes(5);
            world.set_time(ended + Duration::seconds(70));
            update_row(world, &title_id(&c[0]), |row| {
                end_run(row, ended);
                row.insert("updatedAt".into(), json!(iso(ended)));
            })
        },
    );
    steps.step("the client opens the thread list", |world, _, _| {
        world.launch();
        world.connect()?;
        world.wait_for("the shell to start", |w| w.active())?;
        show_sidebar(world)?;
        Ok(())
    });
    steps.step(
        &format!("{Q} is outside the Working section immediately without waiting two seconds"),
        |world, c, _| {
            let section = section_of_title(world, &c[0])?;
            expect!(section == "active", "{} is in \"{section}\"", c[0]);
            Ok(())
        },
    );
    steps.step(
        "a thread was imported from an external session and has never run a turn in HAL-C2",
        |world, _, _| {
            // It holds the provider's session and no run of HAL-C2's.
            let project = first_project(world);
            put_thread(
                world,
                "t-imported",
                json!({"projectId": project, "title": "Imported", "status": "idle",
                       "activeProviderThreadId": "p-imported"}),
            )
        },
    );
    steps.step("the user views the sidebar thread list", |world, _, _| {
        sidebar(world)?;
        Ok(())
    });
    steps.step(
        "the imported thread does not appear in the Working shelf as Waiting",
        |world, _, _| {
            let brick = shown(world)?;
            let rows = list_rows(&brick, world);
            let Some(row) = rows
                .iter()
                .find(|r| text(&r["item"]["title"]) == "Imported")
            else {
                fail!(
                    "the list has no imported thread: {}",
                    show(&Value::Array(rows))
                );
            };
            expect!(
                text(&row["section"]) != "working"
                    && word_of(&row["item"]) != "Waiting"
                    && titles_of(world, "working").is_empty(),
                "it is in \"{}\" saying \"{}\"",
                text(&row["section"]),
                word_of(&row["item"])
            );
            Ok(())
        },
    );

    // A provider's own subagent.
    steps.step(
        &format!("thread {Q} in project {Q} has a subagent thread its provider started"),
        |world, c, _| {
            active_in(world, "Write docs", "docs", 5)?;
            let parent = active_in(world, &c[0], &c[1], 10)?;
            active_in(world, "Older", &c[1], 30)?;
            let at = iso(world.now() - Duration::minutes(20));
            put_thread(
                world,
                "t-provider-subagent",
                json!({"projectId": c[1], "title": "Provider subagent", "createdAt": at,
                       "lineage": {"parentThreadId": title_id(&c[0]),
                                   "relationshipToParent": "subagent"}}),
            )?;
            world.sync()?;
            let order = projects(world);
            expect!(
                order.first().is_some_and(|name| *name != c[1]),
                "the projects are {}",
                order.join(", ")
            );
            scene(world).project_order = order;
            view(world, &parent)
        },
    );
    steps.step("the subagent works", |world, _, _| {
        let at = world.now();
        let work = running("r-sub", at);
        update_row(world, "t-provider-subagent", |row| {
            if let Some(work) = work.as_object() {
                row.extend(work.clone());
            }
        })?;
        sidebar(world)?;
        Ok(())
    });
    steps.step(
        &format!("the sidebar lists {Q} but not the subagent thread"),
        |world, c, _| {
            let brick = shown(world)?;
            let titles: Vec<String> = list_rows(&brick, world)
                .iter()
                .map(|r| text(&r["item"]["title"]))
                .collect();
            let working = titles_of(world, "working");
            expect!(
                titles.contains(&c[0])
                    && !titles.contains(&"Provider subagent".to_owned())
                    && !working.contains(&"Provider subagent".to_owned()),
                "the sidebar lists {}, working {}",
                titles.join(", "),
                working.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} does not move up because of the subagent's activity"),
        |world, _, _| {
            let before = scene(world).project_order.clone();
            let now = projects(world);
            expect!(
                now == before,
                "the projects went from {} to {}",
                before.join(", "),
                now.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        &format!("moving to the next thread from {Q} skips the subagent thread"),
        |world, c, _| {
            let from = key_of(world, &c[0])?;
            expect!(
                threads::active(world.engine()) == from,
                "{} is open",
                threads::active(world.engine())
            );
            let engine = world.engine().clone();
            Commands::of(&engine).run(&engine, "thread.next");
            let next = key_of(world, "Older")?;
            world.wait_for_with(
                |w| threads::active(w.engine()) == next,
                |w| format!("{next} to open, not {}", threads::active(w.engine())),
            )
        },
    );

    // Settling from the list.
    steps.step(
        &format!(
            "there are (\\d+) active threads and the user is viewing {Q} at the top of the list"
        ),
        |world, c, _| {
            for index in 1..=c[0].parse::<i64>().unwrap_or(0) {
                active(world, &format!("Active {index}"), index)?;
            }
            let key = key_of(world, &c[1])?;
            view(world, &key)?;
            let first = titles_of(world, "active").first().cloned();
            expect!(first.as_ref() == Some(&c[1]), "the first row is {first:?}");
            Ok(())
        },
    );
    steps.step("the thread list stays at the top", |world, _, _| {
        let brick = shown(world)?;
        let list = brick.item(world, "list")?;
        // Let whatever the list scrolls to on a change happen.
        world.advance(500)?;
        world.pump()?;
        let offset =
            number(&brick, world, list, "contentY") - number(&brick, world, list, "originY");
        let (tall, view) = (
            number(&brick, world, list, "contentHeight"),
            number(&brick, world, list, "height"),
        );
        expect!(
            offset.abs() < 1.0 && tall > view,
            "it is scrolled {offset} px down, {tall} px of rows in {view} px"
        );
        Ok(())
    });
    steps.step("the next thread is shown and in view", |world, _, _| {
        let brick = shown(world)?;
        let next = key_of(world, "Active 2")?;
        world.wait_for_with(
            |w| threads::active(w.engine()) == next,
            |w| format!("{next} to open, not \"{}\"", threads::active(w.engine())),
        )?;
        in_view(world, brick, &next)
    });

    // The order by the user's last message (the per-project tree's).
    steps.step(
        "threads are ordered by the user's last message",
        |world, _, _| {
            active_in(world, "Older thread", "shop", 60)?;
            active_in(world, "Newer thread", "shop", 30)?;
            order_by_last_message(world)?;
            let order = tree_order(world)?;
            expect!(
                order == ["Newer thread", "Older thread"],
                "the threads are {}",
                order.join(", ")
            );
            scene(world).tree_order = order;
            Ok(())
        },
    );
    steps.step(
        "an agent posts a wake in an older thread under the user role",
        |world, _, _| {
            let at = iso(world.now());
            update_row(world, &title_id("Older thread"), |row| {
                row.insert("latestUserMessageAt".into(), json!(at));
                row.insert("updatedAt".into(), json!(at));
            })?;
            world.sync()
        },
    );
    steps.step("the older thread keeps its place", |world, _, _| {
        let before = scene(world).tree_order.clone();
        let now = tree_order(world)?;
        expect!(
            now == before,
            "the threads went from {} to {}",
            before.join(", "),
            now.join(", ")
        );
        Ok(())
    });
    steps.step(
        "the user has never written in a thread that received agent notices",
        |world, _, _| {
            active_in(world, "Oldest thread", "shop", 90)?;
            active_in(world, "Noticed thread", "shop", 60)?;
            active_in(world, "Newest thread", "shop", 30)?;
            let at = iso(world.now());
            update_row(world, &title_id("Noticed thread"), |row| {
                row.insert("latestUserMessageAt".into(), json!(at));
                row.insert("latestUserAuthoredMessageAt".into(), Value::Null);
                row.insert("updatedAt".into(), json!(at));
            })?;
            world.sync()
        },
    );
    steps.step(
        "the user orders threads by last user message",
        |world, _, _| order_by_last_message(world),
    );
    steps.step("that thread sorts by when it was created", |world, _, _| {
        let order = tree_order(world)?;
        expect!(
            order == ["Newest thread", "Noticed thread", "Oldest thread"],
            "the threads are {}",
            order.join(", ")
        );
        Ok(())
    });
}

/// The order the desktop offers for threads: the per-project list's "Last
/// user message".
fn order_by_last_message(world: &mut World) -> Outcome {
    write_device(world, "legacySidebarEnabled", json!(true))?;
    write_device(world, "sidebarThreadSortOrder", json!("updated_at"))?;
    world.with::<Sidebar, _>(|sidebar, engine| sidebar.refresh(engine))?;
    world.sync()
}

fn tree_order(world: &World) -> Outcome<Vec<String>> {
    Ok(tree_titles(&tree_project(world, "shop")?))
}

/// The projects in the order the sidebar has them.
fn projects(world: &World) -> Vec<String> {
    world.state("sidebar")["projects"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|p| text(&p["displayName"]))
        .collect()
}

/// A thread of `project` whose last run ended as `state` says.
fn stopped_thread(world: &mut World, project: &str, state: &str) -> Outcome {
    let title = format!("{project} thread");
    active_in(world, &title, project, 20)?;
    let now = world.now();
    update_row(world, &title_id(&title), |row| set_state(row, now, state))?;
    world.sync()
}
