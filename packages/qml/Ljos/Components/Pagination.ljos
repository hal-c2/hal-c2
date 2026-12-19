// A pager: Previous, the page numbers and Next. A long run of pages keeps
// the first, the last and those around the current one, with an ellipsis
// for each run left out (worked out in pagination.ts). A screen reader
// hears a group of buttons named "Page 3", the current one described as
// the current page; Previous and Next are off at either end.
//
//     Pagination {
//         pages: 12
//         page: 1
//         onPageChanged: list.load(page)
//     }
//     Pagination { pages: 8; ink: "#0e7c66"; line: "#0e7c66"; radius: 999 }
//
// The buttons' `ink`, the current page's `line`, their `radius` and
// `font` a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Layout
import "look.ts" as L
import "pagination.ts" as P

Row {
    id: pager

    // From 1 to `pages`.
    property int page: 1
    property int pages: 1
    // How many pages either side of the current one stay in view.
    property int siblings: 1
    // Previous and Next say so; off, they are arrows alone.
    property bool labels: true
    property L.Size size: "md"
    property string label: t`Pagination`
    // The numbers' and arrows' colour, the current page's outline, and
    // every button's corners.
    property color ink: Look.baseContent
    property color line: Look.ink("base", 4.5)
    property real radius: Look.radiusField
    // The numbers' and words' type; the current page's number is bolder.
    property font font
    font.pixelSize: L.fontSize(size)

    readonly property list<int> shown: P.pages(page, pages, siblings)

    function go(to: int): void {
        pager.page = P.clamp(to, pager.pages)
    }

    spacing: 4
    Accessible.role: Accessible.Grouping
    Accessible.name: label

    Button {
        objectName: "previous"
        variant: "ghost"
        size: pager.size
        ink: pager.ink
        radius: pager.radius
        font.family: pager.font.family
        font.pixelSize: pager.font.pixelSize
        font.italic: pager.font.italic
        iconName: "chevron-left"
        text: pager.labels ? t`Previous` : ""
        square: !pager.labels
        enabled: pager.page > 1
        onClicked: pager.go(pager.page - 1)
        Accessible.name: t`Previous page`
    }
    Repeater {
        model: pager.shown

        Item {
            id: slot
            required property int modelData
            readonly property bool skipped: modelData === P.gap
            readonly property bool current: modelData === pager.page
            width: L.fieldHeight(pager.size)
            height: width

            Button {
                objectName: pager.objectName.length > 0 && !slot.skipped ? `${pager.objectName}-${slot.modelData}` : ""
                visible: !slot.skipped
                anchors.fill: parent
                square: true
                size: pager.size
                ink: pager.ink
                line: pager.line
                radius: pager.radius
                variant: slot.current ? "outline" : "ghost"
                text: `${slot.modelData}`
                onClicked: pager.go(slot.modelData)
                Accessible.name: t`Page ${slot.modelData}`
                Accessible.description: slot.current ? t`Current page` : ""

                // A square button hides its text; a number is its face.
                contentItem: Text {
                    text: `${slot.modelData}`
                    align: Text.AlignHCenter
                    verticalAlignment: Text.AlignVCenter
                    color: pager.ink
                    font.family: pager.font.family
                    font.pixelSize: pager.font.pixelSize
                    font.weight: slot.current ? Font.DemiBold : pager.font.weight
                    font.italic: pager.font.italic
                    font.features: ({ "tnum": 1 })
                    Accessible.ignored: true
                }
            }
            Glyph {
                visible: slot.skipped
                anchors.centerIn: parent
                name: "ellipsis"
                size: L.iconSize(pager.size)
                color: pager.ink
                Accessible.ignored: true
            }
        }
    }
    Button {
        variant: "ghost"
        size: pager.size
        ink: pager.ink
        radius: pager.radius
        font.family: pager.font.family
        font.pixelSize: pager.font.pixelSize
        font.italic: pager.font.italic
        iconName: "chevron-right"
        text: pager.labels ? t`Next` : ""
        square: !pager.labels
        enabled: pager.page < pager.pages
        onClicked: pager.go(pager.page + 1)
        Accessible.name: t`Next page`
        // The arrow after the word, the way it points.
        LayoutMirroring.enabled: true
        LayoutMirroring.childrenInherit: true
    }
}
