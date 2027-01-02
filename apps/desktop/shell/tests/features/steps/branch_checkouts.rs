//! A branch and the checkout it is out in, for a project that is a folder of
//! its repository (source-control/refs-and-branches.feature): picking the
//! project's own branch keeps its thread in that folder, or takes it back
//! there from a worktree.

use hal_c2_shell::controllers::navigation::{Navigation, Route};
use serde_json::{Value, json};

use super::terminal::{active_terminal, terminal_attach, terminal_calls_of};
use super::workspace::{FakeGit, Repo};
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

const THREAD: &str = "t-package";
const WORKTREE: &str = "/work/worktrees/tax";

/// The top folder of the project's checkout, as git names it.
#[derive(Default)]
struct Checkout(String);

fn workspace(world: &World) -> Value {
    world.state("workspace")
}

fn folder(world: &World, project: &str) -> String {
    text(&world.mc.projects[project]["workspaceRoot"])
}

/// The folder the thread's project is in.
fn own_folder(world: &World) -> String {
    folder(world, &text(&world.mc.threads[THREAD]["projectId"]))
}

/// Shows a thread of `project` whose agent has a session, on `branch` in
/// `worktree` (empty: the project's folder).
fn show_thread(world: &mut World, project: &str, branch: &str, worktree: &str) -> Outcome {
    let mut row = json!({
        "id": THREAD, "title": "Cart", "projectId": project, "branch": branch,
        "activeProviderThreadId": "agent-session",
        "createdAt": "2026-09-23T09:00:00Z", "updatedAt": "2026-09-23T09:00:00Z",
    });
    if !worktree.is_empty() {
        row["worktreePath"] = json!(worktree);
    }
    world.mc.threads.insert(THREAD.into(), row.clone());
    world.mc.send_row(THREAD, &row);
    let key = format!("{}:{THREAD}", world.mc.environment_id);
    let route = Route::Thread(key.clone());
    world.with::<Navigation, _>(|n, engine| n.open(engine, route))?;
    world.wait_for_with(
        |w| workspace(w)["threadKey"] == key && workspace(w)["branch"] == branch,
        |w| {
            format!(
                "the thread on {branch}; the header shows {}",
                show(&workspace(w))
            )
        },
    )?;
    world.dispatch("terminal.toggle", json!({}))?;
    world.sync()?;
    runs_in(
        world,
        if worktree.is_empty() {
            None
        } else {
            Some(worktree)
        },
    )
}

/// The checkouts of the project's repository: its own, on `current`, and a
/// worktree on "feature/tax".
fn check_out(world: &mut World, project: &str, current: &str) {
    let top = world.part::<Checkout>().0.clone();
    let folder = folder(world, project);
    let own = Repo {
        branches: vec![current.to_owned(), "feature/tax".to_owned()],
        current: current.to_owned(),
        default_branch: "main".to_owned(),
        worktrees: [
            (current.to_owned(), top),
            ("feature/tax".to_owned(), WORKTREE.to_owned()),
        ]
        .into(),
        ..Repo::default()
    };
    let worktree = Repo {
        current: "feature/tax".to_owned(),
        ..own.clone()
    };
    let repos = &mut world.mc.part::<FakeGit>().repos;
    repos.insert(folder, own);
    repos.insert(WORKTREE.to_owned(), worktree);
}

/// The terminal shown runs in the worktree, or in the project's folder
/// without one.
fn runs_in(world: &mut World, worktree: Option<&str>) -> Outcome {
    let cwd = worktree.map_or_else(|| own_folder(world), str::to_owned);
    world.wait_for_with(
        |w| {
            terminal_attach(w, THREAD, &active_terminal(w)).is_some_and(|input| {
                input["cwd"] == cwd && input["worktreePath"].as_str() == worktree
            })
        },
        |w| {
            let id = active_terminal(w);
            format!(
                "the terminal to run in {cwd}; \"{id}\" was opened with {}",
                terminal_attach(w, THREAD, &id).map_or_else(|| "nothing".into(), |i| show(&i))
            )
        },
    )
}

/// The thread is on "main" in `wanted`, its project's folder, for the MC and
/// for the user.
fn works_in_folder(world: &mut World, wanted: &str) -> Outcome {
    let folder = own_folder(world);
    expect!(
        folder.ends_with(&format!("/{wanted}")),
        "the project is in {folder}"
    );
    world.wait_for_with(
        |w| {
            let state = workspace(w);
            let row = &w.mc.threads[THREAD];
            row["branch"] == "main"
                && row["worktreePath"].is_null()
                && state["branch"] == "main"
                && text(&state["worktreePath"]).is_empty()
                && state["branchSwitchPending"].as_bool() != Some(true)
        },
        |w| {
            format!(
                "the thread on main in {folder}; the MC has {}, the header shows {}",
                show(&w.mc.threads[THREAD]),
                show(&workspace(w))
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the project {Q} is the folder {Q} inside the repository {Q}"),
        |world, c, _| {
            let top = format!("/work/{}", c[2]);
            let row = json!({"id": c[0], "title": c[0], "scripts": [],
                             "workspaceRoot": format!("{top}/{}", c[1])});
            *world.part::<Checkout>() = Checkout(top);
            world.mc.projects.insert(c[0].clone(), row.clone());
            let name = world.mc.name.clone();
            world
                .mc
                .send_rows(&name, vec![json!([c[0], "project", row])]);
            world.sync()
        },
    );
    steps.step(
        &format!("a thread of {Q} works in the project folder, which is on {Q}"),
        |world, c, _| {
            check_out(world, &c[0], &c[1]);
            show_thread(world, &c[0], &c[1], "")
        },
    );
    steps.step(
        &format!("a thread of {Q} works in a worktree on {Q}, and the project folder is on {Q}"),
        |world, c, _| {
            check_out(world, &c[0], &c[2]);
            show_thread(world, &c[0], &c[1], WORKTREE)
        },
    );
    steps.step(
        &format!("the user picks {Q} from the thread's branches"),
        |world, c, _| {
            world.dispatch("workspace.branch.search", json!({"query": ""}))?;
            world.sync()?;
            let listed = workspace(world)["branches"]
                .as_array()
                .is_some_and(|b| b.iter().any(|b| b["name"] == c[0]));
            if !listed {
                fail!("the branch list is {}", show(&workspace(world)["branches"]));
            }
            let before = world.mc.commands.len();
            world.dispatch("workspace.branch.select", json!({"name": c[0]}))?;
            world.wait_for("the MC to be told of the pick", |w| {
                w.mc.commands[before..]
                    .iter()
                    .any(|command| command["type"] == "thread.metadata.update")
            })
        },
    );
    steps.step(
        &format!("the thread still works in {Q} and not in a worktree"),
        |world, c, _| works_in_folder(world, &c[0]),
    );
    steps.step(
        &format!("the thread works in {Q} again and not in a worktree"),
        |world, c, _| {
            works_in_folder(world, &c[0])?;
            // A terminal opened now starts there.
            world.dispatch("terminal.new", json!({}))?;
            world.sync()?;
            runs_in(world, None)
        },
    );
    steps.step(
        "its agent and terminal keep running there",
        |world, _, _| {
            let detached = world
                .mc
                .commands
                .iter()
                .any(|command| command["type"] == "provider-session.detach");
            expect!(!detached, "the agent's session was let go");
            expect!(
                terminal_calls_of(world, "terminal.close") == 0,
                "the terminal was closed"
            );
            runs_in(world, None)?;
            world.dispatch("terminal.new", json!({}))?;
            world.sync()?;
            runs_in(world, None)
        },
    );
}
