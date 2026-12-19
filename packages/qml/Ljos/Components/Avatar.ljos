// A person or a thing shown by a picture, or by the initials of its name
// while there is no picture (none given, still loading, or broken), as
// shadcn's Avatar with its fallback. Round, rounded or square; five sizes;
// a dot that says online or offline; a ring in one of the look's colours.
// A screen reader reads it as a picture named by `name`.
//
//     Avatar { name: "Ada Lovelace"; source: "ada.png" }
//     Avatar { name: "Grace Hopper"; size: "lg"; status: "online"; ring: "primary" }
//     Avatar { name: "Alan Turing"; ground: "#0e7c66"; ink: "#ffffff"; radius: 8 }
//
// What the look gives (`ground` and `ink` of the initials, `line` of the
// ring, `radius`, `font`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import "look.ts" as L
import "avatar.ts" as A

Item {
    id: avatar

    // Whose it is: its initials stand in for the picture, and a screen
    // reader reads it.
    property string name: ""
    property url source: ""
    property L.Size size: "md"
    property A.Shape shape: "circle"
    // The ground of the initials.
    property L.Color color: "neutral"
    // A ring around it in a colour, or "" for none, as daisyUI's
    // `ring ring-offset`.
    property string ring: ""
    property A.Status status: ""
    // An edge in the page's colour, so avatars that overlap stay apart
    // (AvatarGroup sets it).
    property bool stacked: false

    readonly property string initials: A.initials(name)
    readonly property real side: A.side(size)
    // Whether the picture is shown, rather than the initials.
    readonly property bool showsPicture: picture.status === Image.Ready
    readonly property real pictureOpacity: face.opacity
    // The initials' ground and ink, and the ring's line: the look's for
    // `color` and `ring` until set.
    property color ground: Look.fill(color)
    property color ink: Look.content(color)
    property color line: ring.length > 0 ? Look.fill(ring) : rgba(0, 0, 0, 0)
    // Its corners: the shape's until set.
    property real radius: shape === "circle" ? side / 2
        : shape === "rounded" ? Math.min(side / 2, Math.max(Look.radiusBox, Math.round(side / 5))) : 0
    // The initials' type.
    property font font
    font.pixelSize: Math.round(side * 0.4)
    font.weight: Font.Medium
    readonly property real ringGap: ring.length > 0 ? 4 : 0

    implicitWidth: side + 2 * ringGap
    implicitHeight: side + 2 * ringGap

    Accessible.role: Accessible.Graphic
    Accessible.name: status.length > 0 ? `${name} (${status === "online" ? t`online` : t`offline`})` : name

    // The ring, with the page's colour between it and the avatar.
    Rectangle {
        visible: avatar.ring.length > 0
        anchors.fill: parent
        radius: avatar.radius + avatar.ringGap
        fill: rgba(0, 0, 0, 0)
        border.width: 2
        border.color: avatar.line
    }

    Item {
        id: body
        x: avatar.ringGap
        y: avatar.ringGap
        width: avatar.side
        height: avatar.side

        // The initials, on their colour, until the picture is there.
        Rectangle {
            anchors.fill: parent
            radius: avatar.radius
            fill: avatar.ground
            Text {
                anchors.centerIn: parent
                text: avatar.initials
                color: avatar.ink
                font.family: avatar.font.family
                font.pixelSize: avatar.font.pixelSize
                font.weight: avatar.font.weight
                font.italic: avatar.font.italic
                Accessible.ignored: true
            }
        }

        // The picture, cut to the avatar's shape by a mask of that shape.
        Image {
            id: picture
            anchors.fill: parent
            source: avatar.source
            fillMode: Image.PreserveAspectCrop
            sourceSize.width: avatar.side * 2
            sourceSize.height: avatar.side * 2
            asynchronous: true
            visible: false
            // The avatar itself is the picture a screen reader reads.
            Accessible.ignored: true
        }
        Rectangle {
            id: cut
            anchors.fill: parent
            radius: avatar.radius
            fill: rgba(0, 0, 0, 1)
            layer.enabled: true
            visible: false
        }
        MultiEffect {
            id: face
            anchors.fill: parent
            source: picture
            maskSource: cut
            maskEnabled: true
            // Fades in once it has loaded, over the initials; nothing
            // moves, so reduced motion keeps it.
            opacity: avatar.showsPicture ? 1 : 0
            Behavior on opacity { NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic } }
        }

        // An edge in the page's colour where avatars overlap.
        Rectangle {
            visible: avatar.stacked
            anchors.fill: parent
            anchors.margins: -2
            radius: avatar.radius + 2
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.base100
        }

        // Online or offline, at the top end corner.
        Rectangle {
            visible: avatar.status.length > 0
            readonly property real dot: Math.max(8, Math.round(avatar.side * 0.25))
            width: dot
            height: dot
            radius: dot / 2
            x: avatar.LayoutMirroring.enabled ? 0 : body.width - dot
            y: 0
            fill: avatar.status === "online" ? Look.fill("success") : Look.mix(Look.base300, Look.baseContent, 0.4)
            border.width: 2
            border.color: Look.base100
        }
    }
}
