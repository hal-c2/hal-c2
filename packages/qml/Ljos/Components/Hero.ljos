// The large block at the top of a page: a title, a line or two under it,
// what to do next, and a picture beside it or behind it. daisyUI's hero
// (hero-content, hero-overlay).
//
// Without a picture its text stands in the middle. With a `figure` the
// picture stands beside the text where it fits (at `figureSide`) and over
// it in a narrow window; a `backdrop` is drawn behind everything under a
// shade, the text in the shade's ink. A picture fades in once it has
// loaded; nothing moves, so reduced motion keeps that.
//
//     Hero {
//         title: t`Hello there`
//         description: t`Provident cupiditate voluptatem et in.`
//         actions: [Button { text: t`Get started`; color: "primary" }]
//     }
//
// Its fill, its text, the shade over a backdrop, the space around it,
// the gap between figure and text, the figure's corners and the title's
// type (`ground`, `ink`, `shade`, `padding`, `spacing`, `figureRadius`,
// `font`) a using file sets.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Layout
import "look.ts" as L

Rectangle {
    id: hero

    property string title: ""
    property string description: ""
    property alias actions: actionRow.data
    // A picture beside the text, what it shows (for a screen reader), and
    // which side it stands on: "start" or "end".
    property url figure: ""
    property string figureAlt: ""
    property string figureSide: "start"
    // A picture behind everything, under a shade.
    property url backdrop: ""
    // `base` is the second ground (base-200); any other colour fills it.
    property L.Color color: "base"
    // Below this width a figure stands over the text, not beside it.
    property real breakpoint: 768
    property real minimumHeight: 360

    readonly property bool hasFigure: figure.toString().length > 0
    readonly property bool hasBackdrop: backdrop.toString().length > 0
    readonly property bool horizontal: hasFigure && width >= breakpoint
    readonly property bool centered: !hasFigure || !horizontal
    // The space around it, and between the figure and the text: wider in
    // a wide window.
    property real padding: width >= breakpoint ? 48 : 24
    property real spacing: horizontal ? 48 : 24
    // Its fill, its text, and the shade over a backdrop: from `color`
    // until set.
    property color ground: color === "base" ? Look.base200 : Look.fill(color)
    property color ink: hasBackdrop ? Look.content("neutral")
        : color === "base" ? Look.baseContent : Look.content(color)
    property color shade: rgba(Look.fill("neutral").r, Look.fill("neutral").g, Look.fill("neutral").b, 0.6)
    // The figure's corners.
    property real figureRadius: Look.radiusBox
    // The title's type; the line under it is 16 pixels.
    property font font
    font.pixelSize: width >= breakpoint ? 48 : 36
    font.weight: Font.Bold
    // Whether each picture has loaded and shows.
    readonly property bool showsFigure: figurePicture.status === Image.Ready
    readonly property bool showsBackdrop: backPicture.status === Image.Ready
    readonly property real figureOpacity: figureFrame.opacity

    implicitWidth: 960
    implicitHeight: Math.max(minimumHeight, body.implicitHeight + 2 * padding)
    fill: ground
    clip: true

    Accessible.role: Accessible.Grouping
    Accessible.name: title

    // The backdrop and its shade.
    Image {
        id: backPicture
        anchors.fill: parent
        source: hero.backdrop
        fillMode: Image.PreserveAspectCrop
        asynchronous: true
        opacity: hero.showsBackdrop ? 1 : 0
        Accessible.ignored: true
        Behavior on opacity { NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic } }
    }
    Rectangle {
        visible: hero.hasBackdrop
        anchors.fill: parent
        fill: hero.shade
    }

    Box {
        id: body
        direction: hero.horizontal ? Box.Row : Box.Column
        layoutDirection: hero.horizontal && hero.figureSide === "end" ? Direction.RightToLeft : Direction.LeftToRight
        anchors.centerIn: parent
        width: Math.min(hero.width - 2 * hero.padding, hero.horizontal ? 1024 : 560)
        spacing: hero.spacing

        // The figure, its corners cut to the box's radius.
        Item {
            id: figureFrame
            objectName: hero.objectName.length > 0 ? hero.objectName + "-figure" : ""
            visible: hero.hasFigure
            width: Math.min(hero.horizontal ? 384 : body.width, 384)
            height: figurePicture.implicitWidth > 0 ? width * figurePicture.implicitHeight / figurePicture.implicitWidth : width
            opacity: hero.showsFigure ? 1 : 0
            Layout.alignment: hero.horizontal ? Align.VCenter : Align.HCenter
            Accessible.role: Accessible.Graphic
            Accessible.name: hero.figureAlt
            Accessible.ignored: hero.figureAlt.length === 0
            Behavior on opacity { NumberAnimation { duration: Motion.enterSmall; easing.type: Easing.OutCubic } }

            Rectangle {
                visible: Look.depth > 0
                y: 2
                width: parent.width
                height: parent.height
                radius: hero.figureRadius
                fill: rgba(0, 0, 0, Look.dark ? 0.4 : 0.08)
            }
            Image {
                id: figurePicture
                anchors.fill: parent
                source: hero.figure
                fillMode: Image.PreserveAspectCrop
                asynchronous: true
                visible: false
                Accessible.ignored: true
            }
            Rectangle {
                id: cut
                anchors.fill: parent
                radius: hero.figureRadius
                fill: rgba(0, 0, 0, 1)
                layer.enabled: true
                visible: false
            }
            MultiEffect {
                anchors.fill: parent
                source: figurePicture
                maskSource: cut
                maskEnabled: true
            }
        }

        Column {
            id: words
            width: hero.horizontal ? body.width - figureFrame.width - body.spacing : body.width
            spacing: 0
            Layout.alignment: Align.VCenter

            Text {
                visible: hero.title.length > 0
                width: words.width
                text: hero.title
                color: hero.ink
                font: hero.font
                wrap: Text.WordWrap
                align: hero.centered ? Text.AlignHCenter : Text.AlignLeft
                Accessible.role: Accessible.Heading
                Accessible.name: text
            }
            Text {
                visible: hero.description.length > 0
                width: words.width
                topPadding: 24
                bottomPadding: 24
                text: hero.description
                color: hero.ink
                opacity: 0.8
                font.size: 16
                lineHeight: 1.5
                wrap: Text.WordWrap
                align: hero.centered ? Text.AlignHCenter : Text.AlignLeft
            }
            Item {
                width: words.width
                height: actionRow.height
                visible: actionRow.children.length > 0
                Row {
                    id: actionRow
                    objectName: hero.objectName.length > 0 ? hero.objectName + "-actions" : ""
                    x: hero.centered ? (parent.width - width) / 2 : 0
                    spacing: 8
                }
            }
        }
    }
}
