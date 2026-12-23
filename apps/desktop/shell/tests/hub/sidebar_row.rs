//! The real SidebarThreadRow brick, headless: hovering a row swaps its
//! status for its actions without moving its lines.

use hal_c2_shell::qml::Roots;
use hal_c2_shell::theme::ThemeStore;
use ljos::prelude::{ObjectId, Value};

use crate::{Hub, Window};

const PROBE: &str = r#"
import QtQuick
import HalC2.Bricks

Item {
    width: 300
    height: 120
    property alias row: row
    property bool slim: false

    SidebarThreadRow {
        id: row
        width: 280
        height: implicitHeight
        active: false
        slim: parent.slim
        projectName: "project"
        section: "active"
        item: ({
            threadId: "t1",
            title: "A thread title",
            branch: "main",
            canSnooze: true,
            canSettle: true,
            jumpLabel: "1",
            updatedAt: "2026-01-01T00:00:00Z",
            wokeAt: null
        })
    }
}
"#;

/// The checkout's bricks and the probe, compiled as the app compiles them.
fn probe(hub: &Hub) -> (ObjectId, Window) {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join("RowProbe.qml"), PROBE).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    hub.show(compiled.source, "RowProbe")
}

/// The first object under `obj` whose objectName is `name`.
fn named(hub: &Hub, obj: ObjectId, name: &str) -> Option<ObjectId> {
    let e = &hub.engine;
    e.children(obj).into_iter().find_map(|c| {
        if e.to_js_string(&e.read_by_name(c, "objectName")) == name {
            Some(c)
        } else {
            named(hub, c, name)
        }
    })
}

/// Where `obj` is in the probe, and how tall: (y, height).
fn placed(hub: &Hub, root: ObjectId, obj: ObjectId) -> (f64, f64) {
    let at = hub
        .engine
        .invoke_by_name(
            obj,
            "mapToItem",
            &[Value::Object(root), Value::Real(0.0), Value::Real(0.0)],
        )
        .expect("mapToItem");
    let y = match at {
        Value::Point(p) => p.y,
        other => panic!("a point: {other:?}"),
    };
    (y, hub.engine.read_by_name(obj, "height").to_number())
}

fn shows(hub: &Hub, obj: ObjectId) -> bool {
    hub.engine.read_by_name(obj, "visible").to_boolean()
}

fn row_of(hub: &Hub, root: ObjectId) -> ObjectId {
    match hub.engine.read_by_name(root, "row") {
        Value::Object(o) => o,
        other => panic!("the row: {other:?}"),
    }
}

/// The pointer over the row, or below it.
fn hover(hub: &Hub, window: &Window, over: bool) {
    window.hover(50.0, if over { 18.0 } else { 95.0 });
    hub.advance(0);
}

/// Hovering a card row shows its snooze and settle buttons in its status
/// slot, where its age was: the project mark, title and "project · branch"
/// line stay where they were, the mark centred on the title's line.
#[test]
fn a_card_row_keeps_its_lines_when_hover_shows_its_actions() {
    let hub = Hub::new();
    let (root, window) = probe(&hub);
    hub.advance(0);
    let row = row_of(&hub, root);
    let mark = named(&hub, row, "projectMark").expect("the card's project mark");
    let title = named(&hub, row, "cardTitle").expect("the card's title");
    let detail = named(&hub, row, "rowDetail").expect("the card's project and branch");
    let snooze = named(&hub, row, "snoozeAction").expect("the card's snooze button");
    assert!(shows(&hub, detail), "a card has its second line");
    let lines = || [mark, title, detail].map(|l| placed(&hub, root, l));

    let resting = lines();
    hover(&hub, &window, true);
    assert!(shows(&hub, snooze), "hover shows the actions");
    let hovered = lines();
    hover(&hub, &window, false);
    assert!(!shows(&hub, snooze));

    let middle = |(y, height): (f64, f64)| y + height / 2.0;
    assert!(
        (middle(resting[0]) - middle(resting[1])).abs() <= 1.0,
        "the mark is centred on the title's line: {resting:?}"
    );
    assert_eq!(hovered, resting, "hover moves the card's lines");
    assert_eq!(lines(), resting);
}

