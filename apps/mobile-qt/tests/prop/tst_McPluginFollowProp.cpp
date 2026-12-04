// The plugin list's section for a cluster member (McPluginController) against
// a fake MC that may not know that member: the MC refuses its `plugins` shape
// as an unknown environment, as it does right after it restarts, until the
// cluster learns the member again and announces it. Whatever the order of
// that and of the member going offline and coming back, the member's section
// is there whenever it is online and the MC has known it since it was last
// announced, and never while it is offline. Whoever follows the listing (Snap
// Shot does) hears of each listing that arrives, a change to a plugin's
// settings alone included, and of each section dropped, each from the
// environment it came from, and then reads the settings the MC last listed.
// The plugin's part over the window is there for an environment once its file
// came, and kept from then on; a file the MC would not give says why and is
// asked for again only when the section is listed anew or the user restarts
// the plugin there.

#include "Prop.h"

#include <memory>
#include <optional>

#include "FakeMc.h"
#include "McClient.h"
#include "McPluginController.h"
#include "NativeShell.h"
#include "ShellBridge.h"
#include "ShellStore.h"

namespace prop = halc2::prop;

namespace {

const QString kLocal = QStringLiteral("env-a");
const QString kPeer = QStringLiteral("b");

QJsonObject plugin(int flash) {
  return {{QStringLiteral("id"), QStringLiteral("planner")},
          {QStringLiteral("name"), QStringLiteral("Planner")},
          {QStringLiteral("status"), QStringLiteral("running")},
          {QStringLiteral("revision"), QStringLiteral("r1")},
          {QStringLiteral("settings"), QJsonObject{{QStringLiteral("flash"), flash}}},
          {QStringLiteral("contributes"),
           QJsonObject{{QStringLiteral("slots"),
                        QJsonArray{QJsonObject{{QStringLiteral("slot"), QStringLiteral("window.overlays")},
                                               {QStringLiteral("qml"), QStringLiteral("ui/Overlay.qml")}}}}}}};
}

struct Model {
  bool online = true;
  bool known = true;   // the MC answers the member's `plugins` shape
  bool listed = true;  // the member has a section
  int flash = 0;       // the plugin's one setting, as the MC holds it
  bool serving = true;      // the MC gives the plugin's file
  bool keptLocal = true;    // the part's file came from the local environment
  bool keptPeer = true;     // and from the member
};

struct Sut {
  QTemporaryDir home;
  FakeMc mc;
  std::unique_ptr<ShellBridge> bridge;
  std::unique_ptr<NativeShell> native;
  bool known = true;
  // The plugin's one setting, which only Change changes.
  int flash = 0;
  // Whether the MC gives the plugin's file.
  bool serving = true;
  // The local section's `plugins` shape.
  int local = -1;
  // listingChanged, heard so far.
  int changed = 0;
  // The environment of each `listed`, in the order heard.
  QStringList listedFrom;

  Sut() {
    mc.join(kPeer);
    mc.onShape(QStringLiteral("plugins"), [this](int id, const QJsonObject& shape) {
      if (!known && shape.value(QLatin1String("environment")).toString() == kPeer) {
        mc.send({{QStringLiteral("t"), QStringLiteral("error")}, {QStringLiteral("id"), id}, {QStringLiteral("reason"), QStringLiteral("unknown environment")}});
        mc.forget(id);
        return;
      }
      if (shape.value(QLatin1String("environment")).toString() == kLocal) local = id;
      mc.send({{QStringLiteral("t"), QStringLiteral("plugins")}, {QStringLiteral("id"), id}, {QStringLiteral("plugins"), QJsonArray{plugin(flash)}}});
    });
    mc.onRpc(QStringLiteral("plugins.file"), [this](const FakeMc::Rpc& rpc) {
      if (!serving) return mc.refuse(rpc, QStringLiteral("no files"));
      mc.reply(rpc, QJsonObject{{QStringLiteral("revision"), QStringLiteral("r1")},
                                {QStringLiteral("encoding"), QStringLiteral("utf8")},
                                {QStringLiteral("content"), QStringLiteral("import QtQuick\nItem {}\n")}});
    });
    mc.onRpc(QStringLiteral("plugins.restart"), [this](const FakeMc::Rpc& rpc) { mc.reply(rpc, QJsonValue::Null); });
    mc.onRpc(QStringLiteral("test.barrier"), [this](const FakeMc::Rpc& rpc) { mc.reply(rpc, QJsonValue::Null); });
  }

