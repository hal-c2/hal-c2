//! The Liquid Glass shell (packages/qml/HalC2/Bricks/GlassShell.qml) as the
//! system's settings change: the sidebar solid under Reduce Transparency,
//! the separators strong under Increase Contrast, no slides under Reduce
//! Motion, and nothing drawn again while it is left alone; and what
//! DefaultLayout has that the glass shell keeps: the folder explorer, the
//! floating device, the status bar's slot, the thread's stage, and the
//! toolbar and navigation panel a user's shell fills in
//! (features/desktop/glass-shell.feature).

use std::sync::Arc;

use hal_c2_shell::Launch;
use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::commands::Commands;
use hal_c2_shell::controllers::toasts::Toasts;
use hal_c2_shell::qml::Roots;
use ljos::keys::{KeyEvent, key};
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
    glass_shell_from(theme, PROBE)
}

/// A hub with `theme` as its theme.json, and `probe` (a GlassShell) in it.
fn glass_shell_from(theme: &str, probe_source: &str) -> (Hub, TempDir, ObjectId, Window) {
    let (hub, dir, root, window, _) = glass_shell_with_files(theme, probe_source, &[]);
    (hub, dir, root, window)
}

/// As `glass_shell_from`, with `files` (a name and its QML) compiled beside
/// the probe, as the app runs compiled QML only; and each file's URL.
fn glass_shell_with_files(
    theme: &str,
    probe_source: &str,
    files: &[(&str, &str)],
) -> (Hub, TempDir, ObjectId, Window, Vec<String>) {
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
    std::fs::write(probe.path().join("GlassProbe.qml"), probe_source).expect("the probe");
    let urls = files
        .iter()
        .map(|(name, source)| {
            let path = probe.path().join(name);
            std::fs::write(&path, source).expect("the file");
            url::Url::from_file_path(&path).unwrap().to_string()
        })
        .collect();
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(probe.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    let (root, window) = hub.show(compiled.source, "GlassProbe");
    window.resize(1360.0, 860.0);
    hub.advance(0);
    (hub, dir, root, window, urls)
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

/// The toolbar's connection chip: the ConnectionNotice in the band's place
/// for it (`glassConnection`).
fn band_chip(hub: &Hub, root: ObjectId) -> ObjectId {
    named(hub, named(hub, root, "glassConnection"), "connectionNotice")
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

// The thread's panel arriving after the shell has loaded, as it does from
// the MC: the inspector's toggle shows in the trailing group, on its glass.
#[test]
fn the_inspector_toggle_shows_once_the_panel_arrives() {
    let (hub, _dir, root, _window) = glass_shell();
    let toggle = named(&hub, root, "glassInspectorToggle");
    let trailing = named(&hub, root, "glassTrailing");
    assert_eq!(text(&hub, toggle, "visible"), "false", "no panel yet");
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "panel",
        json!({"isOpen": false, "activeId": "", "tabs": [], "canAdd": [], "width": 540,
               "transitionMs": 0, "floatingDevice": null}),
    );
    hub.advance(0);
    assert_eq!(text(&hub, toggle, "visible"), "true", "the toggle shows");
    let width = number(&hub, toggle, "width");
    assert!(
        number(&hub, trailing, "width") >= width,
        "the trailing group makes room for it"
    );
    let (x, _) = scene(&hub, toggle);
    assert!(
        x >= scene(&hub, trailing).0 && x + width <= right(&hub, trailing),
        "in the trailing group"
    );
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
// header's buttons ending before it, and the shell's own notice, so the
// bricks show none of theirs.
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
    assert_eq!(
        number(&hub, root, "shellConnectionNotices"),
        1.0,
        "the shell's own notice is on screen, so the bricks stand down"
    );

    let chip = band_chip(&hub, root);
    assert_eq!(text(&hub, chip, "visible"), "true");
    let (chip_x, chip_y) = scene(&hub, chip);
    let chip_right = chip_x + number(&hub, chip, "width");
    let band = number(&hub, root, "chromeHeight");
    let middle = chip_y + number(&hub, chip, "height") / 2.0;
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

// In a narrow window, the connection's opened popover stays inside the
// window, so none of it is cut off, and the chip stays where it was, before
// the trailing group.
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
    let notice = band_chip(&hub, root);
    let closed = (scene(&hub, notice), number(&hub, notice, "width"));
    hub.engine
        .write_by_name(notice, "open", Value::Bool(true))
        .unwrap();
    hub.advance(300);
    let panel = named(&hub, notice, "connectionNoticePanel");
    assert!(
        hub.engine.read_by_name(panel, "opened").to_boolean(),
        "the popover opens"
    );
    let surface = match hub.engine.read_by_name(panel, "background") {
        Value::Object(surface) => surface,
        other => panic!("the popover's surface: {other:?}"),
    };
    let (left, top) = scene(&hub, surface);
    let (width, height) = (
        number(&hub, surface, "width"),
        number(&hub, surface, "height"),
    );
    assert!(
        left >= 0.0 && top >= 0.0 && left + width <= 760.0 && top + height <= 860.0,
        "the popover at ({left}, {top}) {width}x{height} is in the window"
    );
    assert_eq!(
        (scene(&hub, notice), number(&hub, notice, "width")),
        closed,
        "the chip stays where it was"
    );
    let content = named(&hub, root, "glassContent");
    let (x, _) = scene(&hub, notice);
    assert!(
        x >= scene(&hub, content).0,
        "starts inside the content: {x}"
    );
    let right = x + number(&hub, notice, "width");
    assert!(right <= scene(&hub, named(&hub, root, "glassTrailing")).0);
}

/// `obj`'s right edge in the window.
fn right(hub: &Hub, obj: ObjectId) -> f64 {
    scene(hub, obj).0 + number(hub, obj, "width")
}

// The folder explorer (folders.toggle) opens from the command palette and
// the action alike, beside the thread under the band, and closes again.
#[test]
fn the_folder_explorer_opens_beside_the_thread() {
    let (hub, _dir, root, _window) = glass_shell();
    let host = named(&hub, root, "folderExplorerHost");
    let thread = named(&hub, root, "threadArea");
    let content = named(&hub, root, "glassContent");
    assert_eq!(text(&hub, host, "visible"), "false");
    let thread_x = scene(&hub, thread).0;

    assert!(Commands::of(&hub.engine).run(&hub.engine, "folders.toggle"));
    hub.advance(0);
    assert_eq!(text(&hub, host, "visible"), "true");
    named(&hub, host, "folderExplorer");
    let (x, y) = scene(&hub, host);
    assert_eq!(x, scene(&hub, content).0, "at the content's leading edge");
    assert!(y >= number(&hub, root, "chromeHeight"), "under the band");
    assert_eq!(
        scene(&hub, thread).0,
        right(&hub, host),
        "the thread after it"
    );

    hub.dispatch("folders.toggle", json!({}));
    hub.advance(0);
    assert_eq!(text(&hub, host, "visible"), "false");
    assert_eq!(
        scene(&hub, thread).0,
        thread_x,
        "the thread has its room back"
    );
}

// A device floated over the chat shows in the content's corner while the
// inspector is closed, and goes home when it opens.
#[test]
fn a_floating_device_shows_over_the_content() {
    let (hub, _dir, root, _window) = glass_shell();
    let device = named(&hub, root, "floatingDevice");
    assert_eq!(text(&hub, device, "visible"), "false");
    let panel = |open: bool| {
        json!({"isOpen": open, "activeId": "", "tabs": [], "canAdd": [], "width": 540,
               "transitionMs": 0, "floatingDevice": "device:local:A"})
    };
    Bridge::main(&hub.engine).publish(&hub.engine, "panel", panel(false));
    hub.advance(0);
    assert_eq!(text(&hub, device, "visible"), "true");
    let content = named(&hub, root, "glassContent");
    assert_eq!(right(&hub, device) + 16.0, right(&hub, content));
    assert!(scene(&hub, device).0 >= scene(&hub, content).0);

    Bridge::main(&hub.engine).publish(&hub.engine, "panel", panel(true));
    hub.advance(0);
    assert_eq!(text(&hub, device, "visible"), "false");
}

/// A plugin's status bar part, with a size of its own.
const STATUS_PART: &str = r#"
import QtQuick

Rectangle {
    objectName: "statusClock"
    implicitWidth: 64
    implicitHeight: 18
    color: "gray"
}
"#;

/// The glass shell with `STATUS_PART` compiled in, and its URL.
fn with_status_part() -> (Hub, TempDir, ObjectId, Window, String) {
    let (hub, dir, root, window, mut urls) =
        glass_shell_with_files(GLASS_THEME, PROBE, &[("StatusClock.qml", STATUS_PART)]);
    (hub, dir, root, window, urls.remove(0))
}

/// An MC plugin contributes the part at `url` to the status bar.
fn contribute_status(hub: &Hub, url: &str) {
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "mcPlugins",
        json!({"slots": [{"slot": "statusbar", "url": url,
                          "pluginId": "clock", "environment": "here", "order": 1}]}),
    );
    hub.advance(0);
}

// What plugins add to the status bar sits in the toolbar band, before the
// trailing group, with the header ending before it: no strip of its own.
// The part is drawn there, at its own size, not merely listed.
#[test]
fn the_status_bar_slot_sits_in_the_band() {
    let (hub, _dir, root, _window, url) = with_status_part();
    let slot = named(&hub, root, "statusbarSlot");
    assert_eq!(text(&hub, slot, "name"), "statusbar");
    assert_eq!(text(&hub, slot, "visible"), "false", "absent while empty");

    contribute_status(&hub, &url);
    assert_eq!(text(&hub, slot, "visible"), "true");
    let clock = named(&hub, slot, "statusClock");
    let (x, y) = scene(&hub, clock);
    let (width, height) = (number(&hub, clock, "width"), number(&hub, clock, "height"));
    assert!(width > 0.0 && height > 0.0, "drawn: {width}x{height}");
    let band = number(&hub, root, "chromeHeight");
    assert!(y >= 0.0 && y + height <= band, "in the band");
    let content = named(&hub, root, "glassContent");
    assert!(x >= scene(&hub, content).0, "inside the content");
    assert!(
        x + width <= scene(&hub, named(&hub, root, "glassTrailing")).0,
        "before the trailing group"
    );
    let header = named(&hub, root, "glassWorkspace");
    assert!(
        right(&hub, header) <= scene(&hub, slot).0,
        "the header's buttons end before it"
    );

    Bridge::main(&hub.engine).publish(&hub.engine, "mcPlugins", json!({"slots": []}));
    hub.advance(0);
    assert_eq!(text(&hub, slot, "visible"), "false", "gone with the plugin");
}

// The plugin's status keeps its place before the connection's chip when
// the chip's popover opens: in a narrow window it stays whole inside the
// content.
#[test]
fn the_plugin_status_stays_put_when_the_connection_notice_opens() {
    let (hub, _dir, root, window, url) = with_status_part();
    window.resize(760.0, 860.0);
    contribute_status(&hub, &url);
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "slowRequests",
        json!({"title": "Some requests are slow", "description": "",
               "requests": [{"id": "1", "method": "thread.read", "environment": "here", "started": "now"}]}),
    );
    hub.advance(0);
    let clock = named(&hub, root, "statusClock");
    let notice = band_chip(&hub, root);
    let closed = scene(&hub, clock).0;
    assert!(
        right(&hub, clock) <= scene(&hub, notice).0,
        "before the chip"
    );

    hub.engine
        .write_by_name(notice, "open", Value::Bool(true))
        .unwrap();
    hub.advance(0);
    assert_eq!(scene(&hub, clock).0, closed, "where it was");
    let content = named(&hub, root, "glassContent");
    assert!(
        closed >= scene(&hub, content).0,
        "inside the content: {closed}"
    );
}

