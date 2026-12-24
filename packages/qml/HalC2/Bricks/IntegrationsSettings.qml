pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import "js/settingsPages.js" as Pages

// Settings → Integrations, natively (DeviceSettingsController's
// `deviceSettings`): the device hub and agent device access on the selected
// environments, and one environment's device status. Then the environment's
// Slack connection (SlackSettingsController's `slackSettings`), which its
// plugins post and listen through, and its AWS connections (`awsSettings`),
// which flow nodes read billing data with. A client without `awsSettings`
// leaves the AWS section out. Last, where importing cookies into a browser
// profile lives now: profiles are HAL-C2's own, but importing is the Browser
// import plugin's, so the row leads to its page while it runs and to turning
// it on while it does not — never a hidden feature, and nothing to scan for
// until the user chooses it.
SettingsPage {
    id: page

    readonly property var settings: Shell.state.deviceSettings ?? null
    readonly property var slack: Shell.state.slackSettings ?? null
    readonly property bool slackIdle: (slack?.pending ?? "") === ""
    readonly property var aws: Shell.state.awsSettings ?? null
    readonly property bool awsIdle: (aws?.pending ?? "") === ""
    readonly property bool awsEditable: awsIdle && (aws?.editable ?? false)
    // Why a connection's button is off: its section cannot be changed, waits
    // on the last change, or lacks what `missing` asks for.
    function blocked(settings, missing) {
        if (!(settings?.editable ?? false)) return qsTr("The environment is not connected, or does not let this device change it");
        return (settings?.pending ?? "") !== "" ? qsTr("Wait for the last change to finish") : missing;
    }
    readonly property bool idle: (settings?.pending ?? "") === ""
    // The Browser import plugin's page while it runs somewhere, and the
    // plugin itself where it is installed but off.
    readonly property var importPage: (Shell.state.mcPlugins?.pages ?? []).find(each => each.pluginId === "browser-import") ?? null
    readonly property var importPlugin: {
        for (const environment of Shell.state.mcPlugins?.environments ?? []) {
            const plugin = (environment.plugins ?? []).find(each => each.id === "browser-import");
            if (plugin)
                return plugin;
        }
        return null;
    }
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color warning: Theme.palette.color("warningForeground", "#fbbf24")
    readonly property color danger: Theme.palette.color("errorForeground", "#ef4444")

    function send(name, payload) {
        Shell.dispatch("deviceSettings." + name, payload ?? {});
    }

    objectName: "integrationsSettings"
    title: qsTr("Integrations")

    component Caption: Label {
        Layout.fillWidth: true
        color: Theme.palette.color("inkTertiary", "#a1a1aa")
        font.pixelSize: Theme.type.meta.size
        wrapMode: Text.Wrap
    }

    // The hub or agent access: its switch, the tool's version, and an update
    // when one is offered. An inline component cannot see `page`: it is
    // handed the page's settings and colours.
    component Toggle: Item {
        id: toggle

        property string tool
        property string title
        property string description
        required property var settings
        required property color foreground
        required property color muted
        required property color warning
        required property color danger
        readonly property bool idle: (settings?.pending ?? "") === ""
        readonly property var entry: settings?.[tool] ?? null

        function send(name, payload) {
            Shell.dispatch("deviceSettings." + name, payload ?? {});
        }

        objectName: tool
        Layout.fillWidth: true
        implicitWidth: toggleCol.implicitWidth
        implicitHeight: toggleCol.implicitHeight

        ColumnLayout {
            id: toggleCol

            width: parent.width
            spacing: Theme.space.xs

            GridLayout {
                Layout.fillWidth: true
                columns: Pages.stacks(toggle.width, toggleControls.implicitWidth, Theme.type.body.size) ? 1 : 2
                columnSpacing: Theme.space.md
                rowSpacing: Theme.space.xs

                Item {
                    Layout.fillWidth: true
                    implicitWidth: toggleTextCol.implicitWidth
                    implicitHeight: toggleTextCol.implicitHeight

                    ColumnLayout {
                        id: toggleTextCol

                        width: parent.width
                        spacing: Theme.space.xxs

                        Label {
                            Layout.fillWidth: true
                            text: toggle.title
                            color: toggle.foreground
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.Medium
                            wrapMode: Text.Wrap
                        }

                        Label {
                            objectName: "mixed"
                            visible: toggle.entry?.mixed ?? false
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                            text: qsTr("Mixed across selected machines")
                            color: toggle.warning
                            font.pixelSize: Theme.type.meta.size
                        }

                        Caption {
                            text: toggle.description
                        }
                    }
                }

                RowLayout {
                    id: toggleControls
                    spacing: Theme.space.md

                    Label {
                        objectName: "version"
                        text: toggle.entry?.version ?? ""
                        color: toggle.muted
                        font.pixelSize: Theme.type.meta.size
                        font.family: "monospace"
                    }

                    Label {
                        objectName: "status"
                        visible: text.length > 0
                        text: toggle.entry?.status ?? ""
                        color: toggle.muted
                        font.pixelSize: Theme.type.meta.size
                    }

                    ShellSwitch {
                        objectName: "control"
                        enabled: toggle.entry?.enabled ?? false
                        checked: toggle.entry?.on ?? false
                        Accessible.name: toggle.title
                        onToggled: toggle.send(toggle.tool, { enabled: checked })
                    }
                }
            }

            SettingsControls {
                Layout.fillWidth: true
                // From the state, not the buttons' `visible`: theirs follows
                // this row's, so a row once hidden would stay hidden.
                visible: (toggle.entry?.update ?? "") !== "" || (toggle.settings?.canCheck ?? false)

                ShellButton {
                    id: update
                    objectName: "update"
                    visible: (toggle.entry?.update ?? "") !== ""
                    enabled: toggle.idle && !(toggle.settings?.busy ?? false)
                    text: toggle.settings?.pending === "update-" + toggle.tool ? qsTr("Updating…") : (toggle.entry?.update ?? "")
                    onClicked: toggle.send("update", { tool: toggle.tool })
                }

                ShellButton {
                    id: check
                    objectName: "check"
                    visible: toggle.settings?.canCheck ?? false
                    enabled: toggle.idle && !(toggle.settings?.busy ?? false)
                    subtle: true
                    text: toggle.settings?.pending === "check" ? qsTr("Checking…") : qsTr("Check versions")
                    onClicked: toggle.send("check")
                }
            }

            Label {
                objectName: "updateError"
                visible: toggle.settings?.updateError?.tool === toggle.tool
                Layout.fillWidth: true
                text: toggle.settings?.updateError?.message ?? ""
                color: toggle.danger
                font.pixelSize: Theme.type.meta.size
                wrapMode: Text.Wrap
            }
        }
    }

    SettingsScopeSentence {}

    SettingsHeading {
        text: qsTr("Devices")
    }

    Toggle {
        settings: page.settings
        foreground: page.foreground
        muted: page.muted
        warning: page.warning
        danger: page.danger
        tool: "hub"
        title: qsTr("Device hub")
        description: qsTr("Enable this environment to open simulators and emulators, whether they run here or on a remote device host.")
    }

    ColumnLayout {
        objectName: "platforms"
        visible: (page.settings?.platforms ?? []).length > 0
        Layout.fillWidth: true
        spacing: Theme.space.sm

        RowLayout {
            Layout.fillWidth: true

            Caption {
                objectName: "statusNote"
                visible: text.length > 0
                text: page.settings?.statusNote ?? ""
            }

            Item {
                Layout.fillWidth: true
            }

            ShellButton {
                objectName: "refresh"
                subtle: true
                enabled: page.idle && (page.settings?.hub?.on ?? false) && !(page.settings?.busy ?? false)
                text: page.settings?.pending === "check" ? qsTr("Checking…") : qsTr("Refresh")
                onClicked: page.send("refresh")
            }
        }

        Repeater {
            model: page.settings?.platforms ?? []

            delegate: RowLayout {
                id: platform

                required property var modelData
                objectName: "platform:" + platform.modelData.platform
                Layout.fillWidth: true
                spacing: Theme.space.sm

                Label {
                    text: platform.modelData.platform
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                }

                Caption {
                    objectName: "message"
                    text: platform.modelData.ready ? qsTr("Ready") : platform.modelData.message
                }
            }
        }
    }

    Toggle {
        settings: page.settings
        foreground: page.foreground
        muted: page.muted
        warning: page.warning
        danger: page.danger
        tool: "agent"
        title: qsTr("Agent device access")
        description: qsTr("Allow new agent sessions in this environment to start and control local and remote devices, with required tools set up automatically.")
    }

    Repeater {
        model: page.settings?.hosts ?? []

        delegate: RowLayout {
            id: host

            required property var modelData
            objectName: "host:" + host.modelData.id
            Layout.fillWidth: true
            spacing: Theme.space.md

            Item {
                Layout.fillWidth: true
                implicitWidth: channelTextCol.implicitWidth
                implicitHeight: channelTextCol.implicitHeight

                ColumnLayout {
                    id: channelTextCol

                    width: parent.width
                    spacing: Theme.space.xxs

                    Label {
                        text: host.modelData.label
                        color: page.foreground
                        font.pixelSize: Theme.type.meta.size
                        font.weight: Font.Medium
                    }

                    Caption {
                        text: host.modelData.message
                    }

                    Caption {
                        visible: host.modelData.failed
                        text: qsTr("Check the host connection and network access, then retry. Your device settings are saved.")
                    }
                }
            }

            ShellButton {
                objectName: "retry"
                visible: host.modelData.canRetry
                enabled: page.idle
                text: page.settings?.pending === "retry" ? qsTr("Retrying…") : qsTr("Retry")
                onClicked: page.send("retry", { hostId: host.modelData.id })
            }
        }
    }

    SettingsHeading {
        text: qsTr("Slack")
    }

    // The tokens are sent once and cleared: the MC keeps them, and the page
    // only learns that they are set.
    ColumnLayout {
        id: slackSection

        function connectSlack() {
            Shell.dispatch("slackSettings.connect", { botToken: slackBot.text, appToken: slackApp.text });
            slackBot.clear();
            slackApp.clear();
        }

        objectName: "slack"
        Layout.fillWidth: true
        spacing: Theme.space.sm

        Caption {
            text: qsTr("Connect this environment to one Slack workspace. Plugins you allow to read or write Slack use it to post, follow threads and answer their own slash commands.")
        }

        Caption {
            objectName: "slackStatusNote"
            visible: text.length > 0
            text: page.slack?.statusNote ?? ""
        }

        GridLayout {
            id: slackLine

            Layout.fillWidth: true
            columns: Pages.stacks(page.contentWidth, slackControls.lineWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.md
            rowSpacing: Theme.space.xs

            Label {
                objectName: "slackStatus"
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                color: page.slack?.state === "failed" || (page.slack?.failed ?? false) ? page.danger : page.foreground
                font.pixelSize: Theme.type.body.size
                text: {
                    if (page.slack?.failed ?? false)
                        return qsTr("Could not load Slack");
                    switch (page.slack?.state ?? "off") {
                    case "connected":
                        return qsTr("Connected to %1 as %2").arg(page.slack.team).arg(page.slack.bot);
                    case "connecting":
                        return qsTr("Connecting…");
                    case "reconnecting":
                        return qsTr("Reconnecting…");
                    case "failed":
                        return qsTr("Not connected");
                    default:
                        return (page.slack?.loaded ?? false) ? qsTr("Not connected") : qsTr("Loading…");
                    }
                }
            }

            SettingsControls {
                id: slackControls
                Layout.fillWidth: slackLine.columns === 1
                Layout.preferredWidth: lineWidth

                ShellButton {
                    objectName: "slackRetry"
                    visible: page.slack?.failed ?? false
                    text: qsTr("Try again")
                    onClicked: Shell.dispatch("slackSettings.retry", {})
                }

                ShellButton {
                    objectName: "slackCopyManifest"
                    subtle: true
                    enabled: page.slackIdle && (page.slack?.loaded ?? false)
                    text: page.slack?.pending === "manifest" ? qsTr("Copying…") : qsTr("Copy app manifest")
                    onClicked: Shell.dispatch("slackSettings.copyManifest", {})
                }

                ShellButton {
                    objectName: "slackDisconnect"
                    visible: page.slack?.tokensSet ?? false
                    enabled: page.slackIdle && (page.slack?.editable ?? false)
                    text: page.slack?.pending === "disconnect" ? qsTr("Disconnecting…") : qsTr("Disconnect")
                    onClicked: Shell.dispatch("slackSettings.disconnect", {})
                }
            }
        }

        Label {
            objectName: "slackError"
            visible: text.length > 0
            Layout.fillWidth: true
            text: page.slack?.error ?? ""
            color: page.danger
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        Caption {
            text: qsTr("Make a Slack app from the manifest at api.slack.com/apps, install it to the workspace, and add an app-level token with connections:write. Then paste the bot token and the app token here.")
        }

        ShellTextField {
            id: slackBot
            objectName: "slackBotToken"
            Layout.fillWidth: true
            enabled: page.slack?.editable ?? false
            echoMode: TextInput.Password
            maximumLength: 512
            placeholderText: (page.slack?.tokensSet ?? false) ? qsTr("Bot token set (xoxb-…)") : qsTr("Bot token (xoxb-…)")
            Accessible.name: qsTr("Slack bot token")
            onAccepted: if (slackConnect.enabled) slackSection.connectSlack()
        }

        ShellTextField {
            id: slackApp
            objectName: "slackAppToken"
            Layout.fillWidth: true
            enabled: page.slack?.editable ?? false
            echoMode: TextInput.Password
            maximumLength: 512
            placeholderText: (page.slack?.tokensSet ?? false) ? qsTr("App token set (xapp-…)") : qsTr("App token (xapp-…)")
            Accessible.name: qsTr("Slack app token")
            onAccepted: if (slackConnect.enabled) slackSection.connectSlack()
        }

        ShellButton {
            id: slackConnect
            objectName: "slackConnect"
            enabled: page.slackIdle && (page.slack?.editable ?? false) && slackBot.text.trim().length > 0 && slackApp.text.trim().length > 0
            disabledReason: page.blocked(page.slack, qsTr("Paste the bot token and the app token first"))
            text: page.slack?.pending === "connect" ? qsTr("Connecting…") : ((page.slack?.tokensSet ?? false) ? qsTr("Replace tokens") : qsTr("Connect"))
            onClicked: slackSection.connectSlack()
        }
    }

    SettingsHeading {
        visible: page.aws !== null
        text: qsTr("AWS")
    }

    // Keys are sent once and cleared, like Slack's tokens: the MC keeps them
    // in its secret store and the page only learns `keysSet`.
    ColumnLayout {
        id: awsSection

        readonly property var types: [
            {
                id: "profile",
                label: qsTr("Profile")
            },
            {
                id: "keys",
                label: qsTr("Access keys")
            },
            {
                id: "assumeRole",
                label: qsTr("Assume role")
            },
            {
                id: "default",
                label: qsTr("This MC's credentials")
            }
        ]
        readonly property string type: types[awsType.currentIndex]?.id ?? "profile"
        readonly property var connections: page.aws?.connections ?? []
        readonly property var profiles: page.aws?.profiles ?? []
        readonly property var signIn: page.aws?.signIn ?? null

        function typeLabel(type) {
            return types.find(t => t.id === type)?.label ?? type;
        }

        function sso(profile) {
            return profiles.some(p => p.name === profile && p.sso);
        }

        function busy(name, id) {
            return page.aws?.pending === name && page.aws?.pendingId === id;
        }

        function addConnection() {
            const connection = {
                name: awsName.text,
                type: type,
                region: awsRegion.text
            };
            const payload = {
                connection: connection
            };
            if (type === "profile")
                connection.profile = awsProfile.currentText;
            if (type === "assumeRole") {
                connection.roleArn = awsRoleArn.text;
                connection.externalId = awsExternalId.text;
                connection.source = connections[awsSource.currentIndex]?.id ?? "";
            }
            if (type === "keys") {
                payload.accessKeyId = awsKeyId.text;
                payload.secretAccessKey = awsSecret.text;
                payload.sessionToken = awsToken.text;
            }
            Shell.dispatch("awsSettings.save", payload);
            awsKeyId.clear();
            awsSecret.clear();
            awsToken.clear();
        }

        objectName: "aws"
        visible: page.aws !== null
        Layout.fillWidth: true
        spacing: Theme.space.sm

        Caption {
            text: qsTr("Sign-ins this environment uses to read AWS billing data for the nodes you allow.")
        }

        Caption {
            objectName: "awsStatusNote"
            visible: text.length > 0
            text: page.aws?.statusNote ?? ""
        }

        RowLayout {
            visible: (page.aws?.failed ?? false) || !(page.aws?.loaded ?? false) || awsSection.connections.length === 0
            Layout.fillWidth: true
            spacing: Theme.space.md

            Label {
                objectName: "awsStatus"
                Layout.fillWidth: true
                wrapMode: Text.Wrap
                color: (page.aws?.failed ?? false) ? page.danger : page.muted
                font.pixelSize: Theme.type.body.size
                text: (page.aws?.failed ?? false) ? qsTr("Could not load AWS") : (page.aws?.loaded ?? false) ? qsTr("No connections yet") : qsTr("Loading…")
            }

            ShellButton {
                objectName: "awsRetry"
                visible: page.aws?.failed ?? false
                text: qsTr("Try again")
                onClicked: Shell.dispatch("awsSettings.retry", {})
            }
        }

        Repeater {
            model: awsSection.connections

            delegate: Item {
                id: awsConnection

                required property var modelData
                readonly property string connectionId: modelData.id
                readonly property bool keys: modelData.type === "keys"
                readonly property var usedBy: modelData.usedBy ?? []

                objectName: "aws:" + connectionId
                Layout.fillWidth: true
                implicitWidth: accountCardCol.implicitWidth
                implicitHeight: accountCardCol.implicitHeight

                ColumnLayout {
                    id: accountCardCol

                    width: parent.width
                    spacing: Theme.space.xxs

                    GridLayout {
                        id: accountLine

                        Layout.fillWidth: true
                        columns: Pages.stacks(awsConnection.width, accountControls.lineWidth, Theme.type.body.size) ? 1 : 2
                        columnSpacing: Theme.space.sm
                        rowSpacing: Theme.space.xs

                        Item {
                            Layout.fillWidth: true
                            implicitWidth: accountTextCol.implicitWidth
                            implicitHeight: accountTextCol.implicitHeight

                            ColumnLayout {
                                id: accountTextCol

                                width: parent.width
                                spacing: Theme.space.xxs

                                Label {
                                    Layout.fillWidth: true
                                    text: awsConnection.modelData.name
                                    color: page.foreground
                                    font.pixelSize: Theme.type.body.size
                                    font.weight: Font.Medium
                                    wrapMode: Text.Wrap
                                }

                                Caption {
                                    text: {
                                        const c = awsConnection.modelData;
                                        let detail = awsSection.typeLabel(c.type);
                                        if (c.type === "profile" && c.profile)
                                            detail += " · " + c.profile;
                                        if (c.type === "assumeRole" && c.roleArn)
                                            detail += " · " + c.roleArn;
                                        if (awsConnection.keys)
                                            detail += " · " + (c.keysSet ? qsTr("key set") : qsTr("key not set"));
                                        if (c.region)
                                            detail += " · " + c.region;
                                        return detail;
                                    }
                                }
                            }
                        }

                        SettingsControls {
                            id: accountControls
                            Layout.fillWidth: accountLine.columns === 1
                            Layout.preferredWidth: lineWidth

                            ShellButton {
                                objectName: "verify"
                                subtle: true
                                enabled: page.awsEditable
                                text: awsSection.busy("verify", awsConnection.connectionId) ? qsTr("Checking…") : qsTr("Verify")
                                onClicked: Shell.dispatch("awsSettings.verify", {
                                    id: awsConnection.connectionId
                                })
                            }

                            ShellButton {
                                objectName: "signIn"
                                visible: awsConnection.modelData.type === "profile" && awsSection.sso(awsConnection.modelData.profile)
                                subtle: true
                                enabled: page.awsEditable
                                text: qsTr("Sign in")
                                onClicked: Shell.dispatch("awsSettings.signIn", {
                                    id: awsConnection.connectionId
                                })
                            }

                            ShellButton {
                                objectName: "forgetKeys"
                                visible: awsConnection.keys && awsConnection.modelData.keysSet
                                subtle: true
                                enabled: page.awsEditable
                                text: qsTr("Forget key")
                                onClicked: Shell.dispatch("awsSettings.forgetKeys", {
                                    id: awsConnection.connectionId
                                })
                            }

                            ShellButton {
                                objectName: "remove"
                                subtle: true
                                enabled: page.awsEditable && awsConnection.usedBy.length === 0
                                toolTip: awsConnection.usedBy.length > 0 ? qsTr("%1 takes on its role with this connection.").arg(awsConnection.usedBy.join(", ")) : ""
                                text: qsTr("Remove")
                                onClicked: Shell.dispatch("awsSettings.remove", {
                                    id: awsConnection.connectionId
                                })
                            }
                        }
                    }

                    Label {
                        objectName: "identity"
                        visible: text.length > 0
                        Layout.fillWidth: true
                        text: awsConnection.modelData.error ?? (awsConnection.modelData.accountId ? qsTr("Account %1 · %2").arg(awsConnection.modelData.accountId).arg(awsConnection.modelData.arn ?? "") : "")
                        color: awsConnection.modelData.error ? page.danger : page.muted
                        font.pixelSize: Theme.type.meta.size
                        wrapMode: Text.WrapAnywhere
                    }

                    // A key forgotten is set again here, without making the
                    // connection anew.
                    RowLayout {
                        visible: awsConnection.keys && !awsConnection.modelData.keysSet
                        Layout.fillWidth: true
                        spacing: Theme.space.sm

                        ShellTextField {
                            id: keyId
                            Layout.fillWidth: true
                            enabled: page.aws?.editable ?? false
                            echoMode: TextInput.Password
                            maximumLength: 128
                            placeholderText: qsTr("Access key ID")
                            Accessible.name: qsTr("Access key ID for %1").arg(awsConnection.modelData.name)
                        }

                        ShellTextField {
                            id: secret
                            Layout.fillWidth: true
                            enabled: page.aws?.editable ?? false
                            echoMode: TextInput.Password
                            maximumLength: 512
                            placeholderText: qsTr("Secret access key")
                            Accessible.name: qsTr("Secret access key for %1").arg(awsConnection.modelData.name)
                        }

                        ShellButton {
                            objectName: "saveKeys"
                            enabled: page.awsEditable && keyId.text.trim().length > 0 && secret.text.trim().length > 0
                            disabledReason: page.blocked(page.aws, qsTr("Fill in the access key ID and the secret key first"))
                            text: qsTr("Save key")
                            onClicked: {
                                Shell.dispatch("awsSettings.saveKeys", {
                                    id: awsConnection.connectionId,
                                    accessKeyId: keyId.text,
                                    secretAccessKey: secret.text
                                });
                                keyId.clear();
                                secret.clear();
                            }
                        }
                    }
                }
            }
        }

        // The SSO sign-in under way: its device code and where to confirm it.
        RowLayout {
            objectName: "awsSignIn"
            visible: awsSection.signIn !== null
            Layout.fillWidth: true
            spacing: Theme.space.md

            TextEdit {
                Layout.fillWidth: true
                readOnly: true
                selectByMouse: true
                wrapMode: Text.Wrap
                color: awsSection.signIn?.status === "failed" ? page.danger : page.foreground
                font.pixelSize: Theme.type.body.size
                text: {
                    const signIn = awsSection.signIn;
                    switch (signIn?.status) {
                    case "waiting":
                        return qsTr("Enter the code %1 at %2 to sign in %3.").arg(signIn.code).arg(signIn.url).arg(signIn.profile);
                    case "failed":
                        return signIn.error ?? qsTr("The sign-in failed.");
                    default:
                        return qsTr("Starting the sign-in…");
                    }
                }
            }

            ShellButton {
                objectName: "awsCopyCode"
                visible: awsSection.signIn?.status === "waiting"
                subtle: true
                text: qsTr("Copy code")
                onClicked: Shell.dispatch("awsSettings.copyCode", {})
            }
        }

        Label {
            objectName: "awsError"
            visible: text.length > 0
            Layout.fillWidth: true
            text: page.aws?.error ?? ""
            color: page.danger
            font.pixelSize: Theme.type.meta.size
            wrapMode: Text.Wrap
        }

        Label {
            Layout.fillWidth: true
            text: qsTr("Add a connection")
            color: page.foreground
            font.pixelSize: Theme.type.body.size
            font.weight: Font.Medium
            wrapMode: Text.Wrap
        }

        GridLayout {
            Layout.fillWidth: true
            columns: Pages.stacks(page.contentWidth, awsType.implicitWidth, Theme.type.body.size) ? 1 : 2
            columnSpacing: Theme.space.sm
            rowSpacing: Theme.space.sm

            ShellTextField {
                id: awsName
                objectName: "awsName"
                Layout.fillWidth: true
                enabled: page.aws?.editable ?? false
                maximumLength: 120
                placeholderText: qsTr("Name")
                Accessible.name: qsTr("AWS connection name")
            }

            ShellComboBox {
                id: awsType
                objectName: "awsType"
                outline: true
                implicitWidth: 200
                enabled: page.aws?.editable ?? false
                model: awsSection.types
                textRole: "label"
                Accessible.name: qsTr("How it signs in")
            }
        }

        ShellComboBox {
            id: awsProfile
            objectName: "awsProfile"
            visible: awsSection.type === "profile"
            outline: true
            Layout.fillWidth: true
            enabled: (page.aws?.editable ?? false) && awsSection.profiles.length > 0
            model: awsSection.profiles
            textRole: "name"
            displayText: awsSection.profiles.length > 0 ? currentText : qsTr("No profiles in this MC's AWS config")
            Accessible.name: qsTr("AWS profile")
        }

        ColumnLayout {
            visible: awsSection.type === "assumeRole"
            Layout.fillWidth: true
            spacing: Theme.space.sm

            ShellTextField {
                id: awsRoleArn
                objectName: "awsRoleArn"
                Layout.fillWidth: true
                enabled: page.aws?.editable ?? false
                maximumLength: 2048
                placeholderText: qsTr("Role ARN (arn:aws:iam::…:role/…)")
                Accessible.name: qsTr("Role ARN")
            }

            GridLayout {
                Layout.fillWidth: true
                columns: Pages.stacks(page.contentWidth, awsSource.implicitWidth, Theme.type.body.size) ? 1 : 2
                columnSpacing: Theme.space.sm
                rowSpacing: Theme.space.sm

                ShellTextField {
                    id: awsExternalId
                    objectName: "awsExternalId"
                    Layout.fillWidth: true
                    enabled: page.aws?.editable ?? false
                    maximumLength: 1224
                    placeholderText: qsTr("External ID (optional)")
                    Accessible.name: qsTr("External ID")
                }

                ShellComboBox {
                    id: awsSource
                    objectName: "awsSource"
                    outline: true
                    implicitWidth: 200
                    enabled: (page.aws?.editable ?? false) && awsSection.connections.length > 0
                    model: awsSection.connections
                    textRole: "name"
                    displayText: awsSection.connections.length > 0 ? qsTr("With %1").arg(currentText) : qsTr("Add a connection to take it on with")
                    Accessible.name: qsTr("Connection the role is taken on with")
                }
            }
        }

        ColumnLayout {
            visible: awsSection.type === "keys"
            Layout.fillWidth: true
            spacing: Theme.space.sm

            ShellTextField {
                id: awsKeyId
                objectName: "awsAccessKeyId"
                Layout.fillWidth: true
                enabled: page.aws?.editable ?? false
                echoMode: TextInput.Password
                maximumLength: 128
                placeholderText: qsTr("Access key ID (AKIA…)")
                Accessible.name: qsTr("AWS access key ID")
            }

            ShellTextField {
                id: awsSecret
                objectName: "awsSecretAccessKey"
                Layout.fillWidth: true
                enabled: page.aws?.editable ?? false
                echoMode: TextInput.Password
                maximumLength: 512
                placeholderText: qsTr("Secret access key")
                Accessible.name: qsTr("AWS secret access key")
            }

            ShellTextField {
                id: awsToken
                objectName: "awsSessionToken"
                Layout.fillWidth: true
                enabled: page.aws?.editable ?? false
                echoMode: TextInput.Password
                maximumLength: 4096
                placeholderText: qsTr("Session token (optional)")
                Accessible.name: qsTr("AWS session token")
            }
        }

        RowLayout {
            Layout.fillWidth: true
            spacing: Theme.space.sm

            ShellTextField {
                id: awsRegion
                objectName: "awsRegion"
                Layout.fillWidth: true
                enabled: page.aws?.editable ?? false
                maximumLength: 32
                placeholderText: qsTr("Region (optional, e.g. us-east-1)")
                Accessible.name: qsTr("AWS region")
            }

            ShellButton {
                objectName: "awsAdd"
                enabled: page.awsEditable && awsName.text.trim().length > 0
                disabledReason: page.blocked(page.aws, qsTr("Name the connection first"))
                text: page.aws?.pending === "save" ? qsTr("Adding…") : qsTr("Add")
                onClicked: awsSection.addConnection()
            }
        }
    }

    SettingsHeading {
        text: qsTr("Browser profiles")
    }

    GridLayout {
        Layout.fillWidth: true
        columns: Pages.stacks(page.contentWidth, browserImportOpen.implicitWidth, Theme.type.body.size) ? 1 : 2
        columnSpacing: Theme.space.md
        rowSpacing: Theme.space.xs

        Item {
            Layout.fillWidth: true
            implicitWidth: lastCol.implicitWidth
            implicitHeight: lastCol.implicitHeight

            ColumnLayout {
                id: lastCol

                width: parent.width
                spacing: Theme.space.xxs

                Label {
                    Layout.fillWidth: true
                    text: qsTr("Import cookies")
                    color: page.foreground
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    wrapMode: Text.Wrap
                }

                Caption {
                    text: qsTr("Bring cookies from a browser installed on the machine into a browser profile, so previews are signed in to the same sites. Importing is the Browser import plugin's; your profiles stay as they are without it.")
                }
            }
        }

        ShellButton {
            id: browserImportOpen
            objectName: "browserImportOpen"
            text: page.importPage ? qsTr("Import cookies…") : qsTr("Turn on Browser import…")
            onClicked: {
                if (page.importPage)
                    Shell.dispatch("tabs.select", { key: page.importPage.key });
                else if (page.importPlugin)
                    Shell.dispatch("settings.navigate", { to: "/settings/plugin/" + page.importPlugin.environment + "/browser-import" });
                else
                    Shell.dispatch("settings.navigate", { to: "/settings/plugins" });
            }
        }
    }
}
