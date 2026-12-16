//! The header strip as the desktop draws it (packages/qml/HalC2/Bricks/Workspace.qml)
//! over the scenario's shell (navigation/layout.feature's header): the brick
//! is loaded into an offscreen window, laid out at a width and read, then
//! thrown away. desktop-qt's HeaderSteps.cpp.

use serde_json::json;

use super::stream::THREAD;
use crate::brick::Brick;
use crate::expect;
use crate::harness::{Outcome, Q, Steps, at, show};
use crate::world::World;

const LONG_TITLE: &str = "Move the checkout of every thread onto the MC that owns its project, keeping the agent's session";

/// The width the header is laid out at, set by the "When" steps.
#[derive(Default)]
struct HeaderWidth(f64);

/// How much of the thread details' top right the window buttons cover.
#[derive(Default)]
struct DetailsInset(f64);

/// The header's thread title laid out at the header's width.
struct Title {
    text: String,
    truncated: bool,
    width: f64,
}

fn lay_out_title(world: &mut World) -> Outcome<Title> {
    let width = world.part::<HeaderWidth>().0;
    let header = Brick::new(
        world,
        "import QtQuick\nimport HalC2.Bricks\nWorkspace { height: 52 }\n",
        width,
        52.0,
    )?;
    let label = header.item(world, "threadLabel")?;
    // Layouts settle on the window's polish, before its next frame.
    world.wait_for("the header to lay out the thread title", |w| {
        let wide = header.read(w, label, "width").as_number().unwrap_or(0.0) > 0.0;
        wide && header.text_of(w, label, "text") != "No thread"
    })?;
    world.pump()?;
    let width = header
        .read(world, label, "width")
        .as_number()
        .unwrap_or(0.0);
    Ok(Title {
        text: header.text_of(world, label, "text"),
        truncated: header.flag(world, label, "truncated"),
        width,
    })
}

/// How much room the header has for its actions, set by the "When" steps:
/// a width, or just too little for their labels or their icons.
#[derive(Clone, Copy, Default, PartialEq)]
enum Fit {
    #[default]
    Width,
    NoLabels,
    NoIcons,
    /// A phone's header, with the thread details and panel toggles on and the
    /// window buttons at the window's corner.
    Phone,
    /// Just too little for its toggles beside the folded strip, so they go
    /// into the overflow menu; for a thread with no actions or editors.
    NoToggles,
}

#[derive(Default)]
struct HeaderFit(Fit);

/// The header's run and open actions laid out at the fit.
struct Actions {
    run: String,
    open: String,
    pills: bool,
    project: bool,
    /// How far the strip's last item runs past the room the layout keeps
    /// clear of the window buttons (0 or less: not at all).
    overrun: f64,
    /// The overflow button shows.
    button: bool,
    overflow: Vec<String>,
}

