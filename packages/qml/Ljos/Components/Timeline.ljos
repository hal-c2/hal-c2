// Things in the order they happened, as daisyUI's timeline: a marker for
// each on a line down the page, when it was beside it and what it was. On
// one side of the line, or `alternate` sides of a line in the middle (a
// wide page); the ones `done` ticked, with the line to them in a colour.
// A screen reader reads a list, each event an item named by its title and
// described by when it was.
//
//     Timeline {
//         label: t`History`
//         events: [{ when: "1984", title: t`First Macintosh`, text: t`…`, done: true },
//                  { when: "1998", title: t`iMac` }]
//     }
//     Timeline { events: history; boxed: true; ground: "#0e7c66"; dot: 32; radius: 2; font.pixelSize: 18 }
//
// What the look gives (`ground`, `ink`, `line`, `track`, `dot`, `radius`,
// `font`) a using file sets, and an event is replaced whole (`delegate`).
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Layout
import "look.ts" as L
import "timeline.ts" as T

Item {
    id: root

    property list<T.Event> events: []
    property L.Color color: "primary"
    // Sides of a line in the middle, by turns; a narrow column wants one side.
    property bool alternate: false
    // Each event in a bordered box, as daisyUI's timeline-box.
    property bool boxed: false
    property string label: ""

    // A done marker's fill, the tick on it, the line to it and its edge
    // in the colour (3:1 on the base), and the line and the markers not
    // done yet: the look's until set.
    property color ground: color === "base" ? Look.baseContent : Look.fill(color)
    property color ink: color === "base" ? Look.base100 : Look.content(color)
    property color line: color === "base" ? Look.baseContent : Look.ink(color, 3)
    property color track: Look.mix(Look.base100, Look.baseContent, 0.15)
    // How wide a marker is.
    property real dot: 24
    // A box's corners, with `boxed`.
    property real radius: Look.radiusBox
    // An event's title's type.
    property font font
    font.pixelSize: Typography.bodyStrongSize
    font.weight: Font.DemiBold
    readonly property color mark: ground
    readonly property color markInk: ink
    readonly property bool mirrored: LayoutMirroring.enabled
    readonly property real gap: 16
    // Where the line runs, from the start edge.
    readonly property real spine: alternate ? width / 2 : dot / 2

    // One event, given its place (`index`) and what it is (`modelData`).
    property Component delegate: Component {
        Item {
            id: event
            required property int index
            required property T.Event modelData

            readonly property bool done: modelData.done === true
            readonly property bool nextDone: root.events[index + 1]?.done === true
            // On the end side of the line, or by turns the start side.
            readonly property bool atStart: root.alternate && index % 2 === 1
            // From the start edge, mirrored for a right-to-left page.
            function place(x: number, w: number): number {
                return root.mirrored ? root.width - x - w : x
            }

            objectName: root.objectName.length > 0 ? `${root.objectName}-${index}` : ""
            width: root.width
            height: Math.max(body.height, root.dot) + (index < root.events.length - 1 ? 24 : 0)

            Accessible.role: Accessible.ListItem
            Accessible.name: modelData.title
            Accessible.description: done ? t`${modelData.when}, done` : modelData.when

            // The line, above the marker to the event before and below it
            // to the next.
            Rectangle {
                visible: event.index > 0
                x: event.place(root.spine - 2, 4)
                width: 4
                height: root.dot / 2
                fill: event.done ? root.line : root.track
            }
            Rectangle {
                visible: event.index < root.events.length - 1
                x: event.place(root.spine - 2, 4)
                y: root.dot / 2
                width: 4
                height: event.height - root.dot / 2
                fill: event.nextDone ? root.line : root.track
            }

            Rectangle {
                objectName: event.objectName.length > 0 ? `${event.objectName}-marker` : ""
                x: event.place(root.spine - root.dot / 2, root.dot)
                width: root.dot
                height: root.dot
                radius: width / 2
                fill: event.done ? root.ground : Look.base100
                border.width: 2
                border.color: event.done ? root.line : root.track
                Glyph {
                    anchors.centerIn: parent
                    visible: event.done || (event.modelData.iconName ?? "").length > 0
                    name: event.done ? "check" : event.modelData.iconName ?? ""
                    size: 14
                    color: event.done ? root.ink : Look.muted
                }
            }

            // When it was, across the line from what it was when they
            // alternate.
            Text {
                id: whenText
                readonly property real room: root.spine - root.dot / 2 - root.gap
                visible: root.alternate
                x: event.place(event.atStart ? root.spine + root.dot / 2 + root.gap : 0, room)
                y: (root.dot - height) / 2
                width: room
                text: event.modelData.when
                color: Look.muted
                font.size: Typography.captionSize
                align: event.atStart === root.mirrored ? Text.AlignRight : Text.AlignLeft
                wrap: Text.WordWrap
                Accessible.ignored: true
            }

            Item {
                id: body
                readonly property real start: event.atStart ? root.spine - root.dot / 2 - root.gap - width
                                                            : root.spine + root.dot / 2 + root.gap
                readonly property real room: root.alternate ? root.spine - root.dot / 2 - root.gap
                                                            : root.width - root.spine - root.dot / 2 - root.gap
                readonly property real pad: root.boxed ? 12 : 0
                x: event.place(start, width)
                // A box is as wide as what it holds; plain text takes the room.
                width: root.boxed ? Math.min(room, Math.max(titleText.implicitWidth, bodyText.implicitWidth,
                                                             onSide.implicitWidth) + 2 * pad) : room
                height: inside.height + 2 * pad

                Rectangle {
                    objectName: event.objectName.length > 0 ? `${event.objectName}-box` : ""
                    visible: root.boxed
                    anchors.fill: parent
                    radius: root.radius
                    fill: Look.base100
                    border.width: Look.border
                    border.color: Look.base300
                }

                Column {
                    id: inside
                    x: body.pad
                    y: body.pad + (root.boxed ? 0 : Math.max(0, (root.dot - titleText.height) / 2 - (onSide.visible ? onSide.height + 2 : 0)))
                    width: body.width - 2 * body.pad
                    spacing: 2
                    readonly property int side: event.atStart !== root.mirrored ? Text.AlignRight : Text.AlignLeft

                    Text {
                        id: onSide
                        visible: !root.alternate
                        width: parent.width
                        text: event.modelData.when
                        color: Look.muted
                        font.size: Typography.captionSize
                        align: inside.side
                        elide: Text.ElideRight
                        Accessible.ignored: true
                    }
                    Text {
                        id: titleText
                        objectName: event.objectName.length > 0 ? `${event.objectName}-title` : ""
                        width: parent.width
                        text: event.modelData.title
                        color: Look.baseContent
                        font.family: root.font.family
                        font.pixelSize: root.font.pixelSize
                        font.weight: root.font.weight
                        font.italic: root.font.italic
                        align: inside.side
                        wrap: Text.WordWrap
                        Accessible.ignored: true
                    }
                    Text {
                        id: bodyText
                        visible: text.length > 0
                        width: parent.width
                        text: event.modelData.text ?? ""
                        color: Look.muted
                        font.size: Typography.bodySize
                        align: inside.side
                        wrap: Text.WordWrap
                        Accessible.role: Accessible.StaticText
                        Accessible.name: text
                    }
                }
            }
        }
    }

    implicitWidth: alternate ? 560 : 320
    implicitHeight: column.height

    Accessible.role: Accessible.List
    Accessible.name: label

    Column {
        id: column
        width: root.width

        Repeater {
            model: root.events
            delegate: root.delegate
        }
    }
}
