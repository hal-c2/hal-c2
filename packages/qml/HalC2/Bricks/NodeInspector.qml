pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/nodeGraph.js" as Graph

// The selected node's properties beside the node editor: its label, its node
// type's settings (the same fields and controls as a plugin's settings), its
// ports, and what it did in the latest run. A setting is sent when it is
// finished (a field left, a switch flipped), through `edited`, so the editor
// can undo it. The full value of an output is asked for only when the user
// asks (flow.run.value); the run itself carries a short preview.
Rectangle {
    id: inspector

    property string flowId: ""
    property var node: null
    property var nodeTypes: []
    property var run: null
    // FlowsController's `value`: the full value last asked for.
    property var value: null
    property bool readOnly: false

    readonly property var spec: node ? Graph.specOf(nodeTypes, node.type) : null
    readonly property var entry: node && run && run.nodes ? (run.nodes[node.id] ?? null) : null
    // The latest run's word for the node; a skipped one says why (the run
    // started from another trigger, or an input had no completed feeder).
    readonly property string statusText: !entry ? "" : entry.status !== "skipped" ? entry.status : spec && spec.inputs.length === 0 ? qsTr("skipped: the run started elsewhere") : qsTr("skipped: an input had nothing that completed")
    readonly property var shownValue: value && node && run && value.nodeId === node.id && value.runId === run.id ? value : null
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color errorColor: Theme.palette.color("errorForeground", "#ef4444")

    // The node's changes ({config?, label?}), for the editor to send and keep for undo.
    signal edited(var node, var changes)

    function valueOf(key) {
        return node && node.config ? node.config[key] : undefined;
    }

    function setConfig(key, value) {
        if (!node || readOnly)
            return;
        const was = valueOf(key);
        if (JSON.stringify(was) === JSON.stringify(value))
            return;
        const config = {};
        config[key] = value;
        edited(node, { config: config });
    }

    function pretty(value) {
        if (value === undefined || value === null)
            return "";
        return typeof value === "string" ? value : JSON.stringify(value, null, 2);
    }

    objectName: "nodeInspector"
    color: Theme.palette.color("surface", "#0f0f11")
    implicitWidth: 300

    component Heading: Label {
        Layout.fillWidth: true
        Layout.topMargin: Theme.space.sm
        color: inspector.muted
        font.pixelSize: Theme.type.caption.size
        font.weight: Font.DemiBold
    }

    Label {
        anchors.centerIn: parent
        width: parent.width - 2 * Theme.space.md
        visible: inspector.node === null
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        text: qsTr("Select a node to see its settings.")
        color: inspector.muted
        font.pixelSize: Theme.type.meta.size
    }

    ScrollView {
        anchors.fill: parent
        visible: inspector.node !== null
        contentWidth: availableWidth

        ColumnLayout {
            width: parent.width
            spacing: Theme.space.xs

            Item {
                Layout.preferredHeight: Theme.space.sm
            }

            ShellTextField {
                id: labelField

                objectName: "nodeInspectorLabel"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                enabled: !inspector.readOnly
                text: inspector.node && inspector.node.label ? inspector.node.label : ""
                placeholderText: inspector.spec ? inspector.spec.label : ""
                Accessible.name: qsTr("Node name")
                onEditingFinished: {
                    if (!inspector.node)
                        return;
                    const next = text.trim().length > 0 ? text.trim() : null;
                    if (next !== (inspector.node.label ?? null))
                        inspector.edited(inspector.node, { label: next });
                }
            }

            Label {
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                visible: text.length > 0
                text: inspector.spec ? (inspector.spec.missing === true ? qsTr("Its node type (%1) is not available: its plugin may be off.").arg(inspector.spec.type) : inspector.spec.description) : ""
                color: inspector.spec && inspector.spec.missing === true ? inspector.errorColor : inspector.muted
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Heading {
                Layout.leftMargin: Theme.space.md
                visible: inspector.spec !== null && inspector.spec.config.length > 0
                text: qsTr("Settings")
            }

            Repeater {
                model: inspector.spec ? inspector.spec.config : []

                delegate: ColumnLayout {
                    id: field

                    required property var modelData
                    readonly property var value: inspector.valueOf(modelData.key)

                    objectName: "nodeSetting:" + modelData.key
                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.md
                    Layout.rightMargin: Theme.space.md
                    spacing: 2

                    Label {
                        Layout.fillWidth: true
                        text: field.modelData.label
                        color: inspector.foreground
                        elide: Text.ElideRight
                        font.pixelSize: Theme.type.meta.size
                        font.weight: Font.Medium
                    }

                    Label {
                        Layout.fillWidth: true
                        visible: text.length > 0
                        text: field.modelData.description ?? ""
                        color: inspector.muted
                        wrapMode: Text.Wrap
                        font.pixelSize: Theme.type.caption.size
                    }

                    ShellTextField {
                        objectName: "control"
                        Layout.fillWidth: true
                        visible: ["text", "secret", "number"].indexOf(field.modelData.type) >= 0
                        enabled: !inspector.readOnly
                        echoMode: field.modelData.type === "secret" ? TextInput.Password : TextInput.Normal
                        inputMethodHints: field.modelData.type === "number" ? Qt.ImhFormattedNumbersOnly : Qt.ImhNone
                        text: field.value === undefined || field.value === null ? "" : String(field.value)
                        Accessible.name: field.modelData.label
                        onEditingFinished: {
                            if (field.modelData.type !== "number")
                                inspector.setConfig(field.modelData.key, text);
                            else if (text.trim().length === 0)
                                inspector.setConfig(field.modelData.key, null);
                            else if (!isNaN(Number(text)))
                                inspector.setConfig(field.modelData.key, Number(text));
                        }
                    }

                    ShellTextArea {
                        objectName: "control"
                        Layout.fillWidth: true
                        Layout.preferredHeight: 96
                        visible: ["longText", "list", "object"].indexOf(field.modelData.type) >= 0
                        enabled: !inspector.readOnly
                        placeholderText: field.modelData.type === "list" ? qsTr("One per line") : ""
                        text: {
                            const value = field.value;
                            if (field.modelData.type === "list")
                                return (value ?? []).join("\n");
                            if (field.modelData.type === "object")
                                return value === undefined || value === null ? "" : JSON.stringify(value, null, 2);
                            return value ?? "";
                        }
                        Accessible.name: field.modelData.label
                        onEditingFinished: {
                            if (field.modelData.type === "list") {
                                inspector.setConfig(field.modelData.key, text.split("\n").map(line => line.trim()).filter(line => line.length > 0));
                            } else if (field.modelData.type === "object") {
                                try {
                                    inspector.setConfig(field.modelData.key, text.trim().length === 0 ? null : JSON.parse(text));
                                } catch (e) {
                                    // Left as typed; it is not sent until it parses.
                                }
                            } else {
                                inspector.setConfig(field.modelData.key, text);
                            }
                        }
                    }

                    ShellSwitch {
                        objectName: "control"
                        visible: field.modelData.type === "boolean"
                        enabled: !inspector.readOnly
                        checked: field.value === true
                        Accessible.name: field.modelData.label
                        onToggled: inspector.setConfig(field.modelData.key, checked)
                    }

                    ShellComboBox {
                        readonly property var options: field.modelData.options ?? []

                        objectName: "control"
                        Layout.fillWidth: true
                        visible: field.modelData.type === "choice"
                        enabled: !inspector.readOnly
                        outline: true
                        model: options.map(option => option.label)
                        disabledRows: options.map((option, index) => option.disabled === true ? index : -1).filter(index => index >= 0)
                        currentIndex: options.findIndex(option => option.value === field.value)
                        Accessible.name: field.modelData.label
                        onActivated: index => {
                            if (options[index].disabled === true)
                                currentIndex = Qt.binding(() => options.findIndex(option => option.value === field.value));
                            else
                                inspector.setConfig(field.modelData.key, options[index].value);
                        }
                    }
                }
            }

            Heading {
                Layout.leftMargin: Theme.space.md
                visible: inspector.spec !== null && (inspector.spec.inputs.length + inspector.spec.outputs.length) > 0
                text: qsTr("Ports")
            }

            Repeater {
                model: inspector.spec ? inspector.spec.inputs.map(p => ({ port: p, side: "in" })).concat(inspector.spec.outputs.map(p => ({ port: p, side: "out" }))) : []

                delegate: RowLayout {
                    id: portRow

                    required property var modelData

                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.md
                    Layout.rightMargin: Theme.space.md
                    spacing: Theme.space.xs

                    Rectangle {
                        width: 8
                        height: 8
                        radius: 4
                        color: Theme.palette.color(Graph.portColour(portRow.modelData.port.type)[0], Graph.portColour(portRow.modelData.port.type)[1])
                    }

                    Label {
                        Layout.fillWidth: true
                        text: (portRow.modelData.side === "in" ? qsTr("In: %1") : qsTr("Out: %1")).arg(portRow.modelData.port.label)
                        color: inspector.foreground
                        elide: Text.ElideRight
                        font.pixelSize: Theme.type.meta.size
                    }

                    Label {
                        text: portRow.modelData.port.type
                        color: inspector.muted
                        font.pixelSize: Theme.type.caption.size
                    }

                    ShellButton {
                        objectName: "nodeValue:" + portRow.modelData.port.id
                        visible: portRow.modelData.side === "out" && inspector.entry !== null && inspector.entry.status === "completed"
                        subtle: true
                        text: qsTr("Full value")
                        Accessible.name: qsTr("Show the full value of %1").arg(portRow.modelData.port.label)
                        onClicked: Shell.dispatch("flow.run.value", { flowId: inspector.flowId, runId: inspector.run.id, nodeId: inspector.node.id, port: portRow.modelData.port.id })
                    }
                }
            }

            Heading {
                Layout.leftMargin: Theme.space.md
                visible: inspector.entry !== null
                text: qsTr("Latest run")
            }

            Label {
                objectName: "nodeRunStatus"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                visible: inspector.entry !== null
                text: inspector.statusText
                color: inspector.foreground
                elide: Text.ElideRight
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                objectName: "nodeRunError"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                visible: text.length > 0
                text: inspector.entry && inspector.entry.error ? inspector.entry.error : ""
                color: inspector.errorColor
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                objectName: "nodeRunPreview"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                visible: text.length > 0 && inspector.shownValue === null
                text: inspector.entry && inspector.entry.preview ? inspector.entry.preview : ""
                color: inspector.muted
                wrapMode: Text.Wrap
                maximumLineCount: 12
                elide: Text.ElideRight
                textFormat: Text.PlainText
                font.family: "monospace"
                font.pixelSize: Theme.type.caption.size
            }

            TextArea {
                objectName: "nodeRunValue"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                visible: inspector.shownValue !== null
                readOnly: true
                wrapMode: TextEdit.Wrap
                textFormat: TextEdit.PlainText
                text: {
                    const shown = inspector.shownValue;
                    if (!shown)
                        return "";
                    if (shown.loading)
                        return qsTr("Loading…");
                    if (shown.error)
                        return shown.error;
                    return inspector.pretty(shown.value);
                }
                color: inspector.shownValue && inspector.shownValue.error ? inspector.errorColor : inspector.foreground
                font.family: "monospace"
                font.pixelSize: Theme.type.caption.size
                background: Rectangle {
                    color: Theme.palette.color("inset", "#0a0b0d")
                    radius: 4
                }
            }

            ShellButton {
                Layout.leftMargin: Theme.space.md
                visible: inspector.shownValue !== null
                subtle: true
                text: qsTr("Hide value")
                onClicked: Shell.dispatch("flow.run.value.clear", {})
            }

            ShellButton {
                objectName: "nodeRunFromHere"
                Layout.leftMargin: Theme.space.md
                Layout.topMargin: Theme.space.sm
                visible: inspector.spec !== null && inspector.spec.role === "source" && !inspector.readOnly
                text: qsTr("Run from this trigger")
                onClicked: Shell.dispatch("flow.runNow", { flowId: inspector.flowId, nodeId: inspector.node.id })
            }

            Item {
                Layout.preferredHeight: Theme.space.md
            }
        }
    }
}
