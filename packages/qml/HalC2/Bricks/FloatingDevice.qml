import QtQuick
import HalC2.Shell

// A device floated over the chat (rightPanel.float): it keeps streaming and
// taking touches while the right panel shows something else, or is closed.
// The layout anchors it in a corner; dragging it frees it from there.
//
//   FloatingDevice { panelOpen: rightPanel.open; anchors.right: parent.right; anchors.bottom: parent.bottom }
Rectangle {
    id: floatingDevice

    // Whether the right panel is open: the device is then home in it.
    property bool panelOpen: false
    readonly property string tabId: Shell.state.panel?.floatingDevice ?? ""

    objectName: "floatingDevice"
    visible: tabId.length > 0 && !panelOpen
    width: 224
    height: 452
    anchors.rightMargin: 16
    anchors.bottomMargin: 16
    radius: Theme.radiusMd
    color: Theme.palette.color("surface", "#0f0f11")
    border.color: Theme.palette.color("border", "#27272a")
    z: 3

    DragHandler {
        target: floatingDevice
        xAxis.enabled: true
        yAxis.enabled: true
        onActiveChanged: {
            if (active) {
                floatingDevice.anchors.right = undefined;
                floatingDevice.anchors.bottom = undefined;
            }
        }
    }

    DevicePanel {
        anchors.fill: parent
        anchors.topMargin: 24
        source: Panel.device
        tabId: floatingDevice.tabId
    }

    Item {
        width: parent.width
        height: 24

        Text {
            anchors.left: parent.left
            anchors.leftMargin: 8
            anchors.verticalCenter: parent.verticalCenter
            text: qsTr("Device")
            color: Theme.palette.color("textMuted", "#8b8b93")
            font.pixelSize: Theme.type.caption.size
        }
        ShellButton {
            objectName: "floatingDeviceOpen"
            anchors.right: parent.right
            anchors.rightMargin: 4
            anchors.verticalCenter: parent.verticalCenter
            subtle: true
            iconName: "panel-right"
            Accessible.name: qsTr("Open in right panel")
            onClicked: Shell.dispatch("rightPanel.unfloat")
        }
    }
}
