import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// A text input of several lines, drawn as ShellTextField: the input surface
// bordered by `input`, ringed while it holds the caret. It wraps by default.
// It does not scroll: in a page that scrolls, give it
// `Layout.preferredHeight: Math.max(<least>, implicitHeight)` so it grows with
// its text. Where the height must stay bounded, put the form around it in a
// height-capped Flickable (as ScheduledTaskEditor does), not the field in a
// ScrollView: Ljós does not attach TextArea.flickable yet, so the border would
// scroll away with the text (hal-c2/ljos-ui#1075). It clips, so text never
// draws over what follows it.
TextArea {
    id: control

    padding: Theme.space.sm
    clip: true
    wrapMode: TextEdit.Wrap
    font.pixelSize: Theme.type.body.size
    color: Theme.palette.color("text", "#e4e4e7")
    placeholderTextColor: Theme.palette.color("placeholder", "#71717a")
    selectionColor: Theme.palette.color("accent", "#2563eb")
    selectedTextColor: Theme.palette.color("accentForeground", "#ffffff")
    opacity: enabled ? 1 : 0.64

    background: Rectangle {
        radius: Theme.radiusMd
        color: Theme.palette.color("inputSurface", "#121317")
        border.color: control.activeFocus ? Theme.palette.color("focus", "#3b82f6") : Theme.palette.color("input", "#27272a")
        border.width: 1
    }
}
