pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Templates as T
import HalC2.Shell

// The app's menu bar: File, Edit, View, Go, Thread, Window and Help, each
// item a command from the registry (Keybindings.commands) with the key the
// keymap gives it. ShellWindow loads it, so every shell has it, user shells
// included. On macOS it is the system's menu bar (Ljós gives a MenuBar to
// NSApp.mainMenu, and takes About, Settings… and Quit into the app menu by
// their text); elsewhere it is in the window only when the theme asks
// (`window.menuBar`).
//
// The system's menu hears a key before the window does, so an item carries
// the key that runs its command with the keyboard where it is now
// (Keybindings.menu gives one per place), and none where the key would run
// something else; otherwise the key goes on to the window's
// shortcuts and the focused control, as without a menu bar. Off macOS the
// window's shortcuts own every key, and the items show none.
MenuBar {
    id: bar

    // The ShellWindow it belongs to: where the keyboard is, and the window
    // commands.
    required property var window

    readonly property bool systemBar: Qt.platform.os === "osx"
    readonly property var entries: Keybindings.menu ?? ({})
    // Which of an entry's per-place keys applies now, as ShellWindow's shortcuts
    // choose.
    readonly property string keyFocus: !window || window.popupHoldsKeys ? "" : window.terminalFocused ? "terminal" : window.previewFocused ? "preview" : window.composerFocused ? "composer" : window.editableFocused ? "editable" : "chrome"
    // The text field the Edit menu acts on (hand-forwarded until Ljós gives
    // menu items the standard edit roles, ljos-ui#1286): the focused one, or,
    // while the bar or one of its menus in the window has the keyboard, the
    // one focused before they took it. The system's menu takes no focus.
    readonly property var field: window && window.editableFocused ? window.activeFocusItem : heldField
    property var heldField: null
    readonly property var panel: Shell.state.panel ?? null
    readonly property string panelKind: {
        if (!panel || !panel.isOpen || !panel.tabs)
            return "";
        const tab = panel.tabs.find(t => t.id === panel.activeId);
        return tab ? tab.kind ?? "" : "";
    }

    // The project's scripts, which the header's Run button runs.
    readonly property var scripts: Object.keys(entries).filter(c => c.startsWith("script.") && c.endsWith(".run")).sort()

    objectName: "appMenuBar"
    visible: systemBar || Theme.windowMenuBar
    width: window ? window.width : 0

    function shortcutOf(command) {
        const entry = entries[command];
        if (!systemBar || !entry || !entry.enabled || keyFocus === "")
            return "";
        return entry[keyFocus] ?? "";
    }

    // Keeps the field the keyboard was last in while it is in the menus,
    // and lets it go once the keyboard is anywhere else.
    function followFocus() {
        const item = window ? window.activeFocusItem : heldField;
        if (item && "cursorPosition" in item)
            heldField = item;
        else if (!inMenus(item))
            heldField = null;
    }

    // Whether `item` is in the bar, or a menu of the bar's is open (and
    // has the keyboard, or is about to).
    function inMenus(item) {
        for (let node = item; node; node = node.parent) {
            if (node === bar)
                return true;
        }
        for (let i = 0; i < count; ++i) {
            const menu = menuAt(i);
            if (menu && menu.visible)
                return true;
        }
        return false;
    }

    function fieldCan(method) {
        return field !== null && typeof field[method] === "function";
    }

    Connections {
        target: bar.window

        function onActiveFocusItemChanged() {
            bar.followFocus();
        }
    }

    // A command from the registry: disabled while it is not there or says
    // it can't run.
    component CommandItem: MenuItem {
        id: commandItem

        property string command
        readonly property var entry: bar.entries[command] ?? null

        // On the action, which the item and the system's menu both follow.
        action: T.Action {
            enabled: commandItem.entry !== null && commandItem.entry.enabled
            text: commandItem.text
            shortcut: bar.shortcutOf(commandItem.command)
            onTriggered: Keybindings.commands.run(commandItem.command)
        }
    }

    // An Edit item forwarded to the focused text field.
    component FieldItem: MenuItem {
        id: fieldItem

        property string method
        property int standardKey
        property bool can: bar.fieldCan(method)

        action: T.Action {
            enabled: fieldItem.can
            text: fieldItem.text
            shortcut: bar.systemBar && fieldItem.can ? fieldItem.standardKey : ""
            onTriggered: {
                // A field with a paste of its own (the composer's, which
                // attaches copied pictures and files) is pasted into by it.
                if (fieldItem.method === "paste" && bar.fieldCan("menuPaste"))
                    bar.field.menuPaste();
                else if (bar.fieldCan(fieldItem.method))
                    bar.field[fieldItem.method]();
            }
        }
    }

    Menu {
        objectName: "appMenu"
        title: qsTr("HAL-C2")

        CommandItem {
            objectName: "menuSettings"
            text: qsTr("Settings…")
            command: "settings.open"
        }
    }

    Menu {
        objectName: "fileMenu"
        title: qsTr("File")

        CommandItem {
            text: qsTr("New Thread")
            command: "chat.new"
        }
        CommandItem {
            text: qsTr("New Local Thread")
            command: "chat.newLocal"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Open in Editor")
            command: "editor.openFavorite"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Close Panel")
            command: "rightPanel.close"
        }
        MenuItem {
            objectName: "menuCloseWindow"
            text: qsTr("Close Window")
            action: T.Action {
                text: qsTr("Close Window")
                shortcut: bar.systemBar ? "Ctrl+Shift+W" : ""
                onTriggered: bar.window.close()
            }
        }
    }

    Menu {
        objectName: "editMenu"
        title: qsTr("Edit")

        MenuItem {
            id: undoItem

            // The field's own undo, else the thread's (the newest toast's Undo).
            readonly property bool inField: bar.fieldCan("undo")
            readonly property var entry: bar.entries["thread.undo"] ?? null

            objectName: "menuUndo"
            text: qsTr("Undo")
            action: T.Action {
                enabled: undoItem.inField ? bar.field.canUndo !== false : undoItem.entry !== null && undoItem.entry.enabled
                text: qsTr("Undo")
                shortcut: !bar.systemBar ? "" : undoItem.inField ? StandardKey.Undo : bar.shortcutOf("thread.undo")
                onTriggered: undoItem.inField ? bar.field.undo() : Keybindings.commands.run("thread.undo")
            }
        }
        FieldItem {
            text: qsTr("Redo")
            method: "redo"
            standardKey: StandardKey.Redo
        }
        MenuSeparator {}
        FieldItem {
            text: qsTr("Cut")
            method: "cut"
            standardKey: StandardKey.Cut
        }
        FieldItem {
            text: qsTr("Copy")
            method: "copy"
            standardKey: StandardKey.Copy
        }
        FieldItem {
            text: qsTr("Paste")
            method: "paste"
            standardKey: StandardKey.Paste
        }
        FieldItem {
            text: qsTr("Select All")
            method: "selectAll"
            standardKey: StandardKey.SelectAll
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Find in Thread…")
            command: "thread.find"
        }
        CommandItem {
            text: qsTr("Find in Project…")
            command: "projectSearch.toggle"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Copy Thread Reference")
            command: "thread.copyReference"
        }
        CommandItem {
            text: qsTr("Copy PR Number")
            command: "pullRequest.copyNumber"
        }
    }

    Menu {
        objectName: "viewMenu"
        title: qsTr("View")

        CommandItem {
            text: bar.window && bar.window.sidebarCollapsed ? qsTr("Show Sidebar") : qsTr("Hide Sidebar")
            command: "sidebar.toggle"
        }
        CommandItem {
            text: bar.panel && bar.panel.isOpen ? qsTr("Hide Panel") : qsTr("Show Panel")
            command: "rightPanel.toggle"
        }
        CommandItem {
            text: bar.panel && bar.panel.detailsOpen ? qsTr("Hide Thread Details") : qsTr("Show Thread Details")
            command: "threadPanel.toggle"
        }
        CommandItem {
            text: Terminals.open ? qsTr("Hide Terminal") : qsTr("Show Terminal")
            command: "terminal.toggle"
        }
        CommandItem {
            text: bar.panelKind === "previews" ? qsTr("Hide Preview") : qsTr("Show Preview")
            command: "preview.toggle"
        }
        CommandItem {
            text: bar.panelKind === "diff" ? qsTr("Hide Diff") : qsTr("Show Diff")
            command: "diff.toggle"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Theme…")
            command: "theme.select"
        }
        CommandItem {
            text: qsTr("Layout…")
            command: "shellLayout.select"
        }
        CommandItem {
            text: qsTr("Next Appearance")
            command: "appearance.cycle"
        }
        CommandItem {
            text: qsTr("Theme Editor…")
            command: "themeEditor.toggle"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Actual Size")
            command: "view.resetZoom"
        }
        CommandItem {
            text: qsTr("Zoom In")
            command: "view.zoomIn"
        }
        CommandItem {
            text: qsTr("Zoom Out")
            command: "view.zoomOut"
        }
    }

    Menu {
        objectName: "goMenu"
        title: qsTr("Go")

        CommandItem {
            text: qsTr("Back")
            command: "navigation.back"
        }
        CommandItem {
            text: qsTr("Forward")
            command: "navigation.forward"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Previous Thread")
            command: "thread.previous"
        }
        CommandItem {
            text: qsTr("Next Thread")
            command: "thread.next"
        }
        Repeater {
            model: 9

            CommandItem {
                required property int index

                text: qsTr("Thread %1").arg(index + 1)
                command: "thread.jump." + (index + 1)
            }
        }
        CommandItem {
            text: qsTr("Previous Worktree")
            command: "composer.previousWorktree"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Command Palette")
            command: "commandPalette.toggle"
        }
        CommandItem {
            text: qsTr("Go to File…")
            command: "filePicker.toggle"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Open Space")
            command: "space.open"
        }
        CommandItem {
            text: qsTr("Open Flows")
            command: "flows.open"
        }
    }

    Menu {
        objectName: "threadMenu"
        title: qsTr("Thread")

        CommandItem {
            text: qsTr("Send in Background")
            command: "composer.sendBackground"
        }
        CommandItem {
            text: qsTr("Steer")
            command: "thread.steerQueuedMessage"
        }
        CommandItem {
            text: qsTr("Stop")
            command: "thread.stop"
        }
        CommandItem {
            text: qsTr("Force Stop")
            command: "thread.forceStop"
        }
        CommandItem {
            text: qsTr("Resume")
            command: "thread.resume"
        }
        Repeater {
            model: bar.scripts

            CommandItem {
                required property string modelData

                text: bar.entries[modelData] ? bar.entries[modelData].title : modelData
                command: modelData
            }
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Model…")
            command: "modelPicker.toggle"
        }
        CommandItem {
            text: qsTr("Effort…")
            command: "composer.effort"
        }
        CommandItem {
            text: qsTr("Mode…")
            command: "composer.mode"
        }
        CommandItem {
            text: qsTr("Host…")
            command: "composer.host"
        }
        CommandItem {
            text: qsTr("Workspace…")
            command: "composer.workspace"
        }
        CommandItem {
            text: qsTr("Branch…")
            command: "composer.branch"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Stash Draft")
            command: "composer.stash"
        }
        CommandItem {
            text: qsTr("Settle")
            command: "thread.settle"
        }
        CommandItem {
            text: qsTr("Pin")
            command: "thread.pin"
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Undo")
            command: "thread.undo"
        }
    }

    Menu {
        objectName: "windowMenu"
        // The system lists the app's windows in the menu titled "Window".
        title: qsTr("Window")

        MenuItem {
            objectName: "menuMinimize"
            text: qsTr("Minimize")
            action: T.Action {
                text: qsTr("Minimize")
                shortcut: bar.systemBar ? "Ctrl+M" : ""
                onTriggered: bar.window.showMinimized()
            }
        }
        MenuItem {
            objectName: "menuZoom"
            text: qsTr("Zoom")
            onTriggered: bar.window.visibility === Window.Maximized ? bar.window.showNormal() : bar.window.showMaximized()
        }
        MenuSeparator {}
        CommandItem {
            text: qsTr("Show Previous Tab")
            command: "tabs.previous"
        }
        CommandItem {
            text: qsTr("Show Next Tab")
            command: "tabs.next"
        }
        CommandItem {
            text: qsTr("Move Tab to Stage")
            command: "stage.moveTab"
        }
    }

    Menu {
        objectName: "helpMenu"
        title: qsTr("Help")

        MenuItem {
            objectName: "menuKeyboardShortcuts"
            text: qsTr("Keyboard Shortcuts")
            onTriggered: Shell.dispatch("keybindings.open")
        }
        MenuItem {
            objectName: "menuReportIssue"
            text: qsTr("Report an Issue…")
            onTriggered: Qt.openUrlExternally("https://github.com/hal-c2/hal-c2/issues/new/choose")
        }
    }
}
