// Enabling a plugin asks first, saying what it wants and where its code runs.
// A plugin whose nodes are sandboxed and asks for no permission is not
// introduced by "It asks to:".

#include <QtTest>

#include "FakeMc.h"
#include "McClient.h"
#include "NativeShell.h"
#include "ShellBridge.h"
#include "ShellStore.h"

class McPluginConsentRegression : public QObject {
  Q_OBJECT

private slots:
  void enablingAPluginWithSandboxedNodesSaysWhereTheyRun_data() {
    QTest::addColumn<QJsonArray>("permissions");
    QTest::addColumn<QStringList>("accepted");
    QTest::addColumn<QString>("description");
    const QString sandboxed =
        QStringLiteral("Its nodes run in a sandbox on Laptop, with no network, home folder or environment.");
    QTest::newRow("no permissions") << QJsonArray{} << QStringList{} << sandboxed;
    QTest::newRow("permissions")
        << QJsonArray{QJsonObject{{QStringLiteral("id"), QStringLiteral("threads.read")},
                                  {QStringLiteral("label"), QStringLiteral("Read threads")},
                                  {QStringLiteral("reason"), QStringLiteral("to list them")}}}
        << QStringList{QStringLiteral("threads.read")}
        << QStringLiteral("It asks to:\n• Read threads: to list them\n") + sandboxed;
  }

  void enablingAPluginWithSandboxedNodesSaysWhereTheyRun() {
    QFETCH(QJsonArray, permissions);
    QFETCH(QStringList, accepted);
    QFETCH(QString, description);
    QTemporaryDir home;
    FakeMc mc;
    mc.label = QStringLiteral("Laptop");
    mc.onShape(QStringLiteral("plugins"), [&](int id, const QJsonObject&) {
      const QJsonObject plugin{{QStringLiteral("id"), QStringLiteral("budget")},
                               {QStringLiteral("name"), QStringLiteral("Budget")},
                               {QStringLiteral("status"), QStringLiteral("stopped")},
                               {QStringLiteral("revision"), QStringLiteral("1")},
                               {QStringLiteral("runsCode"), false},
                               {QStringLiteral("sandboxed"), true},
                               {QStringLiteral("permissions"), permissions}};
      mc.send({{QStringLiteral("t"), QStringLiteral("plugins")},
               {QStringLiteral("id"), id},
               {QStringLiteral("plugins"), QJsonArray{plugin}}});
    });
    ShellBridge bridge;
    NativeShell native{&bridge};
    const auto listed = [&bridge] {
      const QVariantList environments =
          bridge.state()->value(QStringLiteral("mcPlugins")).toMap().value(QStringLiteral("environments")).toList();
      return !environments.isEmpty() && !environments.first().toMap().value(QStringLiteral("plugins")).toList().isEmpty();
    };
    const auto question = [&bridge] { return bridge.state()->value(QStringLiteral("confirmation")).toMap(); };
    const auto enabled = [&mc] {
      QList<QJsonObject> inputs;
      for (const FakeMc::Rpc& rpc : mc.calls) {
        if (rpc.method == QLatin1String("plugins.enable")) inputs.append(rpc.payload);
      }
      return inputs;
    };

    native.setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    native.restoreWindows();
    native.open(mc.origin(), QStringLiteral("mc-token"));
    QTRY_VERIFY(native.isActive() && native.store()->synchronized());
    QTRY_VERIFY(listed());

    bridge.dispatch(QStringLiteral("mcPlugins.enable"),
                    QVariantMap{{QStringLiteral("environment"), mc.environmentId}, {QStringLiteral("id"), QStringLiteral("budget")}});
    QTRY_VERIFY(!question().isEmpty());
    QCOMPARE(question().value(QStringLiteral("title")).toString(), QStringLiteral("Enable \"Budget\"?"));
    QCOMPARE(question().value(QStringLiteral("description")).toString(), description);
    QVERIFY(enabled().isEmpty());

    // Only a yes enables it, with what it was shown to ask for.
    bridge.dispatch(QStringLiteral("confirmation.answer"),
                    QVariantMap{{QStringLiteral("requestId"), question().value(QStringLiteral("requestId"))},
                                {QStringLiteral("accepted"), true}});
    QTRY_COMPARE(enabled().size(), 1);
    QCOMPARE(enabled().first().value(QLatin1String("acceptPermissions")).toArray(), QJsonArray::fromStringList(accepted));
  }
};

int main(int argc, char** argv) {
  // Every store the shell opens, in a home of its own.
  QTemporaryDir root(QDir::tempPath() + QStringLiteral("/mc-plugin-consent-regression-XXXXXX"));
  const QByteArray path = QFile::encodeName(root.path());
  qputenv("HOME", path);
  qputenv("HAL_C2_HOME", path + "/hal-c2");
  qputenv("XDG_CONFIG_HOME", path + "/config");
  qputenv("XDG_DATA_HOME", path + "/data");
  qputenv("XDG_STATE_HOME", path + "/state");
  qputenv("XDG_CACHE_HOME", path + "/cache");
  QStandardPaths::setTestModeEnabled(true);
  QGuiApplication app(argc, argv);
  McPluginConsentRegression test;
  return QTest::qExec(&test, argc, argv);
}

#include "tst_McPluginConsentRegression.moc"
