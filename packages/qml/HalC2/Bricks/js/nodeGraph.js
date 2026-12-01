.pragma library

// The node editor's arithmetic (NodeEditor, NodeInspector, FlowsPage): what
// a node's sockets look like and where they sit, which wires may join, where
// a wire runs and whether a point is on it, stepped zoom, and the undo history
// of the intents the editor sent. Nothing here touches the shell, so the
// phone's outline and the tablet's canvas share it with the desktop.

// A node card's measures in world units (one unit is a pixel at 100%).
var WIDTH = 184;
var HEADER = 28;
var ROW = 22;
var PAD = 6;
var SOCKET = 10;

// Blender's zoom moves in steps; so does ours.
var ZOOM_STEPS = [0.25, 0.33, 0.5, 0.67, 0.8, 1, 1.25, 1.5, 2, 3];

// Each port type's socket colour: a theme token and the colour it falls back to.
var PORT_COLOURS = {
    any: ["portAny", "#a1a1aa"],
    signal: ["portSignal", "#e4e4e7"],
    event: ["portEvent", "#f472b6"],
    text: ["portText", "#60a5fa"],
    number: ["portNumber", "#a3e635"],
    boolean: ["portBoolean", "#f87171"],
    json: ["portJson", "#c084fc"],
    list: ["portList", "#2dd4bf"],
    thread: ["portThread", "#fbbf24"],
    project: ["portProject", "#fb923c"],
    issue: ["portIssue", "#34d399"],
    pullRequest: ["portPullRequest", "#a78bfa"],
    slackMessage: ["portSlackMessage", "#f9a8d4"],
    page: ["portPage", "#93c5fd"],
    image: ["portImage", "#fde047"],
    proposal: ["portProposal", "#5eead4"],
    decision: ["portDecision", "#fca5a5"]
};

// The add menu's categories, in the order it lists them.
var CATEGORIES = [
    { id: "trigger", label: "Triggers" },
    { id: "read", label: "Read" },
    { id: "transform", label: "Transform" },
    { id: "ai", label: "AI" },
    { id: "human", label: "Human" },
    { id: "effect", label: "Effects" },
    { id: "control", label: "Control" }
];

// [token, fallback] for a port type's colour; unknown types look like `any`.
function portColour(type) {
    return PORT_COLOURS[type] || PORT_COLOURS.any;
}

// Whether an output of type `from` may feed an input of type `to`: the same
// type, or either is `any` (the MC decides; this is the dragged wire's hint).
function compatible(from, to) {
    return from === to || from === "any" || to === "any";
}

// The spec of a node type from flow.nodeTypes, or a stand-in for a type the
// catalog does not know (a plugin that is off), so its node still draws.
function specOf(nodeTypes, type) {
    for (var i = 0; i < (nodeTypes || []).length; ++i) {
        if (nodeTypes[i].type === type)
            return nodeTypes[i];
    }
    return { type: type, label: type, description: "", category: "control", role: "step", pluginId: null, inputs: [], outputs: [], config: [], permissions: [], missing: true };
}

// What a node is called on its card.
function titleOf(node, spec) {
    return node.label !== null && node.label !== undefined && node.label.length > 0 ? node.label : spec.label;
}

// A node card's height: its header, then a row per output, then a row per input.
function heightOf(spec, collapsed) {
    if (collapsed)
        return HEADER;
    return HEADER + (spec.outputs.length + spec.inputs.length) * ROW + PAD;
}

