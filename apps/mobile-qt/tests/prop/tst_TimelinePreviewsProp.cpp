// A thread's browser tabs (ThreadPreviews) against a fake MC
// (tests/native/features/FakeMc) that keeps every thread's tabs, changes them
// and says so with `preview` events, and holds each answer (`preview.list`,
// `preview.close`, `preview.open`) until a step answers it, in any order, or
// refuses it. A list is read when it is asked for, so one answered late is
// older than the events sent since. The user switches threads, hides and shows
// the tab, reloads, closes tabs and opens new ones; the MC can restart, dropping
// the connection or behind it (the thread's MC, reached through the connected
// one, failing the calls it was running when they are answered). t2 lives
// on another MC of the cluster, so a link the user opens for it (openAddress)
// goes through a tab of its and the connected MC's forward (`preview.forward`,
// held too), unless the connected MC is on another machine.
//
// After each step the rows are all of the thread shown, each once, and
// QAbstractItemModelTester finds nothing wrong with the row signals; a row that
// stayed the same is not redrawn, and nothing resets for no change. Once every
// answer is in, a shown list that loaded is the MC's tabs of the thread. Every
// page the browser opens is a link the user opened, at its address or at the
// forward of a port the thread's MC granted; once every answer is in, each link
// has opened or said why not.
//
// Some runs are embedded (the desktop has the in-app browser): a link to a
// dev server opens as a tab of its thread's, and a page (BrowserPage) follows
// one tab, while a fake view loads what the page asks it to and reports each page it is on,
// which the MC holds as it does the rest (`preview.reportStatus`). The user
// can follow a link inside the page. Only embedded is a tab asked to show,
// and only one of the thread shown; a row that changed says so (tabChanged);
// the page reads its tab's row; and once every answer is in, the view is on
// the page the MC says its tab is at. The user picks the page's device size
// (`preview.resize`, held too): the page shows the size picked at once and
// waits on the MC, and once every answer is in it waits on nothing and shows
// the size the MC has; one size at a time, a pick made meanwhile is turned
// away. A report may time out after the MC took it; the MC runs each call in a task
// of its own, so calls are answered in any order (the page sends one report at
// a time for that), and another window can resize the tab, maybe to the size it has. The connection can go down for a while, the MC taking
// some of the reports on their way first: the page stays where it is (nothing
// asks its view to load, unless its tab went and came back), and once back
// the MC hears where it went. Nothing ever takes the page back to where its
// own report put the MC's tab.

#include "Prop.h"

#include <QAbstractItemModelTester>
#include <QDateTime>
#include <QHostAddress>
#include <QJsonArray>
#include <QJsonDocument>
#include <QSet>

#include <memory>

#include "Browser.h"
#include "FakeMc.h"
#include "McClient.h"
#include "ThreadPreviews.h"

namespace {

const QString kEnvironment = QStringLiteral("env-a");
const QString kMc = QStringLiteral("mc-a");
const QString kRemote = QStringLiteral("env-b");
const QString kRemoteMc = QStringLiteral("mc-b");
const QStringList kThreads{QStringLiteral("t1"), QStringLiteral("t2")};
const QStringList kTabs{QStringLiteral("tab-1"), QStringLiteral("tab-2"), QStringLiteral("tab-3"), QStringLiteral("tab-4")};
const QStringList kUrls{QString(), QStringLiteral("http://localhost:3000/"), QStringLiteral("http://localhost:5173/")};
const QStringList kLinks{QStringLiteral("http://localhost:3000/"), QStringLiteral("http://127.0.0.1:5173/app?q=1#top"),
                         QStringLiteral("http://[::1]:3000/"), QStringLiteral("https://example.com/")};
constexpr int kMaxTabs = 6;

// t2 is on the cluster's other MC.
QString environmentOf(const QString& thread) {
  return thread == QLatin1String("t2") ? kRemote : kEnvironment;
}

QString mcOf(const QString& thread) {
  return thread == QLatin1String("t2") ? kRemoteMc : kMc;
}

int portOf(const QUrl& url) {
  return url.port(url.scheme() == QLatin1String("https") ? 443 : 80);
}

bool loopback(const QUrl& url) {
  return url.host() == QLatin1String("localhost") || QHostAddress(url.host()).isLoopback();
}

// Where the connected MC forwards a port: elsewhere, as when the port is taken here.
int forwardPortOf(int port) {
  return port + 10000;
}

QString pick(const QStringList& values) {
  return *rc::gen::elementOf(std::vector<QString>(values.cbegin(), values.cend()));
}

// What the user chose: the thread shown and whether the tab is.
struct Model {
  QString thread;
  bool active = false;
  bool embedded = false;
};

int modelTestFailures = 0;
QtMessageHandler previousHandler = nullptr;

void countModelTestFailures(QtMsgType type, const QMessageLogContext& context, const QString& message) {
  if (context.category && qstrcmp(context.category, "qt.modeltest") == 0 && type >= QtWarningMsg) ++modelTestFailures;
  previousHandler(type, context, message);
}

// What a row reads for a tab snapshot of the MC's.
struct Row {
  QString tabId;
  QString url;
  QString title;
  QString status;
  QString problem;
  bool operator==(const Row&) const = default;
};

void showValue(const Row& row, std::ostream& os) {
  os << row.tabId.toStdString() << "(" << row.status.toStdString();
  if (!row.url.isEmpty()) os << " " << row.url.toStdString();
  if (row.title != row.url) os << " title=" << row.title.toStdString();
  if (!row.problem.isEmpty()) os << " problem=" << row.problem.toStdString();
  os << ")";
}

Row rowOf(const QJsonObject& tab) {
  const QJsonObject nav = tab.value(QLatin1String("navStatus")).toObject();
  const QString tag = nav.value(QLatin1String("_tag")).toString();
  Row row{tab.value(QLatin1String("tabId")).toString(), nav.value(QLatin1String("url")).toString()};
  row.title = nav.value(QLatin1String("title")).toString();
  if (row.title.isEmpty()) row.title = row.url.isEmpty() ? QStringLiteral("New tab") : row.url;
  row.status = tag == QLatin1String("Loading")      ? QStringLiteral("loading")
               : tag == QLatin1String("Success")    ? QStringLiteral("loaded")
               : tag == QLatin1String("LoadFailed") ? QStringLiteral("failed")
                                                    : QStringLiteral("idle");
  if (tag == QLatin1String("LoadFailed")) row.problem = nav.value(QLatin1String("description")).toString();
  return row;
}

struct Sut {
  // An answer the MC holds: the call, and for a list what it read when asked.
  struct Held {
    FakeMc::Rpc rpc;
    QJsonObject list;
    // A report: the view it came from (views, when made).
    int view = 0;
    // Asked of an MC that restarted since: it fails, whenever it is answered.
    bool lost = false;
  };
  // A link the user opened for a thread, not yet in the browser. One that
  // `forwards` was a loopback address of a thread on another MC while the
  // connected MC was here: it waits on the MC, and opens as it is only if the
  // connected MC is no longer here once the last answer comes. Any other
  // opens as it is at once.
  struct Link {
    QString thread;
    QUrl url;
    bool forwards = false;
    // A tab link whose thread the user left since: its answer may come while
    // another thread shows, and then shows nothing, as for one not shown now.
    bool left = false;
  };
  struct Forward {
    QString thread;
    int port = 0;
  };

