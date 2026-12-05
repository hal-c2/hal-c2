//! The phone's Space screen (features/mobile/spaces.feature and the Space
//! steps that name its screen), mobile-qt's SpaceSteps: one step at a time
//! (the Spaces, a Space's pages, a page), opened and left as the user taps
//! and goes Back, and a page written from a thread awaited by it.

use serde_json::json;

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::{PHONE, PhoneWorld};
use crate::steps::space::{describe, id_of_space, with_space};
use crate::steps::space_fake as fake;
use crate::world::World;
use crate::{expect, fail};

/// The steps of the screen, from its first.
const ORDER: [&str; 8] = [
    "spaces", "pages", "images", "page", "deck", "comments", "history", "version",
];

/// The window's size before a step narrowed it (a TestWindow says none).
#[derive(Default)]
struct Window(Option<(f64, f64)>);

/// The step of the Space screen on show, "" when it is not.
pub fn shown(world: &World) -> String {
    world
        .find("spaceScreen")
        .map(|screen| world.text_of(screen, "view"))
        .unwrap_or_default()
}

fn expect_step(world: &mut World, wanted: &str) -> Outcome {
    world.wait_until(
        |w| shown(w) == wanted,
        |w| {
            format!(
                "the screen to show {wanted}, not \"{}\"; {}",
                shown(w),
                describe(w)
            )
        },
    )
}

fn space_id(world: &World) -> String {
    with_space(world, |s, _| s.space_id().to_owned()).unwrap_or_default()
}

/// The user takes Back until the screen shows `wanted`.
fn back_to(world: &mut World, wanted: &str) -> Outcome {
    let rank = |step: &str| ORDER.iter().position(|s| *s == step);
    while rank(&shown(world)) > rank(wanted) {
        let was = shown(world);
        world.back()?;
        world.wait_until(|w| shown(w) != was, |_| format!("Back to leave {was}"))?;
    }
    expect_step(world, wanted)
}

/// The Space screen, open and following the MC's Spaces, on the paired
/// phone: from home by its button.
pub fn open_spaces(world: &mut World) -> Outcome {
    // A shell the Background connected is already paired; one that is
    // not shows the pairing screen, and pairs.
    world.open()?;
    if text(&world.state("pairing")["phase"]) != "paired" {
        super::pairing::pair_with_environment(world, false)?;
    }
    world.wait_until(
        |w| text(&w.state("connection")["phase"]) == "connected",
        |w| format!("the connection; it is {}", w.state("connection")),
    )?;
    if world.state("route")["kind"] != "space" {
        match world.find("spaces") {
            Some(button) if world.flag(button, "visible") => world.touch_item(button)?,
            _ => world.dispatch("space.open", json!({}))?,
        }
    }
    world.wait_until(
        |w| {
            with_space(w, |s, _| {
                s.stream_live("index") && !s.rows("spaces").is_empty()
            })
            .unwrap_or(false)
        },
        |w| format!("the Space view to follow the Spaces; {}", describe(w)),
    )?;
    world.wait_until(
        |w| !shown(w).is_empty(),
        |w| {
            format!(
                "the Space screen; the route is {}, the screen is {}",
                w.state("route"),
                if w.find("spaceScreen").is_some() {
                    "up"
                } else {
                    "not up"
                }
            )
        },
    )
}

/// The pages of the Space `id`, on screen.
pub fn look(world: &mut World, id: &str) -> Outcome {
    open_spaces(world)?;
    world.wait_until(
        |w| {
            with_space(w, |s, _| {
                s.rows("spaces")
                    .iter()
                    .any(|row| crate::steps::space::row_text(row, "id") == id)
            })
            .unwrap_or(false)
        },
        |w| format!("the Space to be listed; {}", describe(w)),
    )?;
    if shown(world) != "spaces" && space_id(world) == id {
        back_to(world, "pages")?;
    } else {
        back_to(world, "spaces")?;
        let name = with_space(world, |s, _| {
            s.rows("spaces")
                .iter()
                .find(|row| crate::steps::space::row_text(row, "id") == id)
                .map(|row| crate::steps::space::row_text(row, "name"))
        })
        .ok()
        .flatten()
        .unwrap_or_default();
        world.touch(&format!("spaceRow:{name}"))?;
        expect_step(world, "pages")?;
    }
    let on = id.to_owned();
    world.wait_until(
        move |w| {
            with_space(w, |s, _| s.space_id() == on && s.stream_live("space")).unwrap_or(false)
        },
        |w| format!("the Space to be followed; {}", describe(w)),
    )
}

/// The title of the page the Space view has open.
fn open_title(world: &mut World) -> String {
    let (space, page) = with_space(world, |s, _| {
        (s.space_id().to_owned(), s.page_id().to_owned())
    })
    .unwrap_or_default();
    fake::all(&mut world.mc, &fake::stream_of(&space), "page")
        .into_iter()
        .find(|p| p["id"] == page.as_str())
        .and_then(|p| p["title"].as_str().map(str::to_owned))
        .unwrap_or_default()
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "writing a page from a thread takes a while",
        |world, _, _| {
            world.mc.hold("pageFromThread");
            Ok(())
        },
    );
    steps.step("the page from the thread is written", |world, _, _| {
        world.mc.answer_held();
        world.sync()
    });
    steps.step(&format!("the user opens the Space {Q}"), |world, c, _| {
        let id = id_of_space(world, &c[0])?;
        look(world, &id)
    });
    steps.step(
        &format!("the user opens the page {Q} of {Q}"),
        |world, c, _| {
            let id = id_of_space(world, &c[1])?;
            look(world, &id)?;
            world.touch(&format!("spacePage:{}", c[0]))?;
            expect_step(world, "page")
        },
    );
    steps.step(
        &format!("the Space screen shows the page {Q}"),
        |world, c, _| {
            world.sync()?;
            expect_step(world, "page")?;
            let title = open_title(world);
            expect!(title == c[0], "another page shows: {title}");
            Ok(())
        },
    );
    steps.step("the user goes to Settings from there", |world, _, _| {
        // As the palette does: not by Back, which would take the screen's steps first.
        world.dispatch("settings.open", json!({}))?;
        world.wait_until(
            |w| w.state("route")["kind"] == "settings",
            |_| "the settings".into(),
        )
    });
    steps.step("the user opens the Spaces", |world, _, _| {
        open_spaces(world)
    });
    steps.step(
        "the Space screen shows the list of Spaces",
        |world, _, _| {
            world.sync()?;
            expect_step(world, "spaces")
        },
    );
    steps.step("the user unfolds the phone", |world, _, _| {
        world.part::<Window>().0 = Some((1024.0, 800.0));
        world.resize(1024.0, 800.0)
    });
    steps.step("the window narrows to a phone's width", |world, _, _| {
        let height = world.part::<Window>().0.map_or(PHONE.1, |(_, h)| h);
        world.resize(400.0, height)
    });
    steps.step(
        &format!("the Space screen shows the pages of {Q}"),
        |world, c, _| {
            world.sync()?;
            expect_step(world, "pages")?;
            let id = id_of_space(world, &c[0])?;
            let on = space_id(world);
            if on != id {
                fail!("another Space shows: {}", describe(world));
            }
            Ok(())
        },
    );
}
