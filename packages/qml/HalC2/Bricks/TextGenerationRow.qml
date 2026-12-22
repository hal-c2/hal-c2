import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings → General's text generation model (TextGenerationController's
// `textGeneration`): the model that writes thread titles and other generated
// text on the selected environments, or why none can be chosen.
GridLayout {
    id: row

    required property var spec
    readonly property var model: Shell.state.textGeneration ?? null
    readonly property var models: model?.models ?? []
    readonly property string unavailable: model?.unavailable ?? ""

    objectName: "settingsRow:" + spec.id
    Layout.fillWidth: true
    columns: Pages.stacks(width, chosen.implicitWidth, Theme.type.body.size) ? 1 : 2
    columnSpacing: Theme.space.md
    rowSpacing: Theme.space.xs

    ColumnLayout {
        Layout.fillWidth: true
        spacing: Theme.space.xxs

        RowLayout {
            Layout.fillWidth: true
            spacing: Theme.space.xs

            Label {
                Layout.fillWidth: true
                Layout.maximumWidth: Math.ceil(implicitWidth)
                text: row.spec.title
                color: Theme.palette.color("ink", "#e4e4e7")
                font.pixelSize: Theme.type.body.size
                font.weight: Font.Medium
                wrapMode: Text.Wrap
            }

            ShellButton {
                objectName: "reset"
                visible: row.model?.resettable ?? false
                subtle: true
                iconName: "undo-2"
                iconSize: 12
                implicitWidth: 20
                implicitHeight: 20
                Accessible.name: qsTr("Reset text generation model to default")
                onClicked: Shell.dispatch("textGeneration.reset")
            }

            Item { Layout.fillWidth: true }
        }

        Label {
            Layout.fillWidth: true
            text: row.spec.description
            color: Theme.palette.color("inkTertiary", "#a1a1aa")
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }
    }

    Label {
        objectName: "unavailable"
        visible: row.unavailable.length > 0
        Layout.maximumWidth: row.columns === 1 ? row.width : row.width / 2
        wrapMode: Text.Wrap
        text: row.unavailable
        color: Theme.palette.color("inkTertiary", "#a1a1aa")
        font.pixelSize: Theme.type.meta.size
    }

    ShellComboBox {
        id: chosen
        objectName: "control"
        visible: row.unavailable.length === 0
        enabled: Shell.state.settingsScope?.editable ?? false
        outline: true
        implicitWidth: 220
        model: row.models
        textRole: "label"
        currentIndex: row.models.findIndex(model => model.key === (row.model?.value ?? ""))
        displayText: row.model?.label ?? ""
        Accessible.name: row.spec.title
        onActivated: index => Shell.dispatch("textGeneration.choose", { key: row.models[index].key })
    }
}
