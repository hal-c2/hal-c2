// What FlowsController follows and says (`Shell.state.flows`, features/flows/), as a
// state machine over what moves it: the flows route opening and closing, a flow
// opened with or without its runs, closed, made, switched on or off and deleted
// (named, or the open one by default), another client editing or deleting one, a
// flow that is not on the MC opened, and the connection going and coming back.
//
// After each step the MC has one subscription to the `flows` index while the
// route is open or a flow is, and one to the open flow's stream (with `flowRun`
// only when its runs are followed), and none to any other flow. What the client
// says is the MC's: the flows it has, the open flow's nodes and edges as last
// edited, its runs when followed, the last refusal until a success, and each
// token's answer. The node type catalog is asked once per connection that wants it.

#include "Prop.h"

#include "FakeMc.h"
#include "FlowsController.h"
#include "McClient.h"
#include "NativeShell.h"
#include "NavigationController.h"
#include "SettingsController.h"
#include "ShellBridge.h"

#include <QCoreApplication>
#include <QSet>
#include <QTemporaryDir>

#include <vector>

namespace prop = halc2::prop;

namespace {

const QStringList kFirstFlows = {QStringLiteral("flow-a"), QStringLiteral("flow-b")};
// A flow no MC has: opening it is refused.
const QString kGone = QStringLiteral("flow-gone");
const QStringList kTokens = {QString(), QStringLiteral("t1"), QStringLiteral("t2")};
const QString kNotConnected = QStringLiteral("not connected");
const QString kOpenFirst = QStringLiteral("Open a flow first.");

QString notFound(const QString& flowId) { return QStringLiteral("No flow ") + flowId; }

QString oneOf(const QStringList& values) {
  return *rc::gen::elementOf(std::vector<QString>(values.cbegin(), values.cend()));
}

struct Model {
  bool route = false;
  bool ready = true;
  // On the MC, oldest first.
  QStringList flows = kFirstFlows;
  QHash<QString, int> revision;
  int made = 0;
  QString open;
  bool runs = true;
  QString error;
  // Each token's answer: "" for a success, else the refusal.
  QHash<QString, QString> replies;
  // flow.nodeTypes asked, and whether this connection has asked it.
  int asks = 0;
  bool asked = false;

  // What follows any step: the catalog is wanted while anything flows is shown.
  void settle() {
    if (ready && (route || !open.isEmpty()) && !asked) {
      asked = true;
      ++asks;
    }
  }
  void answer(const QString& token, const QString& refused) {
    if (!token.isEmpty()) replies.insert(token, refused);
  }
  // A call to the MC: refused offline, else by `onMc` (the refusal, or "").
  void called(const QString& token, const std::function<QString()>& onMc) {
    const QString refused = ready ? onMc() : kNotConnected;
    if (refused.isEmpty()) {
      error.clear();
    } else {
      error = refused;
    }
    answer(token, refused);
  }
};

QJsonObject flowEntity(const QString& id) {
  return {{QStringLiteral("id"), id}, {QStringLiteral("name"), id}, {QStringLiteral("enabled"), true},
          {QStringLiteral("concurrency"), 1}, {QStringLiteral("owner"), QJsonObject{{QStringLiteral("type"), QStringLiteral("user")}}},
          {QStringLiteral("held"), QJsonValue::Null}, {QStringLiteral("createdAt"), QStringLiteral("2026-12-01T10:00:00Z")},
          {QStringLiteral("updatedAt"), QStringLiteral("2026-12-01T10:00:00Z")}};
}

QJsonObject nodeEntity(const QString& flowId, const QString& id, int revision, bool hidden) {
  return {{QStringLiteral("id"), id}, {QStringLiteral("flowId"), flowId}, {QStringLiteral("type"), QStringLiteral("core.note")},
          {QStringLiteral("label"), QJsonValue::Null}, {QStringLiteral("config"), QJsonObject{{QStringLiteral("rev"), revision}}},
          {QStringLiteral("position"), QJsonObject{{QStringLiteral("x"), 0}, {QStringLiteral("y"), 0}}},
          {QStringLiteral("collapsed"), false}, {QStringLiteral("origin"), QStringLiteral("user")},
          {QStringLiteral("overrides"), QJsonArray()}, {QStringLiteral("hidden"), hidden}};
}

struct Shell {
  QTemporaryDir home;
  FakeMc mc;
  ShellBridge bridge;
  NativeShell native{&bridge};
  // The MC's flows.
  QStringList flows = kFirstFlows;
  QHash<QString, int> revision;
  int made = 0;
  int asks = 0;
  // Each stream's offset.
  QHash<QString, int> seq;
  // Whether a deleted flow's stream ends before the delete is answered.
  bool endFirst = false;
  // The flow.* calls the client has made and not heard back on; a step settles
  // only once they are answered, or the next step could fail them by going offline.
  QSet<int> inFlight;

