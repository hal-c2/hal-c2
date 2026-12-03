// Snap Shot as the snapshot plugin, against what an MC lists for it (its
// settings merged over every declared default, as plugins.ex entry/1 does):
//
// - The take-over of the device's old rows moved nothing: it copied a row only
//   where the listing had no value, and the listing has one for every key, so
//   the plugin was turned on with its defaults and the rows (a custom shortcut
//   among them) were then wiped.
// - A setting saved to the plugin was read from a local copy for good, so a
//   later change from another client never showed.
// - The take-over told a saved value from a default by comparing it with the
//   default, so a setting saved on the plugin as its default (flash on) was
//   overwritten by the device's row, and capture saved off on the plugin was
//   turned on. The MC's settings document says what was saved.

#include <QtTest>

#include "FakeMc.h"
#include "McClient.h"
#include "NativeShell.h"
#include "NavigationController.h"
#include "SettingsController.h"
#include "ShellBridge.h"
#include "ShellStore.h"
#include "SnapShotBackend.h"
#include "SnapShotController.h"

namespace {

// A desktop portal that has answered, with capture cues.
class Portal : public SnapShotBackend {
public:
  using SnapShotBackend::SnapShotBackend;
  Session session() const override {
    Session session;
    session.ready = true;
    session.mode = QStringLiteral("portal");
    session.backend = QStringLiteral("screenshot-portal");
    session.feedbackAvailable = true;
    return session;
  }
  void play(const QString&) override {}
  // The flash cue capture was last given.
  void setCues(bool flash, bool) override { cueFlash = flash; }
  static inline bool cueFlash = true;
};

const QJsonObject kDefaults{{QStringLiteral("enabled"), false},
                            {QStringLiteral("includeAccessibility"), true},
                            {QStringLiteral("shortcut"), QJsonObject{{QStringLiteral("kind"), QStringLiteral("both-shift-keys")}}},
                            {QStringLiteral("playSound"), true},
                            {QStringLiteral("sound"), QStringLiteral("soft-pop")},
                            {QStringLiteral("flash"), true},
                            {QStringLiteral("animations"), true}};

// The MC's listing of the plugin: `saved` over every default.
QJsonObject entry(const QString& status, bool granted, const QJsonObject& saved) {
  QJsonObject settings = kDefaults;
  for (auto it = saved.begin(); it != saved.end(); ++it) settings.insert(it.key(), it.value());
  QJsonArray schema;
  for (auto it = kDefaults.begin(); it != kDefaults.end(); ++it)
    schema.append(QJsonObject{{QStringLiteral("key"), it.key()}, {QStringLiteral("default"), it.value()}});
  QJsonArray permissions;
  for (const char* id : {"globalShortcuts", "drafts:attach"})
    permissions.append(QJsonObject{{QStringLiteral("id"), QLatin1String(id)}, {QStringLiteral("granted"), granted}});
  return {{QStringLiteral("id"), QStringLiteral("snapshot")},
          {QStringLiteral("name"), QStringLiteral("Snap Shot")},
          {QStringLiteral("status"), status},
          {QStringLiteral("enabled"), status == QLatin1String("running")},
          {QStringLiteral("revision"), QStringLiteral("1")},
          {QStringLiteral("runsCode"), true},
          {QStringLiteral("settings"), settings},
          {QStringLiteral("settingsSchema"), schema},
          {QStringLiteral("permissions"), permissions}};
}

// A shell on a fake MC that lists the snapshot plugin as `listing` says.
struct Rig {
  QTemporaryDir home;
  FakeMc mc;
  QJsonObject listing;
  QList<int> pluginSubscribers;
  ShellBridge bridge;
  NativeShell native{&bridge};

  explicit Rig(const QJsonObject& first) : listing(first) {
    mc.onShape(QStringLiteral("config"), [this](int id, const QJsonObject&) {
      mc.send({{QStringLiteral("t"), QStringLiteral("config")},
               {QStringLiteral("id"), id},
               {QStringLiteral("mc"), mc.name},
               {QStringLiteral("config"), QJsonObject{{QStringLiteral("settings"), QJsonObject()}}}});
    });
    mc.onShape(QStringLiteral("plugins"), [this](int id, const QJsonObject&) {
      pluginSubscribers.append(id);
      sendListing(id);
    });
  }

  void sendListing(int id) {
    mc.send({{QStringLiteral("t"), QStringLiteral("plugins")}, {QStringLiteral("id"), id}, {QStringLiteral("plugins"), QJsonArray{listing}}});
  }

  void list(const QJsonObject& now) {
    listing = now;
    for (int id : pluginSubscribers) sendListing(id);
  }

  SettingsController* settings() { return native.controller<SettingsController>(); }

  // The MC's settings document, with `saved` as the plugin's saved settings.
  void document(const QJsonObject& saved) {
    mc.onRpc(QStringLiteral("hal-c2.readSettings"), [this, saved](const FakeMc::Rpc& rpc) {
      const QJsonObject plugins{{QStringLiteral("snapshot"), QJsonObject{{QStringLiteral("settings"), saved}}}};
      mc.reply(rpc, QJsonObject{{QStringLiteral("settings"), QJsonObject{{QStringLiteral("plugins"), plugins}}}, {QStringLiteral("version"), 1}});
    });
  }

