pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// How many agents work, need the person, and failed, across every project
// (`Shell.state.sidebar.tally`), as one line a shell puts in an area it
// already has: a status line, a title band, a rail. A count that is nought is
// not shown, so a desk at rest shows nothing. "Need you" and "failed" are
// buttons that open the thread that has waited longest, and the next one when
// that is open already.
//
// Nothing here moves: the counts are read at a glance, and the thread's own
// row carries the motion. The icon has the state's colour and the words are
// ink, so they read on any theme. `plain` drops the icons, for a shell that
// whispers. `compact` keeps the icon and the number, for one short
// of room; the words are then in the tooltip and always in what a screen
// reader says.
RowLayout {
    id: tally

    property bool compact: false
    property bool plain: false
    // The words' font; the size also sets the icon's.
    property font font: Qt.font({ family: Theme.fontUi.length > 0 ? Theme.fontUi : Application.font.family, pixelSize: Theme.type.meta.size })
    property color foreground: Theme.palette.color("text", "#e4e4e7")
    property color muted: Theme.palette.color("textMuted", "#a1a1aa")

    readonly property var counts: Shell.state.sidebar?.tally ?? null
    readonly property int working: counts?.working ?? 0
    readonly property int needsYou: counts?.needsYou ?? 0
    readonly property int failed: counts?.failed ?? 0
    readonly property bool resting: working + needsYou + failed === 0

    visible: !resting
    spacing: Theme.space.xxs

    component Count: AbstractButton {
        id: item

        property int count: 0
        property string icon: ""
        property color tone: tally.muted
        // The words': ink for what waits for the person, quieter for what does not.
        property color ink: leads ? tally.foreground : tally.muted
        // The count in words, short for the line and in full for a screen reader.
        property string words: ""
        property string spoken: ""
        // The thread a click opens; null when there is none to go to.
        property var next: null
        readonly property bool leads: next !== null
        readonly property string offer: leads ? qsTr("Open the one that has waited longest") : ""

        visible: count > 0
        hoverEnabled: true
        focusPolicy: leads ? Qt.StrongFocus : Qt.NoFocus
        implicitWidth: line.implicitWidth + 2 * Theme.space.xs
        implicitHeight: Math.max(Theme.control.sm, line.implicitHeight)
        Layout.alignment: Qt.AlignVCenter
        Accessible.role: leads ? Accessible.Button : Accessible.StaticText
        Accessible.name: spoken
        Accessible.description: offer
        ToolTip.text: (tally.compact ? [words, offer] : [offer]).filter(part => part.length > 0).join(". ")
        ToolTip.visible: (hovered || visualFocus) && ToolTip.text.length > 0
        ToolTip.delay: 500
        Keys.onReturnPressed: clicked()
        Keys.onEnterPressed: clicked()
        onClicked: if (leads)
            Shell.dispatch("thread.open", { key: next })

        background: Rectangle {
            radius: Theme.radiusSm
            color: item.leads && (item.hovered || item.down) ? Theme.palette.color("surfaceRaised", "#1f1f24") : "transparent"
            border.width: item.visualFocus ? 2 : 0
            border.color: Theme.palette.color("focus", "#3b82f6")
        }

        contentItem: Item {
            implicitWidth: line.implicitWidth
            implicitHeight: line.implicitHeight

            RowLayout {
                id: line

                anchors.centerIn: parent
                spacing: Theme.space.xs

                ShellIcon {
                    visible: !tally.plain
                    name: item.icon
                    size: Theme.icon.sm
                    color: item.tone
                }

                Text {
                    text: tally.compact ? item.count : item.words
                    color: item.ink
                    font: tally.font
                    Accessible.ignored: true
                }
            }
        }
    }

    Count {
        objectName: "tallyWorking"
        count: tally.working
        icon: "circle-dashed"
        tone: Theme.palette.color("info", "#38bdf8")
        words: qsTr("%1 working").arg(count)
        spoken: count === 1 ? qsTr("1 agent working") : qsTr("%1 agents working").arg(count)
    }

    Count {
        objectName: "tallyNeedsYou"
        count: tally.needsYou
        icon: "message-circle"
        tone: Theme.palette.color("warningForeground", "#f59e0b")
        words: count === 1 ? qsTr("1 needs you") : qsTr("%1 need you").arg(count)
        spoken: count === 1 ? qsTr("1 agent needs you") : qsTr("%1 agents need you").arg(count)
        next: tally.counts?.needsYouNext ?? null
    }

    Count {
        objectName: "tallyFailed"
        count: tally.failed
        icon: "circle-x"
        tone: Theme.palette.color("errorForeground", "#f87171")
        // Without its icon a failure still stands out.
        ink: tally.plain ? tone : tally.foreground
        words: qsTr("%1 failed").arg(count)
        spoken: count === 1 ? qsTr("1 agent failed") : qsTr("%1 agents failed").arg(count)
        next: tally.counts?.failedNext ?? null
    }
}
