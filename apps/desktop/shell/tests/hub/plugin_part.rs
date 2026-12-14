//! An MC plugin's UI part (packages/qml/HalC2/Bricks/PluginPart.qml): in a
//! column as wide as its place, even when its file gives it no width of its
//! own, so its rows lay out instead of collapsing
//! (features/plugins/side-panel-slot.feature); in a row, such as the status
//! bar's, as wide as its file makes it.

use hal_c2_shell::qml::Roots;
use ljos::prelude::{ObjectId, Value};

use crate::Hub;

/// A part that, as the Devices side panel does, has a height of its own
/// but no width.
const PART: &str = r#"
import QtQuick

Item {
    objectName: "made"
    implicitHeight: 24

    Text {
        anchors.left: parent.left
        anchors.right: parent.right
        text: "Devices"
    }
}
"#;

/// A part whose root has a width but no implicit width, as a status bar
/// item may.
const FIXED_PART: &str = r#"
import QtQuick

Rectangle {
    objectName: "made"
    width: 120
    implicitHeight: 24
    color: "red"
}
"#;

/// The probe, with the part compiled beside it: the app runs compiled QML
/// only, so a part's file must be among the compiled ones. In a column the
/// part is given the column's width, as a vertical slot gives it; in a row
/// it is not, as a horizontal slot leaves it.
fn probe(hub: &Hub, part_source: &str, column: bool) -> ObjectId {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    let part = dir.path().join("Part.qml");
    std::fs::write(&part, part_source).expect("the part");
    let (place, width) = if column {
        ("Column", "width: parent.width")
    } else {
        ("Row", "")
    };
    let source = format!(
        r#"
import QtQuick
import HalC2.Bricks

Item {{
    width: 300
    height: 200
    readonly property var part: holder

    {place} {{
        width: parent.width

        PluginPart {{
            id: holder

            {width}
            url: "{}"
        }}
    }}
}}
"#,
        url::Url::from_file_path(&part).unwrap()
    );
    std::fs::write(dir.path().join("PluginPartProbe.qml"), source).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    hub.show(compiled.source, "PluginPartProbe").0
}

/// The part `probe` made, and its root.
fn made_part(hub: &Hub, root: ObjectId) -> (ObjectId, ObjectId) {
    let part = match hub.engine.read_by_name(root, "part") {
        Value::Object(o) => o,
        other => panic!("the part: {other:?}"),
    };
    let made = match hub.engine.read_by_name(part, "item") {
        Value::Object(o) => o,
        other => panic!(
            "the part was made: {other:?}, {}",
            hub.engine
                .to_js_string(&hub.engine.read_by_name(part, "problem"))
        ),
    };
    (part, made)
}

#[test]
fn a_part_in_a_column_is_as_wide_as_the_column() {
    let hub = Hub::new();
    let root = probe(&hub, PART, true);
    hub.advance(0);
    let (part, made) = made_part(&hub, root);
    assert_eq!(hub.engine.read_by_name(made, "width").to_number(), 300.0);
    assert_eq!(hub.engine.read_by_name(part, "height").to_number(), 24.0);
}

#[test]
fn a_part_in_a_row_keeps_its_own_width() {
    let hub = Hub::new();
    let root = probe(&hub, FIXED_PART, false);
    hub.advance(0);
    let (part, made) = made_part(&hub, root);
    assert_eq!(hub.engine.read_by_name(made, "width").to_number(), 120.0);
    assert_eq!(hub.engine.read_by_name(part, "width").to_number(), 120.0);
}
