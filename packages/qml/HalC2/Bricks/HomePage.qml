import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Dialogs
import QtQuick.Layouts
import HalC2.Shell

// Home, with no thread chosen (the route `home`). The shell moves on from here
// to a draft of the most recent project (DraftController), so with projects
// home shows nothing, unless that draft could not be started: then it says so
// and offers to try again. With no projects yet the user is asked what to work
// on and offered to add one. Before the MC's first word there is nothing to
// say but how the connection is doing, and the window's status says that here,
// in the middle, rather than at the window's edge.
Rectangle {
    id: home

    readonly property var sidebar: Shell.state.sidebar ?? null
    readonly property bool hasProjects: sidebar !== null && (sidebar.projects ?? []).length > 0
    readonly property bool failed: (Shell.state.landing ?? null)?.failed === true
    // Nothing to say while the draft opens.
    readonly property bool opening: hasProjects && !failed
    readonly property bool waiting: sidebar === null

    color: Theme.palette.color("canvas", "#0b0b0d")

    // Placed by its top a third of the way down, so the invitation and the
    // failure keep the tile and title in one place.
    ShellEmptyState {
        id: message

        objectName: "homeState"
        anchors.horizontalCenter: parent.horizontalCenter
        y: Math.round(home.height / 3)
        visible: !home.opening && !home.waiting
        status: home.failed ? "error" : "empty"
        iconName: "folder-plus"
        title: home.failed ? qsTr("Couldn’t start a new thread") : qsTr("What should we work on?")
        description: home.failed ? qsTr("The project is still available. Try opening the draft again.")
            : !home.hasProjects ? qsTr("Add a project to start your first thread.") : ""
        actionText: home.failed ? qsTr("Try again") : qsTr("Add project")
        onActionTriggered: {
            if (home.failed)
                Shell.dispatch("landing.retry");
            // A local folder is picked here, as the sidebar does; without local folders the command palette asks.
            else if (Shell.localFolderImportEnabled && (home.sidebar.localFolders ?? false))
                addProjectDialog.open();
            else
                Shell.dispatch("project.add");
        }
    }

    // Secondary CTA so newcomers with no projects yet can jump straight into App Templates.
    ShellButton {
        objectName: "homeNewFromTemplate"
        anchors.horizontalCenter: parent.horizontalCenter
        y: message.y + message.height + Theme.space.sm
        visible: !home.opening && !home.waiting && !home.failed && !home.hasProjects
        text: qsTr("New app from template")
        onClicked: Shell.dispatch("templates.open", {})
    }

    // The window's connection: first in line for it while home waits on it,
    // then under home's message in a window with no other place. As wide as
    // home leaves, its icon alone where that is less than its word's.
    Item {
        anchors.horizontalCenter: parent.horizontalCenter
        y: message.y + (home.waiting ? 0 : message.height + Theme.space.sm + (!home.failed && !home.hasProjects ? 44 : 0))
        width: connection.width
        height: connection.height
        visible: !home.opening

        ConnectionNotice {
            id: connection

            rank: home.waiting ? 0 : 2
            compact: true
            maximumWidth: home.width - 2 * Theme.space.md
            width: implicitWidth
            height: implicitHeight
        }
    }

    FolderDialog {
        id: addProjectDialog

        title: qsTr("Add a project folder")
        onAccepted: {
            const path = Shell.localDirectoryPath(selectedFolder);
            if (path.length > 0)
                Shell.dispatch("project.add", { path: path });
        }
    }
}
