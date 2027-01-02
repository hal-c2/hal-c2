//! Choosing where a new task runs, on the phone (mobile/new-task.feature):
//! the project it is started in, from the picker the thread list's button
//! opens, and the branch, from the picker under the composer.

use hal_c2_shell::controllers::drafts;
use hal_c2_shell::controllers::workspace::{self as shell_workspace, Checkout};
use ljos::prelude::{ObjectId, Value as Js};
use serde_json::{Value as Json, json};

use crate::harness::{Outcome, Q, Steps, show, text};
use crate::phone::PhoneWorld;
use crate::phone::composer::{screen_texts, type_message};
use crate::phone::composer_phone::send_touched;
use crate::phone::terminal::toast_says;
use crate::phone::thread_menu_touch::drag_up;
use crate::phone::worktree::{pick_base, pick_new_worktree};
use crate::steps::add_project::{count, is_open as palette_open, prop, role_text};
use crate::steps::launch::{describe, last_launch, launch_calls, strategy};
use crate::steps::workspace::{FakeGit, fake_git_repo};
use crate::world::World;
use crate::{expect, fail};

/// The project folder of "shop", and another worktree of it.
const FOLDER: &str = "/work/shop";
const WORKTREE: &str = "/work/shop-worktrees/search";

/// What the task was set to before the user chose (a World part).
#[derive(Default)]
struct Before(Option<Checkout>);

fn workspace(world: &World) -> Json {
    world.state("workspace")
}

/// Where the task on screen will run, as the shell keeps it.
fn chosen(world: &World) -> Checkout {
    let draft = text(&world.state("route")["draftId"]);
    shell_workspace::checkout(world.engine(), &draft)
}

/// The branch the project folder is on, on the MC.
fn folder_branch(world: &mut World) -> String {
    world
        .mc
        .part::<FakeGit>()
        .repos
        .get(FOLDER)
        .map(|repo| repo.current.clone())
        .unwrap_or_default()
}

/// The branches the MC was asked to switch to.
fn switches(world: &World) -> Vec<Json> {
    world
        .mc
        .calls
        .iter()
        .filter(|rpc| rpc.method == "vcs.switchRef")
        .map(|rpc| rpc.payload.clone())
        .collect()
}

/// A new task in "shop", which is on "main" and has `branch` too; checked
/// out at `worktree`, when it is named.
fn task_beside(world: &mut World, branch: &str, worktree: Option<&str>) -> Outcome {
    fake_git_repo(world, FOLDER, &["main", branch], "main", "main");
    if let Some(worktree) = worktree {
        let (held, at) = (branch.to_owned(), worktree.to_owned());
        world.mc.on_rpc("vcs.listRefs", move |mc, rpc| {
            let query = text(&rpc.payload["query"]);
            let refs: Vec<Json> = [("main", FOLDER), (held.as_str(), at.as_str())]
                .iter()
                .filter(|(name, _)| name.contains(&query))
                .map(|(name, path)| {
                    json!({"name": name, "current": *name == "main",
                           "isDefault": *name == "main", "isRemote": false,
                           "worktreePath": path})
                })
                .collect();
            mc.reply(
                rpc,
                json!({"refs": refs, "isRepo": true, "hasPrimaryRemote": false,
                       "nextCursor": null, "totalCount": refs.len()}),
            );
            Ok(())
        });
    }
    world.open_draft("shop")?;
    world.wait_until(
        |w| w.state("route")["kind"] == "draft" && workspace(w)["branch"] == "main",
        |w| {
            format!(
                "a new task on main; the route is {}, the workspace {}",
                show(&w.state("route")),
                show(&workspace(w))
            )
        },
    )
}

/// The task's first message, sent by touch: the launch it asks the MC for.
fn started(world: &mut World) -> Outcome<Json> {
    type_message(world, "Add search")?;
    send_touched(world)?;
    last_launch(world)
}

/// The titles the project picker lists.
fn picker_rows(world: &World) -> Vec<String> {
    (0..count(world))
        .map(|row| role_text(world, row, "title"))
        .collect()
}

