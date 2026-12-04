#pragma once

#include <QAbstractListModel>
#include <QJsonObject>
#include <QSet>
#include <QString>
#include <QUrl>

#include "PreviewHistory.h"

#include <functional>
#include <optional>
#include <utility>

class McClient;

// The Previews tab: a thread's browser tabs as the MC keeps them
// (`preview.list`), each opened in the user's browser rather than embedded.
// While shown it follows the MC's `preview` events (the MC serving the
// thread's environment).
//
// close(tabId) is `preview.close`: the row goes at once and stays gone while
// the close is in flight; a close that fails brings it back where it was.
//
// newTab() is `preview.open` with no address: an empty tab the user fills
// from `suggestions`: the web servers
// listening on the MC's machine (its `localServers` shape, followed only
// while the list shows), the project's configured preview addresses and the
// pages this device visited last in the project's tabs (PreviewHistory: each
// page a tab of the thread shown loads, whether or not the tab is drawn). navigate(tabId, url) is `preview.navigate`,
// and opens the page in the browser.
//
// A page opens with openAddress(): a dev server's loopback address on a
// thread of another cluster MC opens through the port the connected MC
// forwards to it (`preview.forward`), its path, query and fragment kept. The
// thread's MC forwards only a port one of its tabs names, so an address no tab
// names (a link in a reply) opens a tab for it first.
//
// Embedded (setEmbedded, the desktop with its in-app browser): each tab is a
// page in the panel (BrowserPage) rather than the user's browser. The tabs
// are followed while a thread shows at all, so one an agent or another
// window opens appears; the MC's machine's servers only while `suggesting`.
// navigate() points the tab at the page without opening it elsewhere, and a
// dev server's address (openAddress) opens in a tab of its own, or the one
// already showing it (showRequested). A page reports how it loads
// (report, `preview.reportStatus`) and the size it is shown at (resizeTab).
class ThreadPreviews : public QAbstractListModel {
  Q_OBJECT
  Q_PROPERTY(int count READ rowCount NOTIFY countChanged)
  // idle, loading, ready or failed: the list itself, not its tabs.
  Q_PROPERTY(QString status READ status NOTIFY statusChanged)
  Q_PROPERTY(QString message READ message NOTIFY statusChanged)
  // What an empty tab offers: [{url, label, kind, title, detail}], kind
  // "server", "configured" or "recent", a recent page also with `visitedAt`
  // (ms since the epoch); each page once, whatever its anchor.
  Q_PROPERTY(QVariantList suggestions READ suggestions NOTIFY suggestionsChanged)
  // The first tab with no page yet (what `suggestions` would fill), or "".
  Q_PROPERTY(QString emptyTab READ emptyTab NOTIFY emptyTabChanged)

public:
  enum Role {
    TabIdRole = Qt::UserRole + 1,
    UrlRole,
    // The page's title, or its URL while it has none.
    TitleRole,
    // idle, loading, loaded or failed.
    StatusRole,
    // Why the page failed to load, or empty.
    ProblemRole,
  };

  using Notify = std::function<void(const QString& type, const QString& title, const QString& description)>;
  using Open = std::function<void(const QUrl& url)>;
  // The device's PreviewHistory as it keeps it (toVariant): read, and written.
  using History = std::function<QVariant()>;
  using Keep = std::function<void(const QVariant& history)>;
  // Whether the MC the shell is connected to runs on this machine.
  using Here = std::function<bool()>;
  static constexpr int maxRecents = 10;

  ThreadPreviews(McClient* client, Notify notify, Open open, QObject* parent = nullptr);
  ~ThreadPreviews() override;

  // The thread shown, and the MC whose events carry its tabs (empty when
  // none does).
  void setThread(const QString& environmentId, const QString& threadId, const QString& mc);
  QString environmentId() const { return m_environment; }
  QString threadId() const { return m_thread; }
  // Loads and follows while shown; forgets nothing when hidden.
  void setActive(bool active);
  // Pages open in the app's own browser (above).
  void setEmbedded(bool embedded);
  bool embedded() const { return m_embedded; }
  // Embedded, the MC's machine's servers are followed only while an empty
  // tab or the overview offers them.
  void setSuggesting(bool suggesting);
  // The preview addresses the thread's project configures (its scripts' previewUrl).
  void setConfigured(const QStringList& urls);
  void setHistory(History read, Keep write);
  // The project the thread is in, whose history the suggestions show and visits join.
  void setProject(const QString& project);
  // Only a connected MC on this machine forwards to this machine's loopback;
  // without one every MC counts as here.
  void setConnectedHere(Here here) { m_connectedHere = std::move(here); }
  QVariantList suggestions() const;
  QString emptyTab() const;

  QString status() const { return m_status; }
  QString message() const { return m_message; }

