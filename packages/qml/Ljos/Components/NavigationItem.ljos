// A title of a NavigationMenu and the panel it opens: what is written in
// it (NavigationLinks, or anything else) is laid out in `columns` in the
// panel.
//
//     NavigationItem {
//         title: t`Components`
//         columns: 2
//         panelWidth: 520
//         NavigationLink { text: t`Alert`; description: t`A message that wants to be read.` }
//         NavigationLink { text: t`Dialog`; description: t`A window over the page.` }
//     }
//
// What the look gives its title (`ground`, `ink`, `muted` for the chevron,
// `radius`, `padding`, `font`) a using file sets; the gap between the
// links in its panel is `spacing`, and the Popover itself is `panel`.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout
import "look.ts" as L

C.AbstractButton {
    id: trigger

    property string title: ""
    // How wide its panel is, and in how many columns it lays its links;
    // narrower in a narrow window, with fewer columns where they would be
    // under 160 wide.
    property real panelWidth: 400
    property int columns: 1
    readonly property real across: Window.width > 0 ? Math.min(panelWidth, Window.width - 16) : panelWidth
    readonly property int laid: Math.max(1, Math.min(columns, Math.floor((across - 16 + 4) / 164)))
    default property alias content: grid.data
    // The NavigationMenu it is in tells it these.
    property int index: -1
    property int count: 0
    property int openIndex: -1
    property int focusIndex: -1
    property L.Size size: "md"
    readonly property bool inNavigationItem: true
    readonly property bool isOpen: panel.visible
    // The panel, for a test, an agent or a using file to set a knob of.
    readonly property alias panel: panel
    // The title's fill at rest (open, hover and press move it toward the
    // ink), its text, its chevron and its corners: the look's until set.
    property color ground: rgba(0, 0, 0, 0)
    property color ink: Look.baseContent
    property color muted: Look.muted
    property real radius: Look.radiusField
    readonly property color shown: isOpen || pressed ? (ground.a === 0 ? Look.mix(Look.base100, ink, 0.1) : Look.shade(ground, ink, 0.1))
        : hovered ? (ground.a === 0 ? Look.mix(Look.base100, ink, 0.06) : Look.shade(ground, ink, 0.06))
        : ground
    // The space either side of the title, and between the panel's links.
    padding: L.padding(size) * 0.75
    topPadding: 0
    bottomPadding: 0
    spacing: 4
    font.pixelSize: L.fontSize(size)
    font.weight: Font.Medium

    text: title
    hoverEnabled: true
    focusPolicy: FocusPolicy.Strong
    implicitHeight: L.fieldHeight(size)
    implicitWidth: words.implicitWidth + chevron.width + 6 + leftPadding + rightPadding

    Accessible.role: Accessible.Button
    Accessible.name: title
    Accessible.expandable: true
    Accessible.expanded: isOpen

    onClicked: tell("openIndex", isOpen ? -1 : index)
    onHoveredChanged: {
        if (!hovered) {
            wait.stop()
        } else if (openIndex >= 0 && openIndex !== index) {
            tell("openIndex", index)
        } else if (openIndex < 0) {
            wait.restart()
        }
    }
    Keys.onDownPressed: tell("openIndex", index)
    Keys.onLeftPressed: tell("focusIndex", (index + count - 1) % Math.max(count, 1))
    Keys.onRightPressed: tell("focusIndex", (index + 1) % Math.max(count, 1))

    // A moment's pointing opens it, so passing over it on the way down the
    // page does not.
    Timer {
        id: wait
        interval: 150
        onTriggered: if (trigger.hovered) trigger.tell("openIndex", trigger.index)
    }

    onOpenIndexChanged: {
        if (openIndex === index && !panel.visible)
            panel.open()
        else if (openIndex !== index && panel.visible)
            panel.close()
    }
    onFocusIndexChanged: {
        if (focusIndex === index)
            trigger.forceActiveFocus()
    }
    onActiveFocusChanged: {
        if (activeFocus)
            tell("focusIndex", index)
    }

    background: Rectangle {
        radius: trigger.radius
        fill: trigger.shown
        Rectangle {
            anchors.fill: parent
            anchors.margins: -2
            radius: trigger.radius + 2
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: trigger.visualFocus
        }
    }
    contentItem: Item {
        Row {
            anchors.centerIn: parent
            spacing: 6
            Text {
                id: words
                text: trigger.title
                color: trigger.ink
                font.family: trigger.font.family
                font.pixelSize: trigger.font.pixelSize
                font.weight: trigger.font.weight
                font.italic: trigger.font.italic
                Accessible.ignored: true
                Layout.alignment: Align.VCenter
            }
            Glyph {
                id: chevron
                name: "chevron-down"
                size: 12
                color: trigger.muted
                rotation: trigger.isOpen ? 180 : 0
                Layout.alignment: Align.VCenter
                Behavior on rotation {
                    enabled: !Motion.reduced
                    NumberAnimation { duration: Motion.expandSmall; easing.type: Easing.OutCubic }
                }
            }
        }
    }

    Popover {
        id: panel
        objectName: trigger.objectName.length > 0 ? trigger.objectName + "-panel" : ""
        width: trigger.across
        padding: 8
        topPadding: 2
        bottomPadding: 8
        onClosed: {
            if (trigger.openIndex === trigger.index)
                trigger.tell("openIndex", -1)
        }
        onOpened: {
            for (const c of grid.children) {
                if (typeof c === "object" && c !== null && "inNavigationLink" in c && "focus" in c) {
                    c.focus = true
                    return
                }
            }
        }

        Flow {
            id: grid
            width: trigger.across - 16
            spacing: trigger.spacing
        }
    }

    // Lays the links in columns.
    function spread(): void {
        // From `across` itself, as the grid's width may not have followed it yet.
        const each = Math.floor((trigger.across - 16 - (trigger.laid - 1) * grid.spacing) / trigger.laid)
        for (const c of grid.children) {
            if (typeof c === "object" && c !== null && "inNavigationLink" in c)
                c.width = each
        }
    }
    onLaidChanged: spread()
    onAcrossChanged: spread()
    Component.onCompleted: spread()

    // Sets one of the menu's properties: the row it is in is the menu's.
    function tell(key: string, value: int): void {
        const row = trigger.parent
        if (row === null)
            return
        const n = row.parent
        if (typeof n !== "object" || n === null || !("inNavigation" in n))
            return
        if (key === "openIndex")
            n.openIndex = value
        else
            n.focusIndex = value
    }
}
