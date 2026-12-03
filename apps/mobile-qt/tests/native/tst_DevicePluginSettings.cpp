// The device switches as the Devices plugin keeps them: after its bundled
// migration moves the old top-level keys into `plugins.devices.settings`,
// the settings page must still draw the hub and agent access as they are.

#include <QtTest>

#include "DevicePluginSettings.h"

namespace dps = DevicePluginSettings;

class DevicePluginSettingsTest : public QObject {
  Q_OBJECT

private slots:
  void readsThePluginsSettingsAfterTheMigration() {
    const QJsonObject settings{
        {QStringLiteral("plugins"),
         QJsonObject{{QStringLiteral("devices"),
                      QJsonObject{{QStringLiteral("enabled"), true},
                                  {QStringLiteral("settings"),
                                   QJsonObject{{QStringLiteral("enabled"), true},
                                               {QStringLiteral("agentAccessEnabled"), true}}}}}}}};
    QVERIFY(dps::flag(settings, dps::kHub, dps::kHubLegacy));
    QVERIFY(dps::flag(settings, dps::kAgent, dps::kAgentLegacy));
  }

  void thePluginsSettingWinsOverALeftBehindOldKey() {
    const QJsonObject settings{
        {QStringLiteral("enableDeviceSupport"), true},
        {QStringLiteral("plugins"),
         QJsonObject{{QStringLiteral("devices"),
                      QJsonObject{{QStringLiteral("settings"),
                                   QJsonObject{{QStringLiteral("enabled"), false}}}}}}}};
    QVERIFY(!dps::flag(settings, dps::kHub, dps::kHubLegacy));
  }

  void anUnmigratedDocumentStillReadsTheOldKeys() {
    const QJsonObject settings{{QStringLiteral("enableDeviceSupport"), true},
                               {QStringLiteral("enableAgentDeviceAccess"), false}};
    QVERIFY(dps::flag(settings, dps::kHub, dps::kHubLegacy));
    QVERIFY(!dps::flag(settings, dps::kAgent, dps::kAgentLegacy));
  }

  void absentIsOff() {
    QVERIFY(!dps::flag({}, dps::kHub, dps::kHubLegacy));
    QVERIFY(!dps::flag({}, dps::kAgent, dps::kAgentLegacy));
  }
};

QTEST_MAIN(DevicePluginSettingsTest)
#include "tst_DevicePluginSettings.moc"
