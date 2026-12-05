#pragma once

#include <QDateTime>
#include <QHash>
#include <QImage>
#include <QJsonObject>
#include <QObject>
#include <QPointer>
#include <QSet>
#include <QTimer>
#include <QVariantMap>

#include <functional>
#include <memory>
#include <optional>

#include "CaptureShortcutConfig.h"
#include "NativeController.h"
#include "SnapShotBackend.h"
#include "SnapShotPluginSettings.h"

class NativeWindow;
class McClient;
class ShellBridge;
class ShellStore;
class QThread;

// Snap Shot: the capture
// shortcut takes the window the user is working in and attaches it to the
// current draft. The platform half is a SnapShotBackend (the desktop portal
// on Linux Wayland, MacSnapShot on macOS; unavailable elsewhere for now).
//
// Where the backend has `permissions` (macOS), setup stays on the access step
// until each is allowed and a discarded test capture worked, and it comes back
// there after macOS quits the app from a permission prompt
// (snapShotSetupResume, until the user closes setup).
//
// The settings are this device's snapShot* rows (SettingsController). While
// Snap Shot is on the backend holds the saved shortcut; off, it lets it go.
// The desktop is asked what it offers once Snap Shot is on or a window opens
// Settings, SnapShots.
//
// A capture goes to the thread or draft the window last
// acted in shows (else the last one it showed, while it still exists, else a
// new draft in the default project), shrunk to the attachment limit, with
// its snap-shot `source`; then the window comes to the front. Sound follows
// snapShotPlaySound and snapShotSound; the flash and the animation need the
// desktop's help, which the portal does not give.
//
// Publishes `snapShot`: the panel's rows and the setup walk-through, every
// string as it reads. Actions:
//   snapShot.enable {on}, snapShot.setup.open {step?}, snapShot.setup.continue,
//   snapShot.setup.back, snapShot.setup.close {completed?}, snapShot.setup.done,
//   snapShot.record.start, snapShot.record.key {key, modifiers, repeat?},
//   snapShot.record.modifier {modifier, code, down}, snapShot.record.cancel,
//   snapShot.shortcut.save, snapShot.shortcut.discard,
//   snapShot.shortcut.permissions, snapShot.permission.allow {id},
//   snapShot.set {key, value} (accessibility,
//   flash, animations), snapShot.sound {value: off | soft-pop | camera-shutter},
//   snapShot.sound.play {sound}, and on a desktop that keeps the shortcut in
//   its own config (Niri, Hyprland): snapShot.config.review {remove?, file?},
//   snapShot.config.save {id?}, snapShot.config.cancel, snapShot.config.copy,
//   snapShot.config.complete. Setup ignores its actions while `wizard.busy`.
//
// On those desktops the user reviews each change to that config before it is
// written (`config` in the state); CaptureShortcutConfig reads, edits and
// writes on a thread of its own, one change at a time, because the compositor's
// tools it runs can take seconds.
class SnapShotController : public QObject, public NativeController {
  Q_OBJECT

public:
  SnapShotController(ShellBridge* bridge, McClient* client, ShellStore* store, QObject* parent = nullptr);
  ~SnapShotController() override;

  void activate() override;
  void attach(NativeWindow* window) override;
  bool handle(const QString& action, const QVariant& payload) override;

  SnapShotBackend* backend() const { return m_backend; }
  // The largest image a capture attaches (PROVIDER_SEND_TURN_MAX_IMAGE_BYTES).
  void setMaxImageBytes(qint64 bytes) { m_maxImageBytes = bytes; }
  void setClock(std::function<QDateTime()> now) { m_now = std::move(now); }
  // How long after a refused take-over it is tried again (5 s; tests shorten it).
  static void setMigrationRetryMs(int ms) { s_migrationRetryMs = ms; }

  // Tests stand in for `niri` and `hyprctl`.
  static void setConfigTools(const std::optional<CaptureShortcutConfig::Tools>& tools);

