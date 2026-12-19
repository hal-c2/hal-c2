// Where a page sits: links to the pages above it, the last item the page
// itself. A click on a link says which one; a long trail folds its middle
// into an ellipsis that opens it. A screen reader hears a group of links
// named "Breadcrumb", the last item described as the current page.
//
//     Breadcrumb {
//         items: [t`Home`, t`Documents`, t`Reports`]
//         onActivated: (index: int) => stack.go(index)
//     }
//     Breadcrumb { items: [t`Home`, t`Docs`]; iconName: "slash"; linkInk: "#0e7c66" }
//
// The page's `ink`, the links' `linkInk`, the separator's `iconName`,
// `spacing` and `font` a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L
import "breadcrumb.ts" as B

Item {
    id: crumbs

    property list<string> items: []
    // Show at most this many, the middle folded away; 0 shows them all.
    property int maxItems: 0
    property L.Size size: "md"
    property string label: t`Breadcrumb`
    // The page itself, and a hovered link; the links at rest.
    property color ink: Look.baseContent
    property color linkInk: Look.muted
    // The Lucide icon between the steps.
    property string iconName: "chevron-right"
    property real spacing: 4
    // The links' type; the page itself is at least medium.
    property font font
    font.pixelSize: L.fontSize(size)
    // A click, Return or Space on a link: its index into `items`.
    signal activated(index: int)

    // The ellipsis was opened.
    property bool open: false
    readonly property list<int> shown: B.shown(items.length, maxItems, open)

    implicitWidth: trail.implicitWidth
    implicitHeight: trail.implicitHeight

    Accessible.role: Accessible.Grouping
    Accessible.name: label

    Flow {
        id: trail
        width: crumbs.width
        spacing: crumbs.spacing

        Repeater {
            model: crumbs.shown

            Row {
                id: step
                required property int modelData
                required property int index
                readonly property bool folded: modelData === B.gap
                readonly property bool last: index === crumbs.shown.length - 1
                spacing: crumbs.spacing
                height: L.fieldHeight(crumbs.size) * 0.75

                AbstractButton {
                    id: link
                    visible: !step.last || step.folded
                    Layout.alignment: Align.VCenter
                    implicitWidth: step.folded ? height : words.implicitWidth + 8
                    implicitHeight: step.height
                    hoverEnabled: true
                    focusPolicy: FocusPolicy.Strong
                    onClicked: {
                        if (step.folded)
                            crumbs.open = true
                        else
                            crumbs.activated(step.modelData)
                    }
                    Keys.onPressed: (event: KeyEvent) => {
                        if (event.key === Key.Return || event.key === Key.Enter) {
                            link.clicked()
                            event.accepted = true
                        }
                    }

                    Accessible.role: step.folded ? Accessible.Button : Accessible.Link
                    Accessible.name: step.folded ? t`Show ${B.hidden(crumbs.items.length, crumbs.maxItems, crumbs.open)} more` : words.text
                    Accessible.expandable: step.folded
                    Accessible.expanded: false

                    background: Rectangle {
                        radius: Look.radiusSelector
                        fill: step.folded && link.hovered ? Look.base200 : Look.base100
                        opacity: step.folded ? 1 : 0
                        Rectangle {
                            anchors.fill: parent
                            radius: Look.radiusSelector
                            fill: rgba(0, 0, 0, 0)
                            border.width: 2
                            border.color: Look.focusRing
                            visible: link.visualFocus
                        }
                    }
                    contentItem: Item {
                        Text {
                            id: words
                            visible: !step.folded
                            anchors.centerIn: parent
                            text: step.folded ? "" : crumbs.items[step.modelData] ?? ""
                            color: link.hovered ? crumbs.ink : crumbs.linkInk
                            font.family: crumbs.font.family
                            font.pixelSize: crumbs.font.pixelSize
                            font.weight: crumbs.font.weight
                            font.italic: crumbs.font.italic
                            font.underline: link.hovered || crumbs.font.underline
                            Behavior on color { ColorAnimation { duration: Motion.enterSmallFrequent } }
                            Accessible.ignored: true
                        }
                        Glyph {
                            visible: step.folded
                            anchors.centerIn: parent
                            name: "ellipsis"
                            size: L.iconSize(crumbs.size)
                            color: crumbs.linkInk
                        }
                    }
                }
                // The page itself: plain text, not a link.
                Text {
                    objectName: "current page"
                    leftPadding: 4
                    visible: step.last && !step.folded
                    Layout.alignment: Align.VCenter
                    text: crumbs.items[step.modelData] ?? ""
                    color: crumbs.ink
                    font.family: crumbs.font.family
                    font.pixelSize: crumbs.font.pixelSize
                    font.weight: Math.max(crumbs.font.weight, Font.Medium)
                    font.italic: crumbs.font.italic
                    Accessible.role: Accessible.StaticText
                    Accessible.name: text
                    Accessible.description: t`Current page`
                }
                Glyph {
                    visible: !step.last
                    Layout.alignment: Align.VCenter
                    name: crumbs.iconName
                    size: L.iconSize(crumbs.size) - 2
                    color: crumbs.linkInk
                    Accessible.ignored: true
                }
            }
        }
    }
}
