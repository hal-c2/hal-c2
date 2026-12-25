import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// A button. Outline by default (the header pills),
// `subtle` for the ghost buttons, `primary` for the accent one, `destructive`
// for a solid error fill (a destructive confirm); `iconName` is a
// lucide id drawn before the text, `chevron` appends the menu chevron. A
// button with only an icon or only the chevron names itself on hover from its
// accessible name, and one whose text is cut says it whole; `toolTip` says
// something else, or names a button that has text.
// `disabledReason` says why it cannot be pressed: while it is disabled, the tip
// on hover and what a screen reader adds to its name.
// `leading` starts the contents at the button's leading edge, for one as wide as
// a list whose rows it lines up with.
Button {
    id: control

    property bool primary: false
    property bool destructive: false
    property bool subtle: false
    property bool chevron: false
    property bool leading: false
    property string iconName: ""
    property string toolTip: ""
    property string disabledReason: ""
    // The end of `text` that stays whole where the rest elides: a status, line numbers.
    property string keptEnd: ""
    property real iconSize: Theme.icon.md
    // Fills the icon's outline too, for the filled variants (the fast-mode bolt).
    property bool iconFilled: false
    property real chevronSize: Theme.icon.sm
    property real fontPixelSize: Theme.type.body.size
    readonly property bool filled: primary || destructive
    // The destructive fill is a deep error that carries white text at 4.5:1
    // (the theme's destructiveFill, or its error deepened by ThemeStore).
    readonly property color fill: destructive ? Theme.palette.color("destructiveFill", "#b91c1c") : Theme.palette.color("accent", "#2563eb")
    // White on the destructive fill; dark only on a light fill a theme insists on.
    property color tint: destructive ? (fill.hslLightness > 0.6 ? "#111214" : "#ffffff") : primary ? Theme.palette.color("accentForeground", "#ffffff") : Theme.palette.color("text", "#e4e4e7")
    property color iconTint: tint
    property real radius: Theme.radiusMd
    readonly property bool iconOnly: text.length === 0 && iconName.length > 0 && !chevron
    readonly property bool chevronOnly: text.length === 0 && iconName.length === 0 && chevron
    readonly property color accentSurface: Theme.palette.color("accentSurface", "#27272a")
    // The theme owns the surface's alpha (the accent surface); ghost
    // buttons use it as authored, outline ones at half strength. The
    // composer's chips set their own.
    property color hoverFill: Qt.alpha(accentSurface, accentSurface.a * (control.subtle ? 1 : 0.5))
    readonly property color focusRing: Theme.palette.color("focus", "#3b82f6")
    // A lone glyph sits on the button's centre: the padding is what is left
    // of the height, so a 24px chevron half stays square and centred.
    readonly property real glyphPadding: iconOnly ? (height - iconSize) / 2 : (height - chevronSize) / 2

    implicitHeight: Theme.control.md
    topPadding: 0
    bottomPadding: 0
    leftPadding: iconOnly || chevronOnly ? glyphPadding : Theme.space.sm
    rightPadding: iconOnly || chevronOnly ? glyphPadding : Theme.space.sm
    font.pixelSize: fontPixelSize
    font.weight: Font.Medium
    hoverEnabled: true
    scale: down ? 0.97 : 1
    opacity: enabled ? 1 : 0.64
    ToolTip.visible: hovered && ToolTip.text.length > 0
    ToolTip.text: !enabled && disabledReason.length > 0 ? disabledReason : toolTip.length > 0 ? toolTip : iconOnly || chevronOnly ? Accessible.name : label.truncated ? text : ""
    ToolTip.delay: 400
    Accessible.description: enabled ? "" : disabledReason
    // A press puts the tip away until the pointer leaves and comes back.
    onPressed: ToolTip.hide()

    Behavior on scale {
        NumberAnimation {
            duration: 100
            easing.type: Easing.OutCubic
        }
    }

    background: Rectangle {
        radius: control.radius
        color: control.filled ? (control.down ? Qt.darker(control.fill, 1.15) : control.hovered ? Qt.lighter(control.fill, 1.08) : control.fill) : control.hovered || control.down || control.checked ? control.hoverFill : control.subtle ? "transparent" : Theme.palette.color("inputSurface", "#121317")
        // Keyboard focus draws a ring; pointer focus stays quiet.
        border.color: control.visualFocus ? control.focusRing : control.filled || control.subtle ? "transparent" : Theme.palette.color("input", "#27272a")
        border.width: control.visualFocus || !(control.filled || control.subtle) ? 1 : 0
    }

    contentItem: Item {
        implicitWidth: contents.implicitWidth
        implicitHeight: contents.implicitHeight

        RowLayout {
            id: contents
            objectName: "contents"

            anchors.centerIn: parent
            anchors.horizontalCenterOffset: control.leading ? -Math.floor((parent.width - width) / 2) : 0
            width: Math.min(parent.width, implicitWidth)
            spacing: 0

            ShellIcon {
                objectName: "buttonIcon"
                visible: control.iconName.length > 0
                name: control.iconName
                size: control.iconSize
                filled: control.iconFilled
                color: control.iconTint
                Layout.alignment: Qt.AlignVCenter
            }

            Text {
                id: label

                text: control.keptEnd.length > 0 ? control.text.slice(0, -control.keptEnd.length).trim() : control.text
                font: control.font
                color: control.tint
                elide: Text.ElideRight
                verticalAlignment: Text.AlignVCenter
                // No words, no height. Not `visible`: a button measured while
                // hidden (ShellSplitButton) would miss its words arriving.
                Layout.preferredHeight: control.text.length > 0 ? contentHeight : 0
                Layout.leftMargin: control.text.length > 0 && control.iconName.length > 0 ? Theme.space.sm : 0
                Layout.fillWidth: true
                Layout.minimumWidth: 0
            }

            // The slot keeps the end's whole width and only the painted text is cut:
            // a maximum on the laid-out item would feed back into the row's implicit width.
            Item {
                id: keptEndSlot
                visible: control.keptEnd.length > 0
                implicitWidth: keptEndText.implicitWidth
                implicitHeight: keptEndText.implicitHeight
                Layout.leftMargin: control.iconName.length > 0 || control.text.length > 0 ? Theme.space.sm : 0

                Text {
                    id: keptEndText
                    objectName: "buttonKeptEnd"
                    text: control.keptEnd
                    width: Math.min(Math.ceil(implicitWidth), Math.max(0, contents.width - keptEndSlot.x))
                    font: control.font
                    color: control.tint
                    elide: Text.ElideRight
                }
            }

            ShellChevron {
                visible: control.chevron
                direction: "down"
                size: control.chevronSize
                color: control.text.length > 0 || control.iconName.length > 0 ? Theme.palette.color("iconMuted", "#8b8b93") : control.tint
                Layout.leftMargin: control.iconName.length > 0 || control.text.length > 0 || control.keptEnd.length > 0 ? Theme.space.sm : 0
                Layout.alignment: Qt.AlignVCenter
            }
        }
    }
}