  static inline const QString kSection = QStringLiteral("/settings/snap-shot");
  static constexpr qint64 kMaxImageBytes = 10 * 1024 * 1024;

  // An image within `maxBytes`: the PNG as it is, else JPEG at falling
  // quality and size; nullopt when nothing fits. `mimeType` says which.
  static std::optional<QByteArray> encode(const QImage& image, qint64 maxBytes, QString* mimeType);

private:
  using Check = SnapShotBackend::Check;
  struct Wizard {
    QString step;
    bool wasEnabled = false;
    // The user asked to check access again, and nothing has changed since.
    bool checked = false;
    // What went wrong in setup, shown in it.
    QString error;
    // The save carrying the shortcut it saves to the plugin (its MC and
    // attempt): setup finishes once the MC takes that save, and says so if it
    // does not.
    std::optional<QPair<QString, quint64>> saving;
  };

  // The compositor config change under review, and how the last one went.
  struct ConfigFlow {
    std::optional<CaptureShortcutConfig::Preview> preview;
    bool preparing = false;
    bool saving = false;
    QString error;
    // Why, for Advanced.
    QString details;
    QString result;
    QString backup;
    // The file the user chose; empty for the compositor's default.
    QString file;
    bool copied = false;
    // The user is removing the binding, not adding it.
    bool removing = false;
    bool saved = false;
  };

  QVariant setting(const QString& key) const;
  void set(const QString& key, const QVariant& value);
  // Snap Shot is the bundled `snapshot` plugin: while this device's MC lists
  // it, its settings govern capture and saves go to it; an MC from before
  // the plugin leaves this device's old snapShot* rows governing.
  static QString pluginKey(const QString& key);
  QString environment() const;
  // The snapshot plugin's listing on this device's MC. While the MC's plugins
  // are not known, its last listing stands, as not running: capture stays off
  // rather than going back to the device's old rows, and the take-over waits.
  QJsonObject pluginEntry() const;
  bool pluginGoverns() const;
  bool pluginRunning() const;
  // Sends what is queued for the plugin, once the save out is answered and
  // listed.
  void sendPluginSaves();
  // The MC answered save `attempt` on `environment` (`refused`: why not;
  // `taken`: the plugin's listing after taking it, with its settings and their
  // revision): settles setup's shortcut or the take-over if that save carried
  // them.
  void pluginSaved(const QString& environment, quint64 attempt, const std::optional<QString>& refused, const QJsonObject& taken);
  // Each listing `environment` sent, or the plugin dropped from it, in order.
  void pluginsListed(const QString& environment);
  // The MC answered the save of setup's shortcut (`refused`: why not): setup
  // finishes, or keeps the shortcut to save again and says why.
  void shortcutSaved(const std::optional<QString>& refused);
  void migrateDeviceSettings();
  // The MC took the take-over's save (`rows`: the old rows as moved): the
  // plugin is turned on, then the rows cleared.
  void turnOnTakenOver(const QString& environment, const QList<QPair<QString, QJsonValue>>& rows);
  // The MC refused the take-over: the rows stay, and it is tried again a
  // little later, as a new listing would, a few times in a row.
  void migrationRefused();
  void migrationLeft();
  // The old rows back to their defaults, the plugin holding them now: each one
  // still as it was moved (`rows`), so one changed since keeps its value.
  void clearDeviceSettings(const QList<QPair<QString, QJsonValue>>& rows);
  bool enabled() const;
  QJsonObject savedShortcut() const;
  bool mac() const;
  bool accessReady() const;
  // A window shows Settings, SnapShots: the desktop is asked what it has.
  bool panelOpen() const;
  void follow();
  // Holds the saved shortcut while Snap Shot is on.
  void applyShortcut();
  // The permissions capture needs are allowed, on a backend that has them.
  bool permissionsReady() const;
  bool includeAccessibility() const;
  void saveResume();
  // Opens setup again after macOS restarted the app from a permission prompt.
  void resumeSetup();

