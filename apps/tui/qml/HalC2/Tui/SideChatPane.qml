import OpenTUI

// The one of a thread and its side chat that does not have the prompt
// (`Shell.state.sideChat.pane`): its newest rows, kept at the end, read only. A click
// anywhere writes there instead, as the key in its second line does.
Rectangle {
    id: view
    objectName: "sideChatPane"
    readonly property var pane: Shell.state.sideChat ? Shell.state.sideChat.pane : null

    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.faint
    color: Theme.colors.bg
    flexDirection: "column"
    paddingX: 1
    onMouseDown: Shell.dispatch("sideChat.switch")

    Text {
        objectName: "sideChatPaneTitle"
        height: 1
        flexShrink: 0
        wrapMode: "none"
        truncate: true
        Bold { text: view.pane ? view.pane.title : ""; color: Theme.colors.text }
    }
    Text {
        objectName: "sideChatPaneState"
        height: 1
        flexShrink: 0
        wrapMode: "none"
        truncate: true
        text: view.pane ? [view.pane.state, view.pane.hint].filter(part => part !== "").join(" · ") : ""
        color: Theme.colors.dim
    }
    ScrollView {
        focusable: false
        stickyScroll: true
        stickyStart: "bottom"
        flexGrow: 1
        flexShrink: 1
        flexBasis: 0

        Item {
            flexDirection: "column"
            flexShrink: 0

            KeyedRepeater {
                model: view.pane ? view.pane.rows : []
                delegate: Item {
                    id: entry
                    readonly property var entryData: modelData
                    flexDirection: "row"
                    flexShrink: 0
                    justifyContent: entryData.right ? "flex-end" : "flex-start"
                    marginTop: entryData.marginTop
                    marginBottom: entryData.marginBottom

                    Rectangle {
                        visible: entry.entryData.boxed
                        width: entry.entryData.width
                        flexDirection: "column"
                        flexShrink: 0
                        border.width: 1
                        border.style: "rounded"
                        border.color: Theme.colors.accent
                        paddingX: 1
                        KeyedRepeater {
                            model: TimelineText.runs(entry.entryData.boxed ? entry.entryData.lines : [], entry.entryData.width - 4)
                            delegate: TimelineText { wrapMode: "word"; run: modelData }
                        }
                    }
                    Item {
                        visible: !entry.entryData.boxed
                        width: entry.entryData.width
                        flexDirection: "column"
                        flexShrink: 0
                        KeyedRepeater {
                            model: TimelineText.runs(entry.entryData.boxed ? [] : entry.entryData.lines, entry.entryData.width)
                            delegate: TimelineText { wrapMode: "word"; run: modelData }
                        }
                    }
                }
            }
        }
    }
}
