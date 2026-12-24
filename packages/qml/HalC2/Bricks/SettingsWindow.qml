import QtQuick
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings in a window of their own, on macOS: the sections down the side and
// the one chosen beside them. Navigation opens it, brings it to the front when
// settings are opened again (`settingsRoute.raise`) and closes it; it can only
// grow taller, and its title is the section's. Closing it gives the keyboard
// back to `owner`, the window settings were opened from.
Window {
    id: settingsWindow

    required property Window owner
    readonly property var route: Shell.state.settingsRoute ?? null
    readonly property bool open: route !== null && route.window === true
    readonly property string section: open ? Pages.resolve(route.section) : ""
    readonly property int raiseSeq: open ? (route.raise ?? 0) : 0
    readonly property var page: Pages.find(section)

    objectName: "settingsWindow"
    title: page !== null ? page.label : qsTr("Settings")
    // No minimize or zoom, and a fixed width: only the height follows the user.
    flags: Qt.Window | Qt.CustomizeWindowHint | Qt.WindowTitleHint | Qt.WindowCloseButtonHint
    width: 880
    minimumWidth: 880
    maximumWidth: 880
    height: 640
    minimumHeight: 420
    color: Theme.palette.color("chrome", "#0b0b0d")
    visible: open

    onRaiseSeqChanged: {
        if (open) {
            raise();
            requestActivate();
        }
    }
    // The user closed it: Navigation forgets it.
    onClosing: Shell.dispatch("settings.windowClosed")
    onVisibleChanged: {
        if (!visible) {
            owner.requestActivate();
        }
    }

    SettingsNav {
        id: nav

        backButton: false
        width: nav.implicitWidth
        height: parent.height
    }

    SettingsHost {
        x: nav.width
        width: parent.width - nav.width
        height: parent.height
        section: settingsWindow.section
        focus: true
    }
}
