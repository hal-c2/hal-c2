import QtQuick
import QtQuick.Controls.Material
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// The shell's menus (`menu`, MenuController: a thread's, a draft's, the
// projects a draft can move to) in the phone layout: a sheet from the bottom
// edge with rows a finger wide, in place of the popup at the pointer. One
// level of children reads as a headed group, as it does there. The choice
// goes back as `menu.select`, and closing the sheet any other way chooses
// nothing.
Popup {
    id: sheet

    readonly property var request: Shell.state.menu ?? null
    readonly property var rows: {
        const out = [];
        for (const item of request !== null ? request.items : []) {
            const children = item.children ?? [];
            out.push(Object.assign({}, item, { header: children.length > 0 }));
            for (const child of children)
                out.push(Object.assign({}, child, { header: false, enabled: item.enabled !== false && child.enabled !== false }));
        }
        return out;
    }
    property string shownRequestId: ""
    property bool chosen: false

    function choose(id) {
        if (request !== null)
            Shell.dispatch("menu.select", { requestId: request.requestId, id: id });
    }

    onRequestChanged: {
        if (request === null) {
            close();
        } else if (request.requestId !== shownRequestId) {
            shownRequestId = request.requestId;
            chosen = false;
            open();
        }
    }
    // Dismissed without a choice: answers only for the request it showed. A
    // request that arrives while the sheet is on its way out reopens it, which
    // cancels the way out, so no late `closed` answers for the new one.
    onClosed: {
        if (!chosen && request !== null && request.requestId === shownRequestId)
            choose(null);
    }

    objectName: "mobileMenu"
    modal: true
    focus: true
    x: (parent.width - width) / 2
    y: parent.height - height
    width: Math.min(parent.width, 520)
    height: Math.min(implicitHeight, parent.height - 24)
    padding: 0
    topPadding: 8
    bottomPadding: 8

    background: MobileSurface {}
    Overlay.modal: Rectangle {
        color: Qt.rgba(0, 0, 0, 0.5)
    }

    contentItem: ListView {
        implicitHeight: contentHeight
        clip: true
        focus: true
        // Escape closes a popup by itself; the system's back does not.
        Keys.onBackPressed: event => {
            event.accepted = true;
            sheet.close();
        }
        boundsBehavior: Flickable.StopAtBounds
        model: sheet.rows

        delegate: ItemDelegate {
            id: row

            required property var modelData
            readonly property bool usable: modelData.header !== true && modelData.enabled !== false && modelData.disabled !== true
            readonly property color tint: Theme.palette.color(modelData.destructive === true ? "error" : modelData.header === true ? "textMuted" : "text", "#e4e4e7")

            objectName: "mobileMenuItem:" + modelData.id
            width: ListView.view.width
            height: Math.max(modelData.header === true ? 36 : (modelData.subtitle ?? "").length > 0 ? 60 : 48, words.implicitHeight + 12)
            enabled: usable
            Accessible.name: modelData.label
            onClicked: {
                sheet.chosen = true;
                sheet.choose(modelData.id);
            }

            contentItem: RowLayout {
                spacing: 16

                ShellIcon {
                    visible: !row.modelData.header
                    name: row.modelData.icon ?? ""
                    size: 18
                    color: Qt.alpha(row.tint, row.usable ? 0.8 : 0.4)
                }

                ColumnLayout {
                    id: words

                    Layout.fillWidth: true
                    spacing: 0

                    Label {
                        Layout.fillWidth: true
                        text: row.modelData.label
                        elide: Text.ElideRight
                        color: Qt.alpha(row.tint, row.usable || row.modelData.header === true ? 1 : 0.5)
                        font.pixelSize: Math.round((row.modelData.header === true ? 13 : 15) * Theme.fontScale)
                        font.weight: row.modelData.header === true ? Font.DemiBold : Font.Normal
                    }

                    Label {
                        Layout.fillWidth: true
                        visible: text.length > 0
                        text: row.modelData.subtitle ?? ""
                        elide: Text.ElideMiddle
                        color: Theme.palette.color("textMuted", "#a1a1aa")
                        font.pixelSize: Math.round(12 * Theme.fontScale)
                    }
                }

                ShellIcon {
                    visible: row.modelData.checked === true
                    name: "check"
                    size: 18
                    color: row.tint
                }
            }
        }
    }
}
