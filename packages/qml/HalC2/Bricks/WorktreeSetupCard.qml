pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// How the open thread's new worktree is being prepared
// (Shell.state.worktreeSetup, WorktreeSetupController): one line saying where
// it stands, with the steps and why it failed behind "Details".
Rectangle {
    id: card

    readonly property var setup: Shell.state.worktreeSetup ?? null
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color accent: {
        if (setup === null) {
            return muted;
        }
        if (setup.phase === "failed") {
            return Theme.palette.color("errorForeground", "#ef4444");
        }
        return setup.label.endsWith("failed") ? Theme.palette.color("warningForeground", "#f59e0b") : muted;
    }

    objectName: "worktreeSetup"
    visible: setup !== null
    implicitHeight: visible ? column.implicitHeight + 16 : 0
    color: Qt.alpha(Theme.palette.color("surfaceOverlay", "#18181b"), 0.6)

    ColumnLayout {
        id: column

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 8
        anchors.leftMargin: 16
        anchors.rightMargin: 16
        spacing: Theme.space.sm

        RowLayout {
            Layout.fillWidth: true
            spacing: 8

            ShellIcon {
                name: "git-branch"
                size: 14
                color: card.accent
            }
            Label {
                objectName: "worktreeSetupLabel"
                Layout.fillWidth: true
                text: card.setup?.label ?? ""
                color: card.accent
                font.pixelSize: Theme.type.body.size
                font.weight: Font.Medium
                elide: Text.ElideRight
            }
            ShellButton {
                objectName: "worktreeSetupTrust"
                visible: Shell.state.workspace?.projectTrusted === false
                subtle: true
                text: qsTr("Trust project")
                onClicked: Shell.dispatch("workspace.trustProject", {})
            }
            ShellButton {
                objectName: "worktreeSetupCancel"
                visible: card.setup?.canCancel === true
                subtle: true
                text: qsTr("Cancel")
                onClicked: Shell.dispatch("worktreeSetup.cancel", {})
            }
            ShellButton {
                objectName: "worktreeSetupRetry"
                visible: card.setup?.canRetry === true
                subtle: true
                text: qsTr("Retry")
                onClicked: Shell.dispatch("worktreeSetup.retry", {})
            }
            ShellButton {
                objectName: "worktreeSetupDetails"
                subtle: true
                text: card.setup?.detailsOpen === true ? qsTr("Hide details") : qsTr("Details")
                onClicked: Shell.dispatch("worktreeSetup.details", {
                    open: card.setup?.detailsOpen !== true
                })
            }
        }

        // Where the worktree comes from and where it is.
        Label {
            objectName: "worktreeSetupPlace"
            Layout.fillWidth: true
            visible: card.setup?.detailsOpen === true && text.length > 0
            text: [(card.setup?.baseRef ?? "").length > 0 && (card.setup?.branch ?? "").length > 0 ? qsTr("%1 → %2").arg(card.setup.baseRef).arg(card.setup.branch) : card.setup?.branch ?? "", card.setup?.worktreePath ?? ""].filter(part => part.length > 0).join(" · ")
            color: card.muted
            font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
            font.pixelSize: Theme.type.caption.size
            elide: Text.ElideMiddle
        }

        Label {
            objectName: "worktreeSetupError"
            Layout.fillWidth: true
            visible: card.setup?.detailsOpen === true && text.length > 0
            text: card.setup?.error ?? ""
            color: Theme.palette.color("errorForeground", "#ef4444")
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        Repeater {
            model: card.setup?.detailsOpen === true ? card.setup.stages : []

            delegate: Item {
                id: stage

                required property var modelData

                Layout.fillWidth: true
                implicitWidth: stageCol.implicitWidth
                implicitHeight: stageCol.implicitHeight

                ColumnLayout {
                    id: stageCol

                    width: parent.width
                    spacing: 2

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: 8

                        Label {
                            Layout.fillWidth: true
                            text: stage.modelData.label
                            color: stage.modelData.status === "pending" || stage.modelData.status === "skipped" ? card.muted : card.foreground
                            font.pixelSize: Theme.type.meta.size
                            elide: Text.ElideRight
                        }
                        Label {
                            text: stage.modelData.detail.length > 0 ? stage.modelData.detail : stage.modelData.status
                            color: stage.modelData.status === "failed" ? Theme.palette.color("errorForeground", "#ef4444") : card.muted
                            font.pixelSize: Theme.type.meta.size
                        }
                    }
                    Label {
                        Layout.fillWidth: true
                        visible: stage.modelData.tail.length > 0
                        text: stage.modelData.tail.join("\n")
                        color: card.muted
                        font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                        font.pixelSize: Theme.type.caption.size
                        wrapMode: Text.WrapAnywhere
                    }
                }
            }
        }
    }
}
