import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// The command palette (PaletteModel, CommandPaletteController): a search field over
// its grouped list, in any of its modes (commands, go to file, project
// search, browsing for a folder). Up and Down move the highlight, Enter runs
// it, mod+1..9 run the Nth entry, Backspace on an empty field leaves a
// submenu, and Escape steps back (a mode to commands, a submenu to the root)
// or dismisses it, as a click outside does, which gives the composer the
// keyboard back. In browse mode mod+Enter adds the typed folder.
Popup {
    id: popup

    objectName: "commandPalette"
    parent: Overlay.overlay
    // Not modal, so the window's shortcuts (mod+k among them) still reach it.
    modal: false
    scale: Shell.state.layout?.zoom ?? 1
    transformOrigin: Item.TopLeft
    x: Math.round(((parent?.width ?? width) - width * scale) / 2)
    y: Math.round((parent?.height ?? 0) * 0.12)
    width: Math.min(640, (parent?.width ?? 672) / scale - 32)
    // As tall as its rows, up to the room below it, ending on a whole row.
    readonly property real room: Math.min(480, ((parent?.height ?? 512) - y) / scale - 16)
    property real fit: room
    height: Math.min(implicitHeight, room, fit)
    onRoomChanged: Qt.callLater(refit)
    padding: 8
    closePolicy: Popup.CloseOnPressOutside
    Accessible.name: qsTr("Command palette")

    // fit: the tallest height within room whose list, at rest, ends on the
    // bottom of a row; a group's header goes with the row under it. Below the
    // list are only the footer, while it says something, and the padding.
    // Set from the list's signals rather than bound, since the rows it reads
    // are laid out again whenever the height changes. Run once a change
    // settles, after the list has placed its rows: moving into a submenu swaps
    // the rows and then shows the title above the search.
    function refit() {
        list.forceLayout();
        const top = topPadding + list.y;
        const below = bottomPadding + (footer.visible ? column.spacing + footer.implicitHeight : 0);
        let end = 0;
        for (let i = 0; i < list.count; ++i) {
            const row = list.itemAtIndex(i);
            const bottom = row ? row.y + row.height - list.originY : Infinity;
            if (top + bottom + below > room)
                break;
            end = bottom;
        }
        fit = end > 0 ? top + end + below : room;
    }

    Component.onCompleted: PaletteModel.setSettingsSections(Pages.paletteEntries(Qt.platform.os))

    Connections {
        target: PaletteModel
        function onOpenChanged() {
            PaletteModel.open ? popup.open() : popup.close();
        }
        function onHighlightedChanged() {
            if (PaletteModel.highlighted >= 0) list.positionViewAtIndex(PaletteModel.highlighted, ListView.Contain);
        }
        // A submenu, a mode or a folder the palette moved to.
        function onQueryChanged() {
            if (field.text !== PaletteModel.query) field.text = PaletteModel.query;
        }
    }

    onOpened: {
        list.pointer = null;
        field.text = PaletteModel.query;
        field.forceActiveFocus();
    }
    // A click outside, or the palette's own toggle.
    onClosed: {
        if (PaletteModel.open) PaletteModel.dismiss();
    }

    background: ShellPopoverSurface {}

    contentItem: ColumnLayout {
        id: column

        // Its keys stay the window's (ShellWindow.popupHoldsKeys).
        objectName: "commandPaletteContent"
        spacing: 8

        Text {
            objectName: "commandPaletteSubmenu"
            visible: PaletteModel.submenu.length > 0
            text: PaletteModel.submenu
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.caption.size
            font.weight: Font.DemiBold
            leftPadding: 4
        }

        ShellTextField {
            id: field

            objectName: "commandPaletteSearch"
            Layout.fillWidth: true
            implicitHeight: Theme.control.xl
            placeholderText: PaletteModel.placeholder
            Accessible.name: qsTr("Search the command palette")
            Accessible.description: PaletteModel.placeholder
            rightPadding: submit.visible ? submit.width + 12 : 8
            onTextEdited: PaletteModel.query = text

            // mod+1..9 are the window's thread jumps otherwise.
            Keys.onShortcutOverride: event => {
                event.accepted = (event.modifiers & Qt.ControlModifier) && event.key >= Qt.Key_1 && event.key <= Qt.Key_9;
            }
            Keys.onPressed: event => {
                if ((event.modifiers & Qt.ControlModifier) && event.key >= Qt.Key_1 && event.key <= Qt.Key_9) {
                    PaletteModel.run(event.key - Qt.Key_1);
                } else if (event.key === Qt.Key_Down) {
                    PaletteModel.move(1);
                } else if (event.key === Qt.Key_Up) {
                    PaletteModel.move(-1);
                } else if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter) && (event.modifiers & Qt.ControlModifier)) {
                    PaletteModel.addBrowsedFolder();
                } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                    PaletteModel.runHighlighted();
                } else if (event.key === Qt.Key_Escape) {
                    PaletteModel.back();
                } else if (event.key === Qt.Key_Backspace && field.text.length === 0) {
                    if (!PaletteModel.leaveSubmenu()) return;
                } else {
                    return;
                }
                event.accepted = true;
            }

            // Names what Enter does with the typed path, and the key for the highlighted folder.
            // Inside the field's right end, so the list does not move.
            ShellButton {
                id: submit

                objectName: "commandPaletteSubmit"
                anchors.right: parent.right
                anchors.rightMargin: 4
                anchors.verticalCenter: parent.verticalCenter
                visible: PaletteModel.mode === "browse" && PaletteModel.submitLabel.length > 0
                focusPolicy: Qt.NoFocus
                text: PaletteModel.submitLabel + "  " + PaletteModel.submitShortcut
                onClicked: PaletteModel.addBrowsedFolder()
            }
        }

        // Project search: its options and how many matches it found.
        RowLayout {
            visible: PaletteModel.mode === "content"
            Layout.fillWidth: true
            spacing: 4

            Text {
                Layout.fillWidth: true
                text: PaletteModel.status
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.caption.size
                leftPadding: 4
                elide: Text.ElideRight
            }
            Repeater {
                model: [
                    { key: "caseSensitive", label: "Aa", tip: qsTr("Match case") },
                    { key: "wholeWord", label: "ab", tip: qsTr("Match whole word") },
                    { key: "useRegex", label: ".*", tip: qsTr("Use regular expression") }
                ]
                delegate: Button {
                    required property var modelData

                    objectName: "commandPalette:" + modelData.key
                    text: modelData.label
                    checkable: true
                    checked: PaletteModel[modelData.key]
                    focusPolicy: Qt.NoFocus
                    implicitHeight: Theme.control.sm
                    implicitWidth: Theme.control.lg
                    font.pixelSize: Theme.type.caption.size
                    ToolTip.visible: hovered
                    ToolTip.text: modelData.tip
                    Accessible.name: modelData.tip
                    onToggled: PaletteModel[modelData.key] = checked
                }
            }
        }

        ListView {
            id: list

            objectName: "commandPaletteList"
            Accessible.role: Accessible.List
            Accessible.name: qsTr("Commands")
            Layout.fillWidth: true
            Layout.fillHeight: true
            implicitHeight: count > 0 ? contentHeight : empty.implicitHeight + 24
            clip: true
            model: PaletteModel
            currentIndex: PaletteModel.highlighted
            // Where the pointer last was over the list, in the scene.
            property var pointer: null

            boundsBehavior: Flickable.StopAtBounds
            onContentHeightChanged: Qt.callLater(popup.refit)
            onCountChanged: Qt.callLater(popup.refit)
            onYChanged: Qt.callLater(popup.refit)
            onOriginYChanged: Qt.callLater(popup.refit)

            // The palette ends on a whole row; the edge says there is more.
            ShellScrollEdge {
                id: edge

                target: list
            }

            // Only a pointer that moves takes the highlight: rows that load or
            // scroll under a resting one leave Enter on what was typed. It is
            // tracked over the whole list, headers and gaps included, so a row
            // that appears where it rests is not mistaken for a move.
            HoverHandler {
                onPointChanged: {
                    const at = point.scenePosition;
                    const moved = list.pointer !== null && (at.x !== list.pointer.x || at.y !== list.pointer.y);
                    list.pointer = Qt.point(at.x, at.y);
                    const row = list.indexAt(point.position.x + list.contentX, point.position.y + list.contentY);
                    if (moved && row >= 0) PaletteModel.highlighted = row;
                }
            }

            section.property: "group"
            section.delegate: Text {
                required property string section

                width: ListView.view.width
                topPadding: 8
                bottomPadding: 4
                leftPadding: 8
                text: section
                textFormat: Text.PlainText
                elide: Text.ElideRight
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.caption.size
                font.weight: Font.DemiBold
            }

            delegate: Rectangle {
                id: row

                required property int index
                required property string title
                required property string description
                required property string reason
                required property string shortcut
                required property bool runnable
                required property bool current

                // Read by title, then what the row adds; pressed to run.
                Accessible.role: Accessible.ListItem
                Accessible.name: row.title + (row.description.length > 0 ? ", " + row.description : "") + (row.reason.length > 0 ? ", " + row.reason : "") + (row.shortcut.length > 0 ? ", " + row.shortcut : "")
                Accessible.selected: row.index === PaletteModel.highlighted
                Accessible.onPressAction: PaletteModel.run(row.index)

                width: ListView.view.width
                implicitHeight: Theme.control.lg + Theme.space.xxs
                // A row that cannot run here is faded and read as unavailable.
                enabled: row.runnable
                opacity: row.runnable ? 1 : 0.5
                radius: Theme.radiusMd
                color: index === PaletteModel.highlighted ? Theme.palette.color("accentSurface", "#2a2a30") : "transparent"

                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 8
                    // The shortcut column keeps a gutter clear of the bar.
                    anchors.rightMargin: edge.scrolls ? edge.reserve + Theme.space.md : Theme.space.sm
                    spacing: 8

                    Item {
                        implicitWidth: Math.min(titleText.implicitWidth, Math.max(0, row.width * 0.6))
                        implicitHeight: titleText.implicitHeight

                        Text {
                            id: titleText

                            anchors.fill: parent
                            text: row.title
                            textFormat: Text.PlainText
                            color: Theme.palette.color("text", "#e4e4e7")
                            font.pixelSize: Theme.type.body.size
                            elide: Text.ElideRight
                        }
                    }
                    Text {
                        id: describing

                        Layout.fillWidth: true
                        text: row.description
                        textFormat: Text.PlainText
                        color: Theme.palette.color("textMuted", "#a1a1aa")
                        font.pixelSize: Theme.type.meta.size
                        elide: Text.ElideRight
                    }
                    // Why a thread is listed when its title does not say.
                    Text {
                        objectName: "commandPaletteReason"
                        visible: text.length > 0
                        Layout.maximumWidth: row.width * 0.4
                        text: row.reason
                        textFormat: Text.PlainText
                        color: Theme.palette.color("text", "#e4e4e7")
                        font.pixelSize: Theme.type.meta.size
                        elide: Text.ElideRight
                    }
                    Text {
                        visible: row.current
                        text: qsTr("Current")
                        color: Theme.palette.color("textMuted", "#a1a1aa")
                        font.pixelSize: Theme.type.caption.size
                    }
                    Text {
                        objectName: "commandPaletteShortcut"
                        visible: text.length > 0
                        text: row.shortcut
                        color: Theme.palette.color("textMuted", "#a1a1aa")
                        font.pixelSize: Theme.type.caption.size
                    }
                }

                MouseArea {
                    anchors.fill: parent
                    hoverEnabled: true
                    onClicked: PaletteModel.run(row.index)

                    // What the row's edge cut off (a setup hint) can be read whole.
                    ToolTip.visible: containsMouse && describing.truncated
                    ToolTip.text: row.description
                    ToolTip.delay: 500
                }
            }

            Text {
                id: empty

                anchors.centerIn: parent
                visible: list.count === 0
                // A phone's palette is narrower than some of these.
                width: Math.min(implicitWidth, list.width)
                horizontalAlignment: Text.AlignHCenter
                wrapMode: Text.WordWrap
                text: PaletteModel.emptyText
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.body.size
            }
        }

        // A thread search names the environments it could not reach: under the
        // list, as one that goes or comes back must not move the rows.
        Text {
            id: footer

            objectName: "commandPaletteFooter"
            visible: PaletteModel.mode === "command" && text.length > 0
            onVisibleChanged: Qt.callLater(popup.refit)
            Layout.fillWidth: true
            text: PaletteModel.status
            textFormat: Text.PlainText
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.caption.size
            leftPadding: 8
            elide: Text.ElideRight
        }
    }
}
