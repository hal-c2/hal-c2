pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Shapes
import HalC2.Shell
import "js/nodeGraph.js" as Graph

// The canvas of one flow, after Blender's node editor: node cards with typed,
// colour-coded sockets, a wire per edge, drag a socket to wire it, drag a box
// to select, Shift A to add, X or Delete to delete, H to collapse, Home to see
// it all, and zoom in steps. Every edit goes to the MC as the flow.* action of
// the same name (FlowsController publishes `flows`) and shows once the stream
// has it; a dragged node is drawn where it was dropped until then. Undo and
// redo are this editor's own, as the intents it sent (js/nodeGraph.js).
// Nothing here animates by itself.
FocusScope {
    id: editor

    // The open flow (FlowsController's `flows`).
    property string flowId: ""
    property var nodes: []
    property var edges: []
    property var nodeTypes: []
    property var run: null
    property var replies: ({})
    // The last refusal; a new one drops the positions drawn ahead of the stream.
    property string error: ""
    property bool readOnly: false
    // The plugin that ships the open flow, or "": its nodes carry its mark,
    // and a changed one says so.
    property string pluginId: ""
    // The open flow's `held`: a node a grant is missing for says so under its card.
    property var held: null
    readonly property var needs: {
        const needs = {};
        if (held && held.code === "awaitingGrant")
            for (const need of held.missing ?? [])
                needs[need.nodeId] = (needs[need.nodeId] ? needs[need.nodeId] + "\n" : "") + need.consent;
        return needs;
    }

    // For touch (the tablet sets these): bigger sockets and header, pinch to
    // zoom, long-press for the add menu, tap a socket and then another to wire.
    property bool touchTargets: false
    property bool pinchZoom: false
    property bool longPressAddMenu: false
    property bool tapToConnect: false

    // The view: a world point p is drawn at p * zoom + (panX, panY).
    property real panX: 48
    property real panY: 48
    property real zoom: 1

    // Selected node ids (id → true), the one acted on last, and a selected wire.
    property var selection: ({})
    property string activeId: ""
    property string selectedEdge: ""
    // Where dropped nodes are drawn until the stream moves them (id → {x, y}).
    property var dropped: ({})
    // The selection's drag so far, in world units.
    property real dragX: 0
    property real dragY: 0
    property bool dragging: false
    // A wire being drawn: {nodeId, port, side, type, x, y, detach}; null when none.
    property var dragWire: null
    // A tapped socket waiting for its other end (tapToConnect).
    property var tapped: null
    // The selection box in viewport coordinates, or null.
    property var box: null
    // Where the pointer last was over the canvas, for Shift A.
    property point pointer: Qt.point(width / 2, height / 2)
    property string framedFlowId: ""

    property var history: Graph.newHistory("ne" + Math.floor(Math.random() * 1e9).toString(36))
    property int historyRevision: 0
    readonly property bool canUndo: historyRevision >= 0 && history.undo.length > 0
    readonly property bool canRedo: historyRevision >= 0 && history.redo.length > 0

    readonly property var specs: {
        const map = {};
        for (const spec of editor.nodeTypes ?? [])
            map[spec.type] = spec;
        return map;
    }
    readonly property var byId: {
        const map = {};
        for (const node of editor.nodes ?? [])
            map[node.id] = node;
        return map;
    }
    readonly property var selectedIds: Object.keys(selection).filter(id => byId[id] !== undefined)
    // The node the inspector shows: the active one while it is selected.
    readonly property var selectedNode: selection[activeId] === true && byId[activeId] !== undefined ? byId[activeId] : null
    readonly property real socketRadius: touchTargets ? 12 : 7
    readonly property bool detailed: zoom >= 0.5

    readonly property color canvasColor: Theme.palette.color("canvas", "#0b0b0d")
    readonly property color gridColor: Theme.palette.color("border", "#27272a")
    readonly property color cardColor: Theme.palette.color("surfaceRaised", "#1f1f24")
    readonly property color borderColor: Theme.palette.color("borderStrong", "#343a44")
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color focusColor: Theme.palette.color("focus", "#3b82f6")

    signal addMenuRequested

    function specOf(node) {
        return specs[node.type] ?? Graph.specOf([], node.type);
    }

    function portColour(type) {
        const pair = Graph.portColour(type);
        return Theme.palette.color(pair[0], pair[1]);
    }

    function statusOf(nodeId) {
        const entry = editor.run && editor.run.nodes ? editor.run.nodes[nodeId] : undefined;
        return entry ?? null;
    }

    function statusColour(status) {
        switch (status) {
        case "running":
            return Theme.palette.color("accent", "#3b82f6");
        case "completed":
            return Theme.palette.color("success", "#22c55e");
        case "failed":
            return Theme.palette.color("errorForeground", "#ef4444");
        case "waiting":
            return Theme.palette.color("warningForeground", "#f59e0b");
        // Skipped (an input had no completed feeder) and cancelled are muted:
        // the card is dimmed and its dot hollow, never drawn as failing.
        default:
            return editor.muted;
        }
    }

    // Where a node is drawn: dragged along with the selection, else where it
    // was dropped, else where the stream has it.
    function drawnPosition(node) {
        const base = dropped[node.id] ?? node.position;
        if (dragging && selection[node.id] === true)
            return { x: base.x + dragX, y: base.y + dragY };
        return base;
    }

    function socketOf(nodeId, side, port) {
        const node = byId[nodeId];
        if (!node)
            return null;
        return Graph.socketPoint(drawnPosition(node), specOf(node), node.collapsed, side, port);
    }

    function cards() {
        return nodes.map(node => ({ id: node.id, rect: Graph.rectOf(drawnPosition(node), specOf(node), node.collapsed) }));
    }

    function curves() {
        const out = [];
        for (const edge of edges) {
            const a = socketOf(edge.from.nodeId, "out", edge.from.port);
            const b = socketOf(edge.to.nodeId, "in", edge.to.port);
            if (a && b)
                out.push({ id: edge.id, curve: Graph.wireCurve(a, b) });
        }
        return out;
    }

    function toWorld(x, y) {
        return Graph.toWorld({ x: panX, y: panY, zoom: zoom }, { x: x, y: y });
    }

    // The socket under a world point, as {nodeId, port, side, type}, or null.
    function socketAt(p) {
        const reach = Math.max(socketRadius + 4, 10 / zoom);
        let best = null;
        let bestDistance = reach;
        for (const node of nodes) {
            const spec = specOf(node);
            for (const side of ["out", "in"]) {
                for (const port of side === "out" ? spec.outputs : spec.inputs) {
                    const s = Graph.socketPoint(drawnPosition(node), spec, node.collapsed, side, port.id);
                    const d = Math.hypot(s.x - p.x, s.y - p.y);
                    if (d <= bestDistance) {
                        bestDistance = d;
                        best = { nodeId: node.id, port: port.id, side: side, type: port.type };
                    }
                }
            }
        }
        return best;
    }

    // Whether the wire being drawn may end on this socket.
    function takes(nodeId, side, type) {
        const from = dragWire ?? tapped;
        if (!from)
            return true;
        if (from.nodeId === nodeId || from.side === side)
            return false;
        return from.side === "out" ? Graph.compatible(from.type, type) : Graph.compatible(type, from.type);
    }

    function send(action, payload) {
        Shell.dispatch(action, Object.assign({ flowId: editor.flowId }, payload));
    }

    // Sends what the history has ready: called after each step and whenever
    // the stream or a reply moves.
    function pump() {
        Graph.settle(history, replies);
        for (const intent of Graph.flush(history, nodes, edges))
            send(intent.action, intent.payload);
        historyRevision += 1;
    }

    function perform(step) {
        if (readOnly || step.forward.length === 0)
            return;
        Graph.record(history, step);
        Graph.enqueue(history, step.forward);
        pump();
    }

    function undo() {
        if (!readOnly && Graph.undo(history))
            pump();
    }

    function redo() {
        if (!readOnly && Graph.redo(history))
            pump();
    }

    function merged(steps, label) {
        return {
            label: label,
            forward: steps.reduce((all, s) => all.concat(s.forward), []),
            backward: steps.reduce((all, s) => s.backward.concat(all), [])
        };
    }

    function select(ids, extend) {
        const next = extend ? Object.assign({}, selection) : {};
        for (const id of ids)
            next[id] = true;
        selection = next;
        if (ids.length > 0)
            activeId = ids[ids.length - 1];
        selectedEdge = "";
    }

    function selectAll() {
        select(nodes.map(n => n.id), false);
    }

    function clearSelection() {
        selection = {};
        selectedEdge = "";
        tapped = null;
    }

    function addNode(type, at) {
        const ref = Graph.token(history);
        perform(Graph.addStep(type, { x: Math.round(at.x), y: Math.round(at.y) }, undefined, undefined, ref));
    }

    function deleteSelection() {
        if (selectedEdge.length > 0) {
            const edge = edges.find(e => e.id === selectedEdge);
            selectedEdge = "";
            if (edge)
                perform(Graph.disconnectStep([edge]));
            return;
        }
        const doomed = selectedIds.map(id => byId[id]);
        if (doomed.length === 0)
            return;
        selection = {};
        perform(Graph.removeStep(doomed, edges));
    }

    function toggleCollapsed() {
        const ids = selectedIds;
        if (ids.length === 0)
            return;
        // Blender: collapse them all unless they all are.
        const collapse = ids.some(id => !byId[id].collapsed);
        setCollapsed(ids, collapse);
    }

    function setCollapsed(ids, collapsed) {
        const steps = ids.filter(id => byId[id].collapsed !== collapsed).map(id => Graph.updateStep(byId[id], { collapsed: collapsed }));
        if (steps.length > 0)
            perform(merged(steps, "Collapse"));
    }

    function update(node, changes) {
        perform(Graph.updateStep(node, changes));
    }

    // The step wiring socket `a` to socket `b`, or null when they are wired
    // already. An input takes any number of wires.
    function connectStep(a, b) {
        const from = a.side === "out" ? a : b;
        const to = a.side === "out" ? b : a;
        const ends = [{ nodeId: from.nodeId, port: from.port }, { nodeId: to.nodeId, port: to.port }];
        return Graph.wireBetween(edges, ends[0], ends[1]) ? null : Graph.connectStep(ends[0], ends[1]);
    }

    function connect(a, b) {
        const step = connectStep(a, b);
        if (step)
            perform(step);
    }

    function commitDrag() {
        const moves = [];
        const from = [];
        const nextDropped = Object.assign({}, dropped);
        for (const id of selectedIds) {
            const node = byId[id];
            const was = dropped[id] ?? node.position;
            const to = { x: Math.round(was.x + dragX), y: Math.round(was.y + dragY) };
            moves.push({ nodeId: id, position: to });
            from.push({ nodeId: id, position: was });
            nextDropped[id] = to;
        }
        dragging = false;
        dragX = 0;
        dragY = 0;
        if (moves.length === 0)
            return;
        dropped = nextDropped;
        perform(Graph.moveStep(moves, from));
    }

    // Forgets drop positions the stream has caught up with, or whose node is gone.
    function settleDropped() {
        let changed = false;
        const next = {};
        for (const id in dropped) {
            const node = byId[id];
            if (node && (Math.abs(node.position.x - dropped[id].x) > 0.5 || Math.abs(node.position.y - dropped[id].y) > 0.5))
                next[id] = dropped[id];
            else
                changed = true;
        }
        if (changed)
            dropped = next;
    }

    function zoomTo(next, anchor) {
        const view = Graph.zoomAbout({ x: panX, y: panY, zoom: zoom }, next, anchor);
        panX = view.x;
        panY = view.y;
        zoom = view.zoom;
    }

    function zoomBy(steps, anchor) {
        zoomTo(Graph.stepZoom(zoom, steps), anchor ?? Qt.point(width / 2, height / 2));
    }

    function frameRect(rect) {
        const view = Graph.frame(rect, width, height, 48);
        panX = view.x;
        panY = view.y;
        zoom = view.zoom;
    }

    function frameAll() {
        frameRect(Graph.bounds(cards()));
    }

    function frameSelected() {
        const chosen = cards().filter(c => selection[c.id] === true);
        frameRect(Graph.bounds(chosen.length > 0 ? chosen : cards()));
    }

    function openAddMenu(at) {
        if (readOnly)
            return;
        addMenu.placeAt = toWorld(at.x, at.y);
        addMenu.x = Math.min(at.x, Math.max(0, width - addMenu.width));
        addMenu.y = Math.min(at.y, Math.max(0, height - addMenu.height));
        addMenu.open();
    }

    // A socket was pressed: start a wire from it, or, from an input that is
    // wired, pick up its newest wire by the other end (Blender). Dropping a
    // wire on an input that has one adds to it: an input takes several.
    function beginWire(nodeId, side, port, type, worldPoint) {
        if (readOnly)
            return;
        const wired = side === "in" ? edges.filter(e => e.to.nodeId === nodeId && e.to.port === port).pop() : undefined;
        if (wired) {
            const fromNode = byId[wired.from.nodeId];
            const spec = fromNode ? specOf(fromNode) : null;
            dragWire = { nodeId: wired.from.nodeId, port: wired.from.port, side: "out", type: spec ? Graph.portType(spec, "out", wired.from.port) : "any", x: worldPoint.x, y: worldPoint.y, detach: wired };
        } else {
            dragWire = { nodeId: nodeId, port: port, side: side, type: type, x: worldPoint.x, y: worldPoint.y, detach: null };
        }
    }

    function moveWire(worldPoint) {
        if (dragWire)
            dragWire = Object.assign({}, dragWire, { x: worldPoint.x, y: worldPoint.y });
    }

    function endWire(worldPoint) {
        const wire = dragWire;
        dragWire = null;
        if (!wire)
            return;
        const target = socketAt(worldPoint);
        const steps = [];
        const same = target && wire.detach && target.nodeId === wire.detach.to.nodeId && target.port === wire.detach.to.port;
        if (same)
            return;
        if (wire.detach)
            steps.push(Graph.disconnectStep([wire.detach]));
        if (target && target.side !== wire.side && target.nodeId !== wire.nodeId && takes(target.nodeId, target.side, target.type)) {
            const step = connectStep(wire, target);
            if (step)
                steps.push(step);
        }
        if (steps.length > 0)
            perform(merged(steps, "Connect"));
    }

    // tapToConnect: the first tap holds a socket, a second compatible one wires them.
    function tapSocket(nodeId, side, port, type) {
        if (readOnly)
            return;
        if (tapped && takes(nodeId, side, type)) {
            const first = tapped;
            tapped = null;
            connect(first, { nodeId: nodeId, port: port, side: side, type: type });
        } else {
            tapped = { nodeId: nodeId, port: port, side: side, type: type };
        }
    }

    onNodesChanged: {
        settleDropped();
        pump();
        if (framedFlowId !== flowId && nodes.length > 0 && width > 0) {
            framedFlowId = flowId;
            frameAll();
        }
    }
    onEdgesChanged: pump()
    onRepliesChanged: pump()
    onErrorChanged: {
        if (error.length > 0)
            dropped = {};
    }
    onFlowIdChanged: {
        history = Graph.newHistory(history.prefix);
        historyRevision += 1;
        selection = {};
        selectedEdge = "";
        dropped = {};
        dragWire = null;
        tapped = null;
    }

    objectName: "nodeEditor"
    clip: true
    activeFocusOnTab: true
    Accessible.role: Accessible.Pane
    Accessible.name: qsTr("Node editor")

    Keys.onPressed: event => {
        const mod = (event.modifiers & (Qt.ControlModifier | Qt.MetaModifier)) !== 0;
        const shift = (event.modifiers & Qt.ShiftModifier) !== 0;
        if (mod && event.key === Qt.Key_Z) {
            shift ? editor.redo() : editor.undo();
        } else if (mod && (event.key === Qt.Key_Y || (shift && event.key === Qt.Key_Z))) {
            editor.redo();
        } else if (mod && event.key === Qt.Key_A) {
            editor.selectAll();
        } else if (shift && event.key === Qt.Key_A) {
            editor.openAddMenu(editor.pointer);
        } else if ((event.modifiers & Qt.AltModifier) && event.key === Qt.Key_A) {
            editor.clearSelection();
        } else if (!mod && (event.key === Qt.Key_Delete || event.key === Qt.Key_Backspace || event.key === Qt.Key_X)) {
            editor.deleteSelection();
        } else if (!mod && event.key === Qt.Key_H) {
            editor.toggleCollapsed();
        } else if (event.key === Qt.Key_Home) {
            editor.frameAll();
        } else if (event.key === Qt.Key_Period && (event.modifiers & Qt.KeypadModifier)) {
            editor.frameSelected();
        } else if (event.key === Qt.Key_Plus || event.key === Qt.Key_Equal) {
            editor.zoomBy(1);
        } else if (event.key === Qt.Key_Minus) {
            editor.zoomBy(-1);
        } else if (event.key === Qt.Key_Escape) {
            if (editor.dragWire === null && editor.tapped === null && editor.box === null) {
                event.accepted = false;
                return;
            }
            editor.dragWire = null;
            editor.tapped = null;
            editor.box = null;
        } else {
            event.accepted = false;
            return;
        }
        event.accepted = true;
    }

    Rectangle {
        anchors.fill: parent
        color: editor.canvasColor
    }

    // A dot grid every 24 world units, drawn once per view change.
    Canvas {
        id: grid

        anchors.fill: parent
        visible: editor.zoom >= 0.5
        renderStrategy: Canvas.Cooperative
        onPaint: {
            const ctx = getContext("2d");
            ctx.reset();
            const step = 24 * editor.zoom;
            ctx.fillStyle = Qt.alpha(editor.gridColor, 0.9);
            const startX = ((editor.panX % step) + step) % step;
            const startY = ((editor.panY % step) + step) % step;
            for (let x = startX; x < width; x += step) {
                for (let y = startY; y < height; y += step)
                    ctx.fillRect(x - 1, y - 1, 2, 2);
            }
        }

        Connections {
            target: editor

            function onPanXChanged() {
                grid.requestPaint();
            }
            function onPanYChanged() {
                grid.requestPaint();
            }
            function onZoomChanged() {
                grid.requestPaint();
            }
        }
    }

    // The empty canvas: pan, zoom, box select, pick a wire, the add menu.
    MouseArea {
        id: background

        property point pressedAt
        property real pannedFromX
        property real pannedFromY
        property bool panning: false

        anchors.fill: parent
        acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
        hoverEnabled: true
        pressAndHoldInterval: 500

        onPressed: mouse => {
            editor.forceActiveFocus();
            pressedAt = Qt.point(mouse.x, mouse.y);
            panning = mouse.button === Qt.MiddleButton || (mouse.button === Qt.LeftButton && (mouse.modifiers & Qt.AltModifier));
            pannedFromX = editor.panX;
            pannedFromY = editor.panY;
            if (panning || mouse.button !== Qt.LeftButton)
                return;
            const p = editor.toWorld(mouse.x, mouse.y);
            const hit = Graph.wireAt(editor.curves(), p, 6 / editor.zoom);
            if (hit.length > 0) {
                editor.selection = {};
                editor.selectedEdge = hit;
                return;
            }
            editor.box = { x1: mouse.x, y1: mouse.y, x2: mouse.x, y2: mouse.y, extend: (mouse.modifiers & Qt.ShiftModifier) !== 0 };
        }
        onPositionChanged: mouse => {
            editor.pointer = Qt.point(mouse.x, mouse.y);
            if (panning) {
                editor.panX = pannedFromX + mouse.x - pressedAt.x;
                editor.panY = pannedFromY + mouse.y - pressedAt.y;
            } else if (editor.box) {
                editor.box = Object.assign({}, editor.box, { x2: mouse.x, y2: mouse.y });
            }
        }
        onReleased: mouse => {
            if (mouse.button === Qt.RightButton) {
                editor.openAddMenu(Qt.point(mouse.x, mouse.y));
                return;
            }
            const box = editor.box;
            editor.box = null;
            panning = false;
            if (!box)
                return;
            if (Math.abs(box.x2 - box.x1) < 3 && Math.abs(box.y2 - box.y1) < 3) {
                if (!box.extend)
                    editor.clearSelection();
                return;
            }
            const a = editor.toWorld(box.x1, box.y1);
            const b = editor.toWorld(box.x2, box.y2);
            editor.select(Graph.boxed(editor.cards(), Graph.normalised(a.x, a.y, b.x, b.y)), box.extend);
        }
        onPressAndHold: mouse => {
            if (editor.longPressAddMenu && editor.box && Math.abs(editor.box.x2 - editor.box.x1) < 8) {
                editor.box = null;
                editor.openAddMenu(Qt.point(mouse.x, mouse.y));
            }
        }
        onWheel: wheel => {
            const zooming = (wheel.modifiers & Qt.ControlModifier) !== 0 || (wheel.pixelDelta.x === 0 && wheel.pixelDelta.y === 0);
            if (zooming) {
                const delta = wheel.angleDelta.y !== 0 ? wheel.angleDelta.y : wheel.pixelDelta.y;
                if (delta !== 0)
                    editor.zoomBy(delta > 0 ? 1 : -1, Qt.point(wheel.x, wheel.y));
            } else {
                editor.panX += wheel.pixelDelta.x;
                editor.panY += wheel.pixelDelta.y;
            }
            wheel.accepted = true;
        }
    }

    PinchHandler {
        id: pinch

        property real startZoom: 1

        enabled: editor.pinchZoom
        target: null
        onActiveChanged: {
            if (active)
                startZoom = editor.zoom;
            else
                editor.zoomTo(Graph.stepZoom(editor.zoom, 0), pinch.centroid.position);
        }
        onActiveScaleChanged: {
            if (active)
                editor.zoomTo(Math.max(Graph.ZOOM_STEPS[0], Math.min(Graph.ZOOM_STEPS[Graph.ZOOM_STEPS.length - 1], startZoom * activeScale)), pinch.centroid.position);
        }
    }

    Item {
        id: world

        x: editor.panX
        y: editor.panY
        scale: editor.zoom
        transformOrigin: Item.TopLeft

        Repeater {
            model: editor.edges

            delegate: Shape {
                id: wire

                required property var modelData
                readonly property var a: editor.socketOf(modelData.from.nodeId, "out", modelData.from.port)
                readonly property var b: editor.socketOf(modelData.to.nodeId, "in", modelData.to.port)
                readonly property var curve: a && b ? Graph.wireCurve(a, b) : null
                readonly property var fromNode: editor.byId[modelData.from.nodeId]
                readonly property string type: fromNode ? Graph.portType(editor.specOf(fromNode), "out", modelData.from.port) : "any"
                readonly property bool picked: editor.selectedEdge === modelData.id
                readonly property bool lifted: editor.dragWire !== null && editor.dragWire.detach !== null && editor.dragWire.detach.id === modelData.id

                objectName: "flowWire:" + modelData.id
                visible: curve !== null && !lifted
                preferredRendererType: Shape.CurveRenderer

                ShapePath {
                    strokeColor: wire.picked ? editor.focusColor : editor.portColour(wire.type)
                    strokeWidth: wire.picked ? 3 : 2
                    fillColor: "transparent"
                    capStyle: ShapePath.RoundCap
                    startX: wire.curve ? wire.curve.x1 : 0
                    startY: wire.curve ? wire.curve.y1 : 0

                    PathCubic {
                        control1X: wire.curve ? wire.curve.c1x : 0
                        control1Y: wire.curve ? wire.curve.c1y : 0
                        control2X: wire.curve ? wire.curve.c2x : 0
                        control2Y: wire.curve ? wire.curve.c2y : 0
                        x: wire.curve ? wire.curve.x2 : 0
                        y: wire.curve ? wire.curve.y2 : 0
                    }
                }
            }
        }

        // The last run's value on each wire, as a short line at its middle.
        Repeater {
            model: editor.run && editor.detailed ? editor.edges : []

            delegate: Label {
                id: wireValue

                required property var modelData
                readonly property var entry: editor.statusOf(modelData.from.nodeId)
                readonly property var a: editor.socketOf(modelData.from.nodeId, "out", modelData.from.port)
                readonly property var b: editor.socketOf(modelData.to.nodeId, "in", modelData.to.port)
                readonly property var middle: a && b ? Graph.curveAt(Graph.wireCurve(a, b), 0.5) : null

                objectName: "flowWireValue:" + modelData.id
                visible: middle !== null && text.length > 0
                text: entry ? Graph.summary(entry.preview, 28) : ""
                x: middle ? middle.x - width / 2 : 0
                y: middle ? middle.y - height - 2 : 0
                color: editor.muted
                font.pixelSize: Theme.type.caption.size
                padding: 2
                background: Rectangle {
                    color: editor.canvasColor
                    opacity: 0.85
                    radius: 3
                }
            }
        }

        // The wire being drawn.
        Shape {
            id: draft

            readonly property var origin: editor.dragWire ? editor.socketOf(editor.dragWire.nodeId, editor.dragWire.side, editor.dragWire.port) : null
            readonly property var curve: {
                if (!origin)
                    return null;
                const end = { x: editor.dragWire.x, y: editor.dragWire.y };
                return editor.dragWire.side === "out" ? Graph.wireCurve(origin, end) : Graph.wireCurve(end, origin);
            }

            visible: curve !== null
            preferredRendererType: Shape.CurveRenderer

            ShapePath {
                strokeColor: editor.dragWire ? editor.portColour(editor.dragWire.type) : "transparent"
                strokeWidth: 2
                strokeStyle: ShapePath.DashLine
                fillColor: "transparent"
                startX: draft.curve ? draft.curve.x1 : 0
                startY: draft.curve ? draft.curve.y1 : 0

                PathCubic {
                    control1X: draft.curve ? draft.curve.c1x : 0
                    control1Y: draft.curve ? draft.curve.c1y : 0
                    control2X: draft.curve ? draft.curve.c2x : 0
                    control2Y: draft.curve ? draft.curve.c2y : 0
                    x: draft.curve ? draft.curve.x2 : 0
                    y: draft.curve ? draft.curve.y2 : 0
                }
            }
        }

        Repeater {
            model: editor.nodes

            delegate: Rectangle {
                id: card

                required property var modelData
                readonly property var spec: editor.specOf(modelData)
                readonly property string title: Graph.titleOf(modelData, spec)
                readonly property var position: editor.drawnPosition(modelData)
                readonly property bool selected: editor.selection[modelData.id] === true
                readonly property var entry: editor.statusOf(modelData.id)
                readonly property string status: entry ? entry.status : ""
                readonly property real header: editor.touchTargets ? Graph.HEADER + 8 : Graph.HEADER
                readonly property bool fromPlugin: modelData.origin === "plugin"
                readonly property bool changed: fromPlugin && (modelData.overrides ?? []).length > 0

                objectName: "flowNode:" + title
                x: position.x
                y: position.y
                z: selected ? 2 : 1
                width: Graph.WIDTH
                height: Graph.heightOf(spec, modelData.collapsed)
                radius: 6
                opacity: status === "skipped" ? 0.55 : 1
                color: editor.cardColor
                border.width: selected ? 2 : 1
                border.color: selected ? (editor.activeId === modelData.id ? editor.foreground : editor.focusColor) : status.length > 0 && status !== "pending" ? editor.statusColour(status) : editor.borderColor
                Accessible.role: Accessible.Button
                Accessible.name: title + (fromPlugin ? ", " + (changed ? qsTr("from the plugin %1, changed") : qsTr("from the plugin %1")).arg(editor.pluginId) : "") + (status.length > 0 ? ", " + status : "")

                // Pick, drag and drop the selection.
                MouseArea {
                    property point pressedAt
                    property bool moved: false

                    anchors.fill: parent
                    acceptedButtons: Qt.LeftButton
                    preventStealing: true

                    onPressed: mouse => {
                        editor.forceActiveFocus();
                        pressedAt = mapToItem(editor, mouse.x, mouse.y);
                        moved = false;
                        const extend = (mouse.modifiers & Qt.ShiftModifier) !== 0;
                        if (!card.selected)
                            editor.select([card.modelData.id], extend);
                        else
                            editor.activeId = card.modelData.id;
                        editor.selectedEdge = "";
                    }
                    onPositionChanged: mouse => {
                        if (editor.readOnly)
                            return;
                        const at = mapToItem(editor, mouse.x, mouse.y);
                        editor.pointer = at;
                        if (!moved && Math.hypot(at.x - pressedAt.x, at.y - pressedAt.y) < 4)
                            return;
                        moved = true;
                        editor.dragging = true;
                        editor.dragX = (at.x - pressedAt.x) / editor.zoom;
                        editor.dragY = (at.y - pressedAt.y) / editor.zoom;
                    }
                    onReleased: mouse => {
                        if (moved)
                            editor.commitDrag();
                        else if ((mouse.modifiers & Qt.ShiftModifier) !== 0 && card.selected && editor.activeId !== card.modelData.id)
                            editor.activeId = card.modelData.id;
                    }
                    onCanceled: {
                        editor.dragging = false;
                        editor.dragX = 0;
                        editor.dragY = 0;
                    }
                }

                Rectangle {
                    id: headerFill

                    width: parent.width
                    height: Graph.HEADER
                    radius: card.radius
                    color: Qt.alpha(editor.portColour(card.spec.outputs.length > 0 ? card.spec.outputs[0].type : "any"), 0.18)

                    Rectangle {
                        visible: !card.modelData.collapsed
                        anchors.bottom: parent.bottom
                        width: parent.width
                        height: card.radius
                        color: headerFill.color
                    }
                }

                ShellIcon {
                    id: chevron

                    objectName: "flowNodeCollapse"
                    x: 6
                    y: (Graph.HEADER - size) / 2
                    size: Theme.icon.sm
                    name: card.modelData.collapsed ? "chevron-right" : "chevron-down"
                    color: editor.muted

                    MouseArea {
                        anchors.fill: parent
                        anchors.margins: editor.touchTargets ? -8 : -3
                        Accessible.role: Accessible.Button
                        Accessible.name: card.modelData.collapsed ? qsTr("Expand %1").arg(card.title) : qsTr("Collapse %1").arg(card.title)
                        onClicked: editor.setCollapsed([card.modelData.id], !card.modelData.collapsed)
                    }
                }

                Label {
                    objectName: "flowNodeTitle"
                    x: chevron.x + chevron.width + 4
                    width: parent.width - x - (statusDot.visible ? 18 : 8) - (marks.visible ? marks.width + 4 : 0)
                    height: Graph.HEADER
                    verticalAlignment: Text.AlignVCenter
                    text: card.title
                    elide: Text.ElideRight
                    color: card.spec.missing === true ? editor.muted : editor.foreground
                    font.pixelSize: Theme.type.meta.size
                    font.weight: Font.DemiBold
                }

                // A plugin's node: its mark, and a pencil once the user changed it.
                Row {
                    id: marks

                    objectName: "flowNodeOrigin"
                    visible: card.fromPlugin
                    x: parent.width - width - (statusDot.visible ? 18 : 8)
                    y: (Graph.HEADER - height) / 2
                    spacing: 2

                    ShellIcon {
                        objectName: "flowNodeChanged"
                        visible: card.changed
                        size: Theme.icon.sm
                        name: "pencil"
                        color: editor.focusColor
                    }

                    ShellIcon {
                        size: Theme.icon.sm
                        name: "package"
                        color: editor.muted
                    }
                }

                Rectangle {
                    id: statusDot

                    visible: card.status.length > 0 && card.status !== "pending"
                    x: parent.width - 14
                    y: (Graph.HEADER - height) / 2
                    width: 8
                    height: 8
                    radius: 4
                    color: card.status === "skipped" ? "transparent" : editor.statusColour(card.status)
                    border.width: card.status === "skipped" ? 1.5 : 0
                    border.color: editor.statusColour(card.status)
                }

                // The run's error under a failed node, outside the card.
                Label {
                    id: errorLabel

                    objectName: "flowNodeError"
                    visible: card.status === "failed" && (card.entry.error ?? "").length > 0
                    y: parent.height + 4
                    width: parent.width
                    text: card.entry && card.entry.error ? card.entry.error : ""
                    color: editor.statusColour("failed")
                    wrapMode: Text.Wrap
                    maximumLineCount: 3
                    elide: Text.ElideRight
                    font.pixelSize: Theme.type.caption.size
                }

                // The grant it waits for, in the words of its consent.
                Label {
                    objectName: "flowNodeNeeds"
                    visible: text.length > 0
                    y: parent.height + 4 + (errorLabel.visible ? errorLabel.height + 4 : 0)
                    width: parent.width
                    text: editor.needs[card.modelData.id] ?? ""
                    color: editor.statusColour("waiting")
                    wrapMode: Text.Wrap
                    maximumLineCount: 4
                    elide: Text.ElideRight
                    font.pixelSize: Theme.type.caption.size
                }

                Repeater {
                    model: card.modelData.collapsed ? [] : card.spec.outputs

                    delegate: Label {
                        required property var modelData
                        required property int index

                        visible: editor.detailed
                        x: 8
                        y: Graph.HEADER + index * Graph.ROW
                        width: Graph.WIDTH - 22
                        height: Graph.ROW
                        horizontalAlignment: Text.AlignRight
                        verticalAlignment: Text.AlignVCenter
                        text: modelData.label
                        elide: Text.ElideLeft
                        color: editor.muted
                        font.pixelSize: Theme.type.caption.size
                    }
                }

                Repeater {
                    model: card.modelData.collapsed ? [] : card.spec.inputs

                    delegate: Label {
                        required property var modelData
                        required property int index

                        visible: editor.detailed
                        x: 14
                        y: Graph.HEADER + (card.spec.outputs.length + index) * Graph.ROW
                        width: Graph.WIDTH - 22
                        height: Graph.ROW
                        verticalAlignment: Text.AlignVCenter
                        text: modelData.label + (modelData.optional ? "" : " *")
                        elide: Text.ElideRight
                        color: editor.muted
                        font.pixelSize: Theme.type.caption.size
                    }
                }

                // Sockets: one per port, outputs on the right, inputs on the left.
                Repeater {
                    model: card.spec.outputs.map((port, row) => ({ port: port, side: "out", row: row })).concat(card.spec.inputs.map((port, row) => ({ port: port, side: "in", row: row })))

                    delegate: Rectangle {
                        id: socket

                        required property var modelData
                        readonly property var centre: Graph.socketPoint({ x: 0, y: 0 }, card.spec, card.modelData.collapsed, modelData.side, modelData.port.id)
                        // Whether the wire being drawn may end here.
                        readonly property bool takes: editor.takes(card.modelData.id, modelData.side, modelData.port.type)
                        readonly property bool held: editor.tapped !== null && editor.tapped.nodeId === card.modelData.id && editor.tapped.port === modelData.port.id && editor.tapped.side === modelData.side

                        objectName: "flowSocket:" + card.title + ":" + modelData.side + ":" + modelData.port.id
                        // A collapsed node shows one socket a side, where its wires gather.
                        visible: !card.modelData.collapsed || modelData.row === 0
                        x: centre.x - width / 2
                        y: centre.y - height / 2
                        width: Graph.SOCKET
                        height: Graph.SOCKET
                        radius: width / 2
                        color: editor.portColour(modelData.port.type)
                        opacity: takes ? 1 : 0.25
                        border.width: held ? 2 : 1
                        border.color: held ? editor.foreground : editor.canvasColor
                        Accessible.role: Accessible.Button
                        Accessible.name: qsTr("%1 %2 (%3)").arg(modelData.side === "out" ? qsTr("Output") : qsTr("Input")).arg(modelData.port.label).arg(modelData.port.type)

                        MouseArea {
                            anchors.centerIn: parent
                            width: editor.socketRadius * 2 + 4
                            height: width
                            preventStealing: true
                            enabled: !editor.readOnly

                            onPressed: mouse => {
                                editor.forceActiveFocus();
                                if (editor.tapToConnect)
                                    return;
                                const at = mapToItem(editor, mouse.x, mouse.y);
                                editor.beginWire(card.modelData.id, socket.modelData.side, socket.modelData.port.id, socket.modelData.port.type, editor.toWorld(at.x, at.y));
                            }
                            onPositionChanged: mouse => {
                                const at = mapToItem(editor, mouse.x, mouse.y);
                                editor.pointer = at;
                                editor.moveWire(editor.toWorld(at.x, at.y));
                            }
                            onReleased: mouse => {
                                if (editor.tapToConnect)
                                    return;
                                const at = mapToItem(editor, mouse.x, mouse.y);
                                editor.endWire(editor.toWorld(at.x, at.y));
                            }
                            onClicked: {
                                if (editor.tapToConnect)
                                    editor.tapSocket(card.modelData.id, socket.modelData.side, socket.modelData.port.id, socket.modelData.port.type);
                            }
                            onCanceled: editor.dragWire = null
                        }
                    }
                }
            }
        }
    }

    // The selection box.
    Rectangle {
        visible: editor.box !== null
        x: editor.box ? Math.min(editor.box.x1, editor.box.x2) : 0
        y: editor.box ? Math.min(editor.box.y1, editor.box.y2) : 0
        width: editor.box ? Math.abs(editor.box.x2 - editor.box.x1) : 0
        height: editor.box ? Math.abs(editor.box.y2 - editor.box.y1) : 0
        color: Qt.alpha(editor.focusColor, 0.12)
        border.color: editor.focusColor
        border.width: 1
    }

    Label {
        objectName: "nodeEditorEmpty"
        anchors.centerIn: parent
        visible: editor.nodes.length === 0 && editor.flowId.length > 0
        text: editor.readOnly ? qsTr("This flow has no nodes.") : editor.longPressAddMenu ? qsTr("Press and hold to add a node.") : qsTr("Shift A or right-click adds a node.")
        color: editor.muted
        font.pixelSize: Theme.type.body.size
    }

    Label {
        objectName: "nodeEditorZoom"
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.margins: Theme.space.sm
        text: Math.round(editor.zoom * 100) + "%"
        color: editor.muted
        font.pixelSize: Theme.type.caption.size
    }

    NodeAddMenu {
        id: addMenu

        property var placeAt: ({ x: 0, y: 0 })

        nodeTypes: editor.nodeTypes
        onPicked: type => editor.addNode(type, addMenu.placeAt)
    }
}
