//! Settings for the keyboard, a screen reader and larger text: the headings
//! the navigation groups its sections under (settings/
//! search-and-navigation.feature), the keybindings list as one Tab stop
//! (navigation/keybinding-settings.feature), and the contrast and heights
//! of the shared controls (navigation/appearance.feature).

use hal_c2_shell::controllers::settings::Settings;
use hal_c2_shell::theme;
use ljos::prelude::{Color, ObjectId, Value};
use serde_json::json;

use super::settings_search::{describe_rows, rows, settings_shell};
use super::theme_library::contrast;
use crate::brick::{Brick, Shown, shown};
use crate::expect;
use crate::harness::{Failure, Outcome, Q, Steps, text};
use crate::world::World;

/// The whole navigation on screen, so that its list has made every row.
fn nav(world: &mut World) -> Outcome<(Brick, ObjectId)> {
    let brick = settings_shell(world, 900.0, 900.0)?;
    let nav = brick.item(world, "nav")?;
    Ok((brick, nav))
}

/// The groups the navigation lists, in order, each with its sections.
fn groups(world: &mut World) -> Outcome<Vec<(String, Vec<String>)>> {
    let mut groups: Vec<(String, Vec<String>)> = Vec::new();
    for row in rows(world)? {
        let (group, label) = (text(&row["group"]), text(&row["label"]));
        match groups.last_mut() {
            Some((last, labels)) if *last == group => labels.push(label),
            _ => groups.push((group, vec![label])),
        }
    }
    Ok(groups)
}

// The keybindings page.

fn keybindings(world: &mut World) -> Outcome<(Brick, ObjectId)> {
    if world.part::<Shown>().0.is_none() {
        Brick::show(
            world,
            "import QtQuick\nimport HalC2.Bricks\nKeybindingsSettings { anchors.fill: parent }\n",
            900.0,
            700.0,
        )?;
    }
    let brick = shown(world)?;
    let list = brick.item(world, "keybindingRows")?;
    Ok((brick, list))
}