  FakeMc mc;
  std::unique_ptr<McClient> client;
  std::unique_ptr<ThreadPreviews> previews;
  std::unique_ptr<QAbstractItemModelTester> tester;
  QObject barrierContext;
  // The MC's tabs, oldest first, and every tab's thread ever.
  QList<QJsonObject> tabs;
  QHash<QString, QString> threadOf;
  // The size of each tab an MC restarted behind the connection forgot, which
  // the client may not have heard is gone yet.
  QHash<QString, QJsonObject> forgotten;
  QString epoch = QStringLiteral("epoch-1");
  qint64 revision = 0;
  int stamps = 0;
  int opened = 0;
  QList<Held> held;
  // Whether the connected MC is on this machine.
  bool here = true;
  QList<Link> links;
  // Links opened embedded as a tab of their thread's, not yet asked to show.
  QList<Link> tabLinks;
  QSet<QString> linked;    // tabs that answered a link this step
  QSet<QString> userTabs;  // tabs preview.open made, not an agent's
  bool opening = false;    // within openAddress
  QList<Forward> granted;
  // Links that said why they did not open; calls sent to an MC other than the thread's
  // (or a forward to one other than the connected one); pages opened for no link.
  int linkErrors = 0;
  QStringList misrouted;
  QList<QUrl> stray;
  // Since the step began: rows redrawn showing what they showed already (by
  // tab), resets, count signals; and each row as last shown.
  QList<QString> redrawn;
  QHash<QString, Row> lastShown;
  int resets = 0;
  int countSignals = 0;
  QList<Row> before;
  // The page, and the address its view is on; since the step began, the tabs
  // asked to show and the tabs said to have changed.
  std::unique_ptr<BrowserPage> page;
  QString viewUrl;
  QStringList showRequests;
  QStringList changed;
  // The connection is down (McDown), and what the view was asked to load since.
  bool down = false;
  // The size the user picked last (empty before any), whose event the MC's
  // earlier picks' must not be taken for.
  QJsonObject lastPick;
  QStringList pulledWhileDown;
  // Tabs the MC has where a report from the view shown now put them (the
  // views so far: a view whose tab went is a new one), and the page asked to
  // load one of those.
  QSet<QString> reportedTabs;
  int views = 0;
  QStringList pulledBack;

