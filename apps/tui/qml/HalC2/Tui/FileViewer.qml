import OpenTUI

// A workspace file opened from the browser (FilesView), syntax coloured by its
// filetype, in the conversation pane's place. The host keeps the scroll
// position and hands over the lines that fit.
Rectangle {
    id: viewer
    objectName: "fileViewer"
    readonly property var files: Shell.state.files
    readonly property var file: files.viewer

    visible: files.open && file !== null
    flexDirection: "column"
    flexGrow: 1
    flexShrink: 1
    border.width: 1
    border.style: "rounded"
    border.color: Theme.colors.accent
    color: Theme.colors.bg
    paddingX: 1

    Item {
        flexDirection: "row"
        flexShrink: 0
        height: 1

        // The project in the path leads to its files.
        Text {
            objectName: "fileViewerProject"
            visible: viewer.files.project !== ""
            flexShrink: 0
            wrapMode: "none"
            text: viewer.files.project
            color: Theme.colors.accent
            onMouseDown: Shell.dispatch("files.project")
        }
        Text {
            objectName: "fileViewerHeader"
            flexGrow: 1
            flexShrink: 1
            wrapMode: "none"
            truncate: true
            text: viewer.files.title.slice(viewer.files.project.length)
            color: Theme.colors.accent
            Span { text: viewer.files.hint; color: Theme.colors.dim }
        }
    }

    Text {
        objectName: "fileViewerMessage"
        visible: viewer.file !== null && viewer.file.message !== ""
        text: viewer.file ? viewer.file.message : ""
        color: viewer.file && viewer.file.status === "error" ? Theme.colors.error : Theme.colors.dim
    }

    // A Markdown, table or HTML file reads as rendered lines (the host draws them); `s` shows its text.
    Item {
        objectName: "fileViewerRendered"
        visible: viewer.file !== null && viewer.file.message === "" && viewer.file.rendered !== null && !viewer.file.editing
        flexDirection: "column"
        flexGrow: 1
        flexShrink: 1
        flexBasis: 0
        overflow: "hidden"
        Repeater {
            model: viewer.file !== null && viewer.file.rendered !== null ? viewer.file.rendered : []
            delegate: Text {
                height: 1
                flexShrink: 0
                wrapMode: "none"
                text: modelData
                // A file the document links to opens in its place.
                onMouseDown: (mouse) => Shell.dispatch("files.follow", { row: index, column: mouse.x })
            }
        }
    }

    Image {
        objectName: "fileViewerImage"
        readonly property var image: viewer.file ? viewer.file.image : null
        visible: image !== null
        flexShrink: 0
        width: image ? image.columns : 0
        height: image ? image.rows : 0
        fit: "fill"
        protocol: Shell.state.graphics.protocol
        source: image ? image.source : null
    }

    // The editor (`i`): what is typed is saved once the typing pauses, and on Esc.
    TextArea {
        id: editor
        objectName: "fileEditor"
        readonly property bool editing: viewer.file !== null && viewer.file.editing
        // Typing breaks a `text` binding, so the editor is filled each time it opens.
        readonly property int editSeq: viewer.file ? viewer.file.editSeq : 0
        onEditSeqChanged: if (viewer.file && viewer.file.editing) text = viewer.file.editText
        visible: editing
        // The keys are the editor's in its own mode only: ^X opens the leader over it,
        // and the key that follows is the leader's, not typed into the file.
        readonly property bool hasKeys: editing && Shell.state.mode === "fileEdit"
        onHasKeysChanged: if (hasKeys) forceActiveFocus()
        focus: hasKeys
        flexGrow: 1
        flexShrink: 1
        flexBasis: 0
        wrapMode: "none"
        color: Theme.colors.text
        focusedColor: Theme.colors.text
        backgroundColor: Theme.colors.bg
        focusedBackgroundColor: Theme.colors.bg
        cursorColor: Theme.colors.accent
        keyBindings: [
            { name: "z", ctrl: true, action: "undo" },
            { name: "_", ctrl: true, action: "undo" }
        ]
        onTextEdited: {
            Shell.dispatch("files.editor.set", { text: text })
            saveTimer.restart()
        }
    }

    Timer {
        id: saveTimer
        interval: 500
        onTriggered: Shell.dispatch("files.editor.save")
    }

    Code {
        objectName: "fileViewerCode"
        visible: viewer.file !== null && viewer.file.message === "" && viewer.file.rendered === null && viewer.file.image === null && !viewer.file.editing
        flexGrow: 1
        flexShrink: 1
        flexBasis: 0
        text: viewer.file ? viewer.file.text : ""
        filetype: viewer.file ? viewer.file.filetype : ""
        wrapMode: "none"
    }
}