  QString initialStep(const QString& requested) const;
  void openSetup(const QString& requested);
  void closeSetup(bool completed);
  void stopRecording();
  void resetCandidate();
  void record(const QJsonObject& shortcut);
  // Asks whether the recorded shortcut can be held; only the newest answer counts.
  void checkCandidate();
  // Setup is waiting on the desktop and cannot be left or stepped through.
  bool busy() const;
  // The HAL-C2 command already bound to `shortcut`, or empty.
  QString conflict(const QJsonObject& shortcut) const;
  QString label(const QJsonObject& shortcut) const;
  bool shortcutChanged() const;
  bool canSave() const;
  QString shortcutStatus() const;

  void onApplicationState(Qt::ApplicationState state);
  void onActivated();
  void onCaptured(const QImage& image, const QString& appName, const QString& windowTitle, const QJsonObject& context);
  void onFailed(const QString& message);
  void onSetupFailed(const QString& message);
  void onTested(const QString& error);
  // Where a capture lands in `window`: its thread or draft, else the last one
  // it showed, else a new draft; empty with no project.
  QString target(NativeWindow* window);
  void noteRoute(NativeWindow* window);

  // Keeps the shortcut in the compositor's config: niri or hyprland.
  bool managed() const;
  CaptureShortcutConfig::Target configTarget() const;
  QString binding() const;
  void review(bool remove, const QString& file);
  void saveReview(const QString& id);
  void withdrawReview();
  // Runs `work` on the config's thread and `done` back here; false while one runs.
  bool runConfig(std::function<void()> work, std::function<void()> done);
  QVariant configState() const;

  void publish();
  QVariantMap state() const;

  ShellBridge* m_bridge;
  McClient* m_client;
  ShellStore* m_store;
  // Plugin settings saved but not yet answered by the MC.
  SnapShotPendingSettings m_pluginPending;
  // A take-over of the old rows is out.
  bool m_pluginMigrationSent = false;
  // The take-over's save while it is unanswered: its MC, attempt and the old
  // rows as moved.
  struct Migration {
    QString environment;
    quint64 attempt = 0;
    QList<QPair<QString, QJsonValue>> rows;
  };
  std::optional<Migration> m_pluginMigration;
  // The MC the take-over last went to: each MC has its own retries.
  QString m_pluginMigrationOn;
  // Take-overs that MC refused in a row, each tried again by m_migrationRetry
  // up to three times; then a new listing offers it again.
  int m_pluginMigrationRefused = 0;
  // Each MC's last listing of the snapshot plugin, which stands while that
  // MC's plugins are not known (offline, or not listed again yet): only an MC
  // that lists its plugins without it gives capture back to the device's old
  // rows.
  QHash<QString, QJsonObject> m_pluginListed;
  QTimer m_migrationRetry{this};
  static inline int s_migrationRetryMs = 5000;
  QPointer<SnapShotBackend> m_backend;
  bool m_active = false;
  std::function<QDateTime()> m_now;
  qint64 m_maxImageBytes = kMaxImageBytes;
  // The trigger the backend holds, or empty.
  QString m_bound;
  // Why the saved shortcut cannot be held (a pair, or a key the portal has no
  // name for).
  QString m_shortcutProblem;
  std::optional<Wizard> m_wizard;
  // The test capture is under way: setup waits for it.
  bool m_testing = false;
  bool m_resumeChecked = false;
  // Setup came back and Settings has been opened to it.
  bool m_resumeShown = true;
  bool m_recording = false;
  // Modifier keys held while recording: "<modifier>:<scan code>".
  QSet<QString> m_held;
  std::optional<QJsonObject> m_candidate;
  std::optional<Check> m_check;
  // A check is out; m_checkId names the one whose answer counts.
  bool m_checking = false;
  quint64 m_checkId = 0;
  // Each window's last thread or draft (by window id).
  QHash<QString, QString> m_lastTarget;
  QVariantMap m_published;
  std::unique_ptr<CaptureShortcutConfig> m_config;
  QThread* m_configThread = nullptr;
  ConfigFlow m_flow;
};
