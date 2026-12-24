pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// This machine's cluster, a native settings page (ClusterController publishes
// `cluster`): its members, an invite link for another machine, joining another
// machine's cluster with its link, removing a member, and sending the version
// this machine runs to the members on another one.
Rectangle {
    id: page

    readonly property var model: Shell.state.cluster ?? null
    readonly property var status: model ? model.status : null
    readonly property bool clustered: status !== null && status.clustered === true
    readonly property var invite: model ? model.invite : null
    readonly property var notice: model ? model.notice : null
    readonly property bool busy: model !== null && model.busy
    // The session cannot manage the cluster: the page explains and locks what it would do.
    readonly property bool needsAdmin: model !== null && model.needsAdmin === true
    readonly property bool canChange: !busy && !needsAdmin
    readonly property string busyReason: qsTr("Wait for the last change to finish")
    readonly property string lockedReason: needsAdmin ? qsTr("Only an admin session can change the cluster") : busyReason
    // Connected members that run another version than this machine.
    readonly property var behind: clustered ? status.members.filter(m => m.connected && m.version && m.version !== status.version) : []
    readonly property color foreground: Theme.palette.color("ink", "#e4e4e7")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")

    color: Theme.palette.color("canvas", "#0b0b0d")

    component Heading: Label {
        Layout.fillWidth: true
        Layout.topMargin: Theme.space.md
        color: page.foreground
        font.pixelSize: Theme.type.title.size
        font.weight: Font.DemiBold
        wrapMode: Text.Wrap
    }

    component Note: Label {
        Layout.fillWidth: true
        color: page.muted
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    component MemberRow: Item {
        id: memberRow

        required property string label
        required property string detail
        property string memberId: ""
        // Switched off: kept, cut off from the cluster until switched on.
        property bool off: false

        Layout.fillWidth: true
        implicitWidth: line.implicitWidth
        implicitHeight: line.implicitHeight

        GridLayout {
            id: line

            width: parent.width
            columns: Pages.stacks(memberRow.width, memberControls.lineWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.sm
            rowSpacing: Theme.space.xs

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                Label {
                    Layout.fillWidth: true
                    text: memberRow.label
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    wrapMode: Text.Wrap
                }

                Label {
                    Layout.fillWidth: true
                    text: memberRow.detail
                    color: page.muted
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            SettingsControls {
                id: memberControls

                visible: memberRow.memberId.length > 0
                Layout.fillWidth: line.columns === 1
                Layout.preferredWidth: lineWidth

                ShellSwitch {
                    objectName: "clusterMemberSwitch"
                    visible: memberRow.memberId.length > 0
                    enabled: page.canChange
                    checked: !memberRow.off
                    Accessible.name: qsTr("Switch %1 on or off").arg(memberRow.label)
                    onToggled: Shell.dispatch("cluster.switch", {
                        id: memberRow.memberId,
                        on: checked
                    })
                }

                ShellButton {
                    visible: memberRow.memberId.length > 0
                    subtle: true
                    enabled: !page.busy
                    disabledReason: page.busyReason
                    text: qsTr("Remove")
                    Accessible.name: qsTr("Remove %1 from the cluster").arg(memberRow.label)
                    onClicked: Shell.dispatch("cluster.remove", {
                        id: memberRow.memberId
                    })
                }
            }
        }
    }

    Flickable {
        id: flick

        anchors.fill: parent
        contentHeight: column.implicitHeight + 2 * Theme.space.xl
        clip: true
        boundsBehavior: Flickable.StopAtBounds

        ColumnLayout {
            id: column

            x: Pages.columnX(flick.width, Theme.space.xl)
            y: Theme.space.xl
            width: Pages.columnWidth(flick.width, Theme.space.xl)
            spacing: Theme.space.sm

            SettingsBreadcrumb {
                Layout.fillWidth: true
                section: qsTr("Cluster")
            }

            Note {
                text: qsTr("Your machines share one sidebar, and threads move between them.")
            }

            Label {
                objectName: "clusterNotice"
                Layout.fillWidth: true
                Layout.topMargin: Theme.space.xs
                visible: page.notice !== null
                text: page.notice ? page.notice.text : ""
                color: page.notice && page.notice.kind === "error" ? Theme.palette.color("errorForeground", "#f87171") : Theme.palette.color("success", "#22c55e")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            Heading {
                text: qsTr("Machines")
            }

            Note {
                objectName: "clusterNeedsAdmin"
                visible: page.needsAdmin
                text: qsTr("Managing the cluster needs an administrator session. Pair this desktop with a link that grants Manage access.")
            }

            Note {
                visible: page.status === null && !page.needsAdmin
                text: page.model && page.model.error ? page.model.error : qsTr("Reading…")
            }

            Note {
                visible: page.status !== null && !page.clustered
                text: page.status && !page.clustered ? page.status.reason : ""
            }

            MemberRow {
                visible: page.clustered
                label: page.clustered ? page.status.label : ""
                detail: qsTr("this machine")
            }

            Repeater {
                model: page.clustered ? page.status.members : []

                delegate: MemberRow {
                    required property var modelData
                    label: modelData.label
                    detail: {
                        const state = modelData.off ? qsTr("off") : modelData.connected ? qsTr("connected") : qsTr("offline");
                        const other = modelData.version && modelData.version !== page.status.version;
                        return other ? qsTr("%1, on %2").arg(state).arg(modelData.version) : state;
                    }
                    memberId: modelData.id
                    off: modelData.off === true
                }
            }

            Note {
                visible: page.behind.length > 0
                text: qsTr("This machine runs %1. The others can take it from here.").arg(page.clustered ? page.status.version : "")
            }

            ShellButton {
                objectName: "clusterUpdate"
                Layout.maximumWidth: column.width
                visible: page.behind.length > 0
                enabled: page.canChange
                disabledReason: page.lockedReason
                text: qsTr("Send this version to the other machines")
                onClicked: Shell.dispatch("cluster.update")
            }

            Note {
                visible: page.clustered && page.status.members.length === 0
                text: qsTr("No other machines yet. Invite one below.")
            }

            Heading {
                text: qsTr("Invite a machine")
            }

            Note {
                text: qsTr("The link is good once and copied when made. Open it on the other machine's Cluster settings.")
            }

            SettingsControls {
                Layout.fillWidth: true

                ShellButton {
                    objectName: "clusterInvite"
                    primary: true
                    enabled: page.canChange
                    disabledReason: page.lockedReason
                    text: qsTr("Make an invite")
                    onClicked: Shell.dispatch("cluster.invite")
                }

                ShellButton {
                    objectName: "clusterInviteTailscale"
                    enabled: page.canChange
                    disabledReason: page.lockedReason
                    text: qsTr("Invite over Tailscale")
                    onClicked: Shell.dispatch("cluster.invite", {
                        tailscale: true
                    })
                }
            }

            RowLayout {
                Layout.fillWidth: true
                visible: page.invite !== null
                spacing: Theme.space.sm

                ShellTextField {
                    objectName: "clusterInviteLink"
                    Layout.fillWidth: true
                    readOnly: true
                    selectByMouse: true
                    text: page.invite ? page.invite.link : ""
                }

                ShellButton {
                    text: qsTr("Copy")
                    onClicked: Shell.dispatch("cluster.invite.copy")
                }
            }

            Heading {
                text: qsTr("Join another machine's cluster")
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.sm

                ShellTextField {
                    id: joinLink
                    objectName: "clusterJoinLink"
                    Layout.fillWidth: true
                    enabled: !page.needsAdmin
                    placeholderText: qsTr("Invite link from the other machine…")
                    Accessible.name: qsTr("Invite link from the other machine")
                    onAccepted: join.clicked()
                }

                ShellButton {
                    id: join
                    objectName: "clusterJoin"
                    enabled: page.canChange
                    disabledReason: page.lockedReason
                    text: qsTr("Join")
                    onClicked: {
                        Shell.dispatch("cluster.join", {
                            link: joinLink.text
                        });
                        if (joinLink.text.trim().length > 0) joinLink.clear();
                    }
                }
            }
        }
    }
}
