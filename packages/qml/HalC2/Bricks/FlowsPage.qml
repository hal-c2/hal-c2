pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// The Flows page (route `flows`; FlowsController publishes `flows`): the
// flows of every machine in the cluster down the side, each naming its
// machine when there is more than one (unavailable while that machine is
// offline), to create (on the machine picked), rename, delete, turn on and
// off, and run; the open one in the node editor, with the selected node's
// inspector beside it. Every change is the flow.* action of the same name.
// A plugin's flow has the way back: reset it as the plugin ships it
// (flow.reset), or take a copy of one's own (flow.duplicate, which opens it);
// a held one says why and offers what unblocks it. A run waiting on a
// proposal shows it, to approve or reject (flow.run.decide).
Rectangle {
    id: page

    // Under a finger (a tablet, RouteView.touch): the editor's bigger sockets,
    // pinch zoom, long-press add menu and tap-to-connect.
    property bool touch: false
    readonly property var model: Shell.state.flows ?? null
    readonly property var flows: model ? model.flows : []
    // This machine's list has not come yet, so an empty one says nothing.
    readonly property bool listing: model === null || model.listing === true
    // The cluster's machines, this one first: {id, label, online, own}.
    readonly property var machines: model ? (model.machines ?? []) : []
    readonly property bool clustered: machines.length > 1
    // The machines a new flow can be made on.
    readonly property var onlineMachines: machines.filter(machine => machine.online)
    readonly property string openFlowId: model ? model.openFlowId : ""
    readonly property var flow: model ? model.flow : null
    readonly property var run: model ? model.run : null
    readonly property bool running: run !== null && ["queued", "running", "waiting"].indexOf(run.status) >= 0
    readonly property bool narrow: width < 900
    readonly property string pluginId: flow && flow.owner && flow.owner.type === "plugin" ? flow.owner.pluginId : ""
    readonly property var held: flow ? flow.held : null
    // The node a held flow names: the one an override conflicts on, or the first a grant is missing for.
    readonly property string heldNodeId: !held ? "" : held.nodeId ? held.nodeId : held.code === "awaitingGrant" && (held.missing ?? []).length > 0 ? held.missing[0].nodeId : ""
    readonly property var heldNode: heldNodeId.length > 0 && model ? (model.nodes.find(node => node.id === heldNodeId) ?? null) : null
    // The proposals the latest run waits on that nobody has decided yet, as {nodeId, text}.
    readonly property var proposals: run && run.status === "waiting" ? Object.keys(run.nodes ?? {}).filter(id => run.nodes[id].status === "waiting" && run.nodes[id].proposal !== undefined && run.nodes[id].decision === undefined).map(id => ({
                nodeId: id,
                text: run.nodes[id].proposal
            })) : []
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color errorColor: Theme.palette.color("errorForeground", "#ef4444")
    readonly property color warningColor: Theme.palette.color("warningForeground", "#f59e0b")
    readonly property color borderColor: Theme.palette.color("border", "#27272a")

    function openFlow(flowId) {
        Shell.dispatch("flow.open", { flowId: flowId });
    }

    // Asks for a name: a new flow's (flowId ""), a flow's new one, or with
    // `copy` the name of a copy of the flow.
    function askName(flowId, name, at, copy) {
        nameBox.flowId = flowId;
        nameBox.copy = copy === true;
        nameField.text = name;
        machineChoice.currentIndex = 0;
        nameBox.parent = at ?? page;
        nameBox.open();
    }

    // Deleting a flow, or with `reset` putting a plugin's flow back as it
    // ships, which drops the user's changes and the nodes they added.
    function askDelete(target, at, reset) {
        deleteBox.target = target;
        deleteBox.reset = reset === true;
        deleteBox.parent = at ?? page;
        deleteBox.open();
    }

    // The machine a flow is on, and whether it is offline.
    function machineLine(flow) {
        if (!flow)
            return "";
        return flow.available === false ? qsTr("%1 · offline").arg(flow.environmentLabel) : flow.environmentLabel;
    }

    function statusLine(flow) {
        if (flow.held)
            return flow.held.reason;
        if (flow.triggerError)
            return flow.triggerError;
        return flow.enabled ? qsTr("On") : qsTr("Off");
    }

    objectName: "flowsPage"
    color: Theme.palette.color("canvas", "#0b0b0d")

    RowLayout {
        anchors.fill: parent
        spacing: 0

        // The list of flows.
        Rectangle {
            id: listPane

            Layout.fillHeight: true
            // No wider than the page, in a narrow window at a high zoom.
            implicitWidth: Math.min(260, page.width)
            visible: !(page.narrow && page.openFlowId.length > 0)
            color: Theme.palette.color("surface", "#0f0f11")

            ColumnLayout {
                id: listColumn

                anchors.fill: parent
                anchors.margins: Theme.space.md
                spacing: Theme.space.sm

                RowLayout {
                    id: listHeader

                    Layout.fillWidth: true

                    Label {
                        id: listTitle

                        Layout.fillWidth: true
                        text: qsTr("Flows")
                        color: page.foreground
                        elide: Text.ElideRight
                        font.pixelSize: Theme.type.title.size
                        font.weight: Font.DemiBold
                    }

                    ConnectionNotice {
                        id: listChip

                        rank: 2
                        compact: true
                        maximumWidth: listChip.besideTitle(listHeader, listTitle, listColumn.width)
                        Layout.alignment: Qt.AlignVCenter
                    }

                    ShellButton {
                        id: newButton

                        objectName: "flowsNew"
                        iconName: "plus"
                        toolTip: qsTr("New flow")
                        Accessible.name: qsTr("New flow")
                        onClicked: page.askName("", "", newButton)
                    }
                }

                ListView {
                    id: flowList

                    objectName: "flowsList"
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    clip: true
                    spacing: 2
                    model: page.flows
                    boundsBehavior: Flickable.StopAtBounds

                    delegate: ItemDelegate {
                        id: row

                        required property var modelData
                        readonly property bool current: modelData.id === page.openFlowId

                        objectName: "flowRow:" + modelData.name
                        width: ListView.view.width
                        padding: Theme.space.xs
                        // Its machine offline: listed, but nothing it does can reach it.
                        enabled: modelData.available !== false || current
                        opacity: enabled ? 1 : 0.55
                        Accessible.name: page.clustered ? qsTr("%1, on %2").arg(modelData.name).arg(page.machineLine(modelData)) : modelData.name
                        onClicked: page.openFlow(modelData.id)

                        background: Rectangle {
                            radius: 6
                            color: row.current ? Theme.palette.color("surfaceRaised", "#1f1f24") : row.hovered ? Theme.palette.color("accentSurface", "#27272a") : "transparent"
                        }

                        contentItem: RowLayout {
                            spacing: Theme.space.xs

                            ColumnLayout {
                                Layout.fillWidth: true
                                spacing: 0

                                Label {
                                    Layout.fillWidth: true
                                    text: row.modelData.name
                                    color: page.foreground
                                    elide: Text.ElideRight
                                    font.pixelSize: Theme.type.body.size
                                }

                                Label {
                                    objectName: "flowMachine"
                                    Layout.fillWidth: true
                                    visible: page.clustered
                                    text: page.machineLine(row.modelData)
                                    color: page.muted
                                    elide: Text.ElideRight
                                    font.pixelSize: Theme.type.caption.size
                                }

                                Label {
                                    objectName: "flowStatus"
                                    Layout.fillWidth: true
                                    text: page.statusLine(row.modelData)
                                    color: row.modelData.held || row.modelData.triggerError ? page.warningColor : page.muted
                                    wrapMode: Text.Wrap
                                    maximumLineCount: 2
                                    elide: Text.ElideRight
                                    font.pixelSize: Theme.type.caption.size
                                }
                            }

                            ShellSwitch {
                                objectName: "flowEnabled"
                                enabled: row.modelData.available !== false
                                checked: row.modelData.enabled
                                Accessible.name: (row.modelData.enabled ? qsTr("Turn %1 off") : qsTr("Turn %1 on")).arg(row.modelData.name)
                                onToggled: {
                                    Shell.dispatch("flow.setEnabled", { flowId: row.modelData.id, enabled: checked });
                                    checked = Qt.binding(() => row.modelData.enabled);
                                }
                            }

                            ShellButton {
                                id: moreButton

                                objectName: "flowMore"
                                iconName: "ellipsis"
                                subtle: true
                                Accessible.name: qsTr("More for %1").arg(row.modelData.name)
                                onClicked: rowMenu.popup(moreButton, 0, moreButton.height)
                            }

                            ShellMenu {
                                id: rowMenu

                                ShellMenuItem {
                                    objectName: "flowMenuRunNow"
                                    text: qsTr("Run now")
                                    iconName: "play"
                                    onTriggered: Shell.dispatch("flow.runNow", { flowId: row.modelData.id })
                                }

                                ShellMenuItem {
                                    objectName: "flowMenuRename"
                                    text: qsTr("Rename")
                                    iconName: "pencil"
                                    onTriggered: page.askName(row.modelData.id, row.modelData.name, moreButton)
                                }

                                ShellMenuItem {
                                    objectName: "flowMenuDuplicate"
                                    text: qsTr("Duplicate…")
                                    iconName: "copy"
                                    onTriggered: page.askName(row.modelData.id, qsTr("%1 copy").arg(row.modelData.name), moreButton, true)
                                }

                                // Whether runs keep the values their trigger passed on (a
                                // turn's answer, a page's text) in what they store.
                                ShellMenuItem {
                                    objectName: "flowMenuKeepTriggerValues"
                                    text: qsTr("Keep trigger values")
                                    iconName: "archive"
                                    current: row.modelData.keepTriggerValues !== false
                                    Accessible.checkable: true
                                    Accessible.checked: current
                                    onTriggered: Shell.dispatch("flow.setKeepTriggerValues", { flowId: row.modelData.id, keepTriggerValues: !current })
                                }

                                ShellMenuItem {
                                    objectName: "flowMenuReset"
                                    visible: !!row.modelData.owner && row.modelData.owner.type === "plugin"
                                    height: visible ? implicitHeight : 0
                                    text: qsTr("Reset to the plugin's")
                                    iconName: "rotate-ccw"
                                    onTriggered: page.askDelete(row.modelData, moreButton, true)
                                }

                                ShellMenuSeparator {}

                                ShellMenuItem {
                                    objectName: "flowMenuDelete"
                                    text: qsTr("Delete")
                                    iconName: "trash"
                                    destructive: true
                                    onTriggered: page.askDelete(row.modelData, moreButton)
                                }
                            }
                        }
                    }

                    ShellEmptyState {
                        objectName: "flowsEmpty"
                        anchors.centerIn: parent
                        width: Math.min(implicitWidth, parent.width - 2 * Theme.space.xl)
                        visible: flowList.count === 0 && !page.listing
                        iconName: "git-fork"
                        title: qsTr("No flows yet")
                        description: qsTr("A flow runs nodes when something happens: a trigger, steps, and what to do with the result.")
                        actionText: qsTr("New flow")
                        onActionTriggered: page.askName("", "", newButton)
                    }

                    Label {
                        objectName: "flowsLoading"
                        anchors.centerIn: parent
                        visible: flowList.count === 0 && page.listing
                        text: qsTr("Loading the flows…")
                        color: page.muted
                        font.pixelSize: Theme.type.meta.size
                    }
                }
            }

            Rectangle {
                anchors.right: parent.right
                width: 1
                height: parent.height
                color: page.borderColor
            }
        }

        // The open flow.
        ColumnLayout {
            id: flowColumn

            Layout.fillWidth: true
            Layout.fillHeight: true
            spacing: 0

            RowLayout {
                id: flowToolbar

                objectName: "flowToolbar"
                Layout.fillWidth: true
                Layout.margins: Theme.space.sm
                visible: page.flow !== null
                spacing: Theme.space.xs

                ShellButton {
                    objectName: "flowClose"
                    iconName: page.narrow ? "chevron-left" : "x"
                    subtle: true
                    Accessible.name: page.narrow ? qsTr("All flows") : qsTr("Close flow")
                    onClicked: Shell.dispatch("flow.close", {})
                }

                Label {
                    id: flowTitle

                    objectName: "flowTitle"
                    Layout.fillWidth: true
                    text: page.flow ? page.flow.name : ""
                    color: page.foreground
                    elide: Text.ElideRight
                    font.pixelSize: Theme.type.title.size
                    font.weight: Font.DemiBold
                }

                ConnectionNotice {
                    id: toolbarChip

                    rank: 2
                    compact: true
                    maximumWidth: toolbarChip.besideTitle(flowToolbar, flowTitle, flowColumn.width - 2 * Theme.space.sm)
                    Layout.alignment: Qt.AlignVCenter
                }

                Label {
                    objectName: "flowMachineName"
                    visible: page.clustered && page.flow !== null
                    text: page.machineLine(page.flow)
                    color: page.muted
                    font.pixelSize: Theme.type.meta.size
                }

                Label {
                    objectName: "flowRunStatus"
                    visible: page.run !== null
                    text: page.run ? qsTr("Last run: %1").arg(page.run.status) : ""
                    color: page.run && page.run.status === "failed" ? page.errorColor : page.muted
                    font.pixelSize: Theme.type.meta.size
                }

                ShellButton {
                    objectName: "flowUndo"
                    iconName: "undo-2"
                    subtle: true
                    enabled: editor.canUndo
                    toolTip: qsTr("Undo")
                    Accessible.name: qsTr("Undo")
                    onClicked: editor.undo()
                }

                ShellButton {
                    objectName: "flowRedo"
                    iconName: "redo-2"
                    subtle: true
                    enabled: editor.canRedo
                    toolTip: qsTr("Redo")
                    Accessible.name: qsTr("Redo")
                    onClicked: editor.redo()
                }

                ShellButton {
                    objectName: "flowAddNode"
                    iconName: "plus"
                    subtle: true
                    toolTip: qsTr("Add node (Shift A)")
                    Accessible.name: qsTr("Add node")
                    onClicked: editor.openAddMenu(Qt.point(editor.width / 2 - 150, Theme.space.md))
                }

                ShellButton {
                    objectName: "flowFrame"
                    iconName: "maximize-2"
                    subtle: true
                    toolTip: qsTr("Frame all (Home)")
                    Accessible.name: qsTr("Frame all")
                    onClicked: editor.frameAll()
                }

                ShellButton {
                    id: flowMoreButton

                    objectName: "flowEditorMore"
                    iconName: "ellipsis"
                    subtle: true
                    toolTip: qsTr("More")
                    Accessible.name: qsTr("More for this flow")
                    onClicked: flowMenu.popup(flowMoreButton, 0, flowMoreButton.height)

                    ShellMenu {
                        id: flowMenu

                        ShellMenuItem {
                            objectName: "flowEditorDuplicate"
                            text: qsTr("Duplicate…")
                            iconName: "copy"
                            onTriggered: page.askName(page.openFlowId, page.flow ? qsTr("%1 copy").arg(page.flow.name) : "", flowMoreButton, true)
                        }

                        ShellMenuItem {
                            objectName: "flowEditorReset"
                            visible: page.pluginId.length > 0
                            height: visible ? implicitHeight : 0
                            text: qsTr("Reset to the plugin's")
                            iconName: "rotate-ccw"
                            onTriggered: page.askDelete(page.flow, flowMoreButton, true)
                        }
                    }
                }

                ShellButton {
                    objectName: "flowCancelRun"
                    visible: page.running
                    text: qsTr("Cancel run")
                    onClicked: Shell.dispatch("flow.run.cancel", { flowId: page.openFlowId, runId: page.run.id })
                }

                ShellButton {
                    objectName: "flowRunNow"
                    primary: true
                    iconName: "play"
                    text: qsTr("Run now")
                    enabled: page.flow !== null && page.flow.held === null
                    onClicked: Shell.dispatch("flow.runNow", { flowId: page.openFlowId })
                }
            }

            // Why the flow is held, and what unblocks it: putting back the node an
            // override conflicts on, or showing the node a grant is missing for.
            RowLayout {
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                Layout.bottomMargin: Theme.space.xs
                visible: page.held !== null
                spacing: Theme.space.sm

                Label {
                    objectName: "flowHeld"
                    Layout.fillWidth: true
                    text: page.held ? page.held.reason : ""
                    color: page.warningColor
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.meta.size
                }

                ShellButton {
                    objectName: "flowHeldResetNode"
                    visible: page.held !== null && page.held.code === "overrideConflict" && page.heldNode !== null
                    subtle: true
                    iconName: "rotate-ccw"
                    text: page.heldNode ? qsTr("Reset %1").arg(page.heldNode.label || page.heldNode.id) : ""
                    Accessible.name: qsTr("Reset the node it names to the plugin's")
                    onClicked: Shell.dispatch("flow.node.reset", { flowId: page.openFlowId, nodeIds: [page.heldNodeId] })
                }

                ShellButton {
                    objectName: "flowHeldShowNode"
                    visible: page.held !== null && page.held.code === "awaitingGrant" && page.heldNode !== null
                    subtle: true
                    text: qsTr("Review")
                    Accessible.name: qsTr("Show the node waiting for a grant")
                    onClicked: editor.select([page.heldNodeId], false)
                }
            }

            // What the run waits for a person to approve or reject. The MC
            // answers once: deciding a proposal another client decided first
            // says so in a toast.
            Repeater {
                model: page.proposals

                RowLayout {
                    id: proposalRow

                    required property var modelData

                    Layout.fillWidth: true
                    Layout.leftMargin: Theme.space.md
                    Layout.rightMargin: Theme.space.md
                    Layout.bottomMargin: Theme.space.xs
                    spacing: Theme.space.sm

                    Label {
                        objectName: "flowProposal"
                        Layout.fillWidth: true
                        text: qsTr("Waiting for you: %1").arg(proposalRow.modelData.text)
                        color: page.foreground
                        wrapMode: Text.Wrap
                        maximumLineCount: 4
                        elide: Text.ElideRight
                        font.pixelSize: Theme.type.meta.size
                    }

                    ShellButton {
                        objectName: "flowProposalReject"
                        subtle: true
                        text: qsTr("Reject")
                        Accessible.name: qsTr("Reject the proposal")
                        onClicked: Shell.dispatch("flow.run.decide", { flowId: page.openFlowId, runId: page.run.id, nodeId: proposalRow.modelData.nodeId, decision: "rejected" })
                    }

                    ShellButton {
                        objectName: "flowProposalApprove"
                        primary: true
                        text: qsTr("Approve")
                        Accessible.name: qsTr("Approve the proposal")
                        onClicked: Shell.dispatch("flow.run.decide", { flowId: page.openFlowId, runId: page.run.id, nodeId: proposalRow.modelData.nodeId, decision: "approved" })
                    }
                }
            }

            // Why the flow's trigger cannot hear its source (GitHub not reached), while
            // nothing above says more.
            Label {
                objectName: "flowTriggerError"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                Layout.bottomMargin: Theme.space.xs
                visible: text.length > 0 && page.flow.held === null && !(page.model && page.model.error)
                text: page.flow && page.flow.triggerError ? page.flow.triggerError : ""
                color: page.warningColor
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                objectName: "flowError"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.md
                Layout.rightMargin: Theme.space.md
                Layout.bottomMargin: Theme.space.xs
                visible: text.length > 0 && page.flow !== null
                text: page.model ? page.model.error : ""
                color: page.errorColor
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 1
                visible: page.flow !== null
                color: page.borderColor
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 0

                // The open flow, or how to open one.
                Item {
                    Layout.fillWidth: true
                    Layout.fillHeight: true

                    NodeEditor {
                        id: editor

                        anchors.fill: parent
                        visible: page.openFlowId.length > 0
                        flowId: page.openFlowId
                        nodes: page.model ? page.model.nodes : []
                        edges: page.model ? page.model.edges : []
                        nodeTypes: page.model ? page.model.nodeTypes : []
                        run: page.run
                        replies: page.model ? page.model.replies : ({})
                        error: page.model ? page.model.error : ""
                        pluginId: page.pluginId
                        held: page.held
                        touchTargets: page.touch
                        pinchZoom: page.touch
                        longPressAddMenu: page.touch
                        tapToConnect: page.touch
                    }

                    ShellEmptyState {
                        anchors.centerIn: parent
                        width: Math.min(implicitWidth, parent.width - 2 * Theme.space.xl)
                        visible: page.openFlowId.length === 0
                        iconName: "git-fork"
                        title: qsTr("Open a flow")
                        description: qsTr("Pick a flow to edit its nodes, or make a new one.")
                        actionText: qsTr("New flow")
                        onActionTriggered: page.askName("", "", newButton)
                    }
                }

                Rectangle {
                    Layout.fillHeight: true
                    Layout.preferredWidth: 1
                    visible: inspector.visible
                    color: page.borderColor
                }

                NodeInspector {
                    id: inspector

                    Layout.fillHeight: true
                    Layout.preferredWidth: 300
                    visible: page.openFlowId.length > 0 && (!page.narrow || editor.selectedNode !== null)
                    flowId: page.openFlowId
                    node: editor.selectedNode
                    nodeTypes: page.model ? page.model.nodeTypes : []
                    run: page.run
                    value: page.model ? page.model.value : null
                    pluginId: page.pluginId
                    held: page.held
                    grants: page.model ? (page.model.grants ?? []) : []
                    onEdited: (node, changes) => editor.update(node, changes)
                }
            }

            Label {
                Layout.fillWidth: true
                Layout.preferredHeight: visible ? implicitHeight : 0
                visible: page.model !== null && page.model.loading === true
                horizontalAlignment: Text.AlignHCenter
                padding: Theme.space.xs
                text: qsTr("Loading the flow…")
                color: page.muted
                font.pixelSize: Theme.type.meta.size
            }
        }
    }

    ShellPopover {
        id: nameBox

        property string flowId: ""
        property bool copy: false

        objectName: "flowNameBox"
        y: parent ? parent.height + 4 : 0
        // Under the button that asked, kept inside the page: the editor's
        // More button sits at its right edge.
        x: {
            if (!parent || parent === page)
                return 0;
            const left = parent.mapToItem(page, 0, 0).x;
            return Math.max(-left, Math.min(0, page.width - left - width));
        }
        width: 280
        focus: true

        onOpened: {
            nameField.selectAll();
            nameField.forceActiveFocus();
        }

        function submit() {
            const name = nameField.text.trim();
            if (name.length === 0)
                return;
            const machine = page.onlineMachines[machineChoice.currentIndex];
            if (flowId.length === 0 && machineChoice.visible && machine)
                Shell.dispatch("flow.create", { name: name, environmentId: machine.id });
            else if (flowId.length === 0)
                Shell.dispatch("flow.create", { name: name });
            else if (copy)
                Shell.dispatch("flow.duplicate", { flowId: flowId, name: name });
            else
                Shell.dispatch("flow.rename", { flowId: flowId, name: name });
            close();
        }

        contentItem: ColumnLayout {
            spacing: Theme.space.sm

            Label {
                Layout.fillHeight: true
                text: nameBox.flowId.length === 0 ? qsTr("New flow") : nameBox.copy ? qsTr("Duplicate flow") : qsTr("Rename flow")
                color: page.foreground
                font.pixelSize: Theme.type.body.size
                font.weight: Font.DemiBold
            }

            ShellTextField {
                id: nameField

                objectName: "flowNameField"
                Layout.fillWidth: true
                placeholderText: qsTr("Name")
                Accessible.name: qsTr("Flow name")
                onAccepted: nameBox.submit()
            }

            // Which machine a new flow lives on, this one unless picked.
            ShellComboBox {
                id: machineChoice

                objectName: "flowMachineChoice"
                Layout.fillWidth: true
                visible: nameBox.flowId.length === 0 && page.onlineMachines.length > 1
                outline: true
                model: page.onlineMachines
                textRole: "label"
                Accessible.name: qsTr("Machine")
            }

            RowLayout {
                Layout.alignment: Qt.AlignRight

                ShellButton {
                    text: qsTr("Cancel")
                    subtle: true
                    onClicked: nameBox.close()
                }

                ShellButton {
                    objectName: "flowNameSave"
                    primary: true
                    enabled: nameField.text.trim().length > 0
                    text: nameBox.flowId.length === 0 ? qsTr("Create") : nameBox.copy ? qsTr("Duplicate") : qsTr("Rename")
                    onClicked: nameBox.submit()
                }
            }
        }
    }

    ShellPopover {
        id: deleteBox

        property var target: null
        property bool reset: false

        objectName: "flowDeleteBox"
        y: parent ? parent.height + 4 : 0
        x: parent ? parent.width - width : 0
        width: 280

        contentItem: ColumnLayout {
            spacing: Theme.space.sm

            Label {
                Layout.fillWidth: true
                Layout.fillHeight: true
                text: !deleteBox.target ? "" : deleteBox.reset ? qsTr("Reset %1 to the plugin's? Your changes and the nodes you added go.").arg(deleteBox.target.name) : qsTr("Delete %1? Its nodes and runs go with it.").arg(deleteBox.target.name)
                color: page.foreground
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.body.size
            }

            RowLayout {
                Layout.alignment: Qt.AlignRight

                ShellButton {
                    text: qsTr("Cancel")
                    subtle: true
                    onClicked: deleteBox.close()
                }

                ShellButton {
                    objectName: deleteBox.reset ? "flowResetConfirm" : "flowDeleteConfirm"
                    destructive: true
                    text: deleteBox.reset ? qsTr("Reset") : qsTr("Delete")
                    onClicked: {
                        Shell.dispatch(deleteBox.reset ? "flow.reset" : "flow.delete", { flowId: deleteBox.target.id });
                        deleteBox.close();
                    }
                }
            }
        }
    }
}
