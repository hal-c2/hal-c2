pragma ComponentBehavior: Bound
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import HalC2.Shell

// Settings → Plugins: the plugins each MC runs (`Shell.state.mcPlugins`), by
// environment, with what they are, enabled once the user accepts what they
// ask for; then the UI plugins this device has (`Shell.state.plugins`, the
// plugin controller's), each turned off and on or removed, the ones that
// failed with what went wrong, and a plugin file loaded from a URL once the
// user has been told nothing vouches for it.
SettingsPage {
    id: page

    readonly property var settings: Shell.state.plugins ?? null
    readonly property var items: settings?.items ?? []
    readonly property var disabled: settings?.disabled ?? []
    readonly property var failed: settings?.failed ?? []
    // Every MC, with plugins or not: one with none yet can still look in its folder.
    readonly property var mcEnvironments: Shell.state.mcPlugins?.environments ?? []
    readonly property color muted: Theme.palette.color("inkTertiary", "#a1a1aa")
    readonly property color errorColor: Theme.palette.color("errorForeground", "#ef4444")
    // Keeps the plugins loaded while only this page shows.
    readonly property int loadedRevision: PluginRegistry.revision

    objectName: "pluginsSettings"
    title: qsTr("Plugins")

    component PluginRow: RowLayout {
        id: row

        required property string pluginId
        required property string detail
        required property bool enabled_

        objectName: "plugin:" + pluginId
        Layout.fillWidth: true
        spacing: Theme.space.md

        Item {
            Layout.fillWidth: true
            implicitWidth: pluginRowTextCol.implicitWidth
            implicitHeight: pluginRowTextCol.implicitHeight

            ColumnLayout {
                id: pluginRowTextCol

                width: parent.width
                spacing: Theme.space.xxs

                Label {
                    objectName: "pluginName"
                    text: row.pluginId
                    color: Theme.palette.color("ink", "#e4e4e7")
                    font.pixelSize: Theme.type.body.size
                    font.weight: Font.Medium
                }

                Label {
                    objectName: "pluginDetail"
                    Layout.fillWidth: true
                    text: row.detail
                    color: Theme.palette.color("inkTertiary", "#a1a1aa")
                    elide: Text.ElideMiddle
                    font.pixelSize: Theme.type.meta.size
                }
            }
        }

        ShellButton {
            objectName: "pluginToggle"
            text: row.enabled_ ? qsTr("Disable") : qsTr("Enable")
            onClicked: Shell.dispatch(row.enabled_ ? "plugins.disable" : "plugins.enable", { id: row.pluginId })
        }

        ShellButton {
            objectName: "pluginRemove"
            subtle: true
            iconName: "trash"
            Accessible.name: qsTr("Remove %1").arg(row.pluginId)
            onClicked: Shell.dispatch("plugins.remove", { id: row.pluginId })
        }
    }

    component McPluginCard: Item {
        id: card

        required property var plugin
        // Ships with the MC: it can be turned off, not removed. An MC older
        // than bundled packages has no flag; its bundled modules say so.
        readonly property bool bundled: plugin.bundled === true || plugin.source === "bundled"
        readonly property bool running: plugin.status === "running"
        readonly property bool failed: plugin.status === "failed" || plugin.status === "error"
        readonly property bool off: plugin.status === "disabled" || plugin.status === "awaitingConsent"
        // Why a package did not load, else why its MC part last stopped.
        readonly property string reason: plugin.error || plugin.lastError || ""
        // Running, but a part of it this client draws could not be fetched:
        // Restart asks for it again.
        readonly property string partMissing: running ? (plugin.filesError ?? "") : ""

        objectName: "mcPlugin:" + plugin.environment + "/" + plugin.id
        Layout.fillWidth: true
        implicitWidth: cardCol.implicitWidth
        implicitHeight: cardCol.implicitHeight

        ColumnLayout {
            id: cardCol

            width: parent.width
            spacing: Theme.space.sm

            RowLayout {
                Layout.fillWidth: true
                spacing: Theme.space.md

                Image {
                    objectName: "mcPluginIcon"
                    Layout.preferredWidth: 32
                    Layout.preferredHeight: 32
                    visible: card.plugin.iconUrl.length > 0
                    source: card.plugin.iconUrl
                    sourceSize: Qt.size(64, 64)
                    fillMode: Image.PreserveAspectFit
                    // The plugin's name is beside it.
                    Accessible.ignored: true
                }

                Item {
                    Layout.fillWidth: true
                    implicitWidth: cardTextCol.implicitWidth
                    implicitHeight: cardTextCol.implicitHeight

                    ColumnLayout {
                        id: cardTextCol

                        width: parent.width
                        spacing: Theme.space.xxs

                        Label {
                            objectName: "mcPluginName"
                            text: card.plugin.name || card.plugin.id
                            color: page.foreground
                            font.pixelSize: Theme.type.body.size
                            font.weight: Font.Medium
                        }

                        Label {
                            objectName: "mcPluginByline"
                            Layout.fillWidth: true
                            text: [card.plugin.version, card.plugin.author?.name ?? "", card.bundled ? qsTr("Bundled with HAL-C2") : ""].filter(part => part.length > 0).join(" · ")
                            color: page.muted
                            elide: Text.ElideRight
                            font.pixelSize: Theme.type.meta.size
                        }
                    }
                }

                ShellButton {
                    objectName: "mcPluginRestart"
                    text: qsTr("Restart")
                    // A package that did not load is fixed in its files, not by a restart.
                    visible: card.running || card.plugin.status === "failed"
                    onClicked: Shell.dispatch("mcPlugins.restart", { environment: card.plugin.environment, id: card.plugin.id })
                }

                ShellButton {
                    objectName: "mcPluginSettings"
                    text: qsTr("Settings")
                    visible: card.plugin.settingsSchema.length > 0 || card.plugin.settingsPageUrl.length > 0
                    onClicked: Shell.dispatch("settings.navigate", { to: "/settings/plugin/" + card.plugin.environment + "/" + card.plugin.id })
                }

                ShellButton {
                    objectName: "mcPluginCompile"
                    // Enabling grants what it asks for; this compiles its code alone.
                    text: card.plugin.checking ? qsTr("Checking…") : qsTr("Check that it compiles")
                    visible: card.off && (card.plugin.source === "package" || card.bundled) && card.plugin.runsCode
                    enabled: !card.plugin.checking
                    onClicked: Shell.dispatch("mcPlugins.compile", { environment: card.plugin.environment, id: card.plugin.id })
                }

                ShellButton {
                    objectName: "mcPluginToggle"
                    text: card.off ? qsTr("Enable") : qsTr("Disable")
                    enabled: card.plugin.status !== "incompatible"
                    disabledReason: qsTr("This version does not run on this environment")
                    onClicked: Shell.dispatch(card.off ? "mcPlugins.enable" : "mcPlugins.disable", { environment: card.plugin.environment, id: card.plugin.id })
                }
            }

            Label {
                objectName: "mcPluginDescription"
                Layout.fillWidth: true
                visible: text.length > 0
                text: card.plugin.description
                color: page.foreground
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                objectName: "mcPluginStatus"
                Layout.fillWidth: true
                text: {
                    switch (card.plugin.status) {
                    case "running":
                        return card.partMissing.length > 0 ? qsTr("Running, but part of it did not load: %1").arg(card.partMissing) : qsTr("Running");
                    case "disabled":
                        return qsTr("Disabled");
                    case "awaitingConsent":
                        return qsTr("Waiting for you to accept what it asks for");
                    case "incompatible":
                        return qsTr("Not made for this MC: %1").arg(card.reason);
                    default:
                        return qsTr("Failed: %1").arg(card.reason);
                    }
                }
                color: card.failed || card.plugin.status === "incompatible" || card.partMissing.length > 0 ? page.errorColor : page.muted
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                objectName: "mcPluginBundled"
                Layout.fillWidth: true
                visible: card.bundled
                text: qsTr("Bundled with HAL-C2. It can be turned off, not removed.")
                color: page.muted
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            // A package of the same id in the MC's plugins folder runs only when
            // its version is newer than the bundled one; either way the folder is
            // the way back.
            Label {
                objectName: "mcPluginReplacesBundled"
                Layout.fillWidth: true
                visible: !!card.plugin.replacesBundled
                text: qsTr("Its copy in the MC's plugins folder runs in place of the bundled version %1. Remove that folder and look for plugins to go back.").arg(card.plugin.replacesBundled ?? "")
                color: page.muted
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                objectName: "mcPluginPassedOver"
                Layout.fillWidth: true
                visible: !!card.plugin.passedOver
                text: qsTr("Its copy in the MC's plugins folder is not used: %1. You can remove that folder.").arg(card.plugin.passedOver?.reason ?? "")
                color: page.muted
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            // A plugin with pure nodes whose sandbox this machine cannot start: its
            // flows' pure nodes would fail, so the card says why before one runs.
            Label {
                objectName: "mcPluginSandboxError"
                Layout.fillWidth: true
                visible: !!card.plugin.sandboxError
                text: qsTr("Its nodes cannot run: %1").arg(card.plugin.sandboxError ?? "")
                color: page.errorColor
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Label {
                objectName: "mcPluginCompileResult"
                Layout.fillWidth: true
                visible: !!card.plugin.compileCheck
                text: card.plugin.compileCheck?.ok ? qsTr("Its code compiles.") : qsTr("Its code does not compile: %1").arg(card.plugin.compileCheck?.error ?? "")
                color: card.plugin.compileCheck?.ok ? page.muted : page.errorColor
                wrapMode: Text.Wrap
                font.pixelSize: Theme.type.meta.size
            }

            Flow {
                Layout.fillWidth: true
                visible: card.plugin.screenshotUrls.length > 0
                spacing: Theme.space.sm

                Repeater {
                    model: card.plugin.screenshotUrls

                    delegate: Image {
                        required property var modelData

                        objectName: "mcPluginScreenshot"
                        width: 200
                        height: 125
                        source: modelData.url
                        sourceSize: Qt.size(400, 250)
                        fillMode: Image.PreserveAspectFit
                        Accessible.role: Accessible.Graphic
                        Accessible.name: modelData.caption ?? ""
                    }
                }
            }
        }
    }

    Repeater {
        model: page.mcEnvironments

        delegate: Item {
            id: environment

            required property var modelData

            objectName: "mcPlugins:" + modelData.id
            Layout.fillWidth: true
            Layout.bottomMargin: Theme.space.sm
            implicitWidth: envCol.implicitWidth
            implicitHeight: envCol.implicitHeight

            ColumnLayout {
                id: envCol

                width: parent.width
                spacing: Theme.space.md

                RowLayout {
                    Layout.fillWidth: true

                    Label {
                        Layout.fillWidth: true
                        text: qsTr("On %1").arg(environment.modelData.label)
                        color: page.foreground
                        font.pixelSize: Theme.type.body.size
                        wrapMode: Text.Wrap
                        font.weight: Font.DemiBold
                    }

                    // The MC lists a plugin put in its plugins folder once it looks again.
                    ShellButton {
                        objectName: "mcPluginsRescan"
                        text: qsTr("Look for plugins")
                        onClicked: Shell.dispatch("mcPlugins.rescan", { environment: environment.modelData.id })
                    }
                }

                Repeater {
                    model: environment.modelData.plugins

                    delegate: McPluginCard {
                        required property var modelData

                        plugin: modelData
                    }
                }
            }
        }
    }

    Label {
        Layout.fillWidth: true
        text: qsTr("QML files that add to the sidebar footer, the composer's actions and the status bar.")
        color: page.muted
        wrapMode: Text.Wrap
        font.pixelSize: Theme.type.meta.size
    }

    // Where they live, on one line: a long path loses its middle, and shows
    // in full on hover.
    Label {
        objectName: "pluginsDir"
        Layout.fillWidth: true
        Layout.topMargin: -Theme.space.sm
        visible: text.length > 0
        text: page.settings?.dir ?? ""
        color: page.muted
        elide: Text.ElideMiddle
        font.pixelSize: Theme.type.meta.size
        font.family: Theme.fontMono.length > 0 ? Theme.fontMono : "monospace"

        HoverHandler {
            id: dirHover
        }

        ToolTip.visible: dirHover.hovered && truncated
        ToolTip.text: text
        ToolTip.delay: 400
    }

    Label {
        objectName: "pluginsEmpty"
        visible: page.items.length + page.disabled.length === 0
        text: qsTr("No plugins are installed.")
        color: page.muted
        font.pixelSize: Theme.type.body.size
    }

    Repeater {
        model: page.items

        delegate: PluginRow {
            required property var modelData

            pluginId: modelData.id
            enabled_: true
            detail: (modelData.shown.length === 0 ? qsTr("Loaded, with nothing shown in this app") : qsTr("Loaded")) + " · " + (modelData.url.length > 0 ? modelData.url : modelData.file)
        }
    }

    Repeater {
        model: page.disabled

        delegate: PluginRow {
            required property var modelData

            pluginId: modelData.id
            enabled_: false
            detail: qsTr("Disabled") + " · " + modelData.file
        }
    }

    Label {
        visible: page.failed.length > 0
        Layout.topMargin: Theme.space.sm
        text: qsTr("Failed")
        color: page.foreground
        font.pixelSize: Theme.type.body.size
        font.weight: Font.DemiBold
    }

    Repeater {
        model: page.failed

        delegate: Label {
            required property var modelData

            objectName: "pluginFailure:" + modelData.id
            Layout.fillWidth: true
            text: qsTr("%1: %2").arg(modelData.id).arg(modelData.message)
            color: page.errorColor
            wrapMode: Text.Wrap
            font.pixelSize: Theme.type.meta.size
        }
    }

    RowLayout {
        Layout.fillWidth: true
        Layout.topMargin: Theme.space.sm
        spacing: Theme.space.sm

        ShellTextField {
            id: address

            objectName: "pluginUrl"
            Layout.fillWidth: true
            placeholderText: qsTr("https://…/plugin.qml")
            Accessible.name: qsTr("Plugin URL")
            onAccepted: load.clicked()
        }

        ShellButton {
            id: load

            objectName: "pluginLoad"
            text: qsTr("Load from URL")
            enabled: address.text.trim().length > 0
            disabledReason: qsTr("Paste the plugin's address first")
            onClicked: {
                Shell.dispatch("plugins.install", { url: address.text.trim() });
                address.clear();
            }
        }
    }
}
