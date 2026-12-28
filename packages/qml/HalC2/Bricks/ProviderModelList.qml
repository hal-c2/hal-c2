pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// A provider instance's models as this device's model picker offers them, on
// the Providers settings section: hiding one, showing it again, and moving it
// up or down (`providerSettings.modelHidden`, `.modelMove`), with what each
// can do, how many there are and a filter (`.filterModels`). `.modelsHidden`
// hides or shows every model the provider brings; custom ones always show.
Item {
    id: list

    required property var provider
    readonly property string addedModel: provider.addedModel ?? ""
    // The added model `added` was last raised for.
    property string raised: ""

    // The custom model the user just added is listed, for the page to show.
    signal added(Item row)

    onAddedModelChanged: if (addedModel !== raised) raised = ""

    function act(action, extra) {
        Shell.dispatch("providerSettings." + action, Object.assign({ instanceId: list.provider.instanceId }, extra));
    }

    objectName: "modelList"
    implicitWidth: content.implicitWidth
    implicitHeight: content.implicitHeight

    ColumnLayout {
        id: content

        width: parent.width
        spacing: 2

        Label {
            Layout.fillWidth: true
            text: qsTr("Models in the picker on this device")
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
        }

        // How many there are, and a filter once the list is long.
        RowLayout {
            Layout.fillWidth: true
            visible: (list.provider.modelSummary ?? "").length > 0
            spacing: 8

            Label {
                objectName: "modelSummary"
                Layout.fillWidth: true
                text: list.provider.modelSummary ?? ""
                wrapMode: Text.Wrap
                color: Theme.palette.color("textMuted", "#a1a1aa")
                font.pixelSize: Theme.type.meta.size
            }

            ShellTextField {
                objectName: "modelFilter"
                visible: (list.provider.modelCount ?? 0) > 8
                implicitWidth: 160
                placeholderText: qsTr("Filter models")
                text: list.provider.modelFilter ?? ""
                Accessible.name: qsTr("Filter %1 models").arg(list.provider.name ?? "")
                onTextEdited: list.act("filterModels", { query: text })
            }
        }

        RowLayout {
            visible: list.provider.canHideModels === true || list.provider.canShowModels === true
            spacing: 4

            ShellButton {
                objectName: "hideModels"
                visible: list.provider.canHideModels === true
                subtle: true
                text: qsTr("Disable all")
                Accessible.name: qsTr("Disable all of %1's own models").arg(list.provider.name ?? "")
                onClicked: list.act("modelsHidden", { hidden: true })
            }

            ShellButton {
                objectName: "showModels"
                visible: list.provider.canShowModels === true
                subtle: true
                text: qsTr("Enable all")
                Accessible.name: qsTr("Enable all of %1's own models").arg(list.provider.name ?? "")
                onClicked: list.act("modelsHidden", { hidden: false })
            }
        }

        Label {
            objectName: "modelsEmpty"
            Layout.fillWidth: true
            visible: (list.provider.models ?? []).length === 0
            text: list.provider.modelsEmpty ?? ""
            wrapMode: Text.Wrap
            color: Theme.palette.color("textMuted", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
        }

        Repeater {
            model: list.provider.models ?? []

            delegate: RowLayout {
                id: row

                required property var modelData
                required property int index

                Component.onCompleted: {
                    if (list.addedModel === modelData.slug && list.addedModel !== list.raised) {
                        list.raised = list.addedModel;
                        list.added(row);
                    }
                }

                objectName: "modelRow-" + modelData.slug
                Layout.fillWidth: true
                spacing: 4

                Label {
                    Layout.fillWidth: true
                    // Its name, a star when it is a favourite, and what it can do.
                    objectName: "modelTitle"
                    text: (row.modelData.favorite ? "★ " : "") + (row.modelData.name.length > 0 ? row.modelData.name : row.modelData.slug) + ((row.modelData.labels ?? []).length > 0 ? " · " + row.modelData.labels.join(" · ") : "")
                    color: Theme.palette.color(row.modelData.hidden ? "textMuted" : "text", row.modelData.hidden ? "#a1a1aa" : "#e4e4e7")
                    font.pixelSize: Theme.type.body.size
                    font.strikeout: row.modelData.hidden === true
                    elide: Text.ElideRight
                }

                ShellButton {
                    subtle: true
                    iconName: "chevron-up"
                    objectName: "modelUp"
                    enabled: row.modelData.first !== true
                    Accessible.name: qsTr("Move %1 up").arg(row.modelData.name)
                    onClicked: list.act("modelMove", { slug: row.modelData.slug, by: -1 })
                }

                ShellButton {
                    subtle: true
                    iconName: "chevron-down"
                    objectName: "modelDown"
                    enabled: row.modelData.last !== true
                    Accessible.name: qsTr("Move %1 down").arg(row.modelData.name)
                    onClicked: list.act("modelMove", { slug: row.modelData.slug, by: 1 })
                }

                // A disabled switch gets no hover, so the reason sits around it.
                Item {
                    id: reasoned

                    readonly property string reason: row.modelData.custom === true ? qsTr("Custom models are always shown in the picker.") : ""

                    objectName: "modelSwitch"
                    ToolTip.visible: hovered.hovered && reason.length > 0
                    ToolTip.text: reason
                    implicitWidth: offered.implicitWidth
                    implicitHeight: offered.implicitHeight

                    HoverHandler {
                        id: hovered
                    }

                    ShellSwitch {
                        id: offered

                        objectName: "modelHidden-" + row.modelData.slug
                        enabled: row.modelData.custom !== true
                        checked: row.modelData.hidden !== true
                        Accessible.name: qsTr("Show %1 in the picker").arg(row.modelData.name)
                        Accessible.description: reasoned.reason
                        onToggled: list.act("modelHidden", { slug: row.modelData.slug, hidden: !checked })
                    }
                }
            }
        }
    }
}
