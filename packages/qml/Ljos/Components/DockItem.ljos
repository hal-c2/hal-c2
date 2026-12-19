// One place of a Dock, as a Dock makes them from its `model`: an icon over
// its label, and a line under the icon while it is current.
//
//     DockItem { text: t`Inbox`; iconName: "inbox" }
//
// Its fill at rest, its text and line while current, its text otherwise,
// and its label's type (`ground`, `ink`, `line`, `muted`, `font`) a
// using file sets, or the Dock it is in.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

TabButton {
    id: item

    property string iconName: ""
    property L.Size size: "md"
    property L.Color color: "base"
    // The line grows in from its middle; without it, it fades in.
    property bool growing: true

    // Its fill at rest (hover and press move it toward the ink), its text
    // and icon while current, the line under its icon, and its text and
    // icon otherwise: from `color` until set.
    property color ground: rgba(0, 0, 0, 0)
    property color ink: color === "base" ? Look.baseContent : Look.ink(color, 4.5)
    property color line: color === "base" ? Look.baseContent : Look.ink(color, 3)
    property color muted: Look.muted
    readonly property color shown: checked ? ink : muted
    font.pixelSize: L.fontSize(size) - 1
    // The line under the icon, and how far it has grown and shown.
    readonly property real markWidth: mark.width * stretch.xScale
    readonly property real markOpacity: mark.opacity

    hoverEnabled: true
    opacity: enabled ? 1 : 0.5
    padding: 0

    Accessible.role: Accessible.PageTab
    Accessible.name: text

    contentItem: Item {
        Column {
            anchors.centerIn: parent
            spacing: 2
            Glyph {
                visible: item.iconName.length > 0
                name: item.iconName
                size: L.iconSize(item.size) + 4
                color: item.shown
                Layout.alignment: Align.HCenter
            }
            Item {
                width: 24
                height: 4
                Layout.alignment: Align.HCenter
                Rectangle {
                    id: mark
                    objectName: item.objectName.length > 0 ? item.objectName + "-mark" : ""
                    anchors.horizontalCenter: parent.horizontalCenter
                    y: 1
                    height: 2
                    radius: 1
                    width: 24
                    opacity: item.checked ? 1 : 0
                    fill: item.line
                    transform: Scale {
                        id: stretch
                        origin.x: 12
                        xScale: !item.growing || item.checked ? 1 : 0
                        Behavior on xScale {
                            enabled: item.growing
                            NumberAnimation { duration: Motion.expandSmall; easing.type: Easing.OutCubic }
                        }
                    }
                    Behavior on opacity {
                        NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic }
                    }
                }
            }
            Text {
                text: item.text
                color: item.shown
                font.family: item.font.family
                font.pixelSize: item.font.pixelSize
                font.italic: item.font.italic
                font.weight: item.checked ? Font.DemiBold : item.font.weight
                elide: Text.ElideRight
                Accessible.ignored: true
                Layout.alignment: Align.HCenter
                Behavior on color { ColorAnimation { duration: Motion.enterSmallFrequent } }
            }
        }
    }

    background: Rectangle {
        fill: item.pressed ? (item.ground.a === 0 ? Look.mix(Look.base100, Look.baseContent, 0.08) : Look.shade(item.ground, Look.baseContent, 0.08))
            : item.hovered ? (item.ground.a === 0 ? Look.mix(Look.base100, Look.baseContent, 0.04) : Look.shade(item.ground, Look.baseContent, 0.04))
            : item.ground
        Rectangle {
            anchors.fill: parent
            anchors.margins: 2
            radius: Look.radiusField
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: item.visualFocus
        }
    }
}
