//! Threads in the command palette: which one a project opens at, which ones
//! a search finds and what their rows say of it
//! (features/navigation/command-palette.feature,
//! features/threads/search.feature). palette.rs has the palette itself.

use chrono::{Duration, SecondsFormat};
use hal_c2_shell::controllers::drafts;
use serde_json::{Value, json};

use super::palette::{
    act, add_project, add_thread, describe, id_of_key, key_of, rows, say_on, search, that,
};
use super::thread_search::{found, search as search_threads};
use crate::harness::{Outcome, Q, Steps, at, show, text};
use crate::world::World;
use crate::{expect, fail};

/// The project of the background with no threads of its own, which the
/// scenarios about a project's threads are about.
const PROJECT: &str = "docs-site";

#[derive(Default)]
struct Searches {
    /// What each search of the last step found, in the order typed.
    found: Vec<(String, Vec<String>)>,
}

fn lineage(relationship: &str, parent: &str, side_chat: bool) -> Value {
    json!({
        "relationshipToParent": relationship,
        "parentThreadId": parent,
        "rootThreadId": parent,
        "sideChat": side_chat,
    })
}

/// The fields of a thread of `PROJECT` put away, settled or snoozed.
fn parked(world: &World, snoozed: bool) -> Value {
    let iso = |ahead: Duration| (world.now() + ahead).to_rfc3339_opts(SecondsFormat::Secs, true);
    if snoozed {
        json!({"projectId": PROJECT, "snoozedUntil": iso(Duration::days(1)),
               "snoozedAt": iso(-Duration::minutes(1))})
    } else {
        json!({"projectId": PROJECT, "settledOverride": "settled",
               "settledAt": iso(-Duration::minutes(1))})
    }
}

fn thread_id(world: &mut World, title: &str) -> Outcome<String> {
    Ok(id_of_key(&key_of(world, title)?).to_owned())
}

/// The titles the palette lists as threads.
fn listed(world: &mut World) -> Outcome<Vec<String>> {
    let threads = rows(world)?.into_iter().filter(|row| row.kind == "thread");
    Ok(threads.map(|row| row.title).collect())
}

