import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The phone layout's home: every thread of the environment, grouped as the
// desktop's sidebar groups them (the Sidebar brick over `sidebar`), under a
// bar with the Spaces, the flows and a new thread. What is needed less often
// (the environment, settings, a new project) is behind the bar's More button,
// so its title fits a narrow phone.
ColumnLayout {
    id: screen

    readonly property var model: Shell.state.sidebar ?? null
    readonly property var projects: model !== null ? (model.projects ?? []) : []
    // The project the list is narrowed to (a row's "Filter by" menu item).
    readonly property var scope: model !== null ? (model.scopeProjectKey ?? null) : null
    readonly property string scopeName: {
        const project = projects.find(candidate => candidate.key === scope);
        return project ? project.displayName : "";
    }

    function showMore() {
        more.ask([
            { id: "newFromTemplate", label: qsTr("New app from template"), icon: "sparkles" },
            { id: "environment", label: qsTr("Environment"), icon: "monitor" },
            { id: "usage", label: qsTr("Usage"), icon: "chart-no-axes-column" },
            { id: "settings", label: qsTr("Settings"), icon: "settings" },
            { id: "addProject", label: qsTr("Add project"), icon: "folder-plus" }
        ], choice => {
            if (choice === "newFromTemplate")
                Shell.dispatch("templates.open", {});
            else if (choice === "environment")
                Shell.dispatch("settings.navigate", { to: "/settings/pairing" });
            else if (choice === "usage")
                Shell.dispatch("usage.open");
            else if (choice === "settings")
                Shell.dispatch("settings.open");
            else
                addProjectDialog.open();
        });
    }

    objectName: "homeScreen"
    spacing: 0

    MobileBar {
        Layout.fillWidth: true
        title: qsTr("Threads")

        MobileIconButton {
            objectName: "spaces"
            iconName: "book"
            label: qsTr("Spaces")
            enabled: (Shell.state.route ?? null) !== null
            onClicked: Shell.dispatch("space.open")
        }

        MobileIconButton {
            objectName: "flows"
            iconName: "git-fork"
            label: qsTr("Flows")
            enabled: (Shell.state.route ?? null) !== null
            onClicked: Shell.dispatch("flows.open")
        }

        MobileIconButton {
            objectName: "newThread"
            iconName: "square-pen"
            label: qsTr("New thread")
            enabled: screen.projects.length > 0
            // In the project the list is narrowed to or the only one; with
            // several, the shell asks which (DraftController).
            onClicked: Shell.dispatch("thread.new", screen.scope !== null ? { projectKey: screen.scope } : {})
        }

        MobileIconButton {
            objectName: "homeMore"
            iconName: "ellipsis"
            label: qsTr("More")
            // The route is the MC's first snapshot away.
            enabled: (Shell.state.route ?? null) !== null
            onClicked: screen.showMore()
        }
    }

    AddProjectDialog {
        id: addProjectDialog
    }

    MobileAppTemplatesDialog {
        id: appTemplatesDialog
    }

    SpaceSheet {
        id: more

        objectName: "homeMoreSheet"
    }

    // The way out of a narrowed list, and the way to see that it is one.
    RowLayout {
        objectName: "scopeBar"
        Layout.fillWidth: true
        Layout.leftMargin: 16
        Layout.rightMargin: 4
        visible: screen.scope !== null
        spacing: 8

        Label {
            objectName: "scopeLabel"
            Layout.fillWidth: true
            text: qsTr("Only %1").arg(screen.scopeName)
            elide: Text.ElideRight
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Math.round(14 * Theme.fontScale)
        }

        MobileButton {
            objectName: "scopeClear"
            subtle: true
            text: qsTr("Show all")
            Accessible.name: qsTr("Show all projects")
            onClicked: Shell.dispatch("sidebar.scope", { projectKey: null })
        }
    }

    Sidebar {
        objectName: "threadList"
        Layout.fillWidth: true
        Layout.fillHeight: true
        // Search is the command palette's; the bar above has what a phone
        // starts from here.
        showScope: false
        // The phone does not mark the build's stage yet (features/navigation/appearance.feature).
        showStage: false
        // The list is the whole screen: two-line rows, never the desktop's
        // narrow-window rail.
        density: "full"
        touchRows: true
        // The hint below says where projects come from instead.
        offersAddProject: false

        // Projects are added where their folders are, or here by the folder's path.
        ColumnLayout {
            anchors.horizontalCenter: parent.horizontalCenter
            // Under the list's own "No projects yet".
            y: 32 + Math.round(24 * Theme.fontScale)
            width: Math.min(parent.width - 48, 420)
            visible: screen.model !== null && screen.projects.length === 0
            spacing: 16

            Label {
                objectName: "noProjectsHint"
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Math.round(14 * Theme.fontScale)
                text: qsTr("Add a project in HAL-C2 on the environment's machine, or here by its folder, and its threads show up here.")
            }

            MobileButton {
                objectName: "noProjectsAdd"
                Layout.alignment: Qt.AlignHCenter
                primary: true
                text: qsTr("Add project")
                onClicked: addProjectDialog.open()
            }
        }
    }
}
