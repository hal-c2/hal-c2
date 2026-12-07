//! The composer under a thread whose opening ran out of script time: a
//! sidebar row's tap that opens a thread and then runs past its slice of
//! JavaScript, as the live desktop's do (`SidebarThreadRow.qml` onTapped,
//! interrupted after 0.5 s to 0.8 s). What the dispatch set off after the
//! interrupt is cut short; the composer must still come back under the
//! timeline without the user leaving the thread and coming back.

use std::time::Duration;

use hal_c2_shell::qml::Roots;
use ljos::prelude::{ObjectId, Value};
use serde_json::json;

use crate::composer::on_threads;
use crate::{Hub, Window};

const PROBE: &str = r#"
import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

Item {
    id: probe
    width: 640
    height: 480

    readonly property bool ready: composer.ready
    readonly property bool shown: composer.visible
    readonly property real composerHeight: composer.height
    // Whether the next route runs past the dispatch's slice.
    property bool slow: false
    readonly property var route: Shell.state.route ?? null
    // What else a tap sets off before the composer hears of the route:
    // the sidebar's rows, the timeline, a project icon's colours.
    onRouteChanged: {
        if (!slow)
            return;
        const start = Date.now();
        while (Date.now() - start < 2000) {}
    }

    // The thread row's tap.
    function tap(key) {
        Shell.dispatch("thread.open", { key: key });
    }

    // As the user's shell lays the centre: the route's view, then the
    // composer while it is ready.
    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true
        }

        Composer {
            id: composer
            Layout.fillWidth: true
            visible: ready
        }
    }
}
"#;

fn probe(hub: &Hub) -> (ObjectId, Window) {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join("MissingProbe.qml"), PROBE).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    hub.show(compiled.source, "MissingProbe")
}

fn flag(hub: &Hub, root: ObjectId, name: &str) -> bool {
    matches!(hub.engine.read_by_name(root, name), Value::Bool(true))
}

/// The tap's dispatch is interrupted after the route is published, before
/// the composer's bindings hear of it. Once the app has had time to catch
/// up, the composer is there for the thread the window shows.
#[test]
#[ignore = "passes once the Ljós pin carries hal-c2/ljos-ui#1073"]
fn a_thread_opened_by_a_tap_that_ran_out_of_time_still_has_its_composer() {
    let hub = on_threads(&["t1", "t2"]);
    let (root, _window) = probe(&hub);
    hub.advance(100);
    assert!(flag(&hub, root, "shown"), "the composer under t1");

    // Usage: no composer.
    hub.dispatch("usage.open", json!({}));
    hub.advance(100);
    assert!(!flag(&hub, root, "shown"), "no composer on usage");

    hub.engine
        .set_js_dispatch_budget(Duration::from_millis(50), Duration::from_millis(100))
        .expect("the script host is up");
    hub.engine
        .write_by_name(root, "slow", Value::Bool(true))
        .expect("slow");
    let _ = hub
        .engine
        .invoke_by_name(root, "tap", &[Value::from("env-1:t2")]);
    hub.engine
        .write_by_name(root, "slow", Value::Bool(false))
        .expect("not slow");

    assert_eq!(
        hub.published("composer")["target"],
        json!("env-1:t2"),
        "the controller publishes t2's composer"
    );
    // Long past any wait a cut-off binding has before it runs again.
    for _ in 0..20 {
        hub.advance(1000);
    }
    assert!(
        flag(&hub, root, "ready"),
        "the composer is ready for t2 once the app catches up"
    );
    assert!(flag(&hub, root, "shown"), "the composer shows under t2");
}