/// A card's lines are as tall as the text drawn in them when the system
/// asks for larger text, and as they were once it no longer does.
#[test]
fn a_card_rows_lines_grow_with_the_systems_text() {
    let hub = Hub::new();
    let (root, _window) = probe(&hub);
    let row = row_of(&hub, root);
    let title = named(&hub, row, "cardTitle").expect("the card's title");
    let theme = hub.engine.singleton::<ThemeStore>().expect("Theme");
    let mut lines = Vec::new();
    for scale in [1.0, 2.0, 1.0] {
        ljos::testing::update_system_prefs(&hub.engine, |p| p.font_scale = scale);
        hub.advance(0);
        let ramp = hub.engine.read_by_name(theme, "type");
        let body = hub
            .engine
            .read_by_name(ramp.as_object().expect("type"), "body");
        let body = body.as_object().expect("body");
        let size = hub.engine.read_by_name(body, "size").to_number();
        let line = hub.engine.read_by_name(title, "implicitHeight").to_number();
        assert_eq!(size, 13.0, "Ljós scales the size itself");
        assert!(line >= size * scale * 1.2, "{line}px at {scale}x");
        lines.push(line);
    }
    assert_eq!(lines, [18.0, 36.0, 18.0]);
}

const MARK: &str = r##"
import QtQuick
import HalC2.Bricks

Item {
    width: 100
    height: 100

    ProjectIcon {
        size: 16
        name: "garden-notes"
        icon: ({ kind: "monogram", text: "GN", tint: "#d11b4a" })
    }
}
"##;

/// A project's mark keeps its size in larger text, and its letters stay in it.
#[test]
fn a_project_mark_holds_its_letters_in_larger_text() {
    let hub = Hub::new();
    let source = compile_with_bricks("MarkProbe", MARK);
    let (root, _window) = hub.show(source, "MarkProbe");
    let letters = named(&hub, root, "projectIconMonogramText").expect("the letters");
    for scale in [1.0, 2.0] {
        ljos::testing::update_system_prefs(&hub.engine, |p| p.font_scale = scale);
        hub.advance(0);
        let width = hub.engine.read_by_name(letters, "contentWidth").to_number();
        assert!(
            width > 0.0 && width <= 16.0,
            "{width}px of letters in a 16px mark at {scale}x"
        );
    }
}

/// A slim row's title stays put as its actions come and go.
#[test]
fn a_slim_row_keeps_its_title_when_hover_shows_its_actions() {
    let hub = Hub::new();
    let (root, window) = probe(&hub);
    hub.engine
        .write_by_name(root, "slim", Value::Bool(true))
        .expect("slim");
    hub.advance(0);
    let row = row_of(&hub, root);
    let mark = named(&hub, row, "projectMark").expect("the slim project mark");
    let line = hub.engine.owner(mark).expect("the slim line");
    let title = hub.engine.children(line)[1];
    let snooze = named(&hub, line, "snoozeAction").expect("the slim snooze button");

    let resting = placed(&hub, root, title);
    hover(&hub, &window, true);
    assert!(shows(&hub, snooze), "hover shows the actions");
    assert_eq!(placed(&hub, root, title), resting);
}

const PREVIEWED: &str = r#"
import QtQuick
import HalC2.Bricks

Item {
    width: 300
    height: 300
    property alias row: row
    property real rowY: 0
    property int activations: 0

    SidebarThreadRow {
        id: row
        y: parent.rowY
        width: 280
        height: implicitHeight
        active: false
        projectName: "project"
        section: "active"
        item: ({
            threadId: "t1",
            title: "A thread title",
            branch: "main",
            updatedAt: "2026-01-01T00:00:00Z",
            wokeAt: null,
            preview: { project: "project", branch: "feature/search", activity: "Active just now" }
        })
        onActivated: parent.activations += 1
    }
}
"#;