  Sut() {
    mc.environmentId = kEnvironment;
    mc.name = kMc;
    mc.onShape(QStringLiteral("preview"), [](int, const QJsonObject&) {});
    mc.onShape(QStringLiteral("localServers"), [this](int id, const QJsonObject&) {
      mc.send({{QStringLiteral("t"), QStringLiteral("localServers")}, {QStringLiteral("id"), id},
               {QStringLiteral("list"), QJsonObject{{QStringLiteral("servers"), QJsonArray()}}}});
    });
    mc.onRpc(QStringLiteral("prop.barrier"), [this](const FakeMc::Rpc& rpc) { mc.reply(rpc, true); });
    mc.onRpc(QStringLiteral("preview.list"), [this](const FakeMc::Rpc& rpc) {
      QJsonArray sessions;
      for (const QJsonObject& tab : std::as_const(tabs)) {
        if (tab.value(QLatin1String("threadId")) == rpc.payload.value(QLatin1String("threadId"))) sessions.append(tab);
      }
      held.append({rpc, {{QStringLiteral("sessions"), sessions}, {QStringLiteral("serverEpoch"), epoch}, {QStringLiteral("revision"), revision}}});
    });
    for (const QString& method : {QStringLiteral("preview.close"), QStringLiteral("preview.open"), QStringLiteral("preview.forward"),
                                  QStringLiteral("preview.reportStatus"), QStringLiteral("preview.resize")}) {
      mc.onRpc(method, [this](const FakeMc::Rpc& rpc) { held.append({rpc, {}, views}); });
    }
    client = std::make_unique<McClient>();
    client->setRetryDelays({20});
    client->open(mc.origin(), QStringLiteral("token"));
    RC_ASSERT(halc2::prop::until([this] { return client->isReady(); }));
    previews = std::make_unique<ThreadPreviews>(
        client.get(),
        [this](const QString&, const QString& title, const QString&) {
          if (title == QLatin1String("Could not open the page")) ++linkErrors;
        },
        [this](const QUrl& url) { browsed(url); });
    previews->setConnectedHere([this] { return here; });
    tester = std::make_unique<QAbstractItemModelTester>(previews.get(), QAbstractItemModelTester::FailureReportingMode::Warning);
    QObject::connect(previews.get(), &QAbstractItemModel::dataChanged, previews.get(),
                     [this](const QModelIndex& top, const QModelIndex& bottom) {
                       // A row may change and change back within a step: each redraw is of its own change.
                       const QList<Row> now = rows();
                       for (int row = top.row(); row <= bottom.row(); ++row) {
                         const Row& at = now.at(row);
                         if (lastShown.value(at.tabId) == at) redrawn.append(at.tabId);
                         lastShown.insert(at.tabId, at);
                       }
                     });
    QObject::connect(previews.get(), &QAbstractItemModel::rowsInserted, previews.get(), [this](const QModelIndex&, int first, int last) {
      const QList<Row> now = rows();
      for (int row = first; row <= last; ++row) lastShown.insert(now.at(row).tabId, now.at(row));
    });
    QObject::connect(previews.get(), &QAbstractItemModel::modelReset, previews.get(), [this] {
      ++resets;
      lastShown.clear();
      for (const Row& row : rows()) lastShown.insert(row.tabId, row);
    });
    QObject::connect(previews.get(), &ThreadPreviews::countChanged, previews.get(), [this] { ++countSignals; });
    QObject::connect(previews.get(), &ThreadPreviews::showRequested, previews.get(), [this](const QString& tabId) {
      showRequests.append(tabId);
      const int at = indexOf(tabId);
      const QJsonObject listed = previews->tab(tabId);
      // A link is answered by the tab it opened or the one it found, and
      // that tab is asked to show by its "opened" event and by the reply.
      if ((at < 0 && listed.isEmpty()) || linked.contains(tabId) || (!opening && !userTabs.contains(tabId))) return;
      // Where the MC has the tab, or (one it found) where the client last heard
      // it was, the MC since moving it on or closing it unheard while the
      // connection was down.
      const auto urlOf = [](const QJsonObject& tab) { return QUrl(tab.value(QLatin1String("navStatus")).toObject().value(QLatin1String("url")).toString()); };
      const QUrl url = at < 0 ? QUrl() : urlOf(tabs.at(at));
      const QUrl heard = urlOf(listed);
      for (qsizetype link = 0; link < tabLinks.size(); ++link) {
        if (tabLinks.at(link).thread == threadOf.value(tabId) &&
            (tabLinks.at(link).url.matches(url, QUrl::StripTrailingSlash) || tabLinks.at(link).url.matches(heard, QUrl::StripTrailingSlash))) {
          tabLinks.removeAt(link);
          linked.insert(tabId);
          return;
        }
      }
    });
    QObject::connect(previews.get(), &ThreadPreviews::tabChanged, previews.get(), [this](const QString& tabId) { changed.append(tabId); });
    page = std::make_unique<BrowserPage>();
    page->setPreviews(previews.get());
    // The view loads what it is asked to and says where it is, as the brick's does.
    // Its tab gone, the view shows no page, and loads the tab's when it comes back.
    QObject::connect(page.get(), &BrowserPage::tabChanged, page.get(), [this] {
      if (!page->exists() && !viewUrl.isEmpty()) {
        viewUrl.clear();
        ++views;
      }
    });
    QObject::connect(page.get(), &BrowserPage::loadRequested, page.get(), [this](const QString& url) {
      // A view showing no page is not pulled anywhere.
      const bool pulled = !viewUrl.isEmpty();
      if (down && pulled) pulledWhileDown.append(url);
      const int at = indexOf(page->tabId());
      if (pulled && at >= 0 && reportedTabs.contains(page->tabId()) &&
          tabs.at(at).value(QLatin1String("navStatus")).toObject().value(QLatin1String("url")).toString() == url) {
        pulledBack.append(url);
      }
      go(url);
    });
  }

  // The page's view is at `url` now.
  void go(const QString& url) {
    viewUrl = url;
    // Loading, then loaded: the MC may have only the first by the time the
    // second is lost, and the same address makes the reports share an echo.
    page->report(QStringLiteral("loading"), url, QString(), 0, QString(), false, false);
    page->report(QStringLiteral("loaded"), url, QString(), 0, QString(), false, false);
  }

  ~Sut() {
    page.reset();
    tester.reset();
    previews.reset();
    client.reset();
  }

  // Every frame each side sent before this has been read by the other.
  void barrier() {
    bool answered = false;
    client->call(&barrierContext, kEnvironment, QStringLiteral("prop.barrier"), QJsonObject(),
                 [&answered](const QJsonValue&, const std::optional<QString>&) { answered = true; });
    RC_ASSERT(halc2::prop::until([&] { return answered; }));
  }

  QList<Row> rows() const {
    QList<Row> rows;
    for (int at = 0; at < previews->rowCount(); ++at) {
      const QModelIndex index = previews->index(at);
      rows.append({index.data(ThreadPreviews::TabIdRole).toString(), index.data(ThreadPreviews::UrlRole).toString(),
                   index.data(ThreadPreviews::TitleRole).toString(), index.data(ThreadPreviews::StatusRole).toString(),
                   index.data(ThreadPreviews::ProblemRole).toString()});
    }
    return rows;
  }

  void begin() {
    before = rows();
    redrawn.clear();
    lastShown.clear();
    for (const Row& row : std::as_const(before)) lastShown.insert(row.tabId, row);
    resets = 0;
    countSignals = 0;
    modelTestFailures = 0;
    showRequests.clear();
    changed.clear();
  }

  // The MC restamps a tab at every change, one that changes nothing included.
  QString stamp() { return QDateTime(QDate(2026, 11, 9), QTime(10, 0)).addMSecs(++stamps * 100).toUTC().toString(Qt::ISODateWithMs); }

  // A PreviewEvent to every watcher, as preview.ex emit/4.
  void emitEvent(const QJsonObject& tab, const QString& type, QJsonObject fields = {}) {
    fields.insert(QStringLiteral("type"), type);
    fields.insert(QStringLiteral("threadId"), tab.value(QLatin1String("threadId")));
    fields.insert(QStringLiteral("tabId"), tab.value(QLatin1String("tabId")));
    fields.insert(QStringLiteral("serverEpoch"), epoch);
    fields.insert(QStringLiteral("revision"), ++revision);
    for (const int id : mc.subscribers(QStringLiteral("preview"))) {
      mc.send({{QStringLiteral("t"), QStringLiteral("preview")}, {QStringLiteral("id"), id}, {QStringLiteral("event"), fields}});
    }
  }

