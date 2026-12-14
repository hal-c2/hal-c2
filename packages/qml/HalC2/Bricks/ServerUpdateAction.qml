import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// What can be done about one server behind this app (ServerUpdateController's
// `serverUpdates`): update it, have the desktop app that runs it update (the
// controller asks first), copy the command for a server started by hand, or,
// when only its own machine can update it or the session lacks update access,
// say so.
RowLayout {
    id: action

    required property string environmentId
    // The button's words for a server that updates from here.
    property string label: qsTr("Update")
    readonly property var machine: (Shell.state.serverUpdates?.machines ?? []).find(entry => entry.environmentId === environmentId) ?? null
    readonly property bool offered: machine !== null && machine.behind && machine.online
    readonly property string blockedReason: machine !== null ? (machine.blockedReason || "") : ""
    readonly property bool blocked: offered && blockedReason.length > 0 && machine.path !== "command" && machine.path !== "desktop-manual"

    objectName: "serverUpdateAction"
    visible: offered
    spacing: 0

    ShellButton {
        objectName: "serverUpdateButton"
        visible: action.offered && action.machine.path !== "desktop-manual"
        primary: action.offered && action.machine.path !== "command"
        enabled: action.offered && !action.machine.updating && !action.blocked
        text: !action.offered ? "" : action.machine.updating ? qsTr("Updating…") : action.machine.path === "command" ? qsTr("Copy update command") : action.label
        Accessible.name: action.offered ? (action.machine.path === "command" ? qsTr("Copy the command that updates %1").arg(action.machine.label) : qsTr("Update %1").arg(action.machine.label)) : ""
        onClicked: Shell.dispatch(action.machine.path === "command" ? "serverUpdates.copyCommand" : "serverUpdates.update", {
            environmentId: action.environmentId
        })
    }

    // One fill cell for whichever words apply; the two never show together
    // (`blocked` excludes "desktop-manual"). The reason sits beside the button,
    // so it keeps the row's old 8 px gap as its own margin.
    Item {
        Layout.fillWidth: true
        implicitWidth: manualLabel.visible ? manualLabel.implicitWidth : reasonLabel.visible ? reasonLabel.implicitWidth + 8 : 0
        implicitHeight: manualLabel.visible ? manualLabel.implicitHeight : reasonLabel.visible ? reasonLabel.implicitHeight : 0

        Label {
            id: manualLabel

            objectName: "serverUpdateManual"
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            visible: action.offered && action.machine.path === "desktop-manual"
            text: qsTr("Update the desktop app on that machine to update this server.")
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        Label {
            id: reasonLabel

            objectName: "serverUpdateReason"
            anchors.left: parent.left
            anchors.leftMargin: 8
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            visible: action.blocked
            text: action.blockedReason
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }
    }
}
