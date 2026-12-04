// What tests/prop/tst_TimelinePreviewsProp.cpp found in ThreadPreviews and
// the BrowserPage following one of its tabs, each as the plain case that shows it.

#include <QJsonArray>
#include <QJsonObject>
#include <QSignalSpy>
#include <QTest>

#include <memory>

#include "FakeMc.h"
#include "Browser.h"
#include "McClient.h"
#include "ThreadPreviews.h"

namespace {

const QString kEnvironment = QStringLiteral("env-a");
const QString kMc = QStringLiteral("mc-a");
const QString kThread = QStringLiteral("t1");
const QString kPageA = QStringLiteral("http://localhost:3000/");
const QString kPageB = QStringLiteral("http://localhost:3000/b");
const QString kPageC = QStringLiteral("http://localhost:3000/c");

QJsonObject phone() {
  return {{QStringLiteral("_tag"), QStringLiteral("preset")}, {QStringLiteral("width"), 375}, {QStringLiteral("height"), 667},
          {QStringLiteral("presetId"), QStringLiteral("iphone-se")}};
}

QJsonObject tablet() {
  return {{QStringLiteral("_tag"), QStringLiteral("preset")}, {QStringLiteral("width"), 768}, {QStringLiteral("height"), 1024},
          {QStringLiteral("presetId"), QStringLiteral("ipad-mini")}};
}

QJsonObject loadingAt(const QString& url) {
  return {{QStringLiteral("_tag"), QStringLiteral("Loading")}, {QStringLiteral("url"), url}};
}

QJsonObject loadedAt(const QString& url) {
  return {{QStringLiteral("_tag"), QStringLiteral("Success")}, {QStringLiteral("url"), url}};
}

QJsonObject tab(const QString& id, const QJsonObject& nav = {{QStringLiteral("_tag"), QStringLiteral("Idle")}}) {
  return {{QStringLiteral("threadId"), kThread}, {QStringLiteral("tabId"), id}, {QStringLiteral("navStatus"), nav}};
}

QJsonObject list(const QJsonArray& sessions, qint64 revision, const QString& epoch = QStringLiteral("epoch-1")) {
  return {{QStringLiteral("sessions"), sessions}, {QStringLiteral("serverEpoch"), epoch}, {QStringLiteral("revision"), revision}};
}

// A thread's tabs shown against an MC that holds every preview call until the test answers it.
struct Fixture {
  FakeMc mc;
  QHash<QString, QList<FakeMc::Rpc>> held;
  std::unique_ptr<McClient> client;
  std::unique_ptr<ThreadPreviews> previews;

  Fixture() {
    mc.environmentId = kEnvironment;
    mc.name = kMc;
    mc.onShape(QStringLiteral("preview"), [](int, const QJsonObject&) {});
    mc.onShape(QStringLiteral("localServers"), [](int, const QJsonObject&) {});
    for (const QString& method : {QStringLiteral("preview.list"), QStringLiteral("preview.close"), QStringLiteral("preview.open"),
                                  QStringLiteral("preview.resize"), QStringLiteral("preview.reportStatus")}) {
      mc.onRpc(method, [this, method](const FakeMc::Rpc& rpc) { held[method].append(rpc); });
    }
    client = std::make_unique<McClient>();
    client->setRetryDelays({20});
    client->open(mc.origin(), QStringLiteral("token"));
    previews = std::make_unique<ThreadPreviews>(
        client.get(), [](const QString&, const QString&, const QString&) {}, [](const QUrl&) {});
  }

  // Shown and listing: the list call is held.
  bool show() {
    if (!QTest::qWaitFor([this] { return client->isReady(); })) return false;
    previews->setThread(kEnvironment, kThread, kMc);
    previews->setActive(true);
    return QTest::qWaitFor([this] { return !held.value(QStringLiteral("preview.list")).isEmpty() && !mc.subscribers(QStringLiteral("preview")).isEmpty(); });
  }

  bool answerList(const QJsonObject& list) {
    mc.reply(held[QStringLiteral("preview.list")].takeFirst(), list);
    return barrier() && previews->status() == QLatin1String("ready");
  }

  void emitEvent(const QString& type, const QString& tabId, qint64 revision, QJsonObject fields = {}) {
    fields.insert(QStringLiteral("type"), type);
    fields.insert(QStringLiteral("threadId"), kThread);
    fields.insert(QStringLiteral("tabId"), tabId);
    if (!fields.contains(QStringLiteral("serverEpoch"))) fields.insert(QStringLiteral("serverEpoch"), QStringLiteral("epoch-1"));
    fields.insert(QStringLiteral("revision"), revision);
    for (const int id : mc.subscribers(QStringLiteral("preview"))) {
      mc.send({{QStringLiteral("t"), QStringLiteral("preview")}, {QStringLiteral("id"), id}, {QStringLiteral("event"), fields}});
    }
  }

