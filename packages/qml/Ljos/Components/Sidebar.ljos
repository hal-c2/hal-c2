// A column down the side of an app that holds its Menus: a header, the
// menus, a footer. It collapses to a rail of icons, and on a phone it is
// a Sheet that slides in from the left. shadcn's sidebar
// (`collapsible="icon"`, the sheet on mobile), daisyUI's drawer side.
//
// `toggle()` collapses or expands it, or on a phone opens or shuts its
// sheet: put a Button with the "panel-left" icon in a Navbar for it. The
// links in it lose their text as it collapses (a tooltip shows it, a
// screen reader still reads it). It narrows and widens; with reduced
// motion it takes its new width at once and what it holds fades in.
//
//     Sidebar {
//         id: side
//         label: t`Main`
//         header: [Text { text: t`Acme` }]
//         Menu { MenuLink { text: t`Home`; iconName: "house"; current: true } }
//     }
//     Button { iconName: "panel-left"; text: t`Toggle sidebar`; square: true; onClicked: side.toggle() }
//
// Its fill, its edge, the space inside, the gap between its menus and its
// two widths (`ground`, `line`, `padding`, `spacing`, `full`, `rail`) a
// using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: side

    // What a screen reader calls it, and the title of its sheet.
    property string label: ""
    // As wide as its text, or a rail of icons.
    property bool expanded: true
    // A Sheet from the left rather than a column beside the page: on a
    // phone, by default.
    property bool mobile: Window.width > 0 && Window.width < 768
    property alias header: headColumn.data
    property alias footer: footColumn.data
    default property alias content: body.data

    // Its width expanded, and as a rail: a link of md size, the margins
    // and the line.
    property real full: 256
    property real rail: 58
    // Its fill and the line it meets the page by: the look's until set.
    property color ground: Look.base200
    property color line: Look.base300
    // The space around what it holds, and the gap between its menus.
    property real padding: 8
    property real spacing: 8
    // How it changes width: narrowing and widening, or (with reduced
    // motion) at once while what it holds fades in.
    readonly property bool growing: !Motion.reduced
    readonly property bool fading: Motion.reduced
    // Whether its sheet is open, on a phone.
    readonly property bool sheetOpen: sheet.visible
    // How wide it is drawn; it follows `expanded`.
    property real span: expanded ? full : rail

    implicitWidth: mobile ? 0 : span
    implicitHeight: 480
    // It stays visible on a phone, no wide and drawing nothing, so that
    // it goes on reading the window's width: a hidden item's Window does
    // not follow it.
    clip: true
    fill: mobile ? rgba(0, 0, 0, 0) : ground

    Accessible.role: Accessible.Grouping
    Accessible.name: label
    Accessible.ignored: mobile

    Behavior on span {
        enabled: side.growing
        NumberAnimation { duration: Motion.movePanel; easing.type: Easing.InOutCubic }
    }

    // The line it meets the page by.
    Rectangle {
        x: side.width - width
        width: Math.max(Look.border, 1)
        height: side.height
        fill: side.line
        visible: !side.mobile
    }

    // On a phone what it holds is moved into this sheet; it is declared
    // before it so the place it moves to is there.
    Sheet {
        id: sheet
        side: "left"
        size: "xs"
        title: side.label
        Item {
            id: sheetHolder
            objectName: "sidebar-sheet-holder"
            width: sheet.width - 48
            height: Math.max(0, sheet.height - 120)
        }
    }

    Item {
        id: holder
        visible: !side.mobile
        anchors.fill: parent
    }

    // What it holds; drawn in the column, or moved into the sheet.
    Item {
        id: panel
        objectName: "sidebar-panel"
        parent: side.mobile ? sheetHolder : holder
        width: parent.width
        height: parent.height
        opacity: fader.opacity

        Box {
            id: headColumn
            direction: Box.Column
            x: side.padding
            y: side.padding
            width: panel.width - 2 * side.padding - Look.border
            spacing: 4
        }
        Box {
            id: body
            direction: Box.Column
            x: side.padding
            y: headColumn.y + headColumn.height + (headColumn.children.length > 0 ? side.spacing : 0)
            width: panel.width - 2 * side.padding - Look.border
            spacing: side.spacing
        }
        Box {
            id: footColumn
            direction: Box.Column
            x: side.padding
            y: panel.height - height - side.padding
            width: panel.width - 2 * side.padding - Look.border
            spacing: 4
        }
    }

    // Faded out and in under reduced motion, as the width changes at once.
    Item { id: fader; visible: false; opacity: 1 }
    NumberAnimation {
        id: fadeIn
        target: fader
        property: "opacity"
        from: 0
        to: 1
        duration: Motion.enterSmall
        easing.type: Easing.OutCubic
    }

    function toggle(): void {
        if (side.mobile) {
            if (sheet.visible)
                sheet.close()
            else
                sheet.open()
        } else {
            side.expanded = !side.expanded
        }
    }
    function open(): void {
        if (side.mobile)
            sheet.open()
        else
            side.expanded = true
    }
    function close(): void {
        if (side.mobile)
            sheet.close()
        else
            side.expanded = false
    }

    // What it holds is drawn as it is: bare menus, and only icons while
    // it is a rail.
    function spread(): void {
        const lists = [headColumn.children, body.children, footColumn.children]
        for (const list of lists) {
            for (const c of list) {
                if (typeof c !== "object" || c === null)
                    continue
                if ("compact" in c)
                    c.compact = !side.expanded && !side.mobile
                if ("boxed" in c)
                    c.boxed = false
            }
        }
    }
    onExpandedChanged: {
        spread()
        if (side.fading && !side.mobile)
            fadeIn.restart()
    }
    onMobileChanged: spread()
    Component.onCompleted: spread()
}