// Where a socket's centre is, in world units, for a node at `position`.
// Outputs sit on the right edge, inputs on the left; a collapsed node gathers
// every socket on its header's middle.
function socketPoint(position, spec, collapsed, side, port) {
    if (collapsed)
        return { x: side === "out" ? position.x + WIDTH : position.x, y: position.y + HEADER / 2 };
    var outputs = spec.outputs;
    var inputs = spec.inputs;
    if (side === "out") {
        for (var i = 0; i < outputs.length; ++i) {
            if (outputs[i].id === port)
                return { x: position.x + WIDTH, y: position.y + HEADER + i * ROW + ROW / 2 };
        }
    } else {
        for (var j = 0; j < inputs.length; ++j) {
            if (inputs[j].id === port)
                return { x: position.x, y: position.y + HEADER + (outputs.length + j) * ROW + ROW / 2 };
        }
    }
    // A port the spec does not have (a type that changed): the header.
    return { x: side === "out" ? position.x + WIDTH : position.x, y: position.y + HEADER / 2 };
}

// The type of a node's port, `any` when the spec does not name it.
function portType(spec, side, port) {
    var ports = side === "out" ? spec.outputs : spec.inputs;
    for (var i = 0; i < ports.length; ++i) {
        if (ports[i].id === port)
            return ports[i].type;
    }
    return "any";
}

// A wire's cubic from an output at `a` to an input at `b`: it leaves and
// arrives horizontally, bending more the further apart its ends are.
function wireCurve(a, b) {
    var d = Math.max(40, Math.abs(b.x - a.x) / 2);
    return { x1: a.x, y1: a.y, c1x: a.x + d, c1y: a.y, c2x: b.x - d, c2y: b.y, x2: b.x, y2: b.y };
}

function curveAt(c, t) {
    var u = 1 - t;
    var a = u * u * u, b = 3 * u * u * t, d = 3 * u * t * t, e = t * t * t;
    return { x: a * c.x1 + b * c.c1x + d * c.c2x + e * c.x2, y: a * c.y1 + b * c.c1y + d * c.c2y + e * c.y2 };
}

function segmentDistance(p, a, b) {
    var dx = b.x - a.x, dy = b.y - a.y;
    var length = dx * dx + dy * dy;
    var t = length === 0 ? 0 : Math.max(0, Math.min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length));
    var x = a.x + t * dx - p.x, y = a.y + t * dy - p.y;
    return Math.sqrt(x * x + y * y);
}

// How far `p` is from a wire's curve, sampled in 16 straight pieces.
function curveDistance(c, p) {
    var best = Infinity;
    var previous = { x: c.x1, y: c.y1 };
    for (var i = 1; i <= 16; ++i) {
        var next = curveAt(c, i / 16);
        best = Math.min(best, segmentDistance(p, previous, next));
        previous = next;
    }
    return best;
}

// The id of the wire nearest `p` within `tolerance`, or "". `curves` is
// [{id, curve}] in world units.
function wireAt(curves, p, tolerance) {
    var found = "";
    var best = tolerance;
    for (var i = 0; i < curves.length; ++i) {
        var distance = curveDistance(curves[i].curve, p);
        if (distance <= best) {
            best = distance;
            found = curves[i].id;
        }
    }
    return found;
}

// A node's card as a rectangle in world units.
function rectOf(position, spec, collapsed) {
    return { x: position.x, y: position.y, width: WIDTH, height: heightOf(spec, collapsed) };
}

function intersects(a, b) {
    return a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height;
}

// A rectangle from two corners in any order.
function normalised(x1, y1, x2, y2) {
    return { x: Math.min(x1, x2), y: Math.min(y1, y2), width: Math.abs(x2 - x1), height: Math.abs(y2 - y1) };
}

// The ids of the cards a box touches. `cards` is [{id, rect}].
function boxed(cards, box) {
    var ids = [];
    for (var i = 0; i < cards.length; ++i) {
        if (intersects(cards[i].rect, box))
            ids.push(cards[i].id);
    }
    return ids;
}

// The smallest rectangle holding every card, or null when there are none.
function bounds(cards) {
    if (cards.length === 0)
        return null;
    var left = Infinity, top = Infinity, right = -Infinity, bottom = -Infinity;
    for (var i = 0; i < cards.length; ++i) {
        var r = cards[i].rect;
        left = Math.min(left, r.x);
        top = Math.min(top, r.y);
        right = Math.max(right, r.x + r.width);
        bottom = Math.max(bottom, r.y + r.height);
    }
    return { x: left, y: top, width: right - left, height: bottom - top };
}

