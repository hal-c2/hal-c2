import QtQuick
import HalC2.Shell
import HalC2.Bricks

// The bricks' text field at a finger's size, in the theme's colours: Material's
// own fields keep a fill the theme cannot change, on which its hint is hard to read.
ShellTextField {
    implicitHeight: Math.max(48, contentHeight + 2 * Theme.space.sm)
    leftPadding: 16
    rightPadding: 16
    fontPixelSize: Math.round(16 * Theme.fontScale)
}
