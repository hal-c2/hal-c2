#pragma once

#include <QJsonObject>
#include <QJsonValue>
#include <QList>
#include <QPair>
#include <QString>
#include <QStringList>
#include <optional>

// The snapshot plugin's settings as the capture controller reads them: the
// MC's listing of the plugin (PluginEntry), with what this device has saved
// but not yet heard answered laid over it, and the one-time take-over of the
// device's old snapShot* rows. The desktop's is
// apps/desktop-ljos/shell/src/snap_shot/plugin_settings.rs.

// Settings saved to the plugin that the MC's listing does not show yet, on
// one MC. A save is a round trip and the page reads what it just wrote until
// the listing shows it.
//
// The MC answers a save and lists the change from different processes, so
// either can come first. A save the MC took shows what its answer says the MC
// holds until a listing shows that too: the listing the save set off shows
// exactly that, and that one listing may have come before the answer, so what
// the listings showed while the save was out is kept. From that listing on the
// listing governs: a later change from another client is listed after it, so
// it is seen and never written back over. A refused save changed nothing, and
// its keys read the listing at once.
//
// One save is out at a time, carrying only the keys changed since the last one
// (the MC merges a save over what it holds): the MC handles requests
// concurrently, so two saves out at once could land in either order. The next
// waits for the listing of the one out too, so none of this device's older
// listings can follow it. That holds across MCs: a save on another MC waits
// for the one out.
class SnapShotPendingSettings {
public:
  // A save to send to `environment` (plugins.saveSettings with `settings`),
  // answered as `attempt`.
  struct Save {
    QString environment;
    quint64 attempt = 0;
    QJsonObject settings;
  };

  // What `key` reads on `environment` until the listing shows it.
  std::optional<QJsonValue> value(const QString& environment, const QString& key) const;
  // Whether nothing saved is waiting on the MC.
  bool isEmpty() const { return m_values.isEmpty() && m_queued.isEmpty() && !m_sending; }
  // Notes a save of `key` on `environment`, to go with the next save (next).
  void save(const QString& environment, const QString& key, const QJsonValue& value);
  // Queues the take-over of the device's old rows (`settings`, by the plugin's
  // key) on `environment`, leaving out a key saved since that the listing does
  // not show yet, as a later save of a key it carries replaces it: what the
  // user chose wins. The save that carries it, or none when it carries nothing.
  std::optional<quint64> takeOver(const QString& environment, const QJsonObject& settings);
  // The save that carries what was last saved of `key` on `environment`, while
  // it is unanswered.
  std::optional<quint64> carrier(const QString& environment, const QString& key) const;
  // Whether save `attempt` on `environment` is still to be answered: out, or
  // queued to go next.
  bool waiting(const QString& environment, quint64 attempt) const;
  // The MC answered save `attempt` on `environment`: `taken` holds the
  // plugin's settings as the MC holds them after taking it, none when it
  // refused it.
  void answered(const QString& environment, quint64 attempt, const std::optional<QJsonObject>& taken);
  // `environment` listed the plugin with `settings`; told of every listing, in
  // the order the MC sent them. Whether it settled the save out, so what reads
  // the settings may have changed and the next save may go.
  bool listed(const QString& environment, const QJsonObject& settings);
  // `environment` no longer lists the plugin: nothing saved there shows, and
  // nothing queued is sent.
  void unlisted(const QString& environment);
  // The save to send now: what is queued, once the save out is answered and
  // listed.
  std::optional<Save> next();
  // The MC the save out went to, until a listing shows it.
  std::optional<QString> sendingTo() const;

private:
  // Saves on another MC start afresh there. The save out, unanswered, still
  // holds the next back; answered, nothing waits on its listing.
  void on(const QString& environment);
  // The keys of a save the listing governs again, unless saved since.
  void settle(const QJsonObject& keys);

  QString m_environment;
  // What the page reads in place of the listing.
  QJsonObject m_values;
  // What changed since the save that is out was sent: the next save.
  QJsonObject m_queued;
  // The save out, from when it is sent until a listing shows it.
  struct Sending {
    QString environment;
    quint64 attempt = 0;
    QJsonObject sent;
    // What the MC holds of the keys sent, once it answered taking them.
    std::optional<QJsonObject> taken;
    // What each listing heard before the answer showed of the keys sent.
    QList<QJsonObject> heard;
    // The MC dropped the plugin while the save was out.
    bool dropped = false;

    QJsonObject of(const QJsonObject& settings) const;
    static bool shown(const QJsonObject& listed, const QJsonObject& taken);
  };
  std::optional<Sending> m_sending;
  quint64 m_attempt = 0;
};

namespace snapShotPlugin {

// Whether the device's old rows go to the plugin `entry` lists, whose saved
// settings are `saved`: only a plugin never turned on on its MC (nothing it
// asks for was ever granted) that could be now. One the user turned off keeps
// its grants, and one whose capture switch was saved off says the user chose,
// so neither is turned on from here.
//
// `saved` is the plugin's settings in the MC's settings document
// (`plugins.snapshot.settings`): what was saved, without the declared
// defaults the listing fills in, so a saved default is told from none.
bool takesOver(const QJsonObject& entry, const QJsonObject& saved);

// The settings the take-over saves: each old row's value (`legacy`, by the
// plugin's key) for a key nothing was saved to (`saved`, as takesOver reads
// it). The MC merges them over what it holds, so a value saved on the plugin,
// its default included, stays as it is whatever an older listing shows.
QJsonObject takenOver(const QJsonObject& saved, const QList<QPair<QString, QJsonValue>>& legacy);

}  // namespace snapShotPlugin
