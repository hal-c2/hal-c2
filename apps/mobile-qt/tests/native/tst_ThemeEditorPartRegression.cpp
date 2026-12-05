// The Theme editor plugin ran but its part over the window could not be
// fetched: the editor's toggle was offered on "running" alone, with no editor
// to open, and the failed fetch was never asked again until the plugin changed
// version. The toggle follows the part now, the plugin's entry says why it is
// missing, and a restart asks for it again.

#include <QtTest>

#include "FakeMc.h"
#include "CommandRegistry.h"
#include "KeybindingController.h"
#include "McPluginController.h"
#include "NativeShell.h"
#include "SettingsController.h"
#include "ShellBridge.h"
#include "ShellStore.h"
#include "ThemeController.h"

namespace {

const QString kPlugin = QStringLiteral("theme-editor");
const QString kOverlay = QStringLiteral("ui/ThemeEditorOverlay.qml");

// Whether the palette lists and runs the editor's toggle.
bool toggleOffered(NativeShell& native) {
  CommandRegistry* commands = native.controller<KeybindingController>()->commands();
  for (int row = 0; row < commands->rowCount(); ++row) {
    const QModelIndex index = commands->index(row);
    if (commands->data(index, CommandRegistry::CommandRole).toString() != QLatin1String("themeEditor.toggle")) continue;
    return commands->data(index, CommandRegistry::ListedRole).toBool() && commands->data(index, CommandRegistry::EnabledRole).toBool();
  }
  return false;
}

QString filesError(ShellBridge& bridge) {
  for (const QVariant& environment : bridge.state()->value(QStringLiteral("mcPlugins")).toMap().value(QStringLiteral("environments")).toList()) {
    for (const QVariant& plugin : environment.toMap().value(QStringLiteral("plugins")).toList()) {
      const QVariantMap entry = plugin.toMap();
      if (entry.value(QStringLiteral("id")).toString() == kPlugin) return entry.value(QStringLiteral("filesError")).toString();
    }
  }
  return QStringLiteral("<not listed>");
}

}  // namespace

class ThemeEditorPartRegression : public QObject {
  Q_OBJECT

private slots:
  void theToggleFollowsThePartAndARestartAsksAgain() {
    QTemporaryDir home;
    FakeMc mc;
    ShellBridge bridge;
    NativeShell native{&bridge};
    bool serving = false;
    int asked = 0;
    mc.onShape(QStringLiteral("plugins"), [&mc](int id, const QJsonObject&) {
      const QJsonObject slot{{QStringLiteral("slot"), QStringLiteral("window.overlays")}, {QStringLiteral("qml"), kOverlay}};
      const QJsonObject plugin{{QStringLiteral("id"), kPlugin},
                               {QStringLiteral("name"), QStringLiteral("Theme editor")},
                               {QStringLiteral("status"), QStringLiteral("running")},
                               {QStringLiteral("revision"), QStringLiteral("r1")},
                               {QStringLiteral("contributes"), QJsonObject{{QStringLiteral("slots"), QJsonArray{slot}}}}};
      mc.send({{QStringLiteral("t"), QStringLiteral("plugins")}, {QStringLiteral("id"), id}, {QStringLiteral("plugins"), QJsonArray{plugin}}});
    });
    mc.onRpc(QStringLiteral("plugins.file"), [&](const FakeMc::Rpc& rpc) {
      ++asked;
      if (!serving) return mc.refuse(rpc, QStringLiteral("No such file"));
      mc.reply(rpc, QJsonObject{{QStringLiteral("revision"), QStringLiteral("r1")},
                                {QStringLiteral("encoding"), QStringLiteral("utf8")},
                                {QStringLiteral("content"), QStringLiteral("import QtQuick\nItem {}\n")}});
    });
    mc.onRpc(QStringLiteral("plugins.restart"), [&mc](const FakeMc::Rpc& rpc) { mc.reply(rpc, QJsonObject{}); });

    native.setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    native.controller<SettingsController>()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    native.controller<McPluginController>()->setCacheDir(home.filePath(QStringLiteral("cache/mc-plugins")));
    native.restoreWindows();
    native.open(mc.origin(), QStringLiteral("mc-token"));
    QTRY_VERIFY(native.isActive() && native.store()->synchronized());
    auto* plugins = native.controller<McPluginController>();
    QTRY_VERIFY(plugins->isRunning(kPlugin));
    QTRY_COMPARE(filesError(bridge), QStringLiteral("No such file"));

    // Running is not enough: the editor is its part.
    QVERIFY(!plugins->slotReady(kPlugin, QStringLiteral("window.overlays")));
    QVERIFY(!toggleOffered(native));

    serving = true;
    const int before = asked;
    const QString environment = native.store()->environments().value(0);
    QVERIFY(!environment.isEmpty());
    QVERIFY(plugins->handle(QStringLiteral("mcPlugins.restart"), QVariantMap{{QStringLiteral("environment"), environment}, {QStringLiteral("id"), kPlugin}}));
    QTRY_VERIFY(plugins->slotReady(kPlugin, QStringLiteral("window.overlays")));
    QVERIFY(asked > before);
    QTRY_VERIFY(toggleOffered(native));
    QCOMPARE(filesError(bridge), QString());
  }
};

int main(int argc, char** argv) {
  // Every store the shell opens, in a home of its own.
  QTemporaryDir root(QDir::tempPath() + QStringLiteral("/theme-editor-part-regression-XXXXXX"));
  const QByteArray path = QFile::encodeName(root.path());
  qputenv("HOME", path);
  qputenv("HAL_C2_HOME", path + "/hal-c2");
  qputenv("XDG_CONFIG_HOME", path + "/config");
  qputenv("XDG_DATA_HOME", path + "/data");
  qputenv("XDG_STATE_HOME", path + "/state");
  qputenv("XDG_CACHE_HOME", path + "/cache");
  QStandardPaths::setTestModeEnabled(true);
  QGuiApplication app(argc, argv);
  ThemeEditorPartRegression test;
  return QTest::qExec(&test, argc, argv);
}

#include "tst_ThemeEditorPartRegression.moc"