  // Every frame the MC sent before this has been read.
  bool barrier() {
    QObject context;
    bool answered = false;
    client->call(&context, kEnvironment, QStringLiteral("test.barrier"), QJsonObject(),
                 [&answered](const QJsonValue&, const std::optional<QString>&) { answered = true; });
    return QTest::qWaitFor([&answered] { return answered; });
  }

  QStringList tabIds() const {
    QStringList ids;
    for (int row = 0; row < previews->rowCount(); ++row) ids.append(previews->index(row).data(ThreadPreviews::TabIdRole).toString());
    return ids;
  }
};

}  // namespace

class tst_TimelinePreviewsRegression : public QObject {
  Q_OBJECT

private slots:
  // A tab closed while the first list was on its way came back with that
  // list, which was read before the close: events before the list were dropped.
  // Nor does the list show it for a moment, resetting the rows for nothing.
  void aTabClosedWhileTheListIsOnItsWayStaysClosed() {
    Fixture f;
    QVERIFY(f.show());
    QSignalSpy resets(f.previews.get(), &QAbstractItemModel::modelReset);
    f.emitEvent(QStringLiteral("closed"), QStringLiteral("tab-1"), 2);
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    QCOMPARE(f.tabIds(), QStringList());
    QCOMPARE(resets.count(), 0);
  }