/// `only "x" is listed`, of the project picker.
pub(crate) fn only_project_listed(world: &mut World, title: &str) -> Outcome {
    let rows = picker_rows(world);
    expect!(rows == [title], "the picker lists {}", rows.join(", "));
    // Drawn as well: its row is on the screen, under a finger.
    expect!(
        world.texts().iter().any(|said| said == title),
        "the screen says: {}",
        screen_texts(world)
    );
    Ok(())
}

fn wait_picker(world: &mut World) -> Outcome {
    world.wait_until(
        |w| {
            palette_open(w)
                && w.find("commandPaletteSearch")
                    .is_some_and(|field| w.flag(field, "activeFocus"))
        },
        |w| format!("the project picker; the screen says: {}", screen_texts(w)),
    )
}

/// A new task in "shop" on screen, its composer ready.
fn open_task(world: &mut World) -> Outcome {
    world.open_draft("shop")?;
    world.wait_until(
        |w| w.state("route")["kind"] == "draft" && w.find("primaryAction").is_some(),
        |w| format!("a new task; the route is {}", show(&w.state("route"))),
    )
}

/// The list in the branch picker, known by the place it keeps.
fn branch_list(world: &World) -> Option<ObjectId> {
    let rows = world.find("branchPicker")?;
    let Js::Object(content) = world.read(rows, "contentItem") else {
        return None;
    };
    world.find_under(content, |engine, item| {
        !matches!(engine.read_by_name(item, "keptY"), Js::Undefined)
    })
}

/// How many branches the picker's list holds.
fn branches_listed(world: &World) -> i64 {
    branch_list(world).map_or(0, |list| world.read(list, "count").to_number() as i64)
}

