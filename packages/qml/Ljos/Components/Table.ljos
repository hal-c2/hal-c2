// Rows under a header, from a list of objects. A sortable column's header
// sorts on a click (ascending, descending, then as they came), the order
// worked out in table.ts; rows can be striped, the header stays while the
// rows scroll, and a click, Space or Return selects a row. A screen reader
// reads a table of column headers, rows and cells, each row selectable.
//
//     Table {
//         label: t`Invoices`
//         columns: [{ key: "id", title: t`Invoice`, sortable: true },
//                   { key: "amount", title: t`Amount`, sortable: true, align: "end" }]
//         rows: [{ id: "INV001", amount: 250 }, { id: "INV002", amount: 150 }]
//         selection: "multiple"; zebra: true
//     }
//
// What the look gives (`ground`, `ink`, `line`, `headerGround`,
// `stripe`, `selectedGround`, `radius`, `padding`, `font`) a using file
// sets; a cell is drawn by `delegate`, given a T.CellData as `modelData`.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L
import "table.ts" as T

Rectangle {
    id: table

    property string label: ""
    property list<T.Column> columns: []
    property list<T.Row> rows: []
    property T.Sort sort: T.unsorted
    property T.Selection selection: "none"
    // Indices into `rows` of the selected rows, whatever the sort.
    property list<int> selected: []
    // Every other row on a faint ground.
    property bool zebra: false
    // The header stays at the top while the rows scroll under it; off, it
    // scrolls away with them.
    property bool pinned: true
    property L.Size size: "md"
    // Its ground, the cells' ink, and its edge and the rules between rows;
    // the header's ground, the striped rows' and a selected row's. Hover
    // follows the ground.
    property color ground: Look.base100
    property color ink: Look.baseContent
    property color line: Look.base300
    property color headerGround: Look.base200
    property color stripe: Look.base200
    property color selectedGround: Look.soft("primary")
    // The space at either side of a cell's words.
    property real padding: L.padding(size) * 0.75
    // The cells' type; the header's is a step smaller and bolder.
    property font font
    font.pixelSize: L.fontSize(size)
    // Draws a cell: given a T.CellData as `modelData` and the column's
    // index as `index`; it sizes itself (`modelData.width` wide).
    property Component delegate: cellDefault
    // Return on a row: the index into `rows`.
    signal activated(index: int)

    // The rows' indices into `rows`, in the order the sort shows them.
    readonly property list<int> order: T.order(rows, sort)
    readonly property real rowHeight: L.fieldHeight(size)
    readonly property real inner: width - 2 * Look.border
    readonly property list<real> widths: T.widths(columns, inner, 2 * rowHeight)
    // The row the keyboard is on, as a place in `order`.
    readonly property alias current: view.currentIndex

    function choose(index: int): void {
        table.selected = T.toggle(table.selected, index, table.selection)
    }

    implicitWidth: 480
    implicitHeight: rowHeight * (order.length + 1) + 2 * Look.border
    radius: Look.radiusBox
    fill: ground
    clip: true

    Accessible.role: Accessible.Table
    Accessible.name: label

    // The header, pinned above the list or as the list's own header.
    Component {
        id: heading

        Rectangle {
            // The list's own copy stands aside while the pinned one shows.
            readonly property bool aside: table.pinned && parent !== pinnedHead
            width: table.inner
            height: aside ? 0 : table.rowHeight
            visible: !aside
            fill: table.headerGround
            topLeftRadius: Math.max(0, table.radius - Look.border)
            topRightRadius: topLeftRadius
            z: 2

            Row {
                Repeater {
                    model: table.columns

                    AbstractButton {
                        id: head
                        required property T.Column modelData
                        required property int index
                        readonly property bool sortable: modelData.sortable ?? false
                        readonly property string direction: T.sortedBy(table.sort, modelData.key)

                        width: table.widths[index] ?? 0
                        height: table.rowHeight
                        hoverEnabled: sortable
                        focusPolicy: sortable ? FocusPolicy.Strong : FocusPolicy.None
                        onClicked: if (sortable) table.sort = T.next(table.sort, modelData.key)

                        Accessible.role: Accessible.ColumnHeader
                        Accessible.name: modelData.title
                        Accessible.description: direction === "ascending" ? t`Sorted ascending`
                            : direction === "descending" ? t`Sorted descending`
                            : sortable ? t`Sortable` : ""

                        background: Rectangle {
                            fill: head.hovered ? Look.shade(table.headerGround, table.ink, 0.05) : table.headerGround
                            Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }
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
                            Row {
                                id: words
                                x: head.modelData.align === "end"
                                    ? head.width - width - table.padding
                                    : table.padding
                                anchors.verticalCenter: parent.verticalCenter
                                spacing: 4
                                layoutDirection: head.modelData.align === "end" ? Direction.RightToLeft : Direction.LeftToRight
                                Text {
                                    text: head.modelData.title
                                    color: head.direction.length > 0 ? table.ink : Look.muted
                                    font.family: table.font.family
                                    font.pixelSize: table.font.pixelSize - 1
                                    font.weight: Font.DemiBold
                                    font.italic: table.font.italic
                                    Layout.alignment: Align.VCenter
                                }
                                Glyph {
                                    visible: head.sortable
                                    name: head.direction === "ascending" ? "arrow-up"
                                        : head.direction === "descending" ? "arrow-down" : "arrow-up-down"
                                    size: L.iconSize(table.size) - 2
                                    color: head.direction.length > 0 ? table.ink : Look.muted
                                    Layout.alignment: Align.VCenter
                                }
                            }
                        }
                    }
                }
            }
            Rectangle { y: parent.height - 1; width: parent.width; height: 1; fill: table.line }
        }
    }

    // A cell as the table draws it: its words, elided, at the column's end
    // for an `align: "end"` column, in tabular figures there.
    Component {
        id: cellDefault

        Item {
            id: cell
            required property T.CellData modelData
            required property int index
            objectName: table.objectName.length > 0 ? `${table.objectName}-${modelData.rowIndex}-${index}` : ""
            width: modelData.width
            height: table.rowHeight
            Accessible.role: Accessible.Cell
            Accessible.name: words.text

            Text {
                id: words
                x: table.padding
                width: cell.width - 2 * x
                anchors.verticalCenter: parent.verticalCenter
                text: cell.modelData.text
                align: cell.modelData.column.align === "end" ? Text.AlignRight : Text.AlignLeft
                color: table.ink
                font.family: table.font.family
                font.pixelSize: table.font.pixelSize
                font.weight: table.font.weight
                font.italic: table.font.italic
                font.features: cell.modelData.column.align === "end" ? ({ "tnum": 1 }) : ({})
                elide: Text.ElideRight
                Accessible.ignored: true
            }
        }
    }

    Loader {
        id: pinnedHead
        x: Look.border
        y: Look.border
        active: table.pinned
        component: heading
        z: 2
    }

    ListView {
        id: view
        x: Look.border
        y: Look.border + (table.pinned ? table.rowHeight : 0)
        width: table.inner
        height: table.height - y - Look.border
        clip: true
        model: table.order
        currentIndex: -1
        keyNavigationEnabled: false
        boundsBehavior: Flickable.StopAtBounds
        activeFocusOnTab: table.order.length > 0
        header: heading

        onActiveFocusChanged: if (activeFocus && currentIndex < 0 && count > 0) currentIndex = 0
        onCurrentIndexChanged: if (currentIndex >= 0) positionViewAtIndex(currentIndex, ListView.Contain)

        Keys.onPressed: (event: KeyEvent) => {
            const n = table.order.length
            const i = view.currentIndex
            if (event.key === Key.Down) {
                view.currentIndex = Math.min(n - 1, i + 1)
            } else if (event.key === Key.Up) {
                view.currentIndex = Math.max(0, i - 1)
            } else if (event.key === Key.Home) {
                view.currentIndex = n > 0 ? 0 : -1
            } else if (event.key === Key.End) {
                view.currentIndex = n - 1
            } else if (event.key === Key.Space && i >= 0) {
                table.choose(table.order[i] ?? -1)
            } else if ((event.key === Key.Return || event.key === Key.Enter) && i >= 0) {
                const at = table.order[i] ?? -1
                if (table.selection !== "none" && table.selected.indexOf(at) < 0)
                    table.choose(at)
                table.activated(at)
            } else {
                return
            }
            event.accepted = true
        }

        delegate: AbstractButton {
            id: line
            // The row's index into `rows`.
            required property int modelData
            required property int index
            readonly property T.Row row: table.rows[modelData] ?? {}
            readonly property bool chosen: table.selected.indexOf(modelData) >= 0
            readonly property bool current: ListView.isCurrentItem && view.activeFocus

            width: ListView.view.width
            height: table.rowHeight
            hoverEnabled: true
            focusPolicy: FocusPolicy.None
            onClicked: {
                view.currentIndex = index
                view.forceActiveFocus()
                table.choose(modelData)
            }

            Accessible.role: Accessible.Row
            Accessible.name: T.text(row, table.columns[0]?.key ?? "")
            Accessible.selectable: table.selection !== "none"
            Accessible.selected: chosen

            background: Rectangle {
                fill: line.chosen ? table.selectedGround
                    : line.hovered ? Look.shade(table.ground, table.ink, 0.04)
                    : table.zebra && line.index % 2 === 1 ? table.stripe
                    : table.ground
                Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }
                Rectangle {
                    visible: line.index < table.order.length - 1
                    y: parent.height - 1; width: parent.width; height: 1
                    fill: table.line
                }
                Rectangle {
                    anchors.fill: parent
                    anchors.margins: 1
                    fill: rgba(0, 0, 0, 0)
                    border.width: 2
                    border.color: Look.focusRing
                    visible: line.current
                }
            }
            contentItem: Row {
                Repeater {
                    model: T.cells(line.row, line.modelData, table.columns, table.widths)
                    delegate: table.delegate
                }
            }
        }

        ScrollBar.vertical: ScrollBar {}
    }

    // The edge, over the rows: the rounded corners stay clean as they
    // scroll beneath.
    Rectangle {
        anchors.fill: parent
        z: 3
        radius: table.radius
        fill: rgba(0, 0, 0, 0)
        border.width: Look.border
        border.color: table.line
    }
}