  // A fresh shell, the member online and known, the MC giving the plugin's
  // file or not.
  void reset(bool serves) {
    native.reset();
    bridge.reset();
    QDir(home.path()).removeRecursively();
    known = true;
    flash = 0;
    serving = serves;
    mc.setOnline(kPeer, true);
    bridge = std::make_unique<ShellBridge>();
    native = std::make_unique<NativeShell>(bridge.get());
    QObject::connect(native->controller<McPluginController>(), &McPluginController::listingChanged, [this] { ++changed; });
    QObject::connect(native->controller<McPluginController>(), &McPluginController::listed,
                     [this](const QString& environment) { listedFrom.append(environment); });
    native->setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    native->controller<McPluginController>()->setCacheDir(home.filePath(QStringLiteral("cache/mc-plugins")));
    native->restoreWindows();
    native->open(mc.origin(), QStringLiteral("mc-token"));
    if (!prop::until([this] { return native->isActive() && native->store()->synchronized(); })) qFatal("the shell did not start");
    // The model starts with both sections listed: a shape still on its way
    // when the first command runs could otherwise meet a forgetful MC.
    if (!prop::until([this] { return listed(kLocal) && listed(kPeer); })) qFatal("the sections were not listed");
    const auto settled = [this](const QString& environment) { return partReady(environment) || !filesError(environment).isEmpty(); };
    if (!prop::until([&] { return settled(kLocal) && settled(kPeer); })) qFatal("the plugin's file was not fetched");
  }

  // Waits for what the MC has sent so far to reach the shell.
  void barrier() {
    bool done = false;
    native->client()->call(native.get(), kLocal, QStringLiteral("test.barrier"), QJsonValue::Null,
                           [&done](const QJsonValue&, const std::optional<QString>&) { done = true; });
    RC_ASSERT(prop::until([&done] { return done; }));
  }

  // The plugin's setting as `environment` last listed it.
  int flashOn(const QString& environment) const {
    const QJsonObject entry = native->controller<McPluginController>()->pluginEntry(environment, QStringLiteral("planner"));
    return entry.value(QLatin1String("settings")).toObject().value(QLatin1String("flash")).toInt(-1);
  }

  // The plugin's part over the window, from `environment`.
  bool partReady(const QString& environment) const {
    for (const QVariant& part : bridge->state()->value(QStringLiteral("mcPlugins")).toMap().value(QStringLiteral("slots")).toList()) {
      const QVariantMap map = part.toMap();
      if (map.value(QStringLiteral("environment")).toString() == environment && map.value(QStringLiteral("pluginId")).toString() == QLatin1String("planner"))
        return true;
    }
    return false;
  }

  // Why the plugin's entry from `environment` is missing a part.
  QString filesError(const QString& environment) const {
    for (const QVariant& each : bridge->state()->value(QStringLiteral("mcPlugins")).toMap().value(QStringLiteral("environments")).toList()) {
      const QVariantMap entry = each.toMap();
      if (entry.value(QStringLiteral("id")).toString() != environment) continue;
      for (const QVariant& plugin : entry.value(QStringLiteral("plugins")).toList()) return plugin.toMap().value(QStringLiteral("filesError")).toString();
    }
    return {};
  }

  bool listed(const QString& environment) const {
    const QVariantList environments = bridge->state()->value(QStringLiteral("mcPlugins")).toMap().value(QStringLiteral("environments")).toList();
    for (const QVariant& each : environments) {
      const QVariantMap entry = each.toMap();
      if (entry.value(QStringLiteral("id")).toString() == environment) return !entry.value(QStringLiteral("plugins")).toList().isEmpty();
    }
    return false;
  }
};

using Command = rc::state::Command<Model, Sut>;

// The member's section listed or not from now on: listed anew, it asks for
// the file it has not kept (a section dropped forgot what failed).
void relist(Model& model, bool listed) {
  if (listed && !model.listed) model.keptPeer = model.keptPeer || model.serving;
  model.listed = listed;
}

// What was heard before a command: listingChanged so far, and `listed` so far.
struct Heard {
  int changed;
  qsizetype listed;
};
Heard heardSoFar(const Sut& sut) { return {sut.changed, sut.listedFrom.size()}; }

// `from`: an environment that sent a listing or had its section dropped
// since `before`, which listingChanged and `listed` for it must have told.
void check(const Model& model, Sut& sut, std::optional<Heard> before = {}, const QString& from = {}) {
  // Three times: the member's news, then its listing, then the files that
  // listing asked for, each answered before the next round.
  sut.barrier();
  sut.barrier();
  sut.barrier();
  RC_ASSERT(sut.listed(kLocal));
  RC_ASSERT(sut.listed(kPeer) == model.listed);
  RC_ASSERT(sut.flashOn(kLocal) == model.flash);
  RC_ASSERT(sut.partReady(kLocal) == model.keptLocal);
  RC_ASSERT(sut.filesError(kLocal).isEmpty() == model.keptLocal);
  RC_ASSERT(sut.partReady(kPeer) == (model.listed && model.keptPeer));
  RC_ASSERT(sut.filesError(kPeer).isEmpty() == (!model.listed || model.keptPeer));
  if (before && !from.isEmpty()) {
    RC_ASSERT(sut.changed > before->changed);
    RC_ASSERT(sut.listedFrom.mid(before->listed).contains(from));
  }
}

// The MC no longer knows the member, as after it restarts; what it already
// follows stays.
struct Forget : Command {
  void checkPreconditions(const Model& model) const override { RC_PRE(model.known); }
  void apply(Model& model) const override { model.known = false; }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    sut.known = false;
    check(next, sut);
  }
  void show(std::ostream& os) const override { os << "Forget"; }
};