  // An MC that restarted while the client was away kept showing the tabs it
  // no longer has: nothing asked for the list again on the reconnect.
  void aReconnectListsTheTabsAgain() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-1")});
    f.mc.drop();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({}, 0, QStringLiteral("epoch-2"))));
    QCOMPARE(f.tabIds(), QStringList());
  }

  // A list read before an event the client had already applied was dropped
  // whole, so a tab closed while nobody watched stayed shown.
  void aListOlderThanAnEventStillDropsWhatItClosed() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    f.previews->setActive(false);
    // The MC closes tab-1 (revision 2) unwatched, then lists, then opens tab-2.
    f.previews->setActive(true);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty() && !f.mc.subscribers(QStringLiteral("preview")).isEmpty(); }));
    f.emitEvent(QStringLiteral("opened"), QStringLiteral("tab-2"), 3, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-2"))}});
    QVERIFY(f.barrier());
    f.mc.reply(f.held[QStringLiteral("preview.list")].takeFirst(), list({}, 2));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-2")});
  }

  // A close the MC refused after the list was read again did not put the tab
  // back: the reload made its answer look like one for another thread.
  void aRefusedCloseAfterAReloadPutsTheTabBack() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    f.previews->reload();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    f.mc.reply(f.held[QStringLiteral("preview.list")].takeFirst(), list({tab(QStringLiteral("tab-1"))}, 1));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList());
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-1")});
  }

  // A tab whose snapshot changed only where no row reads it repainted, and a
  // list with such a change reset every row.
  void aChangeNoRoleShowsRepaintsNothing() {
    Fixture f;
    QVERIFY(f.show());
    const QJsonObject loaded{{QStringLiteral("_tag"), QStringLiteral("Success")}, {QStringLiteral("url"), QStringLiteral("http://localhost:3000/")}};
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loaded)}, 1)));
    QSignalSpy redrawn(f.previews.get(), &QAbstractItemModel::dataChanged);
    QSignalSpy resets(f.previews.get(), &QAbstractItemModel::modelReset);
    QJsonObject titled = loaded;
    titled.insert(QStringLiteral("title"), QString());
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), titled)}});
    QVERIFY(f.barrier());
    f.previews->reload();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QJsonObject later = tab(QStringLiteral("tab-1"), loaded);
    later.insert(QStringLiteral("createdAt"), QStringLiteral("2026-09-23T10:00:00Z"));
    f.mc.reply(f.held[QStringLiteral("preview.list")].takeFirst(), list({later}, 2));
    QVERIFY(f.barrier());
    QCOMPARE(redrawn.count(), 0);
    QCOMPARE(resets.count(), 0);
  }

  // A link opened for a thread on another MC gets a tab there first; when the
  // answers came after the user had gone to another thread, that tab showed in
  // the other thread's list.
  void aLinkForAThreadLeftBehindAddsNoTabToTheNextOne() {
    Fixture f;
    QVERIFY(QTest::qWaitFor([&f] { return f.client->isReady(); }));
    const QString remote = QStringLiteral("t2");
    f.previews->setThread(QStringLiteral("env-b"), remote, QStringLiteral("mc-b"));
    f.previews->openAddress(QStringLiteral("http://localhost:3000/"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    const FakeMc::Rpc remoteList = f.held[QStringLiteral("preview.list")].takeFirst();
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({}, 1)));
    f.mc.reply(remoteList, list({}, 1));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.open")).isEmpty(); }));
    const QJsonObject opened{{QStringLiteral("threadId"), remote},
                             {QStringLiteral("tabId"), QStringLiteral("tab-9")},
                             {QStringLiteral("navStatus"), QJsonObject{{QStringLiteral("_tag"), QStringLiteral("Loading")},
                                                                       {QStringLiteral("url"), QStringLiteral("http://localhost:3000/")}}}};
    f.mc.reply(f.held[QStringLiteral("preview.open")].takeFirst(), opened);
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList());
  }

  // A close the MC refused put the row back without saying the tab changed,
  // so a page following it kept thinking it was gone.
  void aRefusedCloseSaysTheTabIsBack() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    QSignalSpy changed(f.previews.get(), &ThreadPreviews::tabChanged);
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-1")});
    QVERIFY(!changed.isEmpty());
    QCOMPARE(changed.constLast().constFirst().toString(), QStringLiteral("tab-1"));
  }

  // A close the MC refused put the tab back at the row it had, which a tab the
  // MC closed since had moved: tab-2 came back after tab-3, out of the MC's order.
  void aRefusedCloseBringsTheTabBackInTheMcsOrder() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1")), tab(QStringLiteral("tab-2")), tab(QStringLiteral("tab-3"))}, 1)));
    f.previews->close(QStringLiteral("tab-2"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    f.emitEvent(QStringLiteral("closed"), QStringLiteral("tab-1"), 2);
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-3")});
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), (QStringList{QStringLiteral("tab-2"), QStringLiteral("tab-3")}));
  }

  // A tab resized while the user's close of it was on its way came back at
  // the size it had when it closed: its events were dropped while closing.
  void aRefusedCloseBringsTheTabBackAsItIsNow() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    QJsonObject resized = tab(QStringLiteral("tab-1"));
    resized.insert(QStringLiteral("viewport"), phone());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), resized}});
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList());
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-1")});
    QCOMPARE(f.previews->tab(QStringLiteral("tab-1")), resized);
  }

  // A tab opened while the tabs were hidden landed without the one the MC
  // opened before it, so closing it remembered no tabs before it. The list
  // read when they showed again had the MC's order, but the refused close
  // still put tab-2 back first, and as it was before that list.
  void aCloseRefusedAfterAListBringsTheTabBackInTheMcsOrder() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({}, 1)));
    f.previews->setActive(false);
    f.previews->newTab();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.open")).isEmpty(); }));
    f.mc.reply(f.held[QStringLiteral("preview.open")].takeFirst(), tab(QStringLiteral("tab-2")));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-2")});
    f.previews->close(QStringLiteral("tab-2"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    f.previews->setActive(true);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1")), tab(QStringLiteral("tab-2"), loadedAt(kPageA))}, 3)));
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-1")});
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), (QStringList{QStringLiteral("tab-1"), QStringLiteral("tab-2")}));
    QCOMPARE(f.previews->tab(QStringLiteral("tab-2")), tab(QStringLiteral("tab-2"), loadedAt(kPageA)));
  }

  // A link opened after the tabs could not be listed again showed a row the
  // MC may no longer have instead of asking it for a tab.
  void aLinkAfterAFailedListAsksForATab() {
    Fixture f;
    f.previews->setEmbedded(true);
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    f.previews->reload();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    f.mc.refuse(f.held[QStringLiteral("preview.list")].takeFirst(), QStringLiteral("no"));
    QVERIFY(f.barrier());
    QCOMPARE(f.previews->status(), QStringLiteral("failed"));
    QSignalSpy shown(f.previews.get(), &ThreadPreviews::showRequested);
    f.previews->openAddress(kPageA);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.open")).isEmpty(); }));
    QCOMPARE(shown.count(), 0);
  }

  // A link opened while the tabs were listed again (as after a reconnect)
  // showed a row the MC may no longer have instead of asking it for a tab.
  void aLinkWhileListingAsksForATab() {
    Fixture f;
    f.previews->setEmbedded(true);
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    f.previews->reload();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QSignalSpy shown(f.previews.get(), &ThreadPreviews::showRequested);
    f.previews->openAddress(kPageA);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.open")).isEmpty(); }));
    QCOMPARE(shown.count(), 0);
  }

  // A tab the user opened was never shown when the list was read again
  // before the MC answered.
  void aNewTabShowsThoughTheListWasReadAgain() {
    Fixture f;
    f.previews->setEmbedded(true);
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({}, 1)));
    f.previews->newTab();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.open")).isEmpty(); }));
    f.previews->reload();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QSignalSpy shown(f.previews.get(), &ThreadPreviews::showRequested);
    f.mc.reply(f.held[QStringLiteral("preview.open")].takeFirst(), tab(QStringLiteral("tab-2")));
    QVERIFY(f.barrier());
    QCOMPARE(shown.count(), 1);
    QCOMPARE(shown.constFirst().constFirst().toString(), QStringLiteral("tab-2"));
  }

  // An agent taking a tab back to an address its page had been at left the
  // page where it was: every address the page had been at counted as its own.
  void aPageFollowsAnAgentBackToAnEarlierAddress() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 3, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageA))}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 2);
    QCOMPARE(loads.at(0).constFirst().toString(), kPageB);
    QCOMPARE(loads.at(1).constFirst().toString(), kPageA);
    // Where the page went by itself is no news when the MC says it back.
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 4, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 2);
  }

  // The user closed the page's tab with its last report waiting behind another,
  // and the connection dropped: the first's answer sent the waiting one, which
  // took the tab, back with the close lost, for the page's own echo, and the
  // view stayed empty.
  void aPageWhoseTabComesBackFromAFailedCloseLoadsIt() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loading"), kPageA, QString(), 0, QString(), false, false);
    page.report(QStringLiteral("loaded"), kPageA, QString(), 0, QString(), false, false);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    QVERIFY(!page.exists());
    f.mc.drop();
    QVERIFY(QTest::qWaitFor([&page] { return page.exists(); }));
    QCOMPARE(loads.count(), 1);
    QCOMPARE(loads.constFirst().constFirst().toString(), kPageA);
  }

  // A page whose tab went from the list (another thread shown) and came back
  // thought its view was still at the tab's address, and never loaded it.
  void aPageWhoseTabComesBackLoadsIt() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    f.previews->reload();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({}, 2)));
    QVERIFY(!page.exists());
    f.previews->reload();
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 3)));
    QCOMPARE(loads.count(), 1);
    QCOMPARE(loads.constFirst().constFirst().toString(), kPageA);
  }

  // A tab the user closed while its size was on its way came back with the
  // size's answer, read as the tab's latest snapshot.
  void aSizeAnsweredWhileTheTabClosesLeavesItClosed() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.setViewport(phone().toVariantMap());
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.resize")).isEmpty(); }));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    QJsonObject sized = tab(QStringLiteral("tab-1"));
    sized.insert(QStringLiteral("viewport"), phone());
    f.mc.reply(f.held[QStringLiteral("preview.resize")].takeFirst(), sized);
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList());
  }

  // A size the MC took stops waiting on the answer alone: the tab's `resized`
  // event may never reach a client (one still listing drops it).
  void aSizeTakenStopsWaitingOnTheAnswer() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.setViewport(phone().toVariantMap());
    QVERIFY(page.resizing());
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.resize")).isEmpty(); }));
    QJsonObject sized = tab(QStringLiteral("tab-1"));
    sized.insert(QStringLiteral("viewport"), phone());
    f.mc.reply(f.held[QStringLiteral("preview.resize")].takeFirst(), sized);
    QVERIFY(f.barrier());
    QVERIFY(!page.resizing());
    QCOMPARE(QJsonObject::fromVariantMap(page.viewport()), phone());
  }

  // The tab resized while the page's new address was on its way to the MC:
  // the old address in the resized tab took the page back there.
  void aResizedTabLeavesThePageWhereItWent() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QJsonObject sized = tab(QStringLiteral("tab-1"), loadedAt(kPageA));
    sized.insert(QStringLiteral("viewport"), phone());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), sized}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 0);
  }

  // The MC said back the page's first address while a later one was on its
  // way: the page took itself to be at the first, so when the MC never heard
  // the later one the page stayed where the MC's tab is not.
  void aPageTheMcDidNotHearFollowsItsTab() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    page.report(QStringLiteral("loaded"), kPageC, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return f.held.value(QStringLiteral("preview.reportStatus")).size() == 1; }));
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    f.mc.reply(f.held[QStringLiteral("preview.reportStatus")].takeFirst(), QJsonValue::Null);
    // The later report goes once the first is answered.
    QVERIFY(QTest::qWaitFor([&f] { return f.held.value(QStringLiteral("preview.reportStatus")).size() == 1; }));
    f.mc.refuse(f.held[QStringLiteral("preview.reportStatus")].takeFirst(), QStringLiteral("no"));
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 1);
    QCOMPARE(loads.constFirst().constFirst().toString(), kPageB);
  }

  // A report the connection dropped, or one made while it was down, was taken
  // for the MC's refusal: the link the user followed snapped back to the MC's
  // old address during a network blip. Back, the MC hears where the page is.
  void aPageStaysWhereItWentWhileTheMcIsAway() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    f.mc.stopAccepting();
    f.mc.drop();
    QVERIFY(QTest::qWaitFor([&f] { return !f.client->isReady(); }));
    page.report(QStringLiteral("loaded"), kPageC, QString(), 0, QString(), true, false);
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 0);
    f.held.clear();
    f.mc.startAccepting();
    QVERIFY(QTest::qWaitFor([&f] { return f.client->isReady() && !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    const QJsonObject said = f.held.value(QStringLiteral("preview.reportStatus")).constLast().payload;
    QCOMPARE(said.value(QLatin1String("navStatus")).toObject().value(QLatin1String("url")).toString(), kPageC);
    QCOMPARE(loads.count(), 0);
  }

  // A report the MC took just before the connection dropped lost its echo, so
  // back, the MC listing the tab where that report put it was taken for an
  // agent's navigation: the page snapped back from where the user had gone
  // meanwhile, and the MC never heard of it.
  void aPageStaysWhereItWentWhenADroppedReportWasTaken() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    // The MC takes it, and the socket goes before its event and answer do.
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    f.mc.stopAccepting();
    f.mc.drop();
    QVERIFY(QTest::qWaitFor([&f] { return !f.client->isReady(); }));
    page.report(QStringLiteral("loaded"), kPageC, QString(), 0, QString(), true, false);
    QVERIFY(f.barrier());
    f.held.clear();
    f.mc.startAccepting();
    QVERIFY(QTest::qWaitFor([&f] { return f.client->isReady() && !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageB))}, 2)));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    const QJsonObject said = f.held.value(QStringLiteral("preview.reportStatus")).constLast().payload;
    QCOMPARE(said.value(QLatin1String("navStatus")).toObject().value(QLatin1String("url")).toString(), kPageC);
    QCOMPARE(loads.count(), 0);
  }

  // A tab not at a page yet that changed size while the page's first report
  // was on its way forgot that report: the MC saying it back reloaded the page.
  void aTabResizedBeforeThePagesFirstReportLeavesThePageBe() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QJsonObject sized = tab(QStringLiteral("tab-1"));
    sized.insert(QStringLiteral("viewport"), phone());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), sized}});
    QJsonObject there = tab(QStringLiteral("tab-1"), loadedAt(kPageB));
    there.insert(QStringLiteral("viewport"), phone());
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 3, {{QStringLiteral("snapshot"), there}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 0);
  }

  // The MC said back the page's second report from where its tab already was,
  // which left that echo waiting: an agent taking the tab back there later
  // was taken for it, and the page stayed put.
  void aPageFollowsAnAgentToWhereItSaidItWas() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    const QJsonObject loadingB{{QStringLiteral("_tag"), QStringLiteral("Loading")}, {QStringLiteral("url"), kPageB}};
    page.report(QStringLiteral("loading"), kPageB, QString(), 0, QString(), true, false);
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadingB)}});
    QVERIFY(f.barrier());
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 3, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 4, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageC))}});
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 5, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 2);
    QCOMPARE(loads.at(0).constFirst().toString(), kPageC);
    QCOMPARE(loads.at(1).constFirst().toString(), kPageB);
  }

  // A tab the MC closed while the user's close of it was on its way came back
  // when the MC refused that close.
  void aTabTheMcClosedStaysClosedThoughTheUsersCloseIsRefused() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    f.emitEvent(QStringLiteral("closed"), QStringLiteral("tab-1"), 2);
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no such tab"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList());
  }

  // One size at a time (the Device size menu, the toolbar and the handles are
  // all turned away while one is outstanding): A, B, A before the MC answers
  // sent A once, and the pick shown is A's.
  void aSizePickedWhileOneIsOutstandingIsTurnedAway() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.setViewport(phone().toVariantMap());
    page.setViewport(tablet().toVariantMap());
    page.setViewport(phone().toVariantMap());
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.resize")).isEmpty(); }));
    QVERIFY(f.barrier());
    QCOMPARE(f.held.value(QStringLiteral("preview.resize")).size(), 1);
    QVERIFY(page.resizing());
    QCOMPARE(QJsonObject::fromVariantMap(page.viewport()), phone());
    QJsonObject first = tab(QStringLiteral("tab-1"));
    first.insert(QStringLiteral("viewport"), phone());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), first}});
    f.mc.reply(f.held[QStringLiteral("preview.resize")].takeFirst(), first);
    QVERIFY(f.barrier());
    QVERIFY(!page.resizing());
    QCOMPARE(QJsonObject::fromVariantMap(page.viewport()), phone());
    // Answered, the next pick goes.
    page.setViewport(tablet().toVariantMap());
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.resize")).isEmpty(); }));
    QVERIFY(page.resizing());
  }

  // Another window's resize while the user's own is outstanding changed the
  // size the tab shows, which ended the wait on the MC's answer: a second pick
  // went through, and the first's event then ended it early. The request stays
  // outstanding until the MC answers it.
  void anExternalResizeLeavesTheOutstandingRequestOutstanding() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.setViewport(phone().toVariantMap());
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.resize")).isEmpty(); }));
    QJsonObject other = tab(QStringLiteral("tab-1"));
    other.insert(QStringLiteral("viewport"), tablet());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), other}});
    QVERIFY(f.barrier());
    QVERIFY(page.resizing());
    QCOMPARE(QJsonObject::fromVariantMap(page.viewport()), phone());
    // Still one at a time.
    page.setViewport(QJsonObject{{QStringLiteral("_tag"), QStringLiteral("fill")}}.toVariantMap());
    QVERIFY(f.barrier());
    QCOMPARE(f.held.value(QStringLiteral("preview.resize")).size(), 1);
    // The first request's own event does not end the wait either.
    QJsonObject first = tab(QStringLiteral("tab-1"));
    first.insert(QStringLiteral("viewport"), phone());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 3, {{QStringLiteral("snapshot"), first}});
    QVERIFY(f.barrier());
    QVERIFY(page.resizing());
    f.mc.reply(f.held[QStringLiteral("preview.resize")].takeFirst(), first);
    QVERIFY(f.barrier());
    QVERIFY(!page.resizing());
    QCOMPARE(QJsonObject::fromVariantMap(page.viewport()), phone());
  }

  // A resize to the size the tab has is restamped by the MC all the same, and
  // an event of that kind taken for the echo of a report still on its way left
  // the report's own event, coming after the agent moved the tab on, to pull
  // the page back to the old address.
  void aResizeEventThatChangesNothingDoesNotTakeAnEcho() {
    Fixture f;
    QVERIFY(f.show());
    QJsonObject sized = tab(QStringLiteral("tab-1"), loadedAt(kPageA));
    sized.insert(QStringLiteral("viewport"), phone());
    sized.insert(QStringLiteral("updatedAt"), QStringLiteral("2026-11-09T10:00:00.000Z"));
    QVERIFY(f.answerList(list({sized}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    QJsonObject atB = sized;
    atB.insert(QStringLiteral("navStatus"), loadedAt(kPageB));
    atB.insert(QStringLiteral("updatedAt"), QStringLiteral("2026-11-09T10:00:01.000Z"));
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), atB}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 1);
    // The page reports where it went; the MC has not taken it yet.
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QJsonObject again = atB;
    again.insert(QStringLiteral("updatedAt"), QStringLiteral("2026-11-09T10:00:02.000Z"));
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 3, {{QStringLiteral("snapshot"), again}});
    QJsonObject back = sized;
    back.insert(QStringLiteral("updatedAt"), QStringLiteral("2026-11-09T10:00:03.000Z"));
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 4, {{QStringLiteral("snapshot"), back}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 2);
    // The MC takes the report now: the page's own address said back.
    QJsonObject taken = atB;
    taken.insert(QStringLiteral("updatedAt"), QStringLiteral("2026-11-09T10:00:04.000Z"));
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 5, {{QStringLiteral("snapshot"), taken}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 2);
  }

  // The MC takes each call in a task of its own (web/socket.ex), so two
  // reports in flight can be applied in either order, leaving its tab at the
  // older one (loading, after the page loaded). One goes at a time, and the
  // newest after the answer.
  void aReportWaitsForTheAnswerToTheLast() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.report(QStringLiteral("loading"), kPageB, QString(), 0, QString(), true, false);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    page.report(QStringLiteral("loaded"), kPageC, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    QVERIFY(f.barrier());
    QCOMPARE(f.held.value(QStringLiteral("preview.reportStatus")).size(), 1);
    f.mc.reply(f.held[QStringLiteral("preview.reportStatus")].takeFirst(), QJsonValue::Null);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    QVERIFY(f.barrier());
    // The newest only: the one in between was overtaken.
    QCOMPARE(f.held.value(QStringLiteral("preview.reportStatus")).size(), 1);
    const QJsonObject said = f.held.value(QStringLiteral("preview.reportStatus")).constFirst().payload;
    QCOMPARE(said.value(QLatin1String("navStatus")).toObject().value(QLatin1String("url")).toString(), kPageC);
  }

  // A report's answer after the page went to another tab and back was taken
  // for the answer to the report now in flight (same tab), and sent the queued
  // one beside it: the MC could finish at the older.
  void aReportAnsweredAfterTheTabWasLeftAndComeBackIsNotTheOneInFlight() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA)), tab(QStringLiteral("tab-2"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.report(QStringLiteral("loading"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return f.held.value(QStringLiteral("preview.reportStatus")).size() == 1; }));
    page.setTabId(QStringLiteral("tab-2"));
    page.setTabId(QStringLiteral("tab-1"));
    page.report(QStringLiteral("loading"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return f.held.value(QStringLiteral("preview.reportStatus")).size() == 2; }));
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    f.mc.reply(f.held[QStringLiteral("preview.reportStatus")].takeFirst(), QJsonValue::Null);
    QVERIFY(f.barrier());
    // Only the report that was in flight; the newest still waits for its answer.
    QCOMPARE(f.held.value(QStringLiteral("preview.reportStatus")).size(), 1);
    f.mc.reply(f.held[QStringLiteral("preview.reportStatus")].takeFirst(), QJsonValue::Null);
    QVERIFY(QTest::qWaitFor([&f] { return f.held.value(QStringLiteral("preview.reportStatus")).size() == 1; }));
  }

  // Another window's size listed before the answer to the user's own: the
  // answer left the pick shown for good (it differs from the listed size).
  void aNewerListingBeforeTheSizeAnswerWins() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.setViewport(phone().toVariantMap());
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.resize")).isEmpty(); }));
    QJsonObject other = tab(QStringLiteral("tab-1"));
    other.insert(QStringLiteral("viewport"), tablet());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), other}});
    QVERIFY(f.barrier());
    QCOMPARE(QJsonObject::fromVariantMap(page.viewport()), phone());
    f.mc.reply(f.held[QStringLiteral("preview.resize")].takeFirst(), QJsonValue::Null);
    QVERIFY(f.barrier());
    QVERIFY(!page.resizing());
    QCOMPARE(QJsonObject::fromVariantMap(page.viewport()), tablet());
  }

  // Showing another tab and coming back reset the wait on a size the MC had
  // yet to answer for this one, so a second request went out beside the first.
  void aTabShownAgainStillWaitsOnItsOutstandingSize() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1")), tab(QStringLiteral("tab-2"))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.setViewport(phone().toVariantMap());
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.resize")).isEmpty(); }));
    page.setTabId(QStringLiteral("tab-2"));
    QVERIFY(!page.resizing());
    page.setTabId(QStringLiteral("tab-1"));
    QVERIFY(page.resizing());
    page.setViewport(tablet().toVariantMap());
    QVERIFY(f.barrier());
    QCOMPARE(f.held.value(QStringLiteral("preview.resize")).size(), 1);
    QJsonObject first = tab(QStringLiteral("tab-1"));
    first.insert(QStringLiteral("viewport"), phone());
    f.mc.reply(f.held[QStringLiteral("preview.resize")].takeFirst(), first);
    QVERIFY(f.barrier());
    QVERIFY(!page.resizing());
  }

  // The user's close of the last tab, the list reloaded meanwhile: the MC's
  // `closed` at the list's own revision still told that the tab is gone, so the
  // close failing later does not bring it back.
  void aCloseConfirmedAtTheListsRevisionStaysClosed() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    // The MC restarted: the list is read again, and the empty rows are loading.
    f.emitEvent(QStringLiteral("opened"), QStringLiteral("tab-9"), 1, {{QStringLiteral("serverEpoch"), QStringLiteral("epoch-2")}});
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    f.emitEvent(QStringLiteral("closed"), QStringLiteral("tab-1"), 2, {{QStringLiteral("serverEpoch"), QStringLiteral("epoch-2")}});
    QVERIFY(f.barrier());
    f.mc.reply(f.held[QStringLiteral("preview.list")].takeFirst(), list({}, 2, QStringLiteral("epoch-2")));
    QVERIFY(f.barrier());
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no such tab"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList());
  }

  // The thread's MC restarted with the user's close on its way, its tabs gone
  // and no `closed` for them: the list read again without the tab still left
  // the close able to bring it back when the MC refused it.
  void aCloseRefusedAfterAListWithoutTheTabBringsNothingBack() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"))}, 1)));
    f.previews->close(QStringLiteral("tab-1"));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.close")).isEmpty(); }));
    f.emitEvent(QStringLiteral("opened"), QStringLiteral("tab-9"), 1, {{QStringLiteral("serverEpoch"), QStringLiteral("epoch-2")}});
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-9"))}, 1, QStringLiteral("epoch-2"))));
    f.mc.refuse(f.held[QStringLiteral("preview.close")].takeFirst(), QStringLiteral("no such tab"));
    QVERIFY(f.barrier());
    QCOMPARE(f.tabIds(), QStringList{QStringLiteral("tab-9")});
  }

  // The MC's event for a size, at the address the tab already had, is not the
  // echo of a report still on its way: the report's own event, coming after
  // the agent moved the tab on, would be taken for news and pull the page back.
  void aSizeEventDoesNotTakeTheEchoOfAReportStillOnItsWay() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 1);
    // The page reports where it went; the MC has not taken it yet.
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QJsonObject sized = tab(QStringLiteral("tab-1"), loadedAt(kPageB));
    sized.insert(QStringLiteral("viewport"), phone());
    f.emitEvent(QStringLiteral("resized"), QStringLiteral("tab-1"), 3, {{QStringLiteral("snapshot"), sized}});
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 4, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageA))}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 2);
    // The MC takes the report now: the page's own address said back.
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 5, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 2);
  }

  // A timeout, or a failed call, can come after the MC took the report
  // (web/socket.ex): it was not refused, so the page stays where it went and its
  // echo stays for the MC saying it back.
  void aReportThatTimedOutIsNotRefused() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    f.mc.refuse(f.held[QStringLiteral("preview.reportStatus")].takeFirst(), QStringLiteral("preview.reportStatus timed out"));
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 0);
    // The MC had taken it after all: its event says the address back, and the
    // page, which went on from there, is not taken back to it.
    f.emitEvent(QStringLiteral("navigated"), QStringLiteral("tab-1"), 2, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-1"), loadedAt(kPageB))}});
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 0);
  }

  // A report the connection dropped, the MC may have taken: its echo is its
  // own. A later report for the same address that never left the machine took
  // that echo with it, so back, the MC listing the tab there reloaded the old
  // address over where the page had gone since.
  void anUnsentReportKeepsTheEchoOfADroppedOne() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loading"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    f.mc.stopAccepting();
    f.mc.drop();
    QVERIFY(QTest::qWaitFor([&f] { return !f.client->isReady(); }));
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    page.report(QStringLiteral("loaded"), kPageC, QString(), 0, QString(), true, false);
    QVERIFY(f.barrier());
    f.held.clear();
    f.mc.startAccepting();
    QVERIFY(QTest::qWaitFor([&f] { return f.client->isReady() && !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadingAt(kPageB))}, 2)));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    QCOMPARE(loads.count(), 0);
    const QJsonObject said = f.held.value(QStringLiteral("preview.reportStatus")).constLast().payload;
    QCOMPARE(said.value(QLatin1String("navStatus")).toObject().value(QLatin1String("url")).toString(), kPageC);
  }

  // The page finished loading while the MC was away and the MC lists the tab
  // still loading the same address: the finished report goes again.
  void aLoadFinishedWhileAwayIsReportedAgain() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    page.report(QStringLiteral("loading"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    f.mc.stopAccepting();
    f.mc.drop();
    QVERIFY(QTest::qWaitFor([&f] { return !f.client->isReady(); }));
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(f.barrier());
    f.held.clear();
    f.mc.startAccepting();
    QVERIFY(QTest::qWaitFor([&f] { return f.client->isReady() && !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadingAt(kPageB))}, 2)));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    const QJsonObject said = f.held.value(QStringLiteral("preview.reportStatus")).constLast().payload;
    QCOMPARE(said.value(QLatin1String("navStatus")).toObject().value(QLatin1String("_tag")).toString(), QStringLiteral("Success"));
  }

  // The MC could not reach the thread's environment ("<name> is not
  // connected."): the report was not refused, so the page stays where it went,
  // and says so once the environment is heard from.
  void aReportToAnUnreachableEnvironmentIsRetained() {
    Fixture f;
    QVERIFY(f.show());
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA))}, 1)));
    BrowserPage page;
    page.setPreviews(f.previews.get());
    page.setTabId(QStringLiteral("tab-1"));
    QSignalSpy loads(&page, &BrowserPage::loadRequested);
    page.report(QStringLiteral("loaded"), kPageB, QString(), 0, QString(), true, false);
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    f.mc.refuse(f.held[QStringLiteral("preview.reportStatus")].takeFirst(), QStringLiteral("MC unavailable: noconnection"));
    QVERIFY(f.barrier());
    QCOMPARE(loads.count(), 0);
    f.emitEvent(QStringLiteral("opened"), QStringLiteral("tab-2"), 2, {{QStringLiteral("snapshot"), tab(QStringLiteral("tab-2"))}});
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.list")).isEmpty(); }));
    QVERIFY(f.answerList(list({tab(QStringLiteral("tab-1"), loadedAt(kPageA)), tab(QStringLiteral("tab-2"))}, 2)));
    QVERIFY(QTest::qWaitFor([&f] { return !f.held.value(QStringLiteral("preview.reportStatus")).isEmpty(); }));
    QCOMPARE(loads.count(), 0);
  }
};

QTEST_MAIN(tst_TimelinePreviewsRegression)
#include "tst_TimelinePreviewsRegression.moc"
