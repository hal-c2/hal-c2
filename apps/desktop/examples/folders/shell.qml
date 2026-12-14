import QtQuick
import HalC2.Shell
import HalC2.Bricks

// Folders: the built-in shell with a folder explorer beside the threads,
// filled into DefaultShell's slots rather than laid out anew. The explorer
// goes in `navigationPanel`, headed by the name of the folder it browses (its
// path is the heading's tooltip and the window's title, for the window list);
// with no folder open it says how to choose one. On macOS the heading lies in
// the title band, as Finder's does. The palette is yours: there is no
// theme.json here.
DefaultShell {
    id: root

    // Where the explorer is browsing, kept here for the heading and title.
    property string browsePath: ""
    readonly property string shownPath: homeShortened(browsePath)

    // `path` with a home directory (/home/<user>, /Users/<user> or
    // C:\Users\<user>) as `~`.
    function homeShortened(path) {
        return path.replace(/^(\/(Users|home)\/[^\/]+|[A-Za-z]:[\\\/]Users[\\\/][^\\\/]+)([\\\/]|$)/, "~$3");
    }

    // The last part of `path`: the folder's own name.
    function folderName(path) {
        return path.split(/[\\\/]/).filter(part => part.length > 0).pop() ?? path;
    }

    title: browsePath.length > 0 ? qsTr("%1 — %2").arg(shownPath).arg(appName) : qsTr("%1 · folders").arg(appName)
    navigationPanel: explorerComponent

    Component {
        id: explorerComponent

        FolderExplorer {
            rootPath: root.browsePath
            heading: root.browsePath.length > 0 ? root.folderName(root.shownPath) : qsTr("Explorer")
            headingTip: root.shownPath
            onRootPathChanged: root.browsePath = rootPath
        }
    }
}
