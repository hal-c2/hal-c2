import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts

Item {
    id: root

    property var plugin

    ColumnLayout {
        anchors.centerIn: parent
        spacing: 12

        Label {
            text: "{{appName}}"
            font.pixelSize: 22
            font.weight: Font.DemiBold
        }

        Label {
            text: qsTr("Plugin ready")
            opacity: 0.72
        }
    }
}