// A computer with a long name: the chip's word elides, so the chip keeps to
// the room before the trailing group, closed and with its popover open.
#[test]
fn a_long_computer_name_keeps_the_chip_in_its_room() {
    let (hub, _dir, root, window) = glass_shell();
    window.resize(760.0, 860.0);
    // Connected, so the chip speaks for the computer, not for the window's
    // first connection (connecting until the MC's shell snapshot lands).
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "connection",
        json!({"phase": "connected", "state": "ready", "status": "Connected", "title": "",
               "detail": "", "settling": false, "versionWarning": null}),
    );
    let label = "a-computer-with-a-very-long-name-that-goes-on-and-on-and-on.example.internal";
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "threadComputer",
        json!({"kind": "offline", "environmentId": "far", "title": format!("{label} is offline"),
               "detail": "", "canReconnect": true, "canDisconnect": false}),
    );
    hub.advance(0);
    let notice = band_chip(&hub, root);
    assert_eq!(
        text(&hub, notice, "source"),
        "computer",
        "the chip is the computer's: {}",
        text(&hub, notice, "tip")
    );
    let maximum = number(&hub, notice, "maximumWidth");
    let content = named(&hub, root, "glassContent");
    let trailing = scene(&hub, named(&hub, root, "glassTrailing")).0;
    for open in [false, true] {
        hub.engine
            .write_by_name(notice, "open", Value::Bool(open))
            .unwrap();
        hub.advance(0);
        let width = number(&hub, notice, "width");
        assert!(width <= maximum, "open {open}: {width} within {maximum}");
        let (x, _) = scene(&hub, notice);
        assert!(
            x >= scene(&hub, content).0,
            "open {open}: starts inside the content: {x}"
        );
        assert!(
            x + width <= trailing,
            "open {open}: ends before the trailing group"
        );
    }
    let tip = text(&hub, notice, "tip");
    assert!(tip.contains(label), "the tooltip has the whole name: {tip}");
}

