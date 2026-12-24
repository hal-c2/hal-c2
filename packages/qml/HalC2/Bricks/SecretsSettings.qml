pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings → Connections → Secrets: the vaults (1Password first) a sensitive
// provider setting can read its value from instead of holding one, as
// SecretSettings publishes them (features/settings/connections.feature,
// Rule: Secret providers). An account shows once clicked; a session that may
// not change the environment's settings sees the list without a way to add,
// edit or remove one.
SettingsPage {
    id: secrets

    readonly property var model: Shell.state.secretSettings ?? null
    readonly property var providers: model?.providers ?? []
    readonly property bool canManage: model?.canManage ?? false
    readonly property bool busy: model?.busy ?? false
    readonly property string busyReason: qsTr("Wait for the last change to finish")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color errorColor: Theme.palette.color("errorForeground", "#ef4444")
    // The provider being edited, "" while adding; null while the form is shut.
    property var editing: null

    function openForm(provider) {
        editing = provider ? provider.id : "";
        formLabel.text = provider ? provider.label : "";
        formAccount.text = provider ? provider.account : "";
        formLabel.forceActiveFocus();
    }

    function save() {
        const label = formLabel.text.trim();
        const account = formAccount.text.trim();
        if (label.length === 0 || account.length === 0)
            return;
        if (editing === "")
            Shell.dispatch("secretSettings.add", { kind: formKind.currentValue ?? "one_password", label: label, account: account });
        else
            Shell.dispatch("secretSettings.edit", { id: editing, label: label, account: account });
        editing = null;
    }

    objectName: "secretsSettings"
    title: qsTr("Secrets")

    Label {
        Layout.fillWidth: true
        text: qsTr("Provider settings marked sensitive can read their value from a secret provider instead of keeping it on this environment.")
        color: secrets.muted
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    Label {
        objectName: "secretsUnsupported"
        Layout.fillWidth: true
        visible: secrets.model !== null && !secrets.model.supported
        text: qsTr("This environment does not keep secret providers. Update HAL-C2 on it to set them up.")
        color: Theme.palette.color("warningForeground", "#fbbf24")
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    Label {
        objectName: "secretsReadOnly"
        Layout.fillWidth: true
        visible: text.length > 0
        text: secrets.model?.manageReason ?? ""
        color: secrets.muted
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    Label {
        objectName: "secretsEmpty"
        Layout.fillWidth: true
        visible: (secrets.model?.ready ?? false) && secrets.providers.length === 0
        text: qsTr("No secret providers yet.")
        color: secrets.muted
        font.pixelSize: Theme.type.meta.size
    }

    Repeater {
        model: secrets.providers

        delegate: GridLayout {
            id: row

            required property var modelData

            objectName: "secretProvider_" + modelData.id
            Layout.fillWidth: true
            columns: Pages.stacks(width, controls.lineWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.sm
            rowSpacing: Theme.space.xs

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                Label {
                    objectName: "secretProviderLabel_" + row.modelData.id
                    Layout.fillWidth: true
                    text: row.modelData.label
                    color: secrets.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    wrapMode: Text.Wrap
                }

                Label {
                    Layout.fillWidth: true
                    text: row.modelData.kindLabel
                    color: secrets.muted
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            SettingsControls {
                id: controls

                Layout.fillWidth: row.columns === 1
                Layout.preferredWidth: lineWidth

                // The account, shown once clicked and hidden again by another click.
                ShellButton {
                    objectName: "secretAccount_" + row.modelData.id
                    width: Math.min(implicitWidth, row.width)
                    subtle: true
                    iconName: "eye"
                    text: row.modelData.revealed ? row.modelData.account : qsTr("Show account")
                    Accessible.name: row.modelData.revealed ? qsTr("Hide the account of %1").arg(row.modelData.label) : qsTr("Show the account of %1").arg(row.modelData.label)
                    onClicked: Shell.dispatch("secretSettings.reveal", { id: row.modelData.id })
                }

                ShellButton {
                    objectName: "editSecretProvider_" + row.modelData.id
                    visible: secrets.canManage
                    enabled: !secrets.busy
                    disabledReason: secrets.busyReason
                    subtle: true
                    text: qsTr("Edit")
                    Accessible.name: qsTr("Edit %1").arg(row.modelData.label)
                    onClicked: secrets.openForm(row.modelData)
                }

                ShellButton {
                    objectName: "removeSecretProvider_" + row.modelData.id
                    visible: secrets.canManage
                    enabled: !secrets.busy
                    disabledReason: secrets.busyReason
                    subtle: true
                    iconName: "trash"
                    Accessible.name: qsTr("Remove %1").arg(row.modelData.label)
                    onClicked: Shell.dispatch("secretSettings.remove", { id: row.modelData.id })
                }
            }
        }
    }

    ShellButton {
        objectName: "addSecretProvider"
        visible: secrets.canManage && secrets.editing === null && (secrets.model?.supported ?? false)
        enabled: (secrets.model?.ready ?? false) && !secrets.busy
        disabledReason: secrets.busy ? secrets.busyReason : qsTr("Still reading the secret providers")
        iconName: "plus"
        text: qsTr("Add secret provider")
        onClicked: secrets.openForm(null)
    }

    // Adding one, or editing the one named by `editing`.
    GridLayout {
        objectName: "secretProviderForm"
        Layout.fillWidth: true
        visible: secrets.canManage && secrets.editing !== null
        columns: 2
        columnSpacing: Theme.space.sm
        rowSpacing: Theme.space.xs

        Label {
            text: qsTr("Kind")
            color: secrets.foreground
            font.pixelSize: Theme.type.meta.size
        }

        ShellComboBox {
            id: formKind

            objectName: "secretProviderKind"
            enabled: secrets.editing === ""
            outline: true
            model: secrets.model?.kinds ?? []
            textRole: "label"
            valueRole: "kind"
            Accessible.name: qsTr("Secret provider kind")
        }

        Label {
            text: qsTr("Name")
            color: secrets.foreground
            font.pixelSize: Theme.type.meta.size
        }

        ShellTextField {
            id: formLabel

            objectName: "secretProviderName"
            Layout.fillWidth: true
            placeholderText: qsTr("Work")
            Accessible.name: qsTr("Secret provider name")
            onAccepted: secrets.save()
        }

        Label {
            text: qsTr("Account")
            color: secrets.foreground
            font.pixelSize: Theme.type.meta.size
        }

        ShellTextField {
            id: formAccount

            objectName: "secretProviderAccount"
            Layout.fillWidth: true
            placeholderText: "my.1password.com"
            Accessible.name: qsTr("1Password account")
            onAccepted: secrets.save()
        }

        Item {
            implicitWidth: 1
        }

        RowLayout {
            spacing: Theme.space.sm

            ShellButton {
                objectName: "saveSecretProvider"
                primary: true
                enabled: formLabel.text.trim().length > 0 && formAccount.text.trim().length > 0
                disabledReason: qsTr("Fill in the name and the account first")
                text: secrets.editing === "" ? qsTr("Add") : qsTr("Save")
                onClicked: secrets.save()
            }

            ShellButton {
                objectName: "cancelSecretProvider"
                text: qsTr("Cancel")
                onClicked: secrets.editing = null
            }
        }
    }

    Label {
        objectName: "secretsError"
        Layout.fillWidth: true
        visible: text.length > 0
        text: secrets.model?.error ?? ""
        color: secrets.errorColor
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }
}
