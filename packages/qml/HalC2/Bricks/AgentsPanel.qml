pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// The right panel's Agents tab, from an AgentsModel (Panel.agents): what is
// active (working subagents, running commands, background work such as a
// Claude monitor) on top, finished subagents
// below with when they ended. Rows update and move in place, so the list
// keeps its scroll. A subagent opens its own thread. Each row leads with its
// state's icon (AgentState), which turns while it works; the elapsed times move
// once a second, and only while the tab shows (the model's timer).
//
//   AgentsPanel { anchors.fill: parent; source: Panel.agents }
Rectangle {
    id: root

    property var source: null

    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#8b8b93")
    readonly property color errorColor: Theme.palette.color("errorForeground", "#ef4444")
    // A command's own text; the rest is in the system font.
    readonly property string mono: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"

    objectName: "agentsPanel"
    color: Theme.palette.color("surface", "#0f0f11")

    ShellEmptyState {
        objectName: "agentsEmpty"
        anchors.centerIn: parent
        width: Math.min(implicitWidth, parent.width - 2 * Theme.space.xl)
        visible: list.count === 0
        iconName: "bot"
        title: qsTr("No background work")
        description: qsTr("Subagents, running commands and background work in this thread show here.")
    }

    ListView {
        id: list

        objectName: "agentsList"
        anchors.fill: parent
        anchors.margins: Theme.space.sm
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        reuseItems: true
        model: root.source
        section.property: "section"
        section.delegate: Text {
            required property string section

            width: ListView.view.width
            topPadding: 8
            bottomPadding: 4
            leftPadding: Theme.space.sm
            text: section === "active" ? qsTr("Active") : qsTr("Finished")
            elide: Text.ElideRight
            color: root.muted
            font.pixelSize: Theme.type.caption.size
            font.weight: Font.Medium
        }

        delegate: AbstractButton {
            id: row

            required property string agentId
            required property string kind
            required property string title
            required property string status
            required property string statusLabel
            // A key of AgentState.
            required property string agentState
            required property string elapsed
            required property string detail
            required property string modelName
            required property string childThreadKey
            required property string ended

            readonly property bool opens: childThreadKey.length > 0

            objectName: "agentRow-" + agentId
            width: ListView.view.width
            height: Math.max(30, lines.implicitHeight + 12)
            focusPolicy: opens ? Qt.StrongFocus : Qt.NoFocus
            hoverEnabled: true
            // What the row had no room for: a long command, or large text.
            ToolTip.visible: hovered && ToolTip.text.length > 0
            ToolTip.text: [titleText, summaryText, metaText].filter(line => line.visible && line.truncated).map(line => line.text).join("\n")
            ToolTip.delay: 400
            Accessible.role: opens ? Accessible.Button : Accessible.StaticText
            Accessible.name: row.title + ", " + (row.ended.length > 0 ? row.ended : row.statusLabel)
            onClicked: if (row.opens)
                Shell.dispatch("rightPanel.openThread", {
                    threadKey: row.childThreadKey
                })
            background: Rectangle {
                radius: Theme.radiusSm
                color: row.opens && row.hovered || row.visualFocus ? Theme.palette.color("surfaceRaised", "#1f1f24") : "transparent"
                border.width: row.visualFocus ? 1 : 0
                border.color: Theme.palette.color("focus", "#3b82f6")
            }

            // The title, then the summary when there is one, then when it
            // ended and on what model: each line only when it has something.
            Column {
                id: lines

                anchors.left: mark.right
                anchors.leftMargin: Theme.space.sm
                anchors.right: parent.right
                anchors.rightMargin: 8
                y: 6
                spacing: 2

                Text {
                    id: titleText

                    objectName: "agentTitle"
                    width: lines.width - elapsedText.width - 8
                    text: row.title
                    elide: Text.ElideRight
                    maximumLineCount: 1
                    color: root.foreground
                    font.pixelSize: row.kind === "command" ? Theme.type.meta.size : Theme.type.body.size
                    font.family: row.kind === "command" ? root.mono : Application.font.family
                    font.weight: row.kind === "command" ? Font.Normal : Font.Medium
                }

                Text {
                    id: summaryText

                    objectName: "agentSummary"
                    width: lines.width
                    visible: (row.kind === "subagent" || row.kind === "background") && text.length > 0
                    text: row.detail.split("\n")[0].trim()
                    elide: Text.ElideRight
                    maximumLineCount: 1
                    color: row.status === "failed" ? root.errorColor : root.muted
                    font.pixelSize: Theme.type.meta.size
                }

                Text {
                    id: metaText

                    objectName: "agentMeta"
                    width: lines.width
                    visible: row.kind === "subagent" && text.length > 0
                    text: [row.ended.length > 0 ? row.ended : row.statusLabel, row.modelName].filter(part => part.length > 0).join(" · ")
                    elide: Text.ElideRight
                    maximumLineCount: 1
                    color: root.muted
                    font.pixelSize: Theme.type.caption.size
                }
            }

            // The row's name says the state.
            StatusIcon {
                id: mark

                objectName: "agentMark"
                x: Theme.space.sm
                y: lines.y + Math.round((titleText.height - height) / 2)
                size: Theme.icon.sm
                agentState: row.agentState
                listRow: row
            }

            Text {
                id: elapsedText

                objectName: "agentElapsed"
                anchors.right: parent.right
                anchors.rightMargin: 8
                y: lines.y + Math.round((titleText.height - height) / 2)
                text: row.elapsed
                color: root.muted
                font.pixelSize: Theme.type.caption.size
            }
        }
    }
}
