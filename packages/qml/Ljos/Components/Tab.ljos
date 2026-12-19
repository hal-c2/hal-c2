// One tab, as Tabs makes them from its `model`. Its look (variant, size,
// colour) is set by the Tabs it is in; a Tab written by hand in a Tabs sets
// the same ones.
//
//     Tab { text: t`Files`; iconName: "folder"; variant: "box" }
//
// What the look gives (`ink`, `faint`, `mark`, `ground`, `line`,
// `radius`, `padding`, `font`) a using file sets; the text and the plate
// are parts it can replace (`contentItem`, `background`).
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls
import Ljos.Layout
import "look.ts" as L

TabButton {
    id: tab

    // "border", "lift" or "box", as Tabs.
    property string variant: "border"
    property L.Size size: "md"
    property L.Color color: "base"
    // Whether the strip's mark slides to the current tab. Without it (with
    // reduced motion) each tab shows its own mark, fading in and out where
    // it is.
    property bool sliding: false

    readonly property real markOpacity: ownMark.visible ? ownMark.opacity : 0
    // The current tab's text and icon, the others', and the current one's
    // mark (`border`: the line under it; `box`: its ground): the look's for
    // the colour and variant until set.
    property color ink: variant === "box" && color !== "base" ? Look.content(color)
        : color === "base" ? Look.baseContent : Look.ink(color, 4.5)
    property color faint: Look.muted
    property color mark: variant === "border" ? (color === "base" ? Look.baseContent : Look.ink(color, 3))
        : color === "base" ? Look.base100 : Look.fill(color)
    // What its text shows: the ink when current, the base's content under
    // the pointer, faint otherwise.
    readonly property color shown: checked ? ink : hovered ? Look.baseContent : faint
    // `lift`: the raised card's fill (hover follows it) and its edge.
    property color ground: Look.base100
    readonly property color hoverGround: Look.mix(tab.ground, Look.base200, 0.6)
    property color line: Look.mix(Look.base300, Look.baseContent, 0.25)
    // The plate's corners (a lifted card is square at the bottom).
    property real radius: variant === "box" ? Math.max(0, Look.radiusField - 2) : variant === "lift" ? Look.radiusField : 0

    width: implicitWidth
    implicitHeight: L.fieldHeight(size)
    // The space either side of the text; the style's own horizontal
    // padding would win over `padding`, so it follows it.
    padding: L.padding(size)
    horizontalPadding: padding
    verticalPadding: 0
    font.pixelSize: L.fontSize(size)
    hoverEnabled: true
    opacity: enabled ? 1 : 0.5

    Accessible.role: Accessible.PageTab
    Accessible.name: text

    contentItem: Row {
        spacing: tab.padding / 3
        Glyph {
            visible: tab.iconName.length > 0
            name: tab.iconName
            size: L.iconSize(tab.size)
            color: tab.shown
            Layout.alignment: Align.VCenter
        }
        Text {
            // As wide as the heavier text, so the strip stays put as the
            // current tab changes.
            width: Math.max(implicitWidth, heavy.implicitWidth)
            height: tab.height
            text: tab.text
            color: tab.shown
            font.family: tab.font.family
            font.pixelSize: tab.font.pixelSize
            font.weight: tab.checked ? Font.DemiBold : tab.font.weight
            font.italic: tab.font.italic
            align: Text.AlignHCenter
            verticalAlignment: Text.AlignVCenter
            elide: Text.ElideRight
            Accessible.ignored: true
            Behavior on color { ColorAnimation { duration: Motion.enterSmallFrequent } }
        }
        Text {
            id: heavy
            visible: false
            text: tab.text
            font.family: tab.font.family
            font.pixelSize: tab.font.pixelSize
            font.weight: Font.DemiBold
            font.italic: tab.font.italic
            Accessible.ignored: true
        }
    }

    background: Rectangle {
        id: plate
        // `lift`: the current tab is a card raised from the line under the
        // strip, open at the bottom; the others are bare.
        readonly property bool lifted: tab.variant === "lift" && tab.checked
        readonly property real line: Math.max(Look.border, 1)
        radius: tab.radius
        fill: tab.variant === "lift"
            ? (tab.checked ? tab.ground : tab.hovered ? tab.hoverGround : rgba(0, 0, 0, 0))
            : rgba(0, 0, 0, 0)
        // A lifted card stands on the line: square at the bottom.
        bottomLeftRadius: tab.variant === "lift" ? 0 : radius
        bottomRightRadius: tab.variant === "lift" ? 0 : radius
        border.width: lifted ? line : 0
        border.color: tab.line
        Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }

        // The card's bottom edge is cut away, so it opens onto the strip.
        Rectangle {
            visible: plate.lifted
            x: plate.line
            y: plate.height - plate.line
            width: plate.width - 2 * plate.line
            height: plate.line
            fill: tab.ground
        }

        // The tab's own mark, in place of the strip's sliding one.
        Rectangle {
            id: ownMark
            readonly property bool underline: tab.variant === "border"
            visible: !tab.sliding && tab.variant !== "lift"
            y: underline ? plate.height - height : 0
            width: plate.width
            height: underline ? 2 : plate.height
            radius: underline ? 0 : plate.radius
            fill: tab.mark
            opacity: tab.checked ? 1 : 0
            Behavior on opacity { NumberAnimation { duration: Motion.moveSmall; easing.type: Easing.InOutCubic } }
        }

        Rectangle {
            anchors.fill: parent
            anchors.margins: -2
            radius: plate.radius + 2
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: tab.visualFocus
        }
    }
}
