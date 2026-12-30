pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Templates as T
import HalC2.Shell
import "js/settingsPages.js" as Pages

// The window every rice starts from: theme-driven colour, opacity and frame,
// the shell's own context menus, questions and error overlay, and the window
// commands (minimize / maximize / close / move). Children land in the body
// under the overlay, so a broken layout still shows its error.
Window {
    id: root

    default property alias content: body.data

    // The first-run gate and welcome wizard over the window. A client that
    // sets no machine up (the phone, which shows its pairing screen before
    // there is an MC to wait for) turns it off.
    property bool firstRunGate: true
    // A finger answers the window's questions, so their controls are a finger
    // high. The phone turns it on.
    property bool touch: false
    property bool handleAppTemplatesDialog: true
    // Whether the app frames the window: a frameless window's drag handle and
    // buttons are then its own to draw (the layout, and the wizard over it). A
    // root whose system frames the window (Android) turns it off.
    property bool framesWindow: true
    // The window's connection, while it is not live, shows in one place: a
    // ConnectionNotice the shell placed itself, while one is on screen, else
    // the first of the bricks' areas on screen (ConnectionNotice's `rank`).
    // The notices keep these two themselves.
    property int shellConnectionNotices: 0
    property ConnectionNotice connectionPlace: null
    // More of what the user can do about it, for the notice's popover (the
    // phone's way out of an environment).
    property Component connectionActions: null
    // macOS: a root whose content reaches under the title bar asks for the
    // bar to be a unified toolbar's height, the system's buttons centred in
    // its band (the shell's macos_window). The shell then sets
    // windowControlsWidth to where those buttons end, 0 while there are none.
    property bool unifiedToolbar: false
    property real windowControlsWidth: 0
    // The shell's menus (`menu`) as a popup where they were asked for. A
    // layout that draws them itself (the phone's sheet) turns it off.
    property bool contextMenus: true
    // Whether a question is up that answers the system's back itself, whichever
    // page asked it (ShellScrim.answersBack): a window that takes back too
    // steps aside.
    readonly property bool asking: body.overlay?.children.some(child => child.visible && child.answersBack === true) ?? false
    // The side panel's tab bodies, shared by the panel (RightPanel) and the
    // stage (CentreHost, ThreadArea) so a tab moving between them keeps its
    // page, stream and scroll.
    readonly property PanelBodies panelBodies: panelBodiesPool

    // Whether the thread list is hidden (LayoutController, sidebar.toggle).
    readonly property bool sidebarCollapsed: Shell.state.layout ? Shell.state.layout.sidebarCollapsed : false
    // How wide the thread list is drawn (LayoutController: the width the user
    // dragged it to, less when the window leaves it no room).
    readonly property int sidebarWidth: Shell.state.layout ? (Shell.state.layout.sidebarWidth ?? 256) : 256
    // The app's zoom (LayoutController, mod+= / mod+- / mod+0): the body
    // scales, and the menu hosts and overlays stay in window coordinates, so
    // a menu opened at a pointer's scenePosition lands under it.
    readonly property real zoom: Shell.state.layout ? (Shell.state.layout.zoom ?? 1) : 1
    // Where the window is (NavigationController).
    readonly property var route: Shell.state.route ?? null
    // "HAL-C2 (Dev)" or "HAL-C2 (Nightly)" for a build that is not a release (StageController).
    readonly property string appName: Shell.state.stage && Shell.state.stage.label ? qsTr("HAL-C2 (%1)").arg(Shell.state.stage.label) : qsTr("HAL-C2")
    // Settings open in a window of their own (SettingsWindow) on macOS. A
    // shell that shows them in this window, as off a Mac, turns it off; the
    // `settingsWindow` device preference set to false does too.
    property bool settingsWindow: Qt.platform.os === "osx"
    onSettingsWindowChanged: Shell.dispatch("settings.windowed", { on: settingsWindow })
    // Settings show in this window (SettingsHost).
    readonly property bool settingsActive: route !== null && route.kind === "settings"
    // The settings section showing (js/settingsPages.js): layouts show
    // SettingsHost and hide the composer while settingsActive, and CentreHost
    // otherwise.
    readonly property string settingsSection: !settingsActive ? "" : Pages.resolve(route.section)
    readonly property bool terminalFocused: hasAncestor(root.activeFocusItem, "HalC2Terminal")
    // A text field has the keyboard.
    readonly property bool editableFocused: root.activeFocusItem !== null && "cursorPosition" in root.activeFocusItem
    // A browser tab's page has it (BrowserPanel), not its address field.
    readonly property bool previewFocused: !editableFocused && hasAncestor(root.activeFocusItem, "browserPage")
    // The diff or the files have it, beside the thread.
    readonly property bool filesFocused: ["diffPanel", "filesPanel", "pullRequestReviewPanel"].some(name => hasAncestor(root.activeFocusItem, name))
    // The composer's own field has it.
    readonly property bool composerFocused: editableFocused && "composerInput" in root.activeFocusItem
    // Which of a shortcut's places (Keybindings.shortcuts, Keybindings.menu)
    // the keyboard is in; "" while a popup holds the keys.
    readonly property string keyFocus: root.popupHoldsKeys ? "" : root.terminalFocused ? "terminal" : root.previewFocused ? "preview" : root.composerFocused ? "composer" : root.filesFocused ? (root.editableFocused ? "filesEditable" : "files") : root.editableFocused ? "editable" : "chrome"

    function hasAncestor(item, objectName) {
        for (let node = item; node; node = node.parent) {
            if (node.objectName === objectName) {
                return true;
            }
        }
        return false;
    }

    // Whether the layout draws the thread list's slim rows and rail as the
    // window narrows (LayoutController's sidebarMode). A root whose layouts
    // were not drawn for them (the phone's tablet layout) turns it off and
    // keeps the full list.
    property bool sidebarModes: true

    // The layout fits the thread list to the room the window leaves it, and
    // widens its default for a monospace interface font.
    function reportWidth() {
        Shell.dispatch("layout.window", { width: Math.round(root.width / root.zoom), monospace: Theme.monospace, modes: root.sidebarModes });
    }
    readonly property bool monospaceInterface: Theme.monospace
    onMonospaceInterfaceChanged: reportWidth()
    onSidebarModesChanged: reportWidth()

    width: 1280
    height: 820
    onWidthChanged: reportWidth()
    // A zoom changes the room as a resize does. Later, as the layout's answer
    // republishes the zoom while it is still changing.
    onZoomChanged: Qt.callLater(reportWidth)
    // Again once the layout is there: the shell may start after the window.
    // Later, as the answer republishes sidebarWidth while it is still changing.
    onSidebarWidthChanged: Qt.callLater(reportWidth)
    Component.onCompleted: {
        reportWidth();
        Shell.dispatch("settings.windowed", { on: settingsWindow });
    }
    minimumWidth: 640
    minimumHeight: 400
    visible: true
    title: route !== null && route.title ? qsTr("%1 — %2").arg(route.title).arg(appName) : appName
    color: Theme.windowTransparent ? "transparent" : Theme.palette.color("chrome", "#0b0b0d")
    opacity: Theme.windowOpacity
    flags: Theme.frameless ? Qt.Window | Qt.FramelessWindowHint : Qt.Window

    Item {
        id: body

        // The window's popups (popupHoldsKeys).
        readonly property Item overlay: T.Overlay.overlay

        objectName: "shellBody"
        // Not there while the first-run wizard covers the window: its
        // controls would still take Tab and be read out from under it.
        visible: !welcomeWizard.visible
        // Under the menu bar when it is in the window rather than the
        // system's.
        y: menuBar.inWindow ? menuBar.height : 0
        width: root.width / root.zoom
        height: (root.height - y) / root.zoom
        scale: root.zoom
        transformOrigin: Item.TopLeft
    }

    SettingsWindow {
        owner: root
        transientParent: null
    }

    // The app's menus: the system's menu bar on macOS, in the window
    // elsewhere when the theme asks for it.
    AppMenuBar {
        id: menuBar

        readonly property bool inWindow: visible && !systemBar

        window: root
    }

    // Every attached ToolTip shares one instance; this dresses it.
    ShellToolTip {
        tip: root.contentItem.T.ToolTip.toolTip
    }

    PanelBodies {
        id: panelBodiesPool
    }

    ContextMenuHost {
        objectName: "shellMenuHost"
        surfaceId: root.contextMenus ? "shell" : ""
    }

    ProjectRemovalDialog {
        touch: root.touch
    }

    ProjectRenameDialog {}

    AppTemplatesDialog {
        active: root.handleAppTemplatesDialog
    }

    ConfirmDialog {
        touch: root.touch
    }

    CustomSnoozeDialog {
        touch: root.touch
    }

    PullRequestThreadDialog {}

    EditFromHereDialog {}

    ProjectActionEditor {}

    ProjectIconPicker {}

    AttachmentViewer {}

    CommandPalette {}

    // What plugins lay over the whole window (the Theme editor's editor and
    // colour picker): over the layout, under the menus and dialogs. Empty
    // while no plugin contributes.
    PluginSlot {
        objectName: "windowOverlaysSlot"
        name: "window.overlays"
        fill: true
        anchors.fill: parent
    }

    // The quit shortcut's hint (QuitController): hold, or press again.
    Rectangle {
        readonly property var hint: Shell.state.quitHint ?? null

        objectName: "quitHint"
        visible: hint !== null
        anchors.horizontalCenter: parent.horizontalCenter
        y: Math.round(root.height * 0.22)
        width: quitHintText.implicitWidth + 64
        height: quitHintText.implicitHeight + 32
        radius: height / 2
        color: Qt.rgba(0.25, 0.25, 0.25, 0.95)

        Text {
            id: quitHintText

            anchors.centerIn: parent
            text: parent.hint ? parent.hint.message : ""
            color: "white"
            font.pixelSize: Theme.type.display.size
            font.weight: Font.DemiBold
        }
    }

    // The first-run gate: covers the window until setup is done.
    WelcomeWizard {
        id: welcomeWizard

        anchors.fill: parent
        visible: root.firstRunGate && welcomeWizard.active
        framesWindow: root.framesWindow
    }

    ShellErrorOverlay {
        anchors.fill: parent
    }

    // One window shortcut per sequence the keymap (Keybindings) binds. A key
    // with no command in the current focus stands down and stays with the
    // focused control. A focused terminal keeps every key except the shell's
    // own terminal-context commands (Ctrl+J and co), and a text field every
    // key whose command stands down for it (mod+z). So does every key while a
    // popup holds the keyboard (popupHoldsKeys).
    //
    // A property, not a child: a shortcut under an item is one Qt stands down
    // while any popup that closes on Escape is open, wherever the keyboard is,
    // and the keys then went into the field under it (a page's `/` menu, the
    // release notes a hover opens).
    //
    // Each Shortcut is held by a QtObject. The list changes with the route,
    // the turn and the focus, and the Instantiator drops its old delegates
    // with deleteLater, which a Shortcut ignores (Qt 6.12): one that was the
    // delegate itself never went, and kept its key in the application's
    // shortcut map. The QtObject goes, and deletes its Shortcut as it does.
    property Instantiator keyShortcuts: Instantiator {
        model: Keybindings.shortcuts

        delegate: QtObject {
            id: key

            required property var modelData

            readonly property Shortcut shortcut: Shortcut {
                sequence: key.modelData.sequence
                context: Qt.WindowShortcut
                autoRepeat: key.modelData.autoRepeat
                enabled: key.modelData[root.keyFocus] === true
                onActivated: Keybindings.press(key.modelData.sequence, {
                    terminal: root.terminalFocused,
                    composer: root.composerFocused,
                    editable: root.editableFocused,
                    preview: root.previewFocused,
                    files: root.filesFocused
                })
            }
        }
    }

    // A popup holds the window's keys while it has the keyboard (a menu, a
    // picker, a dialog's field), the command palette aside, which takes its own
    // toggle, or while it is modal and shows its scrim (ShellScrim). One that
    // leaves the keyboard where it was holds none.
    readonly property bool popupHoldsKeys: {
        const overlay = body.overlay;
        if (!overlay)
            return false;
        for (let node = root.activeFocusItem; node; node = node.parent) {
            if (node.objectName === "commandPaletteContent")
                return false;
            if (node === overlay)
                return true;
        }
        return overlay.children.some(child => child.visible && child.objectName === "shellScrim");
    }

    Connections {
        target: Shell
        function onWindowCommandRequested(command) {
            switch (command) {
            case "minimize":
                root.showMinimized();
                break;
            case "maximize":
                root.visibility === Window.Maximized ? root.showNormal() : root.showMaximized();
                break;
            case "close":
                root.close();
                break;
            case "move":
                root.startSystemMove();
                break;
            case "raise":
                if (!root.visible)
                    root.show();
                else if (root.visibility === Window.Minimized)
                    root.showNormal();
                root.raise();
                root.requestActivate();
                break;
            }
        }
    }
}
