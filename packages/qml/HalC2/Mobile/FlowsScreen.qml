pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The flows in the phone layout (route `flows`, FlowsController's `flows`):
// the flows of every machine in the cluster, each naming its machine when
// there is more than one (unavailable while it is offline; a new one is made
// on the machine picked), and the open one as an outline (FlowOutline), its
// nodes' settings in a sheet, its wires made from pick lists. Which shows is
// the controller's: a flow is open or it is not. Every change is the flow.*
// action of the same name, and the stream's patch is what moves the view.
// A run waiting on a proposal shows it under the run's line, to approve or
// reject (flow.run.decide).
Item {
    id: screen

    readonly property var model: Shell.state.flows ?? null
    readonly property var flows: model ? model.flows : []
    // This machine's list has not come yet, so an empty one says nothing.
    readonly property bool listing: model === null || model.listing === true
    // The cluster's machines, this one first: {id, label, online, own}.
    readonly property var machines: model ? (model.machines ?? []) : []
    readonly property bool clustered: machines.length > 1
    readonly property string openFlowId: model ? model.openFlowId : ""
    readonly property var flow: model ? model.flow : null
    readonly property var nodes: model ? model.nodes : []
    readonly property var edges: model ? model.edges : []
    readonly property var nodeTypes: model ? model.nodeTypes : []
    readonly property var run: model ? model.run : null
    readonly property bool running: run !== null && outline.going(run.status)
    // The proposals the latest run waits on that nobody has decided yet, as {nodeId, text}.
    readonly property var proposals: run && run.status === "waiting" ? Object.keys(run.nodes ?? {}).filter(id => run.nodes[id].status === "waiting" && run.nodes[id].proposal !== undefined && run.nodes[id].decision === undefined).map(id => ({
                nodeId: id,
                text: run.nodes[id].proposal
            })) : []
    readonly property string pluginId: flow && flow.owner && flow.owner.type === "plugin" ? flow.owner.pluginId : ""
    readonly property var held: flow ? (flow.held ?? null) : null
    // The node a held flow names: the one an override conflicts on, or the first a grant is missing for.
    readonly property string heldNodeId: !held ? "" : held.nodeId ? held.nodeId : held.code === "awaitingGrant" && (held.missing ?? []).length > 0 ? held.missing[0].nodeId : ""
    readonly property var heldNode: heldNodeId.length > 0 ? (nodes.find(node => node.id === heldNodeId) ?? null) : null
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    // The node whose inspector is up, by id, so it follows the stream.
    property string inspectedId: ""
    readonly property var inspected: inspectedId.length > 0 ? (nodes.find(node => node.id === inspectedId) ?? null) : null

    signal backRequested

    // One step back within the screen; false on the list of flows.
    function stepBack() {
        if (openFlowId.length === 0)
            return false;
        Shell.dispatch("flow.close", {});
        return true;
    }

    // A flow's state in a list row, where the reason it is held is said too.
    function statusLine(flow) {
        if (flow.held)
            return flow.held.reason;
        if (flow.triggerError)
            return flow.triggerError;
        return flow.enabled ? qsTr("On") : qsTr("Off");
    }

    // The machine a flow is on, and whether it is offline.
    function machineLine(flow) {
        return flow.available === false ? qsTr("%1 · offline").arg(flow.environmentLabel) : flow.environmentLabel;
    }

    // A new flow's name, after which machine it goes on when there is a choice.
    function askNewFlow() {
        const online = machines.filter(machine => machine.online);
        const named = environmentId => text.ask({ title: qsTr("New flow"), placeholder: qsTr("Name"), action: qsTr("Create") }, name => Shell.dispatch("flow.create", environmentId ? { name: name, environmentId: environmentId } : { name: name }));
        if (online.length < 2) {
            named("");
            return;
        }
        sheet.ask([{ id: "", label: qsTr("Make the flow on"), enabled: false }].concat(online.map(machine => ({ id: machine.id, label: machine.label, icon: "server" }))), named);
    }

    function flowMenu(flow) {
        sheet.ask([
            { id: "run", label: qsTr("Run now"), icon: "play" },
            { id: "enabled", label: flow.enabled ? qsTr("Turn off") : qsTr("Turn on"), icon: flow.enabled ? "pause" : "play" },
            { id: "rename", label: qsTr("Rename"), icon: "pencil" },
            { id: "duplicate", label: qsTr("Duplicate…"), icon: "copy" },
            { id: "keep", label: flow.keepTriggerValues === false ? qsTr("Keep trigger values") : qsTr("Stop keeping trigger values"), icon: "archive" }
        ].concat(flow.owner && flow.owner.type === "plugin" ? [{ id: "reset", label: qsTr("Reset to the plugin's"), icon: "rotate-ccw" }] : []).concat([
            { id: "delete", label: qsTr("Delete"), icon: "trash", destructive: true }
        ]), choice => {
            if (choice === "run")
                Shell.dispatch("flow.runNow", { flowId: flow.id });
            else if (choice === "enabled")
                Shell.dispatch("flow.setEnabled", { flowId: flow.id, enabled: !flow.enabled });
            else if (choice === "keep")
                Shell.dispatch("flow.setKeepTriggerValues", { flowId: flow.id, keepTriggerValues: flow.keepTriggerValues === false });
            else if (choice === "rename")
                text.ask({ title: qsTr("Rename flow"), placeholder: qsTr("Name"), text: flow.name, action: qsTr("Rename") }, name => Shell.dispatch("flow.rename", { flowId: flow.id, name: name }));
            else if (choice === "duplicate")
                text.ask({ title: qsTr("Duplicate flow"), placeholder: qsTr("Name"), text: qsTr("%1 copy").arg(flow.name), action: qsTr("Duplicate") }, name => Shell.dispatch("flow.duplicate", { flowId: flow.id, name: name }));
            else if (choice === "reset")
                confirmReset(flow);
            else
                confirmDelete(flow);
        });
    }

    function confirmReset(flow) {
        sheet.ask([
            { id: "", label: qsTr("Reset “%1” to the plugin's? Your changes and the nodes you added go.").arg(flow.name), enabled: false },
            { id: "reset", label: qsTr("Reset"), icon: "rotate-ccw", destructive: true }
        ], () => Shell.dispatch("flow.reset", { flowId: flow.id }));
    }

    function confirmDelete(flow) {
        sheet.ask([
            { id: "", label: qsTr("Delete “%1” and its runs?").arg(flow.name), enabled: false },
            { id: "delete", label: qsTr("Delete"), icon: "trash", destructive: true }
        ], () => Shell.dispatch("flow.delete", { flowId: flow.id }));
    }

    // Node types to add, by category then label; the new node goes under the others.
    function askAddNode() {
        const rows = outline.addableTypes().map(spec => ({ id: spec.type, label: spec.label, icon: "plus" }));
        if (rows.length === 0)
            rows.push({ id: "", label: qsTr("No node types yet"), enabled: false });
        sheet.ask(rows, type => Shell.dispatch("flow.node.add", { type: type, position: outline.nextPosition() }));
    }

    function nodeMenu(node) {
        sheet.ask([
            { id: "inspect", label: qsTr("Settings"), icon: "settings" },
            { id: "connect", label: qsTr("Connect…"), icon: "link" },
            { id: "run", label: qsTr("Run from here"), icon: "play" },
            { id: "rename", label: qsTr("Rename"), icon: "pencil" },
            { id: "remove", label: qsTr("Remove"), icon: "trash", destructive: true }
        ], choice => {
            if (choice === "inspect")
                inspectedId = node.id;
            else if (choice === "connect")
                askConnect(node);
            else if (choice === "run")
                Shell.dispatch("flow.runNow", { nodeId: node.id });
            else if (choice === "rename")
                text.ask({ title: qsTr("Rename node"), placeholder: outline.typeLabel(node.type), text: node.label ?? "", action: qsTr("Rename") }, label => Shell.dispatch("flow.node.update", { nodeId: node.id, label: label }));
            else
                Shell.dispatch("flow.node.remove", { nodeIds: [node.id] });
        });
    }

    // "Connect…": one of the node's ports, then the other end from every
    // compatible port of the other nodes; or a wire it has, to take out.
    function askConnect(node) {
        const ports = outline.portChoices(node.id).map(port => ({ id: port.id, label: port.side === "in" ? qsTr("Feed %1 from…").arg(port.label) : qsTr("Send %1 to…").arg(port.label), icon: port.side === "in" ? "arrow-left" : "arrow-right" }));
        const wired = edges.some(edge => edge.from.nodeId === node.id || edge.to.nodeId === node.id);
        const rows = ports.concat(wired ? [{ id: "disconnect", label: qsTr("Disconnect…"), icon: "x", destructive: true }] : []);
        if (rows.length === 0)
            rows.push({ id: "", label: qsTr("This node has no ports"), enabled: false });
        sheet.ask(rows, choice => {
            if (choice === "disconnect") {
                askDisconnect(node);
                return;
            }
            const side = choice.slice(0, choice.indexOf(":"));
            const port = choice.slice(choice.indexOf(":") + 1);
            const ends = outline.endChoices(node.id, side, port);
            const endRows = ends.map(end => ({ id: end.id, label: end.label, icon: "link" }));
            if (endRows.length === 0)
                endRows.push({ id: "", label: qsTr("Nothing here fits"), enabled: false });
            sheet.ask(endRows, picked => {
                const end = ends.find(candidate => candidate.id === picked);
                // Joined while the list was up (another client): nothing to ask.
                if (end && !outline.joined(end.connect))
                    Shell.dispatch("flow.edge.connect", end.connect);
            });
        });
    }

    function askDisconnect(node) {
        sheet.ask(outline.wiresOf(node.id).map(wire => ({ id: wire.edgeId, label: wire.label, icon: "x" })), edgeId => Shell.dispatch("flow.edge.disconnect", { edgeIds: [edgeId] }));
    }

    objectName: "flowsScreen"
    // The inspector is up while a node is inspected; a node that goes away
    // (removed here or elsewhere, its flow closed) takes it down.
    onInspectedChanged: {
        if (inspected !== null)
            inspector.open();
        else
            inspector.close();
    }

    // The list of flows.
    ColumnLayout {
        anchors.fill: parent
        spacing: 0
        visible: screen.openFlowId.length === 0

        MobileBar {
            Layout.fillWidth: true
            title: qsTr("Flows")
            canGoBack: true
            onBackRequested: screen.backRequested()

            MobileIconButton {
                objectName: "flowsNew"
                iconName: "plus"
                label: qsTr("New flow")
                onClicked: screen.askNewFlow()
            }
        }

        ListView {
            objectName: "flowsList"
            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            model: screen.flows

            delegate: ItemDelegate {
                id: flowRow

                required property var modelData

                objectName: "flowRow:" + modelData.name
                width: ListView.view.width
                implicitHeight: Math.max(screen.clustered ? 72 : 60, flowContent.implicitHeight + 16)
                leftPadding: 16
                rightPadding: 4
                topPadding: 8
                bottomPadding: 8
                // Its machine offline: listed, but nothing it does can reach it.
                enabled: modelData.available !== false || modelData.id === screen.openFlowId
                opacity: enabled ? 1 : 0.55
                Accessible.name: screen.clustered ? qsTr("%1, on %2").arg(modelData.name).arg(screen.machineLine(modelData)) : modelData.name
                onClicked: Shell.dispatch("flow.open", { flowId: modelData.id })
                onPressAndHold: screen.flowMenu(modelData)

                contentItem: RowLayout {
                    id: flowContent

                    spacing: 12

                    ShellIcon {
                        name: "git-fork"
                        size: 18
                        color: screen.muted
                    }

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 2

                        Label {
                            Layout.fillWidth: true
                            text: flowRow.modelData.name
                            elide: Text.ElideRight
                            font.pixelSize: Math.round(15 * Theme.fontScale)
                        }

                        Label {
                            objectName: "flowMachine"
                            Layout.fillWidth: true
                            visible: screen.clustered
                            text: screen.machineLine(flowRow.modelData)
                            color: screen.muted
                            elide: Text.ElideRight
                            font.pixelSize: Math.round(12 * Theme.fontScale)
                        }

                        Label {
                            objectName: "flowStatus"
                            Layout.fillWidth: true
                            text: screen.statusLine(flowRow.modelData)
                            color: flowRow.modelData.held || flowRow.modelData.triggerError ? Theme.palette.color("warningForeground", "#f59e0b") : screen.muted
                            elide: Text.ElideRight
                            font.pixelSize: Math.round(12 * Theme.fontScale)
                        }
                    }

                    Switch {
                        objectName: "flowEnabled"
                        Layout.preferredHeight: 48
                        checked: flowRow.modelData.enabled
                        Accessible.name: (flowRow.modelData.enabled ? qsTr("Turn %1 off") : qsTr("Turn %1 on")).arg(flowRow.modelData.name)
                        // The MC's answer sets it; until then it shows what it was.
                        onToggled: {
                            Shell.dispatch("flow.setEnabled", { flowId: flowRow.modelData.id, enabled: checked });
                            checked = Qt.binding(() => flowRow.modelData.enabled);
                        }
                    }

                    MobileIconButton {
                        objectName: "flowMenu"
                        iconName: "ellipsis"
                        label: qsTr("Actions for %1").arg(flowRow.modelData.name)
                        onClicked: screen.flowMenu(flowRow.modelData)
                    }
                }
            }

            Label {
                anchors.centerIn: parent
                width: parent.width - 48
                visible: screen.flows.length === 0
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                text: screen.listing ? qsTr("Loading the flows…") : qsTr("No flows yet. A flow runs nodes when something happens, such as a message or a schedule.")
                color: screen.muted
                font.pixelSize: Math.round(14 * Theme.fontScale)
            }
        }
    }

    // The open flow.
    ColumnLayout {
        anchors.fill: parent
        spacing: 0
        visible: screen.openFlowId.length > 0

        MobileBar {
            Layout.fillWidth: true
            title: screen.flow ? screen.flow.name : ""
            canGoBack: true
            onBackRequested: screen.stepBack()

            MobileIconButton {
                objectName: "flowAddNode"
                iconName: "plus"
                label: qsTr("Add node")
                onClicked: screen.askAddNode()
            }

            MobileIconButton {
                objectName: screen.running ? "flowCancel" : "flowRunNow"
                iconName: screen.running ? "square" : "play"
                label: screen.running ? qsTr("Cancel run") : qsTr("Run now")
                onClicked: {
                    if (screen.running)
                        Shell.dispatch("flow.run.cancel", { runId: screen.run.id });
                    else
                        Shell.dispatch("flow.runNow", {});
                }
            }

            MobileIconButton {
                objectName: "flowMenu"
                iconName: "ellipsis"
                label: qsTr("Flow actions")
                enabled: screen.flow !== null
                onClicked: screen.flowMenu(screen.flow)
            }
        }

        // The flow's state and its latest run, in a line; why it is held is said under it.
        Label {
            objectName: "flowRunLine"
            Layout.fillWidth: true
            leftPadding: 16
            rightPadding: 16
            topPadding: 8
            bottomPadding: 8
            visible: screen.flow !== null
            wrapMode: Text.Wrap
            color: screen.held !== null || screen.flow && screen.flow.triggerError ? Theme.palette.color("warningForeground", "#f59e0b") : screen.muted
            font.pixelSize: Math.round(12 * Theme.fontScale)
            text: {
                if (!screen.flow)
                    return "";
                const state = screen.held !== null ? qsTr("Held") : screen.statusLine(screen.flow);
                if (screen.run === null)
                    return qsTr("%1 · Not run yet").arg(state);
                const runLine = screen.run.status === "failed" && screen.run.error ? qsTr("Last run failed: %1").arg(screen.run.error) : qsTr("Last run: %1").arg(screen.run.status);
                return state + " · " + runLine;
            }
        }

        // Why the flow is held, and what unblocks it: putting back the node an
        // override conflicts on, or showing the node a grant is missing for.
        ColumnLayout {
            Layout.fillWidth: true
            Layout.leftMargin: 16
            Layout.rightMargin: 16
            Layout.bottomMargin: 8
            visible: screen.held !== null
            spacing: 8

            Label {
                objectName: "flowHeld"
                Layout.fillWidth: true
                text: screen.held ? screen.held.reason : ""
                color: Theme.palette.color("warningForeground", "#f59e0b")
                wrapMode: Text.Wrap
                font.pixelSize: Math.round(13 * Theme.fontScale)
            }

            MobileButton {
                objectName: "flowHeldResetNode"
                visible: screen.held !== null && screen.held.code === "overrideConflict" && screen.heldNode !== null
                text: screen.heldNode ? qsTr("Reset %1").arg(screen.heldNode.label || screen.heldNode.id) : ""
                Accessible.name: qsTr("Reset the node it names to the plugin's")
                onClicked: Shell.dispatch("flow.node.reset", { flowId: screen.openFlowId, nodeIds: [screen.heldNodeId] })
            }

            MobileButton {
                objectName: "flowHeldShowNode"
                visible: screen.held !== null && screen.held.code === "awaitingGrant" && screen.heldNode !== null
                text: qsTr("Review")
                Accessible.name: qsTr("Show the node waiting for a grant")
                onClicked: screen.inspectedId = screen.heldNodeId
            }
        }

        // What the run waits for a person to approve or reject.
        Repeater {
            model: screen.proposals

            ColumnLayout {
                id: proposalRow

                required property var modelData

                Layout.fillWidth: true
                Layout.leftMargin: 16
                Layout.rightMargin: 16
                Layout.bottomMargin: 8
                spacing: 8

                Label {
                    objectName: "flowProposal"
                    Layout.fillWidth: true
                    text: qsTr("Waiting for you: %1").arg(proposalRow.modelData.text)
                    wrapMode: Text.Wrap
                    maximumLineCount: 6
                    elide: Text.ElideRight
                    font.pixelSize: Math.round(14 * Theme.fontScale)
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    MobileButton {
                        objectName: "flowProposalReject"
                        Layout.fillWidth: true
                        subtle: true
                        text: qsTr("Reject")
                        onClicked: Shell.dispatch("flow.run.decide", { runId: screen.run.id, nodeId: proposalRow.modelData.nodeId, decision: "rejected" })
                    }

                    MobileButton {
                        objectName: "flowProposalApprove"
                        Layout.fillWidth: true
                        primary: true
                        text: qsTr("Approve")
                        onClicked: Shell.dispatch("flow.run.decide", { runId: screen.run.id, nodeId: proposalRow.modelData.nodeId, decision: "approved" })
                    }
                }
            }
        }

        FlowOutline {
            id: outline

            Layout.fillWidth: true
            Layout.fillHeight: true
            nodes: screen.nodes
            edges: screen.edges
            nodeTypes: screen.nodeTypes
            run: screen.run
            pluginId: screen.pluginId
            onInspectRequested: node => screen.inspectedId = node.id
            onConnectRequested: node => screen.askConnect(node)
            onMenuRequested: node => screen.nodeMenu(node)

            Label {
                anchors.centerIn: parent
                width: parent.width - 48
                visible: screen.nodes.length === 0
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                text: screen.model && screen.model.loading ? qsTr("Loading the flow…") : qsTr("No nodes yet. Add a trigger to start.")
                color: screen.muted
                font.pixelSize: Math.round(14 * Theme.fontScale)
            }
        }
    }

    // The inspected node's settings, ports and latest output, from the bottom edge.
    Popup {
        id: inspector

        objectName: "flowInspectorSheet"
        modal: true
        focus: true
        x: (parent.width - width) / 2
        y: parent.height - height
        width: Math.min(parent.width, 520)
        height: Math.round(parent.height * 0.8)
        padding: 0
        onClosed: screen.inspectedId = ""

        background: MobileSurface {}
        Overlay.modal: Rectangle {
            color: Qt.rgba(0, 0, 0, 0.5)
        }

        // The shell's back is blocked while a modal sheet is open: this one's
        // back closes it.
        Shortcut {
            sequences: ["Back"]
            enabled: inspector.opened
            onActivated: inspector.close()
        }

        contentItem: NodeInspector {
            flowId: screen.openFlowId
            node: screen.inspected
            nodeTypes: screen.nodeTypes
            run: screen.run
            value: screen.model ? screen.model.value : null
            pluginId: screen.pluginId
            held: screen.held
            grants: screen.model ? (screen.model.grants ?? []) : []
            onEdited: (node, changes) => Shell.dispatch("flow.node.update", Object.assign({ nodeId: node.id }, changes))
        }
    }

    SpaceSheet {
        id: sheet
    }

    SpaceTextDialog {
        id: text
    }
}
