//! The phone's files of a thread (files/file-viewer-and-editing.feature,
//! mobile/files.feature), mobile-qt's FilesSteps: the viewer over the
//! thread, left by Back; and the Files panel the phone shares with the
//! desktop, in the phone's own thread screen (`show_panel` opens it there
//! through surface.rs's `files_panel`), searched, switched between its
//! views, wrapped and copied from.

use crate::brick::Brick;
use crate::harness::{Outcome, Q, Steps};
use crate::phone::PhoneWorld;
use crate::steps::fake_files::fake_files;
use crate::steps::files_media::expect_previewed;
use crate::steps::files_workspace::{
    file_status, files, flag_prop, open_file, open_path, show_panel, text_prop, visible_paths,
    wait_for_tree,
};
use crate::world::World;
use crate::{expect, fail};

/// The scenario searched the Files panel (a World part): `"…" is listed`
/// then reads its tree, not the archived threads.
#[derive(Default)]
pub struct Searched(pub bool);

/// Whether the panel draws its part named `object_name` (one a Loader
/// makes may not be there yet).
fn drawn(world: &World, brick: Brick, object_name: &str) -> bool {
    matches!(brick.find(world, object_name), Ok(Some(item)) if brick.flag(world, item, "visible"))
}

fn describe(world: &World) -> String {
    format!(
        "the viewer has \"{}\" ({}, {}{}{}); the tree lists {:?}",
        open_path(world),
        file_status(world),
        match text_prop(world, "renderKind") {
            kind if kind.is_empty() => "text".to_owned(),
            kind => kind,
        },
        if flag_prop(world, "rendered") {
            ", rendered"
        } else {
            ""
        },
        if flag_prop(world, "wrap") {
            ", wrapped"
        } else {
            ""
        },
        visible_paths(world)
    )
}

/// A button of the open file's header, or its item in the ⋯ menu when the
/// header is too narrow for it.
fn file_button(world: &mut World, brick: Brick, button: &str, menu_item: &str) -> Outcome {
    if drawn(world, brick, button) {
        return brick.click(world, button);
    }
    brick.click(world, "fileHeaderMenu")?;
    world.sync()?;
    brick.click(world, menu_item)
}

fn wait_ready(world: &mut World) -> Outcome {
    world.wait_for_with(|w| file_status(w) == "ready", describe)
}

/// A file listed in the Files panel's tree, as the search left it.
pub fn expect_listed(world: &mut World, path: &str) -> Outcome {
    world.wait_for_with(
        |w| visible_paths(w).iter().any(|p| p == path),
        |w| format!("{path} among the files; {}", describe(w)),
    )
}

/// The thread the viewer was over, by its route key.
#[derive(Default)]
struct Over(serde_json::Value);

fn panel_shown(world: &World) -> bool {
    world
        .find("filesPanel")
        .is_some_and(|panel| world.flag(panel, "visible"))
}

/// Word wrap `on`, by the file's Wrap button.
fn turn_wrap(world: &mut World, on: bool) -> Outcome {
    let brick = show_panel(world)?;
    if flag_prop(world, "wrap") != on {
        file_button(world, brick, "fileWrap", "fileWrapItem")?;
    }
    world.sync()
}

fn expect_wrapped(world: &mut World, wrap: bool) -> Outcome {
    let brick = show_panel(world)?;
    let lines = brick.item(world, "fileLines")?;
    let width = |w: &World, name: &str| match brick.read(w, lines, name) {
        ljos::prelude::Value::Int(n) => f64::from(n),
        ljos::prelude::Value::Real(r) => r,
        _ => 0.0,
    };
    world.wait_for_with(
        |w| {
            let content = width(w, "contentWidth");
            let view = width(w, "width");
            flag_prop(w, "wrap") == wrap
                && content > 0.0
                && if wrap {
                    content <= view
                } else {
                    content > view
                }
        },
        |w| {
            format!(
                "wrap {}, lines {} wide in {}",
                flag_prop(w, "wrap"),
                width(w, "contentWidth"),
                width(w, "width")
            )
        },
    )
}

