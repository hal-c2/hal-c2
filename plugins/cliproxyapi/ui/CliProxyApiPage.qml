pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell
import HalC2.Bricks

// CLIProxyAPI's page, for one MC at a time: the proxy (running, failing, refusing
// its key, an update out) with a Retry, the provider instances the plugin keeps
// with an Add back for one the user deleted, the accounts signed in to it (sign in
// to Claude or Codex, switch one off, remove it), what each account and model used,
// the upstream API keys (masked, added and removed here), the usage limit hubs
// whose pooled accounts join Limits, and the proxy's log.
//
// Signing in works from any device: the page shows the address to open, and the
// browser ends on a localhost page that only loads on the MC's machine. The user
// pastes that page's address back here, and the MC hands it to the proxy.
//
// Follows the plugin's `status`, `accounts`, `usage`, `keys`, `hubs` and `logs`
// topics, asked once by `status` and then pushed as they change; it never polls.
Item {
    id: page

    property var plugin
    property string environment: ""
    property var watches: []
    property var status: null
    property var accounts: []
    property var signIn: null
    property var usage: []
    property string usageNote: ""
    property var keys: []
    property var hubs: []
    property var logs: []
    property string refusal: ""

    readonly property string phase: status?.state ?? ""
    readonly property bool running: phase === "running" || phase === "connected"
    readonly property color foreground: Theme.palette.color("text", "#e4e4e7")
    readonly property color muted: Theme.palette.color("textMuted", "#a1a1aa")
    readonly property color border: Theme.palette.color("border", "#27272a")
    readonly property color warningColor: Theme.palette.color("warning", "#f59e0b")
    readonly property color errorColor: Theme.palette.color("error", "#ef4444")
    readonly property bool narrow: width < 560

    function follow() {
        if (!page.plugin.environments.includes(page.environment))
            page.environment = page.plugin.environments[0] ?? "";
    }

    function load() {
        for (const watch of page.watches)
            page.plugin.unwatch(watch);
        page.watches = [];
        page.status = null;
        page.accounts = [];
        page.signIn = null;
        page.usage = [];
        page.usageNote = "";
        page.keys = [];
        page.hubs = [];
        page.logs = [];
        page.refusal = "";
        // Typed for the environment just left: a key or sign-in address for it must
        // not be sent to this one. A late reply is still dropped (see `start`).
        apiKey.clear();
        baseUrl.clear();
        address.clear();
        // An open hub dialog holds the old environment's typed key (or hub)
        // too: accepting it now would send it to this environment.
        addHubDialog.close();
        hubUrl.clear();
        hubKey.clear();
        hubLabel.clear();
        removeHubDialog.close();
        removeHubDialog.hubId = "";
        removeHubDialog.label = "";
        if (page.environment.length === 0)
            return;
        const environment = page.environment;
        page.plugin.call("status", {}, result => {
            if (result && page.environment === environment && page.status === null)
                page.take(result);
        }, environment);
        page.watches = [page.plugin.watch("status", value => page.status = value, environment), page.plugin.watch("accounts", value => {
                page.accounts = value?.accounts ?? [];
                page.signIn = value?.signIn ?? null;
            }, environment), page.plugin.watch("usage", value => {
                page.usage = value?.rows ?? [];
                page.usageNote = value?.note ?? "";
            }, environment), page.plugin.watch("keys", value => page.keys = value?.keys ?? [], environment), page.plugin.watch("hubs", value => page.hubs = value?.hubs ?? [], environment), page.plugin.watch("logs", value => page.logs = value?.lines ?? [], environment)];
    }

    // The answer of `status`, `refresh`, `retry` and `addInstance`: everything the page shows.
    function take(view) {
        if (!view)
            return;
        page.status = view.status ?? null;
        page.accounts = view.accounts ?? [];
        page.signIn = view.signIn ?? null;
        page.usage = view.usage ?? [];
        page.usageNote = view.usageNote ?? "";
        page.keys = view.keys ?? [];
        page.hubs = view.hubs ?? [];
        page.logs = view.logs ?? [];
    }

    // A reply from an environment the page has since left is dropped.
    function start(method, input, done) {
        page.refusal = "";
        const environment = page.environment;
        page.plugin.call(method, input, (result, error) => {
            if (page.environment !== environment)
                return;
            if (error)
                page.refusal = error;
            else if (done)
                done(result);
        }, environment);
    }

    // An instance is "added" only once the MC listed it; "unknown" until it could.
    function instanceLine(instance) {
        switch (instance.state) {
        case "dismissed":
            return qsTr("%1 · deleted from Settings → Providers").arg(instance.label);
        case "taken":
        case "withheld":
            return qsTr("%1 · not added: %2").arg(instance.label).arg(instance.message ?? "");
        case "remove_failed":
            return qsTr("%1 · could not be removed: %2").arg(instance.label).arg(instance.message ?? "");
        case "added":
            return qsTr("%1 · in Settings → Providers").arg(instance.label);
        default:
            return instance.message ? qsTr("%1 · cannot be checked: %2").arg(instance.label).arg(instance.message) : qsTr("%1 · not checked yet").arg(instance.label);
        }
    }

    function stateLine() {
        // A version only for the binary the plugin downloaded; another is the user's.
        const name = status?.version ? qsTr("CLIProxyAPI %1").arg(status.version) : qsTr("CLIProxyAPI");
        switch (page.phase) {
        case "running":
            return qsTr("Running %1 at %2").arg(name).arg(status.address);
        case "starting":
            return qsTr("Starting %1…").arg(name);
        case "restarting":
            return qsTr("Restarting %1").arg(name);
        case "downloading":
            return qsTr("Downloading %1…").arg(name);
        case "connected":
            return qsTr("Connected to CLIProxyAPI at %1").arg(status.address);
        case "connecting":
            return qsTr("Connecting to CLIProxyAPI at %1…").arg(status.address);
        case "unreachable":
            return qsTr("CLIProxyAPI at %1 does not answer").arg(status.address);
        case "blocked":
            return qsTr("CLIProxyAPI refused the management key");
        case "failed":
            return qsTr("CLIProxyAPI did not start");
        case "stopped":
            return qsTr("CLIProxyAPI is stopped");
        default:
            return qsTr("Waiting for the CLIProxyAPI plugin…");
        }
    }

    function providerLabel(provider) {
        return ({
                "claude": qsTr("Claude"),
                "codex": qsTr("Codex"),
                "gemini": qsTr("Gemini")
            })[provider] ?? provider;
    }

    function tokens(count) {
        return count >= 1000000 ? qsTr("%1M").arg((count / 1000000).toFixed(1)) : count >= 1000 ? qsTr("%1k").arg((count / 1000).toFixed(1)) : String(count);
    }

    function hubLine(hub) {
        return [qsTr("CLI Proxy"), hub.enabled ? "" : qsTr("Disabled"), hub.url].filter(part => part.length > 0).join(" · ");
    }

    function environmentLabel(environment) {
        const known = (Shell.state.mcPlugins?.environments ?? []).find(each => each.id === environment);
        return known?.label ?? environment;
    }

    objectName: "cliproxyapiPage"
    implicitWidth: 900
    implicitHeight: 600
    Component.onCompleted: follow()
    onEnvironmentChanged: load()

    Connections {
        target: page.plugin

        function onEnvironmentsChanged() {
            page.follow();
        }
    }

    component Heading: Text {
        Layout.fillWidth: true
        Layout.topMargin: 8
        color: page.foreground
        font.pixelSize: Theme.type.body.size
        font.weight: Font.Medium
        elide: Text.ElideRight
        textFormat: Text.PlainText
    }

    // Proxy text (messages, emails, keys) is shown as typed, never read as markup.
    component Note: Text {
        Layout.fillWidth: true
        visible: text.length > 0
        color: page.muted
        wrapMode: Text.Wrap
        font.pixelSize: Theme.type.meta.size
        textFormat: Text.PlainText
    }

    component Rule: Rectangle {
        Layout.fillWidth: true
        Layout.preferredHeight: 1
        color: page.border
    }

    Flickable {
        anchors.fill: parent
        clip: true
        contentHeight: content.implicitHeight + 32
        boundsBehavior: Flickable.StopAtBounds

        ScrollBar.vertical: ScrollBar {}

        ColumnLayout {
            id: content

            x: 16
            y: 16
            width: page.width - 32
            spacing: 8

            // --- the proxy ---
            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Text {
                    objectName: "cliproxyapiState"
                    Layout.fillWidth: true
                    text: page.stateLine()
                    color: page.phase === "blocked" || page.phase === "failed" || page.phase === "unreachable" ? page.errorColor : page.foreground
                    wrapMode: Text.Wrap
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                    textFormat: Text.PlainText
                }

                ShellComboBox {
                    visible: page.plugin.environments.length > 1
                    outline: true
                    implicitWidth: 160
                    model: page.plugin.environments.map(environment => page.environmentLabel(environment))
                    currentIndex: page.plugin.environments.indexOf(page.environment)
                    Accessible.name: qsTr("Machine")
                    onActivated: index => page.environment = page.plugin.environments[index]
                }

                ShellButton {
                    objectName: "cliproxyapiRetry"
                    visible: page.phase === "blocked" || page.phase === "failed" || page.phase === "unreachable"
                    primary: true
                    text: qsTr("Retry")
                    onClicked: page.start("retry", {}, result => page.take(result))
                }

                ShellButton {
                    objectName: "cliproxyapiRefresh"
                    subtle: true
                    visible: page.running
                    text: qsTr("Refresh")
                    onClicked: page.start("refresh", {}, result => page.take(result))
                }
            }

            Note {
                objectName: "cliproxyapiMessage"
                text: page.status?.message ?? ""
                color: page.phase === "restarting" || page.phase === "starting" ? page.muted : page.errorColor
            }

            Note {
                objectName: "cliproxyapiError"
                text: page.status?.error ?? ""
                color: page.warningColor
            }

            Note {
                objectName: "cliproxyapiProblem"
                text: page.refusal
                color: page.warningColor
            }

            Note {
                objectName: "cliproxyapiUpdate"
                text: page.status?.latest ? qsTr("CLIProxyAPI %1 is out. This plugin downloads %2, the version it was tested with, until the plugin is updated; set its binary to run another.").arg(page.status.latest).arg(page.status.pinned) : ""
                color: page.warningColor
            }

            Note {
                objectName: "cliproxyapiBinary"
                text: page.status?.binary ? qsTr("%1 (%2)").arg(page.status.binary).arg(({
                        "setting": qsTr("from the plugin's settings"),
                        "path": qsTr("from PATH"),
                        "download": qsTr("downloaded")
                    })[page.status.source] ?? page.status.source) : ""
            }

            Repeater {
                model: page.status?.instances ?? []

                delegate: RowLayout {
                    id: instance

                    required property var modelData

                    objectName: "cliproxyapiInstance:" + modelData.name
                    Layout.fillWidth: true
                    spacing: 8

                    Text {
                        objectName: "cliproxyapiInstanceText:" + instance.modelData.name
                        Layout.fillWidth: true
                        text: page.instanceLine(instance.modelData)
                        color: instance.modelData.state === "added" ? page.foreground : page.muted
                        wrapMode: Text.Wrap
                        font.pixelSize: Theme.type.meta.size
                        textFormat: Text.PlainText
                    }

                    ShellButton {
                        objectName: "cliproxyapiAddBack:" + instance.modelData.name
                        visible: instance.modelData.state === "dismissed"
                        subtle: true
                        text: qsTr("Add back")
                        onClicked: page.start("addInstance", {
                            name: instance.modelData.name
                        }, result => page.take(result))
                    }
                }
            }

            // --- accounts ---
            Rule {}

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Heading {
                    text: qsTr("Accounts")
                }

                ShellButton {
                    objectName: "cliproxyapiSignIn:claude"
                    enabled: page.running && page.signIn?.status !== "wait"
                    text: qsTr("Sign in to Claude")
                    onClicked: page.start("signIn", {
                        provider: "claude"
                    })
                }

                ShellButton {
                    objectName: "cliproxyapiSignIn:codex"
                    enabled: page.running && page.signIn?.status !== "wait"
                    text: qsTr("Sign in to Codex")
                    onClicked: page.start("signIn", {
                        provider: "codex"
                    })
                }
            }

            ColumnLayout {
                objectName: "cliproxyapiSignInPanel"
                Layout.fillWidth: true
                visible: page.signIn !== null
                spacing: 6

                Note {
                    objectName: "cliproxyapiSignInHelp"
                    color: page.foreground
                    text: page.signIn?.status === "wait" ? qsTr("Open this address in a browser on any device and sign in to %1. The browser then ends on a localhost page that does not load: copy that page's whole address and paste it below.").arg(page.providerLabel(page.signIn.provider)) : ""
                }

                RowLayout {
                    Layout.fillWidth: true
                    visible: page.signIn?.status === "wait"
                    spacing: 8

                    ShellTextField {
                        objectName: "cliproxyapiSignInUrl"
                        Layout.fillWidth: true
                        readOnly: true
                        selectByMouse: true
                        text: page.signIn?.url ?? ""
                        Accessible.name: qsTr("Sign-in address")
                    }

                    ShellButton {
                        objectName: "cliproxyapiOpenSignIn"
                        text: qsTr("Open")
                        onClicked: Shell.openWebLink(page.signIn.url)
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    visible: page.signIn?.status === "wait"
                    spacing: 8

                    ShellTextField {
                        id: address

                        objectName: "cliproxyapiSignInAddress"
                        Layout.fillWidth: true
                        placeholderText: qsTr("http://localhost:…/callback?code=…")
                        Accessible.name: qsTr("The address the browser ended on")
                        onAccepted: finish.clicked()
                    }

                    ShellButton {
                        id: finish

                        objectName: "cliproxyapiFinishSignIn"
                        primary: true
                        enabled: address.text.trim().length > 0
                        text: qsTr("Finish")
                        onClicked: page.start("finishSignIn", {
                            address: address.text
                        }, () => address.clear())
                    }
                }

                RowLayout {
                    Layout.fillWidth: true
                    spacing: 8

                    Note {
                        objectName: "cliproxyapiSignInError"
                        text: page.signIn?.status === "error" ? qsTr("The sign-in failed: %1").arg(page.signIn.error) : ""
                        color: page.errorColor
                    }

                    ShellButton {
                        objectName: "cliproxyapiCancelSignIn"
                        subtle: true
                        text: page.signIn?.status === "wait" ? qsTr("Cancel") : qsTr("Dismiss")
                        onClicked: page.start("cancelSignIn", {})
                    }
                }
            }

            Note {
                visible: page.accounts.length === 0 && page.signIn === null
                text: page.running ? qsTr("No accounts yet. Sign in to Claude or Codex, or add an API key below.") : ""
            }

            Repeater {
                model: page.accounts

                delegate: RowLayout {
                    id: account

                    required property var modelData

                    objectName: "cliproxyapiAccount:" + modelData.name
                    Layout.fillWidth: true
                    spacing: 8

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 2

                        Text {
                            Layout.fillWidth: true
                            text: qsTr("%1 · %2").arg(page.providerLabel(account.modelData.provider)).arg(account.modelData.email || account.modelData.name)
                            color: account.modelData.disabled ? page.muted : page.foreground
                            elide: Text.ElideRight
                            font.pixelSize: Theme.type.body.size
                            textFormat: Text.PlainText
                        }

                        Note {
                            text: [account.modelData.disabled ? qsTr("switched off") : account.modelData.unavailable ? qsTr("resting after a limit") : (account.modelData.status ?? ""), account.modelData.message ?? ""].filter(part => part.length > 0).join(" · ")
                        }
                    }

                    ShellButton {
                        objectName: "cliproxyapiToggle:" + account.modelData.name
                        subtle: true
                        text: account.modelData.disabled ? qsTr("Switch on") : qsTr("Switch off")
                        onClicked: page.start("toggleAccount", {
                            name: account.modelData.name,
                            disabled: !account.modelData.disabled
                        })
                    }

                    ShellButton {
                        objectName: "cliproxyapiRemove:" + account.modelData.name
                        subtle: true
                        destructive: true
                        text: qsTr("Remove")
                        onClicked: page.start("removeAccount", {
                            name: account.modelData.name
                        })
                    }
                }
            }

            // --- usage ---
            Rule {}

            Heading {
                text: qsTr("Usage, last 7 days")
            }

            Note {
                objectName: "cliproxyapiNoUsage"
                visible: page.usage.length === 0 && page.usageNote.length === 0
                text: qsTr("Nothing used yet.")
            }

            // A proxy without a usage queue (statistics off, an older release) says why.
            Note {
                objectName: "cliproxyapiUsageNote"
                visible: page.usageNote.length > 0
                text: qsTr("The proxy gives no usage: %1").arg(page.usageNote)
            }

            Repeater {
                model: page.usage

                delegate: Text {
                    id: row

                    required property var modelData

                    objectName: "cliproxyapiUsage:" + modelData.account
                    Layout.fillWidth: true
                    text: {
                        const parts = [row.modelData.day, row.modelData.account, row.modelData.model, qsTr("%n request(s)", "", row.modelData.requests), qsTr("%1 tokens").arg(page.tokens(row.modelData.totalTokens))];
                        if (row.modelData.failed > 0)
                            parts.push(qsTr("%n failed", "", row.modelData.failed));
                        return parts.join(" · ");
                    }
                    color: page.foreground
                    wrapMode: page.narrow ? Text.Wrap : Text.NoWrap
                    elide: page.narrow ? Text.ElideNone : Text.ElideRight
                    textFormat: Text.PlainText
                    font.pixelSize: Theme.type.meta.size
                }
            }

            // --- upstream API keys ---
            Rule {}

            Heading {
                text: qsTr("API keys")
            }

            Note {
                text: qsTr("Keys the proxy sends upstream, besides the accounts above. They are kept in the proxy's config on this machine and shown masked.")
            }

            Repeater {
                model: page.keys

                delegate: RowLayout {
                    id: key

                    required property var modelData
                    required property int index

                    objectName: "cliproxyapiKey:" + modelData.provider + ":" + index
                    Layout.fillWidth: true
                    spacing: 8

                    Text {
                        Layout.fillWidth: true
                        text: [page.providerLabel(key.modelData.provider), (key.modelData.keys ?? []).join(", "), key.modelData.baseUrl ?? "", key.modelData.name ?? ""].filter(part => part.length > 0).join(" · ")
                        color: page.foreground
                        elide: Text.ElideRight
                        font.pixelSize: Theme.type.meta.size
                        textFormat: Text.PlainText
                    }

                    ShellButton {
                        objectName: "cliproxyapiRemoveKey:" + key.modelData.provider + ":" + key.modelData.id
                        subtle: true
                        destructive: true
                        text: qsTr("Remove")
                        onClicked: page.start("removeKey", {
                            provider: key.modelData.provider,
                            id: key.modelData.id
                        })
                    }
                }
            }

            GridLayout {
                Layout.fillWidth: true
                columns: page.narrow ? 1 : 4
                columnSpacing: 8
                rowSpacing: 6

                ShellComboBox {
                    id: provider

                    objectName: "cliproxyapiKeyProvider"
                    outline: true
                    Layout.preferredWidth: page.narrow ? -1 : 120
                    Layout.fillWidth: page.narrow
                    model: [qsTr("Claude"), qsTr("Codex"), qsTr("Gemini")]
                    Accessible.name: qsTr("Provider")
                }

                ShellTextField {
                    id: apiKey

                    objectName: "cliproxyapiKeyValue"
                    Layout.fillWidth: true
                    echoMode: TextInput.Password
                    placeholderText: qsTr("API key")
                    Accessible.name: qsTr("API key")
                }

                ShellTextField {
                    id: baseUrl

                    objectName: "cliproxyapiKeyBase"
                    Layout.fillWidth: true
                    placeholderText: qsTr("Base URL (optional)")
                    Accessible.name: qsTr("Base URL")
                }

                ShellButton {
                    objectName: "cliproxyapiAddKey"
                    enabled: page.running && apiKey.text.trim().length > 0
                    text: qsTr("Add key")
                    onClicked: page.start("addKey", {
                        provider: ["claude", "codex", "gemini"][provider.currentIndex],
                        apiKey: apiKey.text,
                        baseUrl: baseUrl.text
                    }, () => {
                        apiKey.clear();
                        baseUrl.clear();
                    })
                }
            }

            // --- usage limit hubs ---
            Rule {}

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Heading {
                    text: qsTr("Usage limit hubs")
                }

                ShellButton {
                    objectName: "cliproxyapiAddHub"
                    text: qsTr("Add hub")
                    onClicked: addHubDialog.open()
                }
            }

            Note {
                text: qsTr("A hub pools many provider accounts. Its accounts' limits appear in Limits next to the providers on %1. The management key is kept on that machine and never shown again.").arg(page.environmentLabel(page.environment))
            }

            Note {
                objectName: "cliproxyapiNoHubs"
                visible: page.hubs.length === 0
                text: qsTr("No usage providers configured.")
            }

            Repeater {
                model: page.hubs

                delegate: RowLayout {
                    id: hub

                    required property var modelData

                    objectName: "cliproxyapiHub:" + modelData.id
                    Layout.fillWidth: true
                    spacing: 8

                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 2

                        Text {
                            objectName: "cliproxyapiHubLabel:" + hub.modelData.id
                            Layout.fillWidth: true
                            text: hub.modelData.label
                            color: page.foreground
                            elide: Text.ElideRight
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.Medium
                            textFormat: Text.PlainText
                        }

                        Note {
                            text: page.hubLine(hub.modelData)
                        }
                    }

                    ShellButton {
                        objectName: "cliproxyapiHubToggle:" + hub.modelData.id
                        subtle: true
                        text: hub.modelData.enabled ? qsTr("Switch off") : qsTr("Switch on")
                        onClicked: page.start("toggleHub", {
                            id: hub.modelData.id,
                            enabled: !hub.modelData.enabled
                        }, result => page.take(result))
                    }

                    ShellButton {
                        objectName: "cliproxyapiHubRemove:" + hub.modelData.id
                        subtle: true
                        destructive: true
                        text: qsTr("Remove")
                        onClicked: {
                            removeHubDialog.hubId = hub.modelData.id;
                            removeHubDialog.label = hub.modelData.label;
                            removeHubDialog.open();
                        }
                    }
                }
            }

            // --- the log ---
            Rule {}

            RowLayout {
                Layout.fillWidth: true
                spacing: 8

                Heading {
                    text: qsTr("Log")
                }

                ShellButton {
                    objectName: "cliproxyapiClearLogs"
                    subtle: true
                    enabled: page.running && page.logs.length > 0
                    text: qsTr("Clear")
                    onClicked: page.start("clearLogs", {})
                }
            }

            Text {
                objectName: "cliproxyapiLog"
                Layout.fillWidth: true
                text: page.logs.length > 0 ? page.logs.join("\n") : (page.status?.output ?? []).join("\n")
                color: page.muted
                wrapMode: Text.WrapAnywhere
                font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"
                font.pixelSize: Theme.type.caption.size
                textFormat: Text.PlainText
            }
        }
    }

    component HubDialog: Dialog {
        id: hubDialog

        parent: Overlay.overlay
        modal: true
        anchors.centerIn: parent
        scale: Shell.state.layout?.zoom ?? 1
        transformOrigin: Item.TopLeft
        width: Math.min(460, (parent?.width ?? 492) / scale - 32)
        padding: Theme.space.xl

        Overlay.modal: ShellScrim {}
        background: ShellPopoverSurface {}
        header: Label {
            text: hubDialog.title
            padding: Theme.space.xl
            bottomPadding: Theme.space.xs
            font.pixelSize: Theme.type.title.size
            font.weight: Font.DemiBold
            color: page.foreground
            elide: Text.ElideRight
        }
    }

    // A URL and a management key are needed; the text is trimmed as it is sent.
    HubDialog {
        id: addHubDialog

        readonly property bool complete: hubUrl.text.trim().length > 0 && hubKey.text.trim().length > 0

        objectName: "cliproxyapiAddHubDialog"
        title: qsTr("Add a CLIProxyAPI hub")
        onAboutToShow: {
            hubUrl.clear();
            hubKey.clear();
            hubLabel.clear();
        }
        onAccepted: page.start("addHub", {
            url: hubUrl.text.trim(),
            key: hubKey.text.trim(),
            label: hubLabel.text.trim()
        }, result => page.take(result))

        contentItem: ColumnLayout {
            spacing: Theme.space.sm

            Note {
                text: qsTr("Shows the quota of every account the hub pools, next to the providers on %1. The management key stays on that machine.").arg(page.environmentLabel(page.environment))
            }

            Label {
                text: qsTr("Hub URL")
                color: page.foreground
                font.pixelSize: Theme.type.body.size
            }

            ShellTextField {
                id: hubUrl

                objectName: "cliproxyapiHubUrl"
                Layout.fillWidth: true
                placeholderText: "https://hub.example.ts.net:8318"
                Accessible.name: qsTr("Hub URL")
                onAccepted: if (addHubDialog.complete)
                    addHubDialog.accept()
            }

            Label {
                text: qsTr("Management key")
                color: page.foreground
                font.pixelSize: Theme.type.body.size
            }

            ShellTextField {
                id: hubKey

                objectName: "cliproxyapiHubKey"
                Layout.fillWidth: true
                echoMode: TextInput.Password
                Accessible.name: qsTr("Management key")
                onAccepted: if (addHubDialog.complete)
                    addHubDialog.accept()
            }

            Label {
                text: qsTr("Label (optional)")
                color: page.foreground
                font.pixelSize: Theme.type.body.size
            }

            ShellTextField {
                id: hubLabel

                objectName: "cliproxyapiHubLabel"
                Layout.fillWidth: true
                placeholderText: qsTr("Defaults to the hub's host name")
                Accessible.name: qsTr("Hub label")
                onAccepted: if (addHubDialog.complete)
                    addHubDialog.accept()
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.topMargin: Theme.space.xs
                spacing: Theme.space.sm

                Item {
                    Layout.fillWidth: true
                }

                ShellButton {
                    objectName: "cliproxyapiAddHubCancel"
                    subtle: true
                    text: qsTr("Cancel")
                    onClicked: addHubDialog.reject()
                }

                ShellButton {
                    objectName: "cliproxyapiAddHubConfirm"
                    primary: true
                    enabled: addHubDialog.complete
                    text: qsTr("Add hub")
                    onClicked: addHubDialog.accept()
                }
            }
        }
    }

    HubDialog {
        id: removeHubDialog

        property string hubId
        property string label

        objectName: "cliproxyapiRemoveHubDialog"
        title: qsTr("Remove %1?").arg(label)
        onAccepted: page.start("removeHub", {
            id: hubId
        }, result => page.take(result))

        contentItem: ColumnLayout {
            spacing: Theme.space.md

            Note {
                text: qsTr("Its management key is deleted from this machine. Its accounts leave Limits; the hub itself is untouched. Add it again with the URL and key to bring them back.")
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.sm

                Item {
                    Layout.fillWidth: true
                }

                ShellButton {
                    objectName: "cliproxyapiRemoveHubCancel"
                    subtle: true
                    text: qsTr("Cancel")
                    onClicked: removeHubDialog.reject()
                }

                ShellButton {
                    objectName: "cliproxyapiRemoveHubConfirm"
                    destructive: true
                    text: qsTr("Remove hub")
                    onClicked: removeHubDialog.accept()
                }
            }
        }
    }
}
