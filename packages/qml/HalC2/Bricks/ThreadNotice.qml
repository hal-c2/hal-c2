import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// What the open thread says under its conversation (Shell.state.threadNotice,
// ThreadNoticeController): a Stop the agent has not finished, which offers
// Force stop once the agent stops answering; work its finished turn left
// running in the background, which stops from here; that it is settled, which
// un-settles; that it is snoozed, which wakes it; or that it woke, which is
// dismissed.
Rectangle {
    id: notice

    readonly property var current: Shell.state.threadNotice ?? null
    readonly property bool background: current?.kind === "background"
    readonly property bool stop: current?.kind === "stop"
    // The title in a word or two, for a narrow screen (the phone's).
    property bool brief: false
    // The agent did not answer Stop: Force stop is offered.
    readonly property bool unanswered: stop && (current?.actionLabel ?? "").length > 0
    readonly property color info: unanswered ? Theme.palette.color("warning", "#f59e0b") : Theme.palette.color("info", "#3b82f6")
    // One notice at a time above the composer (Shell.state.noticeStack,
    // NoticeStackController); no stack published means drawn on its own.
    readonly property var stack: Shell.state.noticeStack ?? null
    readonly property bool inFront: stack === null || stack.expanded === true || stack.front === (background || stop ? "activity" : "settled")

    objectName: "threadNotice"
    visible: current !== null && inFront
    implicitHeight: visible ? row.implicitHeight + 2 * Theme.space.sm : 0
    color: Qt.alpha(info, 0.1)

    HoverHandler {
        id: hover
    }
    ToolTip.visible: hover.hovered && (title.truncated || description.truncated)
    ToolTip.delay: 400
    ToolTip.text: title.Accessible.name

    RowLayout {
        id: row

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: Theme.space.sm
        anchors.leftMargin: Theme.space.lg
        anchors.rightMargin: Theme.space.lg
        spacing: Theme.space.sm

        // Work left running turns; the rest waits on the user, or is over.
        StatusIcon {
            name: notice.unanswered ? "triangle-alert" : notice.stop ? "square" : notice.background ? "circle-dashed" : notice.current?.kind === "snoozed" ? "clock" : notice.current?.kind === "woke" ? "alarm-clock" : "circle-check"
            motion: notice.background ? "spin" : "none"
            size: Theme.icon.sm
            color: notice.info
        }
        // The description gives way first, then the title: the action always fits.
        Label {
            id: title

            objectName: "threadNoticeTitle"
            Layout.fillWidth: true
            Layout.maximumWidth: Math.ceil(implicitWidth)
            Accessible.role: Accessible.StatusBar
            Accessible.name: description.text.length > 0 ? text + ". " + description.text : text
            text: (notice.brief ? notice.current?.label : notice.current?.title) ?? ""
            elide: Text.ElideRight
            color: notice.info
            font.pixelSize: Theme.type.body.size
            font.weight: Font.Medium
        }
        Label {
            id: description

            objectName: "threadNoticeDescription"
            Layout.fillWidth: true
            Layout.preferredWidth: 0
            // Read with the title, whole however little of it shows.
            Accessible.ignored: true
            text: notice.current?.description ?? ""
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
            maximumLineCount: 1
            elide: Text.ElideRight
        }
        ShellButton {
            objectName: "threadNoticeAction"
            subtle: true
            visible: text.length > 0
            enabled: notice.current?.busy !== true
            text: notice.current?.actionLabel ?? ""
            Accessible.name: notice.stop ? qsTr("Force stop the agent") : text
            onClicked: Shell.dispatch("threadNotice." + ({ stop: "forceStop", background: "stop", snoozed: "wake", woke: "dismissWoke" }[notice.current?.kind] ?? "unsettle"), {})
        }
    }
}
