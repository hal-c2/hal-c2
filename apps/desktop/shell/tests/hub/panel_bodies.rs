//! The right panel's tab bodies (packages/qml/HalC2/Bricks/PanelBodies.qml)
//! across a hot reload: Ljós carries the pool's `slots` over, a slot nothing
//! took the place of as null, and the pool still moves its bodies after.

use hal_c2_shell::qml::Roots;
use std::sync::Arc;

use ljos::prelude::{Atom, ObjectId, Value};

use crate::Hub;

const PROBE: &str = r#"
import QtQuick
import HalC2.Bricks

Item {
    width: 360
    height: 300

    PanelBodies {
        id: pool
        objectName: "pool"
    }

    PanelBodySlot {
        objectName: "slot"
        anchors.fill: parent
        bodies: pool
        tabId: "agents"
    }
}
"#;

fn probe(hub: &Hub) -> ObjectId {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join("PanelBodiesProbe.qml"), PROBE).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    let (root, _window) = hub.show(compiled.source, "PanelBodiesProbe");
    hub.advance(0);
    root
}

fn named(hub: &Hub, obj: ObjectId, name: &str) -> ObjectId {
    let e = &hub.engine;
    e.children(obj)
        .into_iter()
        .find(|c| e.to_js_string(&e.read_by_name(*c, "objectName")) == name)
        .unwrap_or_else(|| panic!("no {name} in the probe"))
}

// What the user saw: after a reload the side panel said "Agents is showing
// in another pane" with no other pane, as the null threw in every rehost.
#[test]
fn a_slot_a_reload_left_as_null_does_not_keep_bodies_from_moving() {
    let hub = Hub::new();
    let root = probe(&hub);
    let (pool, slot) = (named(&hub, root, "pool"), named(&hub, root, "slot"));
    let e = &hub.engine;
    let hosting = || e.read_by_name(slot, "hosting") == Value::Bool(true);
    assert!(hosting(), "the slot shows its tab before the reload");

    let mut slots = vec![Value::Null];
    if let Value::List(kept) = e.read_by_name(pool, "slots") {
        slots.extend(kept.iter().cloned());
    }
    e.write_by_name(pool, "slots", Value::List(Arc::new(slots)))
        .expect("the reload's slots");
    e.write_by_name(slot, "tabId", Value::String(Atom::from("diff")))
        .expect("another tab");
    hub.advance(0);
    assert!(hosting(), "the slot shows the tab it shows now");
}
