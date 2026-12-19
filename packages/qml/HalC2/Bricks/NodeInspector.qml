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
//
// On a plugin's flow it says where a node came from, shows the plugin's value
// as a ghost beside each setting the user changed, and puts the node back
// (flow.node.reset). A held flow's grant the node lacks is asked for here, in
// the words of its consent (flow.grant); a grant given is taken back the
// same way (flow.revoke).
Rectangle {
    id: inspector

    property string flowId: ""
    property var node: null
    property var nodeTypes: []
    property var run: null
    // FlowsController's `value`: the full value last asked for.
    property var value: null
    property bool readOnly: false
    // The plugin that ships the open flow, or "" for a flow of the user's.
    property string pluginId: ""
    // The open flow's `held` ({code, reason, missing?, nodeId?}) and its grants.
    property var held: null
    property var grants: []

    readonly property var spec: node ? Graph.specOf(nodeTypes, node.type) : null
    readonly property var entry: node && run && run.nodes ? (run.nodes[node.id] ?? null) : null
    // The latest run's word for the node; a skipped one says why (the run
    // started from another trigger, or an input had no completed feeder).
    readonly property string statusText: !entry ? "" : entry.status !== "skipped" ? entry.status : spec && spec.inputs.length === 0 ? qsTr("skipped: the run started elsewhere") : qsTr("skipped: an input had nothing that completed")
    readonly property bool fromPlugin: node !== null && node.origin === "plugin"
    readonly property var overrides: fromPlugin ? (node.overrides ?? []) : []
    readonly property var needs: node && held && held.code === "awaitingGrant" ? (held.missing ?? []).filter(need => need.nodeId === node.id) : []
    readonly property var granted: node ? (grants ?? []).filter(grant => grant.nodeId === node.id) : []
    readonly property var shownValue: value && node && run && value.nodeId === node.id && value.runId === run.id ? value : null
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color errorColor: Theme.palette.color("errorForeground", "#ef4444")

    // The node's changes ({config?, label?}), for the editor to send and keep for undo.
    signal edited(var node, var changes)

    function valueOf(key) {
        return node && node.config ? node.config[key] : undefined;
    }

    // Whether the latest run did not keep this output's value.
    function notKept(port) {
        return !!entry && Array.isArray(entry.notKept) && entry.notKept.indexOf(port) >= 0;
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

    // Whether the user changed `key` ("config.<key>" or "label") of the node.
    function changed(key) {
        return overrides.indexOf(key) >= 0;
    }

    // The plugin's value beside the user's: what it ships for `key`.
    function ghost(key, type) {
        const base = node && node.base ? node.base : ({});
        if (!(key in base))
            return qsTr("The plugin sets none.");
        const value = base[key];
        if (value === null || value === undefined)
            return key === "label" && spec ? qsTr("The plugin's: %1").arg(spec.label) : qsTr("The plugin sets none.");
        if (type === "list" && Array.isArray(value))
            return qsTr("The plugin's: %1").arg(value.join(", "));
        if (type === "boolean")
            return qsTr("The plugin's: %1").arg(value ? qsTr("on") : qsTr("off"));
        if (type === "secret")
            return qsTr("The plugin's: ••••");
        return qsTr("The plugin's: %1").arg(typeof value === "string" ? value : JSON.stringify(value));
    }

    function scopeText(scope) {
        return Object.keys(scope ?? {}).map(key => (scope[key] ?? []).join(", ")).filter(text => text.length > 0).join("; ");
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
                implicitHeight: Theme.space.sm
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
                objectName: "nodeLabelGhost"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                visible: inspector.changed("label")
                text: visible ? inspector.ghost("label", "text") : ""
                color: inspector.muted
                elide: Text.ElideRight
                font.italic: true
                font.pixelSize: Theme.type.caption.size
            }

            // Where the node came from, and the way back for a plugin's node the user changed.
            RowLayout {
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                visible: inspector.fromPlugin
                spacing: Theme.space.xs

                ShellIcon {
                    name: "package"
                    size: Theme.icon.sm
                    color: inspector.muted
                }

                Label {
                    objectName: "nodeInspectorOrigin"
                    Layout.fillWidth: true
                    text: inspector.overrides.length > 0 ? qsTr("From the plugin %1, changed by you").arg(inspector.pluginId) : qsTr("From the plugin %1").arg(inspector.pluginId)
                    color: inspector.muted
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.meta.size
                }

                ShellButton {
                    objectName: "nodeReset"
                    visible: inspector.overrides.length > 0 && !inspector.readOnly
                    subtle: true
                    iconName: "rotate-ccw"
                    text: qsTr("Reset")
                    toolTip: qsTr("Put this node back as the plugin ships it")
                    Accessible.name: qsTr("Reset the node to the plugin's")
                    onClicked: Shell.dispatch("flow.node.reset", { flowId: inspector.flowId, nodeIds: [inspector.node.id] })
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

            // What the node may do: a grant it lacks, asked for by its consent, and
            // the grants it has, each taken back here.
            Heading {
                Layout.leftMargin: Theme.space.md
                visible: inspector.needs.length + inspector.granted.length > 0
                text: qsTr("Access")
            }

            Repeater {
                model: inspector.needs

                delegate: Item {
                    id: need

                    required property var modelData

                    objectName: "nodeGrantNeed:" + modelData.permission
                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.md
                    Layout.rightMargin: Theme.space.md
                    implicitWidth: needCol.implicitWidth
                    implicitHeight: needCol.implicitHeight

                    ColumnLayout {
                        id: needCol

                        width: parent.width
                        spacing: 2

                        Label {
                            objectName: "nodeGrantConsent"
                            Layout.fillWidth: true
                            text: need.modelData.consent
                            color: Theme.palette.color("warningForeground", "#f59e0b")
                            wrapMode: Text.Wrap
                            font.pixelSize: Theme.type.meta.size
                        }

                        ShellButton {
                            objectName: "nodeGrant"
                            visible: !inspector.readOnly
                            primary: true
                            text: qsTr("Grant")
                            Accessible.name: qsTr("Grant: %1").arg(need.modelData.consent)
                            onClicked: Shell.dispatch("flow.grant", { flowId: inspector.flowId, nodeId: need.modelData.nodeId, permission: need.modelData.permission, scope: need.modelData.scope })
                        }
                    }
                }
            }

            Repeater {
                model: inspector.granted

                delegate: Item {
                    id: grant

                    required property var modelData

                    objectName: "nodeGranted:" + modelData.permission
                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.md
                    Layout.rightMargin: Theme.space.md
                    implicitWidth: grantRow.implicitWidth
                    implicitHeight: grantRow.implicitHeight

                    RowLayout {
                        id: grantRow

                        width: parent.width
                        spacing: Theme.space.xs

                        Label {
                            Layout.fillWidth: true
                            text: qsTr("Granted %1: %2").arg(grant.modelData.permission).arg(inspector.scopeText(grant.modelData.scope))
                            color: inspector.foreground
                            wrapMode: Text.Wrap
                            font.pixelSize: Theme.type.meta.size
                        }

                        ShellButton {
                            objectName: "nodeRevoke"
                            visible: !inspector.readOnly
                            subtle: true
                            text: qsTr("Revoke")
                            Accessible.name: qsTr("Revoke %1").arg(grant.modelData.permission)
                            onClicked: Shell.dispatch("flow.revoke", { flowId: inspector.flowId, nodeId: grant.modelData.nodeId, permission: grant.modelData.permission })
                        }
                    }
                }
            }

            Heading {
                Layout.leftMargin: Theme.space.md
                visible: inspector.spec !== null && inspector.spec.config.length > 0
                text: qsTr("Settings")
            }

            Repeater {
                model: inspector.spec ? inspector.spec.config : []

                delegate: Item {
                    id: field

                    required property var modelData
                    readonly property var value: inspector.valueOf(modelData.key)

                    objectName: "nodeSetting:" + modelData.key
                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.md
                    Layout.rightMargin: Theme.space.md
                    implicitWidth: fieldCol.implicitWidth
                    implicitHeight: fieldCol.implicitHeight

                    ColumnLayout {
                        id: fieldCol

                        width: parent.width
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
                            Layout.minimumHeight: 96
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

                        // The plugin's value, beside the user's.
                        Label {
                            objectName: "nodeSettingGhost"
                            Layout.fillWidth: true
                            visible: inspector.changed("config." + field.modelData.key)
                            text: {
                                if (!visible)
                                    return "";
                                const type = field.modelData.type;
                                if (type !== "choice")
                                    return inspector.ghost("config." + field.modelData.key, type);
                                const base = inspector.node.base ?? ({});
                                const option = (field.modelData.options ?? []).find(option => option.value === base["config." + field.modelData.key]);
                                return option ? qsTr("The plugin's: %1").arg(option.label) : inspector.ghost("config." + field.modelData.key, type);
                            }
                            color: inspector.muted
                            wrapMode: Text.Wrap
                            maximumLineCount: 4
                            elide: Text.ElideRight
                            font.italic: true
                            font.pixelSize: Theme.type.caption.size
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

                delegate: Item {
                    id: portRow

                    required property var modelData

                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.md
                    Layout.rightMargin: Theme.space.md
                    implicitWidth: valueRow.implicitWidth
                    implicitHeight: valueRow.implicitHeight

                    RowLayout {
                        id: valueRow

                        width: parent.width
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

                        // A trigger value the flow does not keep (`keepTriggerValues`):
                        // the run handed it on but stored nothing to show.
                        Label {
                            objectName: "nodeNotKept:" + portRow.modelData.port.id
                            visible: portRow.modelData.side === "out" && inspector.notKept(portRow.modelData.port.id)
                            text: qsTr("Not kept")
                            color: inspector.muted
                            font.pixelSize: Theme.type.caption.size
                        }

                        ShellButton {
                            objectName: "nodeValue:" + portRow.modelData.port.id
                            visible: portRow.modelData.side === "out" && inspector.entry !== null && inspector.entry.status === "completed" && !inspector.notKept(portRow.modelData.port.id)
                            subtle: true
                            text: qsTr("Full value")
                            Accessible.name: qsTr("Show the full value of %1").arg(portRow.modelData.port.label)
                            onClicked: Shell.dispatch("flow.run.value", { flowId: inspector.flowId, runId: inspector.run.id, nodeId: inspector.node.id, port: portRow.modelData.port.id })
                        }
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
                implicitHeight: Theme.space.md
            }
        }
    }
}
