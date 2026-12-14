import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Asks before the conversation rewinds to one of the user's messages
// (Shell.state.rewind, RewindController): the files can go back with it or
// stay as they are.
Dialog {
    id: dialog

    readonly property var question: Shell.state.rewind ?? null

    objectName: "editFromHereDialog"
    parent: Overlay.overlay
    modal: true
    anchors.centerIn: parent
    scale: Shell.state.layout?.zoom ?? 1
    transformOrigin: Item.TopLeft
    width: Math.min(460, (parent?.width ?? 492) / scale - 32)
    padding: 20
    closePolicy: Popup.CloseOnEscape
    onQuestionChanged: question !== null ? open() : close()
    onRejected: Shell.dispatch("rewind.cancel", {})

    Overlay.modal: ShellScrim {}
    background: ShellPopoverSurface {}
    contentItem: Item {
        implicitWidth: content.implicitWidth
        implicitHeight: content.implicitHeight

        ColumnLayout {
            id: content

            width: parent.width
            spacing: 12

            Label {
                Layout.fillWidth: true
                text: qsTr("Edit from here?")
                color: Theme.palette.color("text", "#e4e4e7")
                font.pixelSize: Theme.type.title.size
                font.weight: Font.DemiBold
                wrapMode: Text.Wrap
            }
            Label {
                Layout.fillWidth: true
                text: qsTr("Rewind chat to before this message. Your prompt and attachments return to the composer.")
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }
            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: Theme.space.sm
                spacing: 8

                ShellButton {
                    objectName: "editFromHereCancel"
                    text: qsTr("Cancel")
                    onClicked: dialog.reject()
                }
                Item {
                    Layout.fillWidth: true
                }
                ShellButton {
                    objectName: "editFromHereRevertFiles"
                    text: qsTr("Revert files too")
                    tint: Theme.palette.color("errorForeground", "#ef4444")
                    onClicked: Shell.dispatch("rewind.confirm", {
                        restoreFiles: true
                    })
                }
                ShellButton {
                    objectName: "editFromHereKeepFiles"
                    primary: true
                    text: qsTr("Revert and keep changes")
                    onClicked: Shell.dispatch("rewind.confirm", {
                        restoreFiles: false
                    })
                }
            }
        }
    }
}