  int indexOf(const QString& tabId) const {
    for (qsizetype at = 0; at < tabs.size(); ++at) {
      if (tabs.at(at).value(QLatin1String("tabId")).toString() == tabId) return int(at);
    }
    return -1;
  }

  QJsonObject newTab(const QString& thread, const QString& url) {
    const QString id = QStringLiteral("tab-%1").arg(++opened);
    threadOf.insert(id, thread);
    QJsonObject nav{{QStringLiteral("_tag"), url.isEmpty() ? QStringLiteral("Idle") : QStringLiteral("Success")}};
    if (!url.isEmpty()) nav.insert(QStringLiteral("url"), url);
    QJsonObject tab{{QStringLiteral("threadId"), thread}, {QStringLiteral("tabId"), id}, {QStringLiteral("navStatus"), nav}};
    tabs.append(tab);
    emitEvent(tab, QStringLiteral("opened"), {{QStringLiteral("snapshot"), tab}});
    return tab;
  }

  // Whether one of the thread's tabs on the MC is at a loopback address at the port,
  // which preview_forward.ex's grant asks.
  bool tabAt(const QString& thread, int port) const {
    for (const QJsonObject& tab : tabs) {
      const QUrl at(tab.value(QLatin1String("navStatus")).toObject().value(QLatin1String("url")).toString());
      if (tab.value(QLatin1String("threadId")).toString() == thread && loopback(at) && portOf(at) == port) return true;
    }
    return false;
  }

  // The MC takes a page's held report, while its tab is there, saying nothing yet.
  bool take(const Held& call) {
    const QString tabId = call.rpc.payload.value(QLatin1String("tabId")).toString();
    const int index = indexOf(tabId);
    if (index < 0) return false;
    tabs[index].insert(QStringLiteral("navStatus"), call.rpc.payload.value(QLatin1String("navStatus")));
    // The MC is where the view is only once the view's last report is taken: while a later
    // one is still held, this one is a stale place the MC was put.
    const bool later = std::any_of(held.cbegin(), held.cend(), [&](const Held& other) {
      return other.rpc.method == QLatin1String("preview.reportStatus") && other.rpc.payload.value(QLatin1String("tabId")).toString() == tabId && other.view == call.view;
    });
    if (call.view == views && !later) reportedTabs.insert(tabId);
    else reportedTabs.remove(tabId);
    return true;
  }

  // Answers the held call, or refuses it.
  void answer(int at, bool ok) {
    const Held call = held.takeAt(at);
    const QString method = call.rpc.method;
    const QJsonObject payload = call.rpc.payload;
    const QString thread = payload.value(QLatin1String("threadId")).toString();
    if (method == QLatin1String("preview.forward") ? call.rpc.environment != kEnvironment || payload.value(QLatin1String("environmentId")).toString() != environmentOf(thread)
                                                   : call.rpc.environment != environmentOf(thread)) {
      misrouted.append(method + QLatin1Char(' ') + thread + QStringLiteral(" at ") + call.rpc.environment);
    }
    if (call.lost) {
      mc.refuse(call.rpc, QStringLiteral("MC unavailable: restarted"));
      return;
    }
    const int port = payload.value(QLatin1String("port")).toInt();
    // A page's report is taken while its tab is there.
    if (method == QLatin1String("preview.reportStatus")) {
      const int index = indexOf(payload.value(QLatin1String("tabId")).toString());
      if (index < 0) {
        mc.refuse(call.rpc, QStringLiteral("no such tab"));
        return;
      }
      take(call);
      emitEvent(tabs.at(index), QStringLiteral("navigated"), {{QStringLiteral("snapshot"), tabs.at(index)}});
      // Refused, it timed out: after the MC took it (web/socket.ex).
      if (!ok) mc.refuse(call.rpc, QStringLiteral("preview.reportStatus timed out"));
      else mc.reply(call.rpc, QJsonValue::Null);
      return;
    }
    // A size is taken while its tab is there.
    if (method == QLatin1String("preview.resize")) {
      const int index = indexOf(payload.value(QLatin1String("tabId")).toString());
      if (!ok || index < 0) {
        mc.refuse(call.rpc, QStringLiteral("no"));
        return;
      }
      tabs[index].insert(QStringLiteral("viewport"), payload.value(QLatin1String("viewport")));
      tabs[index].insert(QStringLiteral("updatedAt"), stamp());
      emitEvent(tabs.at(index), QStringLiteral("resized"), {{QStringLiteral("snapshot"), tabs.at(index)}});
      mc.reply(call.rpc, tabs.at(index));
      return;
    }
    if (!ok || (method == QLatin1String("preview.open") && tabs.size() >= kMaxTabs) ||
        (method == QLatin1String("preview.forward") && !tabAt(thread, port))) {
      mc.refuse(call.rpc, QStringLiteral("no"));
      return;
    }
    if (method == QLatin1String("preview.list")) {
      mc.reply(call.rpc, call.list);
    } else if (method == QLatin1String("preview.close")) {
      const int index = indexOf(payload.value(QLatin1String("tabId")).toString());
      if (index >= 0) emitEvent(tabs.takeAt(index), QStringLiteral("closed"));
      mc.reply(call.rpc, QJsonValue::Null);
    } else if (method == QLatin1String("preview.forward")) {
      granted.append({thread, port});
      mc.reply(call.rpc, QJsonObject{{QStringLiteral("port"), forwardPortOf(port)}});
    } else {
      const QJsonObject made = newTab(thread, payload.value(QLatin1String("url")).toString());
      userTabs.insert(made.value(QLatin1String("tabId")).toString());
      mc.reply(call.rpc, made);
    }
  }

