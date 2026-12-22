//! Hosts that are slow or out of reach (features/connections/
//! connection-health.feature): an MC slow to describe the user's session
//! (upstream #25526), and a search across the cluster while one member
//! retries (upstream #25703).

use hal_c2_shell::auth_session::WAITS_MS;
use hal_c2_shell::controllers::navigation::{Navigation, Route};
use hal_c2_shell::controllers::palette::Palette;
use hal_c2_shell::{schedule, store};
use serde_json::{Value, json};

use super::connection_health::reconnect;
use super::files_identity::{
    answer_sessions, describe_environment, hold_sessions, machine, mark, refuse_sessions,
    sessions_asked, settings_writes,
};
use super::palette::{say_on, searched_on};
use super::pull_request_list::{self as prs, list_on, listed_on};
use super::thread_menu::thread;
use super::thread_search;
use crate::harness::{Outcome, Q, Steps, show, text};
use crate::world::World;
use crate::{expect, fail};

/// What the shell says while the session was never described.
const UNDESCRIBED: &str = "This environment did not describe your session within 60 seconds. Open settings again to ask it again.";
/// What it says once the MC refuses to describe it.
const REFUSED: &str = "This environment refused to describe your session: This session may not be described. Open settings again to ask it again.";

#[derive(Default)]
struct Slow {
    /// How long the MC takes to describe the session, in ms.
    session_ms: u64,
    /// The member that retries, and how often it was asked before it came
    /// back.
    member: String,
    searched: usize,
    listed: usize,
}

fn slow(world: &mut World) -> &mut Slow {
    world.part::<Slow>()
}

/// Why the MC's own icon cannot change, or "".
fn lock(world: &World) -> String {
    let own = world.mc.environment_id.clone();
    text(&machine(world, &own)["lock"])
}

/// When the session read's running wait runs out, in ms from now.
fn session_wait(world: &World) -> Option<u64> {
    let engine = world.engine();
    schedule::pending(engine)
        .iter()
        .find(|(name, _)| *name == "session read")
        .map(|&(_, due)| {
            due.saturating_since(engine.now())
                .as_micros()
                .div_ceil(1000) as u64
        })
}

fn wait_asked(world: &mut World, count: usize) -> Outcome {
    world.wait_for_with(
        move |w| sessions_asked(&w.mc) >= count,
        move |w| {
            format!(
                "the session to be asked for {count} times; it was {}",
                sessions_asked(&w.mc)
            )
        },
    )
}

/// Leaves settings and opens them again.
fn reopen_settings(world: &mut World) -> Outcome {
    world.with::<Navigation, _>(|n, engine| n.open(engine, Route::Home))?;
    world.sync()?;
    world.dispatch("settings.open", Value::Null)?;
    world.sync()
}

fn expect_lock(world: &mut World, wanted: &'static str) -> Outcome {
    world.wait_for_with(
        move |w| lock(w) == wanted,
        move |w| format!("the icon's lock to be \"{wanted}\"; it is \"{}\"", lock(w)),
    )
}

/// The pull requests page, as published.
fn page(world: &World) -> Value {
    prs::page(world)
}

fn page_environment(world: &World, id: &str) -> Value {
    page(world)["environments"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|e| text(&e["id"]) == id)
        .cloned()
        .unwrap_or(Value::Null)
}

fn searching(world: &World) -> bool {
    world
        .with::<Palette, _>(|p, _| p.searching())
        .unwrap_or(true)
}

fn retrying(world: &World, member: &str) -> bool {
    store::with(world.engine(), |s| {
        !s.environment_online(member) && s.environment_trying(member)
    })
}