// The zoom step nearest `zoom`, as an index into ZOOM_STEPS.
function nearestStep(zoom) {
    var best = 0;
    for (var i = 1; i < ZOOM_STEPS.length; ++i) {
        if (Math.abs(ZOOM_STEPS[i] - zoom) < Math.abs(ZOOM_STEPS[best] - zoom))
            best = i;
    }
    return best;
}

// The zoom `steps` steps from `zoom` (negative zooms out), held to the ends.
function stepZoom(zoom, steps) {
    var index = Math.max(0, Math.min(ZOOM_STEPS.length - 1, nearestStep(zoom) + steps));
    return ZOOM_STEPS[index];
}

// The view zoomed to `zoom` with the world point under `anchor` (a point in
// the viewport) left where it was. A view is {x, y, zoom}: a world point p is
// drawn at p * zoom + (x, y).
function zoomAbout(view, zoom, anchor) {
    var ratio = zoom / view.zoom;
    return { x: anchor.x - (anchor.x - view.x) * ratio, y: anchor.y - (anchor.y - view.y) * ratio, zoom: zoom };
}

function toWorld(view, p) {
    return { x: (p.x - view.x) / view.zoom, y: (p.y - view.y) / view.zoom };
}

// The view that shows `rect` whole in a viewport, centred, at the largest zoom
// step that fits and no more than 100%.
function frame(rect, width, height, margin) {
    if (!rect || width <= 0 || height <= 0)
        return { x: margin, y: margin, zoom: 1 };
    var fit = Math.min((width - 2 * margin) / Math.max(1, rect.width), (height - 2 * margin) / Math.max(1, rect.height), 1);
    var zoom = ZOOM_STEPS[0];
    for (var i = 0; i < ZOOM_STEPS.length; ++i) {
        if (ZOOM_STEPS[i] <= fit)
            zoom = ZOOM_STEPS[i];
    }
    return { x: width / 2 - (rect.x + rect.width / 2) * zoom, y: height / 2 - (rect.y + rect.height / 2) * zoom, zoom: zoom };
}

// The nodes in the order a run reaches them: sources first, each node after
// every node that feeds it; ties go top to bottom, then left to right, then by
// id, as the MC's run does (HalC2.Flows.Graph.order). An input fed by several
// wires takes the value of the first feeder in this order that completed, so
// this order is what the user reads as "which one wins". A loop the MC would
// refuse cannot be here, but its nodes still come last.
function topoOrder(nodes, edges) {
    var byId = {};
    var incoming = {};
    var outgoing = {};
    for (var i = 0; i < nodes.length; ++i) {
        byId[nodes[i].id] = nodes[i];
        incoming[nodes[i].id] = 0;
        outgoing[nodes[i].id] = [];
    }
    for (var j = 0; j < edges.length; ++j) {
        var from = edges[j].from.nodeId, to = edges[j].to.nodeId;
        if (byId[from] && byId[to]) {
            incoming[to] += 1;
            outgoing[from].push(to);
        }
    }
    function before(a, b) {
        if (a.position.y !== b.position.y)
            return a.position.y - b.position.y;
        if (a.position.x !== b.position.x)
            return a.position.x - b.position.x;
        return a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
    }
    var ready = nodes.filter(function (n) { return incoming[n.id] === 0; }).sort(before);
    var order = [];
    var placed = {};
    while (ready.length > 0) {
        var next = ready.shift();
        order.push(next);
        placed[next.id] = true;
        var fed = outgoing[next.id];
        for (var k = 0; k < fed.length; ++k) {
            incoming[fed[k]] -= 1;
            if (incoming[fed[k]] === 0)
                ready.push(byId[fed[k]]);
        }
        ready.sort(before);
    }
    return order.concat(nodes.filter(function (n) { return !placed[n.id]; }).sort(before));
}