  Shell() {
    QObject::connect(native.client(), &McClient::callStarted, [this](int id, const QString&, const QString& method) {
      if (method.startsWith(QLatin1String("flow."))) inFlight.insert(id);
    });
    QObject::connect(native.client(), &McClient::callEnded, [this](int id) { inFlight.remove(id); });
    mc.onShape(QStringLiteral("stream"), [this](int id, const QJsonObject& shape) { serve(id, shape); });
    mc.onRpc(QStringLiteral("flow."), [this](const FakeMc::Rpc& rpc) { answer(rpc); });
    native.client()->setRetryDelays({20});
    native.setStoreDirs(home.filePath(QStringLiteral("state")), home.filePath(QStringLiteral("data")), home.filePath(QStringLiteral("cache")));
    native.controller<SettingsController>()->setDevicePath(home.filePath(QStringLiteral("preferences.json")));
    native.restoreWindows();
    native.open(mc.origin(), QStringLiteral("mc-token"));
    if (!prop::until([this] { return native.isActive() && native.client()->isReady(); })) qFatal("the shell did not connect");
  }

  FlowsController* flowsController() { return native.controller<FlowsController>(); }

  // The offset the client resumes `id` from, or -1 for none.
  qint64 resumedFrom(int id) const {
    for (auto it = mc.subscriptions.crbegin(); it != mc.subscriptions.crend(); ++it) {
      if (it->value(QLatin1String("id")).toInt() != id) continue;
      const QJsonValue offset = it->value(QLatin1String("offset"));
      return offset.isDouble() ? qint64(offset.toDouble()) : -1;
    }
    return -1;
  }

  void serve(int id, const QJsonObject& shape) {
    const QString stream = shape.value(QLatin1String("stream")).toString();
    QJsonArray rows;
    if (stream == QLatin1String("flows")) {
      for (const QString& flow : std::as_const(flows)) rows.append(QJsonArray{QStringLiteral("flow"), flow, flowEntity(flow)});
    } else {
      const QString flow = stream.mid(5);
      if (!flows.contains(flow)) {
        mc.send({{QStringLiteral("t"), QStringLiteral("error")}, {QStringLiteral("id"), id}, {QStringLiteral("reason"), notFound(flow)}});
        mc.forget(id);
        return;
      }
      rows.append(QJsonArray{QStringLiteral("flowNode"), QStringLiteral("node-1"), nodeEntity(flow, QStringLiteral("node-1"), revision.value(flow), false)});
      rows.append(QJsonArray{QStringLiteral("flowNode"), QStringLiteral("node-2"), nodeEntity(flow, QStringLiteral("node-2"), 0, true)});
      rows.append(QJsonArray{QStringLiteral("flowEdge"), QStringLiteral("edge-1"),
                             QJsonObject{{QStringLiteral("id"), QStringLiteral("edge-1")}, {QStringLiteral("flowId"), flow},
                                         {QStringLiteral("from"), QJsonObject{{QStringLiteral("nodeId"), QStringLiteral("node-1")}, {QStringLiteral("port"), QStringLiteral("out")}}},
                                         {QStringLiteral("to"), QJsonObject{{QStringLiteral("nodeId"), QStringLiteral("node-1")}, {QStringLiteral("port"), QStringLiteral("in")}}},
                                         {QStringLiteral("origin"), QStringLiteral("user")}, {QStringLiteral("hidden"), false}}});
      if (shape.value(QLatin1String("kinds")).toObject().contains(QLatin1String("flowRun"))) {
        rows.append(QJsonArray{QStringLiteral("flowRun"), QStringLiteral("run-1"),
                               QJsonObject{{QStringLiteral("id"), QStringLiteral("run-1")}, {QStringLiteral("flowId"), flow},
                                           {QStringLiteral("status"), QStringLiteral("succeeded")}, {QStringLiteral("startedAt"), QStringLiteral("2026-12-01T10:00:00Z")},
                                           {QStringLiteral("endedAt"), QJsonValue::Null}, {QStringLiteral("error"), QJsonValue::Null},
                                           {QStringLiteral("nodes"), QJsonObject()}}});
      }
    }
    const int at = seq.value(stream);
    // A copy as new as the stream needs nothing more; any other gets it whole.
    if (resumedFrom(id) != at) {
      mc.send({{QStringLiteral("t"), QStringLiteral("snapshot")}, {QStringLiteral("id"), id}, {QStringLiteral("offset"), at},
               {QStringLiteral("part"), 0}, {QStringLiteral("rows"), rows}, {QStringLiteral("done"), true},
               {QStringLiteral("handle"), QStringLiteral("h-") + stream}});
    }
    mc.send({{QStringLiteral("t"), QStringLiteral("live")}, {QStringLiteral("id"), id}, {QStringLiteral("offset"), at}});
  }

