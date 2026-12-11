pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import HalC2.Shell

// The open page's backlinks and outgoing links, plus dead links across the
// Space (`Spaces.links`), in a column beside the page like SpaceHistoryPanel.
Rectangle {
    id: panel

    objectName: "spaceLinksPanel"

    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color lineColor: Theme.palette.color("border", "#27272a")
    readonly property color raised: Theme.palette.color("surfaceRaised", "#18181b")
    readonly property color accent: Theme.palette.color("accent", "#3b82f6")
    readonly property color danger: Theme.palette.color("error", "#ef4444")

    color: Theme.palette.color("surface", "#09090b")

    function kindLabel(kind) {
        if (kind === "subpage_link")
            return qsTr("Subpage");
        if (kind === "page_link")
            return qsTr("Page link");
        return qsTr("Wikilink");
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 12
        spacing: 10

        RowLayout {
            Layout.fillWidth: true
            spacing: Theme.space.sm

            ShellButton {
                objectName: "spaceLinksClose"
                subtle: true
                iconName: "x"
                Accessible.name: qsTr("Hide links")
                onClicked: Shell.dispatch("space.links.close", {})
            }

            Text {
                Layout.fillWidth: true
                text: qsTr("Links")
                color: panel.foreground
                font.pixelSize: Theme.type.title.size
                font.weight: Font.DemiBold
            }

            ShellButton {
                objectName: "spaceLinksRefresh"
                subtle: true
                iconName: "rotate-ccw"
                Accessible.name: qsTr("Refresh links")
                onClicked: Shell.dispatch("space.links.refresh", {})
            }
        }

        Text {
            objectName: "spaceLinksStatus"
            Layout.fillWidth: true
            visible: text !== ""
            wrapMode: Text.Wrap
            text: {
                if (Spaces.links.failed)
                    return qsTr("Links could not be loaded.");
                if (Spaces.links.loading && Spaces.links.outgoing.count === 0 && Spaces.links.backlinks.count === 0)
                    return qsTr("Loading links\u2026");
                return "";
            }
            color: panel.muted
            font.pixelSize: Theme.type.caption.size
        }

        Flickable {
            id: scroller

            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            contentWidth: width
            contentHeight: body.implicitHeight
            boundsBehavior: Flickable.StopAtBounds

            ColumnLayout {
                id: body

                width: scroller.width
                spacing: 14

                // --- Backlinks ---
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 6

                    Text {
                        objectName: "spaceBacklinksHeading"
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: qsTr("Backlinks (%1)").arg(Spaces.links.backlinks.count)
                        color: panel.muted
                        font.pixelSize: Theme.type.caption.size
                        font.weight: Font.DemiBold
                    }

                    Text {
                        Layout.fillWidth: true
                        visible: Spaces.links.backlinks.count === 0 && !Spaces.links.loading
                        text: qsTr("No pages link here yet.")
                        color: panel.muted
                        font.pixelSize: Theme.type.caption.size
                    }

                    Repeater {
                        model: Spaces.links.backlinks

                        delegate: Rectangle {
                            id: backRow

                            required property int index
                            required property string sourcePageId
                            required property string sourceTitle
                            required property string kind
                            required property string snippet

                            objectName: "spaceBacklinkRow:" + index
                            Layout.fillWidth: true
                            implicitHeight: backContent.implicitHeight + 14
                            radius: Theme.radiusMd
                            color: panel.raised
                            border.color: backArea.containsMouse || activeFocus ? panel.accent : panel.lineColor
                            activeFocusOnTab: true
                            Keys.onReturnPressed: backArea.clicked(null)
                            Keys.onEnterPressed: backArea.clicked(null)
                            Keys.onSpacePressed: backArea.clicked(null)

                            MouseArea {
                                id: backArea

                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                Accessible.role: Accessible.Button
                                Accessible.name: qsTr("Open %1").arg(backRow.sourceTitle)
                                Accessible.onPressAction: clicked(null)
                                onClicked: Shell.dispatch("space.openLink", { targetPageId: backRow.sourcePageId, targetTitle: backRow.sourceTitle })
                            }

                            ColumnLayout {
                                id: backContent

                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.margins: 7
                                spacing: 3

                                RowLayout {
                                    Layout.fillWidth: true
                                    spacing: 6

                                    Text {
                                        Layout.fillWidth: true
                                        text: backRow.sourceTitle
                                        elide: Text.ElideRight
                                        color: panel.foreground
                                        font.pixelSize: Theme.type.body.size
                                        font.weight: Font.Medium
                                    }

                                    Text {
                                        text: panel.kindLabel(backRow.kind)
                                        color: panel.muted
                                        font.pixelSize: Theme.type.caption.size
                                    }
                                }

                                Text {
                                    Layout.fillWidth: true
                                    visible: backRow.snippet !== ""
                                    text: backRow.snippet
                                    wrapMode: Text.Wrap
                                    maximumLineCount: 2
                                    elide: Text.ElideRight
                                    color: panel.muted
                                    font.pixelSize: Theme.type.caption.size
                                }
                            }
                        }
                    }
                }

                // --- Outgoing links ---
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 6

                    Text {
                        objectName: "spaceOutgoingHeading"
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: qsTr("Outgoing links (%1)").arg(Spaces.links.outgoing.count)
                        color: panel.muted
                        font.pixelSize: Theme.type.caption.size
                        font.weight: Font.DemiBold
                    }

                    Text {
                        Layout.fillWidth: true
                        visible: Spaces.links.outgoing.count === 0 && !Spaces.links.loading
                        text: qsTr("This page has no outgoing links.")
                        color: panel.muted
                        font.pixelSize: Theme.type.caption.size
                    }

                    Repeater {
                        model: Spaces.links.outgoing

                        delegate: Rectangle {
                            id: outRow

                            required property int index
                            required property string kind
                            required property string raw
                            required property string label
                            required property string targetPageId
                            required property string targetTitle
                            required property bool dead
                            required property string reason

                            objectName: "spaceOutgoingRow:" + index
                            Layout.fillWidth: true
                            implicitHeight: outContent.implicitHeight + 14
                            radius: Theme.radiusMd
                            color: panel.raised
                            border.color: outRow.dead ? panel.danger : outArea.containsMouse || activeFocus ? panel.accent : panel.lineColor
                            activeFocusOnTab: true
                            Keys.onReturnPressed: outArea.clicked(null)
                            Keys.onEnterPressed: outArea.clicked(null)
                            Keys.onSpacePressed: outArea.clicked(null)

                            MouseArea {
                                id: outArea

                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                Accessible.role: Accessible.Button
                                Accessible.name: outRow.dead ? qsTr("Dead link %1").arg(outRow.raw) : qsTr("Open %1").arg(outRow.targetTitle)
                                Accessible.onPressAction: clicked(null)
                                // By the title the MC resolved, never the label: a dead page
                                // link's label may be another page's title.
                                onClicked: Shell.dispatch("space.openLink", { targetPageId: outRow.targetPageId, targetTitle: outRow.targetTitle })
                            }

                            ColumnLayout {
                                id: outContent

                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.margins: 7
                                spacing: 3

                                RowLayout {
                                    Layout.fillWidth: true
                                    spacing: 6

                                    Text {
                                        Layout.fillWidth: true
                                        text: outRow.targetTitle !== "" ? outRow.targetTitle : (outRow.label !== "" ? outRow.label : outRow.raw)
                                        elide: Text.ElideRight
                                        color: outRow.dead ? panel.danger : panel.foreground
                                        font.pixelSize: Theme.type.body.size
                                        font.weight: Font.Medium
                                    }

                                    Text {
                                        text: outRow.dead ? (outRow.reason === "trashed" ? qsTr("Trashed") : qsTr("Missing")) : panel.kindLabel(outRow.kind)
                                        color: outRow.dead ? panel.danger : panel.muted
                                        font.pixelSize: Theme.type.caption.size
                                    }
                                }
                            }
                        }
                    }
                }

                // --- Dead links in Space ---
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 6

                    Text {
                        objectName: "spaceDeadLinksHeading"
                        Layout.fillWidth: true
                        elide: Text.ElideRight
                        text: qsTr("Dead links in Space (%1)").arg(Spaces.links.deadCount)
                        color: Spaces.links.deadCount > 0 ? panel.danger : panel.muted
                        font.pixelSize: Theme.type.caption.size
                        font.weight: Font.DemiBold
                    }

                    Text {
                        Layout.fillWidth: true
                        visible: Spaces.links.deadCount === 0 && !Spaces.links.loading
                        text: qsTr("No dead links in this Space.")
                        color: panel.muted
                        font.pixelSize: Theme.type.caption.size
                    }

                    Repeater {
                        model: Spaces.links.deadLinks

                        delegate: Rectangle {
                            id: deadRow

                            required property int index
                            required property string sourcePageId
                            required property string sourceTitle
                            required property string raw
                            required property string label
                            required property string reason

                            objectName: "spaceDeadLinkRow:" + index
                            Layout.fillWidth: true
                            implicitHeight: deadContent.implicitHeight + 14
                            radius: Theme.radiusMd
                            color: panel.raised
                            border.color: deadArea.containsMouse || activeFocus ? panel.danger : panel.lineColor
                            activeFocusOnTab: true
                            Keys.onReturnPressed: deadArea.clicked(null)
                            Keys.onEnterPressed: deadArea.clicked(null)
                            Keys.onSpacePressed: deadArea.clicked(null)

                            MouseArea {
                                id: deadArea

                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                Accessible.role: Accessible.Button
                                Accessible.name: qsTr("Open %1, which links to %2").arg(deadRow.sourceTitle, deadRow.raw)
                                Accessible.onPressAction: clicked(null)
                                onClicked: Shell.dispatch("space.openLink", { targetPageId: deadRow.sourcePageId, targetTitle: deadRow.sourceTitle })
                            }

                            ColumnLayout {
                                id: deadContent

                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.top: parent.top
                                anchors.margins: 7
                                spacing: 3

                                RowLayout {
                                    Layout.fillWidth: true
                                    spacing: 6

                                    Text {
                                        Layout.fillWidth: true
                                        text: deadRow.sourceTitle
                                        elide: Text.ElideRight
                                        color: panel.foreground
                                        font.pixelSize: Theme.type.body.size
                                        font.weight: Font.Medium
                                    }

                                    Text {
                                        text: deadRow.reason === "trashed" ? qsTr("Trashed") : qsTr("Missing")
                                        color: panel.danger
                                        font.pixelSize: Theme.type.caption.size
                                    }
                                }

                                Text {
                                    Layout.fillWidth: true
                                    text: deadRow.label !== "" ? deadRow.label : deadRow.raw
                                    elide: Text.ElideRight
                                    color: panel.muted
                                    font.pixelSize: Theme.type.caption.size
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
