import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Asks when snoozed threads should wake (Shell.state.customSnooze: {keys,
// date, time, error}, SidebarController): a date and time of day, or a
// duration from now. The shell checks the answer and says what is wrong
// with it in `error`.
Dialog {
    id: dialog

    // Under a finger its controls are a finger high.
    property bool touch: false
    readonly property var request: Shell.state.customSnooze ?? null
    property string mode: "date"

    function submit() {
        Shell.dispatch("snooze.custom.submit", {
            mode: dialog.mode,
            date: dateField.text.trim(),
            time: timeField.text.trim(),
            amount: amountField.text.trim(),
            unit: ["minutes", "hours", "days"][unitBox.currentIndex]
        });
    }

    objectName: "customSnoozeDialog"
    parent: Overlay.overlay
    modal: true
    anchors.centerIn: parent
    scale: Shell.state.layout?.zoom ?? 1
    transformOrigin: Item.TopLeft
    width: Math.min(380, (parent?.width ?? 412) / scale - 32)
    padding: 20
    closePolicy: Popup.CloseOnEscape
    title: qsTr("Custom snooze")
    onRequestChanged: {
        if (request === null) {
            close();
        } else if (!opened) {
            mode = "date";
            dateField.text = request.date;
            timeField.text = request.time;
            amountField.text = "2";
            unitBox.currentIndex = 1;
            open();
        }
    }
    onRejected: Shell.dispatch("snooze.custom.cancel", {})

    Overlay.modal: ShellScrim {}
    background: ShellPopoverSurface {}
    header: Label {
        text: dialog.title
        padding: 20
        bottomPadding: 4
        font.pixelSize: Theme.type.title.size
        font.weight: Font.DemiBold
        color: Theme.palette.color("text", "#e4e4e7")
    }
    contentItem: Item {
        implicitWidth: content.implicitWidth
        implicitHeight: content.implicitHeight

        ColumnLayout {
            id: content

            width: parent.width
            spacing: 12

            Label {
                Layout.fillWidth: true
                text: qsTr("Choose when snoozed threads return to your inbox.")
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.sm

                ShellButton {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    objectName: "customSnoozeDateMode"
                    Layout.fillWidth: true
                    text: qsTr("Date and time")
                    primary: dialog.mode === "date"
                    onClicked: dialog.mode = "date"
                }
                ShellButton {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    objectName: "customSnoozeDurationMode"
                    Layout.fillWidth: true
                    text: qsTr("Duration")
                    primary: dialog.mode === "duration"
                    onClicked: dialog.mode = "duration"
                }
            }

            RowLayout {
                Layout.fillWidth: true
                visible: dialog.mode === "date"
                spacing: 8

                ShellTextField {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    id: dateField

                    objectName: "customSnoozeDate"
                    Layout.fillWidth: true
                    placeholderText: qsTr("YYYY-MM-DD")
                    Accessible.name: qsTr("Date")
                    onAccepted: dialog.submit()
                }
                ShellTextField {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    id: timeField

                    objectName: "customSnoozeTime"
                    Layout.preferredWidth: 90
                    placeholderText: qsTr("HH:MM")
                    Accessible.name: qsTr("Time")
                    onAccepted: dialog.submit()
                }
            }

            RowLayout {
                Layout.fillWidth: true
                visible: dialog.mode === "duration"
                spacing: 8

                ShellTextField {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    id: amountField

                    objectName: "customSnoozeAmount"
                    Layout.fillWidth: true
                    inputMethodHints: Qt.ImhFormattedNumbersOnly
                    Accessible.name: qsTr("Amount")
                    onAccepted: dialog.submit()
                }
                ShellComboBox {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    id: unitBox

                    objectName: "customSnoozeUnit"
                    Layout.preferredWidth: 120
                    outline: true
                    model: [qsTr("Minutes"), qsTr("Hours"), qsTr("Days")]
                    Accessible.name: qsTr("Unit")
                }
            }

            Label {
                objectName: "customSnoozeError"
                Layout.fillWidth: true
                visible: text.length > 0
                text: dialog.request?.error ?? ""
                color: Theme.palette.color("errorForeground", "#ef4444")
                font.pixelSize: Theme.type.body.size
                wrapMode: Text.Wrap
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: 8
                spacing: 8

                Item {
                    Layout.fillWidth: true
                }
                ShellButton {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    text: qsTr("Cancel")
                    onClicked: dialog.reject()
                }
                ShellButton {
                    Layout.minimumHeight: dialog.touch ? 44 : 0
                    objectName: "customSnoozeAccept"
                    text: qsTr("Snooze")
                    primary: true
                    onClicked: dialog.submit()
                }
            }
        }
    }
}
