//! The Liquid Glass shell (packages/qml/HalC2/Bricks/GlassShell.qml) as the
//! system's settings change: the sidebar solid under Reduce Transparency,
//! the separators strong under Increase Contrast, no slides under Reduce
//! Motion, and nothing drawn again while it is left alone
//! (features/desktop/glass-shell.feature).

use std::sync::Arc;

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::qml::Roots;
use ljos::prelude::{ObjectId, Value};
use ljos::testing::Contrast;
use serde_json::json;
use tempfile::TempDir;

use crate::{Hub, Window};

const PROBE: &str = "import HalC2.Bricks\nGlassShell {}\n";

/// A see-through window with glass behind it, as the macOS build's theme
/// asks for.
const GLASS_THEME: &str = r#"{"window": {"transparent": true, "blur": true, "liquidGlass": true}}"#;

/// The glass theme, but with the system's frame.
const FRAMED_THEME: &str =
    r#"{"window": {"transparent": true, "blur": true, "liquidGlass": true, "frameless": false}}"#;

/// A hub whose theme.json asks for a glass window, and the shell in it.
fn glass_shell() -> (Hub, TempDir, ObjectId, Window) {
    glass_shell_with(GLASS_THEME)
}

/// A hub with `theme` as its theme.json, and the glass shell in it.
fn glass_shell_with(theme: &str) -> (Hub, TempDir, ObjectId, Window) {
    let dir = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    std::fs::write(dir.path().join("theme.json"), theme).unwrap();
    // A user past onboarding, so the shell's body shows, not the wizard.
    std::fs::write(
        dir.path().join("preferences.json"),
        r#"{"onboardingCompletedAt":"2026-01-01T00:00:00.000Z"}"#,
    )
    .unwrap();
    let hub = Hub::with(Launch {
        config_dir: Some(dir.path().to_owned()),
        ..Launch::default()
    });
    let probe = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(probe.path().join("GlassProbe.qml"), PROBE).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(probe.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    let (root, window) = hub.show(compiled.source, "GlassProbe");
    window.resize(1360.0, 860.0);
    hub.advance(0);
    (hub, dir, root, window)
}

/// The first object under `obj` whose objectName is `name`.
fn named(hub: &Hub, obj: ObjectId, name: &str) -> ObjectId {
    fn find(hub: &Hub, obj: ObjectId, name: &str) -> Option<ObjectId> {
        let e = &hub.engine;
        e.children(obj).into_iter().find_map(|c| {
            if e.to_js_string(&e.read_by_name(c, "objectName")) == name {
                Some(c)
            } else {
                find(hub, c, name)
            }
        })
    }
    find(hub, obj, name).unwrap_or_else(|| panic!("no {name} in the shell"))
}

/// `prop` as QML shows it: a colour `#rrggbb` when opaque, `#aarrggbb`
/// with alpha.
fn text(hub: &Hub, obj: ObjectId, prop: &str) -> String {
    hub.engine
        .to_js_string(&hub.engine.read_by_name(obj, prop))
        .to_string()
}

/// `prop` as a number.
fn number(hub: &Hub, obj: ObjectId, prop: &str) -> f64 {
    text(hub, obj, prop)
        .parse()
        .unwrap_or_else(|_| panic!("{prop} is a number"))
}

/// Where `obj` is in the window: (x, y).
fn scene(hub: &Hub, obj: ObjectId) -> (f64, f64) {
    match hub
        .engine
        .invoke_by_name(
            obj,
            "mapToItem",
            &[Value::Null, Value::Real(0.0), Value::Real(0.0)],
        )
        .expect("mapToItem")
    {
        Value::Point(p) => (p.x, p.y),
        other => panic!("a point: {other:?}"),
    }
}

fn drawn(hub: &Hub, role: &str) -> String {
    let c = hal_c2_shell::theme::drawn_color(&hub.engine, role).expect(role);
    hub.engine.to_js_string(&Value::Color(c)).to_string()
}

// Reduce Transparency: the window is solid, so the sidebar fills with its
// own colour at full strength, and goes back to the glass tint after.
#[test]
fn reduce_transparency_draws_the_sidebar_solid() {
    let (hub, _dir, root, _window) = glass_shell();
    let navigation = named(&hub, root, "glassNavigation");
    let see_through = text(&hub, navigation, "color");
    assert_eq!(
        see_through.len(),
        9,
        "a tinted sidebar over glass: {see_through}"
    );

    ljos::testing::update_system_prefs(&hub.engine, |p| p.reduced_transparency = true);
    hub.advance(0);
    assert_eq!(text(&hub, navigation, "color"), drawn(&hub, "sidebar"));
    assert_eq!(text(&hub, root, "color"), drawn(&hub, "canvas"));

    ljos::testing::update_system_prefs(&hub.engine, |p| p.reduced_transparency = false);
    hub.advance(0);
    assert_eq!(text(&hub, navigation, "color"), see_through);
    assert_eq!(text(&hub, root, "color"), "#00000000");
}

// Increase Contrast: the separators beside the sidebar and the inspector
// take the strong border colour, and lose it again after.
#[test]
fn increase_contrast_draws_the_separators_strong() {
    let (hub, _dir, root, _window) = glass_shell();
    let quiet = text(&hub, root, "hairline");
    assert_ne!(quiet, drawn(&hub, "borderStrong"));

    ljos::testing::update_system_prefs(&hub.engine, |p| p.contrast = Contrast::High);
    hub.advance(0);
    assert_eq!(text(&hub, root, "hairline"), drawn(&hub, "borderStrong"));

    ljos::testing::update_system_prefs(&hub.engine, |p| p.contrast = Contrast::NoPreference);
    hub.advance(0);
    assert_eq!(text(&hub, root, "hairline"), quiet);
}

// Reduce Motion: the sidebar and inspector appear without sliding.
#[test]
fn reduce_motion_stops_the_slides() {
    let (hub, _dir, root, _window) = glass_shell();
    assert_eq!(text(&hub, root, "slideDuration"), "220");
    ljos::testing::update_system_prefs(&hub.engine, |p| p.reduced_motion = true);
    hub.advance(0);
    assert_eq!(text(&hub, root, "slideDuration"), "0");
    assert_eq!(text(&hub, root, "inspectorDuration"), "0");
}

// Left alone, the shell draws nothing new: no part of it repaints.
#[test]
fn the_glass_shell_is_still_while_idle() {
    let (hub, _dir, root, window) = glass_shell();
    hub.advance(2000);
    let parts = [
        "glassContent",
        "glassNavigation",
        "glassScrollEdge",
        "glassInspector",
    ]
    .map(|name| (name, named(&hub, root, name)));
    let painted =
        |window: &Window| parts.map(|(name, item)| (name, window.0.borrow().painted(item)));
    let before = painted(&window);
    hub.advance(5000);
    let after = painted(&window);
    for ((name, a), (_, b)) in before.iter().zip(&after) {
        let same = match (a, b) {
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            (None, None) => true,
            _ => false,
        };
        assert!(same, "{name} painted again while idle");
    }
}

// The traffic lights share the toolbar band: the shell asks AppKit for a
// toolbar-height bar, and its leading group starts past the buttons' width
// as AppKit reports it, centred in the band as the lights are.
#[test]
fn the_leading_group_clears_the_window_controls() {
    let (hub, _dir, root, _window) = glass_shell();
    assert_eq!(text(&hub, root, "unifiedToolbar"), "true");
    let leading = named(&hub, root, "glassLeading");
    assert_eq!(number(&hub, leading, "x"), 10.0, "no buttons, a margin");

    hub.engine
        .write_by_name(root, "windowControlsWidth", Value::Real(78.0))
        .unwrap();
    hub.advance(0);
    assert!(
        number(&hub, leading, "x") >= 78.0 + 8.0,
        "clear of the lights"
    );
    let band = number(&hub, root, "chromeHeight");
    let middle = number(&hub, leading, "y") + number(&hub, leading, "height") / 2.0;
    assert!((middle - band / 2.0).abs() <= 1.0, "centred in the band");
}

// The inspector's tabs share the toolbar's line: its header is the band,
// from the window's top edge, not a strip of its own below it.
#[test]
fn the_inspector_header_shares_the_toolbar_band() {
    let (hub, _dir, root, _window) = glass_shell();
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "panel",
        json!({"isOpen": true, "activeId": "", "tabs": [], "canAdd": [], "width": 540, "transitionMs": 0}),
    );
    hub.advance(0);
    let header = named(&hub, root, "panelHeader");
    let band = number(&hub, root, "chromeHeight");
    assert_eq!(scene(&hub, header).1, 0.0, "from the window's top");
    assert_eq!(number(&hub, header, "height"), band);
}

