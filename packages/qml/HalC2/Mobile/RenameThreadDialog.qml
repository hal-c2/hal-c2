import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Bricks
import HalC2.Shell

// Renames the open thread when the thread menu's Rename asks for it: the
// desktop layout's header edits its title in place on
// `workspace.renameRequestId`, and the phone layout asks in a dialog.
// Centred in its parent, so it stays clear of the keyboard when the parent does.
Dialog {
    id: dialog

    readonly property var workspace: Shell.state.workspace ?? null
    readonly property int request: workspace !== null ? (workspace.renameRequestId ?? 0) : 0
    // The request already answered; one made before this dialog was is old.
    // Set once rather than bound, so a new request is never already answered.
    // -1 until then: `request` gets its first value, and says it changed,
    // before the dialog is complete.
    property int handled: -1
    Component.onCompleted: handled = request
    // The thread being renamed: a snooze that lands while the dialog is up
    // opens the next thread under it.
    property string threadKey: ""

    onRequestChanged: {
        if (handled < 0 || request === handled)
            return;
        handled = request;
        if (request > 0 && workspace !== null && !workspace.isDraft) {
            threadKey = workspace.threadKey;
            field.text = workspace.threadTitle ?? "";
            open();
            field.selectAll();
            field.forceActiveFocus();
        }
    }

    objectName: "renameThreadDialog"
    modal: true
    anchors.centerIn: parent
    width: Math.min(parent.width - 32, 420)
    padding: 20
    title: qsTr("Rename thread")
    // An empty title goes too: the workspace refuses it and says why.
    onAccepted: Shell.dispatch("workspace.rename", { threadKey: threadKey, title: field.text.trim() })

    background: MobileSurface {}
    // The house scrim, not a plain rectangle: it is what tells the window a
    // popup holds its keys (ShellWindow.popupHoldsKeys), and so what keeps the
    // system's back from stepping out of the thread behind this dialog.
    Overlay.modal: ShellScrim {}
    header: Label {
        text: dialog.title
        padding: 20
        bottomPadding: 0
        font.pixelSize: Math.round(18 * Theme.fontScale)
        font.weight: Font.DemiBold
    }

    ColumnLayout {
        width: dialog.availableWidth
        spacing: 16

        MobileTextField {
            id: field

            objectName: "renameThreadTitle"
            Layout.fillWidth: true
            placeholderText: qsTr("Thread title")
            Accessible.name: qsTr("Thread title")
            onAccepted: dialog.accept()
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: 8

            Item {
                Layout.fillWidth: true
            }

            MobileButton {
                objectName: "renameThreadCancel"
                subtle: true
                text: qsTr("Cancel")
                onClicked: dialog.reject()
            }

            MobileButton {
                objectName: "renameThreadSave"
                primary: true
                text: qsTr("Rename")
                onClicked: dialog.accept()
            }
        }
    }
}