// A plugin's status and a long computer name together: the chip's word
// elides first, so the status stays whole inside the band, before the chip.
#[test]
fn a_long_computer_name_leaves_the_plugin_status_in_the_band() {
    let (hub, _dir, root, window, url) = with_status_part();
    window.resize(760.0, 860.0);
    contribute_status(&hub, &url);
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "connection",
        json!({"phase": "connected", "state": "ready", "status": "Connected", "title": "",
               "detail": "", "settling": false, "versionWarning": null}),
    );
    let label = "a-computer-with-a-very-long-name-that-goes-on-and-on-and-on.example.internal";
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "threadComputer",
        json!({"kind": "offline", "environmentId": "far", "title": format!("{label} is offline"),
               "detail": "", "canReconnect": true, "canDisconnect": false}),
    );
    hub.advance(0);
    let notice = band_chip(&hub, root);
    assert_eq!(text(&hub, notice, "source"), "computer");
    let clock = named(&hub, root, "statusClock");
    let (x, y) = scene(&hub, clock);
    let (width, height) = (number(&hub, clock, "width"), number(&hub, clock, "height"));
    assert!(width > 0.0, "drawn");
    let content = scene(&hub, named(&hub, root, "glassContent")).0;
    assert!(x >= content, "starts inside the band: {x} from {content}");
    assert!(
        y >= 0.0 && y + height <= number(&hub, root, "chromeHeight"),
        "in the band"
    );
    assert!(
        right(&hub, clock) <= scene(&hub, notice).0,
        "before the chip"
    );
    assert!(
        right(&hub, notice) <= scene(&hub, named(&hub, root, "glassTrailing")).0,
        "the chip ends before the trailing group"
    );
}