  Q_INVOKABLE void reload();
  // Opens the tab's page in the browser.
  Q_INVOKABLE void open(const QString& tabId);
  // Takes the page off the project's recent pages.
  Q_INVOKABLE void forget(const QString& url);
  Q_INVOKABLE void close(const QString& tabId);
  // An empty tab on the MC.
  Q_INVOKABLE void newTab();
  // Points the tab at `url` and opens the page in the browser.
  Q_INVOKABLE void navigate(const QString& tabId, const QString& url);
  // Opens `url` in the browser, for the thread: through the connected MC's
  // forward when it is a dev server on the thread's machine, another MC's.
  Q_INVOKABLE void openAddress(const QString& url);
  // Opens the page in a browser tab of the thread, wherever its address is.
  void openPage(const QUrl& url);
  // Whether embedded openAddress shows `url` in a tab here: a dev server's
  // (loopback) web address.
  static bool opensHere(const QUrl& url);
  // Embedded: shows the tab in the panel (showRequested).
  Q_INVOKABLE void show(const QString& tabId);
  // The tab as the MC last said, or {} when there is none.
  QJsonObject tab(const QString& tabId) const;
  // The kind of MC event ("navigated", "resized", ...) that last changed the
  // tab, empty when a list did: what a page reads to tell a report's echo from
  // news that is not about its address.
  QString lastEvent(const QString& tabId) const { return m_lastEvent.value(tabId); }
  // Why the MC did not take a report: it said no (Refused), the connection
  // was down so it never went (Unsent), or the answer did not come (the
  // connection dropped, the cluster member was unreachable, the call timed
  // out), so the MC may have it anyway (Dropped). Heard: it took it.
  enum class Unheard { Refused, Unsent, Dropped, Heard };
  // What the page showing the tab did: `preview.reportStatus`, navStatus a
  // PreviewNavStatus. `unheard` runs when the call is answered, with why not
  // when the MC did not say it took it; false (and it never runs) when no
  // call was made.
  bool report(const QString& tabId, const QJsonObject& navStatus, bool canGoBack, bool canGoForward,
              std::function<void(Unheard)> unheard = {});
  // The size the tab's page is shown at: `preview.resize`, viewport a
  // PreviewViewportSetting. `done` runs once the MC answers, with why it
  // refused; the tab changes with the MC's event.
  void resizeTab(const QString& tabId, const QJsonObject& viewport, std::function<void(const std::optional<QString>&)> done = {});

  int rowCount(const QModelIndex& parent = QModelIndex()) const override;
  QVariant data(const QModelIndex& index, int role) const override;
  QHash<int, QByteArray> roleNames() const override;

signals:
  void countChanged();
  void statusChanged();
  void suggestionsChanged();
  void emptyTabChanged();
  // The MC said something new of the tab, or it went.
  void tabChanged(const QString& tabId);
  // The MC listed the thread's tabs (on showing, a reload, a reconnect); the
  // rows that changed said so first.
  void listed();
  // Embedded: the tab is to be shown: the user asked (show, newTab,
  // openAddress), or someone opened it just now (an agent, another window).
  void showRequested(const QString& tabId);

private:
  void follow();
  void unfollow();
  void followServers();
  void unfollowServers();
  bool wantsServers() const { return m_active && (!m_embedded || m_suggesting); }
  bool forwards(const QUrl& url, const QString& environmentId, const QString& threadId, const QString& mc) const;
  void openFor(const QUrl& url, const QString& environmentId, const QString& threadId, const QString& mc);
  // openFor through one of `tabs` at the url's port, or a tab opened for it.
  void openThroughTab(const QUrl& url, const QString& environmentId, const QString& threadId, const QString& mc,
                      const QList<QJsonObject>& tabs);
  void onEvent(const QJsonObject& event);
  // Keeps a tab being closed as `event` leaves it; whether it was one.
  bool followClosing(const QJsonObject& event);
  // Files the pages the snapshots show under the project: as visits when the
  // tabs `loaded` them just now, else as PreviewHistory::seen.
  void remember(const QList<QJsonObject>& snapshots, bool loaded);
  void keep(const std::function<bool(PreviewHistory&)>& change);
  void setStatus(const QString& status, const QString& message = {});
  int rowOf(const QString& tabId) const;
  void upsert(const QJsonObject& snapshot);
  void remove(const QString& tabId);

  McClient* m_client;
  Notify m_notify;
  Open m_open;
  Here m_connectedHere;
  QString m_environment;
  QString m_thread;
  QString m_mc;
  bool m_active = false;
  bool m_embedded = false;
  bool m_suggesting = false;
  int m_subscription = -1;
  // Replies for another thread (or an older load) are dropped.
  int m_generation = 0;
  // A report found the thread's environment out of reach; its next event relists.
  bool m_unreached = false;
  QString m_epoch;
  qint64 m_revision = -1;
  QList<QJsonObject> m_rows;
  QHash<QString, QString> m_lastEvent;
  // A tab being closed: as its events have left it, and the tabs before it in
  // the MC's order (as the rows had them when it closed, or as a list since
  // read them), to bring it back among them if the MC refuses.
  struct Closing {
    QJsonObject snapshot;
    QSet<QString> before;
  };
  // Tabs being closed: their events do not bring them back. One the MC closes
  // meanwhile is forgotten.
  QHash<QString, Closing> m_closing;
  // A list is on its way; the thread's events since it was asked for, which it may predate.
  bool m_listing = false;
  QList<QJsonObject> m_early;
  int m_servers = -1;
  // The MC's machine's web servers: {url, processName}.
  QList<QJsonObject> m_serverList;
  QStringList m_configured;
  History m_readHistory;
  Keep m_writeHistory;
  QString m_project;
  // The newest `updatedAt` the thread's MC sent, ms: when a page taken off was taken off.
  qint64 m_newestStamp = 0;
  QString m_status = QStringLiteral("idle");
  QString m_message;
};
