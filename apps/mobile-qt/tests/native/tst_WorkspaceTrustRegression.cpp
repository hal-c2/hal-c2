#include <QtTest>

#include <algorithm>

#include "FakeMc.h"
#include "McClient.h"
#include "NativeShell.h"
#include "NavigationController.h"
#include "SettingsController.h"
#include "ShellBridge.h"
#include "ShellStore.h"

namespace {

const QString kAt = QStringLiteral("2026-09-01T09:00:00Z");

struct Shell {
  QTemporaryDir home;
  FakeMc mc;
  ShellBridge bridge;
  NativeShell native{&bridge};

  Shell() {
    const QJsonObject script{{QStringLiteral("id"), QStringLiteral("test")},
                             {QStringLiteral("name"), QStringLiteral("Test")},
                             {QStringLiteral("command"), QStringLiteral("npm test")},
                             {QStringLiteral("icon"), QStringLiteral("test")},
                             {QStringLiteral("runOnWorktreeCreate"), false}};
    mc.projects.insert(QStringLiteral("p1"), QJsonObject{{QStringLiteral("id"), QStringLiteral("p1")},
                                                         {QStringLiteral("title"), QStringLiteral("Shop")},
                                                         {QStringLiteral("workspaceRoot"), QStringLiteral("/work/shop")},
                                                         {QStringLiteral("createdAt"), kAt},
                                                         {QStringLiteral("updatedAt"), kAt},
                                                         {QStringLiteral("trusted"), false},
                                                         {QStringLiteral("scripts"), QJsonArray{script}}});
    mc.threads.insert(QStringLiteral("t1"), QJsonObject{{QStringLiteral("id"), QStringLiteral("t1")},
                                                        {QStringLiteral("projectId"), QStringLiteral("p1")},
                                                        {QStringLiteral("title"), QStringLiteral("Thread")},
                                                        {QStringLiteral("createdAt"), kAt},
                                                        {QStringLiteral("updatedAt"), kAt}});
    native.client()->setRetryDelays({20});
    native.setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    native.controller<SettingsController>()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    native.restoreWindows();
    native.open(mc.origin(), QStringLiteral("mc-token"));
  }

  int calls(const QString& method) const {
    return int(std::count_if(mc.calls.cbegin(), mc.calls.cend(), [&method](const FakeMc::Rpc& call) { return call.method == method; }));
  }
};

}  // namespace

class WorkspaceTrustRegression : public QObject {
  Q_OBJECT

private slots:
  void anUntrustedActionAsksForTrustWithoutOpeningATerminal() {
    Shell shell;
    QTRY_VERIFY(shell.native.isActive() && shell.native.store()->threadOnline(QStringLiteral("env-a:t1")));
    shell.native.controller<NavigationController>()->open(NavigationController::Route::thread(QStringLiteral("env-a:t1")));
    QTRY_COMPARE(shell.bridge.state()->value(QStringLiteral("workspace")).toMap().value(QStringLiteral("projectTrusted")).toBool(), false);

    shell.bridge.dispatch(QStringLiteral("workspace.runScript"), QVariantMap{{QStringLiteral("scriptId"), QStringLiteral("test")}});
    QTRY_VERIFY(!shell.bridge.state()->value(QStringLiteral("confirmation")).toMap().isEmpty());
    QCOMPARE(shell.calls(QStringLiteral("terminal.open")), 0);
    QCOMPARE(shell.calls(QStringLiteral("projects.mutate")), 0);

    const QVariantMap question = shell.bridge.state()->value(QStringLiteral("confirmation")).toMap();
    shell.bridge.dispatch(QStringLiteral("confirmation.answer"), QVariantMap{{QStringLiteral("requestId"), question.value(QStringLiteral("requestId"))},
                                                                            {QStringLiteral("accepted"), true}});
    QTRY_COMPARE(shell.calls(QStringLiteral("projects.mutate")), 1);
    const QJsonObject update = shell.mc.calls.last().payload;
    QCOMPARE(update.value(QStringLiteral("type")).toString(), QStringLiteral("project.update"));
    QCOMPARE(update.value(QStringLiteral("projectId")).toString(), QStringLiteral("p1"));
    QCOMPARE(update.value(QStringLiteral("trusted")).toBool(), true);
    QCOMPARE(shell.calls(QStringLiteral("terminal.open")), 0);
  }

  // A project the shell does not list fails closed, as the MC's lookup does.
  void aThreadOfAnUnknownProjectIsNotTrusted() {
    Shell shell;
    shell.mc.threads.insert(QStringLiteral("t9"), QJsonObject{{QStringLiteral("id"), QStringLiteral("t9")},
                                                              {QStringLiteral("projectId"), QStringLiteral("p9")},
                                                              {QStringLiteral("title"), QStringLiteral("Orphan")},
                                                              {QStringLiteral("createdAt"), kAt},
                                                              {QStringLiteral("updatedAt"), kAt}});
    QTRY_VERIFY(shell.native.isActive() && shell.native.store()->threadOnline(QStringLiteral("env-a:t9")));
    shell.native.controller<NavigationController>()->open(NavigationController::Route::thread(QStringLiteral("env-a:t9")));
    QTRY_COMPARE(shell.bridge.state()->value(QStringLiteral("workspace")).toMap().value(QStringLiteral("threadKey")).toString(), QStringLiteral("env-a:t9"));
    QCOMPARE(shell.bridge.state()->value(QStringLiteral("workspace")).toMap().value(QStringLiteral("projectTrusted")).toBool(), false);

    shell.bridge.dispatch(QStringLiteral("workspace.runScript"), QVariantMap{{QStringLiteral("scriptId"), QStringLiteral("test")}});
    QTRY_VERIFY(!shell.bridge.state()->value(QStringLiteral("toasts")).toMap().value(QStringLiteral("items")).toList().isEmpty());
    const QVariantMap toast = shell.bridge.state()->value(QStringLiteral("toasts")).toMap().value(QStringLiteral("items")).toList().first().toMap();
    QCOMPARE(toast.value(QStringLiteral("title")).toString(), QStringLiteral("This project is not loaded yet."));
    QVERIFY(shell.bridge.state()->value(QStringLiteral("confirmation")).toMap().isEmpty());
    QCOMPARE(shell.calls(QStringLiteral("terminal.open")), 0);
  }
};

QTEST_MAIN(WorkspaceTrustRegression)
#include "tst_WorkspaceTrustRegression.moc"
