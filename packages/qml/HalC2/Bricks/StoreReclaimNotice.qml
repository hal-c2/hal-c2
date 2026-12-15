pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Storage settings' reclaim notice (StoreReclaim's `storeReclaim`): one
// explanation, then a row per machine whose store holds space it could give
// back, largest first. Each row copies that machine's doctor command, can be
// dismissed, and reclaims from here when its MC can restart itself.
ColumnLayout {
    id: notice

    readonly property var rows: Shell.state.storeReclaim?.rows ?? []
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    property string confirming: ""

    objectName: "storeReclaimNotice"
    Layout.fillWidth: true
    visible: rows.length > 0
    spacing: Theme.space.sm

    Label {
        Layout.fillWidth: true
        text: qsTr("These databases still hold space freed by history cleanup. Run the command on each machine to reclaim it, or reclaim it from here: the MC stops, rebuilds its database, and starts again.")
        color: Theme.palette.color("ink", "#e4e4e7")
        font.pixelSize: Theme.type.body.size
        wrapMode: Text.Wrap
    }

    Repeater {
        model: notice.rows

        delegate: ColumnLayout {
            id: row

            required property var modelData
            readonly property bool confirming: notice.confirming === modelData.environmentId

            objectName: "storeReclaimRow:" + modelData.environmentId
            Layout.fillWidth: true
            spacing: Theme.space.xs

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.sm

                Label {
                    Layout.fillWidth: true
                    text: qsTr("%1 on %2").arg(row.modelData.size).arg(row.modelData.label)
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    elide: Text.ElideRight
                }

                ShellButton {
                    objectName: "copy"
                    subtle: true
                    text: qsTr("Copy command")
                    Accessible.name: qsTr("Copy the doctor command for %1").arg(row.modelData.label)
                    onClicked: Shell.dispatch("storeReclaim.copy", { environmentId: row.modelData.environmentId })
                }

                ShellButton {
                    objectName: "reclaim"
                    visible: row.modelData.canReclaim
                    enabled: !row.modelData.busy
                    subtle: true
                    text: qsTr("Reclaim")
                    onClicked: notice.confirming = row.modelData.environmentId
                }

                ShellButton {
                    objectName: "dismiss"
                    subtle: true
                    text: qsTr("Dismiss")
                    Accessible.name: qsTr("Dismiss %1").arg(row.modelData.label)
                    onClicked: Shell.dispatch("storeReclaim.dismiss", { environmentId: row.modelData.environmentId })
                }
            }

            Label {
                Layout.fillWidth: true
                text: row.modelData.command
                color: notice.muted
                font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.WrapAnywhere
            }

            Label {
                objectName: "failure"
                Layout.fillWidth: true
                visible: row.modelData.failure !== ""
                text: row.modelData.failure
                color: Theme.palette.color("warningForeground", "#fbbf24")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            ColumnLayout {
                objectName: "confirm"
                Layout.fillWidth: true
                visible: row.confirming
                spacing: Theme.space.xs

                Label {
                    Layout.fillWidth: true
                    text: qsTr("Reclaim %1 on %2? Its MC stops, rebuilds its database, and starts again. It is offline for %3. Running agents stop when it restarts.")
                        .arg(row.modelData.size).arg(row.modelData.label).arg(row.modelData.offline)
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }

                RowLayout {
                    spacing: Theme.space.sm

                    ShellButton {
                        objectName: "confirmReclaim"
                        text: qsTr("Reclaim and restart")
                        onClicked: {
                            notice.confirming = "";
                            Shell.dispatch("storeReclaim.reclaim", { environmentId: row.modelData.environmentId });
                        }
                    }

                    ShellButton {
                        subtle: true
                        text: qsTr("Cancel")
                        onClicked: notice.confirming = ""
                    }
                }
            }
        }
    }
}
