import QtQuick
import QtQuick.Controls.Material
import HalC2.Shell
import HalC2.Bricks

// A bar button that is one of the bricks' lucide icons, a finger wide.
ToolButton {
    id: button

    property string iconName: ""
    // What the button does, for a screen reader.
    required property string label

    implicitWidth: 48
    implicitHeight: 48
    Accessible.name: label

    // Nothing behind the icon until it is pressed or a key brought the focus
    // to it: Ljós has no Material tool button, and Basic's fills every one.
    topInset: Theme.space.xs
    leftInset: Theme.space.xs
    rightInset: Theme.space.xs
    bottomInset: Theme.space.xs
    background: Rectangle {
        radius: Theme.radiusMd
        color: button.down ? Theme.palette.color("surfaceHover", "#27272a") : "transparent"
        border.color: Theme.palette.color("focus", "#3b82f6")
        border.width: button.visualFocus ? 2 : 0
    }

    contentItem: Item {
        ShellIcon {
            anchors.centerIn: parent
            name: button.iconName
            size: 22
            color: Theme.palette.color(button.enabled ? "text" : "textMuted", "#e4e4e7")
        }
    }
}
