pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/flowOutline.js" as Outline
import "js/nodeGraph.js" as Graph

// A flow as a list, for a window too narrow for the node editor (the phone):
// its nodes in the order a run reaches them, each with what feeds it, what it
// feeds, and how it did in the latest run. The host shows the rest: a tap is
// `inspectRequested` (the node's inspector), its "Connect…" button is
// `connectRequested` (pick lists, js/flowOutline.js's ports and ends), and a
// long press or its menu button is `menuRequested`. Nothing here sends; the
// functions below are what a host needs to ask the user the rest.
//
//   FlowOutline { nodes: flows.nodes; edges: flows.edges; nodeTypes: flows.nodeTypes; run: flows.run }
ListView {
    id: outline

    property var nodes: []
    property var edges: []
    property var nodeTypes: []
    property var run: null
    property bool readOnly: false
    // The plugin that ships the open flow, or "": its nodes say they came from it.
    property string pluginId: ""

    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color borderColor: Theme.palette.color("border", "#27272a")

    signal inspectRequested(var node)
    signal connectRequested(var node)
    signal menuRequested(var node)

    // "Connect…"'s first list: the node's ports ({id, side, port, label, type}).
    function portChoices(nodeId) {
        return Outline.ports(nodes, nodeTypes, nodeId);
    }

    // Its second: the other ends that fit a port ({id, label, connect}).
    function endChoices(nodeId, side, port) {
        return Outline.ends(nodes, edges, nodeTypes, nodeId, side, port);
    }

    // Whether the two ports of an end's {from, to} are joined already: wiring
    // them again is no edit, so a host sends nothing.
    function joined(connect) {
        return Graph.wireBetween(edges, connect.from, connect.to) !== null;
    }

    // The wires a node has, as the outline writes them: {edgeId, label}.
    function wiresOf(nodeId) {
        const row = Outline.rows(nodes, edges, nodeTypes, run).find(candidate => candidate.node.id === nodeId);
        if (!row)
            return [];
        const into = row.inputs.map(wire => ({ edgeId: wire.edgeId, label: qsTr("%1 ‹ %2 · %3").arg(wire.port).arg(wire.other).arg(wire.otherPort) }));
        return into.concat(row.outputs.map(wire => ({ edgeId: wire.edgeId, label: qsTr("%1 › %2 · %3").arg(wire.port).arg(wire.other).arg(wire.otherPort) })));
    }

    // The node types that can be added, by category then label.
    function addableTypes() {
        return Graph.searchTypes(nodeTypes, "");
    }

    // Where a node added from the outline goes on the canvas: under the others.
    function nextPosition() {
        let bottom = -Graph.ROW * 4;
        for (const node of nodes)
            bottom = Math.max(bottom, node.position.y + Graph.heightOf(Graph.specOf(nodeTypes, node.type), node.collapsed));
        return { x: 0, y: bottom + Graph.ROW * 4 };
    }

    // A node type's label, or its type for one the catalog does not know.
    function typeLabel(type) {
        return Graph.specOf(nodeTypes, type).label;
    }

    // Whether a run (or a node in it) is still going.
    function going(status) {
        return Outline.going(status);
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
        // the row of a skipped node is dimmed too, never drawn as failing.
        default:
            return muted;
        }
    }

    function statusLabel(status) {
        switch (status) {
        case "pending":
            return qsTr("Pending");
        case "running":
            return qsTr("Running");
        case "waiting":
            return qsTr("Waiting");
        case "completed":
            return qsTr("Done");
        case "failed":
            return qsTr("Failed");
        case "skipped":
            return qsTr("Skipped");
        case "cancelled":
            return qsTr("Cancelled");
        default:
            return "";
        }
    }

    objectName: "flowOutline"
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    model: Outline.rows(nodes, edges, nodeTypes, run)

    delegate: ItemDelegate {
        id: row

        required property var modelData
        required property int index

        objectName: "flowOutlineNode:" + modelData.node.id
        width: ListView.view.width
        leftPadding: 16
        rightPadding: 4
        topPadding: 10
        bottomPadding: 10
        Accessible.name: modelData.title + (modelData.status.length > 0 ? ", " + outline.statusLabel(modelData.status) : "")
        onClicked: outline.inspectRequested(modelData.node)
        onPressAndHold: {
            if (!outline.readOnly)
                outline.menuRequested(modelData.node);
        }

        background: Rectangle {
            color: row.pressed ? Theme.palette.color("accentSurface", "#27272a") : "transparent"

            Rectangle {
                anchors.bottom: parent.bottom
                width: parent.width
                height: 1
                color: outline.borderColor
            }
        }

        contentItem: RowLayout {
            spacing: 12

            // Where the node is in the run: a step number, coloured by how it did.
            Rectangle {
                Layout.alignment: Qt.AlignTop
                Layout.topMargin: 2
                implicitWidth: Math.round(24 * Math.max(1, Theme.fontScale))
                implicitHeight: implicitWidth
                radius: implicitWidth / 2
                color: "transparent"
                border.width: 2
                border.color: row.modelData.status.length > 0 ? outline.statusColour(row.modelData.status) : outline.borderColor

                Label {
                    anchors.centerIn: parent
                    text: row.index + 1
                    color: outline.muted
                    font.pixelSize: Math.round(11 * Theme.fontScale)
                }
            }

            ColumnLayout {
                Layout.fillWidth: true
                spacing: 2
                // A skipped node's words are dimmed; its buttons still work.
                opacity: row.modelData.status === "skipped" ? 0.55 : 1

                // How it did goes under its title once large text leaves no room beside it.
                GridLayout {
                    Layout.fillWidth: true
                    columns: Theme.fontScale > 1.3 ? 1 : 2
                    columnSpacing: 8
                    rowSpacing: 0

                    Label {
                        objectName: "flowOutlineTitle"
                        Layout.fillWidth: true
                        text: row.modelData.title
                        color: outline.foreground
                        elide: Text.ElideRight
                        font.pixelSize: Math.round(15 * Theme.fontScale)
                        font.weight: Font.DemiBold
                    }

                    Label {
                        objectName: "flowOutlineStatus"
                        visible: text.length > 0
                        text: outline.statusLabel(row.modelData.status)
                        color: outline.statusColour(row.modelData.status)
                        font.pixelSize: Math.round(12 * Theme.fontScale)
                    }
                }

                // A plugin's node says where it came from, and that the user changed it
                // (the inspector shows what, beside the plugin's value).
                Label {
                    objectName: "flowOutlineOrigin"
                    Layout.fillWidth: true
                    visible: row.modelData.node.origin === "plugin"
                    text: (row.modelData.node.overrides ?? []).length > 0 ? qsTr("From the plugin %1 · changed").arg(outline.pluginId) : qsTr("From the plugin %1").arg(outline.pluginId)
                    color: outline.muted
                    elide: Text.ElideRight
                    font.pixelSize: Math.round(12 * Theme.fontScale)
                }

                Label {
                    Layout.fillWidth: true
                    text: row.modelData.spec.missing === true ? qsTr("%1 (not installed)").arg(row.modelData.spec.label) : row.modelData.spec.label
                    visible: row.modelData.title !== row.modelData.spec.label || row.modelData.spec.missing === true
                    color: row.modelData.spec.missing === true ? Theme.palette.color("warningForeground", "#f59e0b") : outline.muted
                    elide: Text.ElideRight
                    font.pixelSize: Math.round(12 * Theme.fontScale)
                }

                Repeater {
                    model: row.modelData.inputs

                    Label {
                        required property var modelData

                        Layout.fillWidth: true
                        text: qsTr("%1 ‹ %2 · %3").arg(modelData.port).arg(modelData.other).arg(modelData.otherPort)
                        color: outline.muted
                        elide: Text.ElideRight
                        font.pixelSize: Math.round(12 * Theme.fontScale)
                    }
                }

                Repeater {
                    model: row.modelData.outputs

                    Label {
                        required property var modelData

                        Layout.fillWidth: true
                        text: qsTr("%1 › %2 · %3").arg(modelData.port).arg(modelData.other).arg(modelData.otherPort)
                        color: outline.muted
                        elide: Text.ElideRight
                        font.pixelSize: Math.round(12 * Theme.fontScale)
                    }
                }

                Label {
                    objectName: "flowOutlineError"
                    Layout.fillWidth: true
                    visible: row.modelData.error.length > 0
                    text: row.modelData.error
                    color: outline.statusColour("failed")
                    wrapMode: Text.Wrap
                    maximumLineCount: 3
                    elide: Text.ElideRight
                    font.pixelSize: Math.round(12 * Theme.fontScale)
                }

                Label {
                    Layout.fillWidth: true
                    visible: row.modelData.error.length === 0 && row.modelData.preview.length > 0
                    text: row.modelData.preview
                    color: outline.muted
                    elide: Text.ElideRight
                    font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                    font.pixelSize: Math.round(12 * Theme.fontScale)
                }
            }

            ShellButton {
                objectName: "flowOutlineConnect"
                Layout.alignment: Qt.AlignTop
                Layout.topMargin: -8
                implicitWidth: 44
                implicitHeight: 44
                visible: !outline.readOnly
                subtle: true
                iconName: "link"
                toolTip: qsTr("Connect…")
                Accessible.name: qsTr("Connect %1…").arg(row.modelData.title)
                onClicked: outline.connectRequested(row.modelData.node)
            }

            ShellButton {
                objectName: "flowOutlineMenu"
                Layout.alignment: Qt.AlignTop
                Layout.topMargin: -8
                Layout.leftMargin: -8
                implicitWidth: 44
                implicitHeight: 44
                visible: !outline.readOnly
                subtle: true
                iconName: "ellipsis"
                toolTip: qsTr("Actions")
                Accessible.name: qsTr("Actions for %1").arg(row.modelData.title)
                onClicked: outline.menuRequested(row.modelData.node)
            }
        }
    }
}