/// A thread with a Files tab on its stage: beside the conversation, or
/// over it with the timeline put away (`focus`).
fn show_stage(hub: &Hub, focus: bool) {
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "route",
        json!({"kind": "thread", "threadKey": "here:t1"}),
    );
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "panel",
        json!({"isOpen": false, "activeId": "", "tabs": [], "canAdd": [], "width": 540,
               "transitionMs": 0,
               "stage": {"chatWidth": 0, "focus": focus, "focused": 0, "layout": "single",
                         "panes": ["files"], "tabs": [{"id": "files", "kind": "files", "title": "Files"}]}}),
    );
    hub.advance(0);
}

// Files dropped on a thread's stage are not the composer's: beside the
// conversation the drop stops at the stage's leading edge, and over the
// timeline it starts under the stage, keeping the composer.
#[test]
fn drops_on_the_stage_skip_the_composer() {
    let (hub, _dir, root, _window) = glass_shell();
    let drop = named(&hub, root, "glassConversationDrop");
    let stage = named(&hub, root, "stage");

    show_stage(&hub, false);
    assert_eq!(text(&hub, stage, "visible"), "true");
    assert!(
        number(&hub, drop, "width") > 0.0,
        "the conversation still takes drops"
    );
    assert!(
        right(&hub, drop) <= scene(&hub, stage).0,
        "beside: stops short of the stage"
    );
    assert_eq!(scene(&hub, drop).1, number(&hub, root, "chromeHeight"));

    show_stage(&hub, true);
    assert_eq!(text(&hub, stage, "visible"), "true");
    let stage_bottom = scene(&hub, stage).1 + number(&hub, stage, "height");
    assert!(
        scene(&hub, drop).1 >= stage_bottom,
        "over: starts under the stage"
    );
    assert!(
        number(&hub, drop, "height") > 0.0,
        "the composer still takes drops"
    );
}

