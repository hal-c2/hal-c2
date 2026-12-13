pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import HalC2.Shell

// A Device tab's body, from ThreadDevices (Panel.device): the picker
// (`device`) lists the environment's simulators and emulators, and a device
// tab shows its device's live screen, taking touches and keys, with its
// hardware buttons above. One body per tab (js/panelTabs.js `perTab`), in the
// right panel, a stage pane or floating; each device tab has its own stream
// (`source.tabs[tabId]`, a DeviceTab). See ThreadDevices.h for `view`.
//
//   DevicePanel { anchors.fill: parent; source: Panel.device; tabId: "device:local:UDID" }
Rectangle {
    id: root

    property var source: null
    property string tabId: ""

    readonly property var view: source ? source.view : null
    readonly property var deviceTab: source && tabId.length > 0 ? source.tabs[tabId] ?? null : null
    // No screen is an undefined entry: null, as the bindings compare.
    readonly property var screen: deviceTab && deviceTab.screen ? deviceTab.screen : null
    readonly property var stream: deviceTab ? deviceTab.stream : null
    readonly property var tools: deviceTab ? deviceTab.tools : null
    readonly property bool toolsOpen: tools !== null && tools.view.open
    // The 3D body view, and an iPad's Magic Keyboard: the tab's choices, so
    // they survive switching views and moving the tab.
    readonly property bool show3d: deviceTab !== null && deviceTab.show3d
    readonly property bool keyboardAttached: deviceTab !== null && deviceTab.keyboardAttached
    readonly property bool tablet: screen !== null && String(screen.name).indexOf("iPad") >= 0
    // The thread's other open devices, to show beside this one: [{id, name}].
    readonly property var others: {
        const tabs = source ? source.tabs : {};
        const found = [];
        for (const id in tabs) {
            const other = tabs[id];
            if (id !== tabId && other && other.screen)
                found.push({
                    id: id,
                    name: other.screen.name
                });
        }
        return found;
    }

    function toggleKeyboard() {
        if (deviceTab)
            deviceTab.toggleKeyboard();
    }
    // The tools sit beside the screen from this width, and over it below.
    readonly property bool toolsBeside: width >= 720
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#8b8b93")
    readonly property color errorColor: Theme.palette.color("errorForeground", "#ef4444")
    readonly property color borderColor: Theme.palette.color("border", "#27272a")

    objectName: "devicePanel"
    color: Theme.palette.color("surface", "#0f0f11")

    component DeviceButton: ShellButton {
        subtle: true
        ToolTip.visible: hovered
        ToolTip.text: Accessible.name
    }

    component Note: Text {
        width: root.width
        height: visible ? implicitHeight + 12 : 0
        leftPadding: 12
        rightPadding: 12
        topPadding: Theme.space.sm
        bottomPadding: Theme.space.sm
        visible: text.length > 0
        wrapMode: Text.Wrap
        color: root.muted
        font.pixelSize: Theme.type.meta.size
    }

    // The hub is off or was never set up: that happens in Settings.
    Column {
        objectName: "deviceSetup"
        anchors.centerIn: parent
        width: Math.min(parent.width - 32, 360)
        spacing: 12
        visible: root.view !== null && root.view.setup

        Text {
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            text: qsTr("Device support is off for this environment. Turn it on in Settings to stream simulators and emulators here.")
            color: root.muted
            font.pixelSize: Theme.type.meta.size
        }

        Item {
            width: parent.width
            implicitHeight: openSettingsBtn.implicitHeight
            height: implicitHeight

            ShellButton {
                id: openSettingsBtn

                objectName: "deviceOpenSettings"
                anchors.horizontalCenter: parent.horizontalCenter
                text: qsTr("Open Integrations settings")
                onClicked: Shell.dispatch("settings.navigate", {
                    to: "/settings/integrations"
                })
            }
        }

        DeviceBanners {
            width: parent.width
            visible: root.view !== null && root.view.banners.length > 0
            source: root.source
            namePrefix: "deviceSetupBanner"
        }
    }

    Column {
        id: top

        width: parent.width
        visible: root.view !== null && !root.view.setup

        Item {
            id: header

            width: parent.width
            height: 36

            Text {
                anchors.left: parent.left
                anchors.leftMargin: 12
                anchors.right: headerTools.left
                anchors.rightMargin: Theme.space.sm
                anchors.verticalCenter: parent.verticalCenter
                text: root.screen ? root.screen.description : qsTr("Choose a device")
                elide: Text.ElideRight
                color: root.muted
                font.pixelSize: Theme.type.meta.size
            }

            Row {
                id: headerTools

                anchors.right: parent.right
                anchors.rightMargin: Theme.space.sm
                anchors.verticalCenter: parent.verticalCenter
                spacing: 2
                visible: root.screen !== null

                DeviceButton {
                    objectName: "deviceHome"
                    iconName: "house"
                    Accessible.name: qsTr("Home")
                    enabled: root.stream !== null && root.stream.inputConnected
                    onClicked: root.stream.pressButton("home")
                }
                DeviceButton {
                    objectName: "deviceBack"
                    visible: root.screen !== null && root.screen.platform === "android"
                    iconName: "chevron-left"
                    Accessible.name: qsTr("Back")
                    enabled: root.stream !== null && root.stream.inputConnected
                    onClicked: root.stream.pressButton("back")
                }
                DeviceButton {
                    objectName: "deviceRecents"
                    visible: root.screen !== null && root.screen.platform === "android"
                    iconName: "square"
                    Accessible.name: qsTr("Recents")
                    enabled: root.stream !== null && root.stream.inputConnected
                    onClicked: root.stream.pressButton("recents")
                }
                DeviceButton {
                    objectName: "deviceRotate"
                    visible: root.screen !== null && root.screen.platform === "ios"
                    iconName: "rotate-ccw"
                    Accessible.name: qsTr("Rotate")
                    enabled: root.stream !== null && root.stream.inputConnected
                    onClicked: root.stream.rotate()
                }
                DeviceButton {
                    objectName: "device3dToggle"
                    iconName: "box"
                    Accessible.name: root.show3d ? qsTr("Show flat view") : qsTr("Show in 3D")
                    onClicked: root.deviceTab.show3d = !root.show3d
                }
                DeviceButton {
                    objectName: "deviceKeyboardToggle"
                    visible: root.tablet
                    iconName: "keyboard"
                    Accessible.name: root.keyboardAttached ? qsTr("Detach Magic Keyboard") : qsTr("Attach Magic Keyboard")
                    onClicked: root.toggleKeyboard()
                }
                DeviceButton {
                    objectName: "deviceTools"
                    iconName: "sliders-horizontal"
                    Accessible.name: qsTr("Tools")
                    onClicked: root.tools.setOpen(!root.toolsOpen)
                }
                DeviceButton {
                    objectName: "deviceCompare"
                    visible: root.others.length > 0
                    iconName: "square-split-horizontal"
                    Accessible.name: qsTr("Open side by side with…")
                    onClicked: compareMenu.open()

                    ShellMenu {
                        id: compareMenu

                        y: parent.height + 4
                        x: parent.width - width

                        Instantiator {
                            model: root.others

                            delegate: ShellMenuItem {
                                required property var modelData

                                objectName: "deviceCompare-" + modelData.id
                                text: modelData.name
                                iconName: "smartphone"
                                onTriggered: Shell.dispatch("stage.sideBySide", {
                                    id: root.tabId,
                                    with: modelData.id
                                })
                            }

                            onObjectAdded: (index, object) => compareMenu.insertItem(index, object)
                            onObjectRemoved: (index, object) => compareMenu.removeItem(object)
                        }
                    }
                }
                DeviceButton {
                    objectName: "deviceFloat"
                    iconName: "picture-in-picture-2"
                    Accessible.name: qsTr("Float device over chat")
                    onClicked: root.source.floatDevice(root.tabId)
                }
                DeviceButton {
                    objectName: "devicePowerOff"
                    iconName: "power"
                    Accessible.name: qsTr("Power off")
                    onClicked: root.source.powerOff(root.tabId)
                }
                DeviceButton {
                    objectName: "deviceClose"
                    iconName: "x"
                    Accessible.name: qsTr("Close")
                    onClicked: root.source.close(root.tabId)
                }
            }

            Rectangle {
                anchors.bottom: parent.bottom
                width: parent.width
                height: 1
                color: root.borderColor
            }
        }

        Note {
            objectName: "deviceHostDetail"
            text: root.view ? root.view.hostDetail : ""
        }
        Item {
            width: parent.width
            visible: root.view !== null && root.view.banners.length > 0
            implicitHeight: topBanners.implicitHeight
            height: implicitHeight

            DeviceBanners {
                id: topBanners

                x: 12
                width: root.width - 24
                source: root.source
            }
        }
        Note {
            objectName: "deviceStarting"
            text: root.view ? root.view.starting : ""
        }

        Item {
            objectName: "deviceError"
            width: parent.width
            height: visible ? errorText.implicitHeight + 12 : 0
            visible: root.view !== null && root.view.error.length > 0

            Text {
                id: errorText

                x: 12
                y: 6
                width: parent.width - 48
                wrapMode: Text.Wrap
                text: root.view ? root.view.error : ""
                color: root.errorColor
                font.pixelSize: Theme.type.meta.size
            }

            ShellButton {
                objectName: "deviceDismissError"
                anchors.right: parent.right
                anchors.rightMargin: Theme.space.sm
                y: 2
                subtle: true
                iconName: "x"
                Accessible.name: qsTr("Dismiss device error")
                onClicked: root.source.dismissError()
            }
        }
    }

    Item {
        id: body

        anchors.top: top.bottom
        anchors.bottom: parent.bottom
        width: parent.width
        visible: top.visible

        // --- The device's screen ---------------------------------------------------

        Item {
            id: stage

            objectName: "deviceStage"
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.left: parent.left
            anchors.margins: 8
            width: parent.width - (root.toolsOpen && root.toolsBeside ? 296 : 0)
            visible: root.screen !== null
            focus: visible
            activeFocusOnTab: true
            Accessible.role: Accessible.Client
            Accessible.name: root.screen && root.screen.platform === "ios" ? qsTr("iOS Simulator screen") : qsTr("Android Emulator screen")

            readonly property real aspect: root.stream ? root.stream.aspect : 9 / 19.5
            readonly property int turn: root.stream ? root.stream.rotation : 0
            readonly property bool sideways: turn === 90 || turn === -90

            // The largest box at the device's aspect that fits.
            Loader {
                objectName: "deviceBodyLoader"
                anchors.fill: parent
                active: root.show3d
                visible: root.show3d
                source: "DeviceBody3D.qml"
                // No Qt Quick 3D here: the flat view rather than an empty stage.
                onStatusChanged: {
                    if (status === Loader.Error && root.deviceTab)
                        root.deviceTab.show3d = false;
                }
                onLoaded: {
                    item.stream = Qt.binding(() => root.stream);
                    item.deviceName = Qt.binding(() => root.screen ? root.screen.name : "");
                    item.platform = Qt.binding(() => root.screen ? root.screen.platform : "");
                    item.keyboardAttached = Qt.binding(() => root.keyboardAttached);
                }
            }

            Item {
                id: frame

                visible: !root.show3d
                anchors.centerIn: parent
                width: Math.min(stage.width, stage.height * stage.aspect)
                height: Math.min(stage.height, stage.width / stage.aspect)

                // iOS streams its portrait framebuffer while held sideways:
                // the picture takes the turned box and turns into place.
                DeviceScreen {
                    id: deviceScreen
                    objectName: "deviceScreen"
                    anchors.centerIn: parent
                    width: stage.sideways ? frame.height : frame.width
                    height: stage.sideways ? frame.width : frame.height
                    rotation: stage.turn
                    stream: root.screen ? root.stream : null
                    visible: deviceScreen.hasFrame
                }

                // The accessibility elements, over the picture as shown.
                Item {
                    objectName: "deviceAxOverlay"
                    anchors.fill: parent
                    visible: root.tools !== null && root.tools.view.axOverlay

                    Repeater {
                        model: root.tools ? root.tools.view.axElements : []

                        delegate: Rectangle {
                            required property var modelData

                            x: modelData.x * parent.width
                            y: modelData.y * parent.height
                            width: modelData.width * parent.width
                            height: modelData.height * parent.height
                            color: "transparent"
                            border.color: Theme.palette.color("accent", "#2563eb")
                            border.width: 1

                            Text {
                                objectName: "deviceAxLabel"
                                anchors.left: parent.left
                                anchors.bottom: parent.top
                                text: modelData.label
                                color: Theme.palette.color("accent", "#2563eb")
                                font.pixelSize: Theme.type.caption.size
                            }
                        }
                    }
                }

                // The pointer's touches on the device. To assistive technology
                // this is the stage, which is named and takes the keys.
                MouseArea {
                    objectName: "deviceTouch"
                    anchors.fill: parent
                    enabled: root.stream !== null && root.stream.inputConnected
                    preventStealing: true
                    Accessible.ignored: true

                    // Where the touch last was: a cancelled touch ends there.
                    property real lastX: 0
                    property real lastY: 0

                    function send(phase, mouse) {
                        lastX = mouse.x / width;
                        lastY = mouse.y / height;
                        root.stream.touch(phase, lastX, lastY);
                    }

                    // ljos-allow(focus-pointer-only): a touch on the device's screen; the keyboard drives the device through the stage's Keys handler
                    onPressed: mouse => {
                        stage.forceActiveFocus();
                        send("begin", mouse);
                    }
                    onPositionChanged: mouse => {
                        if (pressed)
                            send("move", mouse);
                    }
                    onReleased: mouse => send("end", mouse)
                    onCanceled: {
                        if (root.stream)
                            root.stream.touch("end", lastX, lastY);
                    }
                }
            }

            // Keys go to the device, except the app's own shortcuts: Ctrl
            // chords stay with the app, and so do Command chords but for
            // Command+R, which the device takes (upstream's one exception).
            // On a Mac Qt reports Command as Control and Control as Meta.
            readonly property int commandModifier: stage.commandModifierOn(Qt.platform.os)
            function commandModifierOn(os) {
                return os === "osx" ? Qt.ControlModifier : Qt.MetaModifier;
            }
            function appOwns(event, command) {
                if (event.key === Qt.Key_Meta || event.key === Qt.Key_Control)
                    return true;
                if (event.modifiers & (Qt.ControlModifier | Qt.MetaModifier) & ~command)
                    return true;
                if ((event.modifiers & command) && event.key !== Qt.Key_R)
                    return true;
                return false;
            }
            onActiveFocusChanged: {
                if (!activeFocus && root.stream)
                    root.stream.releaseChord();
            }
            Keys.onPressed: event => {
                if (!root.stream || stage.appOwns(event, stage.commandModifier)) {
                    event.accepted = false;
                    return;
                }
                root.stream.key(event.key, event.text, (event.modifiers & stage.commandModifier) !== 0, true);
                event.accepted = true;
            }
            Keys.onReleased: event => {
                // Letting go of Command ends a chord: a Mac sends no release
                // for the key while Command is held.
                if (root.stream && (event.key === Qt.Key_Meta || event.key === Qt.Key_Control))
                    root.stream.releaseChord();
                if (!root.stream || stage.appOwns(event, stage.commandModifier)) {
                    event.accepted = false;
                    return;
                }
                root.stream.key(event.key, event.text, (event.modifiers & stage.commandModifier) !== 0, false);
                event.accepted = true;
            }

            Column {
                objectName: "deviceStatus"
                anchors.centerIn: parent
                width: Math.min(parent.width - 32, 320)
                spacing: Theme.space.sm
                visible: root.stream !== null && root.stream.status !== "streaming"

                Text {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                    text: !root.stream ? "" : root.stream.status === "error" ? root.stream.detail : qsTr("Connecting to the device…")
                    color: root.stream && root.stream.status === "error" ? root.errorColor : root.muted
                    font.pixelSize: Theme.type.meta.size
                }

                Item {
                    width: parent.width
                    visible: root.stream !== null && root.stream.status === "error"
                    implicitHeight: reconnectBtn.implicitHeight
                    height: implicitHeight

                    ShellButton {
                        id: reconnectBtn

                        objectName: "deviceReconnect"
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: qsTr("Reconnect")
                        onClicked: root.stream.reconnect()
                    }
                }

                Text {
                    objectName: "deviceProgress"
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    visible: root.stream !== null && root.stream.status === "connecting"
                    text: qsTr("Step 2 of 2: connect video")
                    color: root.muted
                    font.pixelSize: Theme.type.caption.size
                }
            }

            // A lost input connection is said over the picture, which stays.
            Text {
                objectName: "deviceInputStatus"
                anchors.top: parent.top
                anchors.topMargin: 8
                anchors.horizontalCenter: parent.horizontalCenter
                visible: root.stream !== null && root.stream.status === "streaming" && !root.stream.inputConnected
                text: root.stream && root.stream.inputDetail ? qsTr("Input disconnected (%1), reconnecting…").arg(root.stream.inputDetail) : qsTr("Input disconnected, reconnecting…")
                color: root.errorColor
                font.pixelSize: Theme.type.caption.size
            }
        }

        // --- The tools, beside the screen when there is room, over it else ---

        DeviceToolsPanel {
            objectName: "deviceToolsPanel"
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.right: parent.right
            width: Math.min(288, parent.width)
            z: 2
            visible: root.screen !== null && root.toolsOpen
            tools: root.tools
        }

        // --- Waiting ---------------------------------------------------------------

        Column {
            anchors.centerIn: parent
            width: parent.width - 32
            spacing: 8
            visible: root.screen === null && root.view !== null && root.view.loading.length > 0

            Text {
                objectName: "deviceLoading"
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.Wrap
                text: root.view ? root.view.loading : ""
                color: root.muted
                font.pixelSize: Theme.type.meta.size
            }
            Text {
                objectName: "deviceOpeningProgress"
                width: parent.width
                horizontalAlignment: Text.AlignHCenter
                visible: root.view !== null && root.view.pendingKey.length > 0
                text: qsTr("Step 1 of 2: open device")
                color: root.muted
                font.pixelSize: Theme.type.caption.size
            }
        }

        // --- The picker ------------------------------------------------------------

        Flickable {
            id: picker

            objectName: "devicePicker"
            anchors.fill: parent
            visible: root.screen === null && root.view !== null && root.view.loading.length === 0
            contentHeight: list.implicitHeight + 32
            clip: true
            boundsBehavior: Flickable.StopAtBounds

            Column {
                id: list

                x: 16
                y: 16
                width: picker.width - 32
                spacing: 16

                Text {
                    objectName: "deviceEmpty"
                    width: parent.width
                    visible: root.view !== null && root.view.empty.length > 0
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                    text: root.view ? root.view.empty : ""
                    color: root.muted
                    font.pixelSize: Theme.type.meta.size
                }

                Repeater {
                    model: root.view ? root.view.groups : []

                    delegate: Column {
                        id: group

                        required property var modelData

                        width: list.width
                        spacing: Theme.space.sm

                        Item {
                            implicitWidth: groupIcon.width + 8 + groupTitle.implicitWidth
                            width: implicitWidth
                            implicitHeight: Math.max(groupIcon.height, groupTitle.implicitHeight)
                            height: implicitHeight

                            ShellIcon {
                                id: groupIcon

                                x: 0
                                name: "smartphone"
                                size: 14
                                color: root.muted
                                anchors.verticalCenter: parent.verticalCenter
                            }
                            Text {
                                id: groupTitle

                                x: groupIcon.width + 8
                                text: group.modelData.title
                                color: root.muted
                                font.pixelSize: Theme.type.meta.size
                                font.weight: Font.Medium
                            }
                        }

                        Repeater {
                            model: group.modelData.devices

                            delegate: AbstractButton {
                                id: row

                                required property var modelData
                                readonly property bool pending: root.view.pendingKey === modelData.key

                                objectName: "deviceRow-" + modelData.tab
                                width: group.width
                                height: 46
                                enabled: root.view.pendingKey.length === 0
                                hoverEnabled: true
                                Accessible.role: Accessible.Button
                                Accessible.name: modelData.action + " " + modelData.name
                                onClicked: root.source.open(modelData.hostId, modelData.id)
                                background: Rectangle {
                                    radius: Theme.radiusSm
                                    border.color: root.borderColor
                                    color: row.hovered || row.visualFocus ? Theme.palette.color("surfaceRaised", "#1f1f24") : "transparent"
                                }

                                Text {
                                    x: 12
                                    y: 6
                                    width: parent.width - 80
                                    text: row.modelData.name
                                    elide: Text.ElideRight
                                    color: root.foreground
                                    font.pixelSize: Theme.type.body.size
                                }
                                Text {
                                    x: 12
                                    y: 25
                                    width: parent.width - 80
                                    text: row.modelData.detail
                                    elide: Text.ElideRight
                                    color: root.muted
                                    font.pixelSize: Theme.type.caption.size
                                }
                                Text {
                                    anchors.right: parent.right
                                    anchors.rightMargin: 12
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: row.pending ? qsTr("…") : row.modelData.action
                                    color: root.muted
                                    font.pixelSize: Theme.type.meta.size
                                }
                            }
                        }
                    }
                }

                Text {
                    width: parent.width
                    visible: root.view !== null && root.view.noAndroid
                    wrapMode: Text.Wrap
                    text: qsTr("No Android virtual devices found. Create one in Android Studio's Device Manager, then refresh.")
                    color: root.muted
                    font.pixelSize: Theme.type.caption.size
                }

                Item {
                    width: parent.width
                    visible: root.view !== null && root.view.canRefresh
                    implicitHeight: refreshBtn.implicitHeight
                    height: implicitHeight

                    ShellButton {
                        id: refreshBtn

                        objectName: "deviceRefresh"
                        anchors.horizontalCenter: root.view && root.view.groups.length > 0 ? undefined : parent.horizontalCenter
                        subtle: root.view !== null && root.view.groups.length > 0
                        text: qsTr("Refresh devices")
                        onClicked: root.source.refresh()
                    }
                }
            }
        }
    }

    // First use (or support turned off): the setup wizard, in front of the
    // tab. Behind it the tab still points at the Integrations settings.
    Rectangle {
        anchors.fill: parent
        visible: root.view !== null && (root.view.wizard ?? null) !== null
        color: Qt.alpha(Theme.palette.color("canvas", "#000000"), 0.55)
        z: 5

        MouseArea {
            anchors.fill: parent
        }

        DeviceSetup {
            anchors.centerIn: parent
            width: Math.min(parent.width - 32, 440)
            height: Math.min(implicitHeight > 0 ? implicitHeight : 560, parent.height - 32)
            source: root.source
        }
    }
}