/// The row's preview opens beside the row, never over it: a popup takes
/// the presses that land on it, so a row it covered could not be clicked.
/// With room it hangs under the row; at the window's bottom edge, above.
#[test]
fn a_row_preview_never_covers_the_row() {
    for (row_y, under) in [(0.0, true), (260.0, false)] {
        let hub = Hub::new();
        let dir = tempfile::tempdir().expect("a directory for the probe");
        std::fs::write(dir.path().join("PreviewProbe.qml"), PREVIEWED).expect("the probe");
        let mut dirs = Roots::checkout().dirs().expect("the roots are there");
        dirs.push(dir.path().to_path_buf());
        let snapshot = ljos::engine();
        hal_c2_shell::register(&snapshot);
        let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
        let compiled =
            ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
        let (root, window) = hub.show(compiled.source, "PreviewProbe");
        window.resize(300.0, 300.0);
        hub.engine
            .write_by_name(root, "rowY", Value::Real(row_y))
            .expect("rowY");
        hub.advance(0);
        let row = row_of(&hub, root);
        let height = hub.engine.read_by_name(row, "height").to_number();
        let middle = row_y + height / 2.0;

        window.hover(50.0, middle);
        hub.advance(1000);
        let card = match hub.engine.read_by_name(row, "previewCard") {
            Value::Object(o) => o,
            other => panic!("the preview: {other:?}"),
        };
        assert!(
            hub.engine.read_by_name(card, "opened").to_boolean(),
            "resting on the row opens its preview"
        );
        let n = |p: &str| hub.engine.read_by_name(card, p).to_number();
        let (top, bottom) = (n("y"), n("y") + n("height"));
        if under {
            assert!(top >= height, "under the row of {height}: {top}..{bottom}");
        } else {
            assert!(bottom <= 0.0, "above the row of {height}: {top}..{bottom}");
        }

        window.click(50.0, middle);
        hub.advance(0);
        assert_eq!(
            hub.engine.read_by_name(root, "activations").to_number(),
            1.0,
            "the click reaches the row"
        );
    }
}

/// A layout in a layout keeps the `Layout.preferredHeight` it is given
/// though its children are shorter, and so does what follows it: the
/// numbers are Qt's (qml6 6.11.2).
#[test]
fn a_nested_layout_keeps_its_preferred_height_over_shorter_children() {
    let hub = Hub::new();
    let source = crate::common::compile(&[("Nested", NESTED)], &[]);
    let (root, _window) = hub.show(source, "Nested");
    let mut seen = Vec::new();
    for tall in [false, true, false] {
        hub.engine
            .write_by_name(root, "tall", Value::Bool(tall))
            .expect("tall");
        hub.advance(0);
        let n = |p: &str| hub.engine.read_by_name(root, p).to_number();
        seen.push([n("headerY"), n("headerHeight"), n("secondY"), n("thirdY")]);
    }
    assert_eq!(seen, vec![[2.0, 22.0, 26.0, 46.0]; 3]);
}

const NESTED: &str = r#"
import QtQuick
import QtQuick.Layouts

Item {
    id: root
    width: 200
    height: 62
    property bool tall: false
    readonly property real headerY: header.y
    readonly property real headerHeight: header.height
    readonly property real secondY: second.y
    readonly property real thirdY: third.y

    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        RowLayout {
            id: header
            Layout.fillWidth: true
            Layout.preferredHeight: 22
            Rectangle { implicitWidth: 16; implicitHeight: 16 }
            Rectangle { visible: root.tall; implicitWidth: 22; implicitHeight: 22 }
        }
        Rectangle { id: second; Layout.fillWidth: true; implicitHeight: 18 }
        Rectangle { id: third; Layout.fillWidth: true; implicitHeight: 15 }
    }
}
"#;

const REUSED: &str = r#"
import QtQuick
import HalC2.Bricks

