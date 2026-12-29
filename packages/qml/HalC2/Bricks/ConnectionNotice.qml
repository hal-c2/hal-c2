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
// all of them; clicking opens a popover under (or over) it with what the user
// can do. A reconnect still settling shows nothing. Children go in the
// popover's row of actions.
//
// It is an inline item: a shell places it in its status area (a header's
// trailing end, a status line) and it takes no room while there is nothing
// to say. `flat` drops the pill for a line of text segments, whose font the
// shell sets through `font`.
//
// The bricks carry one in each area they already have, each with a `rank`:
// 0 the thread's header, the phone's bar, and home while it has only the
// connection to wait for; 1 a title band (the layout's, the tabs, a TitleBar,
// a Space's); 2 a page's own header (home's message, the pull requests',
// usage's, flows'); 3 the sidebar's footer; 4 Settings' header. The window
// shows the first-ranked one on screen with room for the chip (`fits`), and
// none while a notice the shell placed itself (no `rank`) is; with none on
// screen, none.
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
    // Whether the popover is open: the user clicked the chip.
    property bool open: false
    default property alias actions: extra.data
    // The chip as plain segments, without its pill: for a status line.
    property bool flat: false
    // The word's font.
    property alias font: status.font
    // The chip's widest, for a place with less room than its word's 240:
    // the word elides further to fit. A place with less than `minimumWidth`
    // (the icon and a letter or two) shows no chip, and the window's
    // connection goes to the next place on screen.
    property real maximumWidth: Infinity
    // How far above it a tap still opens it: a finger's reach in a place whose
    // line is thinner than a finger.
    property real reach: 0
    // For a place that is the window's only one in reach (a sheet over the
    // rest): with no room for the word, or for enough of a long one to read,
    // the chip is its icon alone, whose tooltip and accessible name still say
    // it all.
    property bool compact: false
    readonly property real wordWidth: (flat ? 8 : 20) + Theme.icon.md + Theme.space.sm + 2 * Theme.type.meta.size
    readonly property bool bare: compact && maximumWidth < (flat ? 8 : 20) + Theme.icon.md + Theme.space.sm + Math.min(status.implicitWidth, 6 * Theme.type.meta.size)
    readonly property real minimumWidth: compact ? (flat ? 4 : 10) + Theme.icon.md : wordWidth
    readonly property bool fits: maximumWidth >= minimumWidth

    // A `maximumWidth` for the chip in a page's header `row`, after its
    // `title`, which fills and elides, in `room` (what holds the row: the
    // row is as wide as the chip makes it). It is what the row's other
    // items and the whole title leave, and at least the chip's least, the
    // title eliding for it, so the chip stays in reach however narrow the
    // page. Other items that fill count at their least, the rest at their
    // preferred width, as the layout gives them.
    function besideTitle(row, title, room) {
        // Never read its own `visible`, which follows from this width.
        const others = Array.from(row.children).filter(item => item !== notice && item !== title && item.visible);
        const need = others.reduce((sum, item) => sum + (item.Layout.fillWidth ? item.Layout.minimumWidth : item.Layout.preferredWidth >= 0 ? item.Layout.preferredWidth : Math.ceil(item.implicitWidth)), 0) + (others.length + 1) * row.spacing;
        return Math.max(room - need - Math.ceil(title.implicitWidth), Math.min(room, minimumWidth));
    }
    // A brick's place for the window's connection, by preference (0 first);
    // -1, a shell's own notice, shows wherever it is.
    property int rank: -1
    // On screen: every item it is in visible (its own visibility follows).
    readonly property bool onScreen: {
        for (let item = parent; item; item = item.parent) {
            if (!item.visible)
                return false;
        }
        return true;
    }
    readonly property ShellWindow shellWindow: Window.window instanceof ShellWindow ? Window.window : null
    // The shell's own notice on screen, which the bricks stand down for.
    readonly property bool shells: rank < 0 && onScreen && fits
    property bool counted: false
    // A brick's place that could show the window's connection: on screen with
    // room for the chip. Only the notice's own surroundings decide it, never
    // which place the window chose, so choosing cannot change it.
    readonly property bool wanted: rank >= 0 && shellWindow !== null && onScreen && fits
    // Whether the window chose this place (`claim` writes the choice).
    readonly property bool placed: rank < 0 || (shellWindow !== null && shellWindow.connectionPlace === notice)
    onShellsChanged: claim()
    onWantedChanged: claim()
    onShellWindowChanged: claim()
    // A place ranked anew is given up, so every place is asked again.
    onRankChanged: {
        if (shellWindow !== null && shellWindow.connectionPlace === notice)
            shellWindow.connectionPlace = null;
        claim();
    }
    // Set once it is going: a place going away tells the others to claim, and
    // one already gone must not take it back.
    property bool dying: false
    Component.onDestruction: {
        dying = true;
        if (!shellWindow)
            return;
        if (counted)
            shellWindow.shellConnectionNotices -= 1;
        if (shellWindow.connectionPlace === notice)
            shellWindow.connectionPlace = null;
    }

    // Count the shell's own notice, and take or give up the window's place:
    // taken when this place is `wanted`, the shell shows none of its own, and
    // the place held is no other or one ranked after this. Run again when the
    // window's place or count changes, so the next place takes over.
    function claim() {
        if (!shellWindow || dying)
            return;
        if (shells !== counted) {
            // Marked first: the count's change runs `claim` again.
            counted = shells;
            shellWindow.shellConnectionNotices += shells ? 1 : -1;
        }
        const place = shellWindow.connectionPlace;
        if (wanted && shellWindow.shellConnectionNotices === 0 && (place === null || place === notice || place.rank > rank))
            shellWindow.connectionPlace = notice;
        else if (place === notice)
            shellWindow.connectionPlace = null;
    }
    Connections {
        target: notice.shellWindow
        function onConnectionPlaceChanged() {
            notice.claim();
        }
        function onShellConnectionNoticesChanged() {
            notice.claim();
        }
    }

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
    // Breathing while it waits on a connection or an answer that should come
    // by itself; still when nothing is under way or the user has to act.
    readonly property string motion: {
        switch (source) {
        case "connection":
            return model.state === "connecting" || model.state === "retrying" ? "pulse" : "none";
        case "computer":
            return computer.kind === "offline" ? "none" : "pulse";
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
    // Text already, not a colour `faint` joins to text: the shells' compiled
    // code throws on that (hal-c2/ljos-ui#1720).
    readonly property string faintColor: Theme.palette.color("textMuted", "#a1a1aa")
    function faint(text) {
        return "<font color=\"" + faintColor + "\">" + escaped(text) + "</font>";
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
    visible: placed && shown && fits
    onVisibleChanged: if (!visible)
        open = false
    onOpenChanged: open ? panel.show() : panel.close()
    Component.onCompleted: {
        claim();
        if (open)
            panel.show();
    }
    implicitWidth: chip.implicitWidth
    implicitHeight: chip.implicitHeight

    // The icon and its word.
    AbstractButton {
        id: chip

        objectName: "connectionNoticeButton"
        anchors.fill: parent
        anchors.topMargin: -notice.reach
        topPadding: notice.reach
        topInset: notice.reach
        // The icon alone sits in a circle.
        implicitWidth: chipRow.implicitWidth + (notice.bare ? (notice.flat ? 4 : 10) : notice.flat ? 8 : 20)
        implicitHeight: chipRow.implicitHeight + (notice.flat ? 4 : 10)
        hoverEnabled: true
        Accessible.name: notice.plainTip
        onClicked: notice.open = !notice.open

        ToolTip.visible: hovered && !notice.open
        ToolTip.delay: 300
        ToolTip.text: notice.tip
        // Markup (ShellToolTip), its parts `escaped`.
        readonly property bool richToolTip: true

        background: Rectangle {
            radius: notice.flat ? 0 : height / 2
            color: notice.flat ? "transparent" : Theme.palette.color("surfaceOverlay", "#18181b")
            border.color: chip.visualFocus ? Theme.palette.color("focus", "#3b82f6") : chip.hovered || notice.open ? notice.tint : Theme.palette.color("border", "#27272a")
            border.width: chip.visualFocus ? 2 : notice.flat ? 0 : 1
        }

        contentItem: Item {
            RowLayout {
                id: chipRow

                anchors.centerIn: parent
                spacing: Theme.space.sm

                StatusIcon {
                    objectName: "connectionNoticeIcon"
                    name: notice.icon
                    size: Theme.icon.md
                    color: notice.tint
                    motion: notice.motion
                }

                Label {
                    id: status

                    objectName: "connectionNoticeStatus"
                    visible: !notice.bare
                    // A long word (a computer's label) elides rather than
                    // widening the area the chip is in; the tooltip and the
                    // accessible name keep all of it.
                    Layout.maximumWidth: Math.max(0, Math.min(240, notice.maximumWidth - (notice.flat ? 8 : 20) - Theme.icon.md - chipRow.spacing))
                    text: notice.word
                    // Read out as it changes.
                    Accessible.role: Accessible.StatusBar
                    Accessible.name: text
                    elide: Text.ElideRight
                    font.pixelSize: Theme.type.meta.size
                    color: notice.flat ? notice.tint : Theme.palette.color("text", "#e4e4e7")
                }
            }
        }
    }

    // What the user can do, over the window while they asked for it: under
    // the chip, or over it when the chip is in the window's lower half.
    ShellPopover {
        id: panel

        // Opens upward.
        property bool above: false

        objectName: "connectionNoticePanel"
        scale: Shell.state.layout?.zoom ?? 1
        transformOrigin: above ? Item.Bottom : Item.Top
        y: above ? -height - Theme.space.xs : notice.height + Theme.space.xs
        // Inside the window once zoomed: the room is the window's less the
        // margins, in the popover's own unscaled units.
        width: Math.min((Math.max(notice.Window.width, 360) - 32) / scale, 520)
        padding: 12
        margins: 8
        // Escape closes it while the composer had the keys.
        focus: true
        // A press on the chip toggles it rather than closing and reopening it.
        closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutsideParent
        onClosed: notice.open = false

        // Opens under the chip's centre, or over it in the window's lower
        // half, moved along to stay in the window once zoomed: the window
        // keeps a popover to its margins at its unscaled size, so a scaled
        // one would run past the edge. Placed before it opens, as the
        // window takes its x then.
        function show() {
            // The chip's left and right in the window, the app's zoom
            // included.
            const start = notice.mapToItem(null, 0, 0);
            const end = notice.mapToItem(null, notice.width, 0).x;
            above = start.y > notice.Window.height / 2;
            const half = width * scale / 2;
            const centre = Math.max(margins + half, Math.min(notice.Window.width - margins - half, (start.x + end) / 2));
            const zoom = notice.width > 0 ? (end - start.x) / notice.width : 1;
            x = (centre - width / 2 - start.x) / zoom;
            open();
        }

        ColumnLayout {
            id: content

            width: panel.availableWidth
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

                // What this window adds, wherever its notice is.
                Loader {
                    active: notice.placed && notice.shown
                    visible: item !== null
                    sourceComponent: notice.shellWindow?.connectionActions ?? null
                }
            }
        }
    }
}
