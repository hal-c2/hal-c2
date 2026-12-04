// The take-over of the device's old Snap Shot rows (SnapShotController) as a
// state machine over two fake MCs, as the desktop's
// tests/hub/snap_shot_take_over_prop.rs runs it: the MC the device is on lists
// the plugin, the device moves to the other MC (which answers what the MC it
// leaves still had out as dropped), the MC answers the take-over's call (its
// save, then its plugins.enable), taking it or refusing it, and the retry
// timer fires.
//
// Each MC gets its full retry budget: a refusal is charged only to the MC that
// sent it, and the MC the device moves to starts afresh. No take-over call
// goes to an MC the device is not on. The device's rows stay until both steps
// succeed on the MC the device is on, and the next listing offers a refused
// take-over again.

#include "Prop.h"

#include <memory>
#include <optional>

#include "FakeMc.h"
#include "McClient.h"
#include "McPluginController.h"
#include "NativeShell.h"
#include "SettingsController.h"
#include "ShellBridge.h"
#include "ShellStore.h"
#include "SnapShotBackend.h"
#include "SnapShotController.h"

namespace prop = halc2::prop;

namespace {

constexpr int kRetries = 3;

// A desktop portal that has answered.
class Portal : public SnapShotBackend {
public:
  using SnapShotBackend::SnapShotBackend;
  Session session() const override {
    Session session;
    session.ready = true;
    session.mode = QStringLiteral("portal");
    session.backend = QStringLiteral("screenshot-portal");
    return session;
  }
  void play(const QString&) override {}
};

[[maybe_unused]] const bool installed = [] {
  QProcessEnvironment env;
  env.insert(QStringLiteral("XDG_SESSION_TYPE"), QStringLiteral("wayland"));
  SnapShotBackend::setEnvironment(env);
  SnapShotBackend::setPortalFactory([](const SnapShotBackend::Platform&, QObject* parent) -> SnapShotBackend* { return new Portal(parent); });
  // Only Fire runs the retry timer.
  SnapShotController::setMigrationRetryMs(3600000);
  return true;
}();

// The MC's listing of the plugin: turned on for the take-over, or never.
QJsonObject entry(bool on) {
  QJsonArray permissions;
  for (const char* id : {"globalShortcuts", "drafts:attach"})
    permissions.append(QJsonObject{{QStringLiteral("id"), QLatin1String(id)}, {QStringLiteral("granted"), on}});
  return {{QStringLiteral("id"), QStringLiteral("snapshot")},
          {QStringLiteral("name"), QStringLiteral("Snap Shot")},
          {QStringLiteral("status"), on ? QStringLiteral("running") : QStringLiteral("disabled")},
          {QStringLiteral("enabled"), on},
          {QStringLiteral("revision"), QStringLiteral("1")},
          {QStringLiteral("runsCode"), true},
          {QStringLiteral("settings"), QJsonObject{{QStringLiteral("enabled"), on}}},
          {QStringLiteral("settingsSchema"), QJsonArray()},
          {QStringLiteral("permissions"), permissions}};
}

enum class Step { Save, Enable };

struct Model {
  int current = 0;
  // The MC turned the plugin on for the take-over.
  bool on[2]{false, false};
  // The MC the retry budget is being spent on, and what it has spent.
  int target = 0;
  int charged = 0;
  bool armed = false;
  // The take-over's call out, on the MC the device is on.
  std::optional<Step> out;
  bool cleared = false;

  // The take-over is offered on the MC the device is on (which has listed
  // the plugin): whether it went.
  bool offer() {
    if (target != current) {
      target = current;
      charged = 0;
      armed = false;
    }
    if (cleared || out || on[current]) return false;
    out = Step::Save;
    return true;
  }
  void refused() {
    out.reset();
    if (charged >= kRetries) return;
    ++charged;
    armed = true;
  }
};

struct Sut {
  QTemporaryDir home;
  FakeMc mcs[2];
  bool on[2]{false, false};
  // The take-over's calls each MC has not answered.
  QList<FakeMc::Rpc> held[2];
  std::unique_ptr<ShellBridge> bridge;
  std::unique_ptr<NativeShell> native;