// Node types matching a search, by category then label: every word of the
// query must be in the label, type, description or category.
function searchTypes(nodeTypes, query) {
    var words = String(query || "").toLowerCase().split(/\s+/).filter(function (w) { return w.length > 0; });
    var order = {};
    for (var i = 0; i < CATEGORIES.length; ++i)
        order[CATEGORIES[i].id] = i;
    return (nodeTypes || []).filter(function (spec) {
        var haystack = (spec.label + " " + spec.type + " " + spec.description + " " + spec.category).toLowerCase();
        return words.every(function (w) { return haystack.indexOf(w) >= 0; });
    }).sort(function (a, b) {
        var ca = order[a.category] === undefined ? 99 : order[a.category];
        var cb = order[b.category] === undefined ? 99 : order[b.category];
        if (ca !== cb)
            return ca - cb;
        return a.label < b.label ? -1 : a.label > b.label ? 1 : 0;
    });
}

// A short line for a run's preview of a value, for a wire's label.
function summary(preview, length) {
    if (preview === undefined || preview === null)
        return "";
    var text = String(preview).replace(/\s+/g, " ").trim();
    return text.length > length ? text.slice(0, length - 1) + "…" : text;
}

// ---------------------------------------------------------------------------
// Undo history
//
// The editor keeps undo locally as intents: each step is the actions that did
// it and the actions that take it back. Nothing is applied optimistically, so
// a step's actions name nodes by reference: an id, or for a node the editor
// itself added, the token its add was sent with. A reply's nodeId becomes that
// reference's alias, so redoing an add (a new id) and undoing a removal (the
// node comes back as a new node) keep every later step pointing at the node
// the user sees. An intent waits in `pending` until the nodes it names are on
// the stream, which is how undoing a deletion reconnects the wires only once
// the nodes are back.
//
// An intent is {action, payload, alias?}. `flow.edge.disconnect` names its
// wires as {wires: [{from, to}]}, resolved to ids from the edges at the time.

var HISTORY_LIMIT = 100;

function newHistory(prefix) {
    return { undo: [], redo: [], aliases: {}, awaiting: {}, fresh: {}, pending: [], seq: 0, prefix: prefix || "ne" };
}

// A token no other reply in this editor has.
function token(history) {
    history.seq += 1;
    return history.prefix + "-" + history.seq;
}

// The id a reference stands for now.
function resolve(history, ref) {
    var seen = 0;
    while (history.aliases[ref] !== undefined && seen < 64) {
        ref = history.aliases[ref];
        seen += 1;
    }
    return ref;
}

// Keeps a step the user took; a new step forgets what could be redone.
function record(history, step) {
    history.undo.push(step);
    if (history.undo.length > HISTORY_LIMIT)
        history.undo.shift();
    history.redo = [];
}

// Queues intents to send; `flush` sends them as they become ready.
function enqueue(history, intents) {
    for (var i = 0; i < intents.length; ++i)
        history.pending.push(intents[i]);
}

// Undoes the newest step: queues its way back and keeps it for redo. False when
// there is nothing to undo.
function undo(history) {
    var step = history.undo.pop();
    if (!step)
        return false;
    history.redo.push(step);
    enqueue(history, step.backward);
    return true;
}

function redo(history) {
    var step = history.redo.pop();
    if (!step)
        return false;
    history.undo.push(step);
    enqueue(history, step.forward);
    return true;
}

function nodeRefs(intent) {
    var p = intent.payload;
    switch (intent.action) {
    case "flow.node.update":
        return [p.nodeId];
    case "flow.node.move":
        return p.moves.map(function (m) { return m.nodeId; });
    case "flow.node.remove":
        return p.nodeIds.slice();
    case "flow.edge.connect":
        return [p.from.nodeId, p.to.nodeId];
    case "flow.edge.disconnect":
        var refs = [];
        p.wires.forEach(function (w) { refs.push(w.from.nodeId, w.to.nodeId); });
        return refs;
    default:
        return [];
    }
}

