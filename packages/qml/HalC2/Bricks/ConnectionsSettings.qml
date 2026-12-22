pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// The Connections settings page, native (ConnectionsController publishes
// `connections`): who may reach this machine (pairing links and paired
// clients), and which machine new threads start on (LoadBalancingGroup).
// A pairing link is for any machine of the cluster that is online, and is
// shown as a QR code when another device can reach its address.
// Other machines join on the Cluster page; MCs outside the cluster are paired
// with here (SavedEnvironmentsGroup).
SettingsPage {
    id: page

    readonly property var model: Shell.state.connections ?? null
    readonly property var access: model ? model.access : null
    readonly property var created: model ? model.created : null
    // The machines a pairing link can be for, the shell's own first, and the
    // one chosen: the first until the user picks another that is still there.
    readonly property var machines: model ? (model.machines ?? []) : []
    property string chosenMachine: ""
    readonly property var machine: machines.find(entry => entry.id === chosenMachine) ?? machines[0] ?? null
    readonly property var notice: model ? model.notice : null
    readonly property bool busy: model !== null && model.busy
    readonly property string busyReason: qsTr("Wait for the last change to finish")
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color danger: Theme.palette.color("errorForeground", "#f87171")
    // What a pairing link may grant (packages/contracts auth scopes); the
    // standard ones start checked.
    readonly property var scopeOptions: [
        { scope: "orchestration:read", title: qsTr("View environment"), standard: true },
        { scope: "orchestration:operate", title: qsTr("Operate tasks"), standard: true },
        { scope: "terminal:operate", title: qsTr("Use terminals"), standard: true },
        { scope: "review:write", title: qsTr("Write reviews"), standard: true },
        { scope: "relay:read", title: qsTr("View relay"), standard: true },
        { scope: "access:read", title: qsTr("View access"), standard: false },
        { scope: "access:write", title: qsTr("Manage access"), standard: false },
        { scope: "relay:write", title: qsTr("Manage relay"), standard: false }
    ]
    property var chosenScopes: scopeOptions.filter(option => option.standard).map(option => option.scope)

    title: qsTr("Connections")

    function scopeTitles(scopes) {
        return scopeOptions.filter(option => scopes.indexOf(option.scope) >= 0).map(option => option.title).join(", ");
    }

    function createLink(tailscale) {
        Shell.dispatch("connections.pairingLink.create", {
            label: linkLabel.text,
            scopes: page.chosenScopes,
            environmentId: page.machine ? page.machine.id : "",
            tailscale: tailscale
        });
        linkLabel.clear();
    }

    function when(iso) {
        return Format.dateTime(iso) || iso;
    }

    component Heading: Label {
        Layout.fillWidth: true
        Layout.topMargin: Theme.space.md
        color: page.foreground
        font.pixelSize: Theme.type.title.size
        font.weight: Font.DemiBold
    }

    component Note: Label {
        Layout.fillWidth: true
        color: page.muted
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    component EntryRow: Item {
        id: row

        required property string label
        required property string detail
        property string action: ""
        property string actionName: ""

        signal activated

        Layout.fillWidth: true
        implicitWidth: line.implicitWidth
        implicitHeight: line.implicitHeight

        RowLayout {
            id: line

            anchors.fill: parent
            spacing: Theme.space.sm

            ColumnLayout {
                Layout.fillWidth: true
                spacing: Theme.space.xxs

                Label {
                    Layout.fillWidth: true
                    text: row.label
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    wrapMode: Text.Wrap
                }

                Label {
                    Layout.fillWidth: true
                    text: row.detail
                    color: page.muted
                    font.pixelSize: Theme.type.meta.size
                    wrapMode: Text.Wrap
                }
            }

            ShellButton {
                visible: row.action.length > 0
                subtle: true
                enabled: !page.busy
                disabledReason: page.busyReason
                text: row.action
                Accessible.name: row.actionName
                onClicked: row.activated()
            }
        }
    }

    ColumnLayout {
        Layout.fillWidth: true
        spacing: Theme.space.sm

        Label {
            objectName: "connectionsNotice"
            Layout.fillWidth: true
            Layout.topMargin: Theme.space.xs
            visible: page.notice !== null
            text: page.notice ? page.notice.text : ""
            color: page.notice && page.notice.kind === "error" ? page.danger : Theme.palette.color("success", "#22c55e")
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        Heading {
            text: qsTr("This machine")
        }

        ConnectionStatusRow {
            Layout.fillWidth: true
        }

        EnvironmentIconPicker {
            Layout.fillWidth: true
            environmentId: Shell.state.sidebar?.localEnvironmentId ?? ""
        }

        EntryRow {
            objectName: "connectionsSecrets"
            visible: Shell.state.secretSettings?.supported ?? false
            label: qsTr("Secrets")
            detail: qsTr("Vaults sensitive settings read from")
            action: qsTr("Open")
            actionName: qsTr("Open the Secrets settings")
            onActivated: Shell.dispatch("settings.navigate", { to: "/settings/secrets" })
        }

        Heading {
            text: qsTr("Other machines")
        }

        EntryRow {
            objectName: "connectionsCluster"
            label: qsTr("Cluster")
            detail: qsTr("Machines that share one sidebar")
            action: qsTr("Open")
            actionName: qsTr("Open the Cluster settings")
            onActivated: Shell.dispatch("cluster.open")
        }

        LoadBalancingGroup {
            Layout.fillWidth: true
            Layout.topMargin: Theme.space.xs
        }

        ServerUpdatesList {
            Layout.fillWidth: true
            Layout.topMargin: Theme.space.xs
        }

        Heading {
            text: qsTr("Paired environments")
        }

        SavedEnvironmentsGroup {
            Layout.fillWidth: true
        }

        Heading {
            text: qsTr("Authorized clients")
        }

        Note {
            visible: page.model !== null && page.model.accessError !== null
            text: page.model && page.model.accessError ? page.model.accessError : ""
            // Lacking administrative access is a state to explain; a failed read is an error.
            color: page.model && page.model.accessNeedsAdmin ? page.muted : page.danger
        }

        Note {
            visible: page.access === null && page.model !== null && page.model.accessError === null
            text: qsTr("Reading…")
        }

        ColumnLayout {
            Layout.fillWidth: true
            visible: page.access !== null
            spacing: Theme.space.sm

            Note {
                text: page.machines.length > 1 ? qsTr("A pairing link lets one more device reach the machine you choose, and the rest of the cluster through it. It works once and expires after five minutes.") : qsTr("A pairing link lets one more device reach this machine. It works once and expires after five minutes.")
            }

            // A phone paired with a laptop stops working when the laptop sleeps:
            // the link can be for a machine that stays on.
            RowLayout {
                Layout.fillWidth: true
                visible: page.machines.length > 1
                spacing: Theme.space.sm

                Label {
                    Layout.fillWidth: true
                    text: qsTr("Pair with")
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    elide: Text.ElideRight
                }

                ShellComboBox {
                    objectName: "connectionsMachine"
                    outline: true
                    implicitWidth: 220
                    model: page.machines.map(entry => entry.label)
                    currentIndex: page.machine ? page.machines.findIndex(entry => entry.id === page.machine.id) : -1
                    Accessible.name: qsTr("Machine the device pairs with: %1").arg(displayText)
                    onActivated: index => page.chosenMachine = page.machines[index].id
                }
            }

            ShellTextField {
                id: linkLabel
                Layout.fillWidth: true
                placeholderText: qsTr("Label, e.g. Phone")
                Accessible.name: qsTr("Label for the paired device")
            }

            Flow {
                Layout.fillWidth: true
                spacing: Theme.space.xs

                Repeater {
                    model: page.scopeOptions

                    delegate: ShellCheckBox {
                        required property var modelData

                        text: modelData.title
                        checked: page.chosenScopes.indexOf(modelData.scope) >= 0
                        palette.windowText: page.foreground
                        onToggled: {
                            const others = page.chosenScopes.filter(scope => scope !== modelData.scope);
                            page.chosenScopes = checked ? others.concat([modelData.scope]) : others;
                        }
                    }
                }
            }

            Flow {
                Layout.fillWidth: true
                spacing: Theme.space.sm

                ShellButton {
                    objectName: "connectionsCreateLink"
                    primary: true
                    enabled: !page.busy
                    disabledReason: page.busyReason
                    text: qsTr("Create pairing link")
                    onClicked: page.createLink(false)
                }

                ShellButton {
                    objectName: "connectionsCreateLinkTailscale"
                    enabled: !page.busy
                    disabledReason: page.busyReason
                    text: qsTr("Create over Tailscale")
                    onClicked: page.createLink(true)
                }
            }

            RowLayout {
                Layout.fillWidth: true
                visible: page.created !== null
                spacing: Theme.space.sm

                ShellTextField {
                    objectName: "connectionsCreatedLink"
                    Layout.fillWidth: true
                    readOnly: true
                    selectByMouse: true
                    text: page.created ? page.created.url : ""
                    // The clipboard refused it: selected, ready to copy by hand.
                    readonly property bool revealed: page.model !== null && page.model.revealed === true
                    onRevealedChanged: if (revealed) {
                        forceActiveFocus();
                        selectAll();
                    }
                }

                ShellButton {
                    text: qsTr("Copy link")
                    onClicked: Shell.dispatch("connections.pairingLink.copy")
                }

                ShellButton {
                    text: qsTr("Copy code")
                    onClicked: Shell.dispatch("connections.pairingLink.copy", {
                        what: "code"
                    })
                }
            }

            // The link as a QR code, beside what to do with it; under it in a
            // window too narrow for both.
            GridLayout {
                Layout.fillWidth: true
                visible: page.created !== null
                columns: page.contentWidth < 480 ? 1 : 2
                columnSpacing: Theme.space.lg
                rowSpacing: Theme.space.sm

                QrCode {
                    objectName: "connectionsQr"
                    visible: page.created !== null && !!page.created.qr
                    modules: visible ? page.created.qr.modules : 0
                    path: visible ? page.created.qr.path : ""
                    Layout.alignment: Qt.AlignTop
                    availableWidth: page.contentWidth
                    Accessible.name: qsTr("QR code of the pairing link")
                }

                Item {
                    Layout.fillWidth: true
                    Layout.alignment: Qt.AlignTop
                    implicitWidth: notes.implicitWidth
                    implicitHeight: notes.implicitHeight

                    ColumnLayout {
                        id: notes

                        width: parent.width
                        spacing: Theme.space.sm

                        Note {
                            objectName: "connectionsQrHint"
                            visible: page.created !== null && !!page.created.qr
                            text: page.created ? qsTr("Scan this with the HAL-C2 app on a phone, or with the phone's camera. Pairs with: %1.").arg(page.created.machine) : ""
                        }

                        // No QR code for an address no other device can open.
                        Note {
                            objectName: "connectionsLocalOnly"
                            visible: page.created !== null && page.created.localOnly === true
                            text: page.created ? qsTr("No QR code: a phone cannot open this link. Pairs with: %1, whose MC listens only on its own loopback address. Create the link over Tailscale instead, or start that MC with HAL_C2_MC_HOST set to its LAN or tailnet address.").arg(page.created.machine) : ""
                            color: page.danger
                        }

                        // A link on another machine is not in the list below.
                        ShellButton {
                            objectName: "connectionsRevokeCreated"
                            visible: page.created !== null && page.created.elsewhere === true
                            subtle: true
                            enabled: !page.busy
                            disabledReason: page.busyReason
                            text: qsTr("Revoke this link")
                            Accessible.name: page.created ? qsTr("Revoke the pairing link on %1").arg(page.created.machine) : ""
                            onClicked: Shell.dispatch("connections.pairingLink.revoke", {
                                id: page.created.id
                            })
                        }
                    }
                }
            }

            Repeater {
                model: page.access ? page.access.pairingLinks : []

                delegate: EntryRow {
                    required property var modelData

                    label: modelData.label ?? qsTr("Pairing link")
                    detail: qsTr("%1 · expires %2").arg(page.scopeTitles(modelData.scopes ?? [])).arg(page.when(modelData.expiresAt))
                    action: qsTr("Revoke")
                    actionName: qsTr("Revoke the pairing link %1").arg(label)
                    onActivated: Shell.dispatch("connections.pairingLink.revoke", {
                        id: modelData.id
                    })
                }
            }

            Repeater {
                model: page.access ? page.access.clients : []

                delegate: EntryRow {
                    required property var modelData

                    label: modelData.client ? (modelData.client.label ?? modelData.client.deviceType) : modelData.sessionId
                    detail: modelData.current ? qsTr("this device") : modelData.connected ? qsTr("connected") : modelData.lastConnectedAt ? qsTr("last seen %1").arg(page.when(modelData.lastConnectedAt)) : qsTr("not connected")
                    action: modelData.current ? "" : qsTr("Revoke")
                    actionName: qsTr("Revoke %1").arg(label)
                    onActivated: Shell.dispatch("connections.client.revoke", {
                        sessionId: modelData.sessionId
                    })
                }
            }

            Note {
                visible: page.access !== null && page.access.pairingLinks.length === 0 && page.access.clients.length === 0
                text: qsTr("No pairing links or client sessions.")
            }

            ShellButton {
                visible: page.access !== null && page.access.clients.some(client => !client.current)
                enabled: !page.busy
                disabledReason: page.busyReason
                text: qsTr("Revoke every other client")
                onClicked: Shell.dispatch("connections.clients.revokeOthers")
            }
        }
    }
}
