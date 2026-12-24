pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Settings → Scheduled Tasks, natively: each environment's tasks in the
// settings scope, and the editor that creates and edits them
// (ScheduledTasksController's `scheduledTasks`).
SettingsPage {
    id: tasks

    readonly property var settings: Shell.state.scheduledTasks ?? null
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color danger: Theme.palette.color("errorForeground", "#ef4444")

    objectName: "scheduledTasksSettings"
    title: qsTr("Scheduled Tasks")

    // A task's text and its actions side by side; on a phone's width the
    // actions go under the text, which would be squeezed to a few letters.
    component Task: Item {
        id: task

        required property var modelData
        property string environmentId: ""
        readonly property var ids: ({ environmentId: environmentId, id: modelData.id })
        readonly property bool compact: width < 520

        objectName: "scheduledTask:" + modelData.id
        Layout.fillWidth: true
        implicitWidth: grid.implicitWidth
        implicitHeight: grid.implicitHeight

        GridLayout {
            id: grid

            anchors.fill: parent
            columns: task.compact ? 1 : 2
            columnSpacing: Theme.space.md
            rowSpacing: Theme.space.sm

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                RowLayout {
                    Layout.fillWidth: true
                    spacing: Theme.space.sm

                    Label {
                        Layout.fillWidth: true
                        text: task.modelData.title
                        color: Theme.palette.color("ink", "#e4e4e7")
                        font.pixelSize: Theme.type.body.size
                        font.weight: Font.Medium
                        elide: Text.ElideRight
                    }

                    Label {
                        objectName: "lastRun"
                        visible: text.length > 0
                        text: task.modelData.lastRun ?? ""
                        color: task.modelData.lastRunStatus === "failed" ? Theme.palette.color("errorForeground", "#ef4444") : Theme.palette.color("inkTertiary", "#a1a1aa")
                        font.pixelSize: Theme.type.caption.size
                        leftPadding: Theme.space.sm
                        rightPadding: Theme.space.sm
                        topPadding: Theme.space.xxs
                        bottomPadding: Theme.space.xxs
                        background: Rectangle {
                            radius: Theme.radiusSm
                            color: "transparent"
                            border.color: Theme.palette.color("border", "#27272a")
                        }
                    }
                }

                Label {
                    objectName: "promptPreview"
                    Layout.fillWidth: true
                    text: task.modelData.prompt
                    color: Theme.palette.color("inkTertiary", "#a1a1aa")
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                }

                Label {
                    objectName: "when"
                    Layout.fillWidth: true
                    text: task.modelData.schedule + " · " + task.modelData.when
                    wrapMode: Text.Wrap
                    color: Theme.palette.color("inkTertiary", "#a1a1aa")
                    font.pixelSize: Theme.type.meta.size
                }

                // A task that is on whose flow could not start says why until it starts.
                Label {
                    objectName: "triggerError"
                    Layout.fillWidth: true
                    visible: text.length > 0
                    text: task.modelData.enabled ? (task.modelData.triggerError ?? "") : ""
                    color: Theme.palette.color("errorForeground", "#ef4444")
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }

                Label {
                    objectName: "lastError"
                    Layout.fillWidth: true
                    visible: task.modelData.lastRunStatus === "failed"
                    text: qsTr("Last run failed: %1").arg(task.modelData.lastRunError || qsTr("unknown error"))
                    color: Theme.palette.color("errorForeground", "#ef4444")
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            RowLayout {
                Layout.alignment: Qt.AlignLeft | Qt.AlignVCenter
                spacing: Theme.space.md

                ShellSwitch {
                    objectName: "enabled"
                    enabled: !task.modelData.busy
                    checked: task.modelData.enabled
                    Accessible.name: qsTr("Run %1 on its schedule").arg(task.modelData.title)
                    onToggled: Shell.dispatch("scheduledTasks.enable", Object.assign({ enabled: checked }, task.ids))
                }

                ShellButton {
                    objectName: "run"
                    subtle: true
                    enabled: !task.modelData.busy && task.modelData.lastRunStatus !== "running"
                    text: task.modelData.lastRunStatus === "running" ? qsTr("Running") : qsTr("Run now")
                    onClicked: Shell.dispatch("scheduledTasks.run", task.ids)
                }

                ShellButton {
                    objectName: "edit"
                    subtle: true
                    text: qsTr("Edit")
                    onClicked: Shell.dispatch("scheduledTasks.edit", task.ids)
                }

                ShellButton {
                    objectName: "delete"
                    subtle: true
                    enabled: !task.modelData.busy
                    text: qsTr("Delete")
                    tint: Theme.palette.color("errorForeground", "#ef4444")
                    onClicked: Shell.dispatch("scheduledTasks.delete", task.ids)
                }
            }
        }
    }

    SettingsScopeSentence {}

    RowLayout {
        Layout.fillWidth: true

        Label {
            Layout.fillWidth: true
            text: qsTr("Prompts sent to a project on a timer. The environment runs them while no client is open.")
            color: tasks.muted
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        ShellButton {
            objectName: "newTask"
            primary: true
            enabled: tasks.settings?.canCreate ?? false
            disabledReason: qsTr("No connected environment can take a new task")
            text: qsTr("New task")
            onClicked: Shell.dispatch("scheduledTasks.new")
        }
    }

    Repeater {
        model: tasks.settings?.environments ?? []

        delegate: Item {
            id: environment

            required property var modelData

            objectName: "scheduledTasksEnvironment:" + modelData.id
            Layout.fillWidth: true
            implicitWidth: parts.implicitWidth
            implicitHeight: parts.implicitHeight

            ColumnLayout {
                id: parts

                width: parent.width
                spacing: Theme.space.sm

                Label {
                    visible: environment.modelData.heading
                    text: environment.modelData.label
                    color: tasks.muted
                    font.pixelSize: Theme.type.meta.size
                    font.weight: Font.DemiBold
                }

                RowLayout {
                    objectName: "notice"
                    Layout.fillWidth: true
                    visible: environment.modelData.status !== "ready" || environment.modelData.linkMissing
                             || environment.modelData.tasks.length === 0
                    spacing: Theme.space.md

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: Theme.space.xxs

                        Label {
                            Layout.fillWidth: true
                            text: {
                                switch (environment.modelData.status) {
                                case "disconnected": return qsTr("Environment disconnected");
                                case "error": return qsTr("Could not load scheduled tasks");
                                case "loading": return qsTr("Loading scheduled tasks…");
                                }
                                return environment.modelData.linkMissing ? qsTr("Task unavailable") : qsTr("No scheduled tasks");
                            }
                            color: tasks.foreground
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.Medium
                            wrapMode: Text.Wrap
                        }

                        Label {
                            Layout.fillWidth: true
                            visible: text.length > 0
                            text: {
                                if (environment.modelData.status !== "ready") return environment.modelData.message ?? "";
                                return environment.modelData.linkMissing
                                    ? qsTr("This task no longer exists or is outside the selected project scope.")
                                    : qsTr("No tasks match this environment and project selection.");
                            }
                            color: tasks.muted
                            font.pixelSize: Theme.type.meta.size
                            wrapMode: Text.Wrap
                        }
                    }

                    ShellButton {
                        objectName: "reconnect"
                        visible: environment.modelData.status === "disconnected"
                        text: qsTr("Reconnect")
                        onClicked: Shell.dispatch("connections.open")
                    }
                }

                Repeater {
                    model: environment.modelData.tasks

                    delegate: Task {
                        environmentId: environment.modelData.id
                    }
                }
            }
        }
    }

    ScheduledTaskEditor {}
}
