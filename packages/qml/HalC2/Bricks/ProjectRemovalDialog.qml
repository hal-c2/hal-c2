import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Asks before a project is removed. The shell publishes the question under
// Shell.state.projectRemoval ({projectKey, title, kind, count, workspaceRoot,
// environment, threadCount}) after a `project.remove` or a removal in
// Settings → Project, and closes it when the removal lands, fails, is
// cancelled or the project goes away.
Dialog {
    id: dialog

    readonly property var removal: Shell.state.projectRemoval ?? null

    // Buttons sized for a finger.
    property bool touch: false

    // A popup closes itself on Escape only; a phone's Back says no to this one.
    Shortcut {
        sequences: ["Back"]
        enabled: dialog.opened
        onActivated: dialog.reject()
    }

    objectName: "projectRemovalDialog"
    parent: Overlay.overlay
    modal: true
    anchors.centerIn: parent
    scale: Shell.state.layout?.zoom ?? 1
    transformOrigin: Item.TopLeft
    width: Math.min(480, (parent?.width ?? 512) / scale - 32)
    padding: 20
    closePolicy: Popup.CloseOnEscape
    readonly property bool checkout: removal?.kind === "checkout"

    title: (checkout ? qsTr("Remove checkout \"%1\"?") : qsTr("Remove project \"%1\"?")).arg(removal?.title ?? "")
    onRemovalChanged: removal !== null ? open() : close()
    onRejected: Shell.dispatch("project.remove.cancel")

    SystemBack {
        active: dialog.opened
        onInvoked: dialog.reject()
    }

    Overlay.modal: ShellScrim {
        answersBack: true
    }
    background: ShellPopoverSurface {}
    header: Label {
        text: dialog.title
        padding: 20
        bottomPadding: 4
        font.pixelSize: Theme.type.title.size
        font.weight: Font.DemiBold
        color: Theme.palette.color("text", "#e4e4e7")
        elide: Text.ElideRight
    }
    contentItem: Item {
        implicitWidth: content.implicitWidth
        implicitHeight: content.implicitHeight

        ColumnLayout {
            id: content

            width: parent.width
            spacing: 12
            Label {
                objectName: "projectRemovalThreads"
                Layout.fillWidth: true
                text: {
                    const count = dialog.removal?.threadCount ?? 0;
                    if (count === 0)
                        return qsTr("It has no threads.");
                    if (count === 1)
                        return qsTr("Its %n thread and its conversation history will be cleared permanently.", "", count);
                    return qsTr("Its %n threads and their conversation history will be cleared permanently.", "", count);
                }
                color: Theme.palette.color("text", "#e4e4e7")
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }
            Label {
                objectName: "projectRemovalEntries"
                Layout.fillWidth: true
                visible: (dialog.removal?.count ?? 1) > 1
                text: qsTr("This removes %1 grouped project entries.").arg(dialog.removal?.count ?? 1)
                color: Theme.palette.color("text", "#e4e4e7")
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }
            Label {
                Layout.fillWidth: true
                text: qsTr("The files on disk are kept.")
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }
            Label {
                objectName: "projectRemovalEnvironment"
                Layout.fillWidth: true
                visible: text.length > 0
                text: (dialog.removal?.environment ?? "") !== "" ? qsTr("Environment: %1").arg(dialog.removal.environment) : ""
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }
            Label {
                Layout.fillWidth: true
                visible: text.length > 0
                text: dialog.removal?.workspaceRoot ?? ""
                font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                font.pixelSize: Theme.type.caption.size
                color: Theme.palette.color("textMuted", "#a1a1aa")
                wrapMode: Text.WrapAnywhere
            }
            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: 8
                spacing: 8
                Item { Layout.fillWidth: true }
                ShellButton {
                    objectName: "projectRemovalCancel"
                    implicitHeight: dialog.touch ? Math.max(44, Theme.control.md) : Theme.control.md
                    text: qsTr("Cancel")
                    onClicked: dialog.reject()
                }
                ShellButton {
                    objectName: "projectRemovalConfirm"
                    implicitHeight: dialog.touch ? Math.max(44, Theme.control.md) : Theme.control.md
                    text: dialog.checkout ? qsTr("Remove checkout") : qsTr("Remove project")
                    tint: Theme.palette.color("errorForeground", "#ef4444")
                    onClicked: Shell.dispatch("project.remove.confirm")
                }
            }
        }
    }
}