  // The browser opens `url`: a waiting link it is. One that does not forward
  // opens as it is; one that does, through a forward granted for its thread
  // at its port (at 127.0.0.1 for an address), or as it is when the connected
  // MC is not here now, as ThreadPreviews asks again on the answer that opens
  // it. A link opened at once is taken first, so a waiting one is not taken
  // for it.
  void browsed(const QUrl& url) {
    const auto fits = [&](const Link& link) {
      if (url == link.url && (!link.forwards || !here)) return true;
      if (!link.forwards) return false;
      QUrl forwarded = link.url;
      forwarded.setPort(forwardPortOf(portOf(link.url)));
      if (!QHostAddress(forwarded.host()).isNull()) forwarded.setHost(QStringLiteral("127.0.0.1"));
      return url == forwarded && std::any_of(granted.cbegin(), granted.cend(), [&](const Forward& forward) {
               return forward.thread == link.thread && forward.port == portOf(link.url);
             });
    };
    for (const bool waiting : {false, true}) {
      for (qsizetype at = 0; at < links.size(); ++at) {
        if (links.at(at).forwards == waiting && fits(links.at(at))) {
          links.removeAt(at);
          return;
        }
      }
    }
    stray.append(url);
  }

  void check(const Model& model) {
    barrier();
    const QList<Row> now = rows();
    RC_ASSERT(modelTestFailures == 0);
    RC_ASSERT(misrouted.isEmpty());
    RC_ASSERT(stray.isEmpty());
    RC_ASSERT(std::all_of(links.cbegin(), links.cend(), [](const Link& link) { return link.forwards; }));
    // Once nothing is held, every link opened or said why not; one opened as
    // a tab of a thread no longer shown, or left since, may do neither.
    if (held.isEmpty()) {
      const auto shown = int(std::count_if(tabLinks.cbegin(), tabLinks.cend(), [&](const Link& link) { return link.thread == model.thread && !link.left; }));
      RC_ASSERT(int(links.size()) + shown <= linkErrors);
      RC_ASSERT(linkErrors <= int(links.size() + tabLinks.size()));
      links.clear();
      tabLinks.clear();
      linkErrors = 0;
    }
    linked.clear();
    RC_ASSERT(previews->property("count").toInt() == now.size());
    RC_ASSERT(now.size() == before.size() || countSignals > 0);
    RC_ASSERT(resets == 0 || now != before);  // a reset for nothing
    QSet<QString> ids;
    QString empty;
    for (const Row& row : now) {
      RC_ASSERT(threadOf.value(row.tabId) == model.thread);
      RC_ASSERT(!ids.contains(row.tabId));
      ids.insert(row.tabId);
      if (empty.isEmpty() && row.url.isEmpty()) empty = row.tabId;
      const auto was = std::find_if(before.cbegin(), before.cend(), [&](const Row& old) { return old.tabId == row.tabId; });
      if (was != before.cend() && *was == row) RC_ASSERT(!redrawn.contains(row.tabId));  // a repaint for nothing
    }
    RC_ASSERT(previews->emptyTab() == empty);
    // Only embedded is a tab asked to show, and only one of the thread shown.
    RC_ASSERT(model.embedded || showRequests.isEmpty());
    for (const QString& tabId : std::as_const(showRequests)) RC_ASSERT(threadOf.value(tabId) == model.thread);
    // A row that came, went or changed says so.
    for (const Row& row : now) {
      const auto was = std::find_if(before.cbegin(), before.cend(), [&](const Row& old) { return old.tabId == row.tabId; });
      if (was == before.cend() || !(*was == row)) RC_ASSERT(changed.contains(row.tabId));
    }
    for (const Row& row : before) {
      if (!ids.contains(row.tabId)) RC_ASSERT(changed.contains(row.tabId));
    }
    // The page reads its tab's row, and once every answer is in its view is
    // where the MC says (only embedded do pages show, and follow the MC).
    // One size at a time: the MC never holds two of the page's resizes.
    RC_ASSERT(std::count_if(held.cbegin(), held.cend(), [&](const Held& call) {
                return call.rpc.method == QLatin1String("preview.resize") && call.rpc.payload.value(QLatin1String("tabId")).toString() == page->tabId();
              }) <= 1);
    // One report at a time for a view of a tab: a reply to a report from before the page left
    // the tab and came back (another view) is not the answer to the one in flight, and sends
    // nothing beside it.
    for (const Held& call : std::as_const(held)) {
      if (call.rpc.method != QLatin1String("preview.reportStatus")) continue;
      RC_ASSERT(std::count_if(held.cbegin(), held.cend(), [&](const Held& other) {
                  return other.rpc.method == QLatin1String("preview.reportStatus") && other.view == call.view &&
                         other.rpc.payload.value(QLatin1String("tabId")) == call.rpc.payload.value(QLatin1String("tabId"));
                }) <= 1);
    }
    // A page waits on a size only while the MC holds it.
    if (page->resizing()) {
      RC_ASSERT(std::any_of(held.cbegin(), held.cend(), [&](const Held& call) {
        return call.rpc.method == QLatin1String("preview.resize") && call.rpc.payload.value(QLatin1String("tabId")).toString() == page->tabId();
      }));
    }
    // Away from the MC, nothing takes the page anywhere, and what it shows is
    // what the MC said last, not what it has now.
    // A size picked and unanswered is the one shown, whatever else was picked since.
    // (or, another window having resized the tab since the pick landed, the size the MC has,
    // or had before a restart the client has not heard of). A page whose tab went shows
    // the size still waiting on the MC, or fills.
    if (page->resizing()) {
      const QJsonObject fill{{QStringLiteral("_tag"), QStringLiteral("fill")}};
      const int at = indexOf(page->tabId());
      QJsonObject size = at < 0 ? QJsonObject() : tabs.at(at).value(QLatin1String("viewport")).toObject();
      if (size.isEmpty()) size = fill;
      const QJsonObject shown = QJsonObject::fromVariantMap(page->viewport());
      if (page->exists()) RC_ASSERT(shown == lastPick || shown == size || (at < 0 && shown == forgotten.value(page->tabId(), fill)));
      else RC_ASSERT(shown == lastPick || shown == fill);
    }
    RC_ASSERT(pulledWhileDown.isEmpty());
    RC_ASSERT(pulledBack.isEmpty());
    if (down) return;
    if (model.embedded && !page->tabId().isEmpty()) {
      const auto row = std::find_if(now.cbegin(), now.cend(), [&](const Row& shown) { return shown.tabId == page->tabId(); });
      RC_ASSERT(page->exists() == (row != now.cend()));
      if (row != now.cend()) {
        RC_ASSERT(page->url() == row->url);
        if (held.isEmpty() && !row->url.isEmpty() && previews->status() == QStringLiteral("ready")) RC_ASSERT(viewUrl == row->url);
        // Where the view's report put the MC's tab, it also has the status
        // the view ended on: a load finished while away is told again.
        if (held.isEmpty() && previews->status() == QStringLiteral("ready") && reportedTabs.contains(row->tabId)) {
          const int listed = indexOf(row->tabId);
          RC_ASSERT(listed >= 0);
          RC_ASSERT(tabs.at(listed).value(QLatin1String("navStatus")).toObject().value(QLatin1String("_tag")).toString() == QStringLiteral("Success"));
        }
        const int at = indexOf(row->tabId);
        if (held.isEmpty() && previews->status() == QStringLiteral("ready") && at >= 0) {
          QJsonObject size = tabs.at(at).value(QLatin1String("viewport")).toObject();
          if (size.isEmpty()) size = {{QStringLiteral("_tag"), QStringLiteral("fill")}};
          RC_ASSERT(!page->resizing());
          RC_ASSERT(QJsonObject::fromVariantMap(page->viewport()) == size);
        }
      }
    }
    if (!held.isEmpty() || !model.active || model.thread.isEmpty()) return;
    RC_ASSERT(previews->status() != QStringLiteral("loading"));
    if (previews->status() != QStringLiteral("ready")) return;
    QList<Row> want;
    for (const QJsonObject& tab : std::as_const(tabs)) {
      if (tab.value(QLatin1String("threadId")).toString() == model.thread) want.append(rowOf(tab));
    }
    RC_ASSERT(now == want);
  }
};

using Command = rc::state::Command<Model, Sut>;

// A step: what it does to the client or the MC, then the checks.
struct Step : Command {
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    sut.begin();
    act(next, sut);
    sut.check(next);
  }
  virtual void act(const Model& model, Sut& sut) const = 0;
};