// Whether a reference is a node still on its way: an add not answered yet, or
// answered with an id the stream has not shown.
function arriving(history, ref, present) {
    var id = resolve(history, ref);
    return history.awaiting[id] !== undefined || (history.fresh[id] === true && !present[id]);
}

function sameEnd(a, b, history) {
    return resolve(history, a.nodeId) === b.nodeId && a.port === b.port;
}

// The intent with every reference resolved, as it goes to the shell, or null
// when what it names is gone.
function concrete(history, intent, nodes, edges, present) {
    var p = intent.payload;
    var out = {};
    for (var key in p)
        out[key] = p[key];
    var r = function (ref) { return resolve(history, ref); };
    switch (intent.action) {
    case "flow.node.update":
        out.nodeId = r(p.nodeId);
        return present[out.nodeId] ? out : null;
    case "flow.node.move":
        out.moves = p.moves.map(function (m) { return { nodeId: r(m.nodeId), position: m.position }; }).filter(function (m) { return present[m.nodeId]; });
        return out.moves.length > 0 ? out : null;
    case "flow.node.remove":
        out.nodeIds = p.nodeIds.map(r).filter(function (id) { return present[id]; });
        return out.nodeIds.length > 0 ? out : null;
    case "flow.edge.connect":
        out.from = { nodeId: r(p.from.nodeId), port: p.from.port };
        out.to = { nodeId: r(p.to.nodeId), port: p.to.port };
        return present[out.from.nodeId] && present[out.to.nodeId] ? out : null;
    case "flow.edge.disconnect":
        var ids = [];
        p.wires.forEach(function (w) {
            edges.forEach(function (e) {
                if (sameEnd(w.from, e.from, history) && sameEnd(w.to, e.to, history) && ids.indexOf(e.id) < 0)
                    ids.push(e.id);
            });
        });
        delete out.wires;
        out.edgeIds = ids;
        return ids.length > 0 ? out : null;
    default:
        return out;
    }
}

// The intents ready to send now, in order, with their payloads resolved;
// each add gets a `token` whose reply `settle` reads. Stops at the first
// intent that waits on a node still arriving, so a step's actions go in order.
// An intent whose nodes are gone is dropped.
function flush(history, nodes, edges) {
    var present = {};
    for (var i = 0; i < nodes.length; ++i) {
        present[nodes[i].id] = true;
        delete history.fresh[nodes[i].id];
    }
    var ready = [];
    while (history.pending.length > 0) {
        var intent = history.pending[0];
        var refs = nodeRefs(intent);
        if (refs.some(function (ref) { return arriving(history, ref, present); }))
            break;
        history.pending.shift();
        var payload = concrete(history, intent, nodes, edges, present);
        if (payload === null)
            continue;
        if (intent.action === "flow.node.add") {
            payload.token = token(history);
            history.awaiting[payload.token] = intent.alias;
            // Until the reply comes, the alias stands for the token.
            history.aliases[intent.alias] = payload.token;
        }
        ready.push({ action: intent.action, payload: payload });
    }
    return ready;
}

// Reads the shell's replies to adds this history sent. A reply's nodeId
// becomes what its reference stands for; a refused add drops what was queued
// after it. Returns the refusals' text.
function settle(history, replies) {
    var refused = [];
    for (var t in history.awaiting) {
        var reply = replies ? replies[t] : undefined;
        if (reply === undefined)
            continue;
        var ref = history.awaiting[t];
        delete history.awaiting[t];
        if (reply.error) {
            refused.push(reply.error);
            delete history.aliases[ref];
            history.pending = [];
        } else if (reply.result && reply.result.nodeId) {
            history.aliases[t] = reply.result.nodeId;
            history.fresh[reply.result.nodeId] = true;
        }
    }
    return refused;
}