fn lay_out_actions(world: &mut World) -> Outcome<Actions> {
    let header = Brick::new(
        world,
        "import QtQuick\nimport HalC2.Bricks\nWorkspace { height: 52 }\n",
        1600.0,
        52.0,
    )?;
    let strip = header.root(world);
    let Some(strip) = strip else {
        crate::fail!("the header did not load");
    };
    let fit = world.part::<HeaderFit>().0;
    // A thread with actions and editors, but for the menu that may be empty.
    let wanted = fit != Fit::NoToggles;
    world.wait_for_with(
        |w| {
            header.flag(w, strip, "ready")
                && header.flag(w, strip, "hasScripts") == wanted
                && header.flag(w, strip, "hasEditors") == wanted
        },
        |w| {
            format!(
                "the header to have actions and editors: {}",
                show(&w.state("workspace"))
            )
        },
    )?;
    // `room` is the strip less its margins; one pixel short of a level's
    // need.
    let margins = header
        .read(world, strip, "width")
        .as_number()
        .unwrap_or(0.0)
        - header.read(world, strip, "room").as_number().unwrap_or(0.0);
    let width = world.part::<HeaderWidth>().0;
    let set_width = match fit {
        Fit::Width => Some(width),
        Fit::NoLabels => Some(
            (header
                .read(world, strip, "labelledNeed")
                .as_number()
                .unwrap_or(0.0)
                + margins)
                .ceil()
                - 1.0,
        ),
        Fit::NoIcons => Some(
            (header
                .read(world, strip, "iconNeed")
                .as_number()
                .unwrap_or(0.0)
                + margins)
                .ceil()
                - 1.0,
        ),
        Fit::Phone => {
            // 412 pixels less the sidebar's rail; the buttons cover 108 of
            // its right end.
            header.write(
                world,
                strip,
                "trailingInset",
                ljos::prelude::Value::from(108.0),
            )?;
            header.write(
                world,
                strip,
                "panelToggle",
                ljos::prelude::Value::from(false),
            )?;
            header.write(
                world,
                strip,
                "detailsToggle",
                ljos::prelude::Value::from(false),
            )?;
            Some(412.0 - 48.0)
        }
        Fit::NoToggles => Some(
            (header
                .read(world, strip, "tightNeed")
                .as_number()
                .unwrap_or(0.0)
                + margins)
                .ceil()
                - 1.0,
        ),
    };
    if let Some(w) = set_width {
        header.write(world, strip, "width", ljos::prelude::Value::from(w))?;
    }
    world.pump()?;
    // The folded strip needs less once the project's name is out of the
    // breadcrumb: narrow it again until the toggles are a pixel short.
    if fit == Fit::NoToggles {
        for _ in 0..3 {
            if header.flag(world, strip, "narrow") {
                break;
            }
            let need = header
                .read(world, strip, "tightNeed")
                .as_number()
                .unwrap_or(0.0);
            let w = (need + margins).ceil() - 1.0;
            header.write(world, strip, "width", ljos::prelude::Value::from(w))?;
            world.pump()?;
        }
    }
    let run = header.item(world, "runActionButton")?;
    let open = header.item(world, "openEditorButton")?;
    let pills = header.flag(world, run, "visible") && header.flag(world, open, "visible");
    let project = header.flag(world, header.item(world, "projectLabel")?, "visible");
    // The last item the strip shows, against the room it keeps for itself.
    let mut overrun = f64::MIN;
    let room_end = header.read(world, strip, "room").as_number().unwrap_or(0.0);
    for name in [
        "panelToggle",
        "threadDetailsToggle",
        "terminalToggle",
        "gitActions",
    ] {
        let item = header.item(world, name)?;
        if header.flag(world, item, "visible") {
            let end = header.read(world, item, "x").as_number().unwrap_or(0.0)
                + header.read(world, item, "width").as_number().unwrap_or(0.0);
            overrun = overrun.max(end - room_end);
        }
    }
    let run_text = header
        .find_under(world, run, "splitAction")?
        .map_or(String::new(), |item| header.text_of(world, item, "text"));
    let open_text = header
        .find_under(world, open, "splitAction")?
        .map_or(String::new(), |item| header.text_of(world, item, "text"));
    let mut overflow = Vec::new();
    let button = header.flag(world, header.item(world, "headerOverflow")?, "visible");
    if button && let Some(menu) = header.find_under(world, strip, "headerOverflowMenu")? {
        // A closed menu's entries are not visible: open it, as a click on
        // the button does.
        world
            .engine()
            .invoke_by_name(menu, "open", &[])
            .map_err(|e| crate::harness::Failure(format!("open: {e:?}")))?;
        world.pump()?;
        let count = match header.read(world, menu, "count") {
            ljos::prelude::Value::Int(n) => n,
            ljos::prelude::Value::Real(n) => n as i32,
            _ => 0,
        };
        for i in 0..count {
            let entry = world
                .engine()
                .invoke_by_name(menu, "itemAt", &[ljos::prelude::Value::Int(i)])
                .map_err(|e| crate::harness::Failure(format!("itemAt: {e:?}")))?;
            if let ljos::prelude::Value::Object(entry) = entry
                && header.flag(world, entry, "visible")
            {
                overflow.push(header.text_of(world, entry, "text"));
            }
        }
        let _ = world.engine().invoke_by_name(menu, "close", &[]);
    }
    Ok(Actions {
        run: run_text,
        open: open_text,
        pills,
        project,
        overrun,
        button,
        overflow,
    })
}

