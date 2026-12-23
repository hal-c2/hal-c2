import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// A checkbox in the theme's colours: an `input` outline on
// the canvas, the accent fill with its foreground mark when checked. Replaces
// the stock CheckBox, whose colours come from a system palette.
CheckBox {
    id: control

    padding: 4
    spacing: Theme.space.sm
    font.pixelSize: Theme.type.body.size
    hoverEnabled: true
    opacity: enabled ? 1 : 0.64

    indicator: Rectangle {
        objectName: "box"

        implicitWidth: 16
        implicitHeight: 16
        x: control.text ? (control.mirrored ? control.width - width - control.rightPadding : control.leftPadding) : control.leftPadding + (control.availableWidth - width) / 2
        y: control.topPadding + (control.availableHeight - height) / 2
        radius: Theme.radiusXs
        color: control.checkState === Qt.Unchecked ? Theme.palette.color("inputSurface", "#121317") : Theme.palette.color("accent", "#2563eb")
        border.color: control.checkState === Qt.Unchecked ? Theme.palette.color("input", "#27272a") : Theme.palette.color("accent", "#2563eb")
        border.width: 1

        // Around the box: most themes focus in the accent, which a checked
        // box is already filled with.
        Rectangle {
            objectName: "focusRing"

            anchors.fill: parent
            anchors.margins: -3
            visible: control.visualFocus
            radius: parent.radius + 3
            color: "transparent"
            border.color: Theme.palette.color("focus", "#3b82f6")
            border.width: 2
        }

        ShellIcon {
            anchors.centerIn: parent
            visible: control.checkState !== Qt.Unchecked
            name: control.checkState === Qt.PartiallyChecked ? "minus" : "check"
            size: 12
            color: Theme.palette.color("accentForeground", "#ffffff")
        }
    }

    contentItem: Text {
        leftPadding: control.indicator && !control.mirrored ? control.indicator.width + control.spacing : 0
        rightPadding: control.indicator && control.mirrored ? control.indicator.width + control.spacing : 0
        text: control.text
        font: control.font
        color: control.palette.windowText
        verticalAlignment: Text.AlignVCenter
        elide: Text.ElideRight
    }

    palette.windowText: Theme.palette.color("text", "#e4e4e7")
}
