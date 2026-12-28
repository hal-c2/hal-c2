import QtQuick
import QtQuick.Templates as T
import HalC2.Shell

// What a finger uncovers by pulling a list's row aside: the row's main action
// at the edge and Snooze beside it. Pulled most of the way across, the row
// does its main action; let go sooner it stays open, or closes when it was
// barely moved. The row draws its own lines `offset` to the left and says
// whether it is `open`, so a list can hold one row open at a time.
Item {
    id: swipe

    property bool open: false
    // The main action, as {label, icon}.
    property var primary: ({})
    property bool snoozes: false
    // False while the list is scrolling: a finger moving sideways then is
    // still scrolling.
    property bool atRest: true

    // How far the row is pulled aside.
    property real offset: 0
    readonly property real actionWidth: Math.round(76 * Theme.fontScale)
    readonly property real openWidth: snoozes ? actionWidth * 2 : actionWidth
    readonly property bool commits: offset >= width * 0.6

    signal opened
    signal closed
    signal primaryChosen
    signal snoozeChosen(real windowX, real windowY)

    function rest() {
        glide.to = open ? openWidth : 0;
        glide.restart();
    }

    onOpenChanged: {
        if (!drag.active)
            rest();
    }

    NumberAnimation {
        id: glide

        target: swipe
        property: "offset"
        duration: 150
        easing.type: Easing.OutCubic
    }

    DragHandler {
        id: drag

        property real from: 0
        property bool cancelled: false

        target: null
        enabled: swipe.atRest
        acceptedDevices: PointerDevice.TouchScreen
        yAxis.enabled: false
        // Past the list's own distance, so a finger moving up as much as
        // aside scrolls.
        dragThreshold: 16
        // Once the row moves, the list no longer takes the finger for a
        // drift up or down.
        grabPermissions: PointerHandler.CanTakeOverFromItems | PointerHandler.CanTakeOverFromHandlersOfDifferentType | PointerHandler.ApprovesTakeOverByHandlersOfDifferentType
        onCanceled: cancelled = true
        onActiveTranslationChanged: {
            if (active)
                swipe.offset = Math.max(0, Math.min(swipe.width, from - activeTranslation.x));
        }
        onActiveChanged: {
            if (active) {
                glide.stop();
                cancelled = false;
                from = swipe.offset;
                return;
            }
            const chosen = swipe.commits && !cancelled;
            if (!chosen && !cancelled && swipe.offset > swipe.openWidth / 2)
                swipe.opened();
            else
                swipe.closed();
            swipe.rest();
            if (chosen)
                swipe.primaryChosen();
        }
    }

    component Action: T.AbstractButton {
        id: action

        property color tint
        property color ink

        height: swipe.height
        focusPolicy: Qt.NoFocus
        Accessible.name: text
        background: Rectangle {
            color: action.tint
            opacity: action.pressed ? 0.8 : 1
        }
        contentItem: Item {
            Column {
                anchors.centerIn: parent
                spacing: Theme.space.xxs

                ShellIcon {
                    anchors.horizontalCenter: parent.horizontalCenter
                    // A one-line row has room for the word alone.
                    visible: swipe.height >= Theme.icon.sm + Theme.type.meta.lineHeight + Theme.space.sm
                    name: action.icon.name
                    size: Theme.icon.sm
                    color: action.ink
                }

                Text {
                    anchors.horizontalCenter: parent.horizontalCenter
                    text: action.text
                    color: action.ink
                    font.pixelSize: Theme.type.meta.size
                    font.weight: Font.Medium
                }
            }
        }
    }

    Item {
        anchors.right: parent.right
        width: swipe.offset
        height: parent.height
        visible: width > 0
        clip: true

        Action {
            id: snoozeAction

            objectName: "swipeSnooze"
            anchors.right: primaryAction.left
            visible: swipe.snoozes
            width: swipe.actionWidth
            text: qsTr("Snooze")
            icon.name: "clock"
            tint: Theme.palette.color("surfaceOverlay", "#27272a")
            ink: Theme.palette.color("ink", "#e4e4e7")
            onClicked: {
                const p = mapToItem(null, 0, height);
                swipe.closed();
                swipe.snoozeChosen(p.x, p.y);
            }
        }

        Action {
            id: primaryAction

            objectName: "swipePrimary"
            anchors.right: parent.right
            // Pulled further than the two need, it takes the rest.
            width: Math.max(swipe.actionWidth, swipe.offset - (swipe.snoozes ? swipe.actionWidth : 0))
            text: swipe.primary.label ?? ""
            icon.name: swipe.primary.icon ?? ""
            tint: Theme.palette.color("accent", "#346bf1")
            ink: Theme.palette.color("accentForeground", "#ffffff")
            onClicked: {
                swipe.closed();
                swipe.primaryChosen();
            }
        }
    }
}
