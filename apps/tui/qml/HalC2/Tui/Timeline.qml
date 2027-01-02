import OpenTUI

// The conversation's rows (Shell.state.timeline): pre-styled lines, each with
// the action a click dispatches, drawn many to a text so that a message of any
// length costs what is on screen. User messages sit in an accent bubble on the
// right; a collapsed one clips its body to a fixed number of rows. The view
// sticks to the newest row while the latest page is mounted; the host asks for
// jumps through `timelineScroll`.
ScrollView {
    id: scroller
    objectName: "timeline"
    // Its keys are the host's: a click in the conversation leaves the keyboard with the prompt.
    focusable: false
    readonly property var timeline: Shell.state.timeline
    readonly property var scrollRequest: Shell.state.timelineScroll ?? null
    readonly property int scrollSeq: scrollRequest ? scrollRequest.seq : 0
    onScrollSeqChanged: {
        // A jump the host asked for wins over keeping the row being read in place.
        heightBefore = -1
        const hold = scrollRequest.hold
        if (hold) {
            holdRow(hold)
            return
        }
        holding = ""
        // It also ends a jump to a row that is still waited for.
        seeking = !!scrollRequest.reveal
        if (seeking) {
            // A followed citation or match wins over the thread's own opening scroll.
            opening = false
            Qt.callLater(seek)
        }
        else if (scrollRequest.to === "top") scroller.scrollToTop()
        else if (scrollRequest.to === "bottom") scroller.scrollToBottom()
        else scroller.scrollBy(scrollRequest.by + scrollRequest.page * Math.max(1, layoutHeight - 2))
    }

    // A followed citation, or a match of find in thread, scrolls to its row once that row is
    // laid out: an item just mounted (an opened fold) sits at 0 until then, and one just
    // expanded is still too short; its delegate calls back when it moves or grows. A row in
    // view already stays where it is.
    property bool seeking: false
    function seek() {
        if (!seeking) return
        const reveal = scrollRequest.reveal
        const item = rowItem(reveal.key)
        if (!item || item.layoutHeight <= (reveal.through ?? reveal.line)) return
        if (item.y === 0 && timeline.items[0]?.key !== reveal.key) return
        seeking = false
        const row = item.y + reveal.line
        if (reveal.through !== undefined) {
            // An opened call: down to its output's last row, as far as its own row stays in view.
            const below = item.y + reveal.through + 1 - contentY - layoutHeight
            if (row >= contentY && below > 0) scrollBy(Math.min(below, row - contentY))
            return
        }
        if (row < contentY || row >= contentY + layoutHeight) scrollBy(row - 1 - contentY)
    }

    // A row the user opens or closes part of stays where it is on screen: the end is not
    // followed until the row's new height is laid out, and the row takes the view with it when
    // rows above it change in the same update. At the end of the thread only a row that asks
    // for it (`fromEnd`) is held, and the end stays in view for the rest.
    property string holding: ""
    property real heldAt: 0
    property real heldHeight: -1
    function holdRow(hold) {
        const item = rowItem(hold.key)
        holding = item && (hold.fromEnd || awayFromEnd) ? hold.key : ""
        if (holding === "") return
        seeking = false
        heldAt = item.y - contentY
        heldHeight = -1
    }
    function keepHeld() {
        const off = rowTop(holding) - contentY - heldAt
        if (off !== 0) scrollBy(off)
    }
    // As with an opening, only a height that held for a full turn ends it.
    function endHold() {
        if (holding === "") return
        if (column.layoutHeight !== heldHeight) {
            heldHeight = column.layoutHeight
            Qt.callLater(endHold)
            return
        }
        holding = ""
    }

    // Where the user is, for the "Scroll to end" offer under the timeline.
    readonly property bool awayFromEnd: timeline.kind === "thread"
        && (!timeline.showingLatest || contentHeight - layoutHeight - contentY > 1)

    // Which waiting calls' rows are in view from their heading to their answers: the panel
    // under the timeline says the selected one when it is not. A row the panel itself pushes
    // out stays out, so the two never alternate. Told to the host only when it changes.
    property var rowsInView: null
    function askRows(item, ask) {
        for (const box of item?.children ?? [])
            for (const text of box.children)
                if (text.objectName === "ask-" + ask) return { top: item.y + box.y + text.y, rows: text.layoutHeight, lines: text.run.lines.length }
        return null
    }
    function checkApprovals() {
        const inView = {}
        for (const anchor of timeline.approvalAnchors) {
            const item = rowItem(anchor.key)
            const drawn = askRows(item, anchor.ask)
            // Not laid out, new or with the panel in all the rows: what was said of it stands,
            // and this runs again once it is.
            if (!drawn || drawn.rows < drawn.lines || item.layoutHeight < drawn.rows) {
                if (rowsInView !== null && anchor.ask in rowsInView) inView[anchor.ask] = rowsInView[anchor.ask]
                continue
            }
            inView[anchor.ask] = drawn.top >= contentY && drawn.top + drawn.rows <= contentY + layoutHeight
        }
        if (JSON.stringify(inView) === JSON.stringify(rowsInView)) return
        rowsInView = inView
        Shell.dispatch("approval.rows", { inView })
    }
    function rowsMoved() {
        if (timeline.approvalAnchors.length > 0) Qt.callLater(checkApprovals)
    }
    onContentYChanged: rowsMoved()

    // A thread opened (or another one chosen) shows its newest output once its rows
    // arrive, however far the last one was scrolled; the page key says which thread.
    readonly property var pageKey: Shell.state.page.key ?? null
    property bool opening: true
    onPageKeyChanged: {
        seeking = false
        holding = ""
        opening = true
        openingHeight = -1
    }
    onTimelineChanged: {
        if (opening && timeline.items.length > 0) settleOpening()
        Qt.callLater(checkApprovals)
    }

    // Rows mount over a few frames: every height change while opening goes to the
    // bottom again. opentui-qml's callLater flushes once, on the first timer turn,
    // so it cannot wait for quiet by itself: endOpening notes the content height it
    // was queued at and re-arms itself while that height keeps changing. Only a
    // height that held for a full turn ends the opening.
    property real openingHeight: -1
    function endOpening() {
        if (contentHeight !== openingHeight) {
            openingHeight = contentHeight
            Qt.callLater(endOpening)
            return
        }
        opening = false
    }
    function settleOpening() {
        heightBefore = -1
        scrollToBottom()
        Qt.callLater(endOpening)
    }

    // Earlier turns that land above the row being read push it down; the view
    // follows by the height they added, so that row stays where it was.
    property string firstKey: ""
    property real heightBefore: -1
    readonly property string headKey: {
        const items = timeline.items
        for (let i = 0; i < items.length; i++) {
            if (!items[i].key.startsWith("pager:")) return items[i].key
        }
        return ""
    }
    function rowItem(key) {
        const rows = column.children
        for (let i = 0; i < rows.length; i++) {
            if (rows[i].objectName === "timelineItem-" + key) return rows[i]
        }
        return null
    }
    function rowTop(key) {
        return rowItem(key)?.y ?? 0
    }
    onHeadKeyChanged: {
        // Earlier rows arrived only if the old head is still in the list: when the
        // window slides along a growing thread the old head has left it.
        heightBefore = -1 // a pending offset belongs to the previous head
        if (holding !== "") {
            firstKey = headKey
            return
        }
        const changed = firstKey !== "" && headKey !== "" && headKey !== firstKey && !opening
        const prepended = changed && timeline.items.some(item => item.key === firstKey)
        const awayNow = contentHeight - layoutHeight - contentY > 1
        // A window that slid dropped rows above the reader. The delegates still hold
        // the old layout here, so the height they took is the gap between the old
        // head and the row that is now first.
        if (changed && !prepended && awayNow) {
            const dropped = rowTop(headKey) - rowTop(firstKey)
            if (dropped > 0) scrollBy(-dropped)
        }
        firstKey = headKey
        if (prepended && contentHeight - layoutHeight - contentY > 1) {
            heightBefore = contentHeight
        }
    }

    onContentHeightChanged: {
        if (opening && timeline.items.length > 0) {
            settleOpening()
        } else if (heightBefore >= 0) {
            const added = contentHeight - heightBefore
            heightBefore = -1
            if (added > 0) scrollBy(added)
        }
        askForEarlier()
        Qt.callLater(checkApprovals)
    }
    onLayoutHeightChanged: {
        askForEarlier()
        Qt.callLater(checkApprovals)
    }

    // A timeline that leaves room in the view loads the turns before it by itself.
    function askForEarlier() {
        if (timeline.canLoadEarlier && contentHeight <= layoutHeight) {
            Qt.callLater(Shell.dispatch, "timeline.showOlder")
        }
    }

    stickyScroll: timeline.showingLatest && holding === ""
    stickyStart: "bottom"
    // Like the OpenTUI client's fixed body height: the timeline takes what the
    // composer leaves. A content-sized basis keeps a resize's old height and
    // pushes the composer off screen.
    flexGrow: 1
    flexShrink: 1
    flexBasis: 0

    Item {
        id: column
        objectName: "timelineColumn"
        flexDirection: "column"
        flexShrink: 0
        alignSelf: scroller.timeline.align
        width: scroller.timeline.width
        onLayoutHeightChanged: if (scroller.holding !== "") Qt.callLater(scroller.endHold)

        // A sideways swipe across a table or code block drifts a row up or down now and then.
        // That is no scroll of the timeline, which would stop following the reply over it.
        property real sidewaysAt: 0
        onMouseScroll: (mouse) => {
            if (!mouse.scroll) return
            // The user moved the view themself: no row is kept in place against that.
            scroller.holding = ""
            const d = mouse.scroll.direction
            const sideways = d === "left" || d === "right" || mouse.modifiers.shift
            if (sideways) sidewaysAt = Date.now()
            if (sideways || Date.now() - sidewaysAt < 200) mouse.accepted = true
        }

        KeyedRepeater {
            model: scroller.timeline.items
            delegate: Item {
                id: entry
                readonly property var entryData: modelData
                objectName: "timelineItem-" + entryData.key
                onYChanged: {
                    if (scroller.seeking) Qt.callLater(scroller.seek)
                    if (scroller.holding === entryData.key) scroller.keepHeld()
                    scroller.rowsMoved()
                }
                onLayoutHeightChanged: {
                    if (scroller.seeking) Qt.callLater(scroller.seek)
                    scroller.rowsMoved()
                }
                flexDirection: "row"
                flexShrink: 0
                justifyContent: entryData.align === "right" ? "flex-end" : "flex-start"
                marginTop: entryData.marginTop
                marginBottom: entryData.marginBottom

                // A Rectangle's border turns on with its style, so only boxed
                // items get one; each side mounts lines only when it is used.
                Rectangle {
                    id: bubble
                    visible: entry.entryData.boxed
                    width: entry.entryData.width
                    flexDirection: "column"
                    flexShrink: 0
                    border.width: 1
                    border.style: "rounded"
                    border.color: Theme.colors.accent
                    paddingX: 1

                    readonly property var clip: entry.entryData.boxed ? entry.entryData.clip : null
                    readonly property var lines: entry.entryData.boxed ? entry.entryData.lines : []
                    // Inside the border and the padding.
                    readonly property int cells: entry.entryData.width - 4

                    KeyedRepeater {
                        model: TimelineText.runs(bubble.clip ? bubble.lines.slice(0, bubble.clip.from) : bubble.lines, bubble.cells)
                        delegate: TimelineLine { run: modelData }
                    }
                    Item {
                        visible: bubble.clip !== null
                        flexDirection: "column"
                        flexShrink: 0
                        height: bubble.clip ? bubble.clip.rows : 0
                        overflow: "hidden"
                        KeyedRepeater {
                            model: TimelineText.runs(bubble.clip ? bubble.lines.slice(bubble.clip.from, bubble.clip.to) : [], bubble.cells)
                            delegate: TimelineLine { run: modelData }
                        }
                    }
                    KeyedRepeater {
                        model: TimelineText.runs(bubble.clip ? bubble.lines.slice(bubble.clip.to) : [], bubble.cells)
                        delegate: TimelineLine { run: modelData }
                    }
                }
                Item {
                    visible: !entry.entryData.boxed
                    width: entry.entryData.width
                    flexDirection: "column"
                    flexShrink: 0

                    KeyedRepeater {
                        model: TimelineText.runs(entry.entryData.boxed ? [] : entry.entryData.lines, entry.entryData.width)
                        delegate: TimelineLine { run: modelData }
                    }
                }
            }
        }

        Rectangle {
            id: planCard
            objectName: "planCard"
            readonly property var plan: scroller.timeline.plan
            visible: plan !== null
            flexDirection: "column"
            flexShrink: 0
            marginBottom: 1
            border.width: 1
            border.style: "rounded"
            border.color: Theme.colors.accent
            paddingX: 1

            Text { text: planCard.plan ? planCard.plan.title : "" }
            KeyedRepeater {
                model: TimelineText.runs(planCard.plan ? planCard.plan.lines : [], scroller.timeline.width - 4)
                delegate: TimelineLine { run: modelData }
            }
            Text {
                text: planCard.plan ? planCard.plan.hint : ""
                color: Theme.colors.dim
            }
        }

        WorkingIndicator {}

        // "Sending…" from this thread's send until the MC takes the message: a static label.
        Text {
            objectName: "sendingIndicator"
            visible: Shell.state.composer.isSending === true && Shell.state.timeline.working === null
            marginBottom: 1
            color: Theme.colors.dim
            text: "Sending…"
        }

        // A held queue says its messages are safe and how to go on (^X q, the palette).
        Item {
            id: queueHeld
            objectName: "queueHeld"
            readonly property var held: scroller.timeline.queueHeld
            visible: held !== null
            flexDirection: "row"
            flexShrink: 0
            height: 1
            marginBottom: 1
            overflow: "hidden"

            Text { flexShrink: 1; text: queueHeld.held ? queueHeld.held.text : "" }
            Text { flexShrink: 0; text: "  " }
            Text {
                objectName: "queueResume"
                flexShrink: 0
                text: queueHeld.held ? queueHeld.held.hint : ""
                color: Theme.colors.dim
                onMouseDown: Shell.dispatch("composer.queue.resume")
            }
        }

        // A stopped turn offers its way back in (^X r, the palette).
        Item {
            id: stopped
            objectName: "stopped"
            readonly property var card: scroller.timeline.stopped
            visible: card !== null
            flexDirection: "row"
            flexShrink: 0
            height: 1
            marginBottom: 1
            overflow: "hidden"

            Text { flexShrink: 1; text: stopped.card ? stopped.card.text : "" }
            Text { flexShrink: 0; text: "  " }
            Text {
                objectName: "runResume"
                flexShrink: 0
                text: stopped.card ? stopped.card.hint : ""
                color: Theme.colors.dim
                onMouseDown: Shell.dispatch("composer.run.resume")
            }
        }

        // The thread came back from its snooze: a click says it was seen (as does the palette).
        Item {
            id: woke
            objectName: "woke"
            readonly property var card: scroller.timeline.woke
            visible: card !== null
            flexDirection: "row"
            flexShrink: 0
            height: 1
            marginBottom: 1
            overflow: "hidden"

            Text { flexShrink: 1; text: woke.card ? woke.card.text : "" }
            Text { flexShrink: 0; text: "  " }
            Text {
                objectName: "wokeDismiss"
                flexShrink: 0
                text: woke.card ? woke.card.hint : ""
                color: Theme.colors.dim
                onMouseDown: Shell.dispatch("thread.wokeDismiss")
            }
        }
    }
}
