pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// What "/usage-limits" answers with, on the composer's top edge
// (`composer.usageLimits`): the rate-limit windows of each account the current
// provider's driver has, here and through hubs, as the environment last
// reported them, until dismissed or the next message. An account named by its
// email is scrambled until clicked.
Rectangle {
    id: card

    readonly property var limits: Shell.state.composer ? Shell.state.composer.usageLimits ?? null : null
    // One notice at a time above the composer (Shell.state.noticeStack,
    // NoticeStackController); no stack published means drawn on its own.
    readonly property var stack: Shell.state.noticeStack ?? null
    readonly property bool inFront: stack === null || stack.expanded === true || stack.front === "usageLimits"

    objectName: "composerUsageLimits"
    visible: limits !== null && inFront
    implicitHeight: visible ? column.implicitHeight + 16 : 0
    radius: Theme.radiusMd
    color: Theme.palette.color("surfaceOverlay", "#18181b")
    border.color: Theme.palette.color("border", "#27272a")
    border.width: 1

    function resets(iso) {
        // As the timeline says when a limit resets: "18:05", "tomorrow at 18:05".
        // Read again each minute too, so "tomorrow" turns to today at midnight.
        const at = Format.at(iso);
        Format.follow();
        Format.minute;
        return at ? qsTr("resets %1").arg(Threads.upcoming(at)) : "";
    }

    // An account's hub, name and plan; a name that is an email is scrambled
    // until clicked, the hub it came through still named.
    component Account: Item {
        id: named

        property var account: null
        readonly property bool sensitive: !!account && account.sensitive === true
        readonly property string source: account ? account.source ?? "" : ""
        readonly property string plan: account ? account.plan ?? "" : ""
        readonly property real redactedWidth: named.sensitive ? redactedAccount.implicitWidth : 0
        readonly property real sourceWidth: {
            if (!named.sensitive || named.source.length === 0)
                return 0;
            const avail = Math.max(0, named.width - redactedWidth);
            const planWanted = planLabel.implicitWidth;
            if (sourceLabel.implicitWidth + planWanted <= avail)
                return sourceLabel.implicitWidth;
            const half = Math.max(0, avail - Math.min(planWanted, avail / 2));
            return Math.min(sourceLabel.implicitWidth, half);
        }

        implicitWidth: named.sensitive
            ? (named.source.length > 0 ? sourceLabel.implicitWidth : 0) + redactedAccount.implicitWidth + planLabel.implicitWidth
            : plainLabel.implicitWidth
        implicitHeight: named.sensitive
            ? Math.max(sourceLabel.implicitHeight, redactedAccount.implicitHeight, planLabel.implicitHeight)
            : plainLabel.implicitHeight

        Label {
            id: plainLabel

            visible: !named.sensitive
            width: parent.width
            anchors.verticalCenter: parent.verticalCenter
            text: named.account ? (named.source.length > 0 ? named.source + " · " : "") + named.account.label + (named.plan.length > 0 ? " · " + named.plan : "") : ""
            elide: Text.ElideRight
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
        }

        Label {
            id: sourceLabel

            visible: named.sensitive && named.source.length > 0
            x: 0
            width: named.sourceWidth
            anchors.verticalCenter: parent.verticalCenter
            text: named.source + " · "
            elide: Text.ElideRight
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
        }

        RedactedText {
            id: redactedAccount

            objectName: "composerUsageLimitsAccount"
            visible: named.sensitive
            x: named.sourceWidth
            anchors.verticalCenter: parent.verticalCenter
            value: named.sensitive ? named.account.label : ""
            Accessible.name: qsTr("Toggle account label visibility")
            revealTip: qsTr("Click to reveal account")
            hideTip: qsTr("Click to hide account")
        }

        Label {
            id: planLabel

            visible: named.sensitive
            x: named.sourceWidth + named.redactedWidth
            width: Math.max(0, named.width - x)
            anchors.verticalCenter: parent.verticalCenter
            text: named.plan.length > 0 ? " · " + named.plan : ""
            elide: Text.ElideRight
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
        }
    }

    ColumnLayout {
        id: column

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: 8
        spacing: 4

        RowLayout {
            Layout.fillWidth: true
            spacing: 6

            Label {
                text: qsTr("Usage limits")
                color: Theme.palette.color("text", "#e4e4e7")
                font.pixelSize: Theme.type.body.size
                font.weight: Font.DemiBold
            }

            // Whose limits: the one account, or how many.
            Account {
                Layout.fillWidth: true
                account: card.limits ? card.limits.summary : null
            }

            ShellButton {
                objectName: "composerUsageLimitsDismiss"
                subtle: true
                iconName: "x"
                Accessible.name: qsTr("Dismiss usage limits")
                onClicked: Shell.dispatch("composer.usageLimits.dismiss")
            }
        }

        Repeater {
            model: card.limits ? card.limits.accounts : []

            delegate: Item {
                id: entry

                required property var modelData

                Layout.fillWidth: true
                implicitWidth: entryCol.implicitWidth
                implicitHeight: entryCol.implicitHeight

                ColumnLayout {
                    id: entryCol

                    width: parent.width
                    spacing: 2

                    // Each is named once there are several.
                    Account {
                        Layout.fillWidth: true
                        visible: card.limits.accounts.length > 1
                        account: entry.modelData
                    }

                    Label {
                        Layout.fillWidth: true
                        visible: text.length > 0
                        text: entry.modelData.notice
                        color: Theme.palette.color("textMuted", "#a1a1aa")
                        font.pixelSize: Theme.type.meta.size
                        wrapMode: Text.Wrap
                    }

                    Repeater {
                        model: entry.modelData.windows

                        delegate: RowLayout {
                            id: row

                            required property var modelData

                            Layout.fillWidth: true
                            spacing: 8

                            Label {
                                Layout.fillWidth: true
                                text: row.modelData.label
                                elide: Text.ElideRight
                                color: Theme.palette.color("text", "#e4e4e7")
                                font.pixelSize: Theme.type.meta.size
                            }

                            Label {
                                text: qsTr("%1% left").arg(Math.round(row.modelData.remainingPercent))
                                color: Theme.palette.color("text", "#e4e4e7")
                                font.pixelSize: Theme.type.meta.size
                            }

                            Label {
                                text: card.resets(row.modelData.resetsAt)
                                color: Theme.palette.color("textMuted", "#a1a1aa")
                                font.pixelSize: Theme.type.meta.size
                            }
                        }
                    }
                }
            }
        }

        Repeater {
            model: card.limits ? card.limits.notices : []

            delegate: Label {
                required property string modelData

                Layout.fillWidth: true
                text: modelData
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }
        }
    }
}