pub fn register(steps: &mut Steps) {
    // ---- The project.
    steps.step(
        &format!("{Q} has the projects {Q} in {Q} and {Q} in {Q}"),
        |world, c, _| {
            expect!(world.mc.label == c[0], "the MC is {}", world.mc.label);
            for (title, folder) in [(&c[1], &c[2]), (&c[3], &c[4])] {
                let row = json!({
                    "id": title, "title": title,
                    "workspaceRoot": folder.replacen('~', "/home/dev", 1), "scripts": [],
                    "createdAt": "2026-09-01T09:00:00Z", "updatedAt": "2026-09-01T09:00:00Z",
                });
                world.mc.projects.insert(title.clone(), row.clone());
                world.mc.send_row_of(title, &row, "project");
            }
            world.sync()
        },
    );
    steps.step(
        &format!("the user searches the projects for {Q}"),
        |world, c, _| {
            // With several projects the list's button asks which.
            world.touch("newThread")?;
            wait_picker(world)?;
            let all = picker_rows(world);
            expect!(all.len() > 1, "the picker lists {}", all.join(", "));
            world.type_text(&c[0])?;
            let typed = c[0].clone();
            world.wait_until(
                |w| {
                    w.find("commandPaletteSearch")
                        .is_some_and(|field| w.text_of(field, "text") == typed)
                },
                |w| format!("the search typed; the screen says: {}", screen_texts(w)),
            )?;
            world.sync()
        },
    );
    steps.step("the user is told no projects match", |world, _, _| {
        let rows = picker_rows(world);
        expect!(rows.is_empty(), "the picker lists {}", rows.join(", "));
        told(world, "No matching projects.")
    });
    steps.step(
        "the user is asked to try a different name or folder",
        |world, _, _| told(world, "Try a different name or folder."),
    );

    steps.step(
        "the user has not opened or chosen a project on the phone",
        |world, _, _| {
            // Two machines' projects, and the thread list narrowed to none.
            world.wait_until(
                |w| w.state("route")["kind"] == "home" && w.find("newThread").is_some(),
                |w| format!("the thread list; the screen says: {}", screen_texts(w)),
            )
        },
    );
    // The phone's thread list has its own button, touched.
    steps.surface_step(
        "the user starts a new thread from the thread list",
        |world, _, _| {
            world.touch("newThread")?;
            world.sync()
        },
    );
    steps.step("the project picker opens", |world, _, _| {
        wait_picker(world)?;
        let rows = picker_rows(world);
        expect!(
            rows.len() > 1 && rows.iter().any(|title| title == "shop"),
            "the picker lists {}",
            rows.join(", ")
        );
        let route = world.state("route");
        expect!(route["kind"] == "home", "the route is {}", show(&route));
        Ok(())
    });
    steps.step(
        "the project picker opened for a new thread",
        |world, _, _| {
            world.touch("newThread")?;
            wait_picker(world)
        },
    );
    steps.step(
        "the user backs out of it without choosing",
        |world, _, _| {
            world.back()?;
            world.wait_until(
                |w| !palette_open(w),
                |w| format!("the picker to close; the screen says: {}", screen_texts(w)),
            )
        },
    );
    steps.step(
        "no draft is left open in a project nobody chose",
        |world, _, _| {
            world.sync()?;
            let route = world.state("route");
            expect!(route["kind"] == "home", "the route is {}", show(&route));
            let drafts = drafts::all(world.engine());
            expect!(drafts.is_empty(), "the phone keeps {} drafts", drafts.len());
            Ok(())
        },
    );

    // ---- What a task needs before it starts.
    steps.step(
        &format!("the user is writing a new task in {Q}"),
        |world, c, _| {
            expect!(c[0] == "shop", "no project {}", c[0]);
            open_task(world)
        },
    );
    steps.step("the prompt holds only spaces", |world, _, _| {
        type_message(world, "   ")
    });
    steps.step(
        "a new worktree is chosen with no base branch",
        |world, _, _| {
            // A repository with nothing committed has no branch to start from.
            fake_git_repo(world, FOLDER, &[], "", "");
            pick_new_worktree(world)?;
            type_message(world, "Add search")
        },
    );
    steps.step("the task is already being sent", |world, _, _| {
        type_message(world, "Add search")?;
        world.mc.hold("answers");
        send_touched(world)?;
        let asked = launch_calls(world).len();
        expect!(asked == 1, "the MC was asked for {asked} launches");
        Ok(())
    });
    steps.step("the task cannot be started yet", |world, _, _| {
        // Send takes no touch, or one that starts nothing more.
        let before = launch_calls(world).len();
        let button = world.item("primaryAction")?;
        if world.flag(button, "enabled") {
            world.touch_item(button)?;
        }
        world.sync()?;
        let asked = launch_calls(world).len();
        expect!(asked == before, "{} more launches", asked - before);
        let route = world.state("route");
        expect!(route["kind"] == "draft", "the route is {}", show(&route));
        Ok(())
    });

    // ---- The branch.
    steps.step(
        &format!("{Q} has more branches than one page holds"),
        |world, c, _| {
            expect!(c[0] == "shop", "no project {}", c[0]);
            let names: Vec<String> = (1..150).map(|n| format!("feature/{n:03}")).collect();
            let mut branches = vec!["main"];
            branches.extend(names.iter().map(String::as_str));
            fake_git_repo(world, FOLDER, &branches, "main", "main");
            open_task(world)
        },
    );
    steps.step(
        "the user opens the branch list of the new task",
        |world, _, _| {
            world.touch("branchButton")?;
            world.wait_until(
                |w| branches_listed(w) == 100,
                |w| {
                    format!(
                        "the first page of branches; {} are listed",
                        branches_listed(w)
                    )
                },
            )
        },
    );
    steps.step("the user scrolls to the end of the list", |world, _, _| {
        for _ in 0..40 {
            if branches_listed(world) > 100 {
                break;
            }
            let Some(list) = branch_list(world) else {
                fail!("no branch list; {}", screen_texts(world));
            };
            drag_up(world, list, 300.0)?;
        }
        Ok(())
    });
    steps.step("the next branches are listed", |world, _, _| {
        world.wait_until(
            |w| branches_listed(w) == 150,
            |w| format!("every branch; {} are listed", branches_listed(w)),
        )?;
        let pages = world.mc.part::<FakeGit>().ref_pages.clone();
        expect!(pages.ends_with(&[0, 100]), "the pages asked for: {pages:?}");
        let last = workspace(world)["branches"][149]["name"].clone();
        expect!(last == "feature/149", "the last branch is {last}");
        Ok(())
    });
    steps.step(
        &format!("{Q} is checked out in another worktree of {Q}"),
        |world, c, _| {
            expect!(c[1] == "shop", "no project {}", c[1]);
            task_beside(world, &c[0], Some(WORKTREE))
        },
    );
    steps.step(
        &format!("{Q} is not checked out anywhere"),
        |world, c, _| task_beside(world, &c[0], None),
    );
    steps.step(
        &format!("switching {Q} to {Q} fails with {Q}"),
        |world, c, _| {
            expect!(c[0] == "shop", "no project {}", c[0]);
            task_beside(world, &c[1], None)?;
            world.mc.part::<FakeGit>().refuse_switch = c[2].clone();
            Ok(())
        },
    );
    steps.step(
        &format!("the user chooses {Q} as the task's branch"),
        |world, c, _| {
            let before = chosen(world);
            world.part::<Before>().0 = Some(before);
            pick_base(world, &c[0])?;
            world.wait_until(
                |w| workspace(w)["branchSwitchPending"] != true,
                |w| {
                    format!(
                        "the choice to settle; the workspace is {}",
                        show(&workspace(w))
                    )
                },
            )
        },
    );
    steps.step("the task will run in that worktree", |world, _, _| {
        let set = chosen(world);
        expect!(
            set.worktree_path.as_deref() == Some(WORKTREE),
            "the task's worktree is {:?}",
            set.worktree_path
        );
        // Asked of the MC as well: what the first message starts.
        let launch = started(world)?;
        let asked = strategy(&launch);
        expect!(
            asked["type"] == "existing_worktree" && asked["worktreePath"] == WORKTREE,
            "the launch is {}",
            describe(&launch)
        );
        Ok(())
    });
    steps.step("no branch is switched", |world, _, _| {
        world.sync()?;
        let asked = switches(world);
        expect!(asked.is_empty(), "the MC was asked for {asked:?}");
        let on = folder_branch(world);
        expect!(on == "main", "the project folder is on {on}");
        Ok(())
    });
    steps.step(
        &format!("the project folder is switched to {Q}"),
        |world, c, _| {
            let asked = switches(world);
            expect!(
                asked.len() == 1
                    && asked[0]["cwd"] == FOLDER
                    && asked[0]["refName"] == c[0].as_str(),
                "the MC was asked for {asked:?}"
            );
            let on = folder_branch(world);
            expect!(on == c[0], "the project folder is on {on}");
            Ok(())
        },
    );
    steps.step("the task will run on it", |world, _, _| {
        let on = folder_branch(world);
        let set = chosen(world);
        expect!(
            set.branch.as_deref() == Some(on.as_str()) && set.worktree_path.is_none(),
            "the task is set to {:?} in {:?}",
            set.branch,
            set.worktree_path
        );
        let launch = started(world)?;
        let asked = strategy(&launch);
        expect!(
            asked["type"] == "root" && asked["branch"] == on.as_str(),
            "the launch is {}",
            describe(&launch)
        );
        Ok(())
    });
    steps.step(
        "the user is told the branch could not be switched and why",
        |world, _, _| {
            let why = world.mc.part::<FakeGit>().refuse_switch.clone();
            expect!(!why.is_empty(), "the scenario gave no reason");
            toast_says(world, "Failed to switch ref.")?;
            toast_says(world, &why)?;
            // On the screen, and not only in the shell's state.
            world.wait_until(
                move |w| w.texts().iter().any(|said| said.contains(&why)),
                |w| format!("the reason on screen, which says: {}", screen_texts(w)),
            )
        },
    );
    steps.step("the task keeps the branch it had", |world, _, _| {
        let Some(before) = world.part::<Before>().0.clone() else {
            fail!("the user chose no branch");
        };
        let set = chosen(world);
        expect!(
            set.branch == before.branch && set.worktree_path == before.worktree_path,
            "the task is set to {:?} in {:?}",
            set.branch,
            set.worktree_path
        );
        let shown = workspace(world);
        expect!(shown["branch"] == "main", "the task shows {}", show(&shown));
        let on = folder_branch(world);
        expect!(on == "main", "the project folder is on {on}");
        Ok(())
    });
}

/// The project picker says `wanted`.
fn told(world: &mut World, wanted: &str) -> Outcome {
    let said = prop(world, "emptyText")?;
    expect!(said.contains(wanted), "the picker says {said:?}");
    let said = wanted.to_owned();
    world.wait_until(
        move |w| w.texts().iter().any(|t| t.contains(&said)),
        |w| format!("the words on screen, which says: {}", screen_texts(w)),
    )
}