  // One event on `stream`, to each of its subscribers.
  void emitEvent(const QString& stream, const QString& kind, const QString& id, const QJsonObject& patch) {
    const int at = ++seq[stream];
    for (const int sub : mc.subscribers(QStringLiteral("stream"))) {
      if (mc.shapeOf(sub).value(QLatin1String("stream")).toString() != stream) continue;
      mc.send({{QStringLiteral("t"), QStringLiteral("events")}, {QStringLiteral("id"), sub}, {QStringLiteral("offset"), at},
               {QStringLiteral("events"), QJsonArray{QJsonArray{at, kind, id, patch}}}});
    }
  }

  void edit(const QString& flow) {
    const int rev = ++revision[flow];
    emitEvent(QStringLiteral("flow:") + flow, QStringLiteral("flowNode"), QStringLiteral("node-1"),
              {{QStringLiteral("s"), QJsonObject{{QStringLiteral("config"), QJsonObject{{QStringLiteral("rev"), rev}}}}}});
  }

  void remove(const QString& flow) {
    flows.removeAll(flow);
    emitEvent(QStringLiteral("flows"), QStringLiteral("flow"), flow, {{QStringLiteral("d"), true}});
    for (const int sub : mc.subscribers(QStringLiteral("stream"))) {
      if (mc.shapeOf(sub).value(QLatin1String("stream")).toString() != QStringLiteral("flow:") + flow) continue;
      mc.send({{QStringLiteral("t"), QStringLiteral("end")}, {QStringLiteral("id"), sub}});
      mc.forget(sub);
    }
  }

  void answer(const FakeMc::Rpc& rpc) {
    const QString flow = rpc.payload.value(QLatin1String("flowId")).toString();
    const auto refuseMissing = [&] {
      mc.refuse(rpc, QStringLiteral("FlowNotFound"),
                {{QStringLiteral("_tag"), QStringLiteral("FlowNotFound")}, {QStringLiteral("message"), notFound(flow)}});
    };
    if (rpc.method == QLatin1String("flow.nodeTypes")) {
      ++asks;
      mc.reply(rpc, QJsonObject{{QStringLiteral("nodeTypes"), QJsonArray{QJsonObject{{QStringLiteral("type"), QStringLiteral("core.note")}}}}});
    } else if (rpc.method == QLatin1String("flow.create")) {
      const QString id = QStringLiteral("flow-n%1").arg(++made);
      flows.append(id);
      emitEvent(QStringLiteral("flows"), QStringLiteral("flow"), id, {{QStringLiteral("d"), true}, {QStringLiteral("s"), flowEntity(id)}});
      mc.reply(rpc, QJsonObject{{QStringLiteral("flowId"), id}});
    } else if (!flows.contains(flow)) {
      refuseMissing();
    } else if (rpc.method == QLatin1String("flow.delete")) {
      if (endFirst) remove(flow);
      mc.reply(rpc, QJsonObject());
      if (!endFirst) remove(flow);
    } else {
      mc.reply(rpc, QJsonObject());
    }
  }

