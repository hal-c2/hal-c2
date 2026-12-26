pragma ComponentBehavior: Bound
import QtQuick
import HalC2.Shell
import "js/findText.js" as FindText

// The marks find in thread draws in one message: everywhere it says `query`,
// the selected match told apart by its colour and its outline. They lie over
// the text and not behind it, since inline code has a ground of its own, and
// belong to the texts they mark, so a collapsed message cuts them and a code
// block scrolls them.
Item {
    id: marks

    // Whose texts() are marked: its TextEdits in reading order (Markdown).
    property Item source: null
    // What the message says before that and cannot be marked (a plan's title).
    property string above: ""
    property string query: ""
    // Which of the message's matches is selected; -1 when none here is.
    property int selected: -1
    // (text, query) => [{start, length}], as TimelineModel.matchesIn.
    property var matchesIn: null
    // Where the top of the selected match is, from the top of this item; -1
    // while it is not drawn.
    property real selectedY: -1
    // How many are drawn, for tests.
    property int drawn: 0
    // More than anyone looks through in one message, and what a letter finds.
    readonly property int limit: 500

    property list<Item> pool

    function draw() {
        drawing.stop();
        const found = [];
        let y = -1;
        if (source && query.length > 0) {
            const said = FindText.drawn(above, source.texts());
            const matches = matchesIn(said.text, query);
            const from = Math.max(0, Math.min(selected - limit / 2, matches.length - limit));
            for (let i = from; i < Math.min(matches.length, from + limit); ++i) {
                for (const box of FindText.boxes(said.parts, matches[i])) {
                    box.selected = i === selected;
                    if (box.selected && y < 0)
                        y = Math.max(0, marks.mapFromItem(box.edit, 0, box.y).y);
                    found.push(box);
                }
            }
        }
        while (pool.length < found.length)
            pool.push(mark.createObject(marks));
        for (let i = 0; i < pool.length; ++i) {
            const box = found[i] ?? null;
            const item = pool[i];
            item.visible = box !== null;
            if (box === null)
                continue;
            item.parent = box.edit;
            item.x = box.x;
            item.y = box.y;
            item.width = box.width;
            item.height = box.height;
            item.selected = box.selected;
        }
        drawn = found.length;
        selectedY = y;
    }

    // Once for everything that changes together, and never after the row it is
    // in is gone, as a Qt.callLater would.
    function redraw() {
        drawing.restart();
    }
    Timer {
        id: drawing

        interval: 0
        onTriggered: marks.draw()
    }

    onSourceChanged: redraw()
    onAboveChanged: redraw()
    onQueryChanged: redraw()
    onSelectedChanged: redraw()
    Component.onCompleted: redraw()
    Connections {
        target: marks.source
        ignoreUnknownSignals: true
        function onTextChanged() {
            marks.redraw();
        }
        function onWidthChanged() {
            marks.redraw();
        }
        function onImplicitHeightChanged() {
            marks.redraw();
        }
    }

    Component {
        id: mark

        Rectangle {
            property bool selected: false

            objectName: selected ? "findMatchSelected" : "findMatch"
            radius: Theme.radiusXs
            color: selected ? Theme.palette.color("accent", "#2563eb") : Theme.palette.color("warning", "#f59e0b")
            // The text under it stays readable.
            opacity: selected ? 0.4 : 0.35
            border.width: selected ? 1 : 0
            border.color: Theme.palette.color("ink", "#f2f3f5")
        }
    }
}
