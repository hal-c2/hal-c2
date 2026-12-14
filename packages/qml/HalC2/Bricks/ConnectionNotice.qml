import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// What the window's connection is up to while it is not plainly live, as one
// icon and a word that move while something is under way: the window's own
// connection (ConnectionHealthController's `connection`: connecting,
// reconnecting, offline, needs pairing, or blocked), else the active thread's
// computer when it is another of the cluster's and down (`threadComputer`),
// else calls the MC is slow to answer (`slowRequests`), else a server behind
// this app. These are states, not news, so none is a toast or a banner: the
// chip stays small until it is over. Hovering it gives a rich tooltip with
// all of them; clicking opens a panel with what the user can do. A reconnect
// still settling shows nothing. Children go in the panel's row of actions.
Item {
    id: notice

    readonly property var model: Shell.state.connection ?? null
    readonly property var warning: model ? model.versionWarning : null
    readonly property bool troubled: model !== null && model.phase !== "connected" && model.title.length > 0 && !model.settling
    // The active thread's computer, down; the window's own trouble speaks for it.
    readonly property var computer: {
        const c = Shell.state.threadComputer ?? null;
        return c !== null && c.kind.length > 0 && !troubled ? c : null;
    }
    // The MC's calls that have waited too long, while the connection is up.
    readonly property var slow: troubled ? null : Shell.state.slowRequests ?? null
    // What the chip shows: the first of these that holds.
    readonly property string source: troubled ? "connection" : computer !== null ? "computer" : slow !== null ? "slow" : warning !== null ? "version" : ""
    readonly property bool shown: source.length > 0
    // Whether the panel is open: the user clicked the icon.
    property bool open: false
    // The chip at the notice's trailing edge, the panel opening under it
    // from there: a layout that puts it in a toolbar, beside its buttons.
    // Else it is centred.
    property bool atEnd: false
    // The widest the opened panel may be: the parent's width less margins,
    // unless the layout leaves it less room (a toolbar's, before its buttons).
    property real maximumWidth: parent ? parent.width - 32 : 520
    // The widest the closed chip may be, its word eliding past it: the
    // opened panel's room unless the layout keeps some of it for others.
    property real chipMaximumWidth: maximumWidth
    // The closed chip's size, for a layout that makes room for it.
    readonly property real chipWidth: chip.implicitWidth
    readonly property real chipHeight: chip.implicitHeight
    default property alias actions: extra.data

    // The chip's word.
    readonly property string word: {
        switch (source) {
        case "connection":
            return model.status;
        case "computer":
            return computer.title;
        case "slow":
            return slow.requests.length === 1 ? qsTr("1 slow request") : qsTr("%1 slow requests").arg(slow.requests.length);
        default:
            return qsTr("Server behind");
        }
    }

    readonly property string icon: {
        switch (source) {
        case "connection":
            switch (model.state) {
            case "connecting":
                return "circle-dashed";
            case "retrying":
                return "refresh-cw";
            case "offline":
                return "cloud";
            case "needsPairing":
                return "lock";
            default:
                return "octagon-alert";
            }
        case "computer":
            return computer.kind === "offline" ? "server" : "refresh-cw";
        case "slow":
            return "timer";
        default:
            return "circle-arrow-up";
        }
    }
    // Spinning while it tries again, breathing while it waits; still when the
    // user has to act.
    readonly property string motion: {
        switch (source) {
        case "connection":
            return model.state === "connecting" || model.state === "retrying" ? "spin" : model.state === "offline" ? "pulse" : "none";
        case "computer":
            return computer.kind === "offline" ? "none" : "spin";
        case "slow":
            return "pulse";
        default:
            return "none";
        }
    }
    readonly property color tint: {
        const muted = Theme.palette.color("textMuted", "#a1a1aa");
        const warn = Theme.palette.color("warning", "#f59e0b");
        switch (source) {
        case "connection":
            return model.state === "connecting" || model.state === "offline" ? muted : model.state === "retrying" ? warn : Theme.palette.color("error", "#ef4444");
        case "computer":
            return computer.kind === "updating" ? Theme.palette.color("accent", "#3b82f6") : warn;
        case "slow":
            return warn;
        default:
            return muted;
        }
    }

    function escaped(text) {
        return String(text ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
    }
    function faint(text) {
        return "<font color=\"" + Theme.palette.color("textMuted", "#a1a1aa") + "\">" + escaped(text) + "</font>";
    }
    // Every state that holds, in the chip's order: a title, its detail, and
    // further lines, each as rich text and plain.
    readonly property var sections: {
        const all = [];
        if (troubled)
            all.push({
                title: model.title,
                detail: model.detail,
                lines: model.state === "retrying" || model.state === "offline" ? [qsTr("What was loaded stays readable until the connection returns.")].map(t => ({ html: faint(t), plain: t })) : []
            });
        if (computer !== null)
            all.push({
                title: computer.title,
                detail: computer.detail,
                lines: computer.canReconnect || computer.canDisconnect ? [qsTr("Click for what you can do.")].map(t => ({ html: faint(t), plain: t })) : []
            });
        if (slow !== null) {
            // At most this many slow calls are named; the panel has all.
            const named = 5;
            const lines = slow.requests.slice(0, named).map(r => ({
                html: "<tt>" + escaped(r.method) + "</tt> " + faint(r.environment + " · " + r.started),
                plain: r.method + " " + r.environment + " · " + r.started
            }));
            if (slow.requests.length > named) {
                const more = qsTr("and %1 more").arg(slow.requests.length - named);
                lines.push({ html: faint(more), plain: more });
            }
            all.push({ title: slow.title, detail: slow.description, lines: lines });
        }
        if (warning !== null)
            all.push({ title: qsTr("Server behind"), detail: warning.text, lines: [] });
        return all;
    }
    // What hovering the chip says, as rich text.
    readonly property string tip: sections.map(s => ["<b>" + escaped(s.title) + "</b>"].concat(s.detail && s.detail.length > 0 ? [escaped(s.detail)] : [], s.lines.map(l => l.html)).join("<br>")).join("<br><br>")
    // The same, plain, for assistive technology.
    readonly property string plainTip: sections.map(s => [s.title].concat(s.detail && s.detail.length > 0 ? [s.detail] : [], s.lines.map(l => l.plain)).join("\n")).join("\n\n")

    objectName: "connectionNotice"
    visible: shown
    onVisibleChanged: if (!visible)
        open = false
    anchors.horizontalCenter: atEnd ? undefined : parent.horizontalCenter
    y: 12
    // Never wider than maximumWidth, closed (the chip's word elides) or open.
    width: open ? Math.min(maximumWidth, Math.max(chip.implicitWidth, 520)) : chip.implicitWidth
    height: open ? chip.height + 8 + panel.height : chip.height

    // The icon and its word.
    AbstractButton {
        id: chip

        objectName: "connectionNoticeButton"
        anchors.horizontalCenter: notice.atEnd ? undefined : parent.horizontalCenter
        anchors.right: notice.atEnd ? parent.right : undefined
        implicitWidth: Math.min(chipRow.implicitWidth + 20, Math.max(0, notice.chipMaximumWidth))
        implicitHeight: chipRow.implicitHeight + 10
        hoverEnabled: true
        Accessible.name: notice.plainTip
        onClicked: notice.open = !notice.open

        ToolTip.visible: hovered && !notice.open
        ToolTip.delay: 300
        ToolTip.text: notice.tip

        background: Rectangle {
            radius: height / 2
            color: Theme.palette.color("surfaceOverlay", "#18181b")
            border.color: chip.visualFocus ? Theme.palette.color("focus", "#3b82f6") : chip.hovered || notice.open ? notice.tint : Theme.palette.color("border", "#27272a")
            border.width: chip.visualFocus ? 2 : 1
        }

        contentItem: Item {
            RowLayout {
                id: chipRow

                anchors.centerIn: parent
                spacing: Theme.space.sm

                StatusIcon {
                    id: chipIcon

                    objectName: "connectionNoticeIcon"
                    name: notice.icon
                    size: Theme.icon.md
                    color: notice.tint
                    motion: notice.motion
                }

                // A long word (a computer's long name) elides to the room
                // the chip has; the tooltip has it whole.
                Label {
                    objectName: "connectionNoticeStatus"
                    Layout.maximumWidth: Math.max(0, notice.chipMaximumWidth - 20 - chipIcon.implicitWidth - chipRow.spacing)
                    elide: Text.ElideRight
                    text: notice.word
                    font.pixelSize: Theme.type.meta.size
                    color: Theme.palette.color("text", "#e4e4e7")
                }
            }
        }
    }

    Rectangle {
        id: panel

        anchors.top: chip.bottom
        anchors.topMargin: 8
        width: parent.width
        height: content.implicitHeight + 24
        visible: notice.open
        radius: Theme.radiusMd
        color: Theme.palette.color("surfaceOverlay", "#18181b")
        border.color: notice.source === "version" ? Theme.palette.color("border", "#27272a") : notice.tint
        border.width: 1

        ColumnLayout {
            id: content

            anchors.fill: parent
            anchors.margins: 12
            spacing: 8

            Label {
                objectName: "connectionNoticeTitle"
                Layout.fillWidth: true
                visible: text.length > 0
                text: notice.source === "connection" ? notice.model.title : notice.source === "computer" ? notice.computer.title : notice.source === "slow" ? notice.slow.title : ""
                font.weight: Font.DemiBold
                font.pixelSize: Theme.type.body.size
                color: Theme.palette.color("text", "#e4e4e7")
                wrapMode: Text.Wrap
            }

            Label {
                objectName: "connectionNoticeDetail"
                Layout.fillWidth: true
                visible: text.length > 0
                text: notice.source === "connection" ? notice.model.detail : notice.source === "computer" ? notice.computer.detail : notice.source === "slow" ? notice.slow.description : notice.warning ? notice.warning.text : ""
                font.pixelSize: Theme.type.meta.size
                color: Theme.palette.color("textMuted", "#a1a1aa")
                wrapMode: Text.Wrap
            }

            // What still works meanwhile: the threads already loaded.
            Label {
                objectName: "connectionNoticeCached"
                Layout.fillWidth: true
                visible: notice.troubled && notice.model !== null && (notice.model.state === "retrying" || notice.model.state === "offline")
                text: qsTr("What was loaded stays readable until the connection returns.")
                font.pixelSize: Theme.type.meta.size
                color: Theme.palette.color("textMuted", "#a1a1aa")
                wrapMode: Text.Wrap
            }

            // Each slow call by its method, environment and when it started;
            // a long list scrolls inside the panel.
            ListView {
                objectName: "connectionSlowRequests"
                Layout.fillWidth: true
                Layout.preferredHeight: Math.min(contentHeight, 240)
                visible: count > 0
                clip: true
                interactive: contentHeight > height
                boundsBehavior: Flickable.StopAtBounds
                spacing: 4
                model: notice.source === "slow" ? notice.slow.requests : []
                ScrollBar.vertical: ScrollBar {
                    policy: parent.interactive ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
                }

                delegate: RowLayout {
                    id: request

                    required property var modelData

                    objectName: "connectionSlowRequest"
                    width: ListView.view.width
                    spacing: 8

                    Label {
                        Layout.fillWidth: true
                        text: request.modelData.method
                        font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                        font.pixelSize: Theme.type.meta.size
                        color: Theme.palette.color("text", "#e4e4e7")
                        elide: Text.ElideRight
                    }
                    Label {
                        text: request.modelData.environment + " · " + request.modelData.started
                        font.pixelSize: Theme.type.meta.size
                        color: Theme.palette.color("textMuted", "#a1a1aa")
                    }
                }
            }

            ServerUpdateAction {
                Layout.fillWidth: true
                visible: offered && notice.source === "version"
                environmentId: notice.warning ? (notice.warning.environmentId ?? "") : ""
                label: qsTr("Update server")
            }

            RowLayout {
                Layout.fillWidth: true
                visible: notice.model !== null && notice.model.needsPairing
                spacing: 8

                ShellTextField {
                    id: link

                    objectName: "connectionPairingLink"
                    Layout.fillWidth: true
                    placeholderText: qsTr("Pairing link")
                    Accessible.name: qsTr("Pairing link")
                    onAccepted: pair.clicked()
                }

                ShellButton {
                    id: pair

                    objectName: "connectionPair"
                    primary: true
                    text: qsTr("Pair again")
                    enabled: link.text.trim().length > 0 && !notice.model.pairing
                    onClicked: Shell.dispatch("connection.pair", {
                        pairingUrl: link.text
                    })
                }
            }

            Label {
                Layout.fillWidth: true
                visible: text.length > 0
                text: notice.model ? notice.model.pairingError : ""
                font.pixelSize: Theme.type.meta.size
                color: Theme.palette.color("errorForeground", "#f87171")
                wrapMode: Text.Wrap
            }

            RowLayout {
                id: extra

                Layout.fillWidth: true
                spacing: 8

                Item {
                    Layout.fillWidth: true
                }

                ShellButton {
                    objectName: "threadComputerReconnect"
                    visible: notice.source === "computer" && notice.computer.canReconnect
                    text: qsTr("Reconnect")
                    onClicked: Shell.dispatch("threadComputer.reconnect", {
                        environmentId: notice.computer.environmentId
                    })
                }

                ShellButton {
                    objectName: "threadComputerDisconnect"
                    subtle: true
                    visible: notice.source === "computer" && notice.computer.canDisconnect
                    text: qsTr("Disconnect")
                    onClicked: Shell.dispatch("threadComputer.disconnect", {
                        environmentId: notice.computer.environmentId
                    })
                }

                ShellButton {
                    objectName: "connectionCopyTraceId"
                    subtle: true
                    visible: notice.troubled && notice.model.traceId.length > 0
                    text: qsTr("Copy trace ID")
                    onClicked: Shell.dispatch("connection.copyTraceId")
                }

                ShellButton {
                    objectName: "connectionRetry"
                    visible: notice.troubled && notice.model.canRetry
                    text: qsTr("Try again")
                    onClicked: Shell.dispatch("connection.retry")
                }

                ShellButton {
                    objectName: "connectionDismissWarning"
                    subtle: true
                    visible: notice.source === "version"
                    text: qsTr("Dismiss")
                    onClicked: Shell.dispatch("connection.dismissVersionWarning")
                }
            }
        }
    }
}