// The connection's chip is a status in the toolbar, apart from the
// actions: beside the trailing group, centred in the band, with the
// header's buttons ending before it and the window's own chip not shown.
#[test]
fn the_connection_chip_sits_apart_in_the_toolbar() {
    let (hub, _dir, root, _window) = glass_shell();
    let requests: Vec<_> = (0..20)
        .map(|i| json!({"id": i.to_string(), "method": "thread.read", "environment": "here", "started": "now"}))
        .collect();
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "slowRequests",
        json!({"title": "Some requests are slow", "description": "", "requests": requests}),
    );
    hub.advance(0);
    assert_eq!(text(&hub, root, "connectionNotice"), "false");

    let chip = named(&hub, root, "glassConnection");
    assert_eq!(text(&hub, chip, "visible"), "true");
    let (chip_x, chip_y) = scene(&hub, chip);
    let chip_right = chip_x + number(&hub, chip, "width");
    let band = number(&hub, root, "chromeHeight");
    let middle = chip_y + number(&hub, chip, "chipHeight") / 2.0;
    assert!((middle - band / 2.0).abs() <= 1.0, "centred in the band");

    let trailing = named(&hub, root, "glassTrailing");
    assert!(
        chip_right <= scene(&hub, trailing).0,
        "before the trailing group"
    );
    let header = named(&hub, root, "glassWorkspace");
    let header_right = scene(&hub, header).0 + number(&hub, header, "width");
    assert!(header_right <= chip_x, "the header's buttons end before it");
}