fn describe(actions: &Actions) -> String {
    format!(
        "the header shows run \"{}\" and open \"{}\" (pills shown: {}, project shown: {}), its overflow button {} with [{}]",
        actions.run,
        actions.open,
        actions.pills,
        actions.project,
        if actions.button { "shown" } else { "hidden" },
        actions.overflow.join(", ")
    )
}

pub fn register(steps: &mut Steps) {
    steps.step("a long thread title", |world, _, _| {
        // The thread the background looks at, renamed.
        let mut row = world.mc.threads.get(THREAD).cloned().unwrap_or(json!({}));
        row["title"] = json!(LONG_TITLE);
        world.mc.threads.insert(THREAD.into(), row.clone());
        world.mc.send_row(THREAD, &row);
        world.wait_for_with(
            |w| at(&w.state("workspace"), "threadTitle") == LONG_TITLE,
            |w| {
                format!(
                    "the header to show the long title; it shows {}",
                    crate::harness::show(&w.state("workspace"))
                )
            },
        )
    });
    steps.step("the window is wide", |world, _, _| {
        world.part::<HeaderFit>().0 = Fit::Width;
        world.part::<HeaderWidth>().0 = 1600.0;
        Ok(())
    });
    steps.step(
        "the header is as wide as a 900 pixel window leaves it",
        |world, _, _| {
            // Beside the sidebar at its default width and the border
            // between them.
            world.part::<HeaderFit>().0 = Fit::Width;
            world.part::<HeaderWidth>().0 = 900.0 - 256.0 - 1.0;
            Ok(())
        },
    );
    steps.step(
        "the header has no room for its actions' labels",
        |world, _, _| {
            world.part::<HeaderFit>().0 = Fit::NoLabels;
            Ok(())
        },
    );
    steps.step(
        "the header has no room for its actions as icons",
        |world, _, _| {
            world.part::<HeaderFit>().0 = Fit::NoIcons;
            Ok(())
        },
    );
    steps.step(
        "the header actions show with their labels",
        |world, _, _| {
            let actions = lay_out_actions(world)?;
            expect!(
                actions.pills
                    && actions.run.starts_with("Run ")
                    && actions.open == "Open"
                    && actions.overflow.is_empty(),
                "{}",
                describe(&actions)
            );
            Ok(())
        },
    );
    steps.step(
        "the header actions show without their labels",
        |world, _, _| {
            let actions = lay_out_actions(world)?;
            expect!(
                actions.pills
                    && actions.run.is_empty()
                    && actions.open.is_empty()
                    && actions.overflow.is_empty(),
                "{}",
                describe(&actions)
            );
            Ok(())
        },
    );
    steps.step("the header shows the project's name", |world, _, _| {
        let actions = lay_out_actions(world)?;
        expect!(actions.project, "{}", describe(&actions));
        Ok(())
    });
    steps.step("the header leaves the project's name out", |world, _, _| {
        let actions = lay_out_actions(world)?;
        expect!(!actions.project, "{}", describe(&actions));
        Ok(())
    });
    steps.step(
        &format!("the header's {Q} menu runs {Q} and opens in {Q}"),
        |world, c, _| {
            let actions = lay_out_actions(world)?;
            expect!(
                !actions.pills
                    && actions.overflow.contains(&format!("Run {}", c[1]))
                    && actions.overflow.contains(&format!("Open in {}", c[2])),
                "{}",
                describe(&actions)
            );
            Ok(())
        },
    );
    steps.step(
        "the header is as wide as a 412 pixel window leaves it",
        |world, _, _| {
            world.part::<HeaderFit>().0 = Fit::Phone;
            Ok(())
        },
    );
    steps.step(
        "nothing in the header runs under the window buttons",
        |world, _, _| {
            let actions = lay_out_actions(world)?;
            expect!(
                actions.overrun <= 0.5,
                "the header's last item runs {} px past its room; {}",
                actions.overrun,
                describe(&actions)
            );
            Ok(())
        },
    );
    steps.step(
        &format!("the header's {Q} menu offers the thread details"),
        |world, _, _| {
            let actions = lay_out_actions(world)?;
            expect!(
                actions.overflow.iter().any(|e| e == "Show thread details"),
                "{}",
                describe(&actions)
            );
            Ok(())
        },
    );
    steps.step("the header has no room for its toggles", |world, _, _| {
        world.part::<HeaderFit>().0 = Fit::NoToggles;
        Ok(())
    });
    steps.step(&format!("the header has no {Q} button"), |world, _, _| {
        let actions = lay_out_actions(world)?;
        expect!(
            !actions.button,
            "the header shows an empty overflow button; {}",
            describe(&actions)
        );
        Ok(())
    });
    steps.step(
        &format!("the header's {Q} menu offers the terminal"),
        |world, _, _| {
            let actions = lay_out_actions(world)?;
            expect!(
                actions.button && actions.overflow.iter().any(|e| e == "Show terminal"),
                "{}",
                describe(&actions)
            );
            Ok(())
        },
    );
    // The built-in layout, which keeps the thread details and a right-panel
    // tab from both being open below 1400 pixels.
    steps.step(
        "the user's shell is the built-in layout in a (\\d+) pixel window",
        |world, c, _| {
            let width: f64 = c[0].parse().unwrap_or(1280.0);
            super::terminal::ensure_project(world)?;
            let qml = format!(
                "import QtQuick\nimport HalC2.Bricks\n\
                 ShellWindow {{ id: root; width: {width}; height: 800; \
                 DefaultLayout {{ anchors.fill: parent; window: root }} }}\n"
            );
            Brick::show(world, &qml, width, 800.0)?;
            world.sync()
        },
    );
    // The thread details column, whose header drops under the window buttons
    // when they cover the column's top right corner.
    steps.step(
        "the window buttons cover the top right corner of the thread details panel",
        |world, _, _| {
            world.part::<DetailsInset>().0 = 108.0;
            Ok(())
        },
    );
    steps.step(
        "the thread details header and its close button are below the window buttons",
        |world, _, _| {
            let inset = world.part::<DetailsInset>().0;
            let panel = Brick::new(
                world,
                &format!(
                    "import QtQuick\nimport HalC2.Bricks\n\
                     ThreadDetailsPanel {{ trailingInset: {inset} }}\n"
                ),
                280.0,
                600.0,
            )?;
            world.pump()?;
            let close = panel.item(world, "threadDetailsClose")?;
            let (_, top) = panel.at(world, close, 0.0, 0.0)?;
            // The window buttons are 28 high at 8.
            expect!(
                top >= 36.0,
                "the close button's top is {top} px, under the window buttons (8 to 36)"
            );
            Ok(())
        },
    );
    // The window shrinks or grows under the shell the "built-in layout" step showed.
    steps.step("the window is resized to (\\d+) pixels", |world, c, _| {
        let width: f64 = c[0].parse().unwrap_or(1280.0);
        let shown = crate::brick::shown(world)?;
        let root = shown.root(world).expect("the shell loaded");
        shown.write(world, root, "width", ljos::prelude::Value::from(width))?;
        world.resize(width, 800.0)?;
        world.sync()
    });
    steps.step("the header is narrow", |world, _, _| {
        world.part::<HeaderFit>().0 = Fit::Width;
        world.part::<HeaderWidth>().0 = 480.0;
        Ok(())
    });
    steps.step("the whole title is shown", |world, _, _| {
        let title = lay_out_title(world)?;
        expect!(
            title.text == LONG_TITLE && !title.truncated,
            "the header shows \"{}\" (shortened: {})",
            title.text,
            title.truncated
        );
        Ok(())
    });
    steps.step("the title is shortened with an ellipsis", |world, _, _| {
        let title = lay_out_title(world)?;
        expect!(
            title.text == LONG_TITLE && title.truncated,
            "the header shows \"{}\" (shortened: {})",
            title.text,
            title.truncated
        );
        Ok(())
    });
    steps.step("the start of the title still shows", |world, _, _| {
        // Room for a few letters, not a bare ellipsis (40 px).
        let title = lay_out_title(world)?;
        expect!(title.width >= 40.0, "the title has {} px", title.width);
        Ok(())
    });
}