pub fn register(steps: &mut Steps) {
    // What choosing a project opens.
    steps.step(
        &format!("the project {Q} has the thread {Q}"),
        |world, c, _| {
            if !world.mc.projects.contains_key(&c[0]) {
                add_project(world, &c[0]);
            }
            add_thread(world, &c[1], json!({"projectId": c[0]}), false)?;
            Ok(())
        },
    );
    steps.step(
        &format!("a subagent of {Q} and a side chat on it were updated after its last message"),
        |world, c, _| {
            let parent = thread_id(world, &c[0])?;
            for (title, relationship, side_chat) in [
                ("Check the links", "subagent", false),
                ("What is a slug?", "fork", true),
            ] {
                let row = json!({"projectId": PROJECT,
                    "lineage": lineage(relationship, &parent, side_chat)});
                add_thread(world, title, row, false)?;
            }
            Ok(())
        },
    );
    steps.step(
        "the two newest main threads are settled and snoozed respectively",
        |world, _, _| {
            for title in ["Older intro", "Latest intro"] {
                add_thread(world, title, json!({"projectId": PROJECT}), false)?;
            }
            for (title, snoozed) in [("Snoozed intro", true), ("Settled intro", false)] {
                let row = parked(world, snoozed);
                add_thread(world, title, row, false)?;
            }
            Ok(())
        },
    );
    steps.step(
        "every main thread in the project is settled or snoozed",
        |world, _, _| {
            for (title, snoozed) in [("Snoozed intro", true), ("Settled intro", false)] {
                let row = parked(world, snoozed);
                add_thread(world, title, row, false)?;
            }
            // Not a main thread, so not one to open either.
            let parent = thread_id(world, "Settled intro")?;
            let row = json!({"projectId": PROJECT, "lineage": lineage("subagent", &parent, false)});
            add_thread(world, "Check the intro", row, false)?;
            Ok(())
        },
    );
    steps.step(
        "the user chooses the project from the command palette",
        |world, _, _| {
            search(world, PROJECT)?;
            let row = rows(world)?
                .iter()
                .position(|row| row.kind == "project" && row.title == PROJECT);
            let Some(row) = row else {
                fail!("{}", describe(world));
            };
            let ran = act(world, |p, engine| p.run(engine, row as i32))?;
            expect!(ran, "{}", describe(world));
            world.sync()
        },
    );
    steps.step("its most recent active main thread opens", |world, _, _| {
        let route = world.state("route");
        expect!(
            at(&route, "kind") == "thread" && at(&route, "title") == "Latest intro",
            "the route is {}",
            show(&route)
        );
        Ok(())
    });
    steps.step("a new thread opens in that project", |world, _, _| {
        let route = world.state("route");
        let draft = drafts::draft(world.engine(), &text(&route["draftId"]));
        expect!(
            at(&route, "kind") == "draft" && draft.is_some_and(|d| d.project_id == PROJECT),
            "the route is {}",
            show(&route)
        );
        Ok(())
    });

    // Which threads a search finds.
    steps.step(
        &format!("{Q} started the subagent thread {Q}"),
        |world, c, _| {
            add_thread(world, &c[0], json!({}), false)?;
            let parent = thread_id(world, &c[0])?;
            let row = json!({"lineage": lineage("subagent", &parent, false)});
            add_thread(world, &c[1], row, false)?;
            Ok(())
        },
    );
    steps.step(&format!("{Q} is a fork of {Q}"), |world, c, _| {
        let parent = thread_id(world, &c[1])?;
        let row = json!({"lineage": lineage("fork", &parent, false)});
        add_thread(world, &c[0], row, false)?;
        Ok(())
    });
    steps.step(
        &format!("{Q} and {Q} are listed and {Q} is not"),
        |world, c, _| {
            let titles = listed(world)?;
            expect!(
                titles.contains(&c[0]) && titles.contains(&c[1]) && !titles.contains(&c[2]),
                "{}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is not among the recent threads either"),
        |world, c, _| {
            super::add_project::set_query(world, "")?;
            let recent: Vec<String> = rows(world)?
                .into_iter()
                .filter(|row| row.group == "Recent Threads")
                .map(|row| row.title)
                .collect();
            // The fork is as recent, and there.
            expect!(
                recent.iter().any(|title| title == "Checkout fork") && !recent.contains(&c[0]),
                "{}",
                describe(world)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is linked to pull request (\\d+) {Q} of {Q}"),
        |world, c, _| {
            let id = thread_id(world, &c[0])?;
            let number: i64 = c[1].parse().unwrap_or(0);
            let Some(row) = world.mc.threads.get_mut(&id) else {
                fail!("the MC has no thread {id}");
            };
            row["pullRequests"] = json!([{
                "number": number,
                "repository": c[3],
                "url": format!("https://github.com/{}/pull/{number}", c[3]),
                "source": "manual",
                "snapshot": {"title": c[2]},
            }]);
            let row = row.clone();
            world.mc.send_row(&id, &row);
            world.sync()
        },
    );
    steps.step(&format!("{Q} is found"), |world, c, _| {
        let titles = found(world);
        expect!(
            titles == [c[0].clone()],
            "the search finds {}",
            titles.join(", ")
        );
        Ok(())
    });
    steps.step(
        &format!("a thread {Q} in project {Q} runs on the flat temporary branch {Q}"),
        |world, c, _| {
            add_project(world, &c[1]);
            let row = json!({"projectId": c[1], "branch": c[2]});
            add_thread(world, &c[0], row, false)?;
            // One that names what is typed, so a search is seen to work.
            let row = json!({"projectId": c[1], "branch": "main"});
            add_thread(world, "Leave t3", row, false)?;
            Ok(())
        },
    );
    steps.step(
        &format!("the user searches (?:threads )?for {Q} or {Q}"),
        |world, c, _| {
            let mut searches = Vec::new();
            for query in c {
                search_threads(world, query)?;
                searches.push((query.clone(), found(world)));
            }
            world.part::<Searches>().found = searches;
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is not matched by its temporary branch prefix"),
        |world, _, _| {
            for (query, titles) in &world.part::<Searches>().found {
                expect!(
                    titles == &["Leave t3"],
                    "\"{query}\" finds {}",
                    titles.join(", ")
                );
            }
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is found by the hex part of its branch"),
        |world, c, _| {
            for (query, titles) in &world.part::<Searches>().found {
                expect!(
                    titles == &[c[0].clone()],
                    "\"{query}\" finds {}",
                    titles.join(", ")
                );
            }
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} has a message containing {Q}"),
        |world, c, _| {
            let id = thread_id(world, &c[0])?;
            let environment = world.mc.environment_id.clone();
            say_on(
                &mut world.mc,
                &environment,
                &id,
                &format!("The {} flow", c[1]),
            );
            Ok(())
        },
    );

    // What a row says of it.
    steps.step(
        &format!(
            "a thread whose (branch|linked pull request) contains {Q} and whose title does not"
        ),
        |world, c, _| {
            let row = if c[0] == "branch" {
                json!({"branch": c[1]})
            } else {
                json!({"pullRequests": [{
                    "number": 42,
                    "repository": "acme/shop",
                    "url": "https://github.com/acme/shop/pull/42",
                    "source": "manual",
                    "snapshot": {"title": format!("Add {} stripes", c[1])},
                }]})
            };
            add_thread(world, "Tidy", row, false)?;
            Ok(())
        },
    );
    steps.step(&format!("its row says {Q}"), |world, c, _| {
        let that = that(world);
        let row = rows(world)?.into_iter().find(|row| row.id == that);
        expect!(
            row.is_some_and(|row| row.reason == c[0]),
            "{}",
            describe(world)
        );
        Ok(())
    });
}