// The page shows a tab (or none): its view starts where the MC's tab is.
struct SetPage : Step {
  QString tab = pick(QStringList(kTabs) << QString());
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    // The tab it shows already: nothing changes.
    if (tab == sut.page->tabId()) return;
    sut.page->setTabId(tab);
    sut.viewUrl = sut.page->url();
    ++sut.views;
  }
  void show(std::ostream& os) const override { os << "SetPage(" << tab.toStdString() << ")"; }
};

// The user picks a device size for the page (showing one of the thread's
// tabs first if it shows none): it shows at once, waiting on the MC. The size
// may be the one the tab has, which the MC answers without a change.
struct PageResize : Step {
  int size = *rc::gen::inRange(0, 3);
  int row = *rc::gen::inRange(0, 4);
  QJsonObject viewport() const {
    switch (size) {
    case 0:
      return {{QStringLiteral("_tag"), QStringLiteral("fill")}};
    case 1:
      return {{QStringLiteral("_tag"), QStringLiteral("preset")}, {QStringLiteral("width"), 375}, {QStringLiteral("height"), 667},
              {QStringLiteral("presetId"), QStringLiteral("iphone-se")}};
    default:
      return {{QStringLiteral("_tag"), QStringLiteral("freeform")}, {QStringLiteral("width"), 500}, {QStringLiteral("height"), 800}};
    }
  }
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    if (!sut.page->exists()) {
      const QList<Row> rows = sut.rows();
      if (rows.isEmpty()) return;
      sut.page->setTabId(rows.at(row % int(rows.size())).tabId);
      sut.viewUrl = sut.page->url();
      ++sut.views;
      if (!sut.page->exists()) return;
    }
    // One size at a time: a pick while the MC has not answered the last is
    // turned away, and the page keeps showing the one waiting (or, back on a
    // tab whose pick is still out, the size the MC has: check() asks which).
    const bool turnedAway = sut.page->resizing();
    const QJsonObject shown = QJsonObject::fromVariantMap(sut.page->viewport());
    sut.page->setViewport(viewport().toVariantMap());
    RC_ASSERT(sut.page->resizing());
    if (turnedAway) {
      RC_ASSERT(QJsonObject::fromVariantMap(sut.page->viewport()) == shown);
      return;
    }
    sut.lastPick = viewport();
    RC_ASSERT(QJsonObject::fromVariantMap(sut.page->viewport()) == sut.lastPick);
  }
  void show(std::ostream& os) const override { os << "PageResize(" << QJsonDocument(viewport()).toJson(QJsonDocument::Compact).toStdString() << ")"; }
};

// The user follows a link inside the page.
struct PageGo : Step {
  QString url = pick(kUrls.mid(1));
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    if (sut.page->exists()) sut.go(url);
  }
  void show(std::ostream& os) const override { os << "PageGo(" << url.toStdString() << ")"; }
};

// The user opens a thread (or the one shown moves on).
struct SetThread : Step {
  QString thread = pick(kThreads);
  void apply(Model& model) const override { model.thread = thread; }
  void act(const Model&, Sut& sut) const override {
    for (Sut::Link& link : sut.tabLinks) link.left = link.left || link.thread != thread;
    sut.previews->setThread(environmentOf(thread), thread, mcOf(thread));
  }
  void show(std::ostream& os) const override { os << "SetThread(" << thread.toStdString() << ")"; }
};

// Embedded, the tabs are followed while a thread shows (RightPanelController).
struct SetActive : Step {
  bool active = *rc::gen::arbitrary<bool>();
  void apply(Model& model) const override {
    if (!model.embedded) model.active = active;
  }
  void act(const Model& model, Sut& sut) const override { sut.previews->setActive(model.active); }
  void show(std::ostream& os) const override { os << "SetActive(" << active << ")"; }
};

struct Reload : Step {
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override { sut.previews->reload(); }
  void show(std::ostream& os) const override { os << "Reload"; }
};

