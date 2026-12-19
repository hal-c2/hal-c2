// One message of a conversation, as daisyUI's chat: a bubble with a tail
// toward who said it, on the start side for the others and the end side
// for one's own, with an avatar beside it, the author and time above and a
// line such as "Seen" below. A screen reader reads it as one line, "author:
// text", described by when it was and the line below.
//
//     ChatBubble { author: "Ada"; time: "12:45"; text: t`Did it build?`
//                  Avatar { name: "Ada"; size: "sm" } }
//     ChatBubble { side: "end"; color: "primary"; text: t`It did.`; footer: t`Seen` }
//
//     ChatBubble { text: t`On my way`; ground: "#0e7c66"; ink: "#ffffff"; radius: 8; padding: 16 }
//
// What the look gives (`ground`, `ink`, `muted`, `radius`, `padding`,
// `font`) a using file sets.
//
// A new bubble rises a little into place as it fades in; with reduced
// motion it only fades.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Layout
import "look.ts" as L
import "chat.ts" as C

Item {
    id: root

    property C.Side side: "start"
    property string author: ""
    property string time: ""
    property string text: ""
    property string footer: ""
    // The bubble's ground: `base` is the page's raised grey.
    property L.Color color: "base"
    property bool tail: true
    // The widest a bubble grows before its text wraps.
    property real maximumBubbleWidth: 420
    // Whether it rises and fades in when it is made (new messages), or is
    // simply there (history).
    property bool entering: true
    // Who said it: an Avatar, beside the bubble at its foot.
    default property alias avatar: avatarSlot.data

    readonly property bool atRight: (side === "end") !== LayoutMirroring.enabled
    // daisyUI's bubble is base-300 on the base; Ljós's own base-300 is the
    // line colour, so take a third of the way to it, as Skeleton does.
    property color ground: color !== "base" ? Look.fill(color)
        : Look.named ? Look.base300 : Look.mix(Look.base200, Look.base300, 0.35)
    // The message's colour, and the time's and the line's below: the
    // look's until set.
    property color ink: Look.content(color)
    property color muted: Look.muted
    // The bubble's corners; the one its tail grows from stays square.
    property real radius: 16
    // Room between the bubble's edge and the message.
    property real padding: 12
    // The message's type.
    property font font
    font.pixelSize: Typography.bodySize
    // How far below its place it still is, and how much it shows.
    property real rise: entering ? 12 : 0
    readonly property real shown: body.opacity
    readonly property real pad: padding
    readonly property real beside: avatarSlot.children.length > 0 ? avatarSlot.childrenRect.width + 8 : 0

    implicitWidth: beside + Math.min(maximumBubbleWidth, message.implicitWidth + 2 * pad) + (tail ? 8 : 0)
    implicitHeight: column.height

    Accessible.role: Accessible.StaticText
    Accessible.name: C.spoken(author, text)
    Accessible.description: C.about(time, footer)

    Behavior on rise { NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic } }
    Component.onCompleted: {
        rise = 0
        body.opacity = 1
    }

    Item {
        id: avatarSlot
        x: root.atRight ? root.width - width : 0
        // At the bubble's foot, as the tail is.
        y: column.y + bubble.y + bubble.height - height
        width: childrenRect.width
        height: childrenRect.height
    }

    Item {
        id: body
        width: root.width
        height: root.height
        opacity: root.entering ? 0 : 1
        Behavior on opacity { NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic } }
        transform: Translate { y: root.rise }

        Column {
            id: column
            readonly property real edge: root.beside + (root.tail ? 8 : 0)
            x: root.atRight ? root.width - edge - width : edge
            width: bubble.width
            spacing: 4

            Row {
                visible: root.author.length > 0 || root.time.length > 0
                spacing: 6
                layoutDirection: root.atRight ? Direction.RightToLeft : Direction.LeftToRight
                Layout.alignment: root.atRight ? Align.Right : Align.Left
                Text {
                    text: root.author
                    color: Look.baseContent
                    font.size: Typography.captionSize
                    font.weight: Font.DemiBold
                    Accessible.ignored: true
                }
                Text {
                    objectName: root.objectName.length > 0 ? `${root.objectName}-time` : ""
                    text: root.time
                    color: root.muted
                    font.size: Typography.captionSize
                    Accessible.ignored: true
                }
            }

            Rectangle {
                id: bubble
                objectName: root.objectName.length > 0 ? `${root.objectName}-bubble` : ""
                width: Math.min(root.maximumBubbleWidth, root.width - column.edge, message.implicitWidth + 2 * root.pad)
                height: message.height + 2 * root.pad - 4
                radius: root.radius
                // The corner the tail grows from is square.
                bottomLeftRadius: root.tail && !root.atRight ? 0 : root.radius
                bottomRightRadius: root.tail && root.atRight ? 0 : root.radius
                fill: root.ground

                Text {
                    id: message
                    x: root.pad
                    y: root.pad - 2
                    width: bubble.width - 2 * root.pad
                    text: root.text
                    color: root.ink
                    font.family: root.font.family
                    font.pixelSize: root.font.pixelSize
                    font.weight: root.font.weight
                    font.italic: root.font.italic
                    wrap: Text.WordWrap
                    Accessible.ignored: true
                }

                // The tail, a curved wedge out of the square corner.
                Shape {
                    visible: root.tail
                    x: root.atRight ? bubble.width : -8
                    y: bubble.height - 12
                    width: 8
                    height: 12
                    ShapePath {
                        strokeWidth: -1
                        fillColor: root.ground
                        startX: root.atRight ? 0 : 8
                        startY: 0
                        PathQuad { x: root.atRight ? 8 : 0; y: 12; controlX: root.atRight ? 0 : 8; controlY: 10 }
                        PathLine { x: root.atRight ? 0 : 8; y: 12 }
                        PathLine { x: root.atRight ? 0 : 8; y: 0 }
                    }
                }
            }

            Text {
                visible: root.footer.length > 0
                Layout.alignment: root.atRight ? Align.Right : Align.Left
                text: root.footer
                color: root.muted
                font.size: Typography.captionSize
                Accessible.ignored: true
            }
        }
    }
}
