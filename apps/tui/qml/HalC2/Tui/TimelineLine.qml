import OpenTUI

// A run of an item's pre-styled lines (`TimelineText.runs` of `Shell.state.timeline`'s): one text
// that finds the line, and the part of it, a click hit. A run of one line draws that line's
// attachment preview in place of the text (Kitty graphics, only when the host's
// `graphics.inlineImages` let it load), or its right part beside text that leaves it no room.
//
// Clicks act through `Qt.callLater`: one click that reaches the run more than
// once (nested handlers, a repeated report) coalesces into a single dispatch
// that runs after the mouse event has been handled.
Item {
    id: row
    property var run: null
    readonly property var right: run ? run.right : null
    readonly property var image: run ? run.image : null

    flexDirection: "row"
    flexShrink: 0

    function activate(action, payload) {
        Shell.dispatch(action, payload)
    }

    function click(part) {
        if (part && part.action) Qt.callLater(row.activate, part.action, part.payload)
    }

    TimelineText {
        id: body
        visible: row.image === null
        flexGrow: 1
        flexShrink: 1
        // A basis of its content's width is measured again no taller than the view.
        flexBasis: 0
        wrapMode: "word"
        run: row.run
        onMouseDown: (mouse) => row.click(body.at(mouse))
        // Over a row of an unwrapped code block, the horizontal wheel (or Shift with the vertical
        // one) pans the block; any other wheel is left to scroll the timeline.
        onMouseScroll: (mouse) => {
            if (!mouse.scroll) return
            const d = mouse.scroll.direction
            const shift = mouse.modifiers && mouse.modifiers.shift
            const by = (d === "right" || (shift && d === "down")) ? 1 : ((d === "left" || (shift && d === "up")) ? -1 : 0)
            const key = by === 0 ? null : body.at(mouse)?.pan
            if (!key) return
            Shell.dispatch("timeline.code.pan", { key, by })
            mouse.accepted = true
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
    Text {
        visible: row.right !== null
        text: row.right ? row.right.text : ""
        onMouseDown: row.click(row.right)
    }
}