/// Where the keyboard is: outside the list, on the binding at an index, or
/// on that binding's control of a name.
#[derive(Debug, PartialEq)]
enum Keyboard {
    Outside,
    Binding(i32),
    Control(i32, &'static str),
}

fn keyboard(world: &mut World) -> Outcome<Keyboard> {
    let (brick, list) = keybindings(world)?;
    if !brick.flag(world, list, "activeFocus") {
        return Ok(Keyboard::Outside);
    }
    let Value::Int(index) = brick.read(world, list, "currentIndex") else {
        return Err(Failure("the list has no current binding".into()));
    };
    let Value::Object(row) = brick.read(world, list, "currentItem") else {
        return Ok(Keyboard::Binding(index));
    };
    for name in ["keyField", "save", "reset", "remove", "editWhen"] {
        if let Some(control) = brick.find_under(world, row, name)?
            && brick.flag(world, control, "activeFocus")
        {
            return Ok(Keyboard::Control(index, name));
        }
    }
    expect!(
        !brick.flag(world, row, "inside"),
        "the keyboard is in the binding at {index}, on none of its controls"
    );
    Ok(Keyboard::Binding(index))
}

fn keyboard_is(world: &mut World, wanted: &Keyboard) -> Outcome {
    let at = keyboard(world)?;
    expect!(at == *wanted, "the keyboard is on {at:?}, not {wanted:?}");
    Ok(())
}

// The shared controls.

fn drawn(world: &World, role: &str) -> Outcome<Color> {
    theme::drawn_color(world.engine(), role)
        .ok_or_else(|| Failure(format!("the theme draws no {role}")))
}

/// `role` reads at `ratio` in a field, and beside one on the page.
fn reads(world: &World, role: &str, ratio: &str) -> Outcome {
    let least: f64 = ratio
        .parse()
        .map_err(|e| Failure(format!("ratio {ratio}: {e}")))?;
    let color = drawn(world, role)?;
    for around in ["inputSurface", "canvas"] {
        let got = contrast(color, drawn(world, around)?);
        expect!(got >= least, "{role} on {around} is {got:.2} to 1");
    }
    Ok(())
}

/// The controls whose room for their text is looked at, and the properties
/// that say how tall that text is and how tall they are.
const CONTROLS: [(&str, &str); 3] = [
    ("sampleButton", "implicitContentHeight"),
    ("sampleField", "contentHeight"),
    ("settingsRow0", "implicitContentHeight"),
];

#[derive(Default)]
struct TextBefore(Vec<f64>);

fn number(brick: Brick, world: &World, item: ObjectId, name: &str) -> f64 {
    match brick.read(world, item, name) {
        Value::Int(n) => f64::from(n),
        Value::Real(n) => n,
        _ => 0.0,
    }
}

/// Each control's name, its text's height and its own.
fn heights(world: &mut World) -> Outcome<Vec<(&'static str, f64, f64)>> {
    let brick = shown(world)?;
    CONTROLS
        .iter()
        .map(|&(name, text)| {
            let item = brick.item(world, name)?;
            let text = number(brick, world, item, text);
            Ok((name, text, number(brick, world, item, "height")))
        })
        .collect()
}

/// A settings page as wide as the smallest window leaves it beside the
/// navigation, and what of it runs past its right edge: a control, or a
/// text wider than its room that does not end in an ellipsis. What a field
/// or a view scrolls sideways is in its own room.
const SMALL_PAGE: &str = r#"import QtQuick
import HalC2.Bricks
Item {
    objectName: "smallPage"
    anchors.fill: parent
    function past() {
        const over = []
        const look = item => {
            if (!item || !item.visible || item.width <= 0) return
            const text = item.truncated !== undefined && !item.truncated ? item.contentWidth : 0
            const right = item.mapToItem(page, Math.max(item.width, text), 0).x
            if (right > page.width + 1)
                over.push(`${item.objectName || item.text || item} by ${Math.round(right - page.width)}`)
            const scrolls = item.flickableDirection !== undefined && item.contentWidth > item.width + 1
            if (scrolls || item.cursorPosition !== undefined) return
            for (const child of item.children) look(child)
        }
        look(page)
        return over.join(", ")
    }
    %PAGE%Settings { id: page; anchors.fill: parent }
}
"#;

pub fn register(steps: &mut Steps) {
    // The navigation's groups.
    steps.step(
        "the user looks at the settings navigation",
        |world, _, _| {
            nav(world)?;
            world.sync()
        },
    );
    // A section that needs something of the environment is listed only where
    // that is there, so the sections in the list keep the order named.
    steps.step(&format!("the {Q} heading lists (.+)"), |world, c, _| {
        let named: Vec<&str> = c[1].split(", ").collect();
        let groups = groups(world)?;
        let listed: Vec<&Vec<String>> = groups
            .iter()
            .filter(|(group, _)| *group == c[0])
            .map(|(_, labels)| labels)
            .collect();
        expect!(
            listed.len() == 1,
            "{} is listed {} times: {}",
            c[0],
            listed.len(),
            describe_rows(world)
        );
        let expected: Vec<&str> = named
            .iter()
            .copied()
            .filter(|name| listed[0].iter().any(|label| label == name))
            .collect();
        expect!(
            *listed[0] == expected,
            "{} lists {}",
            c[0],
            listed[0].join(", ")
        );
        let (brick, nav) = nav(world)?;
        let heading = brick.find_under(world, nav, &format!("settingsGroup:{}", c[0]))?;
        expect!(
            heading.is_some_and(|item| brick.flag(world, item, "visible")),
            "the {} heading is not drawn",
            c[0]
        );
        Ok(())
    });
    steps.step(
        "a screen reader finds a named heading for every group, in the order they are listed",
        |world, _, _| {
            let (_, nav) = nav(world)?;
            let wanted: Vec<String> = groups(world)?.into_iter().map(|(group, _)| group).collect();
            expect!(wanted.len() > 1, "{}", describe_rows(world));
            let headings: Vec<String> = world
                .accessible_nodes(nav)?
                .into_iter()
                .filter(|node| node.role == "heading")
                .map(|node| node.name)
                .collect();
            expect!(
                headings == wanted,
                "the headings are {headings:?}, the groups {wanted:?}"
            );
            Ok(())
        },
    );
    steps.step(
        "a screen reader hears why restoring cannot be chosen",
        |world, _, _| {
            let brick = shown(world)?;
            let nav = brick.item(world, "nav")?;
            let nodes = world.accessible_nodes(nav)?;
            let Some(button) = nodes
                .iter()
                .find(|node| node.object_name == "restoreDefaults")
            else {
                crate::fail!("a screen reader finds no restore button");
            };
            expect!(
                button.states.iter().any(|state| state == "disabled")
                    && button.description.contains("at their defaults"),
                "it hears {:?}, {:?}",
                button.description,
                button.states
            );
            Ok(())
        },
    );

    // The keybindings list.
    steps.step("the user tabs to the list of bindings", |world, _, _| {
        let (brick, _) = keybindings(world)?;
        for _ in 0..12 {
            brick.press(world, "tab")?;
            if keyboard(world)? != Keyboard::Outside {
                return Ok(());
            }
        }
        crate::fail!("Tab never reached the list");
    });
    steps.step(
        "the keyboard is on the (first|second) binding",
        |world, c, _| keyboard_is(world, &Keyboard::Binding(i32::from(c[0] == "second"))),
    );
    steps.step(
        "the user moves to the second binding and opens it from the keyboard",
        |world, _, _| {
            let (brick, _) = keybindings(world)?;
            brick.press(world, "down")?;
            brick.press(world, "enter")?;
            Ok(())
        },
    );
    steps.step(
        "the keyboard is on the second binding's shortcut",
        |world, _, _| keyboard_is(world, &Keyboard::Control(1, "keyField")),
    );
    steps.step("the user tabs on once", |world, _, _| {
        let (brick, _) = keybindings(world)?;
        brick.press(world, "tab")?;
        Ok(())
    });
    steps.step(
        "the keyboard is on another control of the second binding",
        |world, _, _| {
            let at = keyboard(world)?;
            expect!(
                matches!(at, Keyboard::Control(1, name) if name != "keyField"),
                "the keyboard is on {at:?}"
            );
            Ok(())
        },
    );
    steps.step("the user leaves the binding with Escape", |world, _, _| {
        let (brick, _) = keybindings(world)?;
        let taken = brick.press(world, "escape")?;
        expect!(taken, "Escape went on to the page");
        Ok(())
    });
    steps.step(
        "the keyboard has left the list of bindings",
        |world, _, _| keyboard_is(world, &Keyboard::Outside),
    );

    // The shared controls.
    steps.step(
        "a text field's outline has a contrast of at least ([\\d.]+) to 1 with what is around it",
        |world, c, _| reads(world, "input", &c[0]),
    );
    steps.step(
        "its hint has a contrast of at least ([\\d.]+) to 1",
        |world, c, _| reads(world, "placeholder", &c[0]),
    );
    steps.step(
        "a button, a text field and the settings navigation are on screen",
        |world, _, _| {
            Brick::show(
                world,
                "import QtQuick\nimport HalC2.Bricks\n\
                 Item {\n\
                   ShellButton { objectName: \"sampleButton\"; text: \"Save changes\" }\n\
                   ShellTextField { objectName: \"sampleField\"; y: 100; width: 300; text: \"Typed\" }\n\
                   SettingsNav { y: 200; height: parent.height - y }\n\
                 }\n",
                640.0,
                900.0,
            )?;
            world.sync()?;
            let before = heights(world)?;
            world.part::<TextBefore>().0 = before.into_iter().map(|(_, text, _)| text).collect();
            Ok(())
        },
    );
    steps.step(
        "the user sets the interface font size to (\\d+)",
        |world, c, _| {
            let size: i64 = c[0].parse().unwrap_or(0);
            let engine = world.engine().clone();
            Settings::of(&engine).set(&engine, "fontSizeInterface", json!(size));
            world.wait_for("the font size to be saved", move |w| {
                Settings::of(w.engine()).setting(w.engine(), "fontSizeInterface")
                    == Some(json!(size))
            })
        },
    );
    steps.step("the system asks for text twice as large", |world, _, _| {
        ljos::testing::update_system_prefs(world.engine(), |prefs| prefs.font_scale = 2.0);
        world.pump()
    });
    steps.step(
        "the (.+) settings are on screen in a small window",
        |world, c, _| {
            let page = SMALL_PAGE.replace("%PAGE%", &c[0].replace(' ', ""));
            Brick::show(world, &page, 380.0, 900.0)?;
            world.sync()
        },
    );
    steps.step(
        "nothing on the page runs past its right edge",
        |world, _, _| {
            world.sync()?;
            let page = shown(world)?.item(world, "smallPage")?;
            let past = world
                .engine()
                .invoke_by_name(page, "past", &[])
                .map_err(|e| Failure(format!("past: {e:?}")))?;
            let past = world.engine().to_js_string(&past).to_string();
            expect!(past.is_empty(), "past the edge: {past}");
            Ok(())
        },
    );
    steps.step(
        "their text is larger and none of it is cut off",
        |world, _, _| {
            world.sync()?;
            let before = std::mem::take(&mut world.part::<TextBefore>().0);
            let now = heights(world)?;
            for ((name, text, height), before) in now.into_iter().zip(before) {
                expect!(
                    before > 0.0 && text > before,
                    "{name}'s text went from {before} to {text}"
                );
                expect!(height >= text, "{name} is {height} for text of {text}");
            }
            Ok(())
        },
    );
}
