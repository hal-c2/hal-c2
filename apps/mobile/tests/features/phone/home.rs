//! The home screen (features/mobile/home-and-thread-list.feature), as
//! mobile-qt's HomeSteps and HomeListSteps: the status word a thread row
//! reads, the thread list narrowed to a project and back, and the archive,
//! reached from the home screen's bar as the user reaches it.

use std::cell::RefCell;

use chrono::{DateTime, Duration, Utc};
use ljos::prelude::{Engine, ObjectId};
use serde_json::{Value as Json, json};

use crate::expect;
use crate::harness::{Failure, Outcome, Q, Steps, show};
use crate::phone::PhoneWorld;
use crate::phone::pairing::{pair_with_environment, thread_list};
use crate::phone::thread::{data_of, have_thread, thread_row};
use crate::steps::archived_threads::{FakeArchive, HOLD};
use crate::world::World;

fn screen_texts(world: &World) -> String {
    world.texts().join(" | ")
}

fn iso(at: DateTime<Utc>) -> String {
    at.format("%Y-%m-%dT%H:%M:%SZ").to_string()
}

fn name_starts(world: &World, item: ObjectId, prefix: &str) -> bool {
    world.text_of(item, "objectName").starts_with(prefix)
}

/// The thread whose row reads `title`, once the list has it.
fn listed_row(world: &World, title: &str) -> Option<ObjectId> {
    world.find_where(|engine, item| {
        engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .to_string()
            .starts_with("threadRow:")
            && data_of(world, item, "item")["title"] == title
    })
}

/// The status of each row on screen titled `title`.
fn rows_of(world: &World, title: &str) -> Vec<String> {
    let rows = std::cell::RefCell::new(Vec::new());
    world.find_where(|engine, item| {
        if engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .to_string()
            .starts_with("threadRow:")
        {
            let data = data_of(world, item, "item");
            if data["title"] == title {
                rows.borrow_mut().push(data["status"].to_string());
            }
        }
        false
    });
    rows.into_inner()
}

