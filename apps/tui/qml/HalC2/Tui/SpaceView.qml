import OpenTUI

// The Spaces and their pages and decks (`Shell.state.space`), in the conversation
// pane's place: the Spaces, one Space's page tree, decks and trash, one page's
// blocks with their comments, one deck's slides, or a slide being presented. The host keeps the streams, the selection, the window of
// rows that fits and each row's styled line; this paints them.
Rectangle {
    id: view
    objectName: "spaceView"
    readonly property var space: Shell.state.space

    flexDirection: "column"
    flexGrow: 1
    flexShrink: 1
    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.accent
    color: Theme.colors.bg
    paddingX: 1
    // An open image closes on a click, as the chat's does; the click that opened it is its row's.
    onMouseDown: if (view.space.view === "image") Qt.callLater(Shell.dispatch, "space.back")

    Text {
        objectName: "spaceHeader"
        flexShrink: 0
        wrapMode: "none"
        truncate: true
        text: view.space.title
        color: Theme.colors.accent
        Span { text: view.space.hint; color: Theme.colors.dim }
    }

    Text {
        objectName: "spaceViewers"
        visible: view.space.viewers !== ""
        flexShrink: 0
        wrapMode: "none"
        truncate: true
        text: view.space.viewers
        color: Theme.colors.dim
    }

    Text {
        objectName: "spaceMessage"
        visible: view.space.message !== ""
        text: view.space.message
        color: view.space.status === "error" ? Theme.colors.error
            : view.space.status === "waiting" ? Theme.colors.warning : Theme.colors.dim
        onMouseDown: Qt.callLater(Shell.dispatch, "space.pressMessage")
    }

    Repeater {
        model: view.space.rows
        delegate: Rectangle {
            flexShrink: 0
            height: 1
            color: modelData.selected || modelData.highlighted ? Theme.colors.selectedBg : Theme.colors.bg
            onMouseDown: (mouse) => {
                mouse.accepted = true
                if (mouse.button === 2) Shell.dispatch("space.blockMenuAt", { key: modelData.key })
                else Shell.dispatch("space.press", { key: modelData.key })
            }
            Text {
                wrapMode: "none"
                truncate: true
                text: modelData.line
            }
        }
    }

    Image {
        objectName: "spaceImage"
        visible: view.space.image !== null
        width: view.space.image ? view.space.image.columns : 0
        height: view.space.image ? view.space.image.rows : 0
        fit: "fill"
        protocol: Shell.state.graphics.protocol
        source: view.space.image ? view.space.image.source : null
    }
}
