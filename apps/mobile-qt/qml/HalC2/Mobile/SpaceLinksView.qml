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

    TabBar {
        id: tabs

        Layout.fillWidth: true
        currentIndex: view.tab === "outgoing" ? 0 : (view.tab === "dead" ? 2 : 1)

        TabButton {
            objectName: "spaceLinksTabOutgoing"
            text: qsTr("Outgoing (%1)").arg(Spaces.links.outgoing.count)
            onClicked: view.tab = "outgoing"
        }

        TabButton {
            objectName: "spaceLinksTabBacklinks"
            text: qsTr("Backlinks (%1)").arg(Spaces.links.backlinks.count)
            onClicked: view.tab = "backlinks"
        }

        TabButton {
            objectName: "spaceLinksTabDead"
            text: qsTr("Dead (%1)").arg(Spaces.links.deadCount)
            onClicked: view.tab = "dead"
        }
    }

    Label {
        objectName: "spaceLinksNote"
        Layout.fillWidth: true
        padding: 16
        visible: text !== ""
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

    ListView {
        objectName: "spaceLinksOutgoingList"
        visible: view.tab === "outgoing"
        Layout.fillWidth: true
        Layout.fillHeight: true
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
            onClicked: {
                if (!outRow.dead && outRow.targetPageId !== "")
                    view.screen.openPage(outRow.targetPageId);
                else
                    Shell.dispatch("space.openLink", {
                        targetPageId: outRow.targetPageId,
                        targetTitle: outRow.targetTitle || outRow.label
                    });
            }

            contentItem: ColumnLayout {
                id: outCol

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

    ListView {
        objectName: "spaceLinksBacklinksList"
        visible: view.tab === "backlinks"
        Layout.fillWidth: true
        Layout.fillHeight: true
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
                    view.screen.openPage(backRow.sourcePageId);
            }

            contentItem: ColumnLayout {
                id: backCol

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

    ListView {
        objectName: "spaceLinksDeadList"
        visible: view.tab === "dead"
        Layout.fillWidth: true
        Layout.fillHeight: true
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
                    view.screen.openPage(deadRow.sourcePageId);
            }

            contentItem: ColumnLayout {
                id: deadCol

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
