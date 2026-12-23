pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// The thread details column beside a thread (threadPanel.toggle, the header's
// info button): where the thread runs, its checkout, and the threads it came
// from or started, from the `details` of the published `panel`. A related
// thread opens on click. Changing the checkout or branch stays with the
// composer's context strip.
//
//   ThreadDetailsPanel { details: Shell.state.panel?.details ?? null }
Rectangle {
    id: root

    property var details: null
    // How much of the column's top right the layout's window buttons cover:
    // above zero, the header has its own row under them, so its close button
    // is never beside the window's.
    property real trailingInset: 0
    // The thread's project's actions (ProjectActionsController).
    readonly property var actions: details !== null ? Shell.state.projectActions ?? null : null
    readonly property string environmentId: details !== null ? Shell.state.workspace?.activeEnvironmentId ?? "" : ""

    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#8b8b93")
    readonly property color borderColor: Theme.palette.color("border", "#27272a")

    objectName: "threadDetailsPanel"
    implicitWidth: 280
    color: Theme.palette.color("surface", "#0f0f11")

    Rectangle {
        width: 1
        height: parent.height
        color: root.borderColor
    }

    readonly property var relations: details?.relations ?? []
    // The parent and forks, then running subagents, in the order given; the
    // finished subagents are folded under "Previous agents".
    readonly property var leading: relations.filter(entry => entry.relation !== "Subagent" || entry.status === "running")
    readonly property var previous: relations.filter(entry => entry.relation === "Subagent" && entry.status !== "running")
    readonly property int failedCount: previous.filter(entry => entry.status === "failed").length
    readonly property int pageSize: 6
    // A page is 6 rows; "Show more" adds 12, so two pages.
    property int pages: 1
    property bool previousOpen: false
    readonly property int hiddenCount: Math.max(0, leading.length + (previousOpen ? previous.length : 0) - pageSize * pages)

    component RelationRow: ItemDelegate {
        id: relation

        required property var modelData

        objectName: "threadDetailsRelation"
        Layout.fillWidth: true
        implicitHeight: 40
        // No vertical padding: the two lines are taller than the style's
        // padding leaves, so the row would hang them low instead of centring.
        topPadding: 0
        bottomPadding: 0
        hoverEnabled: true
        Accessible.name: modelData.relation + " " + modelData.title
        onClicked: Shell.dispatch("rightPanel.openThread", {
            threadKey: modelData.threadKey
        })
        background: Rectangle {
            radius: Theme.radiusSm
            color: relation.hovered || relation.visualFocus ? Theme.palette.color("surfaceRaised", "#1f1f24") : "transparent"
        }
        contentItem: RowLayout {
            spacing: 8

            Rectangle {
                objectName: "threadDetailsRelationStatus"
                visible: (relation.modelData.status ?? "").length > 0
                implicitWidth: 8
                implicitHeight: 8
                radius: Theme.radiusPill
                color: relation.modelData.status === "running" ? Theme.palette.color("info", "#38bdf8") : relation.modelData.status === "failed" ? Theme.palette.color("error", "#ef4444") : Theme.palette.color("success", "#22c55e")
                Layout.alignment: Qt.AlignVCenter
            }
            ColumnLayout {
                spacing: 1
                Layout.fillWidth: true

                Text {
                    Layout.fillWidth: true
                    text: relation.modelData.relation
                    elide: Text.ElideRight
                    color: root.muted
                    font.pixelSize: Theme.type.caption.size
                }
                Text {
                    Layout.fillWidth: true
                    text: relation.modelData.title
                    elide: Text.ElideRight
                    color: root.foreground
                    font.pixelSize: Theme.type.meta.size
                }
            }
        }
    }

    // An action: a row the column's whole width whose label wraps onto a
    // second line rather than being cut, with its shortcut (`meta`) in a
    // right column in tertiary ink.
    component ActionRow: AbstractButton {
        id: actionRow

        property string iconName: ""
        property string meta: ""

        Layout.fillWidth: true
        implicitHeight: Math.max(Theme.control.md, contentItem.implicitHeight + topPadding + bottomPadding)
        leftPadding: Theme.space.sm
        rightPadding: Theme.space.sm
        topPadding: Theme.space.xs
        bottomPadding: Theme.space.xs
        hoverEnabled: true
        font.pixelSize: Theme.type.meta.size
        Accessible.role: Accessible.Button
        Accessible.name: text
        background: Rectangle {
            radius: Theme.radiusMd
            color: actionRow.hovered || actionRow.down ? Theme.palette.color("surfaceRaised", "#1c1f24") : "transparent"
            // Keyboard focus draws a ring; pointer focus stays quiet.
            border.color: Theme.palette.color("focus", "#5b8cff")
            border.width: actionRow.visualFocus ? 1 : 0
        }
        contentItem: RowLayout {
            spacing: Theme.space.sm

            ShellIcon {
                visible: actionRow.iconName.length > 0
                name: actionRow.iconName
                size: Theme.icon.md
                color: root.muted
                // Beside the first line when the label wraps.
                Layout.alignment: Qt.AlignTop
                Layout.topMargin: Math.max(0, (label.implicitHeight / Math.max(1, label.lineCount) - Theme.icon.md) / 2)
            }
            Text {
                id: label
                objectName: "actionRowLabel"
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                // A word joiner after each hyphen inside a word, so a name
                // such as hal-c2.json moves to the next line whole.
                text: actionRow.text.replace(/-(?=\S)/g, "-\u2060")
                font: actionRow.font
                color: root.foreground
                wrapMode: Text.Wrap
            }
            Text {
                visible: actionRow.meta.length > 0
                text: actionRow.meta
                color: root.muted
                font.pixelSize: Theme.type.meta.size
                font.features: {
                    "tnum": 1
                }
                Layout.alignment: Qt.AlignTop
            }
        }
    }

    // A section's name: sentence case, meta, tertiary ink.
    component Heading: Text {
        Layout.topMargin: Theme.space.sm
        color: root.muted
        font.pixelSize: Theme.type.meta.size
        font.weight: Font.Medium
    }

    component Fact: Item {
        id: fact

        property string icon
        property string value
        property color tint: root.foreground

        Layout.fillWidth: true
        implicitWidth: factRow.implicitWidth
        implicitHeight: factRow.implicitHeight
        visible: value.length > 0

        RowLayout {
            id: factRow

            anchors.fill: parent
            spacing: 8

            ShellIcon {
                name: fact.icon
                size: 14
                color: root.muted
            }
            Text {
                Layout.fillWidth: true
                text: fact.value
                elide: Text.ElideMiddle
                color: fact.tint
                font.pixelSize: Theme.type.meta.size
            }
        }
    }

    RowLayout {
        id: header

        x: 12
        // The window buttons are 28 high at 8.
        y: root.trailingInset > 0 ? 44 : 8
        width: parent.width - 20

        Text {
            Layout.fillWidth: true
            text: qsTr("Thread details")
            color: root.foreground
            font.pixelSize: Theme.type.body.size
            font.weight: Font.Medium
        }
        ShellButton {
            objectName: "threadDetailsClose"
            subtle: true
            iconName: "x"
            Accessible.name: qsTr("Close thread details")
            onClicked: Shell.dispatch("threadPanel.toggle")
        }
    }

    Flickable {
        anchors.top: header.bottom
        anchors.bottom: parent.bottom
        anchors.left: parent.left
        anchors.right: parent.right
        clip: true
        contentHeight: facts.implicitHeight + 16
        boundsBehavior: Flickable.StopAtBounds

        ColumnLayout {
            id: facts

            x: 12
            width: parent.width - 24
            spacing: Theme.space.sm

            Heading {
                text: qsTr("Workspace")
            }
            Fact {
                objectName: "threadDetailsEnvironment"
                icon: Shell.state.environmentIcons?.[root.environmentId]?.icon ?? "server"
                value: root.details ? (root.details.online ? root.details.environment : qsTr("%1 (unreachable)").arg(root.details.environment)) : ""
                tint: root.details?.online === false ? Theme.palette.color("warningForeground", "#f59e0b") : root.foreground
            }
            RowLayout {
                Layout.fillWidth: true
                visible: (root.details?.project ?? "").length > 0
                spacing: 8

                ProjectIcon {
                    objectName: "threadDetailsProjectIcon"
                    size: 14
                    icon: Shell.state.projectIcons?.[Shell.state.projectActions?.projectKey ?? ""] ?? null
                }
                Text {
                    Layout.fillWidth: true
                    text: root.details?.project ?? ""
                    elide: Text.ElideMiddle
                    color: root.foreground
                    font.pixelSize: Theme.type.meta.size
                }
            }
            Fact {
                objectName: "threadDetailsCheckout"
                icon: root.details?.checkout === "Worktree" ? "git-fork" : "folder"
                value: root.details ? root.details.checkout + " · " + root.details.folder : ""
            }
            Fact {
                objectName: "threadDetailsBranch"
                icon: "git-branch"
                value: root.details?.branch ?? ""
            }

            ActionRow {
                id: openWorkspace

                readonly property var editor: (Shell.state.workspace?.editors ?? []).find(candidate => candidate.id === Shell.state.workspace?.preferredEditorId) ?? null

                objectName: "threadDetailsOpenEditor"
                readonly property string noRoute: Shell.state.workspace?.noSshRoute ?? ""

                visible: root.details !== null && (editor !== null || noRoute !== "")
                iconName: "external-link"
                text: noRoute !== "" ? noRoute : qsTr("Open in %1").arg(editor?.label ?? "")
                onClicked: Shell.dispatch("workspace.openInEditor", {})
            }

            Text {
                Layout.fillWidth: true
                visible: Shell.state.workspace?.projectTrusted === false
                text: qsTr("This project is untrusted. Setup scripts and repository environment commands are deferred, and actions ask before trusting it.")
                color: Theme.palette.color("warningForeground", "#f59e0b")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }
            ActionRow {
                objectName: "threadDetailsTrustProject"
                visible: Shell.state.workspace?.projectTrusted === false
                iconName: "shield-check"
                text: qsTr("Trust project")
                onClicked: Shell.dispatch("workspace.trustProject")
            }

            Heading {
                visible: root.actions !== null
                text: qsTr("Actions")
            }
            Repeater {
                model: root.actions?.scripts ?? []

                delegate: RowLayout {
                    id: action

                    required property var modelData

                    Layout.fillWidth: true
                    spacing: Theme.space.xxs

                    ActionRow {
                        objectName: "threadDetailsAction-" + action.modelData.id
                        iconName: "play"
                        text: action.modelData.setup ? qsTr("%1 (setup)").arg(action.modelData.name) : action.modelData.name
                        meta: action.modelData.shortcut ?? ""
                        Accessible.name: qsTr("Run %1").arg(action.modelData.name)
                        onClicked: Shell.dispatch("workspace.runScript", {
                            scriptId: action.modelData.id
                        })
                    }
                    ShellButton {
                        Layout.alignment: Qt.AlignTop
                        objectName: "threadDetailsActionEdit-" + action.modelData.id
                        subtle: true
                        iconName: "settings"
                        Accessible.name: qsTr("Edit %1").arg(action.modelData.name)
                        onClicked: Shell.dispatch("projectActions.edit", {
                            scriptId: action.modelData.id
                        })
                    }
                }
            }
            Text {
                objectName: "threadDetailsProjectFileProblem"
                Layout.fillWidth: true
                visible: root.actions?.file === "invalid"
                text: qsTr("hal-c2.json is invalid, so its actions are not offered.")
                color: Theme.palette.color("warningForeground", "#f59e0b")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }
            Repeater {
                model: root.actions?.imports ?? []

                delegate: ActionRow {
                    required property var modelData

                    objectName: "threadDetailsImport-" + modelData.name
                    iconName: "plus"
                    text: qsTr("Import %1 from hal-c2.json").arg(modelData.name)
                    onClicked: Shell.dispatch("projectActions.import", {
                        name: modelData.name
                    })
                }
            }
            ActionRow {
                objectName: "threadDetailsAddAction"
                visible: root.actions !== null
                iconName: "plus"
                text: qsTr("Add action")
                onClicked: Shell.dispatch("projectActions.add")
            }

            Heading {
                visible: root.relations.length > 0
                text: qsTr("Related threads")
            }
            Repeater {
                model: root.leading.slice(0, root.pageSize * root.pages)

                delegate: RelationRow {}
            }

            // Finished subagents fold away.
            ShellButton {
                objectName: "threadDetailsPrevious"
                Layout.fillWidth: true
                visible: root.previous.length > 0
                subtle: true
                iconName: root.previousOpen ? "chevron-down" : "chevron-right"
                text: qsTr("Previous agents (%1)").arg(root.previous.length)
                onClicked: root.previousOpen = !root.previousOpen
            }
            Text {
                objectName: "threadDetailsFailed"
                visible: root.failedCount > 0
                text: qsTr("%1 failed").arg(root.failedCount)
                color: Theme.palette.color("errorForeground", "#ef4444")
                font.pixelSize: Theme.type.caption.size
                Layout.leftMargin: 8
            }
            Repeater {
                model: root.previousOpen ? root.previous.slice(0, Math.max(0, root.pageSize * root.pages - root.leading.length)) : []

                delegate: RelationRow {}
            }

            ShellButton {
                objectName: "threadDetailsShowMore"
                Layout.fillWidth: true
                visible: root.hiddenCount > 0
                subtle: true
                text: qsTr("Show %1 more").arg(Math.min(root.hiddenCount, 12))
                onClicked: root.pages += 2
            }
        }
    }
}
