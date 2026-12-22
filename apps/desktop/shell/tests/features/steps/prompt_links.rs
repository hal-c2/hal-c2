//! Prompt links (composer/prompt-links.feature): a `hal-c2://` link opens a
//! draft holding its prompt, unsent, and nothing else it says is followed.
//! Each surface opens a link as its system does (surface::open_link).

use hal_c2_shell::controllers::drafts;
use hal_c2_shell::controllers::navigation::{self, Route};
use hal_c2_shell::controllers::workspace;
use serde_json::{Value, json};

use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail, surface};

/// The prompt the outline's links carry.
const PROMPT: &str = "Add a dark mode";

/// What a draft runs with, read after the plain link and again after the
/// one asking for more.
#[derive(Default)]
struct Before(Option<(String, Value)>);

/// The link to a new thread in the project of `repo` with `prompt`, and
/// `extra` parameters after.
pub(crate) fn new_link(repo: &str, prompt: &str, extra: &str) -> String {
    let query: String = url::form_urlencoded::Serializer::new(String::new())
        .append_pair("prompt", prompt)
        .append_pair("repo", repo)
        .finish();
    format!("hal-c2://new?{query}{extra}")
}

/// The parameters a link adds to ask for `setting`, in every spelling a
/// link writer might reach for.
fn asking_for(setting: &str) -> Outcome<&'static str> {
    Ok(match setting {
        "full access" => "&runtimeMode=full-access&access=full-access&approval=never",
        "the branch \"release\"" => "&branch=release&baseBranch=release",
        "a new worktree" => "&envMode=worktree&worktree=new&workspace=worktree",
        other => fail!("no link asks for {other}"),
    })
}

/// The key the MC gives a checkout of `repo` (`HalC2.Projects`), which always
/// names the host: a scenario's `owner/name` is GitHub's.
fn canonical_key(repo: &str) -> String {
    if repo.matches('/').count() == 1 {
        format!("github.com/{repo}")
    } else {
        repo.to_owned()
    }
}

/// The draft the window shows, by its id.
fn shown_draft(world: &mut World) -> Outcome<String> {
    world.sync()?;
    match navigation::shown(world.engine()) {
        Route::Draft(id) => Ok(id),
        other => fail!("the app shows {other:?}, not a draft"),
    }
}

/// What the draft `id` runs with, by the scenario's name for it.
fn kept(world: &World, id: &str, what: &str) -> Outcome<Value> {
    let composer = world.state("composer");
    expect!(
        text(&composer["target"]) == id,
        "the composer is on {}, not the draft {id}",
        text(&composer["target"])
    );
    let checkout = workspace::checkout(world.engine(), id);
    Ok(match what {
        "access mode" => json!([composer["runtimeMode"], composer["interactionMode"]]),
        "branch" => json!([checkout.branch, checkout.start_from_origin]),
        "workspace choice" => json!([checkout.env_mode, checkout.worktree_path]),
        other => fail!("a draft keeps no {other}"),
    })
}

/// The thread titled `title` on the MC, by its id.
fn thread_id(world: &World, title: &str) -> Option<String> {
    world
        .mc
        .threads
        .iter()
        .find(|(_, row)| row["title"] == title)
        .map(|(id, _)| id.clone())
}

/// The thread titled `title` in the project "shop", made when the MC has
/// none.
fn have_thread(world: &mut World, title: &str) -> Outcome<String> {
    if let Some(id) = thread_id(world, title) {
        return Ok(id);
    }
    let id = format!("thread-{}", world.mc.threads.len() + 1);
    crate::steps::project::add_thread(world, &id, json!({"title": title, "projectId": "shop"}))?;
    Ok(id)
}

fn thread_key(world: &World, id: &str) -> String {
    format!("{}:{id}", world.mc.environment_id)
}

