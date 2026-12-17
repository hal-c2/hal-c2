// One title of a Menubar and the DropdownMenu it opens; what is written
// in it (DropdownItem, DropdownSeparator) are the menu's rows.
//
//     MenubarMenu {
//         title: t`View`
//         DropdownItem { text: t`Zoom in`; shortcut: "Ctrl+=" }
//         DropdownItem { text: t`Show sidebar`; checkable: true }
//     }
//
// What the look gives its title (`ground`, `ink`, `radius`, `padding`,
// `font`) a using file sets; its DropdownMenu is `menu`.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout
import "look.ts" as L

C.AbstractButton {
    id: trigger

    property string title: ""
    default property alias content: menu.contentData
    // The Menubar it is in tells it these.
    property int index: -1
    property int count: 0
    property int openIndex: -1
    property int focusIndex: -1
    property L.Size size: "md"
    readonly property bool inMenubarMenu: true
    readonly property bool isOpen: menu.visible
    // The title's fill at rest (open, hover and press move it toward the
    // ink), its text, and its corners: the look's until set.
    property color ground: rgba(0, 0, 0, 0)
    property color ink: Look.baseContent
    property real radius: Look.radiusField
    readonly property color shown: isOpen || pressed ? (ground.a === 0 ? Look.mix(Look.base100, ink, 0.1) : Look.shade(ground, ink, 0.1))
        : hovered ? (ground.a === 0 ? Look.mix(Look.base100, ink, 0.06) : Look.shade(ground, ink, 0.06))
        : ground
    // The menu it opens, to set a knob of it.
    readonly property alias menu: menu
    // The space either side of the title.
    padding: L.padding(size) * 0.75
    topPadding: 0
    bottomPadding: 0
    font.pixelSize: L.fontSize(size)
    font.weight: Font.Medium

    text: title
    hoverEnabled: true
    focusPolicy: FocusPolicy.Strong
    implicitHeight: L.fieldHeight(size) - 8
    implicitWidth: words.implicitWidth + leftPadding + rightPadding

    Accessible.role: Accessible.MenuItem
    Accessible.name: title
    Accessible.expandable: true
    Accessible.expanded: isOpen

    onClicked: tell("openIndex", isOpen ? -1 : index)
    onHoveredChanged: {
        if (hovered && openIndex >= 0 && openIndex !== index)
            tell("openIndex", index)
    }
    Keys.onDownPressed: tell("openIndex", index)
    Keys.onReturnPressed: tell("openIndex", index)
    Keys.onLeftPressed: tell("focusIndex", (index + count - 1) % Math.max(count, 1))
    Keys.onRightPressed: tell("focusIndex", (index + 1) % Math.max(count, 1))

    onOpenIndexChanged: {
        if (openIndex === index && !menu.visible)
            menu.popup(trigger, 0, trigger.height + 6)
        else if (openIndex !== index && menu.visible)
            menu.close()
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
        Text {
            id: words
            anchors.centerIn: parent
            text: trigger.title
            color: trigger.ink
            font.family: trigger.font.family
            font.pixelSize: trigger.font.pixelSize
            font.weight: trigger.font.weight
            font.italic: trigger.font.italic
            Accessible.ignored: true
        }
    }

    DropdownMenu {
        id: menu
        objectName: trigger.objectName.length > 0 ? trigger.objectName + "-menu" : ""
        title: trigger.title
        onClosed: {
            if (trigger.openIndex === trigger.index)
                trigger.tell("openIndex", -1)
        }
    }

    // Sets one of the bar's properties: the row it is in is the bar's.
    function tell(key: string, value: int): void {
        const row = trigger.parent
        if (row === null)
            return
        const b = row.parent
        if (typeof b !== "object" || b === null || !("inMenubar" in b))
            return
        if (key === "openIndex")
            b.openIndex = value
        else
            b.focusIndex = value
    }
}
