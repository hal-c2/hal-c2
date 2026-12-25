import QtQuick
import HalC2.Bricks

// A plugin's `rowMark` for tst_SidebarThreadRow.qml: a badge that says what
// the thread's plugin `says`.
ShellBadge {
    property var plugin
    property var thread

    objectName: "rowMarkFixture"
    text: thread?.plugin?.says ?? ""
}
