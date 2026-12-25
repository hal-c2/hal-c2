pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages
import "js/settingsRows.js" as Rows

// Settings navigation: sections, search, and a way back. The sections are
// js/settingsPages.js, each listed under its group's heading once the state it
// needs is there. Picking a section with an `action` dispatches it; any other
// navigates the route.
Rectangle {
    id: nav

    // The section showing, from the shell's route.
    readonly property var route: Shell.state.settingsRoute ?? null
    readonly property string currentSection: Pages.current(route !== null && route.kind === "settings" ? route.section : "")
    readonly property string query: search.text.trim()
    // A query set from elsewhere (settings.search); the field follows each asking.
    readonly property int searchSeq: route !== null ? (route.searchSeq ?? 0) : 0

    onSearchSeqChanged: search.text = route !== null ? (route.search ?? "") : ""
    // Sections a layout does not offer, by path ("/settings/keybindings"):
    // they are left out of the list and of what search finds.
    property var leftOut: []
    // Every row says whether it is a search result, so a row never reads the
    // other shape while the query and the rows change together.
    readonly property var rows: {
        const state = Shell.state;
        const offered = section => nav.leftOut.indexOf(section.to) < 0;
        if (query.length === 0) {
            return Pages.navRows(state).filter(offered).map(section => Object.assign({
                        result: false
                    }, section));
        }
        return Pages.searchRows(query, state, Keybindings.bindings, commands).filter(offered).map(section => ({
                    result: true,
                    group: "",
                    to: section.to,
                    title: section.label,
                    sectionLabel: section.detail ?? section.label,
                    action: section.action,
                    targetId: section.targetId
                }));
    }
    // Every keyboard command, a key or not, as search finds them.
    readonly property var commands: {
        Keybindings.bindings;
        return Keybindings.commandOptions().map(command => ({
                    command: command,
                    label: Keybindings.commandLabel(command)
                }));
    }
    readonly property color foreground: Theme.palette.color("sidebarForeground", "#e4e4e7")
    readonly property color muted: Theme.palette.color("sidebarMutedForeground", "#8b8b93")
    readonly property color selectedBackground: Theme.palette.color("selectedContentBackground", Theme.palette.color("accent", "#346bf1"))
    readonly property color unemphasizedSelectedBackground: Theme.palette.color("unemphasizedSelectedContentBackground", Theme.palette.color("sidebarRowSelected", "#2a2a30"))
    readonly property color selectedForeground: Theme.palette.color("selectedText", Theme.palette.color("accentForeground", "#ffffff"))

    implicitWidth: 256
    color: Theme.palette.color("sidebar", "#0a0a0a")

    // What restoring this device's defaults resets, by name: the theme choice,
    // then each General and Appearance row off its default.
    readonly property bool themeChanged: Themes.themeId !== "" || Themes.mode !== "system" || Object.keys(Themes.halves ?? {}).length > 0
    readonly property var changedRows: {
        // isDefault reads these; the binding follows them.
        Settings.document;
        Settings.device;
        return Rows.changed(key => Settings.isDefault(key), Qt.platform.os);
    }
    readonly property var changedLabels: (Themes.themeId !== "" ? [qsTr("Theme")] : [])
        .concat(Themes.mode !== "system" ? [qsTr("Follow system")] : [])
        .concat(Object.keys(Themes.halves ?? {}).length > 0 ? [qsTr("Theme mix")] : [])
        .concat(changedRows.map(row => row.title))

    // Resets what `changedLabels` lists; a theme that cannot be restored
    // keeps everything as it was.
    function restoreDefaults() {
        const keys = changedRows.map(row => row.key);
        if (themeChanged && !Themes.restoreDefaults()) return;
        if (keys.length > 0) Settings.resetAll(keys);
    }

    // "/" starts a search while the keyboard is not in a text field.
    Shortcut {
        sequence: "/"
        enabled: nav.visible && !(nav.Window.activeFocusItem && "cursorPosition" in nav.Window.activeFocusItem)
        onActivated: search.forceActiveFocus()
    }

    // Escape that nothing inside took leaves Settings.
    Keys.onEscapePressed: event => {
        Shell.dispatch("settings.back");
        event.accepted = true;
    }

    function focusRow(index) {
        list.currentIndex = Math.max(0, Math.min(index, list.count - 1));
        if (list.currentItem) list.currentItem.row.forceActiveFocus();
    }

    // macOS: its top lies under the title bar (DefaultLayout.titleBand). The
    // strip the traffic lights sit in is then the window's drag handle, and
    // the sections start under it.
    property real topInset: 0
    // The way back to the thread; a window of their own closes instead.
    property bool backButton: true
    // A phone, where this list is a screen of its own: everything pressed is
    // a finger's height, and no section is marked, as none is open beside it.
    property bool touchRows: false
    readonly property int controlHeight: touchRows ? Math.max(44, Theme.control.md) : Theme.control.md
    // How much larger the system asks for text to be drawn. The theme's sizes
    // leave it out, as text grows by it on its own.
    property real systemTextScale: Qt.styleHints.accessibility.fontScale
    // The sections' icons grow with their labels; Theme.icon stays as it is.
    // Smaller text leaves them at their size, as it does Theme.control. They
    // stop at double size: the list keeps its width, and a wider icon would
    // break the longest labels inside a word.
    readonly property int iconSize: Math.round(Theme.icon.md * Math.max(1, Math.min(2, Theme.fontScale * systemTextScale)))

    Item {
        objectName: "settingsNavTitleBand"
        width: parent.width
        height: nav.topInset
        visible: nav.topInset > 0

        DragHandler {
            target: null
            grabPermissions: PointerHandler.CanTakeOverFromAnything
            onActiveChanged: if (active)
                nav.Window.window.startSystemMove()
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.topMargin: nav.topInset
        spacing: 0

        RowLayout {
            Layout.fillWidth: true
            Layout.margins: Theme.space.sm
            Layout.bottomMargin: 4
            spacing: 8

            ShellButton {
                objectName: "settingsBack"
                visible: nav.backButton
                subtle: true
                implicitHeight: nav.controlHeight
                iconName: "arrow-left"
                Accessible.name: qsTr("Back")
                onClicked: Shell.dispatch("settings.back")
            }

            Label {
                Layout.fillWidth: true
                text: qsTr("Settings")
                color: nav.foreground
                font.pixelSize: Theme.type.meta.size
                font.weight: Font.DemiBold
                elide: Text.ElideRight
            }

            // The window's connection while Settings hides the thread's header.
            ConnectionNotice {
                rank: 4
                Layout.alignment: Qt.AlignVCenter
            }
        }

        ShellTextField {
            id: search
            objectName: "search"

            Layout.fillWidth: true
            Layout.leftMargin: Theme.space.sm
            Layout.rightMargin: Theme.space.sm
            Layout.bottomMargin: Theme.space.sm
            implicitHeight: nav.controlHeight
            placeholderText: qsTr("Search settings")
            Accessible.name: qsTr("Search settings")
            text: nav.route !== null ? (nav.route.search ?? "") : ""
            // Clears the query; an empty field leaves Escape to the section list's
            // owner, which leaves Settings.
            Keys.onEscapePressed: event => {
                event.accepted = text.length > 0;
                text = "";
            }
            Keys.onDownPressed: list.forceActiveFocus()
            // Tab goes on to the sections, at the one showing.
            KeyNavigation.tab: list
        }

        ShellButton {
            objectName: "restoreDefaults"
            Layout.leftMargin: Theme.space.sm
            Layout.bottomMargin: Theme.space.sm
            Layout.maximumWidth: nav.width - 2 * Theme.space.sm
            subtle: true
            implicitHeight: nav.controlHeight
            // A quiet way back, not a call to action.
            font.weight: Font.Normal
            tint: Theme.palette.color("inkSecondary", "#b8bdc7")
            enabled: nav.changedLabels.length > 0
            disabledReason: qsTr("This device's settings are all at their defaults")
            text: qsTr("Restore defaults")
            onClicked: restoreDialog.open()
        }

        ListView {
            id: list
            objectName: "sections"

            readonly property bool searching: nav.query.length > 0

            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            model: nav.rows
            // One Tab stop, as the sidebar's thread list is: the list holds focus
            // and a cursor (currentIndex) that starts on the section showing.
            activeFocusOnTab: true
            keyNavigationEnabled: true
            Accessible.role: Accessible.List
            Accessible.name: qsTr("Settings sections")
            onActiveFocusChanged: {
                if (!activeFocus) return;
                const shown = nav.rows.findIndex(entry => !entry.result && entry.to === nav.currentSection);
                currentIndex = Math.max(0, shown);
            }
            Keys.onReturnPressed: if (currentItem) currentItem.row.clicked()
            Keys.onEnterPressed: if (currentItem) currentItem.row.clicked()
            Keys.onSpacePressed: if (currentItem) currentItem.row.clicked()

            delegate: Column {
                id: entry

                required property var modelData
                required property int index
                // The group this row is the first of. In the row, not a
                // section.delegate: Ljós groups no plain rows by
                // section.property (hal-c2/ljos-ui#1643).
                readonly property string heading: !modelData.result && (index === 0 || nav.rows[index - 1]?.group !== modelData.group) ? modelData.group : ""
                readonly property alias row: row

                width: ListView.view.width

                Text {
                    objectName: "settingsGroup:" + entry.heading
                    width: parent.width
                    visible: entry.heading.length > 0
                    topPadding: entry.index === 0 ? 0 : Theme.space.md
                    bottomPadding: Theme.space.xs
                    leftPadding: Theme.space.lg
                    rightPadding: Theme.space.lg
                    text: entry.heading
                    elide: Text.ElideRight
                    color: nav.muted
                    font.pixelSize: Theme.type.caption.size
                    font.weight: Font.DemiBold
                    Accessible.role: Accessible.Heading
                    Accessible.name: entry.heading
                }

                ItemDelegate {
                    id: row

                    readonly property var modelData: entry.modelData
                    objectName: "settingsRow" + entry.index

                    readonly property bool isResult: modelData.result
                    readonly property bool current: !isResult && !nav.touchRows && nav.currentSection === modelData.to
                    readonly property bool emphasized: current && row.Window.active
                    // The list's keyboard cursor, drawn while the list holds focus.
                    readonly property bool cursor: entry.ListView.isCurrentItem && list.activeFocus

                    width: parent.width
                    // TODO(hal-c2/ljos-ui#1303): follow macOS NSTableViewDefaultSizeMode (24 / 28 / 32) once exposed.
                    implicitHeight: Math.max(nav.controlHeight + (isResult ? Theme.type.caption.lineHeight + Theme.space.xs : 0), implicitContentHeight + topPadding + bottomPadding)
                    topPadding: 4
                    bottomPadding: 4
                    leftPadding: 16
                    rightPadding: 16
                    Accessible.name: isResult ? modelData.title : modelData.label
                    Keys.onReturnPressed: clicked()
                    Keys.onEnterPressed: clicked()
                    Keys.onDownPressed: nav.focusRow(entry.index + 1)
                    Keys.onUpPressed: nav.focusRow(entry.index - 1)
                    onClicked: row.modelData.action ? Shell.dispatch(row.modelData.action) : row.isResult && row.modelData.targetId ? Shell.dispatch("settings.openResult", {
                        to: row.modelData.to,
                        targetId: row.modelData.targetId
                    }) : Shell.dispatch("settings.navigate", {
                        to: row.modelData.to
                    })

                    background: Rectangle {
                        objectName: "settingsRowBackground"
                        anchors.fill: parent
                        anchors.leftMargin: Theme.space.sm
                        anchors.rightMargin: Theme.space.sm
                        radius: 6
                        color: row.current ? (row.Window.active ? nav.selectedBackground : nav.unemphasizedSelectedBackground) : row.hovered || row.visualFocus || row.cursor ? Theme.palette.color("sidebarRowHover", "#1c1c21") : "transparent"
                        border.color: Theme.palette.color("focus", "#3b82f6")
                        border.width: row.cursor ? 1 : 0
                    }

                    contentItem: RowLayout {
                        spacing: Theme.space.sm

                        ShellIcon {
                            objectName: "settingsRowIcon"
                            visible: !row.isResult
                            name: row.isResult ? "" : row.modelData.icon
                            size: nav.iconSize
                            color: row.emphasized ? nav.selectedForeground : nav.muted
                            Layout.alignment: Qt.AlignVCenter
                        }

                        // The row's spare height goes evenly to its lines, each
                        // centred in its share.
                        ColumnLayout {
                            Layout.fillWidth: true
                            Layout.fillHeight: true
                            spacing: 1

                            Item {
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                implicitHeight: rowTitle.implicitHeight

                                Text {
                                    id: rowTitle

                                    objectName: "settingsRowTitle"
                                    width: parent.width
                                    y: Math.round((parent.height - height) / 2)
                                    text: row.isResult ? row.modelData.title : row.modelData.label
                                    color: row.emphasized ? nav.selectedForeground : nav.foreground
                                    font.pixelSize: Theme.type.body.size
                                    // Larger text takes a second line, not an ellipsis.
                                    wrapMode: Text.Wrap
                                }
                            }

                            Item {
                                Layout.fillWidth: true
                                Layout.fillHeight: true
                                implicitHeight: rowSection.implicitHeight
                                visible: row.isResult

                                Text {
                                    id: rowSection

                                    width: parent.width
                                    y: Math.round((parent.height - height) / 2)
                                    text: row.isResult ? row.modelData.sectionLabel : ""
                                    color: row.emphasized ? nav.selectedForeground : nav.muted
                                    font.pixelSize: Theme.type.caption.size
                                    wrapMode: Text.Wrap
                                }
                            }
                        }
                    }
                }
            }

            Text {
                objectName: "noMatches"
                anchors.centerIn: parent
                visible: list.searching && list.count === 0
                text: qsTr("No matching settings")
                color: nav.muted
                font.pixelSize: Theme.type.meta.size
            }
        }
    }

    Dialog {
        id: restoreDialog
        objectName: "restoreDialog"

        parent: Overlay.overlay
        modal: true
        anchors.centerIn: parent
        scale: Shell.state.layout?.zoom ?? 1
        transformOrigin: Item.TopLeft
        width: Math.min(440, (parent?.width ?? 472) / scale - 32)
        padding: Theme.space.xl
        title: qsTr("Restore default settings?")
        onAccepted: nav.restoreDefaults()

        Overlay.modal: ShellScrim {}
        background: ShellPopoverSurface {}
        header: Label {
            text: restoreDialog.title
            padding: Theme.space.xl
            bottomPadding: Theme.space.xs
            font.pixelSize: Theme.type.title.size
            font.weight: Font.DemiBold
            color: Theme.palette.color("text", "#e4e4e7")
        }
        contentItem: Item {
            implicitWidth: restoreContent.implicitWidth
            implicitHeight: restoreContent.implicitHeight

            ColumnLayout {
                id: restoreContent

                width: parent.width
                spacing: Theme.space.md

                Label {
                    objectName: "restoreList"
                    Layout.fillWidth: true
                    text: qsTr("This will reset: %1.").arg(nav.changedLabels.join(", "))
                    color: Theme.palette.color("textMuted", "#a1a1aa")
                    font.pixelSize: Theme.type.body.size
                    wrapMode: Text.Wrap
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    Item { Layout.fillWidth: true }

                    ShellButton {
                        objectName: "cancel"
                        subtle: true
                        text: qsTr("Cancel")
                        onClicked: restoreDialog.reject()
                    }

                    ShellButton {
                        objectName: "confirm"
                        tint: Theme.palette.color("errorForeground", "#ef4444")
                        text: qsTr("Restore defaults")
                        onClicked: restoreDialog.accept()
                    }
                }
            }
        }
    }
}