  Sut() {
    for (int i = 0; i < 2; ++i) {
      FakeMc& mc = mcs[i];
      mc.name = i == 0 ? QStringLiteral("mc-a") : QStringLiteral("mc-b");
      mc.environmentId = i == 0 ? QStringLiteral("env-a") : QStringLiteral("env-b");
      mc.onShape(QStringLiteral("config"), [&mc](int id, const QJsonObject&) {
        mc.send({{QStringLiteral("t"), QStringLiteral("config")},
                 {QStringLiteral("id"), id},
                 {QStringLiteral("mc"), mc.name},
                 {QStringLiteral("config"), QJsonObject{{QStringLiteral("settings"), QJsonObject()}}}});
      });
      mc.onShape(QStringLiteral("plugins"), [this, i](int id, const QJsonObject&) { sendListing(i, id); });
      for (const char* method : {"plugins.saveSettings", "plugins.enable"})
        mc.onRpc(QString::fromLatin1(method), [this, i](const FakeMc::Rpc& rpc) { held[i].append(rpc); });
      mc.onRpc(QStringLiteral("test.roundTrip"), [&mc](const FakeMc::Rpc& rpc) { mc.reply(rpc, QJsonObject()); });
    }
  }

  void sendListing(int i, int id) {
    mcs[i].send({{QStringLiteral("t"), QStringLiteral("plugins")}, {QStringLiteral("id"), id}, {QStringLiteral("plugins"), QJsonArray{entry(on[i])}}});
  }
  void list(int i) {
    for (int id : mcs[i].subscribers(QStringLiteral("plugins"))) sendListing(i, id);
  }

  // A fresh home with capture on in the device's old rows, on MC A.
  void reset() {
    native.reset();
    bridge.reset();
    QDir(home.path()).removeRecursively();
    for (int i = 0; i < 2; ++i) {
      on[i] = false;
      held[i].clear();
      mcs[i].calls.clear();
    }
    bridge = std::make_unique<ShellBridge>();
    native = std::make_unique<NativeShell>(bridge.get());
    native->setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    settings()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    settings()->set(QStringLiteral("snapShotEnabled"), true);
    native->restoreWindows();
    native->open(mcs[0].origin(), QStringLiteral("mc-token"));
    if (!prop::until([this] { return native->isActive() && native->store()->synchronized() && held[0].size() == 1; }))
      qFatal("the take-over was not offered on the first MC");
  }

  SettingsController* settings() const { return native->controller<SettingsController>(); }
  QTimer* retry() const { return native->controller<SnapShotController>()->findChild<QTimer*>(QStringLiteral("snapShotMigrationRetry")); }

  // The take-over's calls made on MC `i` so far.
  int takeOvers(int i) const {
    int count = 0;
    for (const FakeMc::Rpc& rpc : mcs[i].calls)
      count += rpc.method == QLatin1String("plugins.enable") ||
               (rpc.method == QLatin1String("plugins.saveSettings") && rpc.payload.value(QLatin1String("fillMissing")).toBool());
    return count;
  }

  // Waits until MC `i` has heard all the client sent after what it heard
  // from the MC so far: one round trip lets the client hear it out, the
  // second carries whatever it sent in turn. Each trip must be answered by
  // the MC: a "not connected" or "disconnected" error never reached it.
  void heardOut(int i) {
    for (int trip = 0; trip < 2; ++trip) {
      bool back = false;
      std::optional<QString> error;
      QObject context;
      native->client()->call(&context, mcs[i].environmentId, QStringLiteral("test.roundTrip"), QJsonObject(),
                             [&back, &error](const QJsonValue&, const std::optional<QString>& failed) {
                               back = true;
                               error = failed;
                             });
      RC_ASSERT(prop::until([&back] { return back; }));
      RC_ASSERT(error.value_or(QString()) == QString());
      RC_ASSERT(!error.has_value());
    }
  }
};

using Command = rc::state::Command<Model, Sut>;

// Applies the command to a copy of the model, runs it, and checks the app
// against the copy: the take-over calls each MC was sent, the call out, the
// retry timer and the rows.
template <typename Self>
struct Op : Command {
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    int made[2]{sut.takeOvers(0), sut.takeOvers(1)};
    const bool offered = static_cast<const Self*>(this)->offers(next);
    static_cast<const Self*>(this)->act(model, sut);
    sut.heardOut(next.current);
    for (int i = 0; i < 2; ++i) {
      const int expected = offered && i == next.current ? 1 : 0;
      RC_ASSERT(sut.takeOvers(i) - made[i] == expected);
    }
    RC_ASSERT(sut.held[1 - next.current].isEmpty());
    RC_ASSERT(sut.held[next.current].size() == (next.out ? 1 : 0));
    if (next.out) {
      // The call out is the step the model expects, named for the MC that
      // got it, not one meant for the MC the device left.
      const FakeMc::Rpc& rpc = sut.held[next.current].first();
      RC_ASSERT(rpc.method == (*next.out == Step::Save ? QLatin1String("plugins.saveSettings") : QLatin1String("plugins.enable")));
      RC_ASSERT(rpc.environment == sut.mcs[next.current].environmentId);
    }
    RC_ASSERT(sut.retry()->isActive() == next.armed);
    RC_ASSERT(sut.settings()->setting(QStringLiteral("snapShotEnabled")).toBool() == !next.cleared);
  }
  void apply(Model& model) const override { static_cast<const Self*>(this)->offers(model); }
};

