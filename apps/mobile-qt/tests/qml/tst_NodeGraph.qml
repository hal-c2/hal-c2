import QtQuick
import QtTest
import "../../../../packages/qml/HalC2/Bricks/js/nodeGraph.js" as Graph

// The flow editors' shared graph arithmetic (nodeGraph.js), which the
// desktop's canvas and the phone's outline both read: the order a run reaches
// the nodes in, and which wires an input already has.
TestCase {
    name: "NodeGraph"

    function node(id, x, y) {
        return { id: id, position: { x: x, y: y } };
    }

    function edge(id, from, to) {
        return { id: id, from: { nodeId: from, port: "out" }, to: { nodeId: to, port: "in" } };
    }

    function ids(nodes) {
        return nodes.map(n => n.id);
    }

    // The MC's run (HalC2.Flows.Graph.order) takes the free node placed
    // higher first, then further left, then by id; an input fed twice keeps
    // the first feeder that completed, so the outline must read the same order.
    function test_free_nodes_on_one_row_go_left_to_right() {
        const nodes = [node("b", 300, 40), node("a", 20, 40)];
        compare(ids(Graph.topoOrder(nodes, [])), ["a", "b"]);
    }

    function test_a_higher_node_comes_before_one_further_left() {
        const nodes = [node("left", 0, 200), node("high", 400, 10)];
        compare(ids(Graph.topoOrder(nodes, [])), ["high", "left"]);
    }

    function test_nodes_in_one_place_go_by_id() {
        const nodes = [node("n2", 50, 50), node("n10", 50, 50), node("n1", 50, 50)];
        compare(ids(Graph.topoOrder(nodes, [])), ["n1", "n10", "n2"]);
    }

    function test_a_node_comes_after_every_feeder() {
        // Two triggers feed one step: the step waits for both, and the
        // triggers keep their reading order between them.
        const nodes = [node("step", 0, 0), node("schedule", 200, 100), node("manual", 0, 100)];
        const edges = [edge("e1", "schedule", "step"), edge("e2", "manual", "step")];
        compare(ids(Graph.topoOrder(nodes, edges)), ["manual", "schedule", "step"]);
    }

    function test_an_input_takes_several_wires_but_one_per_pair_of_ports() {
        const edges = [edge("e1", "manual", "step"), edge("e2", "schedule", "step")];
        const end = id => ({ nodeId: id, port: id === "step" ? "in" : "out" });
        compare(Graph.wireBetween(edges, end("schedule"), end("step")).id, "e2");
        compare(Graph.wireBetween(edges, end("manual"), end("step")).id, "e1");
        compare(Graph.wireBetween(edges, end("other"), end("step")), null);
    }
}
