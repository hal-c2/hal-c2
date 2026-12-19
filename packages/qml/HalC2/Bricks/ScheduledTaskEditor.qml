pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/scheduledTasks.js" as Tasks

// Creates or edits a scheduled task (`scheduledTasks.editor`). The draft is
// the dialog's own until saved; the controller checks it and says what is
// missing.
Dialog {
    id: dialog

    readonly property var editor: Shell.state.scheduledTasks?.editor ?? null
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property var weekdayNames: [qsTr("Sun"), qsTr("Mon"), qsTr("Tue"), qsTr("Wed"), qsTr("Thu"), qsTr("Fri"), qsTr("Sat")]
    readonly property var scheduleModes: ["fixed", "interval", "once"]
    readonly property var workspaceModes: ["worktree", "root", "existing_worktree"]
    property var draft: ({})
    property int seq: -1

    function set(key, value) {
        const next = Object.assign({}, draft);
        next[key] = value;
        draft = next;
    }

    function toggleDay(day) {
        set("weekdays", Tasks.toggleDay(draft.weekdays, day));
    }

    // The project's branches matching what is typed as the base branch.
    function listBranches() {
        Shell.dispatch("scheduledTasks.branches", { projectId: draft.projectId ?? "", query: draft.baseRef ?? "" });
    }

    objectName: "scheduledTaskEditor"
    parent: Overlay.overlay
    modal: true
    anchors.centerIn: parent
    scale: Shell.state.layout?.zoom ?? 1
    transformOrigin: Item.TopLeft
    width: Math.min(560, (parent?.width ?? 592) / scale - 32)
    height: Math.min(implicitHeight, (parent?.height ?? 700) / scale - 32)
    padding: 20
    closePolicy: Popup.CloseOnEscape
    title: editor?.editing ? qsTr("Edit scheduled task") : qsTr("New scheduled task")
    // Each editor opened (another task, or another environment) starts from its draft.
    onEditorChanged: {
        if (editor === null) {
            close();
            return;
        }
        if (editor.seq !== seq) {
            seq = editor.seq;
            draft = Object.assign({}, editor.draft);
        }
        open();
    }
    onRejected: Shell.dispatch("scheduledTasks.close")

    Overlay.modal: ShellScrim {}
    background: ShellPopoverSurface {}
    header: Label {
        text: dialog.title
        padding: 20
        bottomPadding: 4
        font.pixelSize: Theme.type.title.size
        font.weight: Font.DemiBold
        color: dialog.foreground
    }

    component Caption: Label {
        color: Theme.palette.color("textMuted", "#a1a1aa")
        font.pixelSize: Theme.type.meta.size
    }

    contentItem: Flickable {
        implicitHeight: form.implicitHeight
        contentHeight: form.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        ScrollBar.vertical: ScrollBar {
            Accessible.name: qsTr("Scroll task form")
        }

        ColumnLayout {
            id: form

            width: parent.width
            spacing: 8

            Label {
                objectName: "disconnected"
                Layout.fillWidth: true
                visible: dialog.editor !== null && !dialog.editor.connected
                text: qsTr("Reconnect this environment before saving.")
                color: Theme.palette.color("warningForeground", "#fbbf24")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            Label {
                objectName: "missing"
                Layout.fillWidth: true
                visible: text.length > 0
                text: dialog.editor?.error ? dialog.editor.error
                    : dialog.editor?.missing ? qsTr("This scheduled task no longer exists.") : ""
                color: Theme.palette.color("errorForeground", "#ef4444")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            Caption {
                visible: !(dialog.editor?.editing ?? true) && (dialog.editor?.environments ?? []).length > 1
                text: qsTr("Environment")
            }
            ShellComboBox {
                objectName: "environment"
                Layout.fillWidth: true
                outline: true
                visible: !(dialog.editor?.editing ?? true) && (dialog.editor?.environments ?? []).length > 1
                model: (dialog.editor?.environments ?? []).map(environment => environment.label)
                currentIndex: (dialog.editor?.environments ?? []).findIndex(environment => environment.id === dialog.editor.environmentId)
                onActivated: index => Shell.dispatch("scheduledTasks.editorEnvironment", { id: dialog.editor.environments[index].id })
            }

            Caption { text: qsTr("Title") }
            ShellTextField {
                objectName: "title"
                Layout.fillWidth: true
                text: dialog.draft.title ?? ""
                placeholderText: qsTr("Check Sentry")
                onTextEdited: dialog.set("title", text)
            }

            Caption { text: qsTr("Prompt") }
            ShellTextArea {
                objectName: "prompt"
                Layout.fillWidth: true
                Layout.minimumHeight: 96
                text: dialog.draft.prompt ?? ""
                placeholderText: qsTr("What should the agent do each run?")
                onTextChanged: if (text !== (dialog.draft.prompt ?? "")) dialog.set("prompt", text)
            }

            Caption { text: qsTr("Project") }
            ShellComboBox {
                objectName: "project"
                Layout.fillWidth: true
                outline: true
                model: (dialog.editor?.projects ?? []).map(project => project.title)
                currentIndex: (dialog.editor?.projects ?? []).findIndex(project => project.id === dialog.draft.projectId)
                onActivated: index => dialog.set("projectId", dialog.editor.projects[index].id)
            }

            Caption { text: qsTr("Model") }
            ShellComboBox {
                objectName: "model"
                Layout.fillWidth: true
                outline: true
                model: (dialog.editor?.models ?? []).map(model => model.label)
                currentIndex: (dialog.editor?.models ?? []).findIndex(model => model.key === dialog.draft.modelKey)
                onActivated: index => dialog.set("modelKey", dialog.editor.models[index].key)
            }

            Caption { text: qsTr("Schedule") }
            Caption {
                objectName: "keptSchedule"
                Layout.fillWidth: true
                visible: dialog.draft.scheduleMode === "kept"
                text: qsTr("%1. This app cannot change this trigger yet; saving keeps it.").arg(dialog.editor?.scheduleLabel ?? "")
                wrapMode: Text.Wrap
            }
            // A saved webhook task's URL, read by this editor alone.
            ColumnLayout {
                objectName: "webhook"
                Layout.fillWidth: true
                visible: dialog.editor?.webhook != null
                spacing: Theme.space.xs

                Label {
                    objectName: "webhookUrl"
                    Layout.fillWidth: true
                    visible: text.length > 0
                    text: dialog.editor?.webhook?.url ?? ""
                    wrapMode: Text.WrapAnywhere
                    color: dialog.foreground
                    font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                    font.pixelSize: Theme.type.meta.size
                }
                Caption {
                    objectName: "webhookNote"
                    Layout.fillWidth: true
                    visible: text.length > 0
                    text: dialog.editor?.webhook?.note ?? ""
                    wrapMode: Text.Wrap
                }
                RowLayout {
                    visible: (dialog.editor?.webhook?.url ?? "").length > 0
                    spacing: Theme.space.sm

                    ShellButton {
                        objectName: "copyWebhookUrl"
                        // Not after a failed refresh: the URL may no longer work.
                        visible: dialog.editor?.webhook?.copyable ?? false
                        text: qsTr("Copy URL")
                        onClicked: Shell.dispatch("scheduledTasks.copyWebhookUrl", {})
                    }
                    ShellButton {
                        objectName: "rotateWebhookUrl"
                        enabled: !(dialog.editor?.webhook?.rotating ?? false)
                        text: qsTr("Rotate URL")
                        onClicked: Shell.dispatch("scheduledTasks.rotateWebhookUrl", {})
                    }
                }
            }
            RowLayout {
                visible: dialog.draft.scheduleMode !== "kept"
                spacing: 8

                ShellComboBox {
                    objectName: "scheduleMode"
                    outline: true
                    implicitWidth: 150
                    model: [qsTr("At a time of day"), qsTr("Every few minutes"), qsTr("Once")]
                    currentIndex: Math.max(0, dialog.scheduleModes.indexOf(dialog.draft.scheduleMode))
                    onActivated: index => dialog.set("scheduleMode", dialog.scheduleModes[index])
                }

                ShellTextField {
                    objectName: "timeOfDay"
                    visible: dialog.draft.scheduleMode === "fixed"
                    implicitWidth: 80
                    text: dialog.draft.timeOfDay ?? "09:00"
                    inputMask: "99:99"
                    onTextEdited: dialog.set("timeOfDay", text)
                }

                ShellTextField {
                    objectName: "runAt"
                    visible: dialog.draft.scheduleMode === "once"
                    implicitWidth: 150
                    text: dialog.draft.runAt ?? ""
                    inputMask: "9999-99-99 99:99"
                    onTextEdited: dialog.set("runAt", text)
                }

                ShellTextField {
                    objectName: "intervalMinutes"
                    visible: dialog.draft.scheduleMode === "interval"
                    implicitWidth: 80
                    text: dialog.draft.intervalMinutes ?? "15"
                    onTextEdited: dialog.set("intervalMinutes", text)
                }

                Caption {
                    visible: dialog.draft.scheduleMode === "interval"
                    text: qsTr("minutes")
                }
            }

            Caption {
                objectName: "legacyInterval"
                Layout.fillWidth: true
                visible: (dialog.editor?.legacyInterval ?? false) && dialog.draft.scheduleMode === "interval"
                text: qsTr("This task uses a legacy interval below one minute. Saving updates it to at least one minute.")
                wrapMode: Text.Wrap
            }

            Flow {
                Layout.fillWidth: true
                visible: dialog.draft.scheduleMode === "fixed"
                spacing: 4

                Repeater {
                    model: 7

                    delegate: ShellButton {
                        required property int index
                        objectName: "weekday" + index
                        subtle: !(dialog.draft.weekdays ?? []).includes(index)
                        primary: (dialog.draft.weekdays ?? []).includes(index)
                        text: dialog.weekdayNames[index]
                        onClicked: dialog.toggleDay(index)
                    }
                }
            }

            Caption { text: qsTr("Workspace") }
            ShellComboBox {
                objectName: "workspace"
                Layout.fillWidth: true
                outline: true
                model: [qsTr("Create a new worktree"), qsTr("Use the project checkout"), qsTr("Use a specific checkout")]
                currentIndex: Math.max(0, dialog.workspaceModes.indexOf(dialog.draft.workspaceMode))
                onActivated: index => dialog.set("workspaceMode", dialog.workspaceModes[index])
            }

            RowLayout {
                Layout.fillWidth: true
                visible: dialog.draft.workspaceMode === "worktree"
                spacing: 8

                ShellTextField {
                    id: baseRef

                    objectName: "baseRef"
                    Layout.fillWidth: true
                    text: dialog.draft.baseRef ?? "main"
                    placeholderText: qsTr("Base branch")
                    Accessible.name: qsTr("Base branch")
                    onTextEdited: {
                        dialog.set("baseRef", text);
                        branchQuery.restart();
                        branches.open();
                    }
                    onActiveFocusChanged: if (activeFocus) {
                        dialog.listBranches();
                        branches.open();
                    }

                    // Typing asks once it pauses, not per keystroke.
                    Timer {
                        id: branchQuery
                        interval: 150
                        onTriggered: dialog.listBranches()
                    }

                    Popup {
                        id: branches

                        objectName: "branches"
                        scale: dialog.scale
                        transformOrigin: Item.TopLeft
                        y: baseRef.height + 4
                        width: baseRef.width
                        height: Math.min(implicitHeight, 240)
                        padding: 4
                        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutsideParent
                        background: ShellPopoverSurface {}
                        contentItem: ListView {
                            implicitHeight: Math.max(contentHeight, 28)
                            clip: true
                            model: dialog.editor?.branches ?? []
                            boundsBehavior: Flickable.StopAtBounds
                            delegate: ShellButton {
                                required property var modelData
                                width: ListView.view.width
                                subtle: true
                                text: modelData.name + (modelData.isDefault ? qsTr("  default") : modelData.current ? qsTr("  current") : "")
                                onClicked: {
                                    dialog.set("baseRef", modelData.name);
                                    branches.close();
                                }
                            }
                            footer: Caption {
                                visible: (dialog.editor?.branches ?? []).length === 0
                                height: visible ? implicitHeight + 8 : 0
                                leftPadding: 8
                                topPadding: 4
                                text: dialog.editor?.branchesLoading ? qsTr("Loading branches…") : qsTr("No matching branches")
                            }
                        }
                    }
                }

                ShellCheckBox {
                    objectName: "startFromOrigin"
                    text: qsTr("Fetch from origin first")
                    checked: dialog.draft.startFromOrigin ?? true
                    onToggled: dialog.set("startFromOrigin", checked)
                }
            }

            ShellTextField {
                objectName: "checkoutPath"
                Layout.fillWidth: true
                visible: dialog.draft.workspaceMode === "existing_worktree"
                text: dialog.draft.checkoutPath ?? ""
                placeholderText: qsTr("Path of the checkout to run in")
                Accessible.name: qsTr("Path of the checkout to run in")
                onTextEdited: dialog.set("checkoutPath", text)
            }

            // What a saved task ran lately and the runs it skipped, newest first.
            Caption {
                visible: dialog.editor?.editing ?? false
                Layout.topMargin: 8
                text: qsTr("Recent runs")
            }
            Caption {
                objectName: "historyNote"
                Layout.fillWidth: true
                visible: (dialog.editor?.editing ?? false) && text.length > 0
                text: dialog.editor?.history?.note ?? ""
                wrapMode: Text.Wrap
            }
            Repeater {
                model: dialog.editor?.history?.entries ?? []

                delegate: ColumnLayout {
                    id: run

                    required property var modelData

                    objectName: "run:" + modelData.id
                    Layout.fillWidth: true
                    spacing: 2

                    RowLayout {
                        Layout.fillWidth: true
                        spacing: Theme.space.sm

                        Label {
                            objectName: "runTitle"
                            text: run.modelData.title
                            color: Theme.palette.color("ink", "#e4e4e7")
                            font.pixelSize: Theme.type.meta.size
                        }
                        Label {
                            objectName: "runStatus"
                            Layout.fillWidth: true
                            text: run.modelData.status
                            elide: Text.ElideRight
                            color: run.modelData.failed ? Theme.palette.color("errorForeground", "#ef4444") : Theme.palette.color("inkTertiary", "#a1a1aa")
                            font.pixelSize: Theme.type.meta.size
                        }
                        Caption {
                            objectName: "runWhen"
                            text: run.modelData.when
                        }
                    }
                    Caption {
                        objectName: "runDetail"
                        Layout.fillWidth: true
                        visible: text.length > 0
                        text: run.modelData.detail
                        wrapMode: Text.Wrap
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: 8
                spacing: 8

                ShellSwitch {
                    objectName: "enabled"
                    checked: dialog.draft.enabled ?? true
                    onToggled: dialog.set("enabled", checked)
                }
                Caption {
                    Layout.fillWidth: true
                    text: qsTr("Run on this schedule")
                }
                ShellButton {
                    objectName: "cancel"
                    text: qsTr("Cancel")
                    onClicked: dialog.reject()
                }
                ShellButton {
                    objectName: "save"
                    primary: true
                    enabled: !(dialog.editor?.saving ?? false)
                    text: dialog.editor?.editing ? qsTr("Save") : qsTr("Create task")
                    onClicked: Shell.dispatch("scheduledTasks.save", { draft: dialog.draft })
                }
            }
        }
    }
}
