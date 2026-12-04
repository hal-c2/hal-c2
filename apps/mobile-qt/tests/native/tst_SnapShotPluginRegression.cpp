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
// - The take-over then sent the listing's values for what was saved, so a
//   listing older than the document wrote a stale value back; it now sends
//   only what was never saved, which the MC merges.
// - Each change sent every setting, and saves went out side by side, so the
//   MC could take an older one last; one goes at a time now, with only what
//   changed.
// - A refused take-over waited for the next listing; a late one cleared rows
//   the user had changed since; setup closed before the MC took its shortcut.
// - The MC answers a save and lists the change from different processes, so
//   an answer heard before its listing showed the older listing in hand.
// - The take-over went out beside the saves, so capture switched off while it
//   was out could be taken back on.
// - Setup finished on the answer to any save carrying a shortcut, so an
//   earlier one's closed it and a refusal of setup's own went unseen.
// - A save settled on any listing heard before its answer that happened to
//   show its values, so an older listing after it showed through (#2049): a
//   listing settles it only at the answer's settings revision or later.
// - The take-over saved over what another client saved meanwhile; it now
//   fills only what the MC holds nothing for (fillMissing).
// - While the MC that listed the plugin was away, its plugins unknown, the
//   device's old rows governed again and could turn capture back on.
// - A take-over's refusals were counted across MCs, so one refused to the
//   cap on one MC was not tried again when refused on the next.

#include <QScopeGuard>
#include <QtTest>

#include "FakeMc.h"
#include "McClient.h"
#include "McPluginController.h"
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
  // The desktop's permission prompt for whatever is bound stays open.
  Shortcut shortcut() const override {
    Shortcut shortcut;
    shortcut.pending = !m_trigger.isEmpty();
    return shortcut;
  }
  void bind(const QString& trigger) override {
    m_trigger = trigger;
    binds.append(trigger);
  }
  QString m_trigger;
  // The flash cue capture was last given.
  void setCues(bool flash, bool) override { cueFlash = flash; }
  static inline bool cueFlash = true;
  // Every trigger bound, in order.
  static inline QStringList binds;
};

const QJsonObject kDefaults{{QStringLiteral("enabled"), false},
                            {QStringLiteral("includeAccessibility"), true},
                            {QStringLiteral("shortcut"), QJsonObject{{QStringLiteral("kind"), QStringLiteral("both-shift-keys")}}},
                            {QStringLiteral("playSound"), true},
                            {QStringLiteral("sound"), QStringLiteral("soft-pop")},
                            {QStringLiteral("flash"), true},
                            {QStringLiteral("animations"), true}};

