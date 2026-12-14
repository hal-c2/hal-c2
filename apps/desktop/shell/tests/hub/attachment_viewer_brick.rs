//! The real AttachmentViewer brick, headless: opening an image or text
//! attachment fills the dialog's fixed height rather than collapsing to
//! its implicit height.

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::qml::Roots;
use ljos::prelude::{ObjectId, Value};
use serde_json::json;

use crate::{Hub, Window};

const PROBE: &str = r#"
import QtQuick
import HalC2.Bricks

Item {
    id: probe
    width: 900
    height: 700

    function find(item, name) {
        if (!item) return null;
        if (item.objectName === name) return item;
        if (item.contentItem) {
            const inside = find(item.contentItem, name);
            if (inside) return inside;
        }
        const kids = item.children;
        if (kids) {
            for (let i = 0; i < kids.length; ++i) {
                const found = find(kids[i], name);
                if (found) return found;
            }
        }
        return null;
    }

    readonly property bool viewerOpened: viewer.opened
    readonly property real viewerHeight: viewer.height
    readonly property real viewerAvailableHeight: viewer.availableHeight
    readonly property real viewerAvailableWidth: viewer.availableWidth
    readonly property var imageItem: find(viewer, "attachmentViewerImage")
    readonly property real imageWidth: imageItem ? imageItem.width : -1
    readonly property real imageHeight: imageItem ? imageItem.height : -1
    readonly property bool imageVisible: imageItem ? imageItem.visible : false

    AttachmentViewer {
        id: viewer
    }
}
"#;

fn probe(hub: &Hub) -> (ObjectId, Window) {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join("AttachmentViewerProbe.qml"), PROBE).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    hub.show(compiled.source, "AttachmentViewerProbe")
}

fn number(hub: &Hub, root: ObjectId, prop: &str) -> f64 {
    match hub.engine.read_by_name(root, prop) {
        Value::Real(v) => v,
        Value::Int(v) => v as f64,
        other => panic!("{prop} is a number: {other:?}"),
    }
}

fn flag(hub: &Hub, root: ObjectId, prop: &str) -> bool {
    match hub.engine.read_by_name(root, prop) {
        Value::Bool(v) => v,
        other => panic!("{prop} is a bool: {other:?}"),
    }
}

#[test]
fn image_area_fills_the_dialogs_height() {
    let hub = Hub::new();
    let (root, window) = probe(&hub);
    window.resize(900.0, 700.0);
    hub.advance(50);

    // A 1x1 transparent PNG so the Image has a tiny natural size; if the body
    // layout did not stretch to the Dialog's fixed height (560px), the image
    // area would stay near 0-1px instead of filling the dialog.
    let tiny_png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";
    Bridge::of(&hub.engine).publish(
        &hub.engine,
        "attachmentViewer",
        json!({
            "id": "img-1",
            "name": "pixel.png",
            "origin": "Draft",
            "kind": "image",
            "url": tiny_png,
            "removable": false,
        }),
    );
    hub.advance(100);

    assert!(flag(&hub, root, "viewerOpened"), "the viewer dialog opens");
    assert!(
        flag(&hub, root, "imageVisible"),
        "the image area is visible"
    );

    let dialog_h = number(&hub, root, "viewerHeight");
    let avail_h = number(&hub, root, "viewerAvailableHeight");
    let avail_w = number(&hub, root, "viewerAvailableWidth");
    let image_h = number(&hub, root, "imageHeight");
    let image_w = number(&hub, root, "imageWidth");

    assert!(
        (dialog_h - 560.0).abs() < 1.0,
        "dialog opens at its fixed 560px height, got {dialog_h}"
    );
    assert!(
        image_h > avail_h - 80.0 && image_h <= avail_h,
        "image area fills the dialog's available height (image_h={image_h}, avail_h={avail_h}, dialog_h={dialog_h})"
    );
    assert!(
        (image_w - avail_w).abs() < 1.0,
        "image area fills the dialog's available width (image_w={image_w}, avail_w={avail_w})"
    );
}
