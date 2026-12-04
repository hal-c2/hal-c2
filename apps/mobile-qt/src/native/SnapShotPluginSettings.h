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

// Settings saved to the plugin whose save has yet to be answered, on one MC.
// A save is a round trip and the page reads what it just wrote until the MC
// answers; the MC lists a change before it answers the save that made it, so
// from the answer on the listing governs, and a later change from another
// client is seen and never written back over.
//
// One save is out at a time, carrying only the keys changed since the last one
// (the MC merges a save over what it holds): the MC handles requests
// concurrently, so two saves out at once could land in either order. That
// holds across MCs too: a save on another MC waits for the one out.
class SnapShotPendingSettings {
public:
  // A save to send to `environment` (plugins.saveSettings with `settings`),
  // answered as `attempt`.
  struct Save {
    QString environment;
    quint64 attempt = 0;
    QJsonObject settings;
  };

  // What `key` reads on `environment` while a save of it is out.
  std::optional<QJsonValue> value(const QString& environment, const QString& key) const;
  bool isEmpty() const { return m_values.isEmpty(); }
  // Notes a save of `key` on `environment`: the save to send now, unless one
  // is out, when it goes with the next.
  std::optional<Save> save(const QString& environment, const QString& key, const QJsonValue& value);
  // The MC answered save `attempt` on `environment`, taking it or not: its
  // keys read the listing again, unless changed since. The save to send next
  // (on the MC saved to now), if anything changed meanwhile.
  std::optional<Save> answered(const QString& environment, quint64 attempt);
  // `environment` no longer lists the plugin: nothing saved there shows, and
  // nothing queued is sent.
  void unlisted(const QString& environment);

private:
  std::optional<Save> next();

  QString m_environment;
  // Every value saved and not yet answered: what the page reads.
  QJsonObject m_values;
  // What changed since the save that is out was sent: the next save.
  QJsonObject m_queued;
  // The save that is out: its MC, attempt and the keys it carries.
  struct Sending {
    QString environment;
    quint64 attempt = 0;
    QStringList keys;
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
