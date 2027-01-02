import OpenTUI

// A run of an item's pre-styled lines (`TimelineText.runs` of `Shell.state.timeline`'s): one text
// that finds the line, and the part of it, a click hit. A run of one line draws that line's
// attachment preview, or its side by side `tiles`, in place of the text (Kitty graphics, only when
// the host's `graphics.inlineImages` let it load), or its right part beside text that leaves it no room.
//
// Clicks act through `Qt.callLater`: one click that reaches the run more than
// once (nested handlers, a repeated report) coalesces into a single dispatch
// that runs after the mouse event has been handled.
Item {
    id: row
    property var run: null
    // Timeline.qml finds a waiting call's rows by it.
    objectName: run && run.ask ? "ask-" + run.ask : ""
    readonly property var right: run ? run.right : null
    readonly property var image: run ? run.image : null
    readonly property var tiles: run ? run.tiles : null
    readonly property var box: run ? run.box : null

    flexDirection: "row"
    flexShrink: 0
    // An image of a message that reads right to left stands on the right.
    justifyContent: run && run.lines[0].rtl && image ? "flex-end" : "flex-start"

    function activate(action, payload) {
        Shell.dispatch(action, payload)
    }

    function click(part) {
        if (part && part.action) Qt.callLater(row.activate, part.action, part.payload)
    }

    function copy(text) {
        Shell.dispatch("timeline.copy", { text, key: "selection", label: "Selection" })
    }

    TimelineText {
        id: body
        visible: row.image === null && row.tiles === null && row.box === null
        flexGrow: 1
        flexShrink: 1
        // A basis of its content's width is measured again no taller than the view.
        flexBasis: 0
        wrapMode: "word"
        run: row.run
        // Dragging over text copies it, and is no click on what it began on.
        onMouseDown: (mouse) => body.press(mouse, row.click, row.copy)
        // Over a row of an unwrapped code block, the horizontal wheel (or Shift with the vertical
        // one) pans the block. The timeline takes the wheel from there (Timeline.qml's column).
        onMouseScroll: (mouse) => {
            if (!mouse.scroll) return
            const d = mouse.scroll.direction
            const shift = mouse.modifiers && mouse.modifiers.shift
            const by = (d === "right" || (shift && d === "down")) ? 1 : ((d === "left" || (shift && d === "up")) ? -1 : 0)
            const key = by === 0 ? null : body.at(mouse)?.pan
            if (!key) return
            Shell.dispatch("timeline.code.pan", { key, by })
        }
    }
    Image {
        objectName: row.image ? "attachmentImage-" + row.image.id : ""
        visible: row.image !== null
        width: row.image ? row.image.columns : 0
        height: row.image ? row.image.rows : 0
        flexShrink: 0
        fit: "fill"
        protocol: Shell.state.graphics.protocol
        source: row.image ? row.image.source : null
        onMouseDown: row.click(row.run.lines[0])
    }
    // An opened thought: the newest text stays in view while it is written, until the user
    // scrolls up in it. The wheel moves the timeline once the box is at its edge.
    KeyedRepeater {
        model: row.box ? [row.box] : []
        delegate: ScrollView {
            id: thought
            objectName: "thoughtBox-" + modelData.id
            readonly property var thoughtData: modelData
            focusable: false
            marginLeft: 4
            width: modelData.width + 1
            height: modelData.rows
            flexShrink: 0
            stickyScroll: modelData.follows
            stickyStart: "bottom"
            onMouseScroll: (mouse) => {
                const d = mouse.scroll ? mouse.scroll.direction : ""
                const below = contentHeight - layoutHeight - contentY
                if ((d === "up" && contentY > 0) || (d === "down" && below > 0)) mouse.accepted = true
            }

            KeyedRepeater {
                model: TimelineText.runs(thought.thoughtData.lines, thought.thoughtData.width)
                delegate: TimelineText {
                    id: words
                    width: thought.thoughtData.width
                    wrapMode: "word"
                    run: modelData
                    onMouseDown: (mouse) => words.press(mouse, row.click, row.copy)
                }
            }
        }
    }
    // The images of a message without words, each cropped to its own box.
    Repeater {
        model: row.tiles ?? []
        delegate: Item {
            id: tile
            required property var modelData
            required property int index
            objectName: "imageTile-" + modelData.id
            width: modelData.columns
            height: modelData.rows
            marginLeft: index > 0 ? 1 : 0
            flexShrink: 0
            onMouseDown: row.click({ action: "image.open", payload: { id: tile.modelData.id } })

            Text {
                visible: tile.modelData.source === null
                width: tile.modelData.columns
                height: 1
                wrapMode: "none"
                truncate: true
                color: Theme.colors.dim
                text: tile.modelData.name
            }
            Image {
                objectName: "attachmentImage-" + tile.modelData.id
                visible: tile.modelData.source !== null
                width: tile.modelData.columns
                height: tile.modelData.rows
                fit: "cover"
                protocol: Shell.state.graphics.protocol
                source: tile.modelData.source
            }
        }
    }
    Text {
        visible: row.right !== null
        text: row.right ? row.right.text : ""
        onMouseDown: row.click(row.right)
    }
}
