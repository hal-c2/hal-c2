pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// Links for the open page (`Spaces.links`): outgoing links, backlinks, and
// dead links in the Space. Tapping a live link opens that page.
ColumnLayout {
    id: view

    required property Item screen
    property string tab: "backlinks"
    // A tab's share of the bar, read off the view: the bar's own width follows its tabs.
    readonly property real tabShare: (width - 2 * tabs.spacing) / 3

    objectName: "spaceLinksView"
    spacing: 0

    MobileBar {
        Layout.fillWidth: true
        title: qsTr("Links")
        canGoBack: true
        onBackRequested: view.screen.backRequested()

        MobileIconButton {
            objectName: "spaceLinksRefresh"
            iconName: "refresh-cw"
            label: qsTr("Refresh links")
            onClicked: Shell.dispatch("space.links.refresh", {})
        }
    }

    // A tab is as wide as its words, and the bar scrolls once they do not fit.
    TabBar {
        id: tabs

        Layout.fillWidth: true
        currentIndex: view.tab === "outgoing" ? 0 : (view.tab === "dead" ? 2 : 1)

        TabButton {
            objectName: "spaceLinksTabOutgoing"
            width: Math.max(implicitWidth, view.tabShare)
            font.pixelSize: Math.round(14 * Theme.fontScale)
            text: qsTr("Outgoing (%1)").arg(Spaces.links.outgoing.count)
            onClicked: view.tab = "outgoing"
        }

        TabButton {
            objectName: "spaceLinksTabBacklinks"
            width: Math.max(implicitWidth, view.tabShare)
            font.pixelSize: Math.round(14 * Theme.fontScale)
            text: qsTr("Backlinks (%1)").arg(Spaces.links.backlinks.count)
            onClicked: view.tab = "backlinks"
        }

        TabButton {
            objectName: "spaceLinksTabDead"
            width: Math.max(implicitWidth, view.tabShare)
            font.pixelSize: Math.round(14 * Theme.fontScale)
            text: qsTr("Dead (%1)").arg(Spaces.links.deadCount)
            onClicked: view.tab = "dead"
        }
    }

    Label {
        objectName: "spaceLinksNote"
        Layout.fillWidth: true
        padding: 16
        visible: text !== ""
        horizontalAlignment: Text.AlignHCenter
        wrapMode: Text.Wrap
        color: Theme.palette.color("textMuted", "#a1a1aa")
        font.pixelSize: Math.round(14 * Theme.fontScale)
        text: {
            if (Spaces.links.failed)
                return qsTr("Links could not be loaded.");
            // A refresh keeps what is shown; only an empty list says it is loading.
            const rows = view.tab === "outgoing" ? Spaces.links.outgoing : view.tab === "backlinks" ? Spaces.links.backlinks : Spaces.links.deadLinks;
            if (rows.count > 0)
                return "";
            if (Spaces.links.loading)
                return qsTr("Loading links\u2026");
            if (view.tab === "outgoing")
                return qsTr("No outgoing links on this page.");
            if (view.tab === "backlinks")
                return qsTr("No pages link here yet.");
            return qsTr("No dead links in this Space.");
        }
    }

    // The picked tab's list; the room is there while a note stands over it too.
    Item {
        Layout.fillWidth: true
        Layout.fillHeight: true

        ListView {
            objectName: "spaceLinksOutgoingList"
            visible: view.tab === "outgoing"
            anchors.fill: parent
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            model: Spaces.links.outgoing

            delegate: ItemDelegate {
                id: outRow

                required property int index
                required property string kind
                required property string raw
                required property string label
                required property string targetPageId
                required property string targetTitle
                required property bool dead
                required property string reason

                objectName: "spaceOutgoingLink:" + index
                width: ListView.view.width
                Accessible.name: qsTr("%1, %2").arg(outTitle.text).arg(outDetail.text)
                implicitHeight: Math.max(56, outCol.implicitHeight + 16)
                leftPadding: 16
                rightPadding: 16
                topPadding: 8
                bottomPadding: 8
                // By the title the MC resolved, never the label: a dead page link's
                // label may be another page's title.
                onClicked: view.screen.openLink(outRow.targetPageId, outRow.targetTitle)

                contentItem: Item {
                    implicitHeight: outCol.implicitHeight

                    ColumnLayout {
                        id: outCol

                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 2

                        Label {
                            id: outTitle

                            Layout.fillWidth: true
                            text: outRow.targetTitle !== "" ? outRow.targetTitle : (outRow.label !== "" ? outRow.label : outRow.raw)
                            elide: Text.ElideRight
                            color: outRow.dead ? Theme.palette.color("error", "#ef4444") : Theme.palette.color("text", "#f4f4f5")
                            font.pixelSize: Math.round(15 * Theme.fontScale)
                        }

                        Label {
                            id: outDetail

                            Layout.fillWidth: true
                            text: outRow.dead
                                ? (outRow.reason === "trashed" ? qsTr("In trash") : qsTr("Missing page"))
                                : outRow.kind
                            elide: Text.ElideRight
                            color: Theme.palette.color("textMuted", "#a1a1aa")
                            font.pixelSize: Math.round(13 * Theme.fontScale)
                        }
                    }
                }
            }
        }

        ListView {
            objectName: "spaceLinksBacklinksList"
            visible: view.tab === "backlinks"
            anchors.fill: parent
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            model: Spaces.links.backlinks

            delegate: ItemDelegate {
                id: backRow

                required property int index
                required property string sourcePageId
                required property string sourceTitle
                required property string snippet

                objectName: "spaceBacklink:" + index
                width: ListView.view.width
                Accessible.name: backRow.snippet !== "" ? qsTr("%1, %2").arg(backRow.sourceTitle).arg(backRow.snippet) : backRow.sourceTitle
                implicitHeight: Math.max(56, backCol.implicitHeight + 16)
                leftPadding: 16
                rightPadding: 16
                topPadding: 8
                bottomPadding: 8
                onClicked: {
                    if (backRow.sourcePageId !== "")
                        view.screen.openLink(backRow.sourcePageId, backRow.sourceTitle);
                }

                contentItem: Item {
                    implicitHeight: backCol.implicitHeight

                    ColumnLayout {
                        id: backCol

                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 2

                        Label {
                            Layout.fillWidth: true
                            text: backRow.sourceTitle
                            elide: Text.ElideRight
                            font.pixelSize: Math.round(15 * Theme.fontScale)
                        }

                        Label {
                            Layout.fillWidth: true
                            visible: backRow.snippet !== ""
                            text: backRow.snippet
                            elide: Text.ElideRight
                            maximumLineCount: 2
                            wrapMode: Text.Wrap
                            color: Theme.palette.color("textMuted", "#a1a1aa")
                            font.pixelSize: Math.round(13 * Theme.fontScale)
                        }
                    }
                }
            }
        }

        ListView {
            objectName: "spaceLinksDeadList"
            visible: view.tab === "dead"
            anchors.fill: parent
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            model: Spaces.links.deadLinks

            delegate: ItemDelegate {
                id: deadRow

                required property int index
                required property string sourcePageId
                required property string sourceTitle
                required property string raw
                required property string label
                required property string targetTitle
                required property string reason

                objectName: "spaceDeadLink:" + index
                width: ListView.view.width
                Accessible.name: qsTr("%1, %2").arg(deadRow.sourceTitle).arg(deadDetail.text)
                implicitHeight: Math.max(56, deadCol.implicitHeight + 16)
                leftPadding: 16
                rightPadding: 16
                topPadding: 8
                bottomPadding: 8
                onClicked: {
                    if (deadRow.sourcePageId !== "")
                        view.screen.openLink(deadRow.sourcePageId, deadRow.sourceTitle);
                }

                contentItem: Item {
                    implicitHeight: deadCol.implicitHeight

                    ColumnLayout {
                        id: deadCol

                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 2

                        Label {
                            Layout.fillWidth: true
                            text: deadRow.sourceTitle
                            elide: Text.ElideRight
                            font.pixelSize: Math.round(15 * Theme.fontScale)
                        }

                        Label {
                            id: deadDetail

                            Layout.fillWidth: true
                            text: qsTr("%1 \u00b7 %2").arg(deadRow.targetTitle !== "" ? deadRow.targetTitle : (deadRow.label !== "" ? deadRow.label : deadRow.raw)).arg(deadRow.reason === "trashed" ? qsTr("In trash") : qsTr("Missing"))
                            elide: Text.ElideRight
                            color: Theme.palette.color("error", "#ef4444")
                            font.pixelSize: Math.round(13 * Theme.fontScale)
                        }
                    }
                }
            }
        }
    }
}