// A thread's stage shows beside the conversation, and files dropped on
// the conversation stop short of it.
#[test]
fn the_stage_shows_beside_the_conversation() {
    let (hub, _dir, root, _window) = glass_shell();
    show_stage(&hub, false);
    let Value::Object(stage) = hub.engine.read_by_name(root, "stage") else {
        panic!("the shell's stage alias");
    };
    assert_eq!(stage, named(&hub, root, "stage"), "the thread's stage");
    assert_eq!(text(&hub, stage, "visible"), "true");
    let thread = named(&hub, root, "threadArea");
    assert_eq!(
        right(&hub, stage),
        right(&hub, thread),
        "at the thread's trailing edge"
    );
    let drop = named(&hub, root, "glassConversationDrop");
    assert!(
        right(&hub, drop) <= scene(&hub, stage).0,
        "drops stop short of it"
    );

    Bridge::main(&hub.engine).publish(&hub.engine, "route", json!({"kind": "draft"}));
    hub.advance(0);
    assert_eq!(text(&hub, stage, "visible"), "false", "a thread's only");
}

/// The glass shell with a toolbar and a navigation panel filled in, as a
/// user's shell fills DefaultShell's.
const FILLED: &str = r#"
import QtQuick
import HalC2.Bricks

GlassShell {
    toolbar: Rectangle { objectName: "userToolbar"; implicitHeight: 32 }
    navigationPanel: Rectangle { objectName: "userPanel"; implicitWidth: 280 }
}
"#;

// A user's shell fills the toolbar: under the band, across the content.
#[test]
fn a_user_toolbar_shows_under_the_band() {
    let (hub, _dir, root, _window) = glass_shell_from(GLASS_THEME, FILLED);
    let toolbar = named(&hub, root, "userToolbar");
    let band = number(&hub, root, "chromeHeight");
    assert_eq!(scene(&hub, toolbar).1, band, "under the band");
    assert_eq!(number(&hub, toolbar, "height"), 32.0);
    let content = named(&hub, root, "glassContent");
    assert_eq!(scene(&hub, toolbar).0, scene(&hub, content).0);
    assert_eq!(
        number(&hub, toolbar, "width"),
        number(&hub, content, "width")
    );
}

// A user's shell fills the navigation panel: beside the thread list in a
// wide window and under it in a narrower one.
#[test]
fn a_user_navigation_panel_shows_beside_or_under_the_list() {
    let (hub, _dir, root, window) = glass_shell_from(GLASS_THEME, FILLED);
    let content = named(&hub, root, "glassContent");
    let panel = named(&hub, root, "userPanel");
    let list = named(&hub, root, "glassSidebar");
    assert_eq!(text(&hub, panel, "visible"), "true");
    assert_eq!(scene(&hub, panel).0, right(&hub, list), "beside the list");
    assert_eq!(
        right(&hub, panel),
        scene(&hub, content).0,
        "before the content"
    );

    window.resize(1000.0, 860.0);
    hub.advance(0);
    assert_eq!(scene(&hub, panel).0, scene(&hub, list).0, "under the list");
    assert!(scene(&hub, panel).1 > scene(&hub, list).1);
}

// The sidebar's breakpoint is the layout's: the window's width over the
// zoom, rounded as ShellWindow reports it. At 825 points zoomed in twice
// (687.5) both say there is room; at 824 both say there is not.
#[test]
fn the_sidebar_breakpoint_is_the_layouts() {
    let (hub, _dir, root, window) = glass_shell();
    for _ in 0..2 {
        assert!(Commands::of(&hub.engine).run(&hub.engine, "view.zoomIn"));
    }
    for (width, compact) in [(825.0, false), (824.0, true)] {
        window.resize(width, 860.0);
        hub.advance(0);
        assert_eq!(
            text(&hub, root, "compact"),
            compact.to_string(),
            "at {width}, zoom {}",
            number(&hub, root, "zoom")
        );
        assert_eq!(
            hub.published("layout")["sidebarCollapsed"],
            json!(compact),
            "the layout agrees at {width}"
        );
    }
}

// The inspector docks only while the thread keeps its minimum beside it
// and the other docked columns, as DefaultLayout's right panel does: the
// folder explorer opening in a wide window puts it over the thread.
#[test]
fn the_inspector_is_a_sheet_when_the_docked_columns_leave_no_room() {
    let (hub, _dir, root, window) = glass_shell();
    window.resize(1200.0, 860.0);
    hub.advance(0);
    assert_eq!(text(&hub, root, "inspectorOverlay"), "false", "room for it");

    hub.dispatch("folders.toggle", json!({}));
    hub.advance(0);
    assert_eq!(
        text(&hub, root, "inspectorOverlay"),
        "true",
        "the list and the folders leave the thread too little"
    );

    hub.dispatch("folders.toggle", json!({}));
    hub.advance(0);
    assert_eq!(
        text(&hub, root, "inspectorOverlay"),
        "false",
        "docked again"
    );
}

