// A link of a Menu that opens on more links: in a column they open under
// it, indented by a line; along a row, in a panel below it. daisyUI's
// nested menu (`<details>` in a menu), shadcn's collapsible sidebar group.
//
// Space or a click opens and closes it, and a screen reader reads it as a
// button that is expanded or not. It grows open as its links fade in; with
// reduced motion it does not grow, it is open at once and its links fade.
//
//     MenuGroup {
//         text: t`Settings`
//         iconName: "settings"
//         MenuLink { text: t`Account` }
//         MenuLink { text: t`Billing` }
//     }
//
// What the look gives its title (`ground`, `ink`, `radius`, `padding`,
// `font`), and the rule and the panel its links hang in (`line`,
// `panelGround`), a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout
import "look.ts" as L

Column {
    id: group

    property string text: ""
    property string iconName: ""
    property bool expanded: false
    property L.Size size: "md"
    property bool compact: false
    // In a column (opens in place) or along a row (opens a panel below).
    property bool vertical: true
    readonly property bool inMenu: true
    default property alias content: body.data

    // How it opens: growing, or (with reduced motion) only fading.
    readonly property bool growing: !Motion.reduced
    readonly property bool fading: Motion.reduced
    // How far open it is drawn: 0 shut, 1 open.
    property real reveal: 0
    // Its title's fill at rest (hover and press tint it with the ink),
    // text and icon, corners, the space at its ends, and its type.
    property color ground: rgba(0, 0, 0, 0)
    property color ink: Look.baseContent
    property real radius: Look.radiusField
    property real padding: L.padding(size) * 0.75
    property font font
    font.pixelSize: L.fontSize(size)
    // The rule the open links hang from in a column, and the fill of the
    // panel they open in along a row.
    property color line: Look.mix(Look.base200, Look.baseContent, 0.2)
    property color panelGround: Look.base100
    readonly property real step: padding
    // How much of the open links shows: the reveal as it grows, or a fade
    // of a built-in opacity (reduced motion finishes declared ones at once).
    readonly property real shown: growing ? reveal : fader.opacity

    Layout.fillWidth: vertical && !compact
    spacing: 2

    Behavior on reveal {
        enabled: group.growing
        NumberAnimation { duration: group.expanded ? Motion.expandSmall : Motion.collapseSmall; easing.type: Easing.OutCubic }
    }

    C.AbstractButton {
        id: head
        width: group.vertical && !group.compact ? group.width : implicitWidth
        implicitHeight: L.fieldHeight(group.size)
        implicitWidth: group.compact ? implicitHeight
            : 3 * group.step + (group.iconName.length > 0 ? L.iconSize(group.size) + group.step : 0)
              + words.implicitWidth + L.iconSize(group.size)
        hoverEnabled: true
        text: group.text
        onClicked: group.expanded = !group.expanded

        Accessible.role: Accessible.Button
        Accessible.name: group.text
        Accessible.expandable: true
        Accessible.expanded: group.expanded

        C.ToolTip.visible: group.compact && (hovered || visualFocus)
        C.ToolTip.text: group.text

        background: Rectangle {
            radius: group.radius
            fill: head.pressed ? (group.ground.a === 0 ? rgba(group.ink.r, group.ink.g, group.ink.b, 0.12) : Look.shade(group.ground, group.ink, 0.12))
                : head.hovered ? (group.ground.a === 0 ? rgba(group.ink.r, group.ink.g, group.ink.b, 0.07) : Look.shade(group.ground, group.ink, 0.07))
                : group.ground
            Rectangle {
                anchors.fill: parent
                anchors.margins: -2
                radius: group.radius + 2
                fill: rgba(0, 0, 0, 0)
                border.width: 2
                border.color: Look.focusRing
                visible: head.visualFocus
            }
        }
        contentItem: Item {
            Row {
                x: group.compact ? (head.width - width) / 2 : group.step
                height: parent.height
                spacing: group.step
                Glyph {
                    visible: group.iconName.length > 0
                    name: group.iconName
                    size: L.iconSize(group.size)
                    color: group.ink
                    Layout.alignment: Align.VCenter
                }
                Text {
                    id: words
                    visible: !group.compact
                    text: group.text
                    color: group.ink
                    font.family: group.font.family
                    font.pixelSize: group.font.pixelSize
                    font.weight: group.font.weight
                    font.italic: group.font.italic
                    elide: Text.ElideRight
                    Accessible.ignored: true
                    Layout.alignment: Align.VCenter
                }
            }
            // The chevron turns as it opens; with reduced motion the one
            // pointing down fades into the one pointing up.
            Item {
                visible: !group.compact
                x: parent.width - width - group.step
                anchors.verticalCenter: parent.verticalCenter
                width: L.iconSize(group.size)
                height: width
                Glyph {
                    name: "chevron-down"
                    size: parent.width
                    color: Look.muted
                    rotation: group.growing ? 180 * group.reveal : 0
                    opacity: group.growing ? 1 : 1 - group.shown
                }
                Glyph {
                    visible: !group.growing
                    name: "chevron-up"
                    size: parent.width
                    color: Look.muted
                    opacity: group.shown
                }
            }
        }
    }

    // In a column: the links, under a line, as tall as `reveal` opens.
    Item {
        id: inline
        visible: group.vertical && height > 0
        width: group.width
        height: Math.round(body.implicitHeight * group.reveal)
        clip: true

        // The line the open links hang from.
        Rectangle {
            visible: !group.compact
            x: group.step + 6
            width: Math.max(Look.border, 1)
            height: body.implicitHeight
            // A rule against the menu's own ground, which may be base-200.
            fill: group.line
            opacity: body.opacity
        }
    }

    // Along a row: the links in a panel below the title.
    C.Popup {
        id: panel
        y: head.height + 4
        padding: 4
        // The keyboard goes into the panel as it opens, as into a menu.
        focus: true
        onClosed: if (!group.vertical) group.expanded = false
        onOpened: {
            for (const c of body.children) {
                if (typeof c === "object" && c !== null && "inMenu" in c && "focus" in c) {
                    // A child's methods cannot be named here, so it takes
                    // the focus of the panel's scope.
                    c.focus = true
                    return
                }
            }
        }
        background: Rectangle {
            radius: Look.radiusBox
            fill: group.panelGround
            border.width: Look.border
            border.color: Look.base300
        }
        contentItem: Item {
            id: floating
            implicitWidth: Math.max(200, body.implicitWidth)
            implicitHeight: body.implicitHeight
        }
    }

    Column {
        id: body
        parent: group.vertical ? inline : floating
        x: group.vertical && !group.compact ? group.step + 6 : 0
        width: parent.width - x
        leftPadding: group.vertical && !group.compact ? group.step : 0
        spacing: 2
        opacity: group.shown
    }

    // A fade under reduced motion: in after it opens at once, and out
    // before it shuts.
    Item { id: fader; visible: false; opacity: 0 }
    NumberAnimation {
        id: fadeIn
        target: fader
        property: "opacity"
        from: 0
        to: 1
        duration: Motion.enterSmall
        easing.type: Easing.OutCubic
    }
    SequentialAnimation {
        id: fadeOut
        NumberAnimation { target: fader; property: "opacity"; to: 0; duration: Motion.exitSmall; easing.type: Easing.InCubic }
        ScriptAction { script: group.reveal = 0 }
    }

    function settle(): void {
        if (!group.vertical) {
            group.reveal = group.expanded ? 1 : 0
            fader.opacity = group.reveal
            if (group.expanded)
                panel.open()
            else
                panel.close()
            return
        }
        if (group.growing)
            group.reveal = group.expanded ? 1 : 0
        else if (group.expanded) {
            fadeOut.stop()
            group.reveal = 1
            fadeIn.restart()
        }
        else {
            fadeIn.stop()
            fadeOut.restart()
        }
    }
    onExpandedChanged: settle()
    onVerticalChanged: settle()

    function spread(): void {
        for (const c of body.children) {
            if (typeof c === "object" && c !== null && "inMenu" in c && "size" in c && "compact" in c && "vertical" in c) {
                c.size = group.size
                c.compact = group.compact
                c.vertical = true
            }
        }
    }
    onSizeChanged: spread()
    onCompactChanged: spread()
    Component.onCompleted: {
        spread()
        reveal = expanded ? 1 : 0
        fader.opacity = reveal
        if (expanded && !vertical)
            panel.open()
    }
}
