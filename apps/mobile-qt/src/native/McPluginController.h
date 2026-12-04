#pragma once

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QObject>
#include <QSet>
#include <QVariantList>
#include <QVariantMap>

#include "NativeController.h"

class McClient;
class ShellBridge;
class ShellStore;

// The plugins each environment's MC runs (packages/contracts plugin.ts), and
// their UI parts. Every online environment's `plugins` shape is followed; the
// files a plugin's manifest names (pages, thread looks, slots, its settings
// page, icon and screenshots) are fetched with `plugins.file` and kept under
// the cache by environment, plugin and revision, so a new version is loaded
// from its own files and an unchanged one is not fetched again.
//
// Publishes `mcPlugins`: {environments [{id, label, plugins [PluginEntry +
// {iconUrl, screenshotUrls [{url, caption}], settingsPageUrl, checking, filesError
// (why one of its files could not be fetched; a restart asks again)}]}], pages [{key
// ("<plugin>/<page>"), pluginId, pageId, title, iconUrl, url, error,
// environments [ids]}], one per page whatever runs it, threadKinds
// {"<environment>/<plugin>/<kind>": {label, rowMark, header}} of running
// plugins, slots [{slot, url, pluginId, environment, order}]}. A page's `url`
// is empty while its file is on its way; `error` says why it never will be.
//
// Actions: `mcPlugins.enable {environment, id}` (asks for the permissions the
// plugin wants first, and enables it only with them), `mcPlugins.disable`,
// `mcPlugins.restart`, `mcPlugins.compile` (compiles a package's MC code without
// enabling it; the result comes back as the entry's `compileCheck`, and `checking`
// is true meanwhile); what the MC refuses is toasted.
//
// UI parts reach their MC part through the `McPlugins` singleton:
// call(...) answers with `answered`, and watch(...) follows a topic with
// `published` until unwatch(...) (PluginContext.qml wraps both). Settings are
// saved with saveSettings(...), answered the same way, so the page that saves
// them can show what the plugin refuses.
class McPluginController : public QObject, public NativeController {
  Q_OBJECT

public:
  McPluginController(ShellBridge* bridge, McClient* client, ShellStore* store, QObject* parent = nullptr);

  void activate() override;
  bool handle(const QString& action, const QVariant& payload) override;

  // Where fetched files are kept (`<cache>/mc-plugins`).
  void setCacheDir(const QString& dir) { m_cacheDir = dir; }
  // The published pages, for the window's tabs.
  QVariantList pages() const { return m_pages; }
  // Whether the threads plugin `id` keeps out of the sidebar stay out: while it
  // runs on `environment`, or until that environment's plugins are known. Once
  // the plugin stops or goes, its threads are listed like any other.
  bool keepsUnlisted(const QString& environment, const QString& id) const;
  // One environment's listing of plugin `id` (PluginEntry), for a native
  // handler of a plugin contribution (the snapshot plugin's global shortcut
  // is this client's to hold): empty while that environment's plugins are
  // not known, or when it has no such plugin.
  QJsonObject pluginEntry(const QString& environment, const QString& id) const;
  // Whether `environment`'s plugins are known: it listed them, and is online.
  bool pluginsKnown(const QString& environment) const { return m_plugins.contains(environment); }
  // Whether plugin `id` runs on any environment: what a core entry point the
  // plugin owns (a command, a settings row) follows.
  bool isRunning(const QString& id) const;
  // Whether plugin `id`'s part for `slot` is loaded on any environment: what a
  // core entry point that opens that part follows, as a plugin can run while its
  // part could not be fetched.
  bool slotReady(const QString& id, const QString& slot) const;

  // Asks plugin `id` on `environment` (`plugins.call`); the answer comes as
  // `answered(request, result, error)`.
  Q_INVOKABLE int call(const QString& environment, const QString& id, const QString& method, const QVariant& input);
  // Saves plugin `id`'s settings on `environment` (`plugins.saveSettings`); the
  // answer comes as `answered`.
  Q_INVOKABLE int saveSettings(const QString& environment, const QString& id, const QVariantMap& settings);
  // Follows what plugin `id` publishes on `topic`, as `published(watch, value)`.
  // Watches of one topic share one subscription, and a later one is given the
  // last value at once, so a part repeated per row costs one topic's traffic.
  Q_INVOKABLE int watch(const QString& environment, const QString& id, const QString& topic);
  Q_INVOKABLE void unwatch(int watch);

signals:
  void pagesChanged();
  // What keepsUnlisted answers has changed.
  void runningChanged();
  // The published slot parts changed: what slotReady answers may have.
  void slotsChanged();
  // An environment's listing came or went: what pluginEntry answers may have
  // changed.
  void listingChanged();
  // `environment` sent a listing, or its plugins were dropped: emitted for
  // each, in the order the MC sent them, before listingChanged.
  void listed(const QString& environment);
  void answered(int request, const QVariant& result, const QString& error);
  void published(int watch, const QVariant& value);

private:
  // One `plugin` shape the UI parts follow, and the watches that share it.
  struct Topic {
    int subscription = -1;
    QSet<int> watches;
    QVariant last;
    bool known = false;
  };

  // One plugin's files at one revision.
  struct Files {
    QString revision;
    bool runs = false;
    QHash<QString, QString> urls;    // path → local file URL
    QHash<QString, QString> errors;  // path → why it could not be fetched
    QSet<QString> pending;
  };

  void follow();
  // The MC refused the `plugins` shape asked as `ask`: it did not know the
  // environment then.
  void refused(const QString& environment, int ask);
  void fetch(const QString& environment, const QJsonObject& entry);
  // Asks again for the files of plugin `id` on `environment` that could not be
  // fetched: a restart is the way out its failure offers, and the MC lists a
  // restarted plugin as it was.
  void retry(const QString& environment, const QString& id);
  QString cachePath(const QString& environment, const QString& id, const QString& revision, bool runs, const QString& path) const;
  void publish();
  void noteRunning();
  QString label(const QString& environment) const;
  void enable(const QString& environment, const QString& id);
  void request(const QString& environment, const QString& method, const QJsonObject& input, const QString& failed);
  // Calls `method`, answered as `answered(request, ...)`.
  int ask(const QString& environment, const QString& method, const QJsonObject& input);

  ShellBridge* m_bridge;
  McClient* m_client;
  ShellStore* m_store;
  bool m_active = false;
  QString m_cacheDir;
  // An environment's `plugins` shape, and the store's roster when it was asked.
  struct Followed {
    int subscription = 0;
    quint64 roster = 0;
    int ask = 0;
  };
  QHash<QString, Followed> m_subscriptions;  // environment → its `plugins` shape
  // Environment → the roster its refused shape was asked at; asked again once
  // the roster moves (the cluster has news of its members), not before.
  QHash<QString, quint64> m_refused;
  int m_nextAsk = 1;
  QHash<QString, QJsonArray> m_plugins;    // environment → PluginEntry[]
  QHash<QString, QSet<QString>> m_running;  // environment → ids of the plugins running on it
  QSet<QString> m_checking;                // "<environment>/<id>" of the compile checks under way
  QHash<QString, Files> m_files;           // "<environment>/<id>" → files
  QHash<QString, Topic> m_topics;          // "<environment>/<id>/<topic>" → its subscription
  QHash<int, QString> m_watches;           // watch → its topic
  int m_nextWatch = 1;
  int m_nextRequest = 1;
  QVariantList m_pages;
  QVariantList m_slots;                    // the published slot parts
  QHash<QString, QString> m_pageUrls;      // page key → the url its tab shows
};
