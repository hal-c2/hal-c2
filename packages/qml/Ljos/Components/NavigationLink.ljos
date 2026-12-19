// A link in a NavigationItem's panel: its title and a line about where it
// leads. shadcn's navigation menu list item.
//
//     NavigationLink { text: t`Installation`; description: t`How to add it to an app.`; onClicked: … }
//
// Its fill at rest, its text, its line, its corners, the space inside
// and the title's type (`ground`, `ink`, `muted`, `radius`, `padding`,
// `font`) a using file sets; the line is a pixel under the title.
import Ljos.Ui
import Ljos.Core
import Ljos.Design
import Ljos.Controls as C
import Ljos.Layout

C.AbstractButton {
    id: link

    // A line about where it leads.
    property string description: ""
    // A Lucide icon's name, drawn before the text.
    property string iconName: ""
    readonly property bool inNavigationLink: true
    // Its fill at rest (hover and press move it toward the ink), its
    // title, its line and its corners: the look's until set.
    property color ground: rgba(0, 0, 0, 0)
    property color ink: Look.baseContent
    property color muted: Look.muted
    property real radius: Look.radiusField
    readonly property color shown: pressed ? (ground.a === 0 ? Look.mix(Look.base100, ink, 0.1) : Look.shade(ground, ink, 0.1))
        : hovered || visualFocus ? (ground.a === 0 ? Look.mix(Look.base100, ink, 0.06) : Look.shade(ground, ink, 0.06))
        : ground
    padding: 10
    font.pixelSize: 14
    font.weight: Font.Medium

    hoverEnabled: true
    focusPolicy: FocusPolicy.Strong
    implicitWidth: 240
    implicitHeight: lines.implicitHeight + topPadding + bottomPadding

    Accessible.role: Accessible.Link
    Accessible.name: text
    Accessible.description: description

    background: Rectangle {
        radius: link.radius
        fill: link.shown
        Behavior on fill { ColorAnimation { duration: Motion.enterSmallFrequent } }
        Rectangle {
            anchors.fill: parent
            radius: link.radius
            fill: rgba(0, 0, 0, 0)
            border.width: 2
            border.color: Look.focusRing
            visible: link.visualFocus
        }
    }
    contentItem: Item {
        Row {
            spacing: 10
            Glyph {
                visible: link.iconName.length > 0
                name: link.iconName
                size: 18
                color: link.ink
            }
            Column {
                id: lines
                width: link.width - link.leftPadding - link.rightPadding - (link.iconName.length > 0 ? 28 : 0)
                spacing: 2
                Text {
                    width: lines.width
                    text: link.text
                    color: link.ink
                    font.family: link.font.family
                    font.pixelSize: link.font.pixelSize
                    font.weight: link.font.weight
                    font.italic: link.font.italic
                    elide: Text.ElideRight
                    Accessible.ignored: true
                }
                Text {
                    visible: link.description.length > 0
                    width: lines.width
                    text: link.description
                    color: link.muted
                    font.family: link.font.family
                    font.size: link.font.pixelSize - 1
                    wrap: Text.WordWrap
                    maximumLineCount: 2
                    elide: Text.ElideRight
                    Accessible.ignored: true
                }
            }
        }
    }
}
