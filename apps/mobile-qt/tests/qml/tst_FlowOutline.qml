import QtQuick
import QtTest
import "../../../../packages/qml/HalC2/Bricks/js/flowOutline.js" as Outline

// The phone's outline of a flow (flowOutline.js): what feeds each node, and
// which wires "Connect…" offers when an input already has one.
TestCase {
    name: "FlowOutline"

    readonly property var types: [
        { type: "trigger", label: "Trigger", inputs: [], outputs: [{ id: "event", label: "Event", type: "event" }] },
        { type: "join", label: "Join", inputs: [{ id: "a", label: "A", type: "any" }, { id: "b", label: "B", type: "any" }], outputs: [] }
    ]

    function node(id, type, y) {
        return { id: id, type: type, label: id, position: { x: 0, y: y } };
    }

    function edge(id, from, port) {
        return { id: id, from: { nodeId: from, port: "event" }, to: { nodeId: "join", port: port } };
    }

    function test_feeders_are_listed_by_port_then_in_run_order() {
        const nodes = [node("join", "join", 300), node("low", "trigger", 200), node("high", "trigger", 0), node("mid", "trigger", 100)];
        const edges = [edge("e1", "low", "b"), edge("e2", "mid", "a"), edge("e3", "low", "a"), edge("e4", "high", "b"), edge("e5", "high", "a")];
        const rows = Outline.rows(nodes, edges, types, null);
        const join = rows.find(row => row.node.id === "join");
        compare(join.inputs.map(w => w.port + " " + w.other), ["A high", "A mid", "A low", "B high", "B low"]);
    }

    function test_a_fed_input_is_offered_again_but_not_a_joined_pair() {
        const nodes = [node("first", "trigger", 0), node("second", "trigger", 100), node("join", "join", 200)];
        const edges = [edge("e1", "first", "a")];
        compare(Outline.ends(nodes, edges, types, "join", "in", "a").map(end => end.id), ["second/event"]);
        compare(Outline.ends(nodes, edges, types, "first", "out", "event").map(end => end.id), ["join/b"]);
    }
}