// The user closes a tab: mostly one the list shows (the `row`th, wrapping), or any.
struct UserClose : Step {
  QString tab = pick(kTabs);
  int row = *rc::gen::inRange(-1, 3);
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    const QList<Row> rows = sut.rows();
    sut.previews->close(row < 0 || rows.isEmpty() ? tab : rows.at(row % rows.size()).tabId);
  }
  void show(std::ostream& os) const override {
    if (row < 0) os << "UserClose(" << tab.toStdString() << ")";
    else os << "UserClose(row " << row << ")";
  }
};

struct UserNewTab : Step {
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override { sut.previews->newTab(); }
  void show(std::ostream& os) const override { os << "UserNewTab"; }
};

// The user opens a link for the thread shown, from a reply or the address bar.
struct OpenLink : Step {
  QString url = pick(kLinks);
  void apply(Model&) const override {}
  void act(const Model& model, Sut& sut) const override {
    if (model.thread.isEmpty()) return;
    // Embedded, a dev server on the thread's machine opens in a tab.
    const bool remote = environmentOf(model.thread) != kEnvironment;
    if (model.embedded && loopback(QUrl(url)) && !(remote && sut.here)) {
      sut.tabLinks.append({model.thread, QUrl(url)});
    } else {
      sut.links.append({model.thread, QUrl(url), remote && loopback(QUrl(url)) && sut.here});
    }
    sut.opening = true;
    sut.previews->openAddress(url);
    sut.opening = false;
  }
  void show(std::ostream& os) const override { os << "OpenLink(" << url.toStdString() << ")"; }
};

// The connected MC is on this machine, or on another (as one reached over the network).
struct SetHere : Step {
  bool here = *rc::gen::arbitrary<bool>();
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    sut.here = here;
  }
  void show(std::ostream& os) const override { os << "SetHere(" << here << ")"; }
};

// The MC answers one held call (the `at`th, wrapping), or refuses it.
struct Answer : Step {
  int at = *rc::gen::inRange(0, 4);
  bool ok = *rc::gen::weightedElement<bool>({{4, true}, {1, false}});
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    if (sut.held.isEmpty()) return;
    // Any held call, a report included: the MC runs each call in a task of
    // its own (web/socket.ex), so reports are applied and answered in any order.
    const int index = at % int(sut.held.size());
    sut.answer(index, ok);
  }
  void show(std::ostream& os) const override { os << "Answer(" << at << (ok ? "" : ", refused") << ")"; }
};

// The MC answers everything it holds, and what those answers make the client ask:
// oldest first, or (`newest`) the last asked first.
struct AnswerAll : Step {
  bool newest = *rc::gen::arbitrary<bool>();
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    for (int round = 0; round < 8 && !sut.held.isEmpty(); ++round) {
      while (!sut.held.isEmpty()) sut.answer(newest ? int(sut.held.size()) - 1 : 0, true);
      sut.barrier();
    }
  }
  void show(std::ostream& os) const override { os << (newest ? "AnswerAll(newest first)" : "AnswerAll"); }
};

// An agent opens a tab in a thread.
struct McOpen : Step {
  QString thread = pick(kThreads);
  QString url = pick(kUrls);
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    if (sut.tabs.size() < kMaxTabs) sut.newTab(thread, url);
  }
  void show(std::ostream& os) const override { os << "McOpen(" << thread.toStdString() << ", " << url.toStdString() << ")"; }
};

// A tab goes to a page (or the same one again), or its page names itself.
struct McNavigate : Step {
  QString tab = pick(kTabs);
  QString url = pick(kUrls.mid(1));
  QString title = pick({QString(), QStringLiteral("App")});
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    const int at = sut.indexOf(tab);
    if (at < 0) return;
    sut.tabs[at].insert(QStringLiteral("navStatus"),
                        QJsonObject{{QStringLiteral("_tag"), QStringLiteral("Success")}, {QStringLiteral("url"), url}, {QStringLiteral("title"), title}});
    sut.reportedTabs.remove(tab);
    sut.emitEvent(sut.tabs.at(at), QStringLiteral("navigated"), {{QStringLiteral("snapshot"), sut.tabs.at(at)}});
  }
  void show(std::ostream& os) const override { os << "McNavigate(" << tab.toStdString() << ", " << url.toStdString() << ", " << title.toStdString() << ")"; }
};

// Another window (or an agent) resizes a tab, maybe to the size it has: the
// MC restamps it and says so all the same. This is no news about the tab's
// page, and not the end of a size the user's page is waiting on.
struct McResize : Step {
  QString tab = pick(kTabs);
  int size = *rc::gen::inRange(0, 3);
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    const int at = sut.indexOf(tab);
    if (at < 0) return;
    const QJsonObject viewport = size == 0   ? QJsonObject{{QStringLiteral("_tag"), QStringLiteral("fill")}}
                                 : size == 1 ? QJsonObject{{QStringLiteral("_tag"), QStringLiteral("freeform")}, {QStringLiteral("width"), 800}, {QStringLiteral("height"), 600}}
                                             : QJsonObject{{QStringLiteral("_tag"), QStringLiteral("freeform")}, {QStringLiteral("width"), 500}, {QStringLiteral("height"), 800}};
    sut.tabs[at].insert(QStringLiteral("viewport"), viewport);
    sut.tabs[at].insert(QStringLiteral("updatedAt"), sut.stamp());
    sut.emitEvent(sut.tabs.at(at), QStringLiteral("resized"), {{QStringLiteral("snapshot"), sut.tabs.at(at)}});
  }
  void show(std::ostream& os) const override { os << "McResize(" << tab.toStdString() << ", " << size << ")"; }
};