// Zoomed out, the body is smaller but AppKit's buttons are not: the leading
// group still starts just past them, in window points.
#[test]
fn the_leading_group_clears_the_window_controls_zoomed_out() {
    let (hub, _dir, root, _window) = glass_shell();
    hub.engine
        .write_by_name(root, "windowControlsWidth", Value::Real(78.0))
        .unwrap();
    for _ in 0..2 {
        assert!(Commands::of(&hub.engine).run(&hub.engine, "view.zoomOut"));
    }
    hub.advance(0);
    assert!(number(&hub, root, "zoom") < 0.9, "zoomed out");
    let x = scene(&hub, named(&hub, root, "glassLeading")).0;
    assert!(
        (78.0 + 8.0..=78.0 + 12.0).contains(&x),
        "clear of the lights, and no further: {x}"
    );
}

// A theme that asks for the system's frame keeps the system's title bar:
// the shell asks for no content under it.
#[test]
fn a_framed_theme_keeps_the_system_title_bar() {
    let (hub, _dir, root, _window) = glass_shell_with(FRAMED_THEME);
    assert_eq!(number(&hub, root, "flags"), 1.0, "Qt.Window alone");
    let (hub, _dir, root, _window) = glass_shell();
    assert_ne!(number(&hub, root, "flags"), 1.0, "under the bar");
}

// The thread details (threadPanel.toggle) show beside the conversation, and
// the header carries their toggle.
#[test]
fn the_thread_details_show_beside_the_conversation() {
    let (hub, _dir, root, _window) = glass_shell();
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "panel",
        json!({"isOpen": false, "activeId": "", "tabs": [], "canAdd": [], "width": 540, "transitionMs": 0,
               "detailsOpen": true, "details": {"relations": []}}),
    );
    hub.advance(0);
    let details = named(&hub, root, "threadDetailsPanel");
    assert_eq!(text(&hub, details, "visible"), "true");
    let content = named(&hub, root, "glassContent");
    let (x, y) = scene(&hub, details);
    let content_right = scene(&hub, content).0 + number(&hub, content, "width");
    assert!(
        (x + number(&hub, details, "width") - content_right).abs() <= 1.0,
        "at the content's trailing edge"
    );
    assert!(y >= number(&hub, root, "chromeHeight"), "under the band");
    let header = named(&hub, root, "glassWorkspace");
    assert_eq!(text(&hub, header, "detailsToggle"), "true");
}

// Files dropped on the conversation go to its draft, and a folder dropped
// anywhere else opens as a project: both targets are there, the
// conversation's over the thread under the band.
#[test]
fn the_window_takes_dropped_files_and_folders() {
    let (hub, _dir, root, _window) = glass_shell();
    let folder = named(&hub, root, "glassFolderDrop");
    assert_eq!(number(&hub, folder, "width"), 1360.0, "the whole window");
    let drop = named(&hub, root, "glassConversationDrop");
    let content = named(&hub, root, "glassContent");
    let (x, y) = scene(&hub, drop);
    assert_eq!(x, scene(&hub, content).0, "from the content's leading edge");
    assert_eq!(y, number(&hub, root, "chromeHeight"), "under the band");
    assert!(number(&hub, drop, "height") > 0.0);
}

// In a narrow window, the connection's opened panel keeps to the room
// before the trailing group, so none of it is cut off.
#[test]
fn the_opened_connection_notice_fits_before_the_trailing_group() {
    let (hub, _dir, root, window) = glass_shell();
    window.resize(760.0, 860.0);
    let requests: Vec<_> = (0..20)
        .map(|i| json!({"id": i.to_string(), "method": "thread.read", "environment": "here", "started": "now"}))
        .collect();
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "slowRequests",
        json!({"title": "Some requests are slow", "description": "", "requests": requests}),
    );
    hub.advance(0);
    let notice = named(&hub, root, "glassConnection");
    hub.engine
        .write_by_name(notice, "open", Value::Bool(true))
        .unwrap();
    hub.advance(0);
    let content = named(&hub, root, "glassContent");
    let (x, _) = scene(&hub, notice);
    assert!(
        x >= scene(&hub, content).0,
        "starts inside the content: {x}"
    );
    let right = x + number(&hub, notice, "width");
    assert!(right <= scene(&hub, named(&hub, root, "glassTrailing")).0);
}
