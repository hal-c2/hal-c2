pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// A provider instance's models as this device's model picker offers them, on
// the Providers settings section: hiding one, showing it again, and moving it
// up or down (`providerSettings.modelHidden`, `.modelMove`), with what each
// can do, how many there are and a filter (`.filterModels`).
Item {
    id: list

    required property var provider

    function act(action, extra) {
        Shell.dispatch("providerSettings." + action, Object.assign({ instanceId: list.provider.instanceId }, extra));
    }

    objectName: "modelList"
    visible: (provider.modelCount ?? (provider.models ?? []).length) > 0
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
                visible: (list.provider.modelCount ?? 0) > 6
                implicitWidth: 160
                placeholderText: qsTr("Filter models")
                text: list.provider.modelFilter ?? ""
                Accessible.name: qsTr("Filter %1 models").arg(list.provider.name ?? "")
                onTextEdited: list.act("filterModels", { query: text })
            }
        }

        Repeater {
            model: list.provider.models ?? []

            delegate: RowLayout {
                id: row

                required property var modelData
                required property int index

                Layout.fillWidth: true
                spacing: 4

                Label {
                    Layout.fillWidth: true
                    // Its name, a star when it is a favourite, and what it can do.
                    text: (row.modelData.favorite ? "★ " : "") + (row.modelData.name.length > 0 ? row.modelData.name : row.modelData.slug) + ((row.modelData.labels ?? []).length > 0 ? " · " + row.modelData.labels.join(" · ") : "")
                    color: Theme.palette.color(row.modelData.hidden ? "textMuted" : "text", row.modelData.hidden ? "#a1a1aa" : "#e4e4e7")
                    font.pixelSize: Theme.type.body.size
                    font.strikeout: row.modelData.hidden === true
                    elide: Text.ElideRight
                }

                ShellButton {
                    subtle: true
                    iconName: "chevron-up"
                    enabled: row.index > 0
                    Accessible.name: qsTr("Move %1 up").arg(row.modelData.name)
                    onClicked: list.act("modelMove", { slug: row.modelData.slug, by: -1 })
                }

                ShellButton {
                    subtle: true
                    iconName: "chevron-down"
                    enabled: row.index < list.provider.models.length - 1
                    Accessible.name: qsTr("Move %1 down").arg(row.modelData.name)
                    onClicked: list.act("modelMove", { slug: row.modelData.slug, by: 1 })
                }

                ShellButton {
                    objectName: "modelHidden-" + row.modelData.slug
                    subtle: true
                    text: row.modelData.hidden ? qsTr("Show") : qsTr("Hide")
                    Accessible.name: row.modelData.hidden ? qsTr("Show %1 in the picker").arg(row.modelData.name) : qsTr("Hide %1 from the picker").arg(row.modelData.name)
                    onClicked: list.act("modelHidden", { slug: row.modelData.slug, hidden: !row.modelData.hidden })
                }
            }
        }
    }
}
