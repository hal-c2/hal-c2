pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Settings → Storage, natively: the cleanup rules the MC sweeps by, across
// the settings scope (StorageSettingsController's `storageSettings`). A rule
// that differs between the selected environments shows as mixed until one
// value is chosen for all of them.
SettingsPage {
    id: storage

    readonly property var settings: Shell.state.storageSettings ?? null
    readonly property bool editable: Shell.state.settingsScope?.editable ?? false
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")

    objectName: "storageSettings"
    title: qsTr("Storage")

    component Rule: Item {
        id: rule

        required property var modelData
        readonly property bool editable: Shell.state.settingsScope?.editable ?? false

        objectName: "storageRule:" + modelData.key
        Layout.fillWidth: true
        implicitWidth: line.implicitWidth
        implicitHeight: line.implicitHeight

        RowLayout {
            id: line

            anchors.fill: parent
            spacing: Theme.space.md

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                Label {
                    text: rule.modelData.title
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                }

                Label {
                    objectName: "mixed"
                    visible: rule.modelData.mixed
                    text: qsTr("Mixed across selected machines")
                    color: Theme.palette.color("warningForeground", "#fbbf24")
                    font.pixelSize: Theme.type.meta.size
                }

                Label {
                    Layout.fillWidth: true
                    text: rule.modelData.description
                    color: Theme.palette.color("inkTertiary", "#a1a1aa")
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            // An age is saved once the user settles on it (upstream #22208):
            // switching on and stepping only draft it; Enter saves it, and so
            // does leaving the rule after changing it. Focus moving to the
            // row's switch holds it, so switching off saves nothing.
            ShellSpinBox {
                id: days

                property bool touched: false

                function leave() {
                    if (!rule.modelData.draft)
                        return;
                    if (touched)
                        Shell.dispatch("storageSettings.commit", { key: rule.modelData.key });
                    else
                        Shell.dispatch("storageSettings.draft", { key: rule.modelData.key, value: null });
                    touched = false;
                }

                objectName: "days"
                visible: rule.modelData.days && rule.modelData.value !== null && !rule.modelData.mixed
                enabled: rule.editable
                from: rule.modelData.min ?? 1
                to: 3650
                editable: true
                value: rule.modelData.value ?? 8
                textFromValue: (number, locale) => qsTr("%1 days").arg(number)
                // A cleared field keeps the age it had.
                valueFromText: (text, locale) => {
                    const typed = parseInt(text);
                    return isNaN(typed) ? value : typed;
                }
                Accessible.name: qsTr("%1 in days").arg(rule.modelData.title)
                onValueModified: {
                    touched = true;
                    Shell.dispatch("storageSettings.draft", { key: rule.modelData.key, value: value });
                }
                Keys.onReturnPressed: {
                    touched = true;
                    leave();
                }
                Keys.onEnterPressed: {
                    touched = true;
                    leave();
                }
                Keys.onEscapePressed: {
                    touched = false;
                    leave();
                }
                onActiveFocusChanged: {
                    if (!activeFocus && !toggle.activeFocus)
                        leave();
                }
            }

            Label {
                visible: rule.modelData.days && rule.modelData.value === null && !rule.modelData.mixed
                text: qsTr("Off")
                color: Theme.palette.color("inkTertiary", "#a1a1aa")
                font.pixelSize: Theme.type.meta.size
            }

            ShellSwitch {
                id: toggle

                objectName: "control"
                enabled: rule.editable
                // A mixed rule is neither: choosing sets it everywhere.
                checked: !rule.modelData.mixed && (rule.modelData.days ? rule.modelData.value !== null : rule.modelData.value === true)
                Accessible.name: rule.modelData.title
                onActiveFocusChanged: {
                    if (!activeFocus && !days.activeFocus)
                        days.leave();
                }
                onToggled: {
                    const key = rule.modelData.key;
                    if (!rule.modelData.days) {
                        Shell.dispatch("storageSettings.set", { key: key, value: checked });
                    } else if (checked) {
                        days.touched = false;
                        Shell.dispatch("storageSettings.draft", { key: key, on: true });
                        days.forceActiveFocus();
                    } else if (rule.modelData.draft) {
                        days.touched = false;
                        Shell.dispatch("storageSettings.draft", { key: key, value: null });
                    } else {
                        Shell.dispatch("storageSettings.set", { key: key, value: null });
                    }
                }
            }
        }
    }

    SettingsScopeSentence {}

    StoreReclaimNotice {}

    ColumnLayout {
        objectName: "storageNotice"
        Layout.fillWidth: true
        visible: storage.settings?.status === "unsupported"
        spacing: Theme.space.sm

        Label {
            Layout.fillWidth: true
            text: storage.settings?.notice ?? ""
            color: Theme.palette.color("ink", "#e4e4e7")
            font.pixelSize: Theme.type.body.size
            wrapMode: Text.Wrap
        }

        Flow {
            Layout.fillWidth: true
            spacing: Theme.space.sm

            Repeater {
                model: storage.settings?.eligible ?? []

                delegate: ShellButton {
                    required property var modelData
                    objectName: "eligible_" + modelData.id
                    subtle: true
                    text: modelData.label
                    onClicked: Shell.dispatch("settingsScope.environment", { id: modelData.id })
                }
            }
        }
    }

    ColumnLayout {
        Layout.fillWidth: true
        visible: storage.settings?.status === "ready"
        spacing: Theme.space.md

        SettingsHeading {
            text: qsTr("Worktrees")
        }

        // Where new worktrees go on each machine (upstream #16231). The
        // controller leaves it out at project scope.
        ColumnLayout {
            id: location

            readonly property var folder: storage.settings?.worktreesDirectory ?? null

            objectName: "storageWorktreesDirectory"
            Layout.fillWidth: true
            visible: folder !== null
            spacing: Theme.space.xs

            Label {
                text: qsTr("Worktree location")
                color: Theme.palette.color("ink", "#e4e4e7")
                font.pixelSize: Theme.type.body.size
                font.weight: Font.Medium
            }

            Label {
                objectName: "mixed"
                visible: location.folder?.mixed ?? false
                text: qsTr("Mixed across selected machines")
                color: Theme.palette.color("warningForeground", "#fbbf24")
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                Layout.fillWidth: true
                text: qsTr("Folder where new worktrees are created, on any drive, such as /mnt/external/worktrees or ~/worktrees. Existing worktrees stay where they are. Leave empty to use the HAL-C2 home folder.")
                color: storage.muted
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            ShellTextField {
                id: locationField

                readonly property string saved: location.folder?.mixed ? "" : location.folder?.value ?? ""

                objectName: "control"
                Layout.fillWidth: true
                enabled: storage.editable
                placeholderText: qsTr("Default")
                Accessible.name: qsTr("Worktree location")
                onEditingFinished: {
                    if (text.trim() !== saved)
                        Shell.dispatch("storageSettings.worktreesDirectory", { folder: text });
                }

                Binding on text {
                    when: !locationField.activeFocus
                    value: locationField.saved
                    restoreMode: Binding.RestoreNone
                }
            }
        }

        RowLayout {
            objectName: "storageMode"
            Layout.fillWidth: true
            visible: storage.settings?.projectScope ?? false
            spacing: Theme.space.md

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                Label {
                    text: qsTr("Automatic worktree cleanup")
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                }

                Label {
                    Layout.fillWidth: true
                    text: {
                        const mode = storage.settings?.mode;
                        if (mode?.mixed) return qsTr("Mixed across selected machines");
                        if (mode?.value === "off") return qsTr("Keep this project's worktrees until you delete them manually.");
                        if (mode?.value === "custom") return qsTr("Use these rules for this project.");
                        return qsTr("Use each machine's worktree cleanup settings.");
                    }
                    color: storage.muted
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            ShellComboBox {
                objectName: "control"
                enabled: storage.editable
                outline: true
                implicitWidth: 140
                readonly property var modes: ["inherit", "off", "custom"]
                model: [qsTr("Inherit"), qsTr("Off"), qsTr("Custom")]
                currentIndex: storage.settings?.mode?.mixed ? -1 : modes.indexOf(storage.settings?.mode?.value ?? "inherit")
                displayText: storage.settings?.mode?.mixed ? qsTr("Mixed") : currentText
                Accessible.name: qsTr("Automatic worktree cleanup")
                onActivated: index => Shell.dispatch("storageSettings.mode", { mode: modes[index] })
            }
        }

        RowLayout {
            id: keepWhen

            readonly property var choice: storage.settings?.keepWhen ?? null
            readonly property var choices: ["any-local-files", "uncommitted-changes", "tracked-changes"]

            objectName: "storageKeepWhen"
            Layout.fillWidth: true
            visible: choice !== null
            spacing: Theme.space.md

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                Label {
                    text: qsTr("Keep worktrees with local changes")
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                }

                Label {
                    objectName: "mixed"
                    visible: keepWhen.choice?.mixed ?? false
                    text: qsTr("Mixed across selected machines")
                    color: Theme.palette.color("warningForeground", "#fbbf24")
                    font.pixelSize: Theme.type.meta.size
                }

                Label {
                    Layout.fillWidth: true
                    text: qsTr("Which local changes keep a worktree from automatic cleanup. Ignored files such as .env are often secrets that exist nowhere else.")
                    color: storage.muted
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            ShellComboBox {
                objectName: "control"
                enabled: storage.editable
                outline: true
                implicitWidth: 180
                model: [qsTr("Any local files"), qsTr("Uncommitted changes"), qsTr("Edited tracked files")]
                currentIndex: keepWhen.choice?.mixed ? -1 : Math.max(0, keepWhen.choices.indexOf(keepWhen.choice?.value ?? ""))
                displayText: keepWhen.choice?.mixed ? qsTr("Mixed") : currentText
                Accessible.name: qsTr("Keep worktrees with local changes")
                onActivated: index => Shell.dispatch("storageSettings.keepWhen", { choice: keepWhen.choices[index] })
            }
        }

        Repeater {
            model: storage.settings?.worktrees ?? []
            delegate: Rule {}
        }

        ColumnLayout {
            id: deleteNow

            readonly property var run: storage.settings?.lastRun ?? null

            objectName: "storageDeleteNow"
            Layout.fillWidth: true
            visible: !(storage.settings?.projectScope ?? false)
            spacing: Theme.space.xs

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.md

                Label {
                    Layout.fillWidth: true
                    text: deleteNow.run?.running ? qsTr("Running the cleanup rules…") : qsTr("Run the cleanup rules now instead of waiting for the hourly sweep.")
                    color: storage.muted
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }

                ShellButton {
                    objectName: "control"
                    enabled: storage.editable && !(deleteNow.run?.running ?? false)
                    disabledReason: deleteNow.run?.running ? qsTr("The cleanup rules are running") : qsTr("These settings cannot be changed here")
                    text: qsTr("Delete now")
                    onClicked: Shell.dispatch("storageSettings.deleteNow", {})
                }
            }

            Repeater {
                model: deleteNow.run?.machines ?? []

                delegate: Item {
                    id: machine

                    required property var modelData

                    Layout.fillWidth: true
                    implicitWidth: machineLines.implicitWidth
                    implicitHeight: machineLines.implicitHeight

                    ColumnLayout {
                        id: machineLines

                        width: parent.width
                        spacing: Theme.space.xxs

                        Label {
                            Layout.fillWidth: true
                            text: machine.modelData.error
                                ? qsTr("%1: %2").arg(machine.modelData.label).arg(machine.modelData.error)
                                : qsTr("%1: %2 recovered").arg(machine.modelData.label).arg(machine.modelData.recovered)
                            color: Theme.palette.color("ink", "#e4e4e7")
                            font.pixelSize: Theme.type.meta.size
                            font.weight: Font.Medium
                            wrapMode: Text.Wrap
                        }

                        Repeater {
                            model: machine.modelData.entries ?? []

                            // What happened to one worktree, then where it was:
                            // its machine, checkout and full folder (upstream #20211).
                            delegate: Item {
                                id: result

                                required property var modelData

                                objectName: "storageResult"
                                Layout.fillWidth: true
                                implicitWidth: resultLines.implicitWidth
                                implicitHeight: resultLines.implicitHeight

                                ColumnLayout {
                                    id: resultLines

                                    width: parent.width
                                    spacing: 0

                                    Label {
                                        Layout.fillWidth: true
                                        text: [result.modelData.outcome, result.modelData.threadTitle, result.modelData.size, result.modelData.reason].filter(part => !!part).join(" · ")
                                        color: result.modelData.outcome === "failed" ? Theme.palette.color("errorForeground", "#f87171") : Theme.palette.color("ink", "#e4e4e7")
                                        font.pixelSize: Theme.type.meta.size
                                        wrapMode: Text.Wrap
                                    }

                                    Label {
                                        Layout.fillWidth: true
                                        text: [result.modelData.machine, result.modelData.projectPath, result.modelData.path].filter(part => !!part).join(" · ")
                                        color: storage.muted
                                        font.pixelSize: Theme.type.meta.size
                                        wrapMode: Text.Wrap
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        SettingsHeading {
            visible: (storage.settings?.artifacts ?? []).length > 0
            text: qsTr("Artifacts, logs and temporary files")
        }

        Repeater {
            model: storage.settings?.artifacts ?? []
            delegate: Rule {}
        }

        ColumnLayout {
            id: temporaryFiles

            readonly property var folder: storage.settings?.temporaryFilesFolder ?? null

            objectName: "storageTemporaryFilesFolder"
            Layout.fillWidth: true
            visible: folder !== null
            spacing: Theme.space.xs

            Label {
                text: qsTr("Temporary files folder")
                color: Theme.palette.color("ink", "#e4e4e7")
                font.pixelSize: Theme.type.body.size
                font.weight: Font.Medium
            }

            Label {
                objectName: "mixed"
                visible: temporaryFiles.folder?.mixed ?? false
                text: qsTr("Mixed across selected machines")
                color: Theme.palette.color("warning", "#fbbf24")
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                Layout.fillWidth: true
                text: qsTr("Where agents' temporary files go on this machine, as an absolute path. Blank uses the cache directory. New agent sessions use it; anything in the old folder stays until you remove it.")
                color: storage.muted
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            ShellTextField {
                id: folderField

                readonly property string saved: temporaryFiles.folder?.mixed ? "" : temporaryFiles.folder?.value ?? ""

                objectName: "control"
                Layout.fillWidth: true
                enabled: storage.editable
                placeholderText: qsTr("Cache directory")
                Accessible.name: qsTr("Temporary files folder")
                onEditingFinished: {
                    if (text.trim() !== saved)
                        Shell.dispatch("storageSettings.temporaryFilesFolder", { folder: text });
                }

                Binding on text {
                    when: !folderField.activeFocus
                    value: folderField.saved
                    restoreMode: Binding.RestoreNone
                }
            }
        }
    }
}