  // The settings page, which the user changes a setting from.
  void openPage() { native.controller<NavigationController>()->open(NavigationController::Route::settings(SnapShotController::kSection)); }

  void start(const QVariantMap& rows) {
    native.setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    settings()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    for (auto it = rows.begin(); it != rows.end(); ++it) settings()->set(it.key(), it.value());
    native.restoreWindows();
    native.open(mc.origin(), QStringLiteral("mc-token"));
    QTRY_VERIFY(native.isActive() && native.store()->synchronized());
  }

  QList<FakeMc::Rpc> calls(const char* method) const {
    QList<FakeMc::Rpc> found;
    for (const FakeMc::Rpc& rpc : mc.calls)
      if (rpc.method == QLatin1String(method)) found.append(rpc);
    return found;
  }

  bool checked(const QString& toggle) const {
    return bridge.state()->value(QStringLiteral("snapShot")).toMap().value(toggle).toMap().value(QStringLiteral("checked")).toBool();
  }
  bool flash() const { return checked(QStringLiteral("flash")); }
  // The page reads the plugin's listing (here animations off, not the
  // device's default), so a change is saved to the plugin.
  void awaitListing() { QTRY_VERIFY(!checked(QStringLiteral("animations"))); }
};

const QJsonObject kAnimationsOff{{QStringLiteral("animations"), false}};

const QVariantMap kCustom{{QStringLiteral("key"), QStringLiteral("f9")},
                          {QStringLiteral("modifiers"), QStringList{QStringLiteral("control"), QStringLiteral("alt")}}};

}  // namespace

class SnapShotPluginRegression : public QObject {
  Q_OBJECT

private slots:
  void initTestCase() {
    QProcessEnvironment env;
    env.insert(QStringLiteral("XDG_SESSION_TYPE"), QStringLiteral("wayland"));
    SnapShotBackend::setEnvironment(env);
    SnapShotBackend::setPortalFactory([](const SnapShotBackend::Platform&, QObject* parent) -> SnapShotBackend* { return new Portal(parent); });
  }