  QStringList subscribedStreams() const {
    QStringList streams;
    for (const int id : mc.subscribers(QStringLiteral("stream"))) {
      const QJsonObject shape = mc.shapeOf(id);
      const bool runs = shape.value(QLatin1String("kinds")).toObject().contains(QLatin1String("flowRun"));
      streams.append(shape.value(QLatin1String("stream")).toString() + (runs ? QStringLiteral("+runs") : QString()));
    }
    streams.sort();
    return streams;
  }

  static QStringList ids(const QVariant& list) {
    QStringList ids;
    for (const QVariant& row : list.toList()) ids.append(row.toMap().value(QStringLiteral("id")).toString());
    return ids;
  }

  // Waits for the client to settle on what the model says, then holds it to that.
  void check(const Model& model) {
    QStringList streams;
    if (model.ready && (model.route || !model.open.isEmpty())) streams.append(QStringLiteral("flows"));
    if (model.ready && !model.open.isEmpty()) {
      streams.append(QStringLiteral("flow:") + model.open + (model.runs ? QStringLiteral("+runs") : QString()));
    }
    streams.sort();
    QStringList flowsShown = model.flows;
    flowsShown.sort();
    QVariantMap replies;
    for (auto it = model.replies.cbegin(); it != model.replies.cend(); ++it) {
      replies.insert(it.key(), it.value());
    }
    const auto state = [this] { return flowsController()->state(); };
    const auto repliesSaid = [&] {
      QVariantMap said;
      const QVariantMap all = state().value(QStringLiteral("replies")).toMap();
      for (auto it = all.cbegin(); it != all.cend(); ++it) said.insert(it.key(), it.value().toMap().value(QStringLiteral("error")));
      return said;
    };
    const bool shown = model.ready && !model.open.isEmpty();
    const auto openRight = [&] {
      const QVariantMap now = state();
      if (!shown) return true;
      const QVariantList nodes = now.value(QStringLiteral("nodes")).toList();
      return !now.value(QStringLiteral("loading")).toBool() && ids(nodes) == QStringList{QStringLiteral("node-1")} &&
             nodes.first().toMap().value(QStringLiteral("config")).toMap().value(QStringLiteral("rev")).toInt() == model.revision.value(model.open) &&
             ids(now.value(QStringLiteral("edges"))) == QStringList{QStringLiteral("edge-1")} &&
             ids(now.value(QStringLiteral("runs"))) == (model.runs ? QStringList{QStringLiteral("run-1")} : QStringList()) &&
             now.value(QStringLiteral("flow")).toMap().value(QStringLiteral("id")).toString() == model.open;
    };
    const bool indexShown = model.ready && (model.route || !model.open.isEmpty());
    const auto settled = [&] {
      const QVariantMap now = state();
      return inFlight.isEmpty() && native.client()->isReady() == model.ready && subscribedStreams() == streams && asks == model.asks &&
             now.value(QStringLiteral("openFlowId")).toString() == model.open &&
             now.value(QStringLiteral("error")).toString() == model.error && repliesSaid() == replies && openRight() &&
             (!indexShown || ids(now.value(QStringLiteral("flows"))) == flowsShown);
    };
    // Offline calls are answered "not connected" by a posted event, not a call the
    // client tracks; deliver those first, so a step whose state already looks right
    // (a token used twice) cannot settle before its own answer lands.
    QCoreApplication::processEvents();
    prop::until(settled);
    const QVariantMap now = state();
    RC_ASSERT(inFlight.isEmpty());
    RC_ASSERT(native.client()->isReady() == model.ready);
    RC_ASSERT(subscribedStreams() == streams);
    RC_ASSERT(asks == model.asks);
    RC_ASSERT(now.value(QStringLiteral("openFlowId")).toString() == model.open);
    RC_ASSERT(now.value(QStringLiteral("error")).toString() == model.error);
    RC_ASSERT(repliesSaid() == replies);
    RC_ASSERT(openRight());
    if (indexShown) RC_ASSERT(ids(now.value(QStringLiteral("flows"))) == flowsShown);
    if (model.open.isEmpty()) {
      RC_ASSERT(now.value(QStringLiteral("nodes")).toList().isEmpty());
      RC_ASSERT(now.value(QStringLiteral("followsRuns")).toBool() == false);
    } else {
      RC_ASSERT(now.value(QStringLiteral("followsRuns")).toBool() == model.runs);
    }
    if (model.asks > 0 && model.ready) RC_ASSERT(!now.value(QStringLiteral("nodeTypes")).toList().isEmpty());
  }
};

using Command = rc::state::Command<Model, Shell>;

struct SetRoute : Command {
  bool open = *rc::gen::arbitrary<bool>();
  void apply(Model& model) const override {
    model.route = open;
    model.settle();
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    shell.native.controller<NavigationController>()->open(
        NavigationController::Route::of(open ? QStringLiteral("flows") : QStringLiteral("usage")));
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "SetRoute(" << open << ")"; }
};

struct OpenFlow : Command {
  QString flow;
  bool runs = *rc::gen::arbitrary<bool>();
  explicit OpenFlow(const Model& model) : flow(oneOf(model.flows + QStringList{kGone})) {}
  void checkPreconditions(const Model& model) const override { RC_PRE(model.flows.contains(flow) || flow == kGone); }
  void apply(Model& model) const override {
    model.open = flow;
    model.runs = runs;
    // The catalog is asked as the flow opens, before the MC refuses it.
    model.settle();
    if (model.ready && !model.flows.contains(flow)) {
      model.open.clear();
      model.error = notFound(flow);
    }
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    RC_ASSERT(shell.flowsController()->handle(QStringLiteral("flow.open"),
                                              QVariantMap{{QStringLiteral("flowId"), flow}, {QStringLiteral("runs"), runs}}));
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "OpenFlow(" << flow.toStdString() << ", runs " << runs << ")"; }
};

struct CloseFlow : Command {
  void apply(Model& model) const override {
    model.open.clear();
    model.settle();
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    RC_ASSERT(shell.flowsController()->handle(QStringLiteral("flow.close"), QVariantMap()));
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "CloseFlow"; }
};

struct Create : Command {
  QString token = oneOf(kTokens);
  void apply(Model& model) const override {
    QString made;
    model.called(token, [&] {
      made = QStringLiteral("flow-n%1").arg(++model.made);
      model.flows.append(made);
      return QString();
    });
    if (!made.isEmpty()) {
      model.open = made;
      model.runs = true;
    }
    model.settle();
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    QVariantMap payload{{QStringLiteral("name"), QStringLiteral("New flow")}};
    if (!token.isEmpty()) payload.insert(QStringLiteral("token"), token);
    RC_ASSERT(shell.flowsController()->handle(QStringLiteral("flow.create"), payload));
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "Create(" << token.toStdString() << ")"; }
};

// An action on one flow: the open one, or the one it names.
struct OnFlow : Command {
  QString named;
  QString token = oneOf(kTokens);
  explicit OnFlow(const Model& model)
      : named(*rc::gen::arbitrary<bool>() ? oneOf(model.flows + QStringList{kGone}) : QString()) {}
  void checkPreconditions(const Model& model) const override { RC_PRE(named.isEmpty() || named == kGone || model.flows.contains(named)); }
  QString target(const Model& model) const { return named.isEmpty() ? model.open : named; }
  // Whatever happens: the refusal, or "" with the step's effect applied.
  void act(Model& model, const std::function<void(const QString&)>& done) const {
    const QString flow = target(model);
    if (flow.isEmpty()) {
      model.error = kOpenFirst;
      model.answer(token, kOpenFirst);
      return;
    }
    model.called(token, [&] {
      if (!model.flows.contains(flow)) return notFound(flow);
      done(flow);
      return QString();
    });
  }
  QVariantMap payload() const {
    QVariantMap payload;
    if (!named.isEmpty()) payload.insert(QStringLiteral("flowId"), named);
    if (!token.isEmpty()) payload.insert(QStringLiteral("token"), token);
    return payload;
  }
};

struct SetEnabled : OnFlow {
  bool enabled = *rc::gen::arbitrary<bool>();
  using OnFlow::OnFlow;
  void apply(Model& model) const override {
    act(model, [](const QString&) {});
    model.settle();
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    QVariantMap input = payload();
    input.insert(QStringLiteral("enabled"), enabled);
    RC_ASSERT(shell.flowsController()->handle(QStringLiteral("flow.setEnabled"), input));
    shell.check(expected);
  }
  void show(std::ostream& os) const override {
    os << "SetEnabled(" << named.toStdString() << ", " << enabled << ", " << token.toStdString() << ")";
  }
};

struct Delete : OnFlow {
  bool endFirst = *rc::gen::arbitrary<bool>();
  using OnFlow::OnFlow;
  void apply(Model& model) const override {
    act(model, [&model](const QString& flow) {
      model.flows.removeAll(flow);
      if (model.open == flow) model.open.clear();
    });
    model.settle();
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    shell.endFirst = endFirst;
    RC_ASSERT(shell.flowsController()->handle(QStringLiteral("flow.delete"), payload()));
    shell.check(expected);
  }
  void show(std::ostream& os) const override {
    os << "Delete(" << named.toStdString() << ", " << token.toStdString() << ", end first " << endFirst << ")";
  }
};

// Another client edits a flow: only its subscribers hear.
struct EditElsewhere : Command {
  QString flow;
  explicit EditElsewhere(const Model& model) : flow(model.flows.isEmpty() ? QString() : oneOf(model.flows)) {}
  void checkPreconditions(const Model& model) const override { RC_PRE(model.ready && model.flows.contains(flow)); }
  void apply(Model& model) const override { ++model.revision[flow]; }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    shell.edit(flow);
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "EditElsewhere(" << flow.toStdString() << ")"; }
};