// The cluster learns the member and announces it.
struct Learn : Command {
  void checkPreconditions(const Model& model) const override { RC_PRE(!model.known); }
  void apply(Model& model) const override {
    model.known = true;
    relist(model, model.online);
  }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    const Heard before = heardSoFar(sut);
    sut.known = true;
    sut.mc.join(kPeer);
    check(next, sut, before, next.listed && !model.listed ? kPeer : QString());
  }
  void show(std::ostream& os) const override { os << "Learn"; }
};

// The member is announced again, known or not.
struct Announce : Command {
  void apply(Model& model) const override { relist(model, model.listed || (model.known && model.online)); }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    const Heard before = heardSoFar(sut);
    sut.mc.join(kPeer);
    check(next, sut, before, next.listed && !model.listed ? kPeer : QString());
  }
  void show(std::ostream& os) const override { os << "Announce"; }
};

struct Leave : Command {
  void checkPreconditions(const Model& model) const override { RC_PRE(model.online); }
  void apply(Model& model) const override {
    model.online = false;
    model.listed = false;
  }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    const Heard before = heardSoFar(sut);
    sut.mc.setOnline(kPeer, false);
    check(next, sut, before, model.listed ? kPeer : QString());
  }
  void show(std::ostream& os) const override { os << "Leave"; }
};

struct Return : Command {
  void checkPreconditions(const Model& model) const override { RC_PRE(!model.online); }
  void apply(Model& model) const override {
    model.online = true;
    relist(model, model.known);
  }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    const Heard before = heardSoFar(sut);
    sut.mc.setOnline(kPeer, true);
    check(next, sut, before, next.listed ? kPeer : QString());
  }
  void show(std::ostream& os) const override { os << "Return"; }
};

// A plugin's setting changes on the MC, its status as it was: the MC lists it
// again.
struct Change : Command {
  void apply(Model& model) const override { ++model.flash; }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    const Heard before = heardSoFar(sut);
    sut.flash = next.flash;
    sut.mc.send({{QStringLiteral("t"), QStringLiteral("plugins")},
                 {QStringLiteral("id"), sut.local},
                 {QStringLiteral("plugins"), QJsonArray{plugin(sut.flash)}}});
    check(next, sut, before, kLocal);
  }
  void show(std::ostream& os) const override { os << "Change"; }
};

// The MC stops or starts giving the plugin's file.
struct Serve : Command {
  bool serving = *rc::gen::arbitrary<bool>();
  void apply(Model& model) const override { model.serving = serving; }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    sut.serving = serving;
    check(next, sut);
  }
  void show(std::ostream& os) const override { os << "Serve(" << serving << ")"; }
};

// The user restarts the plugin in an environment whose section is listed:
// what failed there is asked for again.
struct Restart : Command {
  bool peer = *rc::gen::arbitrary<bool>();
  void checkPreconditions(const Model& model) const override { RC_PRE(!peer || model.listed); }
  void apply(Model& model) const override {
    bool& kept = peer ? model.keptPeer : model.keptLocal;
    kept = kept || model.serving;
  }
  void run(const Model& model, Sut& sut) const override {
    Model next = model;
    apply(next);
    sut.native->controller<McPluginController>()->handle(
        QStringLiteral("mcPlugins.restart"), QVariantMap{{QStringLiteral("environment"), peer ? kPeer : kLocal}, {QStringLiteral("id"), QStringLiteral("planner")}});
    check(next, sut);
  }
  void show(std::ostream& os) const override { os << "Restart(" << (peer ? "peer" : "local") << ")"; }
};

}  // namespace

class McPluginFollowProp : public QObject {
  Q_OBJECT

private slots:
  void member() {
    Sut sut;
    QVERIFY(rc::check("a member's section is there while it is online and known since its last announcement", [&sut] {
      const bool serving = *rc::gen::arbitrary<bool>();
      sut.reset(serving);
      Model model;
      model.serving = model.keptLocal = model.keptPeer = serving;
      rc::state::check(model, sut, rc::state::gen::execOneOfWithArgs<Forget, Learn, Announce, Leave, Return, Change, Serve, Restart>());
    }));
  }
};

HAL_C2_PROP_MAIN(McPluginFollowProp)
#include "tst_McPluginFollowProp.moc"
