pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/nodeGraph.js" as Graph

// The add menu (Shift A in the node editor): every node type flow.nodeTypes
// lists, by category, narrowed as the user types. Enter adds the highlighted
// one; Up and Down move through them.
ShellPopover {
    id: menu

    property var nodeTypes: []
    property string query: ""
    readonly property var matches: Graph.searchTypes(nodeTypes, query)
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")

    signal picked(string type)

    function categoryLabel(id) {
        switch (id) {
        case "trigger":
            return qsTr("Triggers");
        case "read":
            return qsTr("Read");
        case "transform":
            return qsTr("Transform");
        case "ai":
            return qsTr("AI");
        case "human":
            return qsTr("Human");
        case "effect":
            return qsTr("Effects");
        case "control":
            return qsTr("Control");
        default:
            return id;
        }
    }

    function choose(index) {
        const spec = matches[index];
        if (!spec)
            return;
        close();
        picked(spec.type);
    }

    objectName: "nodeAddMenu"
    width: 300
    height: Math.min(420, search.implicitHeight + list.contentHeight + Theme.space.sm * 3)
    focus: true
    modal: false
    closePolicy: Popup.CloseOnEscape | Popup.CloseOnPressOutside

    onOpened: {
        query = "";
        search.text = "";
        list.currentIndex = 0;
        search.forceActiveFocus();
    }

    contentItem: ColumnLayout {
        spacing: Theme.space.sm

        ShellTextField {
            id: search

            objectName: "nodeAddSearch"
            Layout.fillWidth: true
            placeholderText: qsTr("Search nodes")
            Accessible.name: qsTr("Search nodes")
            onTextEdited: {
                menu.query = text;
                list.currentIndex = 0;
            }
            Keys.onUpPressed: list.currentIndex = Math.max(0, list.currentIndex - 1)
            Keys.onDownPressed: list.currentIndex = Math.min(list.count - 1, list.currentIndex + 1)
            Keys.onReturnPressed: menu.choose(list.currentIndex)
            Keys.onEnterPressed: menu.choose(list.currentIndex)
        }

        ListView {
            id: list

            Layout.fillWidth: true
            Layout.fillHeight: true
            clip: true
            model: menu.matches
            boundsBehavior: Flickable.StopAtBounds
            section.property: "category"
            section.delegate: Label {
                required property string section

                width: ListView.view.width
                topPadding: Theme.space.xs
                bottomPadding: 2
                leftPadding: Theme.space.xs
                text: menu.categoryLabel(section)
                elide: Text.ElideRight
                color: menu.muted
                font.pixelSize: Theme.type.caption.size
                font.weight: Font.DemiBold
            }

            delegate: ItemDelegate {
                id: row

                required property var modelData
                required property int index

                objectName: "nodeAddType:" + modelData.label
                width: ListView.view.width
                highlighted: ListView.isCurrentItem
                padding: Theme.space.xs
                Accessible.name: modelData.label
                onClicked: menu.choose(index)

                background: Rectangle {
                    radius: 4
                    color: row.highlighted || row.hovered ? Theme.palette.color("accentSurface", "#27272a") : "transparent"
                }

                contentItem: Item {
                    implicitWidth: delegateCol.implicitWidth
                    implicitHeight: delegateCol.implicitHeight

                    ColumnLayout {
                        id: delegateCol

                        width: parent.width
                        spacing: 0

                        Label {
                            Layout.fillWidth: true
                            text: row.modelData.label
                            color: menu.foreground
                            elide: Text.ElideRight
                            font.pixelSize: Theme.type.body.size
                        }

                        Label {
                            Layout.fillWidth: true
                            visible: text.length > 0
                            text: row.modelData.description
                            color: menu.muted
                            elide: Text.ElideRight
                            font.pixelSize: Theme.type.caption.size
                        }
                    }
                }
            }

            Label {
                anchors.centerIn: parent
                visible: list.count === 0
                text: menu.nodeTypes.length === 0 ? qsTr("No node types yet") : qsTr("Nothing matches")
                color: menu.muted
                font.pixelSize: Theme.type.meta.size
            }
        }
    }
}