  void theDeviceRowsMoveOverTheListedDefaults() {
    Rig rig{entry(QStringLiteral("disabled"), false, {})};
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) {
      rig.mc.reply(rpc, QJsonObject());
      rig.list(entry(QStringLiteral("disabled"), false, rpc.payload.value(QLatin1String("settings")).toObject()));
    });
    rig.mc.onRpc(QStringLiteral("plugins.enable"), [&rig](const FakeMc::Rpc& rpc) {
      rig.mc.reply(rpc, QJsonObject());
      rig.list(entry(QStringLiteral("running"), true, rig.listing.value(QLatin1String("settings")).toObject()));
    });
    rig.start({{QStringLiteral("snapShotEnabled"), true}, {QStringLiteral("snapShotShortcut"), kCustom}, {QStringLiteral("snapShotFlash"), false}});

    QTRY_COMPARE(rig.calls("plugins.enable").size(), 1);
    const QJsonObject moved = rig.calls("plugins.saveSettings").first().payload.value(QLatin1String("settings")).toObject();
    QCOMPARE(moved.value(QLatin1String("enabled")).toBool(), true);
    QCOMPARE(moved.value(QLatin1String("shortcut")).toObject(), QJsonObject::fromVariantMap(kCustom));
    QCOMPARE(moved.value(QLatin1String("flash")).toBool(), false);
    QCOMPARE(rig.calls("plugins.enable").first().payload.value(QLatin1String("acceptPermissions")).toArray(),
             (QJsonArray{QStringLiteral("globalShortcuts"), QStringLiteral("drafts:attach")}));
    // The plugin holds them now: the rows go back to their defaults.
    QTRY_VERIFY(!rig.settings()->setting(QStringLiteral("snapShotEnabled")).toBool());
    QCOMPARE(rig.calls("plugins.saveSettings").size(), 1);
  }

  void theTakeOverKeepsASavedDefault() {
    const QJsonObject saved{{QStringLiteral("flash"), true}};
    Rig rig{entry(QStringLiteral("disabled"), false, saved)};
    rig.document(saved);
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) { rig.mc.reply(rpc, QJsonObject()); });
    rig.start({{QStringLiteral("snapShotEnabled"), true}, {QStringLiteral("snapShotShortcut"), kCustom}, {QStringLiteral("snapShotFlash"), false}});

    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 1);
    const QJsonObject moved = rig.calls("plugins.saveSettings").first().payload.value(QLatin1String("settings")).toObject();
    QCOMPARE(moved.value(QLatin1String("flash")).toBool(), true);
    QCOMPARE(moved.value(QLatin1String("enabled")).toBool(), true);
    QCOMPARE(moved.value(QLatin1String("shortcut")).toObject(), QJsonObject::fromVariantMap(kCustom));
  }

  void captureSavedOffOnThePluginIsNotTakenOver() {
    const QJsonObject saved{{QStringLiteral("enabled"), false}};
    Rig rig{entry(QStringLiteral("disabled"), false, saved)};
    rig.document(saved);
    rig.start({{QStringLiteral("snapShotEnabled"), true}});
    QTRY_VERIFY(!rig.pluginSubscribers.isEmpty() && rig.settings()->ready());
    // Heard once more, so the listing and the document have certainly been followed.
    rig.list(entry(QStringLiteral("disabled"), false, {{QStringLiteral("enabled"), false}, {QStringLiteral("flash"), false}}));
    QTRY_VERIFY(!rig.flash());
    QVERIFY(rig.calls("plugins.saveSettings").isEmpty());
    QVERIFY(rig.calls("plugins.enable").isEmpty());
    QVERIFY(rig.settings()->setting(QStringLiteral("snapShotEnabled")).toBool());
  }

  void aRefusedTakeOverKeepsTheRowsAndIsOfferedAgain() {
    Rig rig{entry(QStringLiteral("disabled"), false, {})};
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) { rig.mc.refuse(rpc, QStringLiteral("not now")); });
    rig.start({{QStringLiteral("snapShotEnabled"), true}});
    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 1);
    rig.list(entry(QStringLiteral("disabled"), false, {}));
    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 2);
    QVERIFY(rig.calls("plugins.enable").isEmpty());
    QVERIFY(rig.settings()->setting(QStringLiteral("snapShotEnabled")).toBool());
  }

  void aPluginTheUserTurnedOffIsNotTurnedBackOn() {
    Rig rig{entry(QStringLiteral("disabled"), true, {})};
    rig.start({{QStringLiteral("snapShotEnabled"), true}});
    QTRY_VERIFY(!rig.pluginSubscribers.isEmpty());
    // Heard once more, so the first listing has certainly been followed.
    rig.list(entry(QStringLiteral("disabled"), true, {{QStringLiteral("flash"), false}}));
    QTRY_VERIFY(!rig.flash());
    QVERIFY(rig.calls("plugins.saveSettings").isEmpty());
    QVERIFY(rig.calls("plugins.enable").isEmpty());
  }

  void aSavedSettingGivesWayToTheListing() {
    Rig rig{entry(QStringLiteral("running"), true, kAnimationsOff)};
    QList<FakeMc::Rpc> held;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&held](const FakeMc::Rpc& rpc) { held.append(rpc); });
    rig.start({});
    rig.openPage();
    rig.awaitListing();
    QTRY_VERIFY(rig.flash());
    QTRY_VERIFY(Portal::cueFlash);
    rig.bridge.dispatch(QStringLiteral("snapShot.set"), QVariantMap{{QStringLiteral("key"), QStringLiteral("flash")}, {QStringLiteral("value"), false}});
    QTRY_COMPARE(held.size(), 1);
    const FakeMc::Rpc save = held.first();
    // Read, and capture cued, as saved while the MC has yet to answer.
    QTRY_VERIFY(!rig.flash());
    QVERIFY(!Portal::cueFlash);
    rig.mc.reply(save, QJsonObject());
    rig.list(entry(QStringLiteral("running"), true, save.payload.value(QLatin1String("settings")).toObject()));
    QTRY_VERIFY(!rig.flash());
    // Another client turns it back on: the listing is read.
    rig.list(entry(QStringLiteral("running"), true, {{QStringLiteral("flash"), true}, {QStringLiteral("animations"), false}}));
    QTRY_VERIFY(rig.flash());
  }

  void aRefusedSaveShowsTheListingAgain() {
    Rig rig{entry(QStringLiteral("running"), true, kAnimationsOff)};
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) { rig.mc.refuse(rpc, QStringLiteral("no")); });
    rig.start({});
    rig.openPage();
    rig.awaitListing();
    QTRY_VERIFY(rig.flash());
    rig.bridge.dispatch(QStringLiteral("snapShot.set"), QVariantMap{{QStringLiteral("key"), QStringLiteral("flash")}, {QStringLiteral("value"), false}});
    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 1);
    QTRY_VERIFY(rig.flash());
  }
};

int main(int argc, char** argv) {
  // Every store the shell opens, in a home of its own.
  QTemporaryDir root(QDir::tempPath() + QStringLiteral("/snap-shot-plugin-regression-XXXXXX"));
  const QByteArray path = QFile::encodeName(root.path());
  qputenv("HOME", path);
  qputenv("HAL_C2_HOME", path + "/hal-c2");
  qputenv("XDG_CONFIG_HOME", path + "/config");
  qputenv("XDG_DATA_HOME", path + "/data");
  qputenv("XDG_STATE_HOME", path + "/state");
  qputenv("XDG_CACHE_HOME", path + "/cache");
  QStandardPaths::setTestModeEnabled(true);
  QGuiApplication app(argc, argv);
  SnapShotPluginRegression test;
  return QTest::qExec(&test, argc, argv);
}

#include "tst_SnapShotPluginRegression.moc"
