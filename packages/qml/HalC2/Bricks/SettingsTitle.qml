import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// A settings row's title with what belongs to it (its reset, "Mixed") after
// it, on the same line while there is room. A title longer than its row wraps.
Flow {
    id: line

    property alias text: title.text
    property alias color: title.color
    // The tallest thing on the title's line: what is shorter is centred in it.
    readonly property real lineHeight: {
        let tallest = title.implicitHeight / Math.max(1, title.lineCount);
        for (let i = 0; i < children.length; ++i) {
            const child = children[i];
            if (child !== title && child.visible) tallest = Math.max(tallest, child.implicitHeight);
        }
        return tallest;
    }

    spacing: Theme.space.xs

    Label {
        id: title

        width: Math.min(Math.ceil(implicitWidth), line.width)
        height: Math.max(implicitHeight, line.lineHeight)
        verticalAlignment: Text.AlignVCenter
        color: Theme.palette.color("text", "#e4e4e7")
        font.pixelSize: Theme.type.body.size
        font.weight: Font.Medium
        wrapMode: Text.Wrap
    }
}