Item {
    width: 300
    height: 120
    property bool divided: false
    property var rowData: divided ? ({ kind: "divider" })
                                  : ({ kind: "thread", item: { threadId: "t1", title: "A thread title" } })
    readonly property var thread: rowData.item ?? ({})

    Loader {
        width: 280
        active: rowData.kind === "thread"
        sourceComponent: SidebarThreadRow {
            active: false
            projectName: "project"
            section: "active"
            item: thread
        }
    }
}
"#;

/// A pooled sidebar delegate turns from a thread into a divider in one
/// write, and its row's bindings update before its Loader lets it go. Fed
/// through `thread` as Sidebar.qml's delegate does, the row reads nothing
/// of the item the divider does not have.
#[test]
fn a_row_whose_entry_turns_into_a_divider_goes_quietly() {
    let hub = Hub::new();
    let said = std::rc::Rc::new(std::cell::RefCell::new(Vec::<String>::new()));
    let sink = said.clone();
    hub.engine
        .set_log_handler(move |entry| sink.borrow_mut().push(entry.message.clone()));
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join("ReusedRowProbe.qml"), REUSED).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    let (root, _window) = hub.show(compiled.source, "ReusedRowProbe");
    hub.advance(0);
    hub.engine
        .write_by_name(root, "divided", Value::Bool(true))
        .expect("the entry changes");
    hub.advance(0);
    let said = said.borrow();
    let undefined: Vec<&String> = said.iter().filter(|m| m.contains("of undefined")).collect();
    assert!(
        undefined.is_empty(),
        "the row read the divider's item: {undefined:?}"
    );
}

const SELECTION_PROBE: &str = r##"
import QtQuick
import HalC2.Shell
import HalC2.Bricks

Item {
    width: 300
    height: 160
    property alias row: row
    readonly property color selectedFill: Theme.palette.color("selectedContentBackground", "#346bf1")
    readonly property color unemphasizedFill: Theme.palette.color("unemphasizedSelectedContentBackground", "#2a2a30")
    readonly property color selectedInk: Theme.palette.color("selectedText", "#ffffff")
    readonly property color normalInk: Theme.palette.color("ink", "#e4e4e7")

    SidebarThreadRow {
        id: row
        width: 280
        height: implicitHeight
        active: true
        slim: true
        projectName: "project"
        section: "active"
        item: ({
            threadId: "t1",
            title: "Selected thread",
            branch: "main",
            updatedAt: "2026-01-01T00:00:00Z",
            wokeAt: null
        })
    }
}
"##;

const PROJECT_ICON_PROBE: &str = r##"
import QtQuick
import HalC2.Shell
import HalC2.Bricks

Item {
    width: 300
    height: 120
    property alias plainHeader: plainHeader
    property alias customHeader: customHeader
    readonly property color accentColor: Theme.palette.color("accent", "#346bf1")

    SidebarProjectHeader {
        id: plainHeader
        width: 280
        height: implicitHeight
        project: ({ key: "p1", displayName: "Alpha", expanded: true, draggable: false })
        projectIcon: ({ kind: "lucide", name: "folder" })
    }

    SidebarProjectHeader {
        id: customHeader
        y: 40
        width: 280
        height: implicitHeight
        project: ({ key: "p2", displayName: "Beta", expanded: false, draggable: false })
        projectIcon: ({ kind: "lucide", name: "folder", tint: "#e11d48" })
    }
}
"##;

const SIDEBAR_CONVENTIONS_PROBE: &str = r##"
import QtQuick
import HalC2.Shell
import HalC2.Bricks

Item {
    width: 280
    height: 500
    property alias sidebar: sidebar
    readonly property color accentColor: Theme.palette.color("accent", "#346bf1")
    readonly property real captionSize: Theme.type.caption.size

    Sidebar {
        id: sidebar
        anchors.fill: parent
        model: ({
            mode: "list",
            scopeProjectKey: null,
            projects: [],
            drafts: [],
            pinned: [],
            active: [],
            working: [],
            snoozed: [
                {
                    key: "t-snoozed",
                    threadId: "t-snoozed",
                    title: "Snoozed thread",
                    updatedAt: "2026-01-01T00:00:00Z"
                }
            ],
            settled: []
        })
    }
}
"##;

