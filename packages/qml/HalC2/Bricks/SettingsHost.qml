import QtQuick
import HalC2.Shell
import "js/settingsPages.js" as Pages

// The settings page for the section showing (js/settingsPages.js).
Loader {
    id: host

    // The section to show; ShellWindow.settingsSection by default layouts.
    property string section: ""
    // A finger may be on the page.
    property bool touch: false
    readonly property string brick: Pages.brickFor(section)
    // The loaded page's corner radius, for layouts that round the centre.
    property real radius: 0

    // Keep this switch in sync with `sections[].brick` in js/settingsPages.js
    // (checked by shell_tree::settings_host_matches_settings_pages_js).
    active: brick.length > 0
    sourceComponent: {
        switch (brick) {
        case "GeneralSettings":
            return generalSettings;
        case "SnoozeOptionsSettings":
            return snoozeOptionsSettings;
        case "DiagnosticsSettings":
            return diagnosticsSettings;
        case "OpenSourceLicenses":
            return openSourceLicenses;
        case "AppearanceSettings":
            return appearanceSettings;
        case "ProjectSettings":
            return projectSettings;
        case "KeybindingsSettings":
            return keybindingsSettings;
        case "PluginsSettings":
            return pluginsSettings;
        case "PluginSettings":
            return pluginSettings;
        case "SnapShotSettings":
            return snapShotSettings;
        case "ProvidersSettings":
            return providersSettings;
        case "IntegrationsSettings":
            return integrationsSettings;
        case "McpConnectorsSettings":
            return mcpConnectorsSettings;
        case "SandboxSettings":
            return sandboxSettings;
        case "SecretsSettings":
            return secretsSettings;
        case "ScheduledTasksSettings":
            return scheduledTasksSettings;
        case "SourceControlSettings":
            return sourceControlSettings;
        case "StorageSettings":
            return storageSettings;
        case "ConnectionsSettings":
            return connectionsSettings;
        case "NotificationsSettings":
            return notificationsSettings;
        case "PairingSettings":
            return pairingSettings;
        case "MaintenanceSettings":
            return maintenanceSettings;
        case "ArchivedThreads":
            return archivedThreads;
        case "ClusterSettings":
            return clusterSettings;
        }
        return null;
    }
    // Escape that nothing in the page took leaves Settings
    // (a popup, dialog or search clear takes it first).
    Keys.onEscapePressed: event => {
        Shell.dispatch("settings.back");
        event.accepted = true;
    }
    onLoaded: {
        item.radius = Qt.binding(() => host.radius);
        if (brick === "ArchivedThreads")
            item.touch = Qt.binding(() => host.touch);
    }

    Component { id: generalSettings; GeneralSettings {} }
    Component { id: snoozeOptionsSettings; SnoozeOptionsSettings {} }
    Component { id: diagnosticsSettings; DiagnosticsSettings {} }
    Component { id: openSourceLicenses; OpenSourceLicenses {} }
    Component { id: appearanceSettings; AppearanceSettings {} }
    Component { id: projectSettings; ProjectSettings {} }
    Component { id: keybindingsSettings; KeybindingsSettings {} }
    Component { id: pluginsSettings; PluginsSettings {} }
    Component { id: pluginSettings; PluginSettings {} }
    Component { id: snapShotSettings; SnapShotSettings {} }
    Component { id: providersSettings; ProvidersSettings {} }
    Component { id: integrationsSettings; IntegrationsSettings {} }
    Component { id: mcpConnectorsSettings; McpConnectorsSettings {} }
    Component { id: sandboxSettings; SandboxSettings {} }
    Component { id: secretsSettings; SecretsSettings {} }
    Component { id: scheduledTasksSettings; ScheduledTasksSettings {} }
    Component { id: sourceControlSettings; SourceControlSettings {} }
    Component { id: storageSettings; StorageSettings {} }
    Component { id: connectionsSettings; ConnectionsSettings {} }
    Component { id: notificationsSettings; NotificationsSettings {} }
    Component { id: pairingSettings; PairingSettings {} }
    Component { id: maintenanceSettings; MaintenanceSettings {} }
    Component { id: archivedThreads; ArchivedThreads {} }
    Component { id: clusterSettings; ClusterSettings {} }
}