// Docked, the inspector takes no more than the thread leaves it: at 1,450
// points with the sidebar and the folder explorer docked, its 540 points
// would leave the thread 314, so it docks narrower and the thread keeps its
// minimum.
#[test]
fn the_docked_inspector_leaves_the_thread_its_minimum() {
    let (hub, _dir, root, window) = glass_shell();
    hub.mc.set_ready(&hub.engine, true);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Here", "capabilities": {}}}],
            "rows": [["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}],
                     ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "T1"}]]}),
    );
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    hub.dispatch("rightPanel.resize", json!({"width": 540}));
    hub.dispatch("rightPanel.toggle", json!({}));
    hub.dispatch("folders.toggle", json!({}));
    window.resize(1450.0, 860.0);
    hub.advance(1000);
    assert_eq!(text(&hub, root, "inspectorShown"), "true");
    assert_eq!(text(&hub, root, "inspectorOverlay"), "false", "docked");

    let minimum = number(&hub, root, "threadMinimumWidth");
    let inspector = named(&hub, root, "glassInspector");
    let thread = named(&hub, root, "threadArea");
    assert!(
        number(&hub, inspector, "width") < 540.0,
        "narrower than asked"
    );
    assert!(
        number(&hub, thread, "width") >= minimum,
        "the thread keeps {minimum}, has {}",
        number(&hub, thread, "width")
    );
    assert!(
        right(&hub, thread) <= scene(&hub, inspector).0,
        "the thread ends where the inspector starts"
    );
}

// Escape over the sidebar's sheet puts away only what shows: an inspector
// hidden behind a plugin's page stays open for its thread.
#[test]
fn dismissing_the_sidebar_keeps_a_hidden_inspector_open() {
    let (hub, _dir, root, window) = glass_shell();
    hub.mc.set_ready(&hub.engine, true);
    hub.mc.frame(
        &hub.engine,
        "shell",
        "",
        json!({"t": "shell", "mcs": [{"mc": "a", "online": true, "epoch": "e", "rev": 1,
            "environment": {"environmentId": "env-1", "label": "Here", "capabilities": {}}}],
            "rows": [["a", "p1", "project", {"id": "p1", "title": "P", "workspaceRoot": "/work/p"}],
                     ["a", "t1", "thread", {"id": "t1", "projectId": "p1", "title": "T1"}]]}),
    );
    hub.dispatch("thread.open", json!({"key": "env-1:t1"}));
    hub.dispatch("rightPanel.toggle", json!({}));
    assert_eq!(
        hub.published("panel")["isOpen"],
        true,
        "the inspector is open"
    );
    // A plugin's page takes the thread's place, hiding the inspector.
    let mut route = hub.published("route");
    route["tab"] = json!("plugin:clock");
    Bridge::main(&hub.engine).publish(&hub.engine, "route", route);
    window.resize(660.0, 860.0);
    hub.advance(0);
    assert_eq!(text(&hub, root, "inspectorShown"), "false");

    hub.dispatch("sidebar.toggle", json!({}));
    hub.advance(0);
    assert_eq!(
        text(&hub, root, "overlayActive"),
        "true",
        "the sidebar's sheet"
    );
    window.key(&KeyEvent::press(key::ESCAPE));
    hub.advance(0);
    assert_eq!(text(&hub, root, "overlayActive"), "false", "put away");
    assert_eq!(
        hub.published("panel")["isOpen"],
        true,
        "the inspector stays open"
    );
}

// A stack of toasts taller than the room under the band, expanded, scrolls
// inside the window rather than running off its bottom.
#[test]
fn a_tall_toast_stack_stays_inside_the_window() {
    let (hub, _dir, root, window) = glass_shell();
    window.resize(1360.0, 400.0);
    for n in 0..8 {
        hub.with_controller::<Toasts, _>(|t, e| {
            t.show(
                e,
                "info",
                &format!("Toast {n}"),
                "Something happened.",
                None,
                0,
            )
        });
    }
    hub.dispatch("notification.expand", json!({"expanded": true}));
    hub.advance(0);
    let toasts = named(&hub, root, "glassToasts");
    let height = number(&hub, toasts, "height");
    assert!(
        number(&hub, toasts, "stackHeight") > height,
        "the stack is taller than the room: it scrolls"
    );
    let (_, y) = scene(&hub, toasts);
    assert!(
        y + height <= 400.0,
        "ends inside the window: {}",
        y + height
    );
}
