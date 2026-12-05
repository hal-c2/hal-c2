// The Theme editor plugin stopped while its import dialog was open: its part
// went without closing the dialog, so Themes.importOpen stayed true, and the
// dialog came back, with the conflict it was waiting on, when the plugin was
// turned on again.

#include <QtTest>

#include "FakeMc.h"
#include "McClient.h"
#include "McPluginController.h"
#include "NativeShell.h"
#include "SettingsController.h"
#include "ShellBridge.h"
#include "ShellStore.h"
#include "ThemeController.h"

namespace {

const QString kPlugin = QStringLiteral("theme-editor");

QJsonObject themeFile() {
  return {{QStringLiteral("version"), 1},
          {QStringLiteral("id"), QStringLiteral("mine")},
          {QStringLiteral("name"), QStringLiteral("Mine")},
          {QStringLiteral("appearance"), QStringLiteral("dark")},
          {QStringLiteral("colors"), QJsonObject{{QStringLiteral("canvas"), QStringLiteral("#101010")}}}};
}

}  // namespace

class ThemeEditorPluginRegression : public QObject {
  Q_OBJECT

private slots:
  void stoppingThePluginClosesItsImportDialog() {
    QTemporaryDir home;
    FakeMc mc;
    ShellBridge bridge;
    NativeShell native{&bridge};
    bool running = true;
    QSet<int> shapes;
    const auto announce = [&](int id) {
      const QJsonObject plugin{{QStringLiteral("id"), kPlugin},
                               {QStringLiteral("name"), QStringLiteral("Theme editor")},
                               {QStringLiteral("status"), running ? QStringLiteral("running") : QStringLiteral("stopped")},
                               {QStringLiteral("revision"), QStringLiteral("r1")}};
      mc.send({{QStringLiteral("t"), QStringLiteral("plugins")}, {QStringLiteral("id"), id}, {QStringLiteral("plugins"), QJsonArray{plugin}}});
    };
    mc.onShape(QStringLiteral("plugins"), [&](int id, const QJsonObject&) {
      shapes.insert(id);
      announce(id);
    });
    mc.onRpc(QStringLiteral("plugins.file"), [&mc](const FakeMc::Rpc& rpc) { mc.refuse(rpc, QStringLiteral("no files")); });

    native.setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    native.controller<SettingsController>()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    native.restoreWindows();
    native.open(mc.origin(), QStringLiteral("mc-token"));
    QTRY_VERIFY(native.isActive() && native.store()->synchronized());
    auto* plugins = native.controller<McPluginController>();
    auto* themes = native.controller<ThemeController>();
    QTRY_VERIFY(plugins->isRunning(kPlugin));

    // The dialog open, waiting on a theme already installed.
    const QString text = QString::fromUtf8(QJsonDocument(themeFile()).toJson());
    QVERIFY(themes->importText(text));
    themes->clearImport();
    themes->setImportOpen(true);
    QVERIFY(!themes->importText(text));
    QCOMPARE(themes->importConflicts().size(), 1);

    const auto setRunning = [&](bool on) {
      running = on;
      for (const int id : std::as_const(shapes)) announce(id);
      QTRY_COMPARE(plugins->isRunning(kPlugin), on);
    };
    setRunning(false);
    setRunning(true);

    QVERIFY(!themes->importOpen());
    QVERIFY(themes->importConflicts().isEmpty());
    QVERIFY(themes->importError().isEmpty());
  }
};

int main(int argc, char** argv) {
  // Every store the shell opens, in a home of its own.
  QTemporaryDir root(QDir::tempPath() + QStringLiteral("/theme-editor-plugin-regression-XXXXXX"));
  const QByteArray path = QFile::encodeName(root.path());
  qputenv("HOME", path);
  qputenv("HAL_C2_HOME", path + "/hal-c2");
  qputenv("XDG_CONFIG_HOME", path + "/config");
  qputenv("XDG_DATA_HOME", path + "/data");
  qputenv("XDG_STATE_HOME", path + "/state");
  qputenv("XDG_CACHE_HOME", path + "/cache");
  QStandardPaths::setTestModeEnabled(true);
  QGuiApplication app(argc, argv);
  ThemeEditorPluginRegression test;
  return QTest::qExec(&test, argc, argv);
}

#include "tst_ThemeEditorPluginRegression.moc"
