import OpenTUI

// The frame, as the OpenTUI client draws it: the thread list at full height,
// then the main column. The main column holds the conversation (content goes
// into its centred content area) with the detail panel beside it, as tall as
// the conversation pane; the terminal drawer under both; and the key-hint and
// status row at the bottom.
//
// The thread list docks when `Shell.state.layout.sidebarVisible`; on a narrow
// terminal with the filter open (`sidebarAsMain`) it takes the whole width in
// place of the main column. A detail panel too wide to share (`asMain`) takes
// the conversation pane's place above the prompt.
//
// The pages the MCs' plugins add are tabs above the main column
// (`Shell.state.pluginTabs`): the host builds a page under `pluginPages` the first
// time its tab is shown and keeps it while another tab is.
//
// Extension points (the host opens and sizes them, a shell fills them):
//   rightPanelComponent: Component { … }   // `layout.rightPanel` (kind, width, asMain)
//   drawerComponent: Component { … }       // `layout.drawer` (open, rows)
Window {
    id: win
    default property alias content: contentView.data
    property alias body: bodyRow
    property alias sidebar: sidebarView
    property alias main: mainView
    property alias statusLine: statusView
    property alias rightPanelComponent: rightPanelLoader.sourceComponent
    property alias drawerComponent: drawerLoader.sourceComponent

    readonly property var layout: Shell.state.layout
    readonly property var pluginTabs: Shell.state.pluginTabs
    readonly property bool pluginPageShown: win.pluginTabs.selected !== ""

    color: Theme.colors.bg
    flexDirection: "row"

    Sidebar {
        id: sidebarView
        objectName: "sidebar"
        visible: win.layout.sidebarVisible || win.layout.sidebarAsMain
        width: win.layout.sidebarAsMain ? Shell.state.size.columns : win.layout.listWidth
        filterFocused: Shell.state.mode === "filter"
        listFocused: Shell.state.mode === "list"
    }
    Item {
        id: mainColumn
        objectName: "mainColumn"
        visible: !win.layout.sidebarAsMain
        flexGrow: 1
        flexShrink: 1
        flexDirection: "column"

        // Threads, then a tab per plugin page; only once a plugin adds one.
        Item {
            objectName: "pluginTabBar"
            visible: win.pluginTabs.tabs.length > 0
            height: 1
            flexShrink: 0
            flexDirection: "row"
            overflow: "hidden"
            paddingX: 1

            Text {
                objectName: "pluginTabThreads"
                text: " Threads "
                color: win.pluginPageShown ? Theme.colors.dim : Theme.colors.text
                backgroundColor: win.pluginPageShown ? Theme.colors.bg : Theme.colors.selectedBg
                onMouseDown: Shell.dispatch("pluginTabs.select", { key: "" })
            }
            Repeater {
                model: win.pluginTabs.tabs
                Text {
                    required property var modelData
                    objectName: "pluginTab"
                    text: " " + modelData.title + " "
                    color: win.pluginTabs.selected === modelData.key ? Theme.colors.text : Theme.colors.dim
                    backgroundColor: win.pluginTabs.selected === modelData.key ? Theme.colors.selectedBg : Theme.colors.bg
                    onMouseDown: Shell.dispatch("pluginTabs.select", { key: modelData.key })
                }
            }
        }
        // The selected plugin page, in the threads' place.
        Item {
            objectName: "pluginPages"
            visible: win.pluginPageShown
            flexGrow: 1
            flexShrink: 1
            flexDirection: "column"

            Text {
                objectName: "pluginPageProblem"
                readonly property var tab: win.pluginTabs.tabs.find(t => t.key === win.pluginTabs.selected)
                visible: !!tab && !!tab.error
                text: tab && tab.error ? tab.error : ""
                color: Theme.colors.error
                wrapMode: "word"
            }
        }
        Item {
            id: bodyRow
            objectName: "body"
            visible: !win.pluginPageShown
            // A thread stays to the left of its side chat, whichever of the two has the prompt.
            flexDirection: win.layout.rightPanel.before ? "row-reverse" : "row"
            flexGrow: 1
            flexShrink: 1

            Item {
                id: mainView
                objectName: "main"
                flexGrow: 1
                flexShrink: 1
                flexDirection: "column"

                // The chat column: the conversation pane spans it; the timeline
                // and the prompt centre their own 96-cell columns inside it.
                Item {
                    id: contentView
                    objectName: "content"
                    width: win.layout.chatWidth
                    flexGrow: 1
                    flexShrink: 1
                    flexDirection: "column"
                }
            }
            Item {
                id: rightPanelView
                objectName: "rightPanel"
                visible: win.layout.rightPanel.visible
                position: win.layout.rightPanel.asMain ? "absolute" : "relative"
                left: 0
                top: 0
                z: win.layout.rightPanel.asMain ? 10 : 0
                width: win.layout.rightPanel.asMain ? win.layout.mainWidth : win.layout.rightPanel.width
                height: win.layout.panesRows
                flexShrink: 0
                flexDirection: "column"
                // A popover over the prompt leaves the panel fewer rows than it has to say.
                overflow: "hidden"
                Loader { id: rightPanelLoader; active: win.layout.rightPanel.visible }
            }
        }
        Item {
            id: drawerView
            objectName: "drawer"
            visible: win.layout.drawer.open
            height: win.layout.drawer.rows
            flexShrink: 0
            flexDirection: "column"
            Loader { id: drawerLoader }
        }
        StatusLine { id: statusView; objectName: "statusLine" }
    }

    // Snooze wakes and other time boundaries: the host says when the list is next due.
    Timer {
        interval: Math.max(1, Shell.state.clock.refreshInMs)
        running: Shell.state.clock.refreshInMs > 0
        onTriggered: {
            Shell.dispatch("clock.tick")
            restart()
        }
    }

    ContextMenu {}
}
