import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

MenuItem {
    id: control

    property bool destructive: false
    property string iconName: ""
    // A trailing check mark, for menus that show the current choice.
    property bool current: false
    // A project's icon (`projectIcons`), drawn in place of `iconName`.
    property var badge: null
    // The project's name, for the initial drawn when it has no icon (or its
    // image does not load).
    property string badgeName: ""
    // A muted second part after the text (what tells two same-named entries
    // apart); it is elided before the text is, at its end unless
    // `detailElide` says otherwise (a path keeps both ends in the middle).
    property string detail: ""
    property int detailElide: Text.ElideRight
    // Why the item is disabled, drawn as a muted second line under the label.
    // A disabled row gets no hover, so a tooltip could never show it.
    property string reason: ""
    // The keys that run it, as the user reads them ("Ctrl+N"), in the right
    // column where a submenu's chevron would be.
    property string shortcut: ""
    // Where a label too long for the menu is cut. A label that ends in a
    // name (a branch, a project) is cut in the middle, so its tail still
    // tells two apart.
    property int elide: Text.ElideRight

    readonly property bool hasBadge: badge !== null || badgeName.trim().length > 0
    readonly property bool hasIcon: hasBadge || iconName.length > 0

    readonly property bool menuHasIcons: menu !== null && menu.hasIcons === true

    implicitHeight: reason.length > 0 ? Theme.control.md + reasonText.contentHeight + Theme.space.xs : Theme.control.md
    leftPadding: Theme.space.sm
    rightPadding: Theme.space.sm
    font.pixelSize: Theme.type.body.size
    font.weight: Theme.type.body.weight
    hoverEnabled: true
    // The submenu chevron is drawn in the content row; the style's arrow
    // would lie on top of it in the window palette's ink.
    arrow: null
    Accessible.description: [detail, reason].filter(part => part.length > 0).join(". ")

    contentItem: Item {
        // As wide as the main row or the unwrapped reason, whichever is wider,
        // so a long reason widens the menu rather than wrapping.
        implicitWidth: Math.max(mainRow.implicitWidth, control.reason.length > 0 ? reasonText.implicitWidth + reasonText.anchors.leftMargin : 0)
        implicitHeight: Theme.control.md + (control.reason.length > 0 ? reasonText.implicitHeight + Theme.space.xs : 0)

        RowLayout {
            id: mainRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: Math.max(implicitHeight, parent.height - (control.reason.length > 0 ? reasonText.implicitHeight + Theme.space.xs : 0))
            spacing: Theme.space.sm

            ProjectIcon {
                objectName: "menuItemBadge"
                visible: control.hasBadge
                icon: control.badge
                name: control.badgeName
                size: Theme.icon.md
                Layout.alignment: Qt.AlignVCenter
            }

            ShellIcon {
                visible: control.iconName.length > 0 && !control.hasBadge
                name: control.iconName
                size: Theme.icon.md
                color: control.destructive ? Theme.palette.color("destructive", "#f87171") : Theme.palette.color("inkSecondary", "#b8bdc7")
                Layout.alignment: Qt.AlignVCenter
            }

            // The icon column, kept when other rows of the menu have icons.
            Item {
                visible: !control.hasIcon && control.menuHasIcons
                implicitWidth: Theme.icon.md
                implicitHeight: Theme.icon.md
            }

            Item {
                Layout.fillWidth: true
                Layout.alignment: Qt.AlignVCenter
                Layout.minimumWidth: 0
                implicitWidth: control.detail.length > 0 ? labelText.implicitWidth + Theme.space.sm + detailText.implicitWidth : labelText.implicitWidth
                implicitHeight: Math.max(labelText.implicitHeight, control.detail.length > 0 ? detailText.implicitHeight : 0)

                Text {
                    id: labelText

                    objectName: "menuItemLabel"
                    anchors.left: parent.left
                    anchors.top: parent.top
                    anchors.bottom: parent.bottom
                    // The label takes its width first; the detail gets what is left.
                    width: control.detail.length === 0 ? parent.width : Math.min(implicitWidth, parent.width)
                    text: control.text
                    font: control.font
                    color: control.destructive ? Theme.palette.color("destructive", "#f87171") : Theme.palette.color("text", "#f2f3f5")
                    opacity: control.enabled ? 1 : 0.5
                    verticalAlignment: Text.AlignVCenter
                    elide: control.elide
                }

                Text {
                    id: detailText

                    objectName: "menuItemDetail"
                    visible: control.detail.length > 0 && width > 0
                    anchors.left: labelText.right
                    anchors.leftMargin: Theme.space.sm
                    anchors.right: parent.right
                    anchors.top: parent.top
                    anchors.bottom: parent.bottom
                    text: control.detail
                    // A name (a branch, a path) can read as markup.
                    textFormat: Text.PlainText
                    font: control.font
                    color: Theme.palette.color("textMuted", "#8b919e")
                    opacity: control.enabled ? 1 : 0.5
                    verticalAlignment: Text.AlignVCenter
                    elide: control.detailElide
                }
            }

            // The right column: the shortcut, a submenu's chevron, or a
            // picker's check on the current choice.
            Text {
                objectName: "menuItemShortcut"
                visible: control.shortcut.length > 0 && control.subMenu === null
                text: control.shortcut
                font.family: control.font.family
                font.pixelSize: Theme.type.meta.size
                font.features: {
                    "tnum": 1
                }
                color: Theme.palette.color("textMuted", "#8b919e")
                opacity: control.enabled ? 1 : 0.5
                verticalAlignment: Text.AlignVCenter
                Layout.leftMargin: Theme.space.sm
                Layout.alignment: Qt.AlignVCenter
            }

            ShellChevron {
                objectName: "menuItemChevron"
                visible: control.subMenu !== null
                direction: "right"
                size: Theme.icon.sm
                color: Theme.palette.color("textMuted", "#8b919e")
                Layout.alignment: Qt.AlignVCenter
            }

            ShellIcon {
                objectName: "menuItemCheck"
                visible: control.current
                name: "check"
                size: Theme.icon.md
                color: Theme.palette.color("accentText", "#5b8cff")
                Layout.alignment: Qt.AlignVCenter
            }
        }

        Text {
            id: reasonText

            objectName: "menuItemReason"
            visible: control.reason.length > 0
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: control.hasIcon || control.menuHasIcons ? Theme.icon.md + Theme.space.sm : 0
            anchors.bottomMargin: Theme.space.xs
            text: control.reason
            font.family: control.font.family
            font.pixelSize: Theme.type.meta.size
            color: Theme.palette.color("textMuted", "#8b919e")
            wrapMode: Text.Wrap
        }
    }

    // The highlight nests inside the menu's corner, 4px in.
    background: Rectangle {
        objectName: "menuItemHighlight"
        radius: Math.max(0, Theme.radiusLg - Theme.space.xs)
        color: control.highlighted || control.hovered || control.visualFocus ? Theme.palette.color("accentSurface", "#f2f3f514") : "transparent"
    }
}
