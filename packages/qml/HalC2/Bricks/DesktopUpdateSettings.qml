import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings → General's version of the desktop app and its updates
// (DesktopUpdateController's `desktopUpdate`): where the update stands, a
// check, and the switch between the Stable and Nightly tracks, which this
// device keeps. Hidden where the app cannot update itself at all.
Item {
    id: updates

    readonly property var update: Shell.state.desktopUpdate ?? null
    readonly property color foreground: Theme.palette.color("ink", "#e4e4e7")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color warning: Theme.palette.color("warning", "#fbbf24")

    objectName: "desktopUpdateSettings"
    Layout.fillWidth: true
    visible: update !== null && update.shown === true
    implicitWidth: content.implicitWidth
    implicitHeight: content.implicitHeight

    ColumnLayout {
        id: content

        width: parent.width
        spacing: Theme.space.sm

        GridLayout {
            Layout.fillWidth: true
            columns: Pages.stacks(updates.width, check.implicitWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.md
            rowSpacing: Theme.space.sm

            Item {
                Layout.fillWidth: true
                implicitWidth: versionCol.implicitWidth
                implicitHeight: versionCol.implicitHeight

                ColumnLayout {
                    id: versionCol

                    width: parent.width
                    spacing: Theme.space.xxs

                    Label {
                        Layout.fillWidth: true
                        text: qsTr("Version %1").arg(updates.update?.currentVersion ?? "")
                        color: updates.foreground
                        font.pixelSize: Theme.type.body.size
                        font.weight: Font.Medium
                        wrapMode: Text.Wrap
                    }

                    Label {
                        objectName: "desktopUpdateStatus"
                        Layout.fillWidth: true
                        text: updates.update?.state?.message || (updates.update?.label ?? "")
                        color: updates.muted
                        font.pixelSize: Theme.type.meta.size
                        wrapMode: Text.Wrap
                    }
                }
            }

            ShellButton {
                id: check
                objectName: "desktopUpdateCheck"
                text: qsTr("Check for Updates")
                enabled: updates.update?.canCheck === true && updates.update?.state?.enabled === true
                onClicked: Shell.dispatch("desktopUpdate.check")
            }
        }

        ShellSwitch {
            objectName: "desktopUpdateNightly"
            text: qsTr("Nightly builds")
            checked: updates.update?.track === "Nightly"
            enabled: updates.update?.canChangeTrack === true
            onToggled: Shell.dispatch("desktopUpdate.setTrack", {
                channel: checked ? "nightly" : "latest"
            })
        }

        Label {
            objectName: "desktopUpdateWarning"
            Layout.fillWidth: true
            visible: (updates.update?.warning ?? null) !== null
            text: updates.update?.warning ? updates.update.warning.title + ". " + updates.update.warning.description : ""
            color: updates.warning
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }
    }
}
