//! The Agents tab's rows (packages/qml/HalC2/Bricks/AgentsPanel.qml): a
//! subagent with no summary yet keeps no empty line for one, its status
//! straight under its title (features/timeline/plans-and-subagents.feature,
//! "A subagent without a summary still shows its status").

use hal_c2_shell::qml::Roots;
use ljos::prelude::{ObjectId, Value};

use crate::Hub;

const PROBE: &str = r#"
import QtQuick
import HalC2.Bricks

AgentsPanel {
    width: 360
    height: 200
    source: ListModel {
        ListElement {
            agentId: "a1"; kind: "subagent"; title: "Tax tests"; status: "running"
            statusLabel: "Working"; agentState: "working"; elapsed: "12s"; detail: ""; modelName: "opus"
            childThreadKey: ""; ended: ""; section: "active"
        }
    }
}
"#;

fn probe(hub: &Hub) -> ObjectId {
    let dir = tempfile::tempdir().expect("a directory for the probe");
    std::fs::write(dir.path().join("AgentsProbe.qml"), PROBE).expect("the probe");
    let mut dirs = Roots::checkout().dirs().expect("the roots are there");
    dirs.push(dir.path().to_path_buf());
    let snapshot = ljos::engine();
    hal_c2_shell::register(&snapshot);
    let paths: Vec<&std::path::Path> = dirs.iter().map(|p| p.as_path()).collect();
    let compiled = ljos::dev::compile_quiet(&paths, Some(&snapshot)).expect("the bricks compile");
    let (root, _window) = hub.show(compiled.source, "AgentsProbe");
    hub.advance(0);
    root
}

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
    find(hub, obj, name).unwrap_or_else(|| panic!("no {name} in the panel"))
}

fn number(hub: &Hub, obj: ObjectId, prop: &str) -> f64 {
    hub.engine
        .to_js_string(&hub.engine.read_by_name(obj, prop))
        .to_string()
        .parse()
        .unwrap_or_else(|_| panic!("{prop} is a number"))
}

// Without a summary the summary line is gone, not empty: the status and
// model sit 0 to 4 px under the title, never over it.
#[test]
fn a_row_without_a_summary_keeps_no_empty_line() {
    let hub = Hub::new();
    let panel = probe(&hub);
    let row = named(&hub, panel, "agentRow-a1");
    let (title, summary, meta) = (
        named(&hub, row, "agentTitle"),
        named(&hub, row, "agentSummary"),
        named(&hub, row, "agentMeta"),
    );
    let flag = |obj, prop| hub.engine.read_by_name(obj, prop) == Value::Bool(true);
    assert!(!flag(summary, "visible"), "no summary line");
    assert!(flag(meta, "visible"), "the status line shows");
    let gap = number(&hub, meta, "y") - (number(&hub, title, "y") + number(&hub, title, "height"));
    assert!(
        (0.0..=4.0).contains(&gap),
        "the status starts {gap}px under the title"
    );
}
