import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// A screen's bar: the way back when there is one, its title, then its
// actions (the children). While the connection is not live it says so on a
// line of its own under the title, in the bar's own height.
ToolBar {
    id: bar

    property string title: ""
    property bool canGoBack: false
    // Off where the environment is not what the screen is about: the scanner,
    // looking for another.
    property bool saysConnection: true
    default property alias actions: actions.data

    // The width its actions can take with the start of the title still to be
    // read. A screen with more actions than that offers the rest elsewhere.
    readonly property real actionsRoom: width - 8 - (canGoBack ? 48 + 4 : 12) - Math.round(48 * Theme.fontScale)

    signal backRequested

    // Over the screen under it, whatever that draws past its own top edge.
    z: 1

    // The Theme's bar, with the hairline the desktop's header strip ends in.
    // At large text it is always as tall as its two lines, so a connection
    // that drops doesn't push the screen down.
    background: Rectangle {
        implicitHeight: Math.max(52, bar.saysConnection ? titleLabel.height + Theme.type.meta.lineHeight + Theme.space.xs : 0)
        color: Theme.palette.color("toolbar", "#0b0b0d")

        Rectangle {
            anchors.bottom: parent.bottom
            width: parent.width
            height: 1
            color: Theme.palette.color("toolbarBorder", "#27272a")
        }
    }

    RowLayout {
        anchors.fill: parent
        anchors.leftMargin: 4
        anchors.rightMargin: 4
        spacing: 0

        MobileIconButton {
            objectName: "back"
            visible: bar.canGoBack
            iconName: "chevron-left"
            label: qsTr("Back")
            onClicked: bar.backRequested()
        }

        Item {
            id: heading

            Layout.fillWidth: true
            Layout.leftMargin: bar.canGoBack ? 4 : 12
            // However many actions there are, room for the status's icon.
            Layout.minimumWidth: bar.saysConnection && status.shown ? status.minimumWidth : 0
            implicitWidth: titleLabel.implicitWidth
            implicitHeight: titleLabel.height + (status.visible ? status.height : 0)

            Label {
                id: titleLabel

                objectName: "title"
                anchors.left: parent.left
                anchors.right: parent.right
                text: bar.title
                elide: Text.ElideRight
                font.pixelSize: Math.round(17 * Theme.fontScale)
                font.weight: Font.DemiBold
                Accessible.role: Accessible.Heading
            }

            // A tap on the title opens it too: the line alone is thinner
            // than a finger.
            ConnectionNotice {
                id: status

                rank: 0
                anchors.top: titleLabel.bottom
                anchors.left: parent.left
                anchors.leftMargin: -Theme.space.xs
                flat: true
                compact: true
                maximumWidth: bar.saysConnection ? heading.width : 0
                reach: titleLabel.height
            }
        }

        RowLayout {
            id: actions

            spacing: 0
        }
    }
}
