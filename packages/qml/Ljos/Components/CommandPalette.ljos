// A dialog for running a command by name: type to filter (command.ts
// ranks the matches), Up and Down to move, Return to run, Escape to close.
// Commands sit under their group's heading. A screen reader hears a dialog
// with a search field and a list whose current command is selected.
//
//     CommandPalette {
//         id: finder
//         commands: [{ id: "new", title: t`New file`, group: t`File`, shortcut: "Ctrl+N" },
//                    { id: "theme", title: t`Change theme`, group: t`View` }]
//         onTriggered: (id: string) => app.run(id)
//     }
//     Shortcut { sequence: "Ctrl+K"; onActivated: finder.open() }
//
// Its `ground`, `ink`, `line`, `radius` and `font` a using file sets; a
// line is drawn by `delegate`, given a C.Entry as `modelData`.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L
import "command.ts" as C

Dialog {
    id: box

    property list<C.Command> commands: []
    property string label: t`Command palette`
    property string placeholder: t`Type a command or search…`
    property string empty: t`No results.`
    // Its ground, the words' ink, its edge and the rule under the field.
    // The current line's ground follows the ground.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.base300
    // Its hint, headings, shortcuts and the search mark: its ink faded
    // toward its ground, as far as still reads (4.5:1) on it and on the
    // current line.
    property color muted: Look.reach(Look.mix(ground, ink, 0.6), ink, [ground, Look.mix(ground, ink, 0.07)], 4.5)
    property real radius: Look.radiusBox
    // Draws a line: given a C.Entry as `modelData` (a heading when its
    // `command` is -1) and its place as `index`. `run(index)` runs it and
    // `current` is the line the keyboard is on.
    property Component delegate: lineDefault
    // Return or a click on a command: its id. The palette closes.
    signal triggered(id: string)

    // What was typed.
    readonly property alias query: field.text
    readonly property list<C.Entry> lines: C.entries(commands, field.text)
    // The line the keyboard is on.
    property int current: C.first(lines)
    onLinesChanged: current = C.first(lines)

    function run(at: int): void {
        const c = box.commands[box.lines[at]?.command ?? -1]
        if (c === undefined)
            return
        box.close()
        box.triggered(c.id)
    }

    parent: Overlay.overlay
    modal: true
    focus: true
    title: label
    width: Math.min(560, (parent?.width ?? 600) - 32)
    height: Math.min(420, (parent?.height ?? 480) - 64)
    x: Math.round(((parent?.width ?? 0) - width) / 2)
    y: Math.round(Math.max(16, ((parent?.height ?? 0) - height) * 0.3))
    padding: 0
    topPadding: 0
    // The field's and the commands' type; headings and shortcuts are
    // smaller.
    font.pixelSize: L.fontSize("md")

    // It comes in a little from above and fades; with reduced motion the
    // engine keeps only the fade.
    enter: Transition {
        NumberAnimation { property: "opacity"; from: 0; to: 1; duration: Motion.enterPanelFrequent; easing.type: Easing.OutCubic }
        NumberAnimation { property: "scale"; from: 0.96; to: 1; duration: Motion.enterPanelFrequent; easing.type: Easing.OutCubic }
    }
    exit: Transition {
        NumberAnimation { property: "opacity"; from: 1; to: 0; duration: Motion.exitPanelFrequent; easing.type: Easing.OutCubic }
    }

    onOpened: {
        field.text = ""
        field.forceActiveFocus()
    }

    background: Rectangle {
        radius: box.radius
        fill: box.ground
        border.width: Look.border
        border.color: box.line
    }
    header: Item {}
    footer: Item {}

    contentItem: Column {
        TextField {
            id: field
            width: box.availableWidth
            implicitHeight: L.fieldHeight("lg")
            leftPadding: 40
            rightPadding: 12
            font: box.font
            color: box.ink
            placeholderText: box.placeholder
            placeholderTextColor: box.muted
            Accessible.name: box.placeholder

            Keys.onPressed: (event: KeyEvent) => {
                if (event.key === Key.Down)
                    box.current = C.step(box.lines, box.current, 1)
                else if (event.key === Key.Up)
                    box.current = C.step(box.lines, box.current, -1)
                else if (event.key === Key.Return || event.key === Key.Enter)
                    box.run(box.current)
                else
                    return
                event.accepted = true
            }

            background: Rectangle {
                fill: box.ground
                topLeftRadius: box.radius
                topRightRadius: box.radius
                Glyph {
                    x: 14
                    anchors.verticalCenter: parent.verticalCenter
                    name: "search"
                    size: 16
                    color: box.muted
                }
                Rectangle { y: parent.height - 1; width: parent.width; height: 1; fill: box.line }
            }
        }

        Item {
            width: box.availableWidth
            height: box.availableHeight - field.height

            Text {
                visible: list.count === 0
                anchors.centerIn: parent
                text: box.empty
                Accessible.role: Accessible.StaticText
                Accessible.name: text
                color: box.muted
                font: box.font
            }

            ListView {
                id: list
                anchors.fill: parent
                anchors.margins: 6
                clip: true
                model: box.lines
                currentIndex: box.current
                keyNavigationEnabled: false
                boundsBehavior: Flickable.StopAtBounds
                onCurrentIndexChanged: if (currentIndex >= 0) positionViewAtIndex(currentIndex, ListView.Contain)
                Accessible.role: Accessible.List
                Accessible.name: box.label

                delegate: box.delegate
            }
        }
    }

    // A line as the palette draws it: a heading, or a command and its
    // shortcut.
    Component {
        id: lineDefault

        AbstractButton {
            id: line
            objectName: box.objectName.length > 0 ? `${box.objectName}-${index}` : ""
            required property C.Entry modelData
            required property int index
            readonly property bool heading: modelData.command < 0
            readonly property C.Command command: box.commands[modelData.command] ?? { id: "", title: "" }
            readonly property bool current: index === box.current

            width: ListView.view.width
            height: heading ? 28 : L.fieldHeight("md")
            hoverEnabled: !heading
            enabled: !heading
            focusPolicy: FocusPolicy.None
            onClicked: box.run(index)
            onHoveredChanged: if (hovered) box.current = index

            Accessible.role: heading ? Accessible.StaticText : Accessible.ListItem
            Accessible.name: heading ? modelData.heading : command.title
            Accessible.selectable: !heading
            Accessible.selected: current

            background: Rectangle {
                radius: Look.radiusSelector
                fill: line.current ? Look.mix(box.ground, box.ink, 0.07) : box.ground
            }
            contentItem: Item {
                Text {
                    x: 8
                    width: parent.width - 16 - keys.width
                    anchors.verticalCenter: parent.verticalCenter
                    text: line.heading ? line.modelData.heading : line.command.title
                    color: line.heading ? box.muted : box.ink
                    font.family: box.font.family
                    font.pixelSize: line.heading ? box.font.pixelSize - 3 : box.font.pixelSize
                    font.weight: line.heading ? Font.DemiBold : box.font.weight
                    font.italic: box.font.italic
                    elide: Text.ElideRight
                    Accessible.ignored: true
                }
                Text {
                    id: keys
                    visible: !line.heading && (line.command.shortcut ?? "").length > 0
                    x: parent.width - width - 8
                    anchors.verticalCenter: parent.verticalCenter
                    text: line.command.shortcut ?? ""
                    color: box.muted
                    font.family: box.font.family
                    font.pixelSize: box.font.pixelSize - 3
                    font.letterSpacing: 1
                    Accessible.ignored: true
                }
            }
        }
    }
}
