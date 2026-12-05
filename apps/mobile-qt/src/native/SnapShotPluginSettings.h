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
// either can come first. Every save the MC takes moves the plugin's
// settingsRevision on, and the answer and every listing carry it: the listing
// at the answer's revision or later shows the save, and an older one, however
// its values read, does not. A save the MC took shows what its answer says the
// MC holds until such a listing; from it on the listing governs, so a later
// change from another client is seen and never written back over. A refused
// save changed nothing, and its keys read the listing at once.
//
// One save is out at a time, carrying only the keys changed since the last one
// (the MC merges a save over what it holds): the MC handles requests
// concurrently, so two saves out at once could land in either order. The next
// waits for the listing of the one out too, so none of this device's older
// listings can follow it. That holds across MCs: a save on another MC waits
// for the one out. The take-over of the device's old rows goes as a save of
// its own (fillMissing), which the MC takes only for keys it holds nothing
// for, so a save another client made since cannot be written over.
class SnapShotPendingSettings {
public:
  // A save to send to `environment` (plugins.saveSettings with `settings`,
  // filling only missing keys when `fill`), answered as `attempt`.
  struct Save {
    QString environment;
    quint64 attempt = 0;
    QJsonObject settings;
    bool fill = false;
  };

  // What `key` reads on `environment` until the listing shows it.
  std::optional<QJsonValue> value(const QString& environment, const QString& key) const;
  // Whether nothing saved is waiting on the MC.
  bool isEmpty() const { return m_values.isEmpty() && m_filling.isEmpty() && m_queued.isEmpty() && !m_sending; }
  // Notes a save of `key` on `environment`, to go with the next save
  // (nextSave). A key the take-over is filling stays in its fill: the MC
  // fills only what it holds nothing for, so whichever lands first, what the
  // user saved wins.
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
  // queued to go.
  bool waiting(const QString& environment, quint64 attempt) const;
  // The MC answered save `attempt` on `environment`: `taken` holds the
  // plugin's settings as the MC holds them after taking it, and `revision`
  // their revision (the answer's PluginEntry); none when it refused it.
  void answered(const QString& environment, quint64 attempt, const std::optional<QJsonObject>& taken,
                quint64 revision = 0);
  // `environment` listed the plugin at settings revision `revision`; told of
  // every listing, in the order the MC sent them. Whether it settled the save
  // out, so what reads the settings may have changed and the next save may go.
  bool listed(const QString& environment, quint64 revision);
  // `environment` no longer lists the plugin: nothing saved there shows, and
  // nothing queued is sent.
  void unlisted(const QString& environment);
  // The save to send now, once the save out is answered and listed: the
  // take-over's fill and what is queued, whichever was started first.
  std::optional<Save> nextSave();

private:
  // Saves on another MC start afresh there. The save out, unanswered, still
  // holds the next back; answered, nothing waits on its listing.
  void on(const QString& environment);
  // The keys of a save the listing governs again, unless saved since: a key
  // queued reads as queued; one the take-over's fill carries reads the fill's
  // value once the save is refused, as nothing the MC took stands in front of
  // it. A taken save's key goes to the listing even while the fill carries
  // it: the MC holds the key, so the fill will not write it.
  void settle(const QJsonObject& keys, bool refused);

  QString m_environment;
  // What the page reads in place of the listing.
  QJsonObject m_values;
  // What the take-over fills in: a save of its own.
  QJsonObject m_filling;
  // What changed since the save that is out was sent: the next save.
  QJsonObject m_queued;
  // Whether m_filling goes before m_queued: whichever was started first, so
  // the save named as carrying a key stays the one that does.
  bool m_fillFirst = false;
  // The save out, from when it is sent until a listing shows it.
  struct Sending {
    QString environment;
    quint64 attempt = 0;
    QJsonObject sent;
    // The plugin's settings revision once the MC answered taking the save.
    std::optional<quint64> taken;
    // The latest revision a listing showed before the answer.
    std::optional<quint64> heard;
    // The MC dropped the plugin while the save was out.
    bool dropped = false;
  };
  std::optional<Sending> m_sending;
  quint64 m_attempt = 0;
};

// The settings revision a listing or save answer (PluginEntry) shows; 0 from
// an MC that does not count them.
quint64 snapShotSettingsRevision(const QJsonObject& entry);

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
// it), and nothing else. A value saved on the plugin, its default included,
// stays as saved; one saved after `saved` was read the MC keeps too, as the
// take-over fills only what it holds nothing for.
QJsonObject takenOver(const QJsonObject& saved, const QList<QPair<QString, QJsonValue>>& legacy);

}  // namespace snapShotPlugin
