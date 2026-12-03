#pragma once

#include <QJsonObject>
#include <QJsonValue>
#include <QList>
#include <QPair>
#include <QString>
#include <optional>

// The snapshot plugin's settings as the capture controller reads them: the
// MC's listing of the plugin (PluginEntry), with what this device has saved
// but not yet seen listed laid over it, and the one-time take-over of the
// device's old snapShot* rows. The desktop's is
// apps/desktop-ljos/shell/src/snap_shot/plugin_settings.rs.

// Settings saved to the plugin whose listing has yet to show them, on one MC.
// A save is a round trip and the page reads what it just wrote; once the MC
// answers, the listing governs again, so a later change from another client
// is seen and is never written back over.
class SnapShotPendingSettings {
public:
  // What `key` reads on `environment` while a save of it is out.
  std::optional<QJsonValue> value(const QString& environment, const QString& key) const;
  bool isEmpty() const { return m_values.isEmpty(); }
  // Notes a save of `key` on `environment`, whose listing's settings are
  // `listed`: the attempt to answer, and the whole settings to send.
  QPair<quint64, QJsonObject> save(const QString& environment, const QString& key, const QJsonValue& value,
                                   const QJsonObject& listed);
  // The MC answered save `attempt` on `environment`, whose listing's settings
  // are now `listed` (none: not listed). A refusal hands back to the listing
  // at once; an older attempt's answer says nothing the newest will not.
  void answered(const QString& environment, quint64 attempt, bool ok, const std::optional<QJsonObject>& listed);
  // `environment`'s listing now says `listed` (none: the plugin is not listed there).
  void listed(const QString& environment, const std::optional<QJsonObject>& listed);

private:
  void settle(const std::optional<QJsonObject>& listed);

  QString m_environment;
  // The newest save; only its answer counts, as it carries every value.
  quint64 m_attempt = 0;
  QJsonObject m_values;
  // The listed settings when the newest save was confirmed: a listing that
  // differs from them is one from after the save.
  std::optional<QJsonObject> m_confirmed;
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

// The settings the take-over saves: the listed ones, with each old row's value
// (`legacy`, by the plugin's key) for a key nothing was saved to (`saved`, as
// takesOver reads it). A value saved on the plugin wins, its default included.
QJsonObject takenOver(const QJsonObject& entry, const QJsonObject& saved, const QList<QPair<QString, QJsonValue>>& legacy);

}  // namespace snapShotPlugin
