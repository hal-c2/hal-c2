//! The app's own window chrome (navigation/windows.feature, "Window controls"
//! and the window's frame): the shell's window as the release shows it, read
//! through what it asks the window system for. A test window has no window
//! manager, so a scenario sees the ask (`WindowSpec`, `WindowRequest`), not
//! the effect. The platform is the one the tests run on: `Qt.platform.os`
//! cannot be overridden, so the macOS rows stay `@backlog-desktop`.

use ljos::item::{MouseButtons, PointerEvent, active_focus_item};
use ljos::prelude::{ObjectId, Value};
use ljos_controls::{WindowRequest, WindowShow, WindowSpec, WindowSystem};

use crate::brick::{Brick, key_event};
use crate::harness::{Failure, Outcome, Steps};
use crate::user_shell;
use crate::world::World;
use crate::{expect, fail};

/// The shell's window, starting the app as a release does when it is not
/// running yet.
fn app_window(world: &mut World) -> Outcome<ObjectId> {
    if user_shell::window(world).is_none() {
        user_shell::open(world)?;
    }
    match user_shell::window(world) {
        Some(window) => Ok(window),
        None => fail!("the app has no window"),
    }
}

/// The shell's window over its layout: connected and set up. Until then the
/// first-run cover hides the layout, and has nothing for the keyboard.
fn set_up_window(world: &mut World) -> Outcome<ObjectId> {
    app_window(world)?;
    if world.shell_subscriptions() == 0 {
        world.connect()?;
    }
    world.wait_for_with(
        |w| {
            user_shell::window(w)
                .and_then(|window| user_shell::find(w, window, "shellBody"))
                .is_some_and(|body| w.engine().read_by_name(body, "visible") == Value::Bool(true))
        },
        |w| {
            let gate = w.state("onboarding")["gate"].clone();
            format!("the layout to show; the first-run gate is {gate}")
        },
    )?;
    app_window(world)
}

/// What the window asks the window system to show.
fn spec(world: &mut World) -> Outcome<WindowSpec> {
    let window = app_window(world)?;
    let engine = world.engine();
    match WindowSystem::of(engine).spec(engine, window) {
        Some(spec) => Ok(spec),
        None => fail!("the window system knows no such window"),
    }
}

/// The window controls' buttons, as drawn, in their drawing order.
fn controls(world: &mut World) -> Outcome<Vec<(String, ObjectId)>> {
    let window = app_window(world)?;
    let mut found: Vec<(String, ObjectId)> =
        user_shell::find_prefix(world, window, "windowControl-")
            .into_iter()
            .filter(|item| world.engine().read_by_name(*item, "visible") == Value::Bool(true))
            .map(|item| {
                let name = world.engine().read_by_name(item, "objectName");
                let name = world.engine().to_js_string(&name).to_string();
                (name.trim_start_matches("windowControl-").to_owned(), item)
            })
            .collect();
    let engine = world.engine();
    let x = |item: ObjectId| {
        engine
            .invoke_by_name(
                item,
                "mapToItem",
                &[Value::Null, Value::from(0.0), Value::from(0.0)],
            )
            .ok()
            .and_then(|p| match p {
                Value::Point(p) => Some(p.x),
                _ => None,
            })
            .unwrap_or(0.0)
    };
    found.sort_by(|a, b| x(a.1).total_cmp(&x(b.1)));
    Ok(found)
}

fn button(world: &mut World, which: &str) -> Outcome<ObjectId> {
    let key = which.to_lowercase();
    match controls(world)?.into_iter().find(|(name, _)| *name == key) {
        Some((_, item)) => Ok(item),
        None => fail!("the window has no {which} control"),
    }
}

fn click_control(world: &mut World, which: &str) -> Outcome {
    let item = button(world, which)?;
    let window = app_window(world)?;
    let (x, y) = Brick::over(window).at(world, item, 0.5, 0.5)?;
    world.click_at(x, y)
}

/// A point in an empty part of the header: the band over the page when no
/// thread is open, at a third of its width, clear of the controls.
fn empty_header_point(world: &mut World) -> Outcome<(f64, f64)> {
    let window = app_window(world)?;
    let band = match user_shell::find(world, window, "chromeBand") {
        Some(band) => band,
        None => fail!("the window has no header band"),
    };
    Brick::over(window).at(world, band, 0.3, 0.5)
}

fn drag_from(world: &mut World, (x, y): (f64, f64)) -> Outcome {
    world.pointer(|now| {
        let mut press = PointerEvent::press(x, y, now);
        press.button = Some(MouseButtons::LEFT);
        press.buttons = MouseButtons::LEFT;
        press
    })?;
    for step in 1..=8 {
        let to = x + f64::from(step) * 6.0;
        world.pointer(|now| PointerEvent::moved(to, y, MouseButtons::LEFT, now))?;
    }
    world.pointer(|now| PointerEvent::release(x + 48.0, y, now))?;
    world.sync()
}

/// A theme.json of the user's, read when the app starts.
fn write_theme_file(world: &World, content: &str) -> Outcome {
    let path = world.config_dir().join("theme.json");
    let io = |e: std::io::Error| Failure(format!("{}: {e}", path.display()));
    std::fs::create_dir_all(path.parent().expect("in the config dir")).map_err(io)?;
    std::fs::write(&path, content).map_err(io)
}

/// Set once the user chose a control, so that "the window is maximized"
/// then reads the result and otherwise makes it so.
#[derive(Default)]
struct Chose(bool);

/// Every item Tab was on across the window, once each.
#[derive(Default)]
struct TabbedOnto(Vec<ObjectId>);

/// The opacity the shell theme asked for, which "the window is drawn at that
/// opacity" then expects.
#[derive(Default)]
struct ThemeOpacity(Option<f64>);