pub fn register(steps: &mut Steps) {
    steps.step(
        &format!("the user's client is connected to {Q}"),
        |world, c, _| surface::connect_to(world, &c[0]),
    );
    steps.step(
        &format!("{Q} has the project {Q} from the repository (\\S+)"),
        |world, c, _| {
            expect!(
                c[0] == world.mc.label,
                "the client is connected to {}",
                world.mc.label
            );
            let (name, key) = (&c[1], canonical_key(&c[2]));
            let row = json!({
                "id": name, "title": name, "workspaceRoot": format!("/work/{name}"),
                "scripts": [], "createdAt": "2026-09-01T09:00:00Z",
                "updatedAt": "2026-09-01T09:00:00Z",
                "repositoryIdentity": {
                    "canonicalKey": key, "rootPath": format!("/work/{name}"),
                    "displayName": key.split_once('/').map_or(key.as_str(), |(_, p)| p),
                    "name": key.rsplit('/').next().unwrap_or(name),
                },
            });
            world.mc.projects.insert(name.clone(), row.clone());
            world.mc.send_row_of(name, &row, "project");
            world.sync()
        },
    );

    steps.step(&format!("the user opens the link {Q}"), |world, c, _| {
        surface::open_link(world, &c[0])
    });
    steps.step(
        &format!("a new thread draft in {Q} holds {Q}"),
        |world, c, _| {
            let id = shown_draft(world)?;
            let Some(draft) = drafts::draft(world.engine(), &id) else {
                fail!("the app has no draft {id}");
            };
            expect!(
                draft.project_id == c[0] && draft.text == c[1],
                "the draft is in {} and holds {:?}; the toasts are {}",
                draft.project_id,
                draft.text,
                show(&world.state("toasts"))
            );
            let composer = world.state("composer");
            expect!(
                text(&composer["target"]) == id && text(&composer["text"]) == c[1],
                "the composer shows {}",
                show(&composer)
            );
            world.draft_id = id;
            Ok(())
        },
    );
    steps.step("nothing is sent until the user sends it", |world, _, _| {
        world.sync()?;
        for command in &world.mc.commands {
            let kind = text(&command["type"]);
            expect!(
                kind != "message.dispatch" && kind != "thread.create" && !kind.contains("turn"),
                "the link sent {}",
                show(command)
            );
        }
        Ok(())
    });

    steps.step(
        &format!("the user opens a prompt link for {Q} that also asks for (.+)"),
        |world, c, _| {
            let extra = asking_for(&c[1])?;
            // The same prompt first without the ask: what the draft runs
            // with when no link asks for anything.
            surface::open_link(world, &new_link(&c[0], PROMPT, ""))?;
            let id = shown_draft(world)?;
            let what = match c[1].as_str() {
                "full access" => "access mode",
                "a new worktree" => "workspace choice",
                _ => "branch",
            };
            let before = kept(world, &id, what)?;
            // Emptied, so the prompt is back only if the second link opened.
            let revision = world.next_edit;
            world.next_edit += 1;
            world.dispatch(
                "composer.text.set",
                json!({"target": id, "edit": {"clientId": "qml", "revision": revision},
                       "text": "", "cursor": 0}),
            )?;
            world.part::<Before>().0 = Some((id, before));
            surface::open_link(world, &new_link(&c[0], PROMPT, extra))
        },
    );
    steps.step("the draft keeps the user's own (.+)", |world, c, _| {
        let id = shown_draft(world)?;
        let Some((before_id, before)) = world.part::<Before>().0.clone() else {
            fail!("no link was opened before");
        };
        expect!(
            id == before_id,
            "the link opened the draft {id}, not {before_id}"
        );
        let held = drafts::draft(world.engine(), &id).map(|d| d.text);
        expect!(
            held.as_deref() == Some(PROMPT),
            "the draft holds {held:?}, not the link's prompt"
        );
        let after = kept(world, &id, &c[0])?;
        expect!(
            after == before,
            "the {} was {}, and after the link is {}",
            c[0],
            show(&before),
            show(&after)
        );
        Ok(())
    });

    steps.step(
        &format!("the user has written {Q} in the composer of {Q}"),
        |world, c, _| {
            let id = have_thread(world, &c[1])?;
            let key = thread_key(world, &id);
            surface::open_link(world, &navigation::thread_link(&key))?;
            let revision = world.next_edit;
            world.next_edit += 1;
            let cursor = c[0].encode_utf16().count();
            world.dispatch(
                "composer.text.set",
                json!({"target": key, "edit": {"clientId": "qml", "revision": revision},
                       "text": c[0], "cursor": cursor}),
            )?;
            world.sync()
        },
    );
    steps.step(
        &format!("the user opens a link to {Q} with the prompt {Q}"),
        |world, c, _| {
            let Some(id) = thread_id(world, &c[0]) else {
                fail!("the MC has no thread {}", c[0]);
            };
            let query: String = url::form_urlencoded::Serializer::new(String::new())
                .append_pair("prompt", &c[1])
                .finish();
            let link = format!(
                "{}?{query}",
                navigation::thread_link(&thread_key(world, &id))
            );
            surface::open_link(world, &link)
        },
    );
    steps.step(
        &format!("the user is asked before {Q} is replaced"),
        |world, c, _| {
            world.sync()?;
            let question = world.state("confirmation");
            expect!(
                question.is_object() && text(&question["confirmLabel"]) == "Replace draft",
                "no one asks; the question is {}",
                show(&question)
            );
            let composer = world.state("composer");
            expect!(
                text(&composer["text"]) == c[0],
                "the composer already holds {:?}",
                text(&composer["text"])
            );
            Ok(())
        },
    );
    steps.step(&format!("the composer still holds {Q}"), |world, c, _| {
        world.sync()?;
        let composer = world.state("composer");
        expect!(
            text(&composer["text"]) == c[0],
            "the composer holds {:?}",
            text(&composer["text"])
        );
        let question = world.state("confirmation");
        expect!(
            question.is_null(),
            "the question is still open: {}",
            show(&question)
        );
        Ok(())
    });
}