// The steps for what the user does. Each returns {label, forward, backward}.

function addStep(type, position, config, label, ref) {
    var payload = { type: type, position: position };
    if (config)
        payload.config = config;
    if (label !== undefined && label !== null)
        payload.label = label;
    return {
        label: "Add node",
        forward: [{ action: "flow.node.add", payload: payload, alias: ref }],
        backward: [{ action: "flow.node.remove", payload: { nodeIds: [ref] } }]
    };
}

// `moves` and `from` are [{nodeId, position}]: where the nodes go and where they were.
function moveStep(moves, from) {
    return {
        label: "Move",
        forward: [{ action: "flow.node.move", payload: { moves: moves } }],
        backward: [{ action: "flow.node.move", payload: { moves: from } }]
    };
}

// `changes` is the update ({config?, label?, collapsed?}); `node` how it was.
function updateStep(node, changes) {
    var back = {};
    if (changes.config) {
        back.config = {};
        for (var key in changes.config)
            back.config[key] = node.config && node.config[key] !== undefined ? node.config[key] : null;
    }
    if (changes.label !== undefined)
        back.label = node.label === undefined ? null : node.label;
    if (changes.collapsed !== undefined)
        back.collapsed = node.collapsed === true;
    var forward = { nodeId: node.id };
    var backward = { nodeId: node.id };
    for (var k in changes)
        forward[k] = changes[k];
    for (var b in back)
        backward[b] = back[b];
    return {
        label: changes.collapsed !== undefined ? "Collapse" : "Change",
        forward: [{ action: "flow.node.update", payload: forward }],
        backward: [{ action: "flow.node.update", payload: backward }]
    };
}

// The wire already joining output `from` to input `to`, or null. An input
// takes several wires, but the same two ports join once: the MC keeps the
// wire that is there, so wiring them again is no edit at all.
function wireBetween(edges, from, to) {
    for (var i = 0; i < edges.length; ++i) {
        var e = edges[i];
        if (e.from.nodeId === from.nodeId && e.from.port === from.port && e.to.nodeId === to.nodeId && e.to.port === to.port)
            return e;
    }
    return null;
}

function connectStep(from, to) {
    return {
        label: "Connect",
        forward: [{ action: "flow.edge.connect", payload: { from: from, to: to } }],
        backward: [{ action: "flow.edge.disconnect", payload: { wires: [{ from: from, to: to }] } }]
    };
}

// `wires` is the edges being removed, as on the stream.
function disconnectStep(wires) {
    var ends = wires.map(function (e) { return { from: e.from, to: e.to }; });
    return {
        label: "Disconnect",
        forward: [{ action: "flow.edge.disconnect", payload: { wires: ends } }],
        backward: ends.map(function (w) { return { action: "flow.edge.connect", payload: { from: w.from, to: w.to } }; })
    };
}

// Removing nodes takes the wires touching them; undoing it adds each node
// back as it was (under its old id as the reference) and then rewires it.
function removeStep(nodes, edges) {
    var ids = nodes.map(function (n) { return n.id; });
    var touching = edges.filter(function (e) { return ids.indexOf(e.from.nodeId) >= 0 || ids.indexOf(e.to.nodeId) >= 0; });
    var backward = [];
    nodes.forEach(function (n) {
        var payload = { type: n.type, position: n.position, config: n.config || {} };
        if (n.label !== null && n.label !== undefined)
            payload.label = n.label;
        backward.push({ action: "flow.node.add", payload: payload, alias: n.id });
    });
    nodes.forEach(function (n) {
        if (n.collapsed)
            backward.push({ action: "flow.node.update", payload: { nodeId: n.id, collapsed: true } });
    });
    touching.forEach(function (e) {
        backward.push({ action: "flow.edge.connect", payload: { from: e.from, to: e.to } });
    });
    return {
        label: "Delete",
        forward: [{ action: "flow.node.remove", payload: { nodeIds: ids } }],
        backward: backward
    };
}
