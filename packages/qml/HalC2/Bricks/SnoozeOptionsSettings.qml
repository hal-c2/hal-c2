pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Settings → Snooze options (the shell's `snoozeOptions`): the snooze choices
// every client of the environment offers, each changed or removed in place,
// one more added (refused once there are `max`, before anything is asked),
// and the five defaults back with a reset.
SettingsPage {
    id: page

    readonly property var model: Shell.state.snoozeOptions ?? null
    readonly property var options: model?.options ?? []
    readonly property int editing: model?.editing ?? -1
    readonly property bool adding: model?.adding ?? false
    readonly property bool ready: model?.ready ?? false
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    // What is typed into the open question. It lives here, not in the row:
    // the rows are made again whenever the list changes, as it does when
    // another device saves, and a half-typed option must survive that.
    property string draft: ""

    onEditingChanged: draft = options[editing]?.label ?? ""
    onAddingChanged: if (adding) draft = ""

    objectName: "snoozeOptionsSettings"
    title: qsTr("Snooze options")

    // The question an option is written into, for a new one or a changed one.
    component Question: RowLayout {
        Layout.fillWidth: true
        spacing: Theme.space.sm

        ShellTextField {
            id: field

            objectName: "snoozeOptionText"
            Layout.fillWidth: true
            placeholderText: qsTr("In 2 hours, Tomorrow at 21:00")
            Accessible.name: qsTr("Snooze option")
            Component.onCompleted: {
                text = page.draft;
                forceActiveFocus();
            }
            onTextEdited: page.draft = text
            onAccepted: Shell.dispatch("snoozeOptions.submit", { text: field.text })
            Keys.onEscapePressed: event => {
                Shell.dispatch("snoozeOptions.cancel");
                event.accepted = true;
            }
        }

        ShellButton {
            objectName: "snoozeOptionSave"
            enabled: field.text.trim().length > 0
            text: qsTr("Save")
            onClicked: Shell.dispatch("snoozeOptions.submit", { text: field.text })
        }

        ShellButton {
            objectName: "snoozeOptionCancel"
            subtle: true
            text: qsTr("Cancel")
            onClicked: Shell.dispatch("snoozeOptions.cancel")
        }
    }

    ColumnLayout {
        Layout.fillWidth: true
        spacing: Theme.space.sm

        Label {
            Layout.fillWidth: true
            Layout.topMargin: Theme.space.md
            text: qsTr("The choices a thread can be snoozed until, on every device. Each is a span from now or a day and time; one named for today is hidden within an hour of it.")
            color: page.muted
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        Repeater {
            model: page.options

            delegate: Loader {
                id: row

                required property var modelData
                required property int index

                Layout.fillWidth: true
                sourceComponent: page.editing === row.index ? editRow : showRow

                Component {
                    id: editRow

                    Question {}
                }

                Component {
                    id: showRow

                    RowLayout {
                        objectName: "snoozeOption:" + row.index
                        spacing: Theme.space.sm

                        Label {
                            Layout.fillWidth: true
                            text: row.modelData.label
                            color: page.foreground
                            font.pixelSize: Theme.type.body.size
                            elide: Text.ElideRight
                        }

                        ShellButton {
                            objectName: "edit"
                            subtle: true
                            enabled: page.ready
                            text: qsTr("Change")
                            Accessible.name: qsTr("Change %1").arg(row.modelData.label)
                            onClicked: Shell.dispatch("snoozeOptions.edit", { index: row.index })
                        }

                        ShellButton {
                            objectName: "remove"
                            subtle: true
                            enabled: page.ready
                            text: qsTr("Remove")
                            Accessible.name: qsTr("Remove %1").arg(row.modelData.label)
                            onClicked: Shell.dispatch("snoozeOptions.remove", { index: row.index })
                        }
                    }
                }
            }
        }

        Label {
            objectName: "noSnoozeOptions"
            Layout.fillWidth: true
            visible: page.ready && page.options.length === 0
            text: qsTr("No snooze options. Threads can still be snoozed to a time of your choosing.")
            color: page.muted
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        Loader {
            Layout.fillWidth: true
            active: page.adding
            visible: active
            sourceComponent: Question {}
        }

        Label {
            objectName: "snoozeOptionsStatus"
            Layout.fillWidth: true
            visible: text.length > 0
            text: page.model?.status ?? ""
            color: page.model?.error ? Theme.palette.color("errorForeground", "#f87171") : page.muted
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.topMargin: Theme.space.sm
            spacing: Theme.space.sm

            ShellButton {
                objectName: "addSnoozeOption"
                visible: !page.adding
                enabled: page.ready
                text: qsTr("Add option")
                onClicked: Shell.dispatch("snoozeOptions.add")
            }

            ShellButton {
                objectName: "resetSnoozeOptions"
                visible: page.model?.custom ?? false
                enabled: page.ready
                subtle: true
                text: qsTr("Reset to defaults")
                onClicked: Shell.dispatch("snoozeOptions.reset")
            }

            Item { Layout.fillWidth: true }

            Label {
                text: qsTr("%1 of %2").arg(page.options.length).arg(page.model?.max ?? 8)
                color: page.muted
                font.pixelSize: Theme.type.meta.size
            }
        }
    }
}
