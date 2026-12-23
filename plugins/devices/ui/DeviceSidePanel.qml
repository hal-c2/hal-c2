pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Devices plugin's part in the shell's `thread.sidePanel` slot: the
// simulators and emulators on the thread's environment, with the ones this
// thread has open marked. Opening one records it in the thread, and the
// shell's native Device tab shows its live screen; this part is the picker
// and the hub's state, not the video surface.
//
// It asks its MC part once when shown and again on Refresh or after an
// open/close; it never polls.
Item {
    id: part

    property var plugin
    property var slotData: ({})
    property var state: null
    property string refusal: ""
    property bool busy: false

    readonly property string threadId: slotData?.threadId ?? ""
    readonly property var devices: state?.devices ?? []
    readonly property var sessions: state?.sessions ?? []
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color errorColor: Theme.palette.color("error", "#ef4444")

    implicitHeight: column.implicitHeight

    function openInThread(device) {
        for (const session of part.sessions)
            if (session.threadId === part.threadId && session.deviceId === device.id && session.hostId === device.hostId)
                return true;
        return false;
    }

    function ask(method, input) {
        part.busy = true;
        part.plugin.call(method, input, (result, error) => {
            part.busy = false;
            if (error) {
                part.refusal = String(error);
                return;
            }
            part.refusal = "";
            if (result && result.devices !== undefined)
                part.state = result;
            else if (method !== "state")
                part.ask("state", {});
        });
    }

    Component.onCompleted: if (part.plugin)
        part.ask("state", {})

    ColumnLayout {
        id: column

        anchors.left: parent.left
        anchors.right: parent.right
        spacing: Theme.space.sm

        RowLayout {
            Layout.fillWidth: true

            Text {
                text: qsTr("Devices")
                color: part.foreground
                font.pixelSize: Theme.type.body.size
                Layout.fillWidth: true
            }

            StatusIcon {
                visible: part.busy
                name: "circle-dashed"
                motion: "spin"
                size: Theme.icon.sm
                color: part.muted
            }

            ShellButton {
                subtle: true
                iconName: "refresh-cw"
                text: qsTr("Refresh")
                enabled: !part.busy
                onClicked: part.ask("list", {})
            }
        }

        Text {
            visible: part.state !== null && part.state.hostStatus === "disabled"
            text: qsTr("The device hub is off. Turn it on in this plugin's settings.")
            color: part.muted
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }

        Text {
            visible: part.refusal.length > 0
            text: part.refusal
            color: part.errorColor
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }

        Repeater {
            model: part.devices

            delegate: RowLayout {
                id: row

                required property var modelData
                readonly property bool open: part.openInThread(modelData)

                Layout.fillWidth: true

                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0

                    Text {
                        text: row.modelData.name
                        color: part.foreground
                        font.pixelSize: Theme.type.body.size
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                    }

                    Text {
                        text: (row.modelData.platform === "ios" ? qsTr("iOS") : qsTr("Android")) + " · " + row.modelData.version + (row.modelData.booted ? "" : " · " + qsTr("off"))
                        color: part.muted
                        font.pixelSize: Theme.type.meta.size
                        elide: Text.ElideRight
                        Layout.fillWidth: true
                    }
                }

                ShellButton {
                    subtle: row.open
                    text: row.open ? qsTr("Close") : qsTr("Open")
                    enabled: !part.busy && part.threadId.length > 0
                    onClicked: {
                        if (row.open)
                            part.ask("close", {
                                "threadId": part.threadId,
                                "hostId": row.modelData.hostId,
                                "deviceId": row.modelData.id
                            });
                        else
                            part.ask("open", {
                                "threadId": part.threadId,
                                "hostId": row.modelData.hostId,
                                "deviceId": row.modelData.id,
                                "platform": row.modelData.platform
                            });
                    }
                }
            }
        }

        Text {
            visible: part.state !== null && part.devices.length === 0 && part.state.hostStatus !== "disabled"
            text: qsTr("No simulators or emulators on this machine.")
            color: part.muted
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }
    }
}
