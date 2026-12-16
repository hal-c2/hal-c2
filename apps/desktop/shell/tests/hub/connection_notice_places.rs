//! The window's connection shows in one place, the best-ranked on screen
//! (ConnectionNotice's `rank`), and choosing it feeds nothing back into the
//! bindings that decide it: no "Binding loop detected" while the notices
//! trade the place (features/desktop/connection-health.feature).

use std::cell::RefCell;
use std::rc::Rc;

use hal_c2_shell::bridge::Bridge;
use hal_c2_shell::qml::Roots;
use ljos::prelude::{ObjectId, Value};
use serde_json::json;

use crate::Hub;

/// Two places for the connection, a header's (rank 0) and the sidebar's
/// footer (rank 3), the header's one that can be hidden.
const PROBE: &str = r#"
import QtQuick
import HalC2.Bricks

ShellWindow {
    property alias header: header
    property alias headerNotice: headerNotice
    property alias footerNotice: footerNotice
    width: 600
    height: 400
    visible: true
    firstRunGate: false

    Item {
        id: header

        ConnectionNotice {
            id: headerNotice

            rank: 0
            maximumWidth: 300
        }
    }

    ConnectionNotice {
        id: footerNotice

        y: 100
        rank: 3
        maximumWidth: 300
    }
}
"#;

fn flag(hub: &Hub, obj: ObjectId, prop: &str) -> bool {
    hub.engine.to_js_string(&hub.engine.read_by_name(obj, prop)) == "true"
}

#[test]
fn the_places_trade_the_connection_without_a_binding_loop() {
    let hub = Hub::new();
    let logs = Rc::new(RefCell::new(Vec::<String>::new()));
    let sink = logs.clone();
    hub.engine
        .set_log_handler(move |entry| sink.borrow_mut().push(entry.message.clone()));
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join("PlacesProbe.qml"), PROBE).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    let (root, _window) = hub.show(compiled.source, "PlacesProbe");
    hub.advance(0);

    let item = |name: &str| match hub.engine.read_by_name(root, name) {
        Value::Object(id) => id,
        other => panic!("{name} is {other:?}"),
    };
    let (header, head, foot) = (item("header"), item("headerNotice"), item("footerNotice"));

    // Something to say: the header's place wins, the footer stands down.
    Bridge::main(&hub.engine).publish(
        &hub.engine,
        "slowRequests",
        json!({"title": "Some requests are slow", "description": "", "requests": [
            {"id": "1", "method": "thread.read", "environment": "here", "started": "now"}
        ]}),
    );
    hub.advance(0);
    assert!(flag(&hub, head, "visible"), "the best place shows it");
    assert!(!flag(&hub, foot, "visible"), "the other stands down");

    // The header goes off screen: the footer takes the place, and gives it
    // back when the header returns.
    hub.engine
        .write_by_name(header, "visible", Value::Bool(false))
        .unwrap();
    hub.advance(0);
    assert!(!flag(&hub, head, "visible"));
    assert!(flag(&hub, foot, "visible"), "the next place takes it");
    hub.engine
        .write_by_name(header, "visible", Value::Bool(true))
        .unwrap();
    hub.advance(0);
    assert!(flag(&hub, head, "visible"));
    assert!(!flag(&hub, foot, "visible"));

    let logged: Vec<String> = logs
        .borrow()
        .iter()
        .filter(|m| m.contains("Binding loop"))
        .cloned()
        .collect();
    assert!(logged.is_empty(), "the notices looped: {logged:#?}");
}
