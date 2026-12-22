pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings → Project, natively (ProjectSettingsController's `projectSettings`):
// the picked project's name, icon, checkouts and removal, then how new threads
// start there, or with no project picked, on the selected environments.
SettingsPage {
    id: page

    readonly property var settings: Shell.state.projectSettings ?? null
    readonly property bool ready: settings?.status === "ready"
    readonly property bool editable: Shell.state.settingsScope?.editable ?? false
    readonly property bool projectScope: (Shell.state.settingsScope?.kind ?? "all") === "project"
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color warning: Theme.palette.color("warningForeground", "#fbbf24")

    function send(name, payload) {
        Shell.dispatch("projectSettings." + name, payload ?? {});
    }

    objectName: "projectSettings"
    title: projectScope ? qsTr("Project") : qsTr("New threads")

    // Inline components cannot see `page`; the ones that need it are handed it.
    component Heading: SettingsHeading {}

    component Caption: Label {
        Layout.fillWidth: true
        color: Theme.palette.color("inkTertiary", "#a1a1aa")
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    // A row: its title, what it does, and its control on the right.
    component Row: GridLayout {
        id: row

        required property ProjectSettings project
        property string title
        property string description
        property bool mixed: false
        property string resetKey: ""
        property bool resettable: false
        default property alias control: controls.data
        // What explains the row further, under its description.
        property alias details: details.data

        Layout.fillWidth: true
        columns: Pages.stacks(width, controls.lineWidth, Theme.type.body.size) ? 1 : 2
        columnSpacing: Theme.space.md
        rowSpacing: Theme.space.xs

        Item {
            id: words

            Layout.fillWidth: true
            implicitWidth: rowTextCol.implicitWidth
            implicitHeight: rowTextCol.implicitHeight

            ColumnLayout {
                id: rowTextCol

                width: parent.width
                spacing: Theme.space.xxs

                RowLayout {
                    id: heading

                    Layout.fillWidth: true
                    spacing: Theme.space.sm

                    Label {
                        Layout.fillWidth: true
                        Layout.maximumWidth: Math.ceil(implicitWidth)
                        text: row.title
                        color: row.project.foreground
                        font.pixelSize: Theme.type.body.size
                        font.weight: Font.Medium
                        wrapMode: Text.Wrap
                    }

                    ShellButton {
                        objectName: "reset"
                        visible: row.resetKey.length > 0 && row.resettable && row.project.editable
                        subtle: true
                        text: row.project.projectScope ? qsTr("Inherit") : qsTr("Reset")
                        onClicked: row.project.send("reset", { key: row.resetKey })
                    }

                    Item { Layout.fillWidth: true }
                }

                Label {
                    objectName: "mixed"
                    visible: row.mixed
                    text: qsTr("Mixed across selected machines")
                    color: row.project.warning
                    font.pixelSize: Theme.type.meta.size
                }

                Caption {
                    id: describing

                    objectName: "description"
                    visible: text.length > 0
                    text: row.description
                }

                Item {
                    id: detailsWrap

                    Layout.fillWidth: true
                    visible: details.children.length > 0
                    implicitWidth: details.implicitWidth
                    implicitHeight: details.implicitHeight

                    ColumnLayout {
                        id: details

                        width: parent.width
                        spacing: Theme.space.xs
                    }
                }
            }
        }

        // Centred on the title and description, not on the details under them.
        SettingsControls {
            id: controls

            Layout.alignment: Qt.AlignTop
            Layout.fillWidth: row.columns === 1
            Layout.preferredWidth: lineWidth
            Layout.topMargin: row.columns === 1 ? 0 : Math.max(0, Math.round((heading.implicitHeight + (describing.visible ? rowTextCol.spacing + describing.implicitHeight : 0) - implicitHeight) / 2))
        }
    }

    // How new threads start: one of a default's options.
    component Choice: Row {
        id: choice

        property string name
        readonly property var entry: choice.project.settings?.[choice.name] ?? null

        objectName: choice.name
        mixed: choice.entry?.mixed ?? false
        resetKey: choice.name
        resettable: choice.entry?.resettable ?? false

        ShellComboBox {
            objectName: "control"
            enabled: choice.project.editable
            outline: true
            implicitWidth: 200
            model: (choice.entry?.options ?? []).map(option => option.label)
            currentIndex: (choice.entry?.options ?? []).findIndex(option => option.value === choice.entry?.value)
            displayText: choice.entry?.label ?? ""
            Accessible.name: choice.title
            onActivated: index => choice.project.send(choice.name, { value: choice.entry.options[index].value })
        }
    }

    SettingsScopeSentence {}

    Caption {
        objectName: "message"
        visible: text.length > 0
        text: page.settings?.message ?? ""
    }

    ColumnLayout {
        objectName: "identity"
        visible: page.ready
        Layout.fillWidth: true
        spacing: Theme.space.md

        Heading { text: qsTr("Project") }

        Row {
            project: page
            objectName: "name"
            title: qsTr("Name")
            description: qsTr("How the project shows in the sidebar, on every checkout in this scope.")

            ShellTextField {
                id: nameField

                objectName: "control"
                implicitWidth: 240
                enabled: page.editable
                text: page.settings?.name ?? ""
                selectByMouse: true
                Accessible.name: qsTr("Project name")
                onEditingFinished: {
                    if (text.trim() !== (page.settings?.name ?? "")) page.send("rename", { title: text });
                    else text = Qt.binding(() => page.settings?.name ?? "");
                }
            }
        }

        Row {
            project: page
            objectName: "trust"
            title: qsTr("Workspace trust")
            description: page.settings?.trusted === false
                         ? qsTr("Untrusted. Setup scripts, project actions and repository environment commands are deferred.")
                         : qsTr("Trusted. Repository-supplied setup scripts, actions and environment commands may run.")

            ShellButton {
                objectName: "control"
                enabled: page.editable
                text: page.settings?.trusted === false ? qsTr("Trust project") : qsTr("Mark untrusted")
                onClicked: page.send("trust", { value: page.settings?.trusted === false })
            }
        }

        Row {
            project: page
            objectName: "icon"
            title: qsTr("Icon")
            description: page.settings?.icon?.custom ? qsTr("Current: %1").arg(page.settings.icon.label)
                                                  : qsTr("Automatic, from the project's favicon when it has one.")

            // As tall as the buttons beside it, so it sits centred on their line.
            Item {
                implicitWidth: preview.size
                implicitHeight: Theme.control.md

                ProjectIcon {
                    id: preview
                    objectName: "preview"
                    anchors.centerIn: parent
                    size: Theme.icon.lg
                    icon: Shell.state.projectIcons?.[page.settings?.checkouts?.[0]?.key ?? ""] ?? null
                }
            }

            ShellButton {
                objectName: "choose"
                enabled: page.editable
                subtle: true
                text: qsTr("Choose…")
                onClicked: Shell.dispatch("projectIcon.open", {
                    projectKey: page.settings?.checkouts?.[0]?.key ?? "",
                    name: page.settings?.name ?? ""
                })
            }

            ShellTextField {
                objectName: "emoji"
                implicitWidth: 64
                enabled: page.editable
                text: page.settings?.icon?.emoji ?? ""
                placeholderText: qsTr("Emoji")
                Accessible.name: qsTr("Project icon emoji")
                onEditingFinished: {
                    if (text.trim().length > 0 && text.trim() !== (page.settings?.icon?.emoji ?? "")) page.send("icon", { emoji: text.trim() });
                }
            }

            ShellButton {
                objectName: "automatic"
                visible: page.settings?.icon?.custom ?? false
                enabled: page.editable
                subtle: true
                text: qsTr("Use automatic")
                onClicked: page.send("icon", {})
            }
        }

        ColumnLayout {
            objectName: "checkouts"
            visible: (page.settings?.checkouts ?? []).length > 1
            Layout.fillWidth: true
            spacing: Theme.space.sm

            Heading { text: qsTr("Checkouts") }

            Repeater {
                model: page.settings?.checkouts ?? []

                delegate: RowLayout {
                    id: checkout

                    required property var modelData
                    objectName: "checkout:" + modelData.key
                    Layout.fillWidth: true
                    spacing: Theme.space.sm

                    Label {
                        text: checkout.modelData.environment
                        color: page.foreground
                        font.pixelSize: Theme.type.body.size
                        font.weight: Font.Medium
                    }

                    Caption {
                        text: checkout.modelData.path
                        font.family: "monospace"
                        elide: Text.ElideMiddle
                        wrapMode: Text.NoWrap
                    }

                    ShellButton {
                        objectName: "remove"
                        enabled: page.editable
                        subtle: true
                        text: qsTr("Remove")
                        Accessible.name: qsTr("Remove the checkout on %1").arg(checkout.modelData.environment)
                        onClicked: page.send("remove", { key: checkout.modelData.key })
                    }
                }
            }
        }

        Row {
            project: page
            objectName: "removal"
            title: page.settings?.removal?.title ?? ""
            description: page.settings?.removal?.description ?? ""

            ShellButton {
                objectName: "control"
                enabled: page.editable
                tint: Theme.palette.color("errorForeground", "#ef4444")
                text: page.settings?.removal?.button ?? ""
                onClicked: page.send("remove")
            }
        }
    }

    Heading { text: qsTr("New threads") }

    Caption {
        visible: !(page.settings?.available ?? false)
        text: qsTr("Connect an environment in this scope to change how its threads start.")
    }

    Row {
        project: page
        objectName: "model"
        title: qsTr("Default model")
        description: page.settings?.model?.none ? qsTr("No provider is ready on this environment.")
                                             : qsTr("Automatic uses the provider's own default.")
        mixed: page.settings?.model?.mixed ?? false
        resetKey: "model"
        resettable: page.settings?.model?.resettable ?? false

        ShellComboBox {
            objectName: "control"
            enabled: page.editable && (page.settings?.available ?? false)
            outline: true
            implicitWidth: 260
            readonly property var models: page.settings?.model?.models ?? []
            model: [qsTr("Automatic")].concat(models.map(model => model.label))
            currentIndex: page.settings?.model?.automatic ? 0 : models.findIndex(model => model.key === page.settings?.model?.value) + 1
            displayText: page.settings?.model?.label ?? ""
            Accessible.name: qsTr("Default model")
            onActivated: index => page.send("model", { key: index === 0 ? "" : models[index - 1].key })
        }

        // Where the default model comes from: the layers it resolves through, and
        // from an environment's view the projects that override it.
        details: Item {
            id: sources

            readonly property var inheritance: page.settings?.model?.inheritance ?? null

            objectName: "modelSources"
            Layout.fillWidth: true
            implicitWidth: sourcesCol.implicitWidth
            implicitHeight: sourcesCol.implicitHeight

            ColumnLayout {
                id: sourcesCol

                width: parent.width
                spacing: Theme.space.xs

                // A link under the description of what it explains, flush with its words.
                ShellButton {
                    objectName: "inspect"
                    subtle: true
                    implicitHeight: Theme.control.sm
                    leftPadding: 0
                    rightPadding: 0
                    hoverFill: "transparent"
                    fontPixelSize: Theme.type.meta.size
                    font.weight: Font.Normal
                    font.underline: hovered
                    tint: Theme.palette.color("inkSecondary", "#b8bdc7")
                    text: sources.inheritance === null ? qsTr("Where this comes from") : qsTr("Hide where this comes from")
                    onClicked: page.send("inspect", { key: sources.inheritance === null ? "model" : "" })
                }

                Repeater {
                    model: sources.inheritance?.layers ?? []

                    delegate: Caption {
                        required property var modelData

                        objectName: "layer:" + modelData.key
                        color: modelData.effective ? page.foreground : page.muted
                        font.weight: modelData.effective ? Font.DemiBold : Font.Normal
                        text: modelData.effective ? qsTr("%1: %2 (in effect)").arg(modelData.label).arg(modelData.value) : qsTr("%1: %2").arg(modelData.label).arg(modelData.value)
                    }
                }

                Repeater {
                    model: sources.inheritance?.overridingProjects ?? []

                    delegate: RowLayout {
                        id: overriding

                        required property var modelData

                        Layout.fillWidth: true
                        spacing: Theme.space.sm

                        Caption {
                            text: qsTr("%1 overrides it with %2.").arg(overriding.modelData.title).arg(overriding.modelData.value)
                        }

                        ShellButton {
                            objectName: "clear:" + overriding.modelData.projectId
                            subtle: true
                            enabled: page.editable
                            text: qsTr("Reset")
                            Accessible.name: qsTr("Reset the override of %1").arg(overriding.modelData.title)
                            onClicked: page.send("clearOverride", { environmentId: overriding.modelData.environmentId, projectId: overriding.modelData.projectId })
                        }
                    }
                }
            }
        }
    }

    Choice {
        project: page
        name: "permissions"
        title: qsTr("Permissions")
        description: qsTr("What agents may do before asking.")
    }

    Choice {
        project: page
        name: "workspace"
        title: qsTr("Workspace")
        description: qsTr("Where new threads work: the checkout itself or a fresh worktree.")
    }

    Choice {
        project: page
        name: "submodules"
        title: qsTr("Worktree submodules")
        description: qsTr("Which submodules a new worktree checks out.")
    }

    // Loading runs the checkout's own configuration, which the row says before
    // anyone turns it on.
    Choice {
        id: environment

        project: page
        name: "environment"
        title: qsTr("Project environment")
        description: qsTr("Gives agents the variables a terminal in the thread's checkout would have. Loading runs the checkout's own mise, direnv or dotenv configuration, so turn it on only for a checkout you trust.")

        ShellTextField {
            objectName: "file"
            visible: environment.entry?.value === "dotenv"
            implicitWidth: 120
            enabled: page.editable
            text: environment.entry?.file ?? ""
            placeholderText: ".env"
            selectByMouse: true
            Accessible.name: qsTr("Dotenv file")
            onEditingFinished: {
                if (text.trim() !== (environment.entry?.file ?? "")) page.send("environmentFile", { file: text });
                else text = Qt.binding(() => environment.entry?.file ?? "");
            }
        }
    }

    // The project's containment tier. It applies from the next session a
    // thread starts, and off is the way back out.
    Row {
        id: sandbox

        readonly property var entry: page.settings?.sandbox ?? null

        project: page
        objectName: "sandbox"
        title: qsTr("Agent sandbox")
        // With a reason, a checkout's MC cannot make the selected tier.
        description: (sandbox.entry?.reason ?? "").length > 0 ? qsTr("%1 Its turns fail until it can.").arg(sandbox.entry.reason) : qsTr("Contain agents with the operating system or a Linux microVM. Both limit writes and egress. A machine that cannot make the chosen tier fails the turn and says why.")
        mixed: sandbox.entry?.mixed ?? false
        resetKey: "sandbox"
        resettable: sandbox.entry?.resettable ?? false

        ShellComboBox {
            objectName: "control"
            enabled: page.editable && (page.settings?.available ?? false)
            outline: true
            implicitWidth: 200
            model: (sandbox.entry?.options ?? []).map(option => option.label)
            currentIndex: (sandbox.entry?.options ?? []).findIndex(option => option.value === sandbox.entry?.value)
            displayText: sandbox.entry?.label ?? ""
            Accessible.name: qsTr("Agent sandbox")
            onActivated: index => page.send("sandbox", { value: sandbox.entry.options[index].value })
        }
    }

    Row {
        id: allowedHosts

        readonly property string listed: (sandbox.entry?.hosts ?? []).join(", ")

        project: page
        objectName: "allowedHosts"
        visible: (sandbox.entry?.value ?? "off") !== "off"
        title: qsTr("Allowed hosts")
        description: qsTr("More hosts sandboxed agents may reach, separated by commas: example.com, *.example.com for its subdomains, or host:port. HTTPS unless a port is given.")
        mixed: sandbox.entry?.hostsMixed ?? false

        ShellTextField {
            objectName: "control"
            implicitWidth: 240
            enabled: page.editable
            text: allowedHosts.listed
            placeholderText: qsTr("None")
            selectByMouse: true
            Accessible.name: qsTr("Allowed hosts")
            onEditingFinished: {
                if (text.trim() !== allowedHosts.listed) page.send("allowedHosts", { hosts: text });
                else text = Qt.binding(() => allowedHosts.listed);
            }
        }
    }

    ProjectActionsSettings {}

    Caption {
        objectName: "note"
        visible: text.length > 0
        text: page.settings?.note ?? ""
    }
}