fn compile_with_bricks(name: &str, qml: &str) -> ljos::MapSource {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join(format!("{name}.qml")), qml).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    ljos::dev::compile_quiet(&paths, Some(&snapshot))
        .expect("the bricks compile")
        .source
}

fn color_rgba8(hub: &Hub, obj: ObjectId, prop: &str) -> [u8; 4] {
    match hub.engine.read_by_name(obj, prop) {
        Value::Color(c) => c.to_rgba8(),
        other => panic!("expected color for {prop}, got {other:?}"),
    }
}

/// Selected sidebar rows switch between `selectedContentBackground` (with
/// `selectedText`) when the window is key and `unemphasizedSelectedContentBackground`
/// (with normal sidebar ink) when the window loses key focus; slim rows keep
/// Finder's 28px height (`Theme.control.md`) and 6px corner radius.
#[test]
fn a_selected_sidebar_row_follows_window_active_and_finder_geometry() {
    let hub = Hub::new();
    let source = compile_with_bricks("SelectionProbe", SELECTION_PROBE);
    let root = hal_c2_shell::bridge::Bridge::main(&hub.engine)
        .in_scope(&hub.engine, || {
            ljos::create_root(&hub.engine, source, "SelectionProbe")
        })
        .expect("the probe root");
    let mut scene = ljos_quick::QuickScene::new(ljos::item::kurbo::Size::new(300.0, 160.0));
    scene.set_root(&hub.engine, root).expect("set_root");
    let row = row_of(&hub, root);
    let bg = named(&hub, row, "rowBackground").expect("rowBackground");
    let title = named(&hub, row, "cardTitle").expect("cardTitle");

    assert_eq!(
        hub.engine.read_by_name(row, "implicitHeight").to_number(),
        28.0
    );
    assert_eq!(hub.engine.read_by_name(bg, "radius").to_number(), 6.0);

    let selected_fill = color_rgba8(&hub, root, "selectedFill");
    let unemphasized_fill = color_rgba8(&hub, root, "unemphasizedFill");
    let selected_ink = color_rgba8(&hub, root, "selectedInk");
    let normal_ink = color_rgba8(&hub, root, "normalInk");
    assert_ne!(selected_fill, unemphasized_fill);
    assert_ne!(selected_ink, normal_ink);

    // Key window: emphasized accent fill + selectedText foreground.
    scene.set_window_active(&hub.engine, true);
    assert_eq!(color_rgba8(&hub, bg, "color"), selected_fill);
    assert_eq!(color_rgba8(&hub, title, "color"), selected_ink);

    // Inactive window: neutral unemphasized fill + normal ink.
    scene.set_window_active(&hub.engine, false);
    assert_eq!(color_rgba8(&hub, bg, "color"), unemphasized_fill);
    assert_eq!(color_rgba8(&hub, title, "color"), normal_ink);

    // Regaining key status restores the emphasized selection immediately.
    scene.set_window_active(&hub.engine, true);
    assert_eq!(color_rgba8(&hub, bg, "color"), selected_fill);
    assert_eq!(color_rgba8(&hub, title, "color"), selected_ink);
}

