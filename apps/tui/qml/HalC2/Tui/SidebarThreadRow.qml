import OpenTUI

// One line of the thread list, as the host drew it (`Shell.state.sidebar.lines`).
// An active thread's card is its padded lines, on the selection background when
// selected, and a gap line.
//
// On a thread, click opens it; right-click or a half-second press opens its
// context menu (`thread.menu`) where the pointer is. A project's folder does the
// same: click closes or opens it, and its "+" starts a thread there. A shelf
// header toggles its shelf, "Show more" loads the rest and a draft that waits opens.
Rectangle {
    id: row
    property var line: null
    // Where a left press on a thread or folder started, for the long-press menu.
    property var pressAt: null

    readonly property bool isFolder: line !== null && line.kind === "folder"
    readonly property bool hasMenu: isFolder || (line !== null && line.kind === "thread")
    readonly property string menuAction: isFolder ? "project.folder.menu" : "thread.menu"

    height: 1
    flexDirection: "row"
    flexShrink: 0
    paddingX: line !== null && line.card ? 1 : 0
    color: line !== null && line.highlight ? Theme.colors.selectedBg : Theme.colors.bg

    onMouseDown: (mouse) => {
        if (row.line === null) return
        if (row.line.kind === "section") {
            Shell.dispatch("sidebar.section.toggle", { section: row.line.section })
            return
        }
        if (row.line.kind === "more") {
            Shell.dispatch("sidebar.more")
            return
        }
        if (row.line.kind === "draft") {
            Shell.dispatch("newThread.open", { draftId: row.line.key.slice("draft:".length) })
            return
        }
        if (!row.hasMenu) return
        mouse.accepted = true
        if (mouse.button === 2) {
            longPress.stop()
            Shell.dispatch(row.menuAction, { key: row.line.key, x: mouse.screenX, y: mouse.screenY })
            return
        }
        if (mouse.button !== 0) return
        row.pressAt = { x: mouse.screenX, y: mouse.screenY }
        longPress.restart()
    }
    onMouseUp: (mouse) => {
        if (!row.hasMenu || mouse.button !== 0) return
        mouse.accepted = true
        // A press that already opened the menu does not also open the thread or folder.
        if (row.pressAt === null) return
        row.pressAt = null
        longPress.stop()
        Shell.dispatch(row.isFolder ? "sidebar.folder.toggle" : "thread.open", { key: row.line.key })
    }
    onMouseDrag: (mouse) => {
        if (row.pressAt === null) return
        if (Math.abs(mouse.screenX - row.pressAt.x) + Math.abs(mouse.screenY - row.pressAt.y) > 1) {
            longPress.stop()
            row.pressAt = null
        }
    }
    onMouseOut: (mouse) => {
        longPress.stop()
        row.pressAt = null
    }

    Timer {
        id: longPress
        interval: 500
        onTriggered: {
            if (!row.hasMenu || row.pressAt === null) return
            const at = row.pressAt
            row.pressAt = null
            Shell.dispatch(row.menuAction, { key: row.line.key, x: at.x, y: at.y })
        }
    }

    Text {
        flexGrow: 1
        wrapMode: "none"
        text: row.line !== null ? row.line.text : ""
    }

    Text {
        visible: row.isFolder && row.line.part === 0
        flexShrink: 0
        text: " +"
        color: Theme.colors.accent
        onMouseDown: (mouse) => {
            mouse.accepted = true
            if (mouse.button === 0) Shell.dispatch("thread.new", { projectKey: row.line.key })
        }
    }
}
