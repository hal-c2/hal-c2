import QtQuick
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// Folders: the built-in shell with a folder explorer beside the threads,
// filled into DefaultShell's slots rather than laid out anew. The explorer
// goes in `navigationPanel`, and `toolbar` adds a strip under the header
// that says where the explorer is and what a drop there does. The palette is
// yours: there is no theme.json here.
DefaultShell {
    id: root

    // Where the explorer is browsing, kept here so the strip can show it.
    property string browsePath: ""
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    // The browsed folder with the home directory as `~`.
    readonly property string shownPath: browsePath.replace(/^\/(Users|home)\/[^/]+/, "~")

    title: qsTr("%1 · folders").arg(appName)
    navigationPanel: explorerComponent

    Component {
        id: explorerComponent

        FolderExplorer {
            rootPath: root.browsePath
            onRootPathChanged: root.browsePath = rootPath
        }
    }

    toolbar: Item {
        implicitHeight: 32

        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: 16
            anchors.rightMargin: 16
            spacing: 8

            ShellIcon {
                Layout.alignment: Qt.AlignVCenter
                name: "folder-tree"
                size: 14
                color: root.muted
            }

            Text {
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                text: root.browsePath.length > 0 ? root.shownPath : qsTr("No folder open")
                color: root.browsePath.length > 0 ? Theme.palette.color("text", "#e4e4e7") : root.muted
                elide: Text.ElideMiddle
                font.family: Theme.fontMono
                font.pixelSize: 12
            }

            Text {
                Layout.alignment: Qt.AlignVCenter
                // Gives way to the path in a narrow window.
                visible: parent.width > 520
                text: qsTr("Drop a folder on the explorer to open it as a project")
                color: root.muted
                font.family: Theme.fontUi
                font.pixelSize: 12
            }
        }

        Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: 1
            color: Theme.palette.color("border", "#27272a")
        }
    }
}
