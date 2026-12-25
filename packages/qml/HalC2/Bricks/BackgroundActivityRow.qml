import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings → General's background activity (BackgroundActivityController's
// `backgroundActivity`): the profile the selected environments gate their
// background work by, and with Advanced the Git fetch interval and whether
// work pauses while the host is locked.
Item {
    id: row

    required property var spec
    readonly property var model: Shell.state.backgroundActivity ?? null
    readonly property var profiles: model?.profiles ?? []
    readonly property bool editable: Shell.state.settingsScope?.editable ?? false
    readonly property color foreground: Theme.palette.color("ink", "#e4e4e7")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")

    objectName: "settingsRow:" + spec.id
    Layout.fillWidth: true
    implicitWidth: contentCol.implicitWidth
    implicitHeight: contentCol.implicitHeight

    ColumnLayout {
        id: contentCol

        width: parent.width
        spacing: Theme.space.sm

        GridLayout {
            Layout.fillWidth: true
            columns: Pages.stacks(row.width, profile.implicitWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.md
            rowSpacing: Theme.space.xs

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                Label {
                    Layout.fillWidth: true
                    text: row.spec.title
                    color: row.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    wrapMode: Text.Wrap
                }

                Label {
                    Layout.fillWidth: true
                    text: row.spec.description
                    color: row.muted
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            ShellComboBox {
                id: profile
                objectName: "control"
                enabled: row.editable
                outline: true
                implicitWidth: 220
                model: row.profiles
                textRole: "label"
                currentIndex: row.model?.mixed ? -1 : row.profiles.findIndex(each => each.value === (row.model?.profile ?? "balanced"))
                displayText: row.model?.mixed ? qsTr("Mixed") : currentText
                Accessible.name: row.spec.title
                onActivated: index => Shell.dispatch("backgroundActivity.profile", { value: row.profiles[index].value })
            }
        }

        GridLayout {
            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.md
            visible: row.model?.advanced ?? false
            columns: Pages.stacks(row.width - Theme.space.md, fetchSeconds.implicitWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.md
            rowSpacing: Theme.space.xs

            Label {
                Layout.fillWidth: true
                text: qsTr("Git fetch interval, in seconds (0 never fetches in the background)")
                color: row.foreground
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }

            ShellSpinBox {
                id: fetchSeconds
                objectName: "fetchSeconds"
                enabled: row.editable
                from: 0
                to: 86400
                editable: true
                value: row.model?.fetchSeconds ?? 0
                Accessible.name: qsTr("Git fetch interval in seconds")
                onValueModified: Shell.dispatch("backgroundActivity.set", { fetchSeconds: value })
            }
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.md
            visible: row.model?.advanced ?? false
            spacing: Theme.space.md

            Label {
                Layout.fillWidth: true
                text: qsTr("Pause background work while the host is locked")
                color: row.foreground
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }

            ShellSwitch {
                objectName: "pauseWhenLocked"
                enabled: row.editable
                checked: row.model?.pauseWhenLocked ?? true
                Accessible.name: qsTr("Pause while the host is locked")
                onToggled: Shell.dispatch("backgroundActivity.set", { pauseWhenLocked: checked })
            }
        }
    }
}
