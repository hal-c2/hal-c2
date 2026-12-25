import QtQuick
import QtQuick.Layouts
import HalC2.Shell

// What a list, panel or view shows when it has nothing to show, failed, or
// is still loading: an icon in an inset tile, a title, one short sentence and
// at most two actions. Loading, empty and error use the same geometry, so
// nothing jumps when one becomes another; place it by its top, not its
// centre, and the tile and title stay put while the actions come and go.
Item {
    id: root

    // "empty", "loading" or "error": loading and error draw their own icon,
    // and loading's turns.
    property string status: "empty"
    property string iconName: "circle"
    property string title: ""
    // One sentence; it wraps to two lines at most.
    property string description: ""
    // The main action, drawn as the accent button; empty for none.
    property string actionText: ""
    // A second, quieter action; empty for none.
    property string secondaryActionText: ""

    signal actionTriggered
    signal secondaryActionTriggered

    // In a layout it takes the width there is, so a narrow one wraps its
    // sentence; given more height, its content stays at the top.
    Layout.fillWidth: true
    implicitWidth: content.implicitWidth
    implicitHeight: content.implicitHeight

    ColumnLayout {
        id: content

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: 0

        Rectangle {
            objectName: "emptyStateIcon"
            Layout.alignment: Qt.AlignHCenter
            Layout.bottomMargin: Theme.space.xs
            implicitWidth: 40
            implicitHeight: 40
            radius: Theme.radiusMd
            color: Theme.palette.color("inset", "#0a0b0d")
            border.color: Theme.palette.color("border", "#262a31")
            border.width: 1

            StatusIcon {
                anchors.centerIn: parent
                motion: root.status === "loading" ? "spin" : "none"
                name: root.status === "loading" ? "circle-dashed" : root.status === "error" ? "circle-alert" : root.iconName
                size: Theme.icon.xl
                color: root.status === "error" ? Theme.palette.color("warning", "#fbbf24") : Theme.palette.color("inkTertiary", "#8b919e")
            }
        }

        Text {
            objectName: "emptyStateTitle"
            visible: text.length > 0
            Layout.alignment: Qt.AlignHCenter
            Layout.topMargin: Theme.space.sm
            Layout.maximumWidth: 360
            Layout.fillWidth: true
            text: root.title
            color: Theme.palette.color("ink", "#f2f3f5")
            font.pixelSize: Theme.type.title.size
            font.weight: Theme.type.title.weight
            lineHeight: Theme.type.title.lineHeight
            lineHeightMode: Text.FixedHeight
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            elide: Text.ElideRight
        }

        Text {
            objectName: "emptyStateDescription"
            visible: text.length > 0
            Layout.alignment: Qt.AlignHCenter
            Layout.topMargin: Theme.space.sm
            Layout.maximumWidth: 360
            Layout.fillWidth: true
            // Two lines at the usual text size; larger text takes the lines it needs.
            text: root.description
            color: Theme.palette.color("inkSecondary", "#b8bdc7")
            font.pixelSize: Theme.type.body.size
            lineHeight: Theme.type.body.lineHeight
            lineHeightMode: Text.FixedHeight
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
        }

        RowLayout {
            visible: root.actionText.length > 0 || root.secondaryActionText.length > 0
            Layout.alignment: Qt.AlignHCenter
            Layout.topMargin: Theme.space.sm + Theme.space.xs
            spacing: Theme.space.sm

            ShellButton {
                objectName: "emptyStateSecondaryAction"
                visible: root.secondaryActionText.length > 0
                text: root.secondaryActionText
                onClicked: root.secondaryActionTriggered()
            }

            ShellButton {
                objectName: "emptyStateAction"
                visible: root.actionText.length > 0
                primary: true
                text: root.actionText
                onClicked: root.actionTriggered()
            }
        }
    }
}