// The MC the device is on lists the plugin again.
struct List : Op<List> {
  // Applies the command to the model: whether the take-over goes out.
  bool offers(Model& model) const { return model.offer(); }
  void act(const Model& model, Sut& sut) const { sut.list(model.current); }
  void show(std::ostream& os) const override { os << "List"; }
};

// The device moves to the other MC. What the MC it leaves had out is
// answered as dropped, a refusal from that MC; the one it moves to lists the
// plugin as it connects.
struct Switch : Op<Switch> {
  bool offers(Model& model) const {
    if (model.out) model.refused();
    model.current = 1 - model.current;
    return model.offer();
  }
  void act(const Model& model, Sut& sut) const {
    const int to = 1 - model.current;
    sut.held[model.current].clear();
    sut.native->open(sut.mcs[to].origin(), QStringLiteral("mc-token"));
    const QString env = sut.mcs[to].environmentId;
    RC_ASSERT(prop::until([&] {
      const auto* plugins = sut.native->controller<McPluginController>();
      return sut.native->client()->environment() == env && sut.native->store()->synchronized() &&
             !plugins->pluginEntry(env, QStringLiteral("snapshot")).isEmpty();
    }));
  }
  void show(std::ostream& os) const override { os << "Switch"; }
};

// The MC the device is on answers the take-over's call: taking it (and
// listing what it took) or refusing it.
struct Answer : Op<Answer> {
  bool ok = *rc::gen::arbitrary<bool>();
  void checkPreconditions(const Model& model) const override { RC_PRE(model.out.has_value()); }
  bool offers(Model& model) const {
    if (!ok) {
      model.refused();
      return false;
    }
    if (*model.out == Step::Save) {
      model.out = Step::Enable;
      return true;
    }
    model.out.reset();
    model.on[model.current] = true;
    model.cleared = true;
    model.charged = 0;
    return false;
  }
  void act(const Model& model, Sut& sut) const {
    const int i = model.current;
    const FakeMc::Rpc rpc = sut.held[i].takeFirst();
    if (!ok) return sut.mcs[i].refuse(rpc, QStringLiteral("busy"));
    sut.mcs[i].reply(rpc, QJsonObject());
    if (rpc.method == QLatin1String("plugins.enable")) sut.on[i] = true;
    sut.list(i);
  }
  void show(std::ostream& os) const override { os << "Answer " << (ok ? "taken" : "refused"); }
};

// The retry timer's time passes.
struct Fire : Op<Fire> {
  bool offers(Model& model) const { return std::exchange(model.armed, false) && model.offer(); }
  void act(const Model&, Sut& sut) const {
    QTimer* retry = sut.retry();
    if (!retry->isActive()) return;
    retry->start(0);
    RC_ASSERT(prop::until([retry] { return !retry->isActive(); }));
  }
  void show(std::ostream& os) const override { os << "Fire"; }
};

}  // namespace

class SnapShotTakeOverProp : public QObject {
  Q_OBJECT

private slots:
  void eachMcGetsItsOwnRetries() {
    Sut sut;
    QVERIFY(rc::check("each MC gets its own take-over retries, none goes to an MC the device left, and the rows stay until it is done", [&sut] {
      sut.reset();
      Model model;
      model.out = Step::Save;
      rc::state::check(model, sut, rc::state::gen::execOneOfWithArgs<List, Switch, Answer, Answer, Answer, Fire, Fire>());
    }));
  }
};

HAL_C2_PROP_MAIN(SnapShotTakeOverProp)
#include "tst_SnapShotTakeOverProp.moc"
