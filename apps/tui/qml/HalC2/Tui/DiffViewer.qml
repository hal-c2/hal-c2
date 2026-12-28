import OpenTUI

// A thread's changes (Shell.state.diff): all changes or one turn, one section
// per file with its language. Open in the host's "diff" mode: ↑/↓ change the
// scope, s switches split and stacked, Tab goes to the next file and Enter (or a
// click on its row) folds it, PgUp/PgDn scroll, Esc closes. In a tool call's diff
// o (or a click on the name) opens the file.
Rectangle {
    id: viewer
    objectName: "diffViewer"
    readonly property var diff: Shell.state.diff
    // PgUp / PgDn (keymap `diff.scrollUp` / `diff.scrollDown`) scroll the body.
    readonly property var paneScroll: Shell.state.paneScroll
    onPaneScrollChanged: if (paneScroll.pane === "diff") body.scrollBy(paneScroll.by)

    visible: diff.open
    flexDirection: "column"
    flexGrow: 1
    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.accent
    paddingX: 1

    Item {
        flexDirection: "row"
        flexShrink: 0
        Text { objectName: "diffTitle"; flexShrink: 0; text: viewer.diff.title; color: Theme.colors.accent }
        Text { flexShrink: 1; text: viewer.diff.header; color: Theme.colors.dim; wrapMode: "none"; truncate: true }
    }
    Text {
        objectName: "diffMessage"
        visible: viewer.diff.message !== ""
        text: viewer.diff.message
        color: viewer.diff.status === "error" ? Theme.colors.error : Theme.colors.dim
    }
    Text {
        objectName: "diffNotice"
        visible: viewer.diff.notice !== ""
        flexShrink: 0
        text: viewer.diff.notice
        color: Theme.colors.warning
    }
    ScrollView {
        id: body
        objectName: "diffScroll"
        visible: viewer.diff.message === ""
        flexGrow: 1
        flexShrink: 1
        flexBasis: 0

        Item {
            flexDirection: "column"
            flexShrink: 0
            Item {
                objectName: "diffUnshown"
                visible: viewer.diff.unshown.length > 0
                flexDirection: "column"
                flexShrink: 0
                marginBottom: 1
                Repeater {
                    model: viewer.diff.unshown
                    delegate: Item {
                        flexDirection: "row"
                        flexShrink: 0
                        Text { text: modelData.path; font.bold: true }
                        Text { text: modelData.label; color: Theme.colors.dim }
                    }
                }
                Text {
                    visible: viewer.diff.unshownMore !== ""
                    text: viewer.diff.unshownMore
                    color: Theme.colors.dim
                }
            }
            Repeater {
                model: viewer.diff.files
                delegate: Item {
                    objectName: "diffFile-" + modelData.key
                    flexDirection: "column"
                    flexShrink: 0
                    marginBottom: 1
                    Item {
                        flexDirection: "row"
                        Text {
                            objectName: "diffFold-" + modelData.key
                            flexShrink: 0
                            onMouseDown: Shell.dispatch("diff.toggleFile", { key: modelData.key })
                            text: modelData.folded ? "▸ " : "▾ "
                            color: modelData.current ? Theme.colors.accent : Theme.colors.dim
                        }
                        Text {
                            text: modelData.path
                            color: modelData.current ? Theme.colors.accent : Theme.colors.text
                            font.bold: true
                            onMouseDown: {
                                if (modelData.openPath === null) Shell.dispatch("diff.toggleFile", { key: modelData.key });
                                else Shell.dispatch("diff.openFile", { key: modelData.key });
                            }
                        }
                        Text {
                            flexGrow: 1
                            onMouseDown: Shell.dispatch("diff.toggleFile", { key: modelData.key })
                            text: modelData.label
                            color: Theme.colors.dim
                        }
                    }
                    Diff {
                        objectName: "diffBody-" + modelData.key
                        visible: !modelData.folded
                        text: modelData.body
                        filetype: modelData.filetype
                        view: viewer.diff.view
                        showLineNumbers: true
                    }
                }
            }
        }
    }
}