/// Whether the user chose a window control and the window then closed: what
/// "the window closes" (shortcut.rs) also accepts.
pub fn closed_by_control(world: &mut World) -> bool {
    let chose = world.part::<Chose>().0;
    let engine = world.engine().clone();
    let shown = user_shell::window(world)
        .is_some_and(|w| engine.read_by_name(w, "visible") == Value::Bool(true));
    chose && (!shown || WindowSystem::of(&engine).closed_count() > 0)
}

pub fn register(steps: &mut Steps) {
    steps.step(
        "the user chooses (Minimize|Maximize|Close) in the window controls",
        |world, c, _| {
            app_window(world)?;
            // Drop the requests the window made while it opened.
            let _ = WindowSystem::of(world.engine()).take_requests();
            world.part::<Chose>().0 = true;
            click_control(world, &c[0])
        },
    );
    steps.step("the window is maximized", |world, _, _| {
        app_window(world)?;
        if !world.part::<Chose>().0 {
            click_control(world, "Maximize")?;
        }
        let show = spec(world)?.show;
        expect!(show == WindowShow::Maximized, "the window is {show:?}");
        Ok(())
    });
    steps.step(
        "the window (is minimized|returns to its previous size)",
        |world, c, _| {
            match c[0].as_str() {
                "is minimized" => {
                    let show = spec(world)?.show;
                    expect!(show == WindowShow::Minimized, "the window is {show:?}");
                }
                _ => {
                    let show = spec(world)?.show;
                    expect!(show == WindowShow::Windowed, "the window is {show:?}");
                }
            }
            Ok(())
        },
    );
    steps.step(
        "the window controls are on the (left|right) in the order (.+)",
        |world, c, _| {
            let window = app_window(world)?;
            let drawn: Vec<String> = controls(world)?.into_iter().map(|(n, _)| n).collect();
            let wanted: Vec<String> = c[1].split(", ").map(str::to_owned).collect();
            expect!(
                drawn == wanted,
                "the controls are {drawn:?}, not {wanted:?}"
            );
            let engine = world.engine().clone();
            let width = engine.read_by_name(window, "width").to_number();
            let first = controls(world)?[0].1;
            let at = Brick::over(window).at(world, first, 0.5, 0.5)?.0;
            let side = if at < width / 2.0 { "left" } else { "right" };
            expect!(
                side == c[0],
                "the controls are on the {side}, not the {}",
                c[0]
            );
            Ok(())
        },
    );
    steps.step(
        "the user (drags an empty part of the header|double-clicks an empty part of the header)",
        |world, c, _| {
            app_window(world)?;
            let _ = WindowSystem::of(world.engine()).take_requests();
            let at = empty_header_point(world)?;
            if c[0].starts_with("drags") {
                drag_from(world, at)
            } else {
                world.click_at(at.0, at.1)?;
                world.click_at(at.0, at.1)
            }
        },
    );
    steps.step(
        "the window asks the window system to move it",
        |world, _, _| {
            let asked = WindowSystem::of(world.engine()).take_requests();
            expect!(
                asked.iter().any(|(_, r)| *r == WindowRequest::StartMove),
                "the window asked for {asked:?}"
            );
            Ok(())
        },
    );
    steps.step("the window is not maximized", |world, _, _| {
        let show = spec(world)?.show;
        expect!(show != WindowShow::Maximized, "the window is {show:?}");
        Ok(())
    });
    steps.step(
        "the shell theme turns off the frameless window",
        |world, _, _| write_theme_file(world, r#"{"id":"t","window":{"frameless":false}}"#),
    );
    steps.step(
        "the shell theme sets the window opacity to ([0-9.]+)",
        |world, c, _| {
            let opacity: f64 = c[0]
                .parse()
                .map_err(|e| Failure(format!("opacity {}: {e}", c[0])))?;
            world.part::<ThemeOpacity>().0 = Some(opacity);
            write_theme_file(
                world,
                &format!(r#"{{"id":"t","window":{{"opacity":{}}}}}"#, c[0]),
            )
        },
    );
    steps.step("the user tabs through the whole window", |world, _, _| {
        let window = set_up_window(world)?;
        let mut stops = Vec::new();
        // More presses than the window has stops, so that Tab comes round.
        for _ in 0..60 {
            world.key(&key_event("tab")?)?;
            if let Some(on) = active_focus_item(world.engine(), window)
                && !stops.contains(&on)
            {
                stops.push(on);
            }
        }
        world.part::<TabbedOnto>().0 = stops;
        Ok(())
    });
    steps.step(
        "the keyboard was never on a window control",
        |world, _, _| {
            let controls = controls(world)?;
            expect!(!controls.is_empty(), "the window has no controls");
            let stops = &world.part::<TabbedOnto>().0;
            let count = stops.len();
            expect!(count > 1, "Tab was on {count} items in the whole window");
            for (name, item) in controls {
                expect!(!stops.contains(&item), "Tab was on {name}");
            }
            Ok(())
        },
    );
    steps.step("the window has the system's own frame", |world, _, _| {
        let flags = spec(world)?.flags;
        expect!(
            flags & 0x0000_0800 == 0,
            "the window's flags are {flags:#x}"
        );
        Ok(())
    });
    steps.step("the window is drawn at that opacity", |world, _, _| {
        let wanted = world
            .part::<ThemeOpacity>()
            .0
            .ok_or_else(|| Failure("the shell theme set no opacity".into()))?;
        let opacity = spec(world)?.opacity;
        expect!(
            (opacity - wanted).abs() < 1e-6,
            "the window's opacity is {opacity}, not {wanted}"
        );
        Ok(())
    });
}
