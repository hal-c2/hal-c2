// Flows on the device (features/flows/editor.feature, features/flows/mobile.feature):
// the MC's flows as its `flows` and `flow:<id>` streams and flow.* calls
// (apps/server-ex's HalC2.Flows), and the screens the user works them from:
// the phone's list and outline (FlowsScreen, FlowOutline) and a tablet's
// node editor (FlowsPage, NodeEditor).

#include <QJsonArray>
#include <QJsonObject>
#include <QQuickItem>
#include <QQuickWindow>
#include <QRegularExpression>

#include <algorithm>

#include "CommandPaletteController.h"
#include "FakeThreads.h"
#include "Harness.h"
#include "NativeShell.h"
#include "World.h"

#define S QStringLiteral

namespace {

const QString kAt = S("2026-12-01T10:00:00Z");

QJsonObject port(const QString& id, const QString& label, const QString& type) {
  return {{S("id"), id}, {S("label"), label}, {S("type"), type}};
}

QJsonObject spec(const QString& type, const QString& label, const QString& category, const QString& role, const QJsonArray& inputs,
                 const QJsonArray& outputs, const QJsonArray& config = {}) {
  return {{S("type"), type},         {S("label"), label},     {S("description"), QString()}, {S("category"), category},
          {S("role"), role},         {S("pluginId"), QJsonValue::Null}, {S("inputs"), inputs}, {S("outputs"), outputs},
          {S("config"), config},     {S("permissions"), QJsonArray()}};
}

// The node types the MC offers (flow.nodeTypes).
const QJsonArray& catalog() {
  static const QJsonArray types{
      spec(S("trigger.manual"), S("Manual trigger"), S("trigger"), S("trigger"), {}, {port(S("event"), S("Event"), S("event"))}),
      spec(S("trigger.slack"), S("Slack message"), S("trigger"), S("trigger"), {}, {port(S("message"), S("Message"), S("text"))}),
      spec(S("trigger.schedule"), S("Schedule"), S("trigger"), S("trigger"), {}, {port(S("event"), S("Event"), S("event"))}),
      spec(S("text.template"), S("Template"), S("transform"), S("step"), {port(S("input"), S("Input"), S("any"))}, {port(S("text"), S("Text"), S("text"))},
           {QJsonObject{{S("key"), S("template")}, {S("label"), S("Template")}, {S("type"), S("text")}}}),
      spec(S("slack.post"), S("Post to Slack"), S("effect"), S("effect"), {port(S("text"), S("Text"), S("text"))}, {}),
  };
  return types;
}

QJsonObject typeLabelled(const QString& label) {
  for (const QJsonValue& type : catalog()) {
    if (type[S("label")].toString() == label) return type.toObject();
  }
  fail(S("no node type is called %1").arg(label));
}

// The MC's flows: their ids by name, and what it says to a wire.
struct FakeFlows {
  QHash<QString, QString> ids;
  int made = 0;
  QHash<QString, QString> refuseWires;
};

QString stream(const QString& flowId) {
  return S("flow:") + flowId;
}

QMap<QString, QJsonObject>& entities(FakeMc& mc, const QString& name) {
  return mc.part<FakeStreams>().threads[name];
}

// Takes an entity off a stream, telling whoever follows it.
void removeEntity(FakeMc& mc, const QString& name, const QString& kind, const QString& id) {
  changeEntity(mc, name, kind, id, {{S("d"), true}});
  entities(mc, name).remove(kind + QLatin1Char('\n') + id);
}

// The flow called `name` on the MC, made (on) when it has none.
QString flowCalled(FakeMc& mc, const QString& name) {
  FakeFlows& fake = mc.part<FakeFlows>();
  if (const QString id = fake.ids.value(name); !id.isEmpty()) return id;
  const QString id = S("flow-%1").arg(++fake.made);
  fake.ids.insert(name, id);
  // Its own stream, empty until it gets nodes: the MC has it from the start.
  entities(mc, stream(id));
  setEntity(mc, S("flows"), S("flow"), id,
            {{S("id"), id}, {S("name"), name}, {S("enabled"), true}, {S("concurrency"), 1}, {S("owner"), QJsonObject{{S("type"), S("user")}}},
             {S("held"), QJsonValue::Null}, {S("createdAt"), kAt}, {S("updatedAt"), kAt}});
  return id;
}

QJsonObject flowEntity(FakeMc& mc, const QString& flowId) {
  return entities(mc, S("flows")).value(S("flow\n") + flowId);
}

QList<QJsonObject> nodesOf(FakeMc& mc, const QString& flowId) {
  QList<QJsonObject> nodes;
  const QMap<QString, QJsonObject>& all = entities(mc, stream(flowId));
  for (auto it = all.cbegin(); it != all.cend(); ++it) {
    if (it.key().startsWith(QLatin1String("flowNode\n"))) nodes.append(*it);
  }
  return nodes;
}

QList<QJsonObject> edgesOf(FakeMc& mc, const QString& flowId) {
  QList<QJsonObject> edges;
  const QMap<QString, QJsonObject>& all = entities(mc, stream(flowId));
  for (auto it = all.cbegin(); it != all.cend(); ++it) {
    if (it.key().startsWith(QLatin1String("flowEdge\n"))) edges.append(*it);
  }
  return edges;
}

QString titleOf(const QJsonObject& node) {
  const QString label = node[S("label")].toString();
  if (!label.isEmpty()) return label;
  for (const QJsonValue& type : catalog()) {
    if (type[S("type")] == node[S("type")]) return type[S("label")].toString();
  }
  return node[S("type")].toString();
}

// The node of the flow titled `title`.
QString nodeTitled(FakeMc& mc, const QString& flowId, const QString& title) {
  for (const QJsonObject& node : nodesOf(mc, flowId)) {
    if (titleOf(node) == title) return node[S("id")].toString();
  }
  fail(S("the flow has no node titled %1").arg(title));
}

QString addNode(FakeMc& mc, const QString& flowId, const QString& type, const QJsonObject& position) {
  FakeFlows& fake = mc.part<FakeFlows>();
  const QString id = S("node-%1").arg(++fake.made);
  setEntity(mc, stream(flowId), S("flowNode"), id,
            {{S("id"), id}, {S("flowId"), flowId}, {S("type"), type}, {S("label"), QJsonValue::Null}, {S("config"), QJsonObject()},
             {S("position"), position}, {S("collapsed"), false}, {S("origin"), S("user")}, {S("overrides"), QJsonArray()}, {S("hidden"), false}});
  return id;
}

QString addNodeTitled(FakeMc& mc, const QString& flowId, const QString& title) {
  const int count = int(nodesOf(mc, flowId).size());
  return addNode(mc, flowId, typeLabelled(title)[S("type")].toString(), QJsonObject{{S("x"), 0}, {S("y"), count * 160}});
}

QString addEdge(FakeMc& mc, const QString& flowId, const QJsonObject& from, const QJsonObject& to) {
  const QString id = S("edge-%1").arg(++mc.part<FakeFlows>().made);
  setEntity(mc, stream(flowId), S("flowEdge"), id,
            {{S("id"), id}, {S("flowId"), flowId}, {S("from"), from}, {S("to"), to}, {S("origin"), S("user")}, {S("hidden"), false}});
  return id;
}

// A wire from the first output of `from` to the first input of `to`.
void wire(FakeMc& mc, const QString& flowId, const QString& from, const QString& to) {
  const QString fromId = nodeTitled(mc, flowId, from);
  const QString toId = nodeTitled(mc, flowId, to);
  addEdge(mc, flowId, {{S("nodeId"), fromId}, {S("port"), typeLabelled(from)[S("outputs")][0][S("id")]}},
          {{S("nodeId"), toId}, {S("port"), typeLabelled(to)[S("inputs")][0][S("id")]}});
}

QString runOf(FakeMc& mc, const QString& flowId, const QString& status, const QJsonObject& nodes, const QString& trigger = {}) {
  const QString id = S("run-%1").arg(++mc.part<FakeFlows>().made);
  setEntity(mc, stream(flowId), S("flowRun"), id,
            {{S("id"), id}, {S("flowId"), flowId},
             {S("trigger"), QJsonObject{{S("nodeId"), trigger}, {S("key"), id}, {S("summary"), S("Run now")}}},
             {S("status"), status}, {S("startedAt"), kAt}, {S("endedAt"), QJsonValue::Null}, {S("error"), QJsonValue::Null}, {S("nodes"), nodes}});
  return id;
}

void answer(FakeMc& mc, const FakeMc::Rpc& rpc) {
  FakeFlows& fake = mc.part<FakeFlows>();
  const QJsonObject& in = rpc.payload;
  const QString flowId = in[S("flowId")].toString();
  const QString& method = rpc.method;
  if (method == QLatin1String("flow.nodeTypes")) {
    mc.reply(rpc, QJsonObject{{S("nodeTypes"), catalog()}});
    return;
  }
  if (method == QLatin1String("flow.create")) {
    mc.reply(rpc, QJsonObject{{S("flowId"), flowCalled(mc, in[S("name")].toString())}});
    return;
  }
  if (flowEntity(mc, flowId).isEmpty()) {
    mc.refuse(rpc, S("FlowNotFound"), {{S("_tag"), S("FlowNotFound")}, {S("message"), S("No flow %1.").arg(flowId)}});
    return;
  }
  QJsonValue result = QJsonObject();
  if (method == QLatin1String("flow.rename")) {
    fake.ids.remove(flowEntity(mc, flowId)[S("name")].toString());
    fake.ids.insert(in[S("name")].toString(), flowId);
    setEntity(mc, S("flows"), S("flow"), flowId, {{S("name"), in[S("name")]}});
  } else if (method == QLatin1String("flow.delete")) {
    fake.ids.remove(flowEntity(mc, flowId)[S("name")].toString());
    removeEntity(mc, S("flows"), S("flow"), flowId);
  } else if (method == QLatin1String("flow.setEnabled")) {
    setEntity(mc, S("flows"), S("flow"), flowId, {{S("enabled"), in[S("enabled")]}});
  } else if (method == QLatin1String("flow.node.add")) {
    result = QJsonObject{{S("nodeId"), addNode(mc, flowId, in[S("type")].toString(), in[S("position")].toObject())}};
  } else if (method == QLatin1String("flow.node.update")) {
    const QString nodeId = in[S("nodeId")].toString();
    QJsonObject fields;
    if (in.contains(S("label"))) fields.insert(S("label"), in[S("label")]);
    if (in.contains(S("config"))) {
      QJsonObject config = entities(mc, stream(flowId)).value(S("flowNode\n") + nodeId)[S("config")].toObject();
      const QJsonObject changes = in[S("config")].toObject();
      for (auto it = changes.begin(); it != changes.end(); ++it) config.insert(it.key(), it.value());
      fields.insert(S("config"), config);
    }
    setEntity(mc, stream(flowId), S("flowNode"), nodeId, fields);
  } else if (method == QLatin1String("flow.node.remove")) {
    const QJsonArray removed = in[S("nodeIds")].toArray();
    const auto gone = [&](const QJsonObject& end) { return removed.contains(end[S("nodeId")]); };
    for (const QJsonObject& edge : edgesOf(mc, flowId)) {
      if (gone(edge[S("from")].toObject()) || gone(edge[S("to")].toObject())) removeEntity(mc, stream(flowId), S("flowEdge"), edge[S("id")].toString());
    }
    for (const QJsonValue& node : removed) removeEntity(mc, stream(flowId), S("flowNode"), node.toString());
  } else if (method == QLatin1String("flow.edge.connect")) {
    if (const QString why = fake.refuseWires.value(flowId); !why.isEmpty()) {
      mc.refuse(rpc, why, {{S("_tag"), S("FlowEdgeRefused")}, {S("message"), why}});
      return;
    }
    result = QJsonObject{{S("edgeId"), addEdge(mc, flowId, in[S("from")].toObject(), in[S("to")].toObject())}};
  } else if (method == QLatin1String("flow.edge.disconnect")) {
    for (const QJsonValue& edge : in[S("edgeIds")].toArray()) removeEntity(mc, stream(flowId), S("flowEdge"), edge.toString());
  } else if (method == QLatin1String("flow.runNow")) {
    result = QJsonObject{{S("runId"), runOf(mc, flowId, S("running"), {}, in[S("nodeId")].toString())}};
  } else if (method == QLatin1String("flow.run.value")) {
    const QJsonObject run = entities(mc, stream(flowId)).value(S("flowRun\n") + in[S("runId")].toString());
    result = QJsonObject{{S("type"), S("text")}, {S("value"), run[S("nodes")][in[S("nodeId")].toString()][S("preview")].toString() + S(", in full")}};
  } else if (method == QLatin1String("flow.run.cancel")) {
    setEntity(mc, stream(flowId), S("flowRun"), in[S("runId")].toString(), {{S("status"), S("cancelled")}, {S("endedAt"), kAt}});
  }
  mc.reply(rpc, result);
}

const FakeMc::Extension flows([](FakeMc& mc) { mc.onRpc(S("flow."), [&mc](const FakeMc::Rpc& rpc) { answer(mc, rpc); }); });

QVariantMap flowsState(World& world) {
  return world.state(S("flows")).toMap();
}

QString screenTexts(World& world) {
  return world.texts().join(S(" | "));
}

QStringList listed(const QString& names) {
  return names.isEmpty() ? QStringList() : names.split(S(", "));
}

// The visible items whose objectName starts with `prefix`, top to bottom.
QList<QQuickItem*> rowsNamed(World& world, const QString& prefix) {
  QList<std::pair<qreal, QQuickItem*>> rows;
  world.findWhere([&](QQuickItem* candidate) {
    if (candidate->objectName().startsWith(prefix)) rows.append({candidate->mapToScene(QPointF(0, 0)).y(), candidate});
    return false;
  });
  std::sort(rows.begin(), rows.end(), [](const auto& a, const auto& b) { return a.first < b.first; });
  QList<QQuickItem*> items;
  for (const auto& row : std::as_const(rows)) items.append(row.second);
  return items;
}

// The first visible item in `root` named `name`.
QQuickItem* inside(QQuickItem* root, const QString& name) {
  if (root == nullptr || !root->isVisible()) return nullptr;
  if (root->objectName() == name) return root;
  for (QQuickItem* child : root->childItems()) {
    if (QQuickItem* found = inside(child, name)) return found;
  }
  return nullptr;
}

// Every text shown in `root`.
QStringList textsIn(QQuickItem* root) {
  QStringList texts;
  if (root == nullptr || !root->isVisible()) return texts;
  if (const QString text = root->property("text").toString(); !text.isEmpty()) texts.append(text);
  for (QQuickItem* child : root->childItems()) texts.append(textsIn(child));
  return texts;
}

bool phone(World& world) {
  return world.window().width() < 736;
}

// The flows the Flows page lists, top to bottom.
QStringList listedFlows(World& world) {
  QStringList names;
  for (QQuickItem* row : rowsNamed(world, S("flowRow:"))) names.append(row->objectName().mid(8));
  return names;
}

bool flowsShown(World& world) {
  return world.find(S("flowsScreen")) != nullptr || world.find(S("flowsPage")) != nullptr;
}

// The Flows page, from the phone's home screen or, on a window with the
// desktop's layout, from its keybinding.
void openFlowsPage(World& world) {
  if (flowsShown(world) && flowsState(world).value(S("openFlowId")).toString().isEmpty()) return;
  if (!flowsShown(world)) {
    if (phone(world)) {
      world.tap(S("flows"));
    } else {
      world.press(S("mod+alt+n"));
    }
  } else {
    world.back();
  }
  world.waitFor([&] { return flowsShown(world) && flowsState(world).value(S("openFlowId")).toString().isEmpty(); },
                [&] { return S("the Flows page; the screen says: %1").arg(screenTexts(world)); });
}

QQuickItem* flowRow(World& world, const QString& name) {
  QQuickItem* row = nullptr;
  world.waitFor([&] { return (row = world.find(S("flowRow:") + name)) != nullptr; },
                [&] { return S("the flow %1 to be listed; it lists %2").arg(name, listedFlows(world).join(S(", "))); });
  return row;
}

QQuickItem* within(World& world, QQuickItem* row, const QString& name) {
  QQuickItem* found = nullptr;
  world.waitFor([&] { return (found = inside(row, name)) != nullptr; }, [&] { return S("%1 in %2").arg(name, row->objectName()); });
  return found;
}

// The open flow has come whole: its nodes and the catalog they are drawn from.
void awaitFlow(World& world, const QString& flowId) {
  world.waitFor(
      [&] {
        const QVariantMap state = flowsState(world);
        return state.value(S("openFlowId")) == flowId && !state.value(S("loading")).toBool() && !state.value(S("nodeTypes")).toList().isEmpty() &&
               state.value(S("nodes")).toList().size() == nodesOf(world.mc, flowId).size();
      },
      [&] { return S("the flow %1 to open; the flows are %2").arg(flowId, show(world.state(S("flows")))); });
  world.sync();
}

void openFlow(World& world, const QString& name) {
  const QString flowId = flowCalled(world.mc, name);
  openFlowsPage(world);
  world.tap(flowRow(world, name));
  awaitFlow(world, flowId);
}

// The outline's rows, top to bottom.
QList<QQuickItem*> outlineRows(World& world) {
  return rowsNamed(world, S("flowOutlineNode:"));
}

QStringList outlineTitles(World& world) {
  QStringList titles;
  for (QQuickItem* row : outlineRows(world)) titles.append(row->property("modelData").toMap().value(S("title")).toString());
  return titles;
}

int outlineWires(World& world) {
  int wires = 0;
  for (QQuickItem* row : outlineRows(world)) wires += int(row->property("modelData").toMap().value(S("inputs")).toList().size());
  return wires;
}

QString openFlowId(World& world) {
  return flowsState(world).value(S("openFlowId")).toString();
}

QQuickItem* nodeRow(World& world, const QString& title) {
  const QString nodeId = nodeTitled(world.mc, openFlowId(world), title);
  QQuickItem* row = nullptr;
  world.waitFor([&] { return (row = world.find(S("flowOutlineNode:") + nodeId)) != nullptr; },
                [&] { return S("the node %1 in the outline; it lists %2").arg(title, outlineTitles(world).join(S(", "))); });
  return row;
}

// The ids and labels the sheet in front offers.
QVariantList sheetRows(World& world) {
  world.awaitPopup(S("spaceSheet"));
  return world.popup(S("spaceSheet"))->property("rows").toList();
}

void pick(World& world, const QString& id) {
  world.awaitPopup(S("spaceSheet"));
  world.tap(S("spaceSheetItem:") + id);
}

// The sheet's row whose id starts with `prefix`.
QString offered(World& world, const QString& prefix) {
  for (const QVariant& row : sheetRows(world)) {
    const QString id = row.toMap().value(S("id")).toString();
    if (id.startsWith(prefix)) return id;
  }
  fail(S("the sheet offers nothing for %1; it offers %2").arg(prefix, show(sheetRows(world))));
}

// What the user writes in the dialog that asked, then its action.
void write(World& world, const QString& text) {
  world.awaitPopup(S("spaceTextDialog"));
  world.type(text);
  world.tap(S("spaceTextSave"));
  world.awaitPopup(S("spaceTextDialog"), false);
  world.sync();
}

// Waits for a flow.* call that `matches`.
void awaitCall(World& world, const QString& method, const std::function<bool(const QJsonObject&)>& matches, const QString& what) {
  world.waitFor(
      [&] {
        return std::any_of(world.mc.calls.cbegin(), world.mc.calls.cend(), [&](const FakeMc::Rpc& rpc) { return rpc.method == method && matches(rpc.payload); });
      },
      [&] {
        QStringList calls;
        for (const FakeMc::Rpc& rpc : std::as_const(world.mc.calls)) {
          if (rpc.method.startsWith(QLatin1String("flow."))) calls.append(rpc.method + S(" ") + show(rpc.payload.toVariantMap()));
        }
        return S("the MC to be asked %1; it was asked %2").arg(what, calls.join(S("; ")));
      });
}

qsizetype callsTo(World& world, const QString& method) {
  return std::count_if(world.mc.calls.cbegin(), world.mc.calls.cend(), [&](const FakeMc::Rpc& rpc) { return rpc.method == method; });
}

const QStringList kStatusWords{S("pending"), S("running"), S("waiting"), S("completed"), S("failed"), S("skipped"), S("cancelled")};
const QStringList kStatusLabels{S("Pending"), S("Running"), S("Waiting"), S("Done"), S("Failed"), S("Skipped"), S("Cancelled")};

const Steps steps([] {
  const QString q = kQuoted;

  // The MC's flows.
  step(S("the environment has flows? %1(?: and %1)?").arg(q), [](World& world, const Captures& c, const Table&) {
    for (const QString& name : c) {
      if (!name.isEmpty()) flowCalled(world.mc, name);
    }
  });
  step(S("the environment has a flow %1 held because %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    setEntity(world.mc, S("flows"), S("flow"), flowId, {{S("held"), QJsonObject{{S("code"), S("pluginOff")}, {S("reason"), c[1]}}}});
  });
  step(S("the flow %1 has ((?:an? %2 node(?:, | and )?)+)").arg(q, S("\"[^\"]*\"")), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    QRegularExpressionMatchIterator titles = QRegularExpression(S("\"([^\"]*)\"")).globalMatch(c[1]);
    while (titles.hasNext()) addNodeTitled(world.mc, flowId, titles.next().captured(1));
  });
  step(S("the flow %1 has an? %1 node wired to an? %1 node").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    addNodeTitled(world.mc, flowId, c[1]);
    addNodeTitled(world.mc, flowId, c[2]);
    wire(world.mc, flowId, c[1], c[2]);
  });
  // Made last first, so the order the MC keeps them in is not a run's.
  step(S("the flow %1 has an? %1 node fed by an? %1 node fed by an? %1 node").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    for (const QString& title : {c[1], c[2], c[3]}) addNodeTitled(world.mc, flowId, title);
    wire(world.mc, flowId, c[3], c[2]);
    wire(world.mc, flowId, c[2], c[1]);
  });
  // The first feeder is added first but sits lower, so it runs second.
  step(S("the flow %1 has an? %1 node fed by an? %1 node below an? %1 node").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    const auto at = [&](const QString& title, int y) {
      addNode(world.mc, flowId, typeLabelled(title)[S("type")].toString(), QJsonObject{{S("x"), 0}, {S("y"), y}});
    };
    at(c[2], 160);
    at(c[3], 0);
    at(c[1], 320);
    wire(world.mc, flowId, c[2], c[1]);
    wire(world.mc, flowId, c[3], c[1]);
  });
  step(S("the latest run of %1 completed %1 and failed %1 with %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    runOf(world.mc, flowId, S("failed"),
          {{nodeTitled(world.mc, flowId, c[1]), QJsonObject{{S("status"), S("completed")}}},
           {nodeTitled(world.mc, flowId, c[2]), QJsonObject{{S("status"), S("failed")}, {S("error"), c[3]}}}});
  });
  step(S("the latest run of %1 gave the %1 node the preview %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    const QList<QJsonObject> nodes = nodesOf(world.mc, flowId);
    const bool has = std::any_of(nodes.cbegin(), nodes.cend(), [&](const QJsonObject& node) { return titleOf(node) == c[1]; });
    if (!has) addNodeTitled(world.mc, flowId, c[1]);
    runOf(world.mc, flowId, S("completed"), {{nodeTitled(world.mc, flowId, c[1]), QJsonObject{{S("status"), S("completed")}, {S("preview"), c[2]}}}});
  });
  step(S("the latest run of %1 failed %1 with %1 and skipped %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    runOf(world.mc, flowId, S("failed"),
          {{nodeTitled(world.mc, flowId, c[1]), QJsonObject{{S("status"), S("failed")}, {S("error"), c[2]}}},
           {nodeTitled(world.mc, flowId, c[3]), QJsonObject{{S("status"), S("skipped")}}}});
  });
  step(S("the flow %1 has a run in progress").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    runOf(world.mc, flowId, S("running"), {});
  });
  step(S("the MC refuses wires in %1 because %1").arg(q), [](World& world, const Captures& c, const Table&) {
    world.mc.part<FakeFlows>().refuseWires.insert(flowCalled(world.mc, c[0]), c[1]);
  });
  step(S("another client adds an? %1 node to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    addNodeTitled(world.mc, flowCalled(world.mc, c[1]), c[0]);
  });
  step(S("the window is a tablet's"), [](World& world, const Captures&, const Table&) {
    world.resize(960, 600);
    world.waitFor([&] { return world.find(S("homeScreen")) == nullptr; }, S("the desktop's layout"));
  });

  // Reaching the flows.
  step(S("the user taps Flows on the home screen"), [](World& world, const Captures&, const Table&) { world.tap(S("flows")); });
  step(S("the user opens the Flows page"), [](World& world, const Captures&, const Table&) { openFlowsPage(world); });
  step(S("the user runs %1 from the command palette").arg(q), [](World& world, const Captures& c, const Table&) {
    auto* palette = world.native().controller<CommandPaletteController>();
    world.press(S("mod+k"));
    world.awaitPopup(S("commandPalette"));
    world.type(c[0]);
    int row = -1;
    world.waitFor(
        [&] {
          for (row = 0; row < palette->count(); ++row) {
            if (palette->idAt(row) == QLatin1String("flows.open")) return true;
          }
          return false;
        },
        [&] { return S("the palette to offer flows.open for %1; the screen says: %2").arg(c[0], screenTexts(world)); });
    while (palette->highlighted() != row) world.press(palette->highlighted() < row ? S("Down") : S("Up"));
    world.press(S("Return"));
  });
  step(S("the user presses the \"flows.open\" keybinding"), [](World& world, const Captures&, const Table&) { world.press(S("mod+alt+n")); });
  step(S("the Flows page is shown"), [](World& world, const Captures&, const Table&) {
    world.waitFor([&] { return flowsShown(world) && world.state(S("route")).toMap().value(S("kind")) == QLatin1String("flows"); },
                  [&] { return S("the Flows page; the route is %1 and the screen says: %2").arg(show(world.state(S("route"))), screenTexts(world)); });
  });
  step(S("the home screen is shown"), [](World& world, const Captures&, const Table&) { world.item(S("homeScreen")); });

  // The list of flows.
  step(S("the Flows page lists %1").arg(q), [](World& world, const Captures& c, const Table&) {
    // A phone shows an open flow in place of the list; what the page lists
    // then is what it shows on the way back.
    const auto names = [&] {
      if (!phone(world) || openFlowId(world).isEmpty()) return listedFlows(world);
      QStringList held;
      for (const QVariant& flow : flowsState(world).value(S("flows")).toList()) held.append(flow.toMap().value(S("name")).toString());
      return held;
    };
    world.waitFor([&] { return flowsShown(world) && names() == listed(c[0]); }, [&] { return S("%1; it lists %2").arg(c[0], names().join(S(", "))); });
  });
  step(S("the user creates a flow named %1").arg(q), [](World& world, const Captures& c, const Table&) {
    world.tap(S("flowsNew"));
    write(world, c[0]);
  });
  step(S("the user renames the flow %1 to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    world.tap(within(world, flowRow(world, c[0]), S("flowMenu")));
    pick(world, S("rename"));
    write(world, c[1]);
  });
  step(S("the user deletes the flow %1").arg(q), [](World& world, const Captures& c, const Table&) {
    world.tap(within(world, flowRow(world, c[0]), S("flowMenu")));
    pick(world, S("delete"));
    // The same sheet asks again, with the question as its first row.
    world.waitFor([&] { return world.popupShowing(S("spaceSheet")) && sheetRows(world).value(0).toMap().value(S("id")).toString().isEmpty(); },
                  [&] { return S("to be asked to confirm; the sheet offers %1").arg(show(sheetRows(world))); });
    pick(world, S("delete"));
    world.awaitPopup(S("spaceSheet"), false);
  });
  step(S("the user turns the flow %1 (on|off)").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    const bool on = c[1] == QLatin1String("on");
    // Turned the other way first, so the switch has somewhere to go.
    if (flowEntity(world.mc, flowId)[S("enabled")].toBool() == on) setEntity(world.mc, S("flows"), S("flow"), flowId, {{S("enabled"), !on}});
    // Looked up afresh each time: the list makes its rows again on a change.
    const auto toggle = [&] { return inside(world.find(S("flowRow:") + c[0]), S("flowEnabled")); };
    world.waitFor([&] { return toggle() != nullptr && toggle()->property("checked").toBool() == !on; },
                  S("the switch to show the flow %1").arg(on ? S("off") : S("on")));
    world.tap(toggle());
    awaitCall(world, S("flow.setEnabled"), [&](const QJsonObject& in) { return in[S("flowId")] == flowId && in[S("enabled")] == on; }, S("to turn it %1").arg(c[1]));
  });
  step(S("the flow %1 is shown (on|off)").arg(q), [](World& world, const Captures& c, const Table&) {
    const bool on = c[1] == QLatin1String("on");
    // Looked up afresh each time: the list makes its rows again on a change.
    const auto row = [&] { return world.find(S("flowRow:") + c[0]); };
    world.waitFor(
        [&] {
          QQuickItem* toggle = inside(row(), S("flowEnabled"));
          return toggle != nullptr && toggle->property("checked").toBool() == on && textsIn(row()).contains(on ? S("On") : S("Off"));
        },
        [&] { return S("the flow to show %1; its row says %2").arg(c[1], textsIn(row()).join(S(", "))); });
  });
  step(S("the flow %1 says %1").arg(q), [](World& world, const Captures& c, const Table&) {
    openFlowsPage(world);
    const auto row = [&] { return world.find(S("flowRow:") + c[0]); };
    world.waitFor(
        [&] {
          QQuickItem* status = inside(row(), S("flowStatus"));
          return status != nullptr && status->property("text").toString() == c[1];
        },
        [&] { return S("%1; its row says %2").arg(c[1], textsIn(row()).join(S(", "))); });
  });

  // An open flow.
  step(S("the user opens the flow %1").arg(q), [](World& world, const Captures& c, const Table&) { openFlow(world, c[0]); });
  step(S("the user has the flow %1 open").arg(q), [](World& world, const Captures& c, const Table&) { openFlow(world, c[0]); });
  step(S("the flow %1 is open in the editor").arg(q), [](World& world, const Captures& c, const Table&) {
    world.waitFor([&] { return world.mc.part<FakeFlows>().ids.contains(c[0]); }, S("the MC to have the flow"));
    const QString flowId = flowCalled(world.mc, c[0]);
    world.waitFor([&] { return openFlowId(world) == flowId && world.find(phone(world) ? S("flowOutline") : S("nodeEditor")) != nullptr && world.shows(c[0]); },
                  [&] { return S("the flow %1 to be open; the flows are %2 and the screen says: %3").arg(c[0], show(world.state(S("flows"))), screenTexts(world)); });
  });
  step(S("the user closes the flow"), [](World& world, const Captures&, const Table&) {
    world.back();
    world.waitFor([&] { return openFlowId(world).isEmpty(); }, S("the flow to close"));
  });
  step(S("the client no longer follows the flow %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString name = stream(flowCalled(world.mc, c[0]));
    world.waitFor(
        [&] {
          const QList<int> subscribers = world.mc.subscribers(S("stream"));
          return std::none_of(subscribers.cbegin(), subscribers.cend(), [&](int id) { return world.mc.shapeOf(id)[S("stream")].toString() == name; });
        },
        S("the client to stop following %1").arg(name));
  });
  step(S("the (?:editor|outline) (?:shows the nodes|lists) %1").arg(q), [](World& world, const Captures& c, const Table&) {
    world.waitFor([&] { return outlineTitles(world) == listed(c[0]); }, [&] { return S("%1; the outline lists %2").arg(c[0], outlineTitles(world).join(S(", "))); });
  });
  step(S("the editor shows the node %1").arg(q), [](World& world, const Captures& c, const Table&) {
    world.waitFor([&] { return outlineTitles(world).contains(c[0]); }, [&] { return S("%1; the outline lists %2").arg(c[0], outlineTitles(world).join(S(", "))); });
  });
  step(S("the editor shows (\\d+) wires?"), [](World& world, const Captures& c, const Table&) {
    world.sync();
    world.waitFor([&] { return outlineWires(world) == c[0].toInt(); }, [&] { return S("%1 wires; the outline has %2").arg(c[0]).arg(outlineWires(world)); });
  });
  step(S("the %1 node says %1").arg(q), [](World& world, const Captures& c, const Table&) {
    nodeRow(world, c[0]);
    const QString name = S("flowOutlineNode:") + nodeTitled(world.mc, openFlowId(world), c[0]);
    world.waitFor([&] { return textsIn(world.find(name)).contains(c[1]); },
                  [&] { return S("%1; the node says %2").arg(c[1], textsIn(world.find(name)).join(S(" | "))); });
  });

  step(S("the %1 node's feeders read %1").arg(q), [](World& world, const Captures& c, const Table&) {
    nodeRow(world, c[0]);
    const QString name = S("flowOutlineNode:") + nodeTitled(world.mc, openFlowId(world), c[0]);
    const auto feeders = [&] { return textsIn(world.find(name)).filter(S("←")); };
    world.waitFor([&] { return feeders() == listed(c[1]); }, [&] { return S("%1; the node says %2").arg(c[1], feeders().join(S(", "))); });
  });

  // Editing it.
  step(S("the user adds an? %1 node from the add menu").arg(q), [](World& world, const Captures& c, const Table&) {
    world.tap(S("flowAddNode"));
    pick(world, typeLabelled(c[0])[S("type")].toString());
    world.awaitPopup(S("spaceSheet"), false);
  });
  step(S("the MC is asked to add an? %1 node to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[1]);
    awaitCall(world, S("flow.node.add"), [&](const QJsonObject& in) { return in[S("flowId")] == flowId && in[S("type")] == c[0]; }, S("to add a %1 node").arg(c[0]));
  });
  step(S("the user wires %1 to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = openFlowId(world);
    const QString from = nodeTitled(world.mc, flowId, c[0]);
    const QString to = nodeTitled(world.mc, flowId, c[1]);
    world.tap(within(world, nodeRow(world, c[0]), S("flowOutlineConnect")));
    pick(world, offered(world, S("out:")));
    const QList<QJsonObject> edges = edgesOf(world.mc, flowId);
    const bool joined = std::any_of(edges.cbegin(), edges.cend(),
                                    [&](const QJsonObject& edge) { return edge[S("from")][S("nodeId")] == from && edge[S("to")][S("nodeId")] == to; });
    if (joined) {
      // Wired already, so the list of ends does not offer that one: the user backs out.
      world.awaitPopup(S("spaceSheet"), true);
      for (const QVariant& row : sheetRows(world)) {
        expect(!row.toMap().value(S("id")).toString().startsWith(to + QLatin1Char('/')), S("%1 is offered although it is wired to %2").arg(c[1], c[0]));
      }
      world.back();
    } else {
      pick(world, offered(world, to + QLatin1Char('/')));
    }
    world.awaitPopup(S("spaceSheet"), false);
  });
  step(S("the MC is not asked to connect anything"), [](World& world, const Captures&, const Table&) {
    world.sync();
    expect(callsTo(world, S("flow.edge.connect")) == 0, S("the MC was asked to connect"));
  });
  step(S("the MC is asked to connect %1 to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = openFlowId(world);
    const QString from = nodeTitled(world.mc, flowId, c[0]);
    const QString to = nodeTitled(world.mc, flowId, c[1]);
    awaitCall(world, S("flow.edge.connect"), [&](const QJsonObject& in) { return in[S("from")][S("nodeId")] == from && in[S("to")][S("nodeId")] == to; },
              S("to wire %1 to %2").arg(c[0], c[1]));
  });
  step(S("the user removes the wire from %1 to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = openFlowId(world);
    const QString from = nodeTitled(world.mc, flowId, c[0]);
    QString edgeId;
    for (const QJsonObject& edge : edgesOf(world.mc, flowId)) {
      if (edge[S("from")][S("nodeId")] == from && edge[S("to")][S("nodeId")] == nodeTitled(world.mc, flowId, c[1])) edgeId = edge[S("id")].toString();
    }
    expect(!edgeId.isEmpty(), S("there is no wire from %1 to %2").arg(c[0], c[1]));
    world.tap(within(world, nodeRow(world, c[1]), S("flowOutlineConnect")));
    pick(world, S("disconnect"));
    pick(world, edgeId);
    world.awaitPopup(S("spaceSheet"), false);
  });
  step(S("the user asks to connect the %1 node's %1 input").arg(q), [](World& world, const Captures& c, const Table&) {
    QString portId;
    for (const QJsonValue& input : typeLabelled(c[0])[S("inputs")].toArray()) {
      if (input[S("label")].toString() == c[1]) portId = input[S("id")].toString();
    }
    world.tap(within(world, nodeRow(world, c[0]), S("flowOutlineConnect")));
    pick(world, S("in:") + portId);
  });
  step(S("the user is offered %1").arg(q), [](World& world, const Captures& c, const Table&) {
    QStringList labels;
    world.waitFor(
        [&] {
          labels.clear();
          if (!world.popupShowing(S("spaceSheet"))) return false;
          for (const QVariant& row : world.popup(S("spaceSheet"))->property("rows").toList()) labels.append(row.toMap().value(S("label")).toString());
          return labels == listed(c[0]);
        },
        [&] { return S("to be offered %1; the sheet offers %2").arg(c[0], labels.join(S(", "))); });
  });
  step(S("the user (?:selects|taps) the %1 node").arg(q), [](World& world, const Captures& c, const Table&) {
    world.tap(nodeRow(world, c[0]));
    world.awaitPopup(S("flowInspectorSheet"));
  });
  step(S("the node's settings are shown"), [](World& world, const Captures&, const Table&) {
    world.awaitPopup(S("flowInspectorSheet"));
    world.item(S("nodeInspector"));
  });
  step(S("the node's settings are not shown"), [](World& world, const Captures&, const Table&) { world.awaitPopup(S("flowInspectorSheet"), false); });
  step(S("the user sets its %1 to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    QQuickItem* field = within(world, world.item(S("nodeSetting:") + c[0]), S("control"));
    world.tap(field);
    world.waitFor([&] { return field->hasActiveFocus(); }, S("the setting to take the keyboard"));
    world.type(c[1]);
    world.press(S("Return"));
  });
  step(S("the MC is asked to set the %1 node's %1 to %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString nodeId = nodeTitled(world.mc, openFlowId(world), c[0]);
    awaitCall(world, S("flow.node.update"), [&](const QJsonObject& in) { return in[S("nodeId")] == nodeId && in[S("config")][c[1]] == c[2]; },
              S("to set %1 to %2").arg(c[1], c[2]));
  });
  step(S("the user removes the %1 node from its menu").arg(q), [](World& world, const Captures& c, const Table&) {
    world.tap(within(world, nodeRow(world, c[0]), S("flowOutlineMenu")));
    pick(world, S("remove"));
    world.awaitPopup(S("spaceSheet"), false);
  });

  // Running it.
  step(S("the user runs the flow now"), [](World& world, const Captures&, const Table&) { world.tap(S("flowRunNow")); });
  step(S("the MC is asked to run %1").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    awaitCall(world, S("flow.runNow"), [&](const QJsonObject& in) { return in[S("flowId")] == flowId; }, S("to run %1").arg(c[0]));
  });
  step(S("the user runs the flow from the %1 node").arg(q), [](World& world, const Captures& c, const Table&) {
    world.tap(within(world, nodeRow(world, c[0]), S("flowOutlineMenu")));
    pick(world, S("run"));
    world.awaitPopup(S("spaceSheet"), false);
  });
  step(S("the MC is asked to run %1 from the %1 node").arg(q), [](World& world, const Captures& c, const Table&) {
    const QString flowId = flowCalled(world.mc, c[0]);
    const QString nodeId = nodeTitled(world.mc, flowId, c[1]);
    awaitCall(world, S("flow.runNow"), [&](const QJsonObject& in) { return in[S("flowId")] == flowId && in[S("nodeId")] == nodeId; },
              S("to run %1 from %2").arg(c[0], c[1]));
  });
  step(S("the %1 node is shown (\\w+)(?: with %1)?").arg(q), [](World& world, const Captures& c, const Table&) {
    nodeRow(world, c[0]);
    const QString name = S("flowOutlineNode:") + nodeTitled(world.mc, openFlowId(world), c[0]);
    const QString label = kStatusLabels.value(kStatusWords.indexOf(c[1]));
    expect(!label.isEmpty(), S("no node status is called %1").arg(c[1]));
    world.waitFor(
        [&] {
          QQuickItem* status = inside(world.find(name), S("flowOutlineStatus"));
          QQuickItem* error = inside(world.find(name), S("flowOutlineError"));
          return status != nullptr && status->property("text").toString() == label &&
                 (c.value(2).isEmpty() || (error != nullptr && error->property("text").toString() == c[2]));
        },
        [&] { return S("the node to show %1; it says %2").arg(c[1], textsIn(world.find(name)).join(S(" | "))); });
  });
  step(S("the user cancels the run"), [](World& world, const Captures&, const Table&) { world.tap(S("flowCancel")); });
  step(S("the MC is asked to cancel that run"), [](World& world, const Captures&, const Table&) {
    const QString runId = flowsState(world).value(S("run")).toMap().value(S("id")).toString();
    awaitCall(world, S("flow.run.cancel"), [&](const QJsonObject& in) { return in[S("runId")] == runId; }, S("to cancel %1").arg(runId));
  });

  step(S("the inspector shows %1").arg(q), [](World& world, const Captures& c, const Table&) {
    world.waitFor([&] { return textsIn(world.find(S("nodeInspector"))).contains(c[0]); },
                  [&] { return S("%1; the inspector shows %2").arg(c[0], textsIn(world.find(S("nodeInspector"))).join(S(" | "))); });
  });
  step(S("the MC has not been asked for the full value"), [](World& world, const Captures&, const Table&) {
    world.sync();
    expect(callsTo(world, S("flow.run.value")) == 0, S("the MC was asked for the full value"));
  });
  step(S("the user asks for the full value of the %1 node's %1 output").arg(q), [](World& world, const Captures& c, const Table&) {
    expect(openFlowId(world).size() > 0 && world.popupShowing(S("flowInspectorSheet")), S("the %1 node's settings are not open").arg(c[0]));
    world.tap(world.item(S("nodeValue:") + c[1]));
  });
  step(S("the MC is asked for that value once"), [](World& world, const Captures&, const Table&) {
    const auto value = [&] {
      QQuickItem* shown = world.find(S("nodeRunValue"));
      return shown != nullptr ? shown->property("text").toString() : QString();
    };
    world.waitFor([&] { return value().endsWith(S(", in full")); }, [&] { return S("the full value to show; it shows %1").arg(value()); });
    expect(callsTo(world, S("flow.run.value")) == 1, S("the MC was asked for the value %1 times").arg(callsTo(world, S("flow.run.value"))));
  });

  // A tablet's editor.
  step(S("the node editor is shown"), [](World& world, const Captures&, const Table&) { world.item(S("nodeEditor")); });
  step(S("the node editor has bigger sockets, pinch zoom, long press for the add menu and tap to connect"), [](World& world, const Captures&, const Table&) {
    QQuickItem* editor = world.item(S("nodeEditor"));
    for (const char* touch : {"touchTargets", "pinchZoom", "longPressAddMenu", "tapToConnect"}) {
      expect(editor->property(touch).toBool(), S("the node editor's %1 is off").arg(QString::fromLatin1(touch)));
    }
  });
});

}  // namespace