/// A running thread moves into the Working section, which starts folded
/// (threads/sidebar-list.feature); the user unfolds it to see the row.
pub(super) fn unfold_working(world: &mut World, title: &str) -> Outcome {
    // The section first: until the row moves there, it is still listed
    // where it was, and would fold away with the section.
    world.wait_until(
        |world| world.find("header:working").is_some(),
        |world| {
            format!(
                "the Working section in the thread list; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    world.pump()?;
    // The row of the thread as it was can outlast the move for a while:
    // only a row that is working counts as there.
    let working = |world: &World| {
        listed_row(world, title)
            .is_some_and(|row| data_of(world, row, "item")["status"] == "working")
    };
    if !working(world) {
        world.touch("header:working")?;
    }
    world.wait_until(
        |world| working(world),
        |world| {
            format!(
                "{title} under Working; the screen says: {}",
                screen_texts(world)
            )
        },
    )
}

/// The MC's row of the thread titled `title` after `change`.
fn update_thread(world: &mut World, title: &str, change: impl FnOnce(&mut Json)) {
    let id = have_thread(world, title);
    let mut row = world.mc.threads[&id].clone();
    change(&mut row);
    world.mc.threads.insert(id.clone(), row.clone());
    world.mc.send_row(&id, &row);
}

/// The thread "Fix cart" the scenarios speak of, with the fields `state`
/// adds.
pub(super) fn put_state(world: &mut World, state: &str) -> Outcome {
    if !world.is_open() || world.state("connection")["phase"] != "connected" {
        pair_with_environment(world, true)?;
    }
    let now = Utc::now();
    let state = state.to_owned();
    update_thread(world, "Fix cart", |row| {
        let mut run = |status: &str| {
            row["latestRunId"] = json!("r1");
            row["status"] = json!(status);
            row["latestRunStartedAt"] = json!(iso(now - Duration::seconds(900)));
        };
        if state == "has a turn running" {
            run("running");
            row["activeRunId"] = json!("r1");
            // Just started: a longer run adds its time to the word.
            row["latestRunStartedAt"] = json!(iso(now - Duration::seconds(5)));
        } else if state == "has a queued turn waiting to start" {
            // The latest run is queued and nothing of it has started.
            run("queued");
            row["latestRunStartedAt"] = Json::Null;
            row["activeProviderThreadId"] = json!("p1");
        } else if state.starts_with("waits for the user") || state.starts_with("asks the user") {
            run("running");
            let kind = if state.starts_with("asks") {
                "user_input"
            } else {
                "command_approval"
            };
            row["pendingRuntimeRequest"] = json!({
                "id": "q1", "kind": kind, "createdAt": iso(now - Duration::seconds(60)),
            });
        } else if state.contains("usage limit") {
            run("failed");
            row["lastErrorClass"] = json!("usage_limit");
        } else if state.contains("error") {
            run("failed");
        } else {
            // finished work the user has not looked at
            run("completed");
            row["latestRunCompletedAt"] = json!(iso(now - Duration::seconds(600)));
            row["updatedAt"] = json!(iso(now - Duration::seconds(600)));
            row["lastVisitedAt"] = json!(iso(now - Duration::seconds(3600)));
        }
    });
    // A queued thread counts as working, so the list folds it away with them.
    if matches!(
        state.as_str(),
        "has a turn running" | "has a queued turn waiting to start"
    ) {
        unfold_working(world, "Fix cart")?;
    }
    Ok(())
}

fn status_word(world: &mut World) -> Outcome<String> {
    let row = thread_row(world, "Fix cart")?;
    Ok(world.text_of(row, "statusWord"))
}

/// Waits for the row of "Fix cart" to read a word `wanted` accepts.
fn await_word(world: &mut World, wanted: impl Fn(&str) -> bool, what: &str) -> Outcome {
    thread_row(world, "Fix cart")?;
    world.wait_until(
        |world| {
            listed_row(world, "Fix cart")
                .is_some_and(|row| wanted(&world.text_of(row, "statusWord")))
        },
        |world| {
            let row = listed_row(world, "Fix cart");
            let word = row
                .map(|row| world.text_of(row, "statusWord"))
                .unwrap_or_default();
            let item = row
                .map(|row| data_of(world, row, "item"))
                .unwrap_or_default();
            format!(
                "the row to {what}; it reads \"{word}\", from {}",
                show(&item)
            )
        },
    )
}

/// The titles of the threads the list shows now.
pub(super) fn listed_threads(world: &World) -> Vec<String> {
    let titles = std::cell::RefCell::new(Vec::new());
    world.find_where(|engine, item| {
        if engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .to_string()
            .starts_with("threadRow:")
            && let Some(title) = data_of(world, item, "item")["title"].as_str()
        {
            titles.borrow_mut().push(title.to_owned());
        }
        false
    });
    let mut titles = titles.into_inner();
    titles.sort();
    titles
}

/// The titles of the threads the phone holds, those of `project` (or of
/// every other).
fn held_threads(world: &World, project: &str, in_it: bool) -> Vec<String> {
    let threads = hal_c2_shell::store::with(world.engine(), |store| store.threads());
    let mut titles: Vec<String> = threads
        .iter()
        .filter(|thread| (thread.project_id.as_str() == project) == in_it)
        .map(|thread| thread.title.to_string())
        .collect();
    titles.sort();
    titles
}

/// Paired, holding one thread in each of "shop" and "docs", the two
/// projects the scenarios narrow the list to.
fn have_shop_and_docs(world: &mut World) -> Outcome {
    pair_with_environment(world, true)?;
    for project in ["shop", "docs"] {
        if !world.mc.projects.contains_key(project) {
            let row = json!({
                "id": project, "title": project, "workspaceRoot": format!("/work/{project}"),
                "scripts": [], "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z",
            });
            world.mc.projects.insert(project.into(), row.clone());
            world.mc.send_row_of(project, &row, "project");
        }
        if held_threads(world, project, true).is_empty() {
            let id = format!("thread-in-{project}");
            let title = if project == "shop" {
                "Fix cart"
            } else {
                "Update readme"
            };
            let row = json!({
                "id": id, "title": title, "projectId": project,
                "createdAt": "2026-09-23T09:00:00Z", "updatedAt": "2026-09-23T09:00:00Z",
            });
            world.mc.threads.insert(id.clone(), row.clone());
            world.mc.send_row(&id, &row);
        }
    }
    for project in ["shop", "docs"] {
        world.wait_until(
            |world| !held_threads(world, project, true).is_empty(),
            |_| format!("the phone to hold a thread of {project}"),
        )?;
    }
    thread_list(world).map(drop)
}

fn popup_up(world: &World, name: &str) -> bool {
    world
        .find(name)
        .is_some_and(|item| world.flag(item, "visible"))
}

/// A long press on one of the project's threads opens its menu, which
/// narrows the list to its project.
fn show_only_project(world: &mut World, project: &str) -> Outcome {
    have_shop_and_docs(world)?;
    let threads = held_threads(world, project, true);
    expect!(!threads.is_empty(), "{project} has no thread to start from");
    let row = thread_row(world, &threads[0])?;
    world.hold(
        row,
        |world| popup_up(world, "mobileMenu"),
        "the thread's menu",
    )?;
    let label = format!("Filter by {project}");
    let filter = world.find_where(|engine, item| {
        engine
            .to_js_string(&engine.read_by_name(item, "objectName"))
            .to_string()
            .starts_with("mobileMenuItem:")
            && data_of(world, item, "modelData")["label"] == label.as_str()
    });
    let Some(filter) = filter else {
        crate::fail!(
            "the menu does not offer it; it says: {}",
            screen_texts(world)
        );
    };
    world.touch_item(filter)?;
    world.wait_until(
        |world| !popup_up(world, "mobileMenu"),
        |world| {
            format!(
                "the menu to close; the screen says: {}",
                screen_texts(world)
            )
        },
    )
}

/// The name of `item` when it is a row of the settings list, "settingsRow"
/// and its index: the parts drawn in a row ("settingsRowIcon") and the rows
/// of a settings page ("settingsRow:wordWrap") begin alike and are not.
pub fn settings_row_name(engine: &Engine, item: ObjectId) -> Option<String> {
    let name = engine
        .to_js_string(&engine.read_by_name(item, "objectName"))
        .to_string();
    let index = name.strip_prefix("settingsRow")?;
    index.parse::<usize>().is_ok().then_some(name)
}

/// The settings row that leads to `to`.
fn settings_row(world: &mut World, to: &str, what: &str) -> Outcome<ObjectId> {
    let find = |world: &World| {
        world.find_where(|engine, item| {
            settings_row_name(engine, item).is_some()
                && data_of(world, item, "modelData")["to"] == to
        })
    };
    world.wait_until(
        |world| find(world).is_some(),
        |world| {
            format!(
                "{what} among the settings; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    find(world).ok_or_else(|| Failure(format!("no settings row to {to}")))
}

/// The row `id` of home's More sheet, once it can be opened (the route is
/// the MC's first snapshot away).
pub fn home_more(world: &mut World, id: &str) -> Outcome {
    let shown = |world: &World, name: &str| {
        world
            .find(name)
            .is_some_and(|item| world.flag(item, "visible") && world.flag(item, "enabled"))
    };
    world.wait_until(
        |world| shown(world, "homeMore"),
        |world| {
            format!(
                "home's More; the route is {}, the screen says: {}",
                world.state("route"),
                screen_texts(world)
            )
        },
    )?;
    world.touch("homeMore")?;
    let row = format!("spaceSheetItem:{id}");
    world.wait_until(
        |world| shown(world, &row),
        |world| {
            format!(
                "home's More to offer {id}; the screen says: {}",
                screen_texts(world)
            )
        },
    )?;
    world.touch(&row)
}

/// The user opens Settings from home's More: its list of sections.
fn open_settings_list(world: &mut World) -> Outcome {
    if !world.is_open() {
        world.open()?;
    }
    back_home(world)?;
    home_more(world, "settings")?;
    world.wait_until(
        |world| world.find("settingsSections").is_some(),
        |world| format!("the settings; the screen says: {}", screen_texts(world)),
    )
}

/// Every section's row on screen, with its name.
fn settings_rows(world: &World) -> Vec<(String, ObjectId)> {
    let rows = RefCell::new(Vec::new());
    world.find_where(|engine, item| {
        if let Some(name) = settings_row_name(engine, item) {
            rows.borrow_mut().push((name, item));
        }
        false
    });
    rows.into_inner()
}

/// The user opens archived threads: home's More, then Settings' sections.
pub(super) fn open_archive(world: &mut World) -> Outcome {
    if world.state("connection")["phase"] != "connected" {
        pair_with_environment(world, true)?;
    }
    // Connected by the scenario's background, which may have opened a
    // thread: the app opens, and the user goes back home.
    open_settings_list(world)?;
    let section = settings_row(world, "/settings/archived", "the archive")?;
    world.touch_item(section)?;
    world.wait_until(
        |world| world.find("archivedThreads").is_some(),
        |world| format!("the archive; the screen says: {}", screen_texts(world)),
    )
}

/// The MC archives the thread titled `title`, made in "shop" when it has
/// none.
fn archive_thread(world: &mut World, title: &str) {
    update_thread(world, title, |row| {
        row["archivedAt"] = json!("2026-09-23T09:30:00Z");
    });
}

fn archive_lists(world: &World, title: &str) -> bool {
    world.state("archivedThreads")["groups"]
        .as_array()
        .into_iter()
        .flatten()
        .flat_map(|group| group["threads"].as_array().into_iter().flatten())
        .any(|thread| thread["title"] == title)
}

fn shows(world: &World, said: &str) -> bool {
    world.texts().iter().any(|text| text.contains(said))
}

fn await_shown(world: &mut World, said: &str, what: &str) -> Outcome {
    world.wait_until(
        |world| shows(world, said),
        |world| format!("{what}; the screen says: {}", screen_texts(world)),
    )
}

/// Back until home shows, as the user would.
pub(super) fn back_home(world: &mut World) -> Outcome {
    for _ in 0..3 {
        if world.find("homeScreen").is_some() {
            break;
        }
        world.back()?;
        world.sync()?;
    }
    world.wait_until(
        |world| world.find("homeScreen").is_some(),
        |world| format!("home again; the screen says: {}", screen_texts(world)),
    )
}

pub fn register(steps: &mut Steps) {
    // The list of settings.
    steps.surface_step("the user opens the list of settings", |world, _, _| {
        open_settings_list(world)
    });
    steps.surface_step(
        "its rows, its search and its way back are at least (\\d+) pixels high",
        |world, c, _| {
            let least: f64 = c[0]
                .parse()
                .map_err(|e| Failure(format!("{}: {e}", c[0])))?;
            let mut pressed = settings_rows(world);
            expect!(pressed.len() > 3, "only {} rows are made", pressed.len());
            for name in ["search", "settingsBack"] {
                let list = world.item("settingsSections")?;
                let item = world.find_under(list, |engine, item| {
                    engine.to_js_string(&engine.read_by_name(item, "objectName")) == name
                });
                let item = item.ok_or_else(|| Failure(format!("no {name} in the list")))?;
                pressed.push((name.into(), item));
            }
            for (name, item) in pressed {
                let height = world.read(item, "height").to_number();
                expect!(height >= least, "{name} is {height} high");
            }
            Ok(())
        },
    );
    steps.surface_step(
        "no section is marked, as none is open beside the list",
        |world, _, _| {
            for (name, row) in settings_rows(world) {
                expect!(!world.flag(row, "current"), "{name} is marked");
            }
            Ok(())
        },
    );

    steps.surface_step(
        "a thread (waits for the user to approve a command|asks the user a question|has a queued turn waiting to start|ended its last turn with an error|hit a provider usage limit|finished work the user has not looked at)",
        |world, c, _| put_state(world, &c[0]),
    );

    steps.surface_step("a thread is labelled \"Done\"", |world, _, _| {
        put_state(world, "finished work the user has not looked at")?;
        await_word(world, |word| word == "Done", "read \"Done\"")
    });

    // The other device opens it, which the MC records as a visit.
    steps.surface_step(
        "the user opens that thread on the desktop",
        |world, _, _| {
            let now = iso(Utc::now());
            update_thread(world, "Fix cart", |row| row["lastVisitedAt"] = json!(now));
            Ok(())
        },
    );

    steps.surface_step(
        &format!("the thread is no longer labelled {Q} on the phone"),
        |world, c, _| {
            await_word(
                world,
                |word| word != c[0],
                &format!("stop reading \"{}\"", c[0]),
            )
        },
    );

    steps.surface_step(&format!("the thread is labelled {Q}"), |world, c, _| {
        await_word(world, |word| word == c[0], &format!("read \"{}\"", c[0]))?;
        let word = status_word(world)?;
        expect!(word == c[0], "the row reads \"{word}\"");
        // One row for the thread: none left behind as it was.
        world.wait_until(
            |world| rows_of(world, "Fix cart").len() == 1,
            |world| {
                format!(
                    "one row for Fix cart; the list has {:?}",
                    rows_of(world, "Fix cart")
                )
            },
        )
    });

    steps.surface_step(
        &format!("the user shows only the project {Q}"),
        |world, c, _| show_only_project(world, &c[0]),
    );
    steps.surface_step(
        &format!("the list shows only the project {Q}"),
        |world, c, _| show_only_project(world, &c[0]),
    );

    // The project is gone from its environment, and its threads with it.
    steps.surface_step(
        &format!("{Q} is removed from its environment"),
        |world, c, _| {
            let deleted_at = json!("2026-09-23T10:00:00Z");
            let ids: Vec<String> = world
                .mc
                .threads
                .iter()
                .filter(|(_, row)| row["projectId"] == c[0])
                .map(|(id, _)| id.clone())
                .collect();
            for id in ids {
                let mut row = world.mc.threads[&id].clone();
                row["deletedAt"] = deleted_at.clone();
                world.mc.threads.insert(id.clone(), row.clone());
                world.mc.send_row(&id, &row);
            }
            let mut project = world
                .mc
                .projects
                .get(&c[0])
                .cloned()
                .unwrap_or_else(|| json!({"id": c[0]}));
            project["deletedAt"] = deleted_at;
            world.mc.projects.insert(c[0].clone(), project.clone());
            world.mc.send_row_of(&c[0], &project, "project");
            Ok(())
        },
    );

    steps.surface_step(&format!("only threads in {Q} are listed"), |world, c, _| {
        let others = held_threads(world, &c[0], false);
        expect!(
            !others.is_empty(),
            "the phone holds no thread outside {} to leave out",
            c[0]
        );
        world.wait_until(
            |world| listed_threads(world) == held_threads(world, &c[0], true),
            |world| {
                format!(
                    "only the threads of {}; the list has {}",
                    c[0],
                    listed_threads(world).join(", ")
                )
            },
        )?;
        // And the screen says that it is narrowed, with the way back.
        let label = world.item("scopeLabel")?;
        let said = world.text_of(label, "text");
        expect!(
            said == format!("Only {}", c[0]),
            "the screen says: {}",
            screen_texts(world)
        );
        Ok(())
    });

    steps.surface_step("the user shows all projects", |world, _, _| {
        world.touch("scopeClear")
    });

    steps.surface_step("threads from every project are listed", |world, _, _| {
        let all = |world: &World| {
            let threads = hal_c2_shell::store::with(world.engine(), |store| store.threads());
            let mut all: Vec<String> = threads
                .iter()
                .map(|thread| thread.title.to_string())
                .collect();
            all.sort();
            all
        };
        world.wait_until(
            |world| listed_threads(world) == all(world) && world.find("scopeBar").is_none(),
            |world| {
                format!(
                    "every thread, not narrowed; the list has {}; the screen says: {}",
                    listed_threads(world).join(", "),
                    screen_texts(world)
                )
            },
        )
    });

    steps.surface_step("the user has no archived threads", |world, _, _| {
        for thread in world.mc.threads.values() {
            expect!(
                thread.get("archivedAt").is_none(),
                "{} is archived",
                thread["title"]
            );
        }
        Ok(())
    });

    steps.surface_step("the user opens archived threads", |world, _, _| {
        open_archive(world)
    });

    // threads/archive-delete.feature's open archive that follows the other
    // devices: "Older spike" archived and listed, reached the phone's way.
    steps.surface_step("the user is viewing archived threads", |world, _, _| {
        archive_thread(world, "Older spike");
        open_archive(world)?;
        world.wait_until(
            |world| archive_lists(world, "Older spike"),
            |world| {
                format!(
                    "Older spike in the archive; it is {}",
                    show(&world.state("archivedThreads"))
                )
            },
        )
    });

    // Archived elsewhere, by the MC's own row.
    steps.surface_step(&format!("the thread {Q} is archived"), |world, c, _| {
        archive_thread(world, &c[0]);
        Ok(())
    });

    steps.surface_step(
        &format!(
            "the user archived {Q} on another device after the phone last listed archived threads"
        ),
        |world, c, _| {
            // The phone lists the archive once, and leaves it.
            open_archive(world)?;
            world.wait_until(
                |world| world.state("archivedThreads")["status"] != "loading",
                |world| {
                    format!(
                        "the archive to be listed; it is {}",
                        show(&world.state("archivedThreads"))
                    )
                },
            )?;
            back_home(world)?;
            archive_thread(world, &c[0]);
            Ok(())
        },
    );

    steps.surface_step(
        "the phone has not yet heard back about archived threads",
        |world, _, _| {
            world.mc.hold(HOLD);
            Ok(())
        },
    );

    steps.surface_step("the user is told the archive is loading", |world, _, _| {
        await_shown(
            world,
            "Loading archived threads",
            "the archive to say it is loading",
        )
    });

    // The environment refuses to list its archive; the page says so and
    // offers another try.
    steps.surface_step(
        "the user was told not every archive could be loaded",
        |world, _, _| {
            world.mc.part::<FakeArchive>().refusal = "The archive is unavailable".into();
            open_archive(world)?;
            await_shown(
                world,
                "Could not load archived threads",
                "the archive to say it failed",
            )?;
            world.mc.part::<FakeArchive>().refusal.clear();
            Ok(())
        },
    );

    steps.surface_step("the user chooses to try again", |world, _, _| {
        world.mc.part::<FakeArchive>().asked = 0;
        let again = world.find_where(|engine, item| {
            engine.to_js_string(&engine.read_by_name(item, "text")) == "Try again"
        });
        let Some(again) = again else {
            crate::fail!(
                "the archive offers no way to try again; the screen says: {}",
                screen_texts(world)
            );
        };
        world.touch_item(again)
    });

    steps.surface_step(
        "the phone asks the environments for their archived threads again",
        |world, _, _| {
            world.wait_until(
                |world| {
                    world
                        .mc
                        .peek::<FakeArchive>()
                        .is_some_and(|archive| archive.asked > 0)
                },
                |_| "the phone to ask for the archive again".into(),
            )
        },
    );

    steps.surface_step(&format!("{Q} is listed"), |world, c, _| {
        // On a thread's Files panel, a file the tree or a search lists.
        if world
            .peek_part::<super::files::Searched>()
            .is_some_and(|s| s.0)
        {
            return super::files::expect_listed(world, &c[0]);
        }
        world.wait_until(
            |world| archive_lists(world, &c[0]),
            |world| {
                format!(
                    "{} among the archived threads; they are {}",
                    c[0],
                    show(&world.state("archivedThreads"))
                )
            },
        )
    });

    steps.surface_step(&format!("the user unarchives {Q}"), |world, c, _| {
        if world.find("archivedThreads").is_none() {
            open_archive(world)?;
        }
        let find = |world: &World| {
            world.find_where(|engine, item| {
                engine
                    .to_js_string(&engine.read_by_name(item, "objectName"))
                    .to_string()
                    .starts_with("thread_")
                    && data_of(world, item, "modelData")["title"] == c[0].as_str()
            })
        };
        world.wait_until(
            |world| find(world).is_some(),
            |world| {
                format!(
                    "{} among the archived threads; they are {}",
                    c[0],
                    show(&world.state("archivedThreads"))
                )
            },
        )?;
        let row = find(world).ok_or_else(|| Failure(format!("no row for {}", c[0])))?;
        let button = world.find_under(row, |engine, item| {
            engine.to_js_string(&engine.read_by_name(item, "objectName")) == "unarchive"
        });
        let Some(button) = button else {
            crate::fail!("{} has no way back", c[0]);
        };
        world.touch_item(button)?;
        // The MC accepts the command and the thread's row loses its
        // archive time.
        let id = have_thread(world, &c[0]);
        world.wait_until(
            |world| {
                world.mc.commands.iter().any(|command| {
                    command["type"] == "thread.unarchive" && command["threadId"] == id.as_str()
                })
            },
            |_| format!("the phone to ask the MC to unarchive {}", c[0]),
        )?;
        if world.mc.threads[&id].get("archivedAt").is_some() {
            update_thread(world, &c[0], |row| {
                row.as_object_mut().map(|row| row.remove("archivedAt"));
            });
        }
        Ok(())
    });

    steps.surface_step(
        &format!("{Q} is listed on the home screen again"),
        |world, c, _| {
            back_home(world)?;
            thread_row(world, &c[0]).map(drop)
        },
    );

    steps.surface_step(
        "the user is told threads they archive will appear there",
        |world, _, _| {
            await_shown(
                world,
                "No archived threads",
                "the archive to say it is empty",
            )?;
            expect!(
                shows(world, "Archived threads will appear here."),
                "the screen says: {}",
                screen_texts(world)
            );
            Ok(())
        },
    );
}