pub fn register(steps: &mut Steps) {
    steps.step("the user steps back from the file", |world, _, _| {
        world.open()?;
        world.wait_until(panel_shown, |w| {
            format!(
                "the file over the thread; the screen says: {}",
                w.texts().join(" | ")
            )
        })?;
        let thread = world.state("route")["threadKey"].clone();
        world.part::<Over>().0 = thread;
        world.back().map(drop)
    });
    steps.step(
        "the thread is on screen again, and its files can be opened again",
        |world, _, _| {
            let thread = world.part::<Over>().0.clone();
            world.wait_until(
                |w| {
                    !panel_shown(w)
                        && w.find("threadScreen").is_some_and(|s| w.flag(s, "visible"))
                        && !super::thread::shown_thread(w).is_empty()
                },
                |w| format!("the thread; the screen says: {}", w.texts().join(" | ")),
            )?;
            let now = world.state("route")["threadKey"].clone();
            expect!(
                !thread.is_null() && now == thread,
                "the route went from {thread} to {now}"
            );
            super::thread::open_panel(world, "files")?;
            world.wait_until(panel_shown, |w| {
                format!(
                    "the thread's files; the screen says: {}",
                    w.texts().join(" | ")
                )
            })
        },
    );
    // A file the MC's search finds, whatever the query: how it matches is
    // files/search.feature; the phone lists what it found.
    steps.step(&format!("the workspace has {Q}"), |world, c, _| {
        let fake = fake_files(&mut world.mc);
        fake.files
            .insert(c[0].clone(), "export const value = 1;\n".to_owned());
        fake.found.insert(c[0].clone());
        Ok(())
    });
    steps.step(
        &format!("the user searches files for {Q}"),
        |world, c, _| {
            let brick = show_panel(world)?;
            brick.click(world, "filesSearch")?;
            world.type_text(&c[0])?;
            world.part::<Searched>().0 = true;
            world.wait_for_with(
                |w| {
                    files(w).is_ok_and(|f| {
                        w.engine().read_by_name(f, "query")
                            == ljos::prelude::Value::from(c[0].as_str())
                    }) && !flag_prop(w, "searching")
                },
                describe,
            )?;
            wait_for_tree(world)
        },
    );

    // Media, and the view a file opens in.
    steps.step(
        &format!("{Q} is shown as (an image|a playable video|a PDF|a web page)"),
        |world, c, _| {
            expect!(open_path(world) == c[0], "{}", describe(world));
            let kind = match c[1].as_str() {
                "a playable video" => "a video",
                "a PDF" => "a document",
                other => other,
            };
            expect_previewed(world, kind)
        },
    );
    // A preview is the file drawn (its media, or a page rendered); its
    // source is its lines.
    steps.step("it is shown as (preview|source)", |world, c, _| {
        let brick = show_panel(world)?;
        let preview = c[0] == "preview";
        world.wait_for_with(
            |w| {
                if file_status(w) != "ready" {
                    return false;
                }
                // fileMedia is a Loader: there for any file, active only for media.
                let media = matches!(brick.find(w, "fileMedia"),
                    Ok(Some(item)) if brick.flag(w, item, "active"));
                let shown = media || flag_prop(w, "rendered");
                let lines = drawn(w, brick, "fileLines");
                if preview {
                    shown && !lines
                } else {
                    !shown && lines
                }
            },
            describe,
        )
    });
    // Markdown shows as its preview, a CSV file as its table; either flips
    // to its source by the file's Rendered/Source button.
    steps.step(
        "the user shows it as (preview|table|source)",
        |world, c, _| {
            let brick = show_panel(world)?;
            wait_ready(world)?;
            if flag_prop(world, "rendered") == (c[0] == "source") {
                file_button(world, brick, "fileRender", "fileRenderItem")?;
            }
            world.sync()
        },
    );
    steps.step(
        "the file is shown as (preview|table|source)",
        |world, c, _| {
            let brick = show_panel(world)?;
            let want = c[0].clone();
            world.wait_for_with(
                |w| {
                    let rendered = flag_prop(w, "rendered");
                    if want == "source" {
                        return !rendered
                            && drawn(w, brick, "fileLines")
                            && !drawn(w, brick, "fileRendered");
                    }
                    let kind = if want == "table" { "csv" } else { "markdown" };
                    text_prop(w, "renderKind") == kind
                        && rendered
                        && drawn(w, brick, "fileRendered")
                        && !drawn(w, brick, "fileLines")
                },
                describe,
            )
        },
    );

    // Word wrap.
    steps.step(
        "the user opened a source file with long lines",
        |world, _, _| {
            let path = "src/long.ts";
            fake_files(&mut world.mc).files.insert(
                path.to_owned(),
                format!("export const prices = [{}];\n", "1, ".repeat(200)),
            );
            show_panel(world)?;
            open_file(world, path)?;
            wait_ready(world)
        },
    );
    // The desktop's turns it off without the button.
    steps.step("the user turns word wrap on", |world, _, _| {
        turn_wrap(world, true)
    });
    steps.surface_step("the user turns word wrap off", |world, _, _| {
        turn_wrap(world, false)
    });
    // Wrapped, the lines are no wider than the view; unwrapped, they run
    // past it and the view scrolls sideways. The desktop's read only the
    // panel's `wrap`.
    steps.surface_step("long lines wrap", |world, _, _| expect_wrapped(world, true));
    steps.surface_step("long lines scroll sideways", |world, _, _| {
        expect_wrapped(world, false)
    });

    // Copying.
    steps.step("the user copies the (contents|path)", |world, c, _| {
        let brick = show_panel(world)?;
        wait_ready(world)?;
        world.set_clipboard("");
        let button = if c[0] == "path" {
            "fileCopyPath"
        } else {
            "fileCopy"
        };
        brick.click(world, button)?;
        world.sync()
    });
    steps.step("the (contents|path) is on the clipboard", |world, c, _| {
        let path = open_path(world);
        let wanted = if c[0] == "path" {
            path
        } else {
            let Some(body) = fake_files(&mut world.mc).files.get(&path).cloned() else {
                fail!("{path} has no contents");
            };
            body
        };
        world.wait_for_with(
            |w| w.clipboard() == wanted,
            |w| format!("the clipboard holds {:?}", w.clipboard()),
        )
    });
}