pub fn register(steps: &mut Steps) {
    // A host slow to describe the user's session.
    steps.step(
        "the environment takes (\\d+) seconds to describe the user's session",
        |world, c, _| {
            let seconds: u64 = c[0].parse().unwrap_or(0);
            describe_environment(world, "laptop", true)?;
            hold_sessions(&mut world.mc);
            slow(world).session_ms = seconds * 1000;
            Ok(())
        },
    );
    steps.step(
        "the client asks again with a longer wait, up to (\\d+) seconds",
        |world, c, _| {
            let most: u64 = c[0].parse().unwrap_or(0);
            let takes = slow(world).session_ms;
            // Settings opening asked.
            wait_asked(world, 1)?;
            let mut waited = 0;
            let mut last = 0;
            for (attempt, _) in WAITS_MS.iter().enumerate() {
                let Some(wait) = session_wait(world) else {
                    fail!("the session is not waited for (attempt {})", attempt + 1);
                };
                expect!(
                    wait > last && wait <= most * 1000,
                    "attempt {} waits {wait} ms, after {last} ms",
                    attempt + 1
                );
                // Changeable all the while.
                expect!(
                    lock(world).is_empty(),
                    "the icon is locked: {}",
                    lock(world)
                );
                if waited + wait > takes {
                    break;
                }
                world.advance(wait)?;
                waited += wait;
                last = wait;
                wait_asked(world, attempt + 2)?;
            }
            expect!(last > 0, "the session was not asked for again");
            // The answer, when the host gives it.
            world.advance(takes - waited)?;
            answer_sessions(&mut world.mc);
            world.wait_for("the session read to settle", |w| session_wait(w).is_none())
        },
    );
    steps.step(
        "settings stay changeable once the session arrives",
        |world, _, _| {
            let own = world.mc.environment_id.clone();
            expect!(
                lock(world).is_empty(),
                "the icon is locked: {}",
                lock(world)
            );
            let writes = settings_writes(world);
            mark(world, &own, "server")?;
            world.wait_for_with(
                move |w| text(&machine(w, &own)["kind"]) == "server",
                |w| {
                    let own = w.mc.environment_id.clone();
                    format!("the icon to change; it is {}", show(&machine(w, &own)))
                },
            )?;
            expect!(
                settings_writes(world) > writes,
                "the settings were not written"
            );
            Ok(())
        },
    );
    steps.step(
        "only a session that is still unanswered after (\\d+) seconds, or refused, is reported as a failure",
        |world, c, _| {
            let most: u64 = c[0].parse().unwrap_or(0);
            // Another connection is another session: one that never answers.
            hold_sessions(&mut world.mc);
            reconnect(world)?;
            world.wait_for("the client to be connected again", |w| w.client_ready())?;
            expect_lock(world, "")?;
            let asked = sessions_asked(&world.mc);
            reopen_settings(world)?;
            wait_asked(world, asked + 1)?;
            for attempt in 0..WAITS_MS.len() {
                let Some(wait) = session_wait(world) else {
                    fail!("the session is not waited for (attempt {})", attempt + 1);
                };
                // Not a failure until the last wait has run out.
                world.advance(wait - 1)?;
                expect!(
                    lock(world).is_empty(),
                    "reported {} ms into attempt {}: {}",
                    wait - 1,
                    attempt + 1,
                    lock(world)
                );
                world.advance(1)?;
                if attempt + 1 < WAITS_MS.len() {
                    wait_asked(world, asked + attempt + 2)?;
                } else {
                    expect!(wait == most * 1000, "the last attempt waits {wait} ms");
                }
            }
            expect_lock(world, UNDESCRIBED)?;
            // The ones still out answer too late to count; a refusal is a
            // failure at once.
            refuse_sessions(&mut world.mc, true);
            answer_sessions(&mut world.mc);
            reopen_settings(world)?;
            // Opening asks again, so the failure goes while it does.
            wait_asked(world, asked + WAITS_MS.len() + 1)?;
            expect_lock(world, REFUSED)?;
            expect!(
                session_wait(world).is_none(),
                "a refused session is asked for again"
            );
            // Once it answers, the icon can change again.
            refuse_sessions(&mut world.mc, false);
            reopen_settings(world)?;
            expect_lock(world, "")
        },
    );

    // A search across the cluster while one member retries.
    steps.step(
        &format!("{Q} failed to connect and is retrying"),
        |world, c, _| {
            let member = c[0].clone();
            slow(world).member = member.clone();
            let own = world.mc.environment_id.clone();
            // What each one has, and what it gave while it was up.
            world.mc.join_named(&member);
            world.mc.send_peer_row(
                &member,
                "thread-installer",
                &thread(
                    "thread-installer",
                    "Ship the installer",
                    "admin",
                    "2026-09-23T09:30:00Z",
                ),
            );
            say_on(
                &mut world.mc,
                &member,
                "thread-installer",
                "deploy it to the lab",
            );
            world.mc.send_row(
                "thread-dark",
                &thread(
                    "thread-dark",
                    "Add dark mode",
                    "shop",
                    "2026-09-23T09:00:00Z",
                ),
            );
            say_on(&mut world.mc, &own, "thread-dark", "deploy behind a flag");
            list_on(&mut world.mc, &own, "acme/web", 12, "Add dark mode");
            list_on(
                &mut world.mc,
                &member,
                "lab/installer",
                41,
                "Sign the installer",
            );
            world.sync()?;
            thread_search::search(world, "deploy")?;
            let found = thread_search::found(world);
            expect!(
                found.iter().any(|t| t == "Ship the installer"),
                "the search found {}",
                found.join(", ")
            );
            world.with::<Palette, _>(|p, engine| p.dismiss(engine))?;
            prs::open_page(world)?;
            prs::expect_listed(world, &["acme/web#12", "lab/installer#41"])?;
            world.dispatch("settings.open", Value::Null)?;
            // Down, and the cluster still trying.
            world.mc.set_online(&member, false);
            world.wait_for("the member to be retrying", move |w| retrying(w, &member))
        },
    );
    steps.step(
        "the user searches threads or pull requests, or refreshes the pull request list",
        |world, _, _| {
            let member = slow(world).member.clone();
            let searched = searched_on(&world.mc, &member);
            let listed = listed_on(&world.mc, &member);
            slow(world).searched = searched;
            slow(world).listed = listed;
            prs::open_page(world)?;
            world.dispatch("pullRequestList.refresh", json!({}))?;
            world.sync()?;
            thread_search::search(world, "deploy")
        },
    );
    steps.step(
        "the results of the other environments are shown and the search stops loading",
        |world, _, _| {
            world.wait_for_with(
                |w| page(w)["loading"] != true && !searching(w),
                |w| format!("the searches to finish; the page is {}", show(&page(w))),
            )?;
            let found = thread_search::found(world);
            expect!(
                found.iter().any(|t| t == "Add dark mode"),
                "the search found {}",
                found.join(", ")
            );
            let listed = prs::listed(world);
            expect!(
                listed.iter().any(|l| l == "acme/web#12"),
                "the page lists {}",
                listed.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        &format!("{Q} is listed as unreachable for that search"),
        |world, c, _| {
            let status = world.with::<Palette, _>(|p, engine| p.status(engine))?;
            expect!(
                status == format!("Not searched (offline): {}", c[0]),
                "the palette says \"{status}\""
            );
            let entry = page_environment(world, &c[0]);
            let problems = show(&page(world)["problems"]);
            expect!(
                text(&entry["status"]) == "offline"
                    && problems.contains(&format!("{} cannot be reached", c[0])),
                "the page shows {} with the problems {problems}",
                show(&entry)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("results {Q} gave before, live or cached, stay shown"),
        |world, _, _| {
            let found = thread_search::found(world);
            expect!(
                found.iter().any(|t| t == "Ship the installer"),
                "the search found {}",
                found.join(", ")
            );
            let listed = prs::listed(world);
            expect!(
                listed.iter().any(|l| l == "lab/installer#41"),
                "the page lists {}",
                listed.join(", ")
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the search runs again on {Q} once it connects"),
        |world, c, _| {
            let member = c[0].clone();
            let (searched, listed) = (slow(world).searched, slow(world).listed);
            world.mc.set_online(&member, true);
            world.wait_for_with(
                {
                    let member = member.clone();
                    move |w| {
                        searched_on(&w.mc, &member) > searched
                            && listed_on(&w.mc, &member) > listed
                    }
                },
                move |w| {
                    format!(
                        "{member} to be searched again; it was searched {} times and listed {} times",
                        searched_on(&w.mc, &member),
                        listed_on(&w.mc, &member)
                    )
                },
            )?;
            world.wait_for("the searches to finish", |w| {
                page(w)["loading"] != true && !searching(w)
            })?;
            let status = world.with::<Palette, _>(|p, engine| p.status(engine))?;
            expect!(status.is_empty(), "the palette says \"{status}\"");
            Ok(())
        },
    );
}