struct DeleteElsewhere : Command {
  QString flow;
  explicit DeleteElsewhere(const Model& model) : flow(model.flows.isEmpty() ? QString() : oneOf(model.flows)) {}
  void checkPreconditions(const Model& model) const override { RC_PRE(model.ready && model.flows.contains(flow)); }
  void apply(Model& model) const override {
    model.flows.removeAll(flow);
    if (model.open == flow) model.open.clear();
    model.settle();
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    shell.remove(flow);
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "DeleteElsewhere(" << flow.toStdString() << ")"; }
};

struct GoOffline : Command {
  void checkPreconditions(const Model& model) const override { RC_PRE(model.ready); }
  void apply(Model& model) const override {
    model.ready = false;
    model.asked = false;
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    shell.mc.stopAccepting();
    shell.mc.drop();
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "GoOffline"; }
};

struct GoOnline : Command {
  void checkPreconditions(const Model& model) const override { RC_PRE(!model.ready); }
  void apply(Model& model) const override {
    model.ready = true;
    model.settle();
    // A flow opened offline that the MC does not have is refused on the way back.
    if (!model.open.isEmpty() && !model.flows.contains(model.open)) {
      model.error = notFound(model.open);
      model.open.clear();
    }
  }
  void run(const Model& model, Shell& shell) const override {
    Model expected = model;
    apply(expected);
    shell.mc.startAccepting();
    shell.check(expected);
  }
  void show(std::ostream& os) const override { os << "GoOnline"; }
};

}  // namespace

class FlowsProp : public QObject {
  Q_OBJECT

private slots:
  void followsWhatIsOpen() {
    QVERIFY(rc::check("the client follows the index and the open flow only, and says what the MC has", [] {
      Shell shell;
      rc::state::check(Model{}, shell,
                       rc::state::gen::execOneOfWithArgs<SetRoute, OpenFlow, OpenFlow, CloseFlow, Create, SetEnabled, Delete,
                                                         EditElsewhere, EditElsewhere, DeleteElsewhere, GoOffline, GoOnline>());
    }));
  }
};

HAL_C2_PROP_MAIN(FlowsProp)
#include "tst_FlowsProp.moc"
