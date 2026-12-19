// Where one is in a process of steps, as daisyUI's steps: a numbered dot
// for each, joined by a line, with the done ones ticked and those up to the
// current one in a colour. Across, or `vertical` down the page. A screen
// reader reads a list of the steps, each said as "Step 2 of 4" with whether
// it is done or current. `navigable` makes them buttons that say which
// was pressed (`activated`), to go back to one.
//
//     Steps { steps: [t`Register`, t`Choose plan`, t`Purchase`]; current: 1; color: "primary" }
//
// When the current step moves on, the line to it fills from the step
// before; with reduced motion it fades in where it is.
//     Steps { steps: [t`Cart`, t`Pay`]; ground: "#0e7c66"; track: "#e5e5e5"; dot: 40; font.pixelSize: 16 }
//
// What the look gives (`ground`, `ink`, `line`, `track`, `dot`, `font`) a
// using file sets, and a step is replaced whole (`delegate`).
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

Item {
    id: root

    property list<string> steps: []
    // The step one is on, from 0; the ones before it are done.
    property int current: 0
    property L.Color color: "primary"
    property bool vertical: false
    property bool navigable: false
    // What a screen reader calls the list.
    property string label: ""

    signal activated(int index)

    // A reached dot's fill, the number or tick on it, the line to it and
    // its edge in the colour (3:1 on the base), and the dots and the line
    // not reached yet: the look's until set.
    property color ground: color === "base" ? Look.baseContent : Look.fill(color)
    property color ink: color === "base" ? Look.base100 : Look.content(color)
    property color line: color === "base" ? Look.baseContent : Look.ink(color, 3)
    property color track: Look.mix(Look.base100, Look.baseContent, 0.15)
    // How wide a dot is.
    property real dot: 32
    // The steps' names' type; the current one is at least DemiBold.
    property font font
    font.pixelSize: 14
    readonly property color mark: ground
    readonly property color markInk: ink
    // A step is `vertical` tall, or a cell of the row wide.
    readonly property real cell: vertical ? 64 : steps.length > 0 ? width / steps.length : 0
    // How a line comes in: it fills, or with reduced motion it fades.
    readonly property bool filling: !Motion.reduced
    readonly property bool mirrored: LayoutMirroring.enabled

    // One step, given its place (`index`) and its name (`modelData`);
    // `current` says whether it is done, here or still to come.
    property Component delegate: Component {
        AbstractButton {
            id: step
            required property int index
            required property string modelData

            readonly property bool done: index < root.current
            readonly property bool here: index === root.current
            readonly property bool reached: index <= root.current
            // The line from the step before: how far it has filled, 0
            // to 1, and how much it shows.
            property real grown: reached ? 1 : 0
            Behavior on grown {
                enabled: root.filling
                NumberAnimation { duration: Motion.movePanel; easing.type: Easing.OutCubic }
            }
            readonly property real lineShown: root.filling ? grown : 1
            readonly property real lineOpacity: fill.opacity

            objectName: root.objectName.length > 0 ? `${root.objectName}-${index}` : ""
            text: modelData
            width: root.vertical ? root.width : root.cell
            height: root.vertical ? root.cell : root.implicitHeight
            focusPolicy: root.navigable ? FocusPolicy.Strong : FocusPolicy.None
            hoverEnabled: root.navigable
            onClicked: if (root.navigable) root.activated(index)

            Accessible.role: root.navigable ? Accessible.Button : Accessible.ListItem
            Accessible.name: modelData
            Accessible.description: here ? t`Step ${index + 1} of ${root.steps.length}, current`
                : done ? t`Step ${index + 1} of ${root.steps.length}, done`
                : t`Step ${index + 1} of ${root.steps.length}`

            // Where the dot's centre is in the step.
            readonly property real cx: root.vertical ? root.dot / 2 : width / 2
            readonly property real cy: root.dot / 2

            background: Item {
                // The line from the step before, under the dots.
                Item {
                    id: link
                    visible: step.index > 0
                    readonly property real thick: 4
                    x: root.vertical ? step.cx - thick / 2
                        : root.mirrored ? step.cx + root.dot / 2 : step.cx - root.cell + root.dot / 2
                    y: root.vertical ? step.cy - root.cell + root.dot / 2 : step.cy - thick / 2
                    width: root.vertical ? thick : root.cell - root.dot
                    height: root.vertical ? root.cell - root.dot : thick
                    Rectangle {
                        anchors.fill: parent
                        radius: link.thick / 2
                        fill: root.track
                    }
                    Rectangle {
                        id: fill
                        readonly property real length: (root.vertical ? link.height : link.width) * step.lineShown
                        x: root.vertical ? 0 : root.mirrored ? link.width - length : 0
                        width: root.vertical ? link.width : length
                        height: root.vertical ? length : link.height
                        radius: link.thick / 2
                        fill: root.line
                        opacity: step.reached ? 1 : 0
                        Behavior on opacity { NumberAnimation { duration: Motion.movePanel; easing.type: Easing.InOutCubic } }
                    }
                }
            }

            contentItem: Item {
                // The dot: the number, or a tick once done.
                Rectangle {
                    id: disc
                    x: step.cx - width / 2
                    width: root.dot
                    height: root.dot
                    radius: width / 2
                    fill: step.reached ? root.ground : root.track
                    // A pale colour's dot keeps a 3:1 edge on the base.
                    border.width: step.reached ? 2 : 0
                    border.color: root.line
                    Behavior on fill { ColorAnimation { duration: Motion.movePanel } }
                    Text {
                        visible: !step.done
                        anchors.centerIn: parent
                        text: `${step.index + 1}`
                        color: step.reached ? root.ink : Look.baseContent
                        font.size: 14
                        font.weight: Font.DemiBold
                        Accessible.ignored: true
                    }
                    Glyph {
                        visible: step.done
                        anchors.centerIn: parent
                        name: "check"
                        size: 16
                        color: root.ink
                    }
                    // The keyboard's place, around the dot.
                    Rectangle {
                        anchors.fill: parent
                        anchors.margins: -3
                        radius: width / 2
                        // (Not rgba(): in a delegate it throws, and
                        // the ring would cover the dot in white.)
                        fill: "transparent"
                        border.width: 2
                        border.color: Look.focusRing
                        visible: step.visualFocus
                    }
                }
                Text {
                    x: root.vertical ? (root.mirrored ? 0 : root.dot + 12) : 4
                    y: root.vertical ? (root.dot - height) / 2 : root.dot + 8
                    width: root.vertical ? step.width - root.dot - 12 : step.width - 8
                    text: step.modelData
                    color: step.reached ? Look.baseContent : Look.muted
                    font.family: root.font.family
                    font.pixelSize: root.font.pixelSize
                    font.weight: step.here ? Math.max(Font.DemiBold, root.font.weight) : root.font.weight
                    font.italic: root.font.italic
                    align: root.vertical ? (root.mirrored ? Text.AlignRight : Text.AlignLeft) : Text.AlignHCenter
                    wrap: Text.WordWrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                    font.underline: root.navigable && step.hovered
                    Accessible.ignored: true
                }
            }
        }
    }

    implicitWidth: vertical ? 240 : Math.max(steps.length * 96, 200)
    implicitHeight: vertical ? steps.length * cell : dot + 8 + 40

    Accessible.role: Accessible.List
    Accessible.name: label

    Box {
        width: root.width
        direction: root.vertical ? Box.Column : Box.Row

        Repeater {
            model: root.steps
            delegate: root.delegate
        }
    }
}
