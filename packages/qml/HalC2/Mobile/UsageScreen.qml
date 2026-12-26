import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The desktop's Usage page under a bar that leads back, at a finger's size.
ColumnLayout {
    id: screen

    readonly property bool asking: usage.asking

    signal backRequested

    objectName: "usageScreen"
    spacing: 0

    MobileBar {
        Layout.fillWidth: true
        canGoBack: true
        title: qsTr("Usage")
        onBackRequested: screen.backRequested()
    }

    UsagePage {
        id: usage
        objectName: "usagePage"
        Layout.fillWidth: true
        Layout.fillHeight: true
        touch: true
    }
}
