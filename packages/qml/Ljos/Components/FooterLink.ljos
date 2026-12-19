// A link in a Footer: its text, underlined while it is pointed at or has
// the keyboard. daisyUI's `link link-hover`.
//
//     FooterLink { text: t`Contact`; onClicked: … }
//
// Its type is `font`; its colour comes from the Footer it is in.
import Ljos.Ui
import Ljos.Core
import Ljos.Controls as C

C.AbstractButton {
    id: link

    // Set by the column it is in.
    property color ink: Look.baseContent
    readonly property bool inFooterColumn: true
    readonly property bool underlined: hovered || visualFocus

    font.pixelSize: 14

    hoverEnabled: true
    focusPolicy: FocusPolicy.Strong
    implicitWidth: words.implicitWidth
    implicitHeight: words.implicitHeight + 2

    Accessible.role: Accessible.Link
    Accessible.name: text

    contentItem: Text {
        id: words
        text: link.text
        color: link.ink
        opacity: link.pressed ? 0.7 : 1
        font.family: link.font.family
        font.pixelSize: link.font.pixelSize
        font.weight: link.font.weight
        font.italic: link.font.italic
        font.underline: link.underlined
        Accessible.ignored: true
    }
    background: Rectangle {
        anchors.fill: parent
        anchors.margins: -3
        radius: 4
        fill: rgba(0, 0, 0, 0)
        border.width: 2
        border.color: Look.focusRing
        visible: link.visualFocus
    }
}
