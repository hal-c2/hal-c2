import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// The header's welded pill: an outline action with a chevron half that opens
// a menu. Attach the menu as a child and open it from `menuRequested`.
Item {
    id: split

    property string text: ""
    property string iconName: ""
    property bool actionEnabled: true
    property bool menuEnabled: true
    property string toolTip: ""
    // What the chevron half is called to assistive technology; the default names the action.
    property string menuName: text.length > 0 ? qsTr("More %1 options").arg(text) : qsTr("More options")
    property real maximumTextWidth: 200
    // Icon only, for narrow header strips.
    property bool compact: false
    // Its width with its label and without, whichever it shows, so a strip
    // can choose before it sets `compact`. The chevron half and the seam are
    // the same in both.
    readonly property real fullWidth: Math.min(labelled.implicitWidth, maximumTextWidth) + 1 + Theme.control.sm
    readonly property real compactWidth: Math.min(bare.implicitWidth, maximumTextWidth) + 1 + Theme.control.sm

    signal clicked
    signal menuRequested

    implicitHeight: Theme.control.sm
    implicitWidth: Math.min(action.implicitWidth, maximumTextWidth) + 1 + Theme.control.sm
    opacity: enabled ? 1 : 0.64

    Rectangle {
        anchors.fill: parent
        radius: Theme.radiusMd
        color: Theme.palette.color("inputSurface", "#121317")
        border.color: Theme.palette.color("input", "#27272a")
        border.width: 1
    }

    ShellButton {
        id: action
        objectName: "splitAction"

        anchors.left: parent.left
        anchors.right: separator.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        // The pill is a small control; say so, or the layout lays the
        // button out below its own implicit height.
        implicitHeight: Theme.control.sm
        subtle: true
        // Nested inside the 1px border.
        radius: Math.max(0, Theme.radiusMd - 1)
        leftPadding: Theme.space.sm
        rightPadding: Theme.space.sm
        fontPixelSize: Theme.type.meta.size
        iconName: split.iconName
        enabled: split.actionEnabled
        text: split.compact ? "" : split.text
        Accessible.name: split.text
        toolTip: split.toolTip
        onClicked: split.clicked()
    }

    Rectangle {
        id: separator

        anchors.right: menu.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        anchors.topMargin: 1
        anchors.bottomMargin: 1
        width: 1
        color: Theme.palette.color("input", "#27272a")
    }

    ShellButton {
        id: menu
        objectName: "menu"

        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: Theme.control.sm
        implicitHeight: Theme.control.sm
        subtle: true
        radius: Math.max(0, Theme.radiusMd - 1)
        chevron: true
        chevronSize: Theme.icon.md
        enabled: split.menuEnabled
        // Two split buttons in one header must not both be "More options".
        Accessible.name: split.menuName
        onClicked: split.menuRequested()
    }

    // Never drawn: the action half as it would be with and without its label.
    ShellButton {
        id: labelled

        visible: false
        height: Theme.control.sm
        subtle: true
        leftPadding: Theme.space.sm
        rightPadding: Theme.space.sm
        fontPixelSize: Theme.type.meta.size
        iconName: split.iconName
        text: split.text
    }

    ShellButton {
        id: bare

        visible: false
        height: Theme.control.sm
        subtle: true
        leftPadding: Theme.space.sm
        rightPadding: Theme.space.sm
        iconName: split.iconName
    }
}
