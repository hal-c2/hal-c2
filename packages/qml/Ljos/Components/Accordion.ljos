// Sections under headers, one open at a time or any number. A click,
// Return or Space on a header opens its section, the height growing to
// fit; with reduced motion nothing grows (the engine puts a size at its
// end at once) and the words fade in instead, so the change still reads. Up and Down move between the headers. A screen reader hears each
// header as a button that is expanded or not.
//
//     Accordion {
//         sections: [{ title: t`Is it accessible?`, text: t`Yes.` },
//                    { title: t`Is it styled?`, text: t`It follows the theme.` }]
//         multiple: false
//     }
//
// The headers' `ground`, the words' `ink`, the rules' `line`, the
// marker's `iconName` and the titles' `font` a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L
import "accordion.ts" as A

Column {
    id: accordion

    property list<A.Section> sections: []
    // Any number open at once; off, opening one closes the others.
    property bool multiple: false
    // The open sections' indices.
    property list<int> open: []
    property L.Size size: "md"
    // The headers' ground, the titles' and words' ink, the rule under each
    // section, and the Lucide icon that turns as it opens.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.base300
    property string iconName: "chevron-down"
    // The titles' type; the words take its family, size and style.
    property font font
    font.pixelSize: L.fontSize(size)
    font.weight: Font.Medium

    // How long a section takes to open and to close, in milliseconds; with
    // reduced motion, how long its words take to fade.
    readonly property int opening: Motion.reduced ? Motion.expandPanelFrequent : Motion.expandPanel
    readonly property int closing: Motion.reduced ? Motion.collapsePanelFrequent : Motion.collapsePanel

    function toggle(index: int): void {
        accordion.open = A.toggle(accordion.open, index, accordion.multiple)
    }

    Repeater {
        id: items
        model: accordion.sections

        Column {
            id: item
            required property A.Section modelData
            required property int index
            readonly property bool expanded: accordion.open.indexOf(index) >= 0
            width: accordion.width
            objectName: `section ${index}`

            AbstractButton {
                id: head
                width: item.width
                implicitHeight: Math.max(L.fieldHeight(accordion.size) + 8, title.implicitHeight + 16)
                hoverEnabled: true
                focusPolicy: FocusPolicy.Strong
                onClicked: accordion.toggle(item.index)
                Keys.onPressed: (event: KeyEvent) => {
                    const n = accordion.sections.length
                    let to = -1
                    if (event.key === Key.Down)
                        to = A.step(item.index, 1, n)
                    else if (event.key === Key.Up)
                        to = A.step(item.index, -1, n)
                    else if (event.key === Key.Home)
                        to = 0
                    else if (event.key === Key.End)
                        to = n - 1
                    else if (event.key === Key.Return || event.key === Key.Enter) {
                        accordion.toggle(item.index)
                        event.accepted = true
                        return
                    } else
                        return
                    const other = items.itemAt(to)
                    if (other)
                        other.focusHead()
                    event.accepted = true
                }

                Accessible.role: Accessible.Button
                Accessible.name: item.modelData.title
                Accessible.expandable: true
                Accessible.expanded: item.expanded

                background: Rectangle {
                    fill: accordion.ground
                    Rectangle {
                        anchors.fill: parent
                        anchors.margins: 2
                        radius: Look.radiusSelector
                        fill: rgba(0, 0, 0, 0)
                        border.width: 2
                        border.color: Look.focusRing
                        visible: head.visualFocus
                    }
                }
                contentItem: Item {
                    Text {
                        id: title
                        x: 4
                        width: parent.width - chevron.width - 16
                        anchors.verticalCenter: parent.verticalCenter
                        text: item.modelData.title
                        color: accordion.ink
                        font.family: accordion.font.family
                        font.pixelSize: accordion.font.pixelSize
                        font.weight: accordion.font.weight
                        font.italic: accordion.font.italic
                        font.underline: head.hovered || accordion.font.underline
                        wrap: Text.WordWrap
                        Accessible.ignored: true
                    }
                    Glyph {
                        id: chevron
                        x: parent.width - width - 4
                        anchors.verticalCenter: parent.verticalCenter
                        name: accordion.iconName
                        size: L.iconSize(accordion.size)
                        color: Look.muted
                        rotation: item.expanded ? 180 : 0
                        Behavior on rotation {
                            NumberAnimation {
                                duration: item.expanded ? accordion.opening : accordion.closing
                                easing.type: Easing.OutCubic
                            }
                        }
                    }
                }
            }

            // What the section says; its height grows from nothing to fit.
            Item {
                id: drawer
                objectName: `body ${item.index}`
                width: item.width
                height: item.expanded ? body.implicitHeight : 0
                visible: height > 0
                clip: true
                Behavior on height {
                    NumberAnimation {
                        duration: item.expanded ? accordion.opening : accordion.closing
                        easing.type: Easing.OutCubic
                    }
                }

                Text {
                    id: body
                    objectName: `body text ${item.index}`
                    x: 4
                    width: drawer.width - 8
                    bottomPadding: 16
                    text: item.modelData.text
                    color: accordion.ink
                    font.family: accordion.font.family
                    font.pixelSize: accordion.font.pixelSize
                    font.italic: accordion.font.italic
                    wrap: Text.WordWrap
                    // With reduced motion the words fade in as the height
                    // grows, so less moves and the change still reads.
                    opacity: item.expanded || !Motion.reduced ? 1 : 0
                    Behavior on opacity { NumberAnimation { duration: accordion.opening; easing.type: Easing.OutCubic } }
                    Accessible.role: Accessible.StaticText
                    Accessible.name: text
                }
            }
            Rectangle { width: item.width; height: 1; fill: accordion.line }

            function focusHead(): void {
                head.forceActiveFocus()
            }
        }
    }
}