// A tab's page does not load.
struct McFail : Step {
  QString tab = pick(kTabs);
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    const int at = sut.indexOf(tab);
    if (at < 0) return;
    const QJsonObject nav = sut.tabs.at(at).value(QLatin1String("navStatus")).toObject();
    const QString url = nav.value(QLatin1String("url")).toString();
    sut.tabs[at].insert(QStringLiteral("navStatus"), QJsonObject{{QStringLiteral("_tag"), QStringLiteral("LoadFailed")},
                                                                 {QStringLiteral("url"), url},
                                                                 {QStringLiteral("description"), QStringLiteral("refused")}});
    // No longer where a report of the view's put it.
    sut.reportedTabs.remove(tab);
    sut.emitEvent(sut.tabs.at(at), QStringLiteral("failed"), {{QStringLiteral("url"), url}, {QStringLiteral("description"), QStringLiteral("refused")}});
  }
  void show(std::ostream& os) const override { os << "McFail(" << tab.toStdString() << ")"; }
};

// An agent closes a tab.
struct McClose : Step {
  QString tab = pick(kTabs);
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    const int at = sut.indexOf(tab);
    if (at >= 0) sut.emitEvent(sut.tabs.takeAt(at), QStringLiteral("closed"));
  }
  void show(std::ostream& os) const override { os << "McClose(" << tab.toStdString() << ")"; }
};

// The MC starts again: the connection drops with what it held unanswered, and
// the client reconnects to a new epoch, revisions from the start, its browser's
// tabs gone (or, `keep`, some still open in another MC's browser).
struct McRestart : Step {
  bool keep = *rc::gen::arbitrary<bool>();
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    if (sut.down) return;
    QSignalSpy ready(sut.client.get(), &McClient::readyChanged);
    RC_ASSERT(sut.mc.connected());
    sut.mc.drop();
    sut.held.clear();
    sut.epoch = QStringLiteral("epoch-%1").arg(sut.epoch.mid(6).toInt() + 1);
    sut.revision = 0;
    if (!keep) sut.tabs.clear();
    RC_ASSERT(halc2::prop::until([&] { return !ready.isEmpty() && ready.last().first().toBool(); }, 1000));
  }
  void show(std::ostream& os) const override { os << "McRestart(" << (keep ? "tabs kept" : "tabs gone") << ")"; }
};

// The thread's MC starts again behind the connected one, the connection
// staying up: what it was running fails when answered, its revisions start
// again in a new epoch, its browser's tabs gone (or, `keep`, some still
// open), and the client hears of it from the next event, an agent opening a
// tab in the thread shown.
struct McRestartBehind : Step {
  bool keep = *rc::gen::arbitrary<bool>();
  QString url = pick(kUrls);
  void apply(Model&) const override {}
  void act(const Model& model, Sut& sut) const override {
    if (sut.down || model.thread.isEmpty()) return;
    for (Sut::Held& call : sut.held) call.lost = true;
    sut.epoch = QStringLiteral("epoch-%1").arg(sut.epoch.mid(6).toInt() + 1);
    sut.revision = 0;
    if (!keep) {
      for (const QJsonObject& tab : std::as_const(sut.tabs)) {
        const QJsonObject size = tab.value(QLatin1String("viewport")).toObject();
        sut.forgotten.insert(tab.value(QLatin1String("tabId")).toString(), size.isEmpty() ? QJsonObject{{QStringLiteral("_tag"), QStringLiteral("fill")}} : size);
      }
      sut.tabs.clear();
    }
    if (sut.tabs.size() < kMaxTabs) sut.newTab(model.thread, url);
  }
  void show(std::ostream& os) const override { os << "McRestartBehind(" << (keep ? "tabs kept" : "tabs gone") << ", " << url.toStdString() << ")"; }
};

// The connection goes down (a LAN or Tailscale blip) with what the MC held
// unanswered, and stays down, the MC taking no new one, until McUp. The MC
// may have taken the first `taken` of the page's reports it held: the drop
// lost their events and answers, not what they did.
struct McDown : Step {
  int taken = *rc::gen::inRange(0, 3);
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    if (sut.down) return;
    sut.down = true;
    int left = taken;
    for (const Sut::Held& call : std::as_const(sut.held)) {
      if (left > 0 && call.rpc.method == QLatin1String("preview.reportStatus") && sut.take(call)) {
        ++sut.revision;
        --left;
      }
    }
    sut.mc.stopAccepting();
    sut.mc.drop();
    sut.held.clear();
    RC_ASSERT(halc2::prop::until([&] { return !sut.client->isReady(); }, 1000));
  }
  void show(std::ostream& os) const override { os << "McDown(" << taken << " taken)"; }
};

// The connection comes back, to the same MC.
struct McUp : Step {
  void apply(Model&) const override {}
  void act(const Model&, Sut& sut) const override {
    if (!sut.down) return;
    sut.mc.startAccepting();
    RC_ASSERT(halc2::prop::until([&] { return sut.client->isReady(); }, 1000));
    sut.down = false;
  }
  void show(std::ostream& os) const override { os << "McUp"; }
};

}  // namespace

class TimelinePreviewsProp : public QObject {
  Q_OBJECT

private slots:
  void initTestCase() { previousHandler = qInstallMessageHandler(countModelTestFailures); }
  void cleanupTestCase() { qInstallMessageHandler(previousHandler); }

  void previews() {
    QVERIFY(rc::check("the previews list is the MC's tabs of the thread shown, redrawn only where they changed, a link opens where it should, "
                          "and a tab's page is where the MC says", [] {
      Model model;
      Sut sut;
      // Whether this desktop has the in-app browser, for as long as it runs.
      model.embedded = *rc::gen::arbitrary<bool>();
      model.active = model.embedded;
      sut.previews->setEmbedded(model.embedded);
      sut.previews->setActive(model.active);
      rc::state::check(model, sut,
                       rc::state::gen::execOneOfWithArgs<SetThread, SetActive, SetPage, PageGo, PageResize, PageResize, Reload, UserClose, UserClose, UserNewTab,
                                                         OpenLink, OpenLink, SetHere, Answer, Answer, AnswerAll, AnswerAll, McOpen, McOpen,
                                                         McNavigate, McNavigate, McResize, McResize, McFail, McClose, McRestart,
                                                         McRestartBehind, McRestartBehind, McRestartBehind, McDown, McDown, McUp, McUp>());
    }));
  }
};

HAL_C2_PROP_MAIN(TimelinePreviewsProp)
#include "tst_TimelinePreviewsProp.moc"
