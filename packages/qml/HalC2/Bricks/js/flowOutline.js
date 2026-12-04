.pragma library
.import "nodeGraph.js" as Graph

// The phone's outline of a flow (FlowOutline): the node editor's graph as a
// list a thumb can work, with what feeds each node and what it feeds written
// out, and the wires a node can take offered as pick lists instead of a drag.

// The rows of the outline, in the order a run reaches the nodes. Each is
// {node, spec, title, status, error, preview, inputs, outputs}: `status` is
// the node's in `run` ("" when the run has not reached it or there is none),
// and `inputs` and `outputs` are its wires as {edgeId, port, other, otherPort},
// `other` the title of the node at the far end. An input takes any number of
// wires: `inputs` lists every feeder, by port and then in run order, so the
// input keeps the value of the first one listed for its port that completed.
// `outputs` keep the edges' order.
function rows(nodes, edges, nodeTypes, run) {
    var byId = {};
    for (var i = 0; i < nodes.length; ++i)
        byId[nodes[i].id] = nodes[i];
    var titleOf = function (id) {
        var node = byId[id];
        return node ? Graph.titleOf(node, Graph.specOf(nodeTypes, node.type)) : id;
    };
    var ordered = Graph.topoOrder(nodes, edges);
    var rank = {};
    for (var r = 0; r < ordered.length; ++r)
        rank[ordered[r].id] = r;
    var result = [];
    for (var j = 0; j < ordered.length; ++j) {
        var node = ordered[j];
        var spec = Graph.specOf(nodeTypes, node.type);
        var entry = run && run.nodes ? run.nodes[node.id] : undefined;
        var inputs = [];
        var outputs = [];
        for (var k = 0; k < edges.length; ++k) {
            var edge = edges[k];
            if (edge.to.nodeId === node.id)
                inputs.push({ edgeId: edge.id, at: portIndex(spec.inputs, edge.to.port), rank: rank[edge.from.nodeId], port: portLabel(spec, "in", edge.to.port), other: titleOf(edge.from.nodeId), otherPort: portLabel(Graph.specOf(nodeTypes, (byId[edge.from.nodeId] || {}).type), "out", edge.from.port) });
            if (edge.from.nodeId === node.id)
                outputs.push({ edgeId: edge.id, port: portLabel(spec, "out", edge.from.port), other: titleOf(edge.to.nodeId), otherPort: portLabel(Graph.specOf(nodeTypes, (byId[edge.to.nodeId] || {}).type), "in", edge.to.port) });
        }
        inputs.sort(function (a, b) {
            return a.at - b.at || a.rank - b.rank;
        });
        result.push({
            node: node,
            spec: spec,
            title: Graph.titleOf(node, spec),
            status: entry ? entry.status : "",
            error: entry && entry.error ? entry.error : "",
            preview: entry && entry.preview ? Graph.summary(entry.preview, 80) : "",
            inputs: inputs,
            outputs: outputs
        });
    }
    return result;
}

// Where a port is in its node type's list; one it does not name comes last.
function portIndex(ports, port) {
    for (var i = 0; i < ports.length; ++i) {
        if (ports[i].id === port)
            return i;
    }
    return ports.length;
}

// A port's label from its node type, or its id when the type does not name it.
function portLabel(spec, side, port) {
    var ports = spec ? (side === "out" ? spec.outputs : spec.inputs) : [];
    for (var i = 0; i < ports.length; ++i) {
        if (ports[i].id === port)
            return ports[i].label;
    }
    return port;
}

// What "Connect…" on `nodeId` offers first: each of its ports, as
// {id: "in:<port>" | "out:<port>", side, port, label, type}. Inputs come first,
// since a node is mostly wired by what feeds it.
function ports(nodes, nodeTypes, nodeId) {
    var node = find(nodes, nodeId);
    if (!node)
        return [];
    var spec = Graph.specOf(nodeTypes, node.type);
    var result = [];
    for (var i = 0; i < spec.inputs.length; ++i)
        result.push({ id: "in:" + spec.inputs[i].id, side: "in", port: spec.inputs[i].id, label: spec.inputs[i].label, type: spec.inputs[i].type });
    for (var j = 0; j < spec.outputs.length; ++j)
        result.push({ id: "out:" + spec.outputs[j].id, side: "out", port: spec.outputs[j].id, label: spec.outputs[j].label, type: spec.outputs[j].type });
    return result;
}

// The other ends a port of `nodeId` can be wired to: for an input, every other
// node's compatible output; for an output, every other node's compatible
// input. Each is {id: "<nodeId>/<port>", nodeId, port, label, connect}, where
// `connect` is the flow.edge.connect payload's {from, to}. An input that has a
// feeder is offered again, since it takes several; two ports already joined are
// left out. A wire the MC would refuse (a loop) is its to refuse.
function ends(nodes, edges, nodeTypes, nodeId, side, port) {
    var node = find(nodes, nodeId);
    if (!node)
        return [];
    var type = Graph.portType(Graph.specOf(nodeTypes, node.type), side, port);
    var result = [];
    for (var i = 0; i < nodes.length; ++i) {
        var other = nodes[i];
        if (other.id === nodeId)
            continue;
        var spec = Graph.specOf(nodeTypes, other.type);
        var candidates = side === "in" ? spec.outputs : spec.inputs;
        for (var j = 0; j < candidates.length; ++j) {
            var candidate = candidates[j];
            if (!(side === "in" ? Graph.compatible(candidate.type, type) : Graph.compatible(type, candidate.type)))
                continue;
            var from = side === "in" ? { nodeId: other.id, port: candidate.id } : { nodeId: nodeId, port: port };
            var to = side === "in" ? { nodeId: nodeId, port: port } : { nodeId: other.id, port: candidate.id };
            if (Graph.wireBetween(edges, from, to))
                continue;
            result.push({ id: other.id + "/" + candidate.id, nodeId: other.id, port: candidate.id, label: Graph.titleOf(other, spec) + " · " + candidate.label, connect: { from: from, to: to } });
        }
    }
    return result;
}

function find(nodes, id) {
    for (var i = 0; i < nodes.length; ++i) {
        if (nodes[i].id === id)
            return nodes[i];
    }
    return null;
}

// Whether a run or a node in it is still going.
function going(status) {
    return status === "queued" || status === "running" || status === "waiting" || status === "pending";
}