/// Sidebar project headers use the theme's accent tint for project icons unless
/// the project defines its own custom icon colour, and sit at 28px height with
/// a 6px hover radius.
#[test]
fn sidebar_icons_use_accent_unless_project_sets_its_own_tint() {
    let hub = Hub::new();
    let source = compile_with_bricks("ProjectIconProbe", PROJECT_ICON_PROBE);
    let (root, _window) = hub.show(source, "ProjectIconProbe");
    hub.advance(0);

    let plain = match hub.engine.read_by_name(root, "plainHeader") {
        Value::Object(o) => o,
        other => panic!("plainHeader: {other:?}"),
    };
    let custom = match hub.engine.read_by_name(root, "customHeader") {
        Value::Object(o) => o,
        other => panic!("customHeader: {other:?}"),
    };
    assert_eq!(
        hub.engine.read_by_name(plain, "implicitHeight").to_number(),
        28.0
    );

    let plain_symbol = named(&hub, plain, "projectIconSymbol").expect("plain symbol");
    let custom_symbol = named(&hub, custom, "projectIconSymbol").expect("custom symbol");
    assert_eq!(
        color_rgba8(&hub, plain_symbol, "color"),
        color_rgba8(&hub, root, "accentColor"),
        "project without custom tint inherits accent"
    );
    assert_eq!(
        color_rgba8(&hub, custom_symbol, "color"),
        [0xe1, 0x1d, 0x48, 0xff],
        "project with custom tint keeps its own icon colour"
    );
}

/// Sidebar section headers use sentence-case `Theme.type.caption`, its frame's
/// icons are muted, the list keeps Finder's 8px horizontal inset, and
/// the footer keeps settings and the app's pages unless the shell puts
/// them elsewhere (`showScope: false`), leaving the `sidebar.footer` slot.
#[test]
fn sidebar_headers_are_caption_and_footer_buttons() {
    let hub = Hub::new();
    let source = compile_with_bricks("SidebarConventionsProbe", SIDEBAR_CONVENTIONS_PROBE);
    let (root, _window) = hub.show(source, "SidebarConventionsProbe");
    hub.advance(0);

    let sidebar = match hub.engine.read_by_name(root, "sidebar") {
        Value::Object(o) => o,
        other => panic!("sidebar: {other:?}"),
    };
    // The accent is for the rows' marks: the frame's icons are quiet.
    for name in ["newThread", "addProject", "footerSettingsButton"] {
        let button = named(&hub, sidebar, name).unwrap_or_else(|| panic!("no {name}"));
        assert_eq!(
            color_rgba8(&hub, button, "iconTint"),
            color_rgba8(&hub, sidebar, "muted"),
            "{name}"
        );
    }

    let list = named(&hub, sidebar, "list").expect("sidebar list");
    assert_eq!(hub.engine.read_by_name(list, "x").to_number(), 8.0);

    let header_label = named(&hub, sidebar, "headerLabel").expect("headerLabel");
    let caption_size = hub.engine.read_by_name(root, "captionSize").to_number();
    assert_eq!(
        hub.engine.read_by_name(header_label, "text"),
        Value::from("Snoozed")
    );
    let font = match hub.engine.read_by_name(header_label, "font") {
        Value::Font(f) => f,
        other => panic!("font: {other:?}"),
    };
    assert_eq!(f64::from(font.pixel_size), caption_size);
    // Font.MixedCase == 0 (uppercase off).
    assert_eq!(font.capitalization, 0);

    // The More menu and the footer both hold them, on every platform.
    assert!(named(&hub, sidebar, "sidebarMenuButton").is_some());
    let footer_slot = named(&hub, sidebar, "sidebarFooterSlot").expect("sidebarFooterSlot");
    let footer_row = hub.engine.owner(footer_slot).expect("footer row");
    assert!(shows(&hub, footer_row), "the footer row");
    for name in [
        "footerSettingsButton",
        "footerPullRequestsButton",
        "footerUsageButton",
        "spaceButton",
        "flowsButton",
    ] {
        let button = named(&hub, sidebar, name).unwrap_or_else(|| panic!("no {name}"));
        assert!(shows(&hub, button), "{name}");
    }

    // A shell that puts them elsewhere: the footer collapses while empty.
    hub.engine
        .write_by_name(sidebar, "showScope", Value::Bool(false))
        .expect("showScope");
    hub.advance(0);
    assert!(!shows(&hub, footer_row), "empty footer row stays hidden");
}
