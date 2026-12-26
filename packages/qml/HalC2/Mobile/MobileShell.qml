import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The Android client's window: the pairing screen until the device has an
// environment (`pairing`), and again when it asks to pair with another or is
// opened with a pairing link, with the camera over it while a pairing code is
// scanned (`scanner`). Otherwise the layout the window has room for. That is
// the desktop's own (DefaultLayout) wherever its thread list and thread fit
// side by side, and below that the phone layout, one screen at a time for
// where the window is (`route`, NavigationController): the thread list at
// home, a thread or a new thread's draft, settings, or the Spaces, under the
// desktop's tabs while an MC plugin adds a page, whose tab shows that page in
// their place. Both follow the same route and controllers, so a window that
// is resized, rotated or unfolded stays where it was.
ShellWindow {
    id: root

    readonly property var pairing: Shell.state.pairing ?? null
    // `connection` still says connecting once an environment is forgotten, so
    // whether there is one is always `pairing`'s to say.
    readonly property bool paired: pairing !== null && pairing.phase === "paired"
    // A paired device at the pairing screen, its environment still its own.
    readonly property bool adding: pairing !== null && pairing.adding === true
    readonly property bool scanning: (Shell.state.scanner ?? null)?.open === true
    readonly property bool connected: (Shell.state.connection ?? null)?.phase === "connected"

    // The on-screen keyboard. Android reports it in device pixels from the
    // window's top, and may or may not have resized the window for it:
    // `keyboardTop` is where it starts either way, and `fullHeight` what the
    // window is with it down.
    readonly property rect keyboard: Qt.inputMethod.keyboardRectangle
    readonly property bool keyboardUp: Qt.inputMethod.visible && keyboard.height > 0
    readonly property real keyboardScale: Qt.platform.os === "android" ? Screen.devicePixelRatio : 1
    readonly property real keyboardTop: keyboardUp ? keyboard.y / keyboardScale : height
    readonly property real fullHeight: keyboardUp ? Math.max(height, keyboardTop + keyboard.height / keyboardScale) : height
    // What the system draws over each edge of the window (the status and
    // navigation bars, a cut-out) and how far the keyboard reaches up from the
    // bottom, in the layouts' pixels.
    readonly property real insetTop: SafeArea.margins.top / zoom
    readonly property real insetLeft: SafeArea.margins.left / zoom
    readonly property real insetRight: SafeArea.margins.right / zoom
    readonly property real insetBottom: Math.max(SafeArea.margins.bottom, height - keyboardTop) / zoom

    // Whether the desktop's layout fits, on the window in the layouts' pixels
    // (dp on a device, less the zoom) with the keyboard down: its thread list
    // beside its thread is 736 wide (LayoutController's 256 and 480, inside
    // Android's medium window width class), and under 480 tall is that
    // platform's compact height class, a phone on its side.
    readonly property bool fits: width / zoom >= 736 && fullHeight / zoom >= 480
    // `fits`, applied a beat late (see the Binding below).
    property bool roomy: fits
    // A turned phone hears its new width before its new height, and for that
    // moment is square: the layouts, and a terminal, must not be built for it.
    Binding {
        target: root
        property: "roomy"
        value: root.fits
        delayed: true
    }
    // The tablet layout is only ever as narrow as `roomy` lets it be, and
    // keeps the full thread list there: the desktop's slim rows and rail are
    // for windows narrower than a tablet's.
    sidebarModes: false
    // What the window shows: `pairing`, or the layout it has room for.
    readonly property string layout: !paired || adding ? "pairing" : roomy ? "desktop" : "phone"

    readonly property string routeKind: route !== null ? route.kind : "home"
    // The phone layout's screen for the route.
    readonly property string screen: routeKind === "thread" || routeKind === "draft" ? "thread" : routeKind === "settings" ? "settings" : routeKind === "space" ? "space" : routeKind === "flows" ? "flows" : routeKind === "usage" ? "usage" : "home"
    // The settings section the route names; none on the bare settings route,
    // which is the list of them in the phone layout.
    readonly property string openSection: screen === "settings" && route.section && route.section !== "/settings" ? route.section : ""
    // The pages MC plugins add, each a tab beside the threads (ShellTabs), as
    // on the desktop; a page's tab shows it over every screen but settings,
    // which show over any tab there too.
    readonly property bool hasPages: (Shell.state.mcPlugins?.pages ?? []).length > 0
    readonly property bool pluginTab: route !== null && (route.tab ?? "threads") !== "threads" && screen !== "settings"
    // The tabs, where the desktop has them, except while the keyboard is up
    // over a screen: then its room is the composer's. A plugin's page keeps
    // them, as the only bar that says how the connection is there.
    readonly property bool tabsShown: hasPages && screen !== "settings" && (!keyboardUp || pluginTab)
    // A thread's terminal is behind another screen or a plugin's page.
    readonly property bool terminalCovered: screen !== "thread" || pluginTab
    // The two popups of the bricks that do not close on the system's back
    // by themselves (they keep Escape for their own keys).
    readonly property bool popupOpen: PaletteModel.open || Keybindings.modelPickerOpen
    // The phone layout's home is where its steps back end; the desktop
    // layout has no such screen, and ends where the route has nothing before it.
    readonly property bool canStepBack: scanning || adding || (paired && (popupOpen || (roomy ? route !== null && route.canGoBack === true : routeKind !== "home" || pluginTab)))

    // The Usage screen while it shows, which asks a question of its own.
    property Item usageScreen: null
    // The phone layout's thread screen while it shows, which can have a tab
    // of the right panel over the thread.
    property Item threadScreen: null
    // The phone layout's Space screen while it shows, which has steps of its own.
    property Item spaceScreen: null
    // The Flows screen while it shows, for the system's back to close its open flow.
    property Item flowsScreen: null
    // The page last written from a thread (`space.written`), which the phone's
    // Space screen opens once it arrives. The wide layout opens it in its own view.
    property string spacePageComing: ""
    readonly property string spaceWritten: (Shell.state.space ?? {}).written ?? ""
    onSpaceWrittenChanged: spacePageComing = layout === "phone" ? spaceWritten : ""
    // The step the phone's Space screen is on, kept while a wide layout replaces it.
    property var spaceStep: null
    onScreenChanged: {
        if (screen !== "space")
            spaceStep = null;
    }
    onTerminalCoveredChanged: Shell.dispatch("mobileTerminal.covered", { covered: terminalCovered })

    // One step back: out of the scanner, from pairing with another
    // environment to the one the device has, out of an open popup, in the
    // phone layout from a plugin's page to the threads, from a settings
    // section to the sections, from a thread's
    // terminal to what it covers, from its files, diff or pull requests to the
    // thread and from a step of
    // the Spaces to the one before it, and from anything
    // else to where the user was before (NavigationController's back stack,
    // home when it is empty).
    function stepBack() {
        if (scanning)
            Shell.dispatch("scanner.close");
        else if (adding)
            Shell.dispatch("pairing.cancel");
        else if (PaletteModel.open)
            PaletteModel.dismiss();
        else if (Keybindings.modelPickerOpen)
            Shell.dispatch("composer.modelPicker.back");
        else if (layout === "phone" && pluginTab)
            Shell.dispatch("tabs.select", { key: "threads" });
        else if (layout === "phone" && openSection.length > 0)
            Shell.dispatch("settings.navigate", { to: "/settings" });
        else if (layout === "phone" && screen === "thread" && Terminals.open)
            Shell.dispatch("terminal.toggle");
        else if (layout === "phone" && screen === "thread" && threadScreen !== null && threadScreen.panelShown)
            Shell.dispatch("rightPanel.close");
        else if (layout === "phone" && spaceScreen !== null && spaceScreen.stepBack())
            return;
        else if (layout === "phone" && screen === "flows" && flowsScreen !== null && flowsScreen.stepBack())
            return;
        else
            Keybindings.commands.run("navigation.back");
    }

    width: 412
    height: 915
    minimumWidth: 320
    minimumHeight: 320
    // What the phone layout turns off of the desktop's window, and the
    // desktop layout keeps: the first-run wizard (once there is an
    // environment to set up), and menus as popups at the pointer rather than
    // the phone's sheet. The app is told which layout shows (MobileApp): a
    // window with no thread lands on a draft in the desktop layout and stays
    // on the thread list in the phone's, which has its terminal on a screen.
    firstRunGate: layout === "desktop" && connected
    // Android frames the window itself: nothing here (the desktop layout, the
    // wizard) is its drag handle or carries its buttons.
    framesWindow: false
    contextMenus: layout === "desktop"
    touchDialogs: true
    onLayoutChanged: {
        Shell.dispatch("layout.desktop", { shown: layout === "desktop" });
        if (layout !== "phone")
            spacePageComing = "";
    }
    Component.onCompleted: Shell.dispatch("layout.desktop", { shown: layout === "desktop" })

    // How the connection is doing shows in the screen's bar (MobileBar), or in
    // the desktop layout's own places, and never in room of its own. Settings
    // need the connection, so the way out of an environment that does not come
    // back is in its popover too.
    connectionActions: Row {
        readonly property var connection: Shell.state.connection ?? null
        readonly property bool down: connection !== null && connection.phase !== "connected"

        spacing: Theme.space.sm

        MobileButton {
            objectName: "connectionForget"
            visible: parent.down
            subtle: true
            tint: Theme.palette.color("error", "#ef4444")
            text: qsTr("Forget this environment")
            onClicked: Shell.dispatch("pairing.askToForget")
        }

        // A server behind this app is offered its update where the user is.
        MobileButton {
            readonly property var machines: Shell.state.maintenance ? Shell.state.maintenance.machines : []

            objectName: "connectionUpdate"
            visible: !parent.down && (parent.connection?.versionWarning ?? null) !== null
            text: machines.length > 0 ? qsTr("Update %1").arg(machines[0].label) : qsTr("Update")
            onClicked: Shell.dispatch("settings.navigate", { to: "/settings/maintenance" })
        }
    }

    // The client's own controls are Material's, in the Theme's colours. This
    // is the one place that names the style's attached properties; popups
    // take them from the window, and the controls from their parents.
    Material.theme: Theme.appearance === "light" ? Material.Light : Material.Dark
    Material.accent: Theme.palette.color("accent", "#2563eb")
    Material.primary: Theme.palette.color("accent", "#2563eb")
    Material.background: Theme.palette.color("toolbar", "#0b0b0d")
    Material.foreground: Theme.palette.color("text", "#e4e4e7")

    // Android's back gesture or key. Off where there is no step back, where
    // the system takes it and leaves the app.
    Shortcut {
        sequences: ["Back"]
        // Ljós leaves this one its keys while a popup of a window built on
        // ShellWindow is open, so it yields to a question's own back.
        enabled: root.canStepBack && !root.asking && !(root.usageScreen?.asking ?? false)
        onActivated: root.stepBack()
    }

    ColumnLayout {
        objectName: "mobileContent"
        anchors.fill: parent
        anchors.topMargin: root.insetTop
        anchors.leftMargin: root.insetLeft
        anchors.rightMargin: root.insetRight
        anchors.bottomMargin: root.insetBottom
        spacing: 0

        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            Loader {
                anchors.fill: parent
                active: root.layout === "pairing"
                sourceComponent: PairingScreen {
                    // Under the scanner, out of the keyboard's reach.
                    enabled: !root.scanning
                }
            }

            // The camera, only while a pairing code is being scanned.
            Loader {
                anchors.fill: parent
                z: 1
                active: root.layout === "pairing" && root.scanning
                sourceComponent: ScanScreen {}
            }

            Loader {
                anchors.fill: parent
                active: root.layout === "desktop"
                sourceComponent: DefaultLayout {
                    objectName: "desktopLayout"
                    window: root
                    // A tablet's or a touchscreen laptop's list is under a
                    // finger as well as a pointer.
                    sidebar.touchRows: true
                    // And so is a centre view that has touch settings (the
                    // flows' node editor).
                    centreView.touch: true
                    // Keep the split thread list visible beside Settings so
                    // tapping another thread leaves Settings directly.
                    keepSidebarInSettings: true
                }
            }

            Loader {
                anchors.fill: parent
                active: root.layout === "phone"
                sourceComponent: ColumnLayout {
                    objectName: "phoneLayout"
                    spacing: 0

                    // Threads and a tab for each page an MC plugin adds.
                    ShellTabs {
                        objectName: "shellTabs"
                        Layout.fillWidth: true
                        visible: root.tabsShown
                        touch: true
                    }

                    Item {
                        Layout.fillWidth: true
                        Layout.fillHeight: true

                        // The screens, kept under a plugin's page so the thread
                        // or the list is where the user left it.
                        Item {
                            anchors.fill: parent
                            visible: !root.pluginTab

                            // Kept while the layout is, so the list is where the user left it.
                            HomeScreen {
                                anchors.fill: parent
                                visible: root.screen === "home"
                            }

                            Loader {
                                anchors.fill: parent
                                active: root.screen === "thread"
                                onItemChanged: root.threadScreen = item
                                sourceComponent: ThreadScreen {
                                    visible: !Terminals.open
                                    onBackRequested: root.stepBack()
                                }
                            }

                            // By its file, loaded only when shown: it draws with the
                            // Ghostty module, which a build without the terminal lacks.
                            Loader {
                                id: terminalScreen

                                readonly property bool wanted: Terminals.supported && Terminals.open && root.screen === "thread"

                                anchors.fill: parent
                                active: wanted
                                source: "TerminalScreen.qml"

                                Connections {
                                    target: terminalScreen.item
                                    ignoreUnknownSignals: true
                                    function onBackRequested() {
                                        root.stepBack();
                                    }
                                }
                            }

                            Loader {
                                anchors.fill: parent
                                active: root.screen === "settings"
                                sourceComponent: SettingsScreen {
                                    section: root.openSection
                                    onBackRequested: root.stepBack()
                                }
                            }

                            Loader {
                                anchors.fill: parent
                                active: root.screen === "usage"
                                onItemChanged: root.usageScreen = item
                                sourceComponent: UsageScreen {
                                    onBackRequested: root.stepBack()
                                }
                            }

                            Loader {
                                anchors.fill: parent
                                active: root.screen === "space"
                                onItemChanged: root.spaceScreen = item
                                sourceComponent: SpaceScreen {
                                    awaitedPageId: root.spacePageComing
                                    onPageArrived: root.spacePageComing = ""
                                    onAwaitDropped: root.spacePageComing = ""
                                    resumeStep: root.spaceStep
                                    onStepMoved: step => root.spaceStep = step
                                    onBackRequested: root.stepBack()
                                }
                            }

                            Loader {
                                anchors.fill: parent
                                active: root.screen === "flows"
                                onItemChanged: root.flowsScreen = item
                                sourceComponent: FlowsScreen {
                                    onBackRequested: root.stepBack()
                                }
                            }
                        }

                        // The desktop's pages, one column at the phone's width.
                        PluginPages {
                            objectName: "pluginPages"
                            anchors.fill: parent
                            visible: root.pluginTab
                        }

                        // Toasts rise from the bottom, where a thumb is, above
                        // the composer on a thread: the layout already stops
                        // short of the keyboard and the system's bars.
                        Notifications {
                            objectName: "toasts"
                            anchors.bottom: parent.bottom
                            anchors.horizontalCenter: parent.horizontalCenter
                            anchors.bottomMargin: 12 + (root.screen === "thread" && !root.pluginTab && root.threadScreen !== null && !Terminals.open ? root.threadScreen.composerHeight : 0)
                            cardWidth: Math.min(340, parent.width - 24)
                            maximumHeight: parent.height - anchors.bottomMargin - 64
                            fromBottom: true
                            opaque: true
                        }

                        RenameThreadDialog {}

                        MobileMenu {}
                    }
                }
            }
        }
    }
}
