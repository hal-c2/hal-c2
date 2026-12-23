pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// The layouts the window can have (`shellLayouts`), each with a picture, what
// it is and what can be done with it. Trying one shows it at once and saves
// nothing: it is kept, or the one before it comes back.
Item {
    id: picker

    readonly property var model: Shell.state.shellLayouts ?? null
    readonly property bool trying: (model?.trying ?? "").length > 0
    readonly property color foreground: Theme.palette.color("ink", "#e4e4e7")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")

    // A layout is a shell made anew, this page with it: the route says where
    // to come back to.
    function act(action, payload) {
        Shell.dispatch("settings.openResult", { to: "/settings/appearance", targetId: "layouts" });
        Shell.dispatch(action, payload);
    }

    objectName: "layoutPicker"
    implicitHeight: tiles.implicitHeight

    component LayoutTile: Item {
        id: tile

        required property var modelData
        readonly property bool tried: picker.trying && modelData.current
        readonly property string failure: picker.model?.error?.id === modelData.id ? picker.model.error.text : ""
        // Said in words beside the picture's fill.
        readonly property string note: tried ? qsTr("Trying it") : modelData.current ? qsTr("In use") : modelData.kept ? qsTr("What you had") : ""

        objectName: "layout:" + modelData.id
        width: tiles.tileWidth
        height: tileCol.implicitHeight
        // Made with the shell being tried: its choice is where the user was.
        Component.onCompleted: if (tried && Shell.state.settingsRoute?.target === "layouts")
            keepButton.forceActiveFocus(Qt.OtherFocusReason)

        ColumnLayout {
            id: tileCol

            width: parent.width
            spacing: Theme.space.sm

            Rectangle {
                Layout.fillWidth: true
                implicitHeight: picture.implicitHeight + 2 * Theme.space.xs
                radius: Theme.radiusMd
                color: tile.modelData.current ? Theme.palette.color("surfaceRaised", "#1f1f24") : "transparent"

                LayoutPicture {
                    id: picture

                    objectName: "picture"
                    x: Theme.space.xs
                    y: Theme.space.xs
                    width: parent.width - 2 * Theme.space.xs
                    height: implicitHeight
                    layout: tile.modelData.id
                }
            }

            Item {
                Layout.fillWidth: true
                implicitHeight: name.implicitHeight

                Label {
                    id: name

                    x: Theme.space.xs
                    width: Math.min(implicitWidth, parent.width - x)
                    text: tile.modelData.title
                    color: picker.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.DemiBold
                    elide: Text.ElideRight
                }

                ShellIcon {
                    id: mark

                    x: name.x + name.width + Theme.space.sm
                    anchors.verticalCenter: name.verticalCenter
                    visible: tile.modelData.current
                    name: "check"
                    size: Theme.icon.sm
                    color: note.color
                }

                Label {
                    id: note

                    objectName: "note"
                    x: mark.visible ? mark.x + mark.width + Theme.space.xs : mark.x
                    width: Math.max(0, parent.width - x)
                    anchors.baseline: name.baseline
                    visible: text.length > 0
                    text: tile.note
                    color: tile.modelData.current ? Theme.palette.color("accentText", "#60a5fa") : picker.muted
                    font.pixelSize: Theme.type.meta.size
                    elide: Text.ElideRight
                }
            }

            Label {
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.xs
                text: tile.modelData.description
                color: picker.muted
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            // Why it is not shown, where it was asked for.
            Label {
                objectName: "failure"
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.xs
                visible: text.length > 0
                text: tile.failure.length > 0 ? qsTr("It did not load: %1").arg(tile.failure) : ""
                color: Theme.palette.color("errorForeground", "#f87171")
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }

            Flow {
                Layout.fillWidth: true
                Layout.leftMargin: Theme.space.xs
                // The one in use has nothing to press, and keeps the room.
                Layout.minimumHeight: Theme.control.md
                spacing: Theme.space.sm

                ShellButton {
                    objectName: "try"
                    visible: !tile.modelData.current && !tile.modelData.kept
                    text: qsTr("Try")
                    Accessible.name: qsTr("Try %1").arg(tile.modelData.title)
                    Accessible.description: tile.modelData.description
                    onClicked: picker.act("shellLayout.try", { id: tile.modelData.id })
                }

                ShellButton {
                    id: keepButton

                    objectName: "keep"
                    visible: tile.tried
                    primary: true
                    text: qsTr("Keep")
                    Accessible.name: qsTr("Keep %1").arg(tile.modelData.title)
                    onClicked: picker.act("shellLayout.keep", {})
                }

                ShellButton {
                    objectName: "back"
                    visible: tile.tried
                    text: qsTr("Back to what I had")
                    onClicked: picker.act("shellLayout.back", {})
                }
            }
        }
    }

    Flow {
        id: tiles

        readonly property int abreast: Math.max(1, Math.min(3, Math.floor((width + spacing) / (200 * Theme.fontScale + spacing))))
        readonly property real tileWidth: Math.floor((width - (abreast - 1) * spacing) / abreast)

        width: parent.width
        spacing: Theme.space.lg

        Repeater {
            model: picker.model?.layouts ?? []

            delegate: LayoutTile {}
        }
    }
}
