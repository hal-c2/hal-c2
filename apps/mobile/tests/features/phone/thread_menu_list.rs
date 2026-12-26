//! The thread menu's order, copying and filtering, and the status a row
//! reads (features/threads/menu-and-selection, unread-and-status): the menu
//! is a long press's sheet, and what a Then says is read from the sheet, the
//! rows and the toasts.

use serde_json::{Value as Json, json};

use crate::harness::{Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::home::listed_threads;
use crate::phone::thread::data_of;
use crate::phone::thread_menu_touch::{
    finger, open_menu, pick, ready, row, screen, to_list, toast,
};
use crate::world::World;
use crate::{expect, fail};

/// The project of each thread the list shows now, once each, in name order.
fn listed_projects(world: &World) -> Vec<String> {
    let mut projects: Vec<String> = listed_threads(world)
        .iter()
        .filter_map(|title| {
            world
                .mc
                .threads
                .values()
                .find(|thread| text(&thread["title"]) == *title)
                .map(|thread| text(&thread["projectId"]))
        })
        .collect();
    projects.sort();
    projects.dedup();
    projects
}

/// A thread in another project, so that a filter has something to hide.
fn elsewhere(world: &mut World) {
    let mut project = world
        .mc
        .projects
        .values()
        .next()
        .cloned()
        .unwrap_or_default();
    project["id"] = json!("docs");
    project["title"] = json!("docs");
    project["workspaceRoot"] = json!("/work/docs");
    world.mc.projects.insert("docs".into(), project.clone());
    world.mc.send_row_of("docs", &project, "project");
    let mut thread = world
        .mc
        .threads
        .values()
        .next()
        .cloned()
        .unwrap_or_default();
    thread["id"] = json!("t-docs");
    thread["projectId"] = json!("docs");
    thread["title"] = json!("Write the guide");
    world.mc.threads.insert("t-docs".into(), thread.clone());
    world.mc.send_row("t-docs", &thread);
}

pub fn register(steps: &mut Steps) {
    steps.surface_step(
        "the user opens the menu for \"(Tidy logs)\"",
        |world, c, _| {
            // The row's menu in the list; the open thread's title has its own.
            to_list(world)?;
            open_menu(world, &c[0])
        },
    );

    // The order of the sheet's rows, its groups by their headings.
    steps.surface_step("the actions read, in order: (.+)", |world, c, _| {
        let Some(sheet) = world.find("mobileMenu") else {
            fail!("no menu: {}", screen(world));
        };
        let top: Vec<String> = data_of(world, sheet, "request")["items"]
            .as_array()
            .into_iter()
            .flatten()
            .map(|item| text(&item["id"]))
            .collect();
        let rows = data_of(world, sheet, "rows");
        let rows = rows.as_array().cloned().unwrap_or_default();
        let shown: Vec<String> = rows
            .iter()
            .map(|row| text(&row["id"]))
            .filter(|id| top.contains(id) && id != "fork" && !id.starts_with("move"))
            .collect();
        let expected: Vec<String> = c[0]
            .split(", ")
            .map(|phrase| match phrase {
                p if p.starts_with("new thread on") => "new-thread-on-branch".into(),
                p if p.starts_with("filter by") => "filter-by-project".into(),
                "regenerate title" => "regenerate-title".into(),
                "mark unread" => "mark-unread".into(),
                "auto-settle behavior" => "auto-settle".into(),
                "project settings" => "project-settings".into(),
                "create page from thread" => "page-from-thread".into(),
                other => other.to_owned(),
            })
            .collect();
        expect!(shown == expected, "the menu reads {}", shown.join(", "));
        let branch = rows.iter().find(|row| row["id"] == "new-thread-on-branch");
        expect!(
            branch.is_some_and(|row| text(&row["label"]) == "New thread on chore/logs"),
            "the branch entry is {}",
            branch.map(show).unwrap_or_else(|| Json::Null.to_string())
        );
        Ok(())
    });

    steps.surface_step(
        &format!("the user copies the (path|branch|thread id) of {Q}"),
        |world, c, _| {
            open_menu(world, &c[1])?;
            pick(
                world,
                match c[0].as_str() {
                    "path" => "copy-path",
                    "branch" => "copy-branch",
                    _ => "copy-thread-id",
                },
            )
        },
    );
    // A toast's title, and its message when the sentence gives one.
    steps.surface_step(
        "the user is told \"(Path copied|Branch copied|Thread ID copied|Path unavailable|Failed to copy path)(?: — ([^\"]*))?\"",
        |world, c, _| {
            toast(world, &c[0])?;
            match c.get(1).filter(|message| !message.is_empty()) {
                Some(message) => toast(world, message),
                None => Ok(()),
            }
        },
    );

    steps.surface_step(
        "the user filters by the project of \"(Tidy logs)\"",
        |world, c, _| {
            ready(world)?;
            elsewhere(world);
            row(world, "Write the guide")?;
            open_menu(world, &c[0])?;
            pick(world, "filter-by-project")
        },
    );
    steps.surface_step("only threads from \"(shop)\" are listed", |world, _, _| {
        world.wait_until(
            |world| {
                listed_projects(world) == ["shop"]
                    && world.texts().iter().any(|line| line == "Only shop")
            },
            |world| format!("only shop's threads; the screen says: {}", screen(world)),
        )
    });
    steps.surface_step("the user shows all projects again", |world, _, _| {
        finger(world, "scopeClear")?;
        world.sync()
    });
    // The word the row draws.
    steps.surface_step(
        "the row for \"(Build search)\" reads \"(Needs approval|Done)\"",
        |world, c, _| {
            let item = row(world, &c[0])?;
            world.wait_until(
                |world| world.text_of(item, "statusWord") == c[1],
                |world| {
                    format!(
                        "{}; the row reads \"{}\"",
                        c[1],
                        world.text_of(item, "statusWord")
                    )
                },
            )
        },
    );
    steps.surface_step(
        "the thread shows it has been working for (\\d+) minutes",
        |world, c, _| {
            let item = row(world, "Build search")?;
            let wanted = format!("Working {}m", c[0]);
            world.wait_until(
                |world| world.text_of(item, "statusWord") == wanted,
                |world| {
                    format!(
                        "{wanted}; the row reads \"{}\"",
                        world.text_of(item, "statusWord")
                    )
                },
            )
        },
    );
    steps.surface_step("the user marks \"(Build search)\" unread", |world, c, _| {
        // From the list: the open thread is read again while looked at.
        to_list(world)?;
        open_menu(world, &c[0])?;
        pick(world, "mark-unread")
    });
}
