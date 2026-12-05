#pragma once

#include <QJsonObject>
#include <QJsonValue>
#include <QString>

// The device switches as the Devices plugin keeps them: the hub and agent
// access are the plugin's own settings (`plugins.devices.settings.enabled`
// and `agentAccessEnabled`), which its bundled migration moved the old
// top-level keys (`enableDeviceSupport`, `enableAgentDeviceAccess`) into. A
// document the migration has not run on yet still holds the old keys, which
// stand until the plugin's own say otherwise. A project's override of agent
// access keeps the `enableAgentDeviceAccess` key and is read separately.
namespace DevicePluginSettings {

inline const QString kHub = QStringLiteral("enabled");
inline const QString kHubLegacy = QStringLiteral("enableDeviceSupport");
inline const QString kAgent = QStringLiteral("agentAccessEnabled");
inline const QString kAgentLegacy = QStringLiteral("enableAgentDeviceAccess");

// A device switch from a settings document: the plugin's own setting when
// it is a boolean, else the old top-level key.
inline bool flag(const QJsonObject& settings, const QString& pluginKey, const QString& legacyKey) {
  const QJsonValue own = settings.value(QLatin1String("plugins"))
                             .toObject()
                             .value(QLatin1String("devices"))
                             .toObject()
                             .value(QLatin1String("settings"))
                             .toObject()
                             .value(pluginKey);
  return own.isBool() ? own.toBool() : settings.value(legacyKey).toBool();
}

}  // namespace DevicePluginSettings
