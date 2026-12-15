//! The phone's Space screen (features/mobile/spaces.feature and the Space
//! steps that name its screen), mobile-qt's SpaceSteps: one step at a time
//! (the Spaces, a Space's pages, a page), opened and left as the user taps
//! and goes Back, and a page written from a thread awaited by it.

use serde_json::json;

use crate::harness::{Outcome, Q, Steps, text};
use crate::phone::PhoneWorld;
use crate::steps::space::{describe, id_of_space, with_space};
use crate::steps::space_fake as fake;
use crate::world::World;
use crate::{expect, fail};

/// The steps of the screen, from its first.
const ORDER: [&str; 8] = [
    "spaces", "pages", "images", "page", "deck", "comments", "history", "version",
];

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

/// The title of the page the Space view has open, as the MC has it for
/// the page id the view holds.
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

/// The open page's title as the phone holds it, and as the bar of the
/// page on screen (SpacePageView's MobileBar) shows it.
fn shown_title(world: &World) -> (String, String) {
    let held =
        with_space(world, |s, engine| text(&s.page(engine)["title"].clone())).unwrap_or_default();
    let read = |engine: &ljos::prelude::Engine, item: ljos::prelude::ObjectId, name: &str| {
        engine
            .to_js_string(&engine.read_by_name(item, name))
            .to_string()
    };
    let rendered = world
        .find("spacePageView")
        .and_then(|view| {
            world.find_under(view, |engine, item| {
                matches!(
                    engine.read_by_name(item, "canGoBack"),
                    ljos::prelude::Value::Bool(_)
                )
            })
        })
        .map(|bar| read(world.engine(), bar, "title"))
        .unwrap_or_default();
    (held, rendered)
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
            expect!(title == c[0], "another page is open: {title}");
            // The phone holds that page, and its screen shows it.
            let wanted = c[0].clone();
            world.wait_until(
                move |w| {
                    let (held, rendered) = shown_title(w);
                    held == wanted && rendered == wanted
                },
                |w| {
                    let (held, rendered) = shown_title(w);
                    format!(
                        "the page on screen; the phone holds \"{held}\" and its screen's bar shows \"{rendered}\"; the screen says: {}",
                        w.texts().join(" | ")
                    )
                },
            )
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
        crate::phone::set_size(world, 1024.0, 800.0)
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
    // The page's own list, whose rows are the blocks (SpacePageView).
    steps.surface_step(
        &format!("the user starts editing the block {Q}"),
        |world, c, _| {
            let brick = crate::surface::space_page(world)?
                .ok_or_else(|| crate::harness::Failure("no phone Space page is shown".into()))?;
            let drawn = brick.item(world, &format!("spaceBlockText:{}", c[0]))?;
            let (x, y) = brick.at(world, drawn, 0.5, 0.5)?;
            world.click_at(x, y)?;
            let row = brick.item(world, &format!("spaceBlock:{}", c[0]))?;
            world.wait_for_with(
                move |w| brick.flag(w, row, "editing"),
                |_| "the block to take the keyboard".to_owned(),
            )
        },
    );
    // The soft keyboard takes the lower half of the window, in the steps
    // a keyboard slides up in.
    steps.surface_step("the keyboard comes up", |world, _, _| {
        let (width, height) = crate::phone::PHONE;
        for fraction in [0.85, 0.7, 0.55] {
            world.resize(width, height * fraction)?;
        }
        Ok(())
    });
    steps.surface_step(&format!("the block {Q} is in view"), |world, c, _| {
        let brick = crate::surface::space_page(world)?
            .ok_or_else(|| crate::harness::Failure("no phone Space page is shown".into()))?;
        let name = format!("spaceBlock:{}", c[0]);
        world.wait_for_with(
            move |w| {
                let (Ok(Some(list)), Ok(Some(block))) =
                    (brick.find(w, "spaceBlocks"), brick.find(w, &name))
                else {
                    return false;
                };
                let (Ok((_, top)), Ok((_, bottom)), Ok((_, mid))) = (
                    brick.at(w, list, 0.5, 0.0),
                    brick.at(w, list, 0.5, 1.0),
                    brick.at(w, block, 0.5, 0.5),
                ) else {
                    return false;
                };
                mid >= top && mid <= bottom
            },
            |_| "the block to be in view".to_owned(),
        )
    });
    steps.surface_step(
        "only the wikilink outside the code is drawn as a link",
        |world, _, _| {
            let brick = crate::brick::Brick::new(
                world,
                "import QtQuick\nimport HalC2.Mobile\nSpaceScreen { width: 412; height: 915; view: \"page\" }\n",
                412.0,
                915.0,
            )?;
            let said = "``[[Roadmap]]`` is how [[Roadmap|the plan]] is linked.";
            let text_name = format!("spaceBlockText:{said}");
            let block_name = format!("spaceBlock:{said}");
            world.wait_for_with(
                {
                    let name = text_name.clone();
                    move |w| brick.find(w, &name).ok().flatten().is_some()
                },
                |w| format!("the phone page to show the block; {}", describe(w)),
            )?;
            let Some(drawn_item) = brick.find(world, &text_name)? else {
                fail!("the phone page no longer shows {text_name}");
            };
            let Some(block) = brick.find(world, &block_name)? else {
                fail!("the phone page no longer shows {block_name}");
            };
            let drawn = world
                .engine()
                .to_js_string(&world.engine().read_by_name(block, "drawnSource"))
                .to_string();
            expect!(
                drawn
                    == "``[[Roadmap]]`` is how [the plan](hal-c2-space-wiki://Roadmap) is linked.",
                "the phone block draws {drawn:?}"
            );
            let Some(prose) = brick.find_under(world, drawn_item, "markdownProse")? else {
                fail!("no markdownProse under {text_name}");
            };
            let html = world
                .engine()
                .to_js_string(&world.engine().read_by_name(prose, "text"))
                .to_string();
            expect!(
                html.contains("href=\"hal-c2-space-wiki://Roadmap\">the plan</a>"),
                "the wikilink outside code is not drawn as an anchor in {html}"
            );
            expect!(
                !html.contains("href=\"hal-c2-space-wiki://Roadmap\">Roadmap</a>"),
                "the wikilink inside code was drawn as an anchor in {html}"
            );
            Ok(())
        },
    );
}