// The MC's listing of the plugin: `saved` over every default, at settings
// revision `revision` (none given: an MC that does not count them).
QJsonObject entry(const QString& status, bool granted, const QJsonObject& saved, int revision = -1) {
  QJsonObject settings = kDefaults;
  for (auto it = saved.begin(); it != saved.end(); ++it) settings.insert(it.key(), it.value());
  QJsonArray schema;
  for (auto it = kDefaults.begin(); it != kDefaults.end(); ++it)
    schema.append(QJsonObject{{QStringLiteral("key"), it.key()}, {QStringLiteral("default"), it.value()}});
  QJsonArray permissions;
  for (const char* id : {"globalShortcuts", "drafts:attach"})
    permissions.append(QJsonObject{{QStringLiteral("id"), QLatin1String(id)}, {QStringLiteral("granted"), granted}});
  QJsonObject entry{{QStringLiteral("id"), QStringLiteral("snapshot")},
          {QStringLiteral("name"), QStringLiteral("Snap Shot")},
          {QStringLiteral("status"), status},
          {QStringLiteral("enabled"), status == QLatin1String("running")},
          {QStringLiteral("revision"), QStringLiteral("1")},
          {QStringLiteral("runsCode"), true},
          {QStringLiteral("settings"), settings},
          {QStringLiteral("settingsSchema"), schema},
          {QStringLiteral("permissions"), permissions}};
  if (revision >= 0) entry.insert(QStringLiteral("settingsRevision"), revision);
  return entry;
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
  bool switchOn() const { return bridge.state()->value(QStringLiteral("snapShot")).toMap().value(QStringLiteral("switchOn")).toBool(); }
  // Waits until the client has heard all the MC sent so far: a round trip
  // on the same socket is answered after it.
  void heardOut() {
    mc.onRpc(QStringLiteral("test.roundTrip"), [this](const FakeMc::Rpc& rpc) { mc.reply(rpc, QJsonObject()); });
    bool back = false;
    QObject context;
    native.client()->call(&context, native.client()->environment(), QStringLiteral("test.roundTrip"), QJsonObject(),
                          [&back](const QJsonValue&, const std::optional<QString>&) { back = true; });
    QTRY_VERIFY(back);
  }
  QVariantMap wizard() const { return bridge.state()->value(QStringLiteral("snapShot")).toMap().value(QStringLiteral("wizard")).toMap(); }
  void dispatch(const char* action, const QVariantMap& payload = {}) {
    bridge.dispatch(QStringLiteral("snapShot.") + QString::fromLatin1(action), payload);
  }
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
    // It fills only what the MC holds nothing for when it takes it, so a save
    // from another client in between keeps its value.
    QCOMPARE(rig.calls("plugins.saveSettings").first().payload.value(QLatin1String("fillMissing")).toBool(), true);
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
    // Only what was never saved moves: the MC keeps the rest as it is.
    QVERIFY(!moved.contains(QLatin1String("flash")));
    QCOMPARE(moved.value(QLatin1String("enabled")).toBool(), true);
    QCOMPARE(moved.value(QLatin1String("shortcut")).toObject(), QJsonObject::fromVariantMap(kCustom));
  }

  void theTakeOverKeepsWhatWasSavedWhenTheListingIsOlder() {
    // The document says the flash was saved on; a listing from before that
    // save still shows it off. Neither it nor the device row overwrites it.
    Rig rig{entry(QStringLiteral("disabled"), false, {{QStringLiteral("flash"), false}})};
    rig.document({{QStringLiteral("flash"), true}});
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) { rig.mc.reply(rpc, QJsonObject()); });
    rig.start({{QStringLiteral("snapShotEnabled"), true}, {QStringLiteral("snapShotShortcut"), kCustom}, {QStringLiteral("snapShotFlash"), false}});

    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 1);
    const QJsonObject moved = rig.calls("plugins.saveSettings").first().payload.value(QLatin1String("settings")).toObject();
    QVERIFY(!moved.contains(QLatin1String("flash")));
    QCOMPARE(moved.value(QLatin1String("shortcut")).toObject(), QJsonObject::fromVariantMap(kCustom));
  }

  void aRefusedTakeOverIsTriedAgainAFewTimes() {
    SnapShotController::setMigrationRetryMs(10);
    // Back to its default even when a check fails, for the tests after it.
    const auto restore = qScopeGuard([] { SnapShotController::setMigrationRetryMs(5000); });
    Rig rig{entry(QStringLiteral("disabled"), false, {})};
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) { rig.mc.refuse(rpc, QStringLiteral("busy")); });
    rig.start({{QStringLiteral("snapShotEnabled"), true}});
    // The first, then three more unasked.
    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 4);
    // Then it waits for the next listing: many retry periods pass unheard.
    QTest::qWait(200);
    QCOMPARE(rig.calls("plugins.saveSettings").size(), 4);
    QVERIFY(rig.settings()->setting(QStringLiteral("snapShotEnabled")).toBool());
    rig.list(entry(QStringLiteral("disabled"), false, {}));
    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 5);
  }

  void aTakeOverRefusedToTheCapIsTriedAgainOnTheNextMc() {
    SnapShotController::setMigrationRetryMs(10);
    // Back to its default even when a check fails, for the tests after it.
    const auto restore = qScopeGuard([] { SnapShotController::setMigrationRetryMs(5000); });
    Rig rig{entry(QStringLiteral("disabled"), false, {})};
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) { rig.mc.refuse(rpc, QStringLiteral("busy")); });
    rig.start({{QStringLiteral("snapShotEnabled"), true}});
    // MC A refuses the first and its three retries: its budget is spent.
    QTRY_COMPARE(rig.calls("plugins.saveSettings").size(), 4);

    // The device moves to MC B, which lists the plugin never turned on and
    // refuses the take-over too.
    FakeMc other;
    other.name = QStringLiteral("mc-b");
    other.environmentId = QStringLiteral("env-b");
    other.onShape(QStringLiteral("config"), [&other](int id, const QJsonObject&) {
      other.send({{QStringLiteral("t"), QStringLiteral("config")},
                  {QStringLiteral("id"), id},
                  {QStringLiteral("mc"), other.name},
                  {QStringLiteral("config"), QJsonObject{{QStringLiteral("settings"), QJsonObject()}}}});
    });
    QList<int> otherSubscribers;
    other.onShape(QStringLiteral("plugins"), [&other, &otherSubscribers](int id, const QJsonObject&) {
      otherSubscribers.append(id);
      other.send({{QStringLiteral("t"), QStringLiteral("plugins")},
                  {QStringLiteral("id"), id},
                  {QStringLiteral("plugins"), QJsonArray{entry(QStringLiteral("disabled"), false, {})}}});
    });
    QList<FakeMc::Rpc> refusedOnB;
    other.onRpc(QStringLiteral("plugins.saveSettings"), [&other, &refusedOnB](const FakeMc::Rpc& rpc) {
      refusedOnB.append(rpc);
      other.refuse(rpc, QStringLiteral("busy"));
    });
    rig.native.open(other.origin(), QStringLiteral("mc-token"));
    QTRY_COMPARE(rig.native.client()->environment(), other.environmentId);

    // B has its own budget: A's spent one does not stop its retries, so the
    // first and three more go to B, and only to B.
    QTRY_COMPARE(refusedOnB.size(), 4);
    for (const FakeMc::Rpc& rpc : std::as_const(refusedOnB))
      QCOMPARE(rpc.payload.value(QLatin1String("settings")).toObject().value(QLatin1String("enabled")).toBool(), true);
    QCOMPARE(rig.calls("plugins.saveSettings").size(), 4);
    // Then B too waits for its next listing, which offers it once more: one
    // save, not a fifth retry run up alongside it.
    QVERIFY(!otherSubscribers.isEmpty());
    for (int id : std::as_const(otherSubscribers))
      other.send({{QStringLiteral("t"), QStringLiteral("plugins")},
                  {QStringLiteral("id"), id},
                  {QStringLiteral("plugins"), QJsonArray{entry(QStringLiteral("disabled"), false, {})}}});
    QTRY_COMPARE(refusedOnB.size(), 5);
    QVERIFY(rig.settings()->setting(QStringLiteral("snapShotEnabled")).toBool());
    QVERIFY(rig.calls("plugins.enable").isEmpty());
  }

  void aRowChangedWhileTheTakeOverWasOutKeepsItsValue() {
    Rig rig{entry(QStringLiteral("disabled"), false, {})};
    QList<FakeMc::Rpc> enables;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&rig](const FakeMc::Rpc& rpc) { rig.mc.reply(rpc, QJsonObject()); });
    rig.mc.onRpc(QStringLiteral("plugins.enable"), [&enables](const FakeMc::Rpc& rpc) { enables.append(rpc); });
    rig.start({{QStringLiteral("snapShotEnabled"), true}, {QStringLiteral("snapShotShortcut"), kCustom}});
    QTRY_COMPARE(enables.size(), 1);
    // The shortcut changes on the device before the MC turns the plugin on.
    const QVariantMap other{{QStringLiteral("key"), QStringLiteral("f8")}, {QStringLiteral("modifiers"), QStringList{QStringLiteral("control")}}};
    rig.settings()->set(QStringLiteral("snapShotShortcut"), other);
    rig.mc.reply(enables.first(), QJsonObject());
    QTRY_VERIFY(!rig.settings()->setting(QStringLiteral("snapShotEnabled")).toBool());
    QCOMPARE(QJsonObject::fromVariantMap(rig.settings()->setting(QStringLiteral("snapShotShortcut")).toMap()), QJsonObject::fromVariantMap(other));
  }

  void savesGoOneAtATimeAndTheNextCarriesTheLatest() {
    Rig rig{entry(QStringLiteral("running"), true, kAnimationsOff)};
    QList<FakeMc::Rpc> held;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&held](const FakeMc::Rpc& rpc) { held.append(rpc); });
    rig.start({});
    rig.openPage();
    rig.awaitListing();
    const auto toggle = [&rig](const char* key, bool value) {
      rig.dispatch("set", {{QStringLiteral("key"), QLatin1String(key)}, {QStringLiteral("value"), value}});
    };
    toggle("flash", false);
    toggle("animations", true);
    toggle("flash", true);
    // One save is out; what changed meanwhile waits for its answer, and reads
    // back as the latest.
    QTRY_COMPARE(held.size(), 1);
    QCOMPARE(held.first().payload.value(QLatin1String("settings")).toObject(), (QJsonObject{{QStringLiteral("flash"), false}}));
    QTRY_VERIFY(rig.flash());
    QVERIFY(rig.checked(QStringLiteral("animations")));
    rig.mc.reply(held.first(), QJsonObject());
    // The next waits for the listing of the one out as well.
    rig.heardOut();
    QCOMPARE(held.size(), 1);
    rig.list(entry(QStringLiteral("running"), true, {{QStringLiteral("animations"), false}, {QStringLiteral("flash"), false}}));
    QTRY_COMPARE(held.size(), 2);
    QCOMPARE(held.last().payload.value(QLatin1String("settings")).toObject(),
             (QJsonObject{{QStringLiteral("animations"), true}, {QStringLiteral("flash"), true}}));
    // An answer to the older save does not undo the newer value.
    QVERIFY(rig.flash());
  }

  void setupFinishesOnceTheMcTakesTheShortcut() {
    Rig rig{entry(QStringLiteral("running"), true, {{QStringLiteral("enabled"), true}, {QStringLiteral("animations"), false}})};
    QList<FakeMc::Rpc> held;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&held](const FakeMc::Rpc& rpc) { held.append(rpc); });
    rig.start({});
    rig.openPage();
    rig.awaitListing();
    rig.dispatch("enable", {{QStringLiteral("on"), true}});
    QTRY_VERIFY(!rig.wizard().isEmpty());
    rig.dispatch("record.start");
    rig.dispatch("record.key", {{QStringLiteral("key"), int(Qt::Key_F9)}, {QStringLiteral("modifiers"), int(Qt::ControlModifier | Qt::AltModifier)}});
    QTRY_VERIFY(rig.wizard().value(QStringLiteral("doneEnabled")).toBool());
    rig.dispatch("setup.done");
    // Setup stays open, and cannot be finished twice, until the MC answers.
    QTRY_COMPARE(held.size(), 1);
    QVERIFY(!rig.wizard().isEmpty());
    QVERIFY(!rig.wizard().value(QStringLiteral("doneEnabled")).toBool());
    rig.mc.refuse(held.first(), QStringLiteral("settings.json cannot be written"));
    // Refused: setup says so and keeps the shortcut to save again.
    QTRY_COMPARE(rig.wizard().value(QStringLiteral("details")).toString(),
                 QStringLiteral("Couldn't save the shortcut. settings.json cannot be written"));
    QVERIFY(rig.wizard().value(QStringLiteral("doneEnabled")).toBool());
    rig.dispatch("setup.done");
    QTRY_COMPARE(held.size(), 2);
    const QJsonObject shortcut = held.last().payload.value(QLatin1String("settings")).toObject().value(QLatin1String("shortcut")).toObject();
    QCOMPARE(shortcut.value(QLatin1String("key")).toString(), QStringLiteral("f9"));
    // The MC lists what it saved before it answers.
    rig.list(entry(QStringLiteral("running"), true,
                   {{QStringLiteral("enabled"), true}, {QStringLiteral("animations"), false}, {QStringLiteral("shortcut"), shortcut}}));
    rig.mc.reply(held.last(), QJsonObject());
    QTRY_VERIFY(rig.wizard().isEmpty());
  }

  void aSaveAnsweredBeforeItsListingKeepsItsValue() {
    Rig rig{entry(QStringLiteral("running"), true, kAnimationsOff)};
    QList<FakeMc::Rpc> held;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&held](const FakeMc::Rpc& rpc) { held.append(rpc); });
    rig.start({});
    rig.openPage();
    rig.awaitListing();
    QTRY_VERIFY(rig.flash());
    rig.dispatch("set", {{QStringLiteral("key"), QStringLiteral("flash")}, {QStringLiteral("value"), false}});
    QTRY_COMPARE(held.size(), 1);
    // The answer comes before the listing of the change: the listing in hand
    // is older than the save, and does not show through.
    QJsonObject listed = kAnimationsOff;
    listed.insert(QStringLiteral("flash"), false);
    const QJsonObject taken = entry(QStringLiteral("running"), true, listed);
    rig.mc.reply(held.first(), taken);
    rig.heardOut();
    QVERIFY(!rig.flash());
    rig.list(taken);
    rig.heardOut();
    QVERIFY(!rig.flash());
    // From that listing on, another client's change shows.
    rig.list(entry(QStringLiteral("running"), true, kAnimationsOff));
    QTRY_VERIFY(rig.flash());
  }

  void anOlderListingHeardBeforeTheAnswerDoesNotSettleTheSave() {
    QJsonObject flashOn = kAnimationsOff;
    flashOn.insert(QStringLiteral("flash"), true);
    QJsonObject flashOff = kAnimationsOff;
    flashOff.insert(QStringLiteral("flash"), false);
    Rig rig{entry(QStringLiteral("running"), true, flashOn, 1)};
    QList<FakeMc::Rpc> held;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&held](const FakeMc::Rpc& rpc) { held.append(rpc); });
    rig.start({});
    rig.openPage();
    rig.awaitListing();
    QTRY_VERIFY(rig.flash());
    rig.dispatch("set", {{QStringLiteral("key"), QStringLiteral("flash")}, {QStringLiteral("value"), false}});
    QTRY_COMPARE(held.size(), 1);
    // While the save is out, other clients' changes are listed: one that
    // happens to show the flash off, then one that turns it back on.
    rig.list(entry(QStringLiteral("running"), true, flashOff, 2));
    rig.list(entry(QStringLiteral("running"), true, flashOn, 3));
    // The MC takes the save after them, and answers before listing it.
    rig.mc.reply(held.first(), entry(QStringLiteral("running"), true, flashOff, 4));
    rig.heardOut();
    QVERIFY(!rig.flash());
    rig.list(entry(QStringLiteral("running"), true, flashOff, 4));
    rig.heardOut();
    QVERIFY(!rig.flash());
    // From that listing on, another client's change shows.
    rig.list(entry(QStringLiteral("running"), true, flashOn, 5));
    QTRY_VERIFY(rig.flash());
  }

  void captureStaysOffWhileTheMcThatListedThePluginIsAway() {
    // The device's old row has capture on; the plugin, which governs, has it
    // off.
    const QJsonObject saved{{QStringLiteral("enabled"), false}, {QStringLiteral("animations"), false}};
    Rig rig{entry(QStringLiteral("running"), true, saved)};
    rig.document(saved);
    rig.start({{QStringLiteral("snapShotEnabled"), true}, {QStringLiteral("snapShotShortcut"), kCustom}});
    rig.openPage();
    rig.awaitListing();
    QVERIFY(!rig.switchOn());
    Portal::binds.clear();
    // The MC goes away: its plugins are not known, but it did list the
    // plugin, so the old row does not turn capture back on.
    const QString env = rig.mc.environmentId;
    rig.mc.setOnline(env, false);
    QTRY_VERIFY(!rig.native.controller<McPluginController>()->pluginsKnown(env));
    QVERIFY(!rig.switchOn());
    QVERIFY(Portal::binds.isEmpty());
    QVERIFY(rig.calls("plugins.saveSettings").isEmpty());
    QVERIFY(rig.calls("plugins.enable").isEmpty());
  }

  void captureSwitchedOffWhileTheTakeOverIsOutStaysOff() {
    Rig rig{entry(QStringLiteral("disabled"), false, {})};
    rig.document({});
    QList<FakeMc::Rpc> held;
    QList<FakeMc::Rpc> enables;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&held](const FakeMc::Rpc& rpc) { held.append(rpc); });
    rig.mc.onRpc(QStringLiteral("plugins.enable"), [&enables](const FakeMc::Rpc& rpc) { enables.append(rpc); });
    rig.start({{QStringLiteral("snapShotEnabled"), true}, {QStringLiteral("snapShotShortcut"), kCustom}});
    QTRY_COMPARE(held.size(), 1);
    const QJsonObject moved = held.first().payload.value(QLatin1String("settings")).toObject();
    QCOMPARE(moved.value(QLatin1String("enabled")).toBool(), true);
    // The user switches capture off while the take-over is out: the switch
    // waits for it, and goes after it.
    rig.dispatch("enable", {{QStringLiteral("on"), false}});
    QVERIFY(!rig.switchOn());
    rig.mc.reply(held.first(), QJsonObject());
    QTRY_COMPARE(enables.size(), 1);
    QCOMPARE(held.size(), 1);
    QVERIFY(!rig.switchOn());
    rig.list(entry(QStringLiteral("disabled"), false, moved));
    QTRY_COMPARE(held.size(), 2);
    QCOMPARE(held.last().payload.value(QLatin1String("settings")).toObject(), (QJsonObject{{QStringLiteral("enabled"), false}}));
    rig.mc.reply(enables.first(), QJsonObject());
    rig.mc.reply(held.last(), QJsonObject());
    QJsonObject now = moved;
    now.insert(QStringLiteral("enabled"), false);
    rig.list(entry(QStringLiteral("running"), true, now));
    // The rows are cleared, the plugin holding them, and capture stays off.
    QTRY_VERIFY(!rig.settings()->setting(QStringLiteral("snapShotEnabled")).toBool());
    rig.heardOut();
    QVERIFY(!rig.switchOn());
    QCOMPARE(rig.calls("plugins.saveSettings").size(), 2);
  }

  void setupWaitsForTheSaveThatCarriesItsShortcut() {
    Rig rig{entry(QStringLiteral("running"), true, {{QStringLiteral("enabled"), true}, {QStringLiteral("animations"), false}})};
    QList<FakeMc::Rpc> held;
    rig.mc.onRpc(QStringLiteral("plugins.saveSettings"), [&held](const FakeMc::Rpc& rpc) { held.append(rpc); });
    rig.start({});
    rig.openPage();
    rig.awaitListing();
    const auto shortcut = [&rig] {
      return rig.bridge.state()->value(QStringLiteral("snapShot")).toMap().value(QStringLiteral("shortcut")).toMap();
    };
    // A shortcut saved from the page is out when setup saves another.
    rig.dispatch("record.start");
    rig.dispatch("record.key", {{QStringLiteral("key"), int(Qt::Key_F8)}, {QStringLiteral("modifiers"), int(Qt::ControlModifier | Qt::AltModifier)}});
    QTRY_VERIFY(shortcut().value(QStringLiteral("canSave")).toBool());
    rig.dispatch("shortcut.save");
    QTRY_COMPARE(held.size(), 1);
    const QJsonObject earlier = held.first().payload.value(QLatin1String("settings")).toObject().value(QLatin1String("shortcut")).toObject();
    QCOMPARE(earlier.value(QLatin1String("key")).toString(), QStringLiteral("f8"));
    rig.dispatch("setup.open", {{QStringLiteral("step"), QStringLiteral("shortcut")}});
    QTRY_VERIFY(!rig.wizard().isEmpty());
    rig.dispatch("record.start");
    rig.dispatch("record.key", {{QStringLiteral("key"), int(Qt::Key_F9)}, {QStringLiteral("modifiers"), int(Qt::ControlModifier | Qt::AltModifier)}});
    QTRY_VERIFY(rig.wizard().value(QStringLiteral("doneEnabled")).toBool());
    rig.dispatch("setup.done");
    QVERIFY(!rig.wizard().value(QStringLiteral("doneEnabled")).toBool());
    // The earlier save is taken: setup's is still to go.
    rig.mc.reply(held.first(), QJsonObject());
    rig.heardOut();
    QCOMPARE(held.size(), 1);
    QVERIFY(!rig.wizard().isEmpty());
    QVERIFY(!rig.wizard().value(QStringLiteral("doneEnabled")).toBool());
    rig.list(entry(QStringLiteral("running"), true,
                   {{QStringLiteral("enabled"), true}, {QStringLiteral("animations"), false}, {QStringLiteral("shortcut"), earlier}}));
    QTRY_COMPARE(held.size(), 2);
    const QJsonObject setups = held.last().payload.value(QLatin1String("settings")).toObject().value(QLatin1String("shortcut")).toObject();
    QCOMPARE(setups.value(QLatin1String("key")).toString(), QStringLiteral("f9"));
    rig.mc.refuse(held.last(), QStringLiteral("settings.json cannot be written"));
    // Refused: setup stays open, says so, and keeps its shortcut.
    QTRY_COMPARE(rig.wizard().value(QStringLiteral("details")).toString(),
                 QStringLiteral("Couldn't save the shortcut. settings.json cannot be written"));
    QVERIFY(rig.wizard().value(QStringLiteral("doneEnabled")).toBool());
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
    // The MC lists what it saved before it answers.
    QJsonObject listed = kAnimationsOff;
    listed.insert(QStringLiteral("flash"), false);
    rig.list(entry(QStringLiteral("running"), true, listed));
    rig.mc.reply(save, QJsonObject());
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
