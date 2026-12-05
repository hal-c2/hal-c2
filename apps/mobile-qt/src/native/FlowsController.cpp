#include "FlowsController.h"

#include <algorithm>
#include <utility>

#include "CommandRegistry.h"
#include "KeybindingController.h"
#include "McClient.h"
#include "NativeShell.h"
#include "NavigationController.h"
#include "ShellBridge.h"
#include "ToastController.h"

namespace {
const NativeControllerRegistrar<FlowsController> registrar(QStringLiteral("flows"), {QStringLiteral("flows")});

// The MC keeps this many runs of a flow; the view shows them all.
constexpr qsizetype kRunsShown = 20;
// Answers kept for actions that carried a `token`.
constexpr qsizetype kRepliesKept = 32;

// The actions that act on one flow, the open one unless they name another.
const QStringList kOnFlow{
    QStringLiteral("flow.rename"),      QStringLiteral("flow.delete"),          QStringLiteral("flow.setEnabled"),
    QStringLiteral("flow.node.add"),    QStringLiteral("flow.node.update"),     QStringLiteral("flow.node.move"),
    QStringLiteral("flow.node.remove"), QStringLiteral("flow.edge.connect"),    QStringLiteral("flow.edge.disconnect"),
    QStringLiteral("flow.runNow"),      QStringLiteral("flow.run.cancel"),      QStringLiteral("flow.run.value"),
};

QJsonObject shape(const QString& environment, const QString& stream, const QJsonObject& kinds = {}) {
  QJsonObject shape{{QStringLiteral("type"), QStringLiteral("stream")},
                    {QStringLiteral("environment"), environment},
                    {QStringLiteral("stream"), stream}};
  if (!kinds.isEmpty()) shape.insert(QStringLiteral("kinds"), kinds);
  return shape;
}

QString text(const QJsonObject& entity, QLatin1String field) { return entity.value(field).toString(); }

// Hidden entities (a plugin's node the user removed) are kept for the MC's
// override bookkeeping, never shown.
QVariantList shown(const QHash<QString, QJsonObject>& entities) {
  QList<QJsonObject> rows;
  for (const QJsonObject& entity : entities) {
    if (!entity.value(QLatin1String("hidden")).toBool()) rows.append(entity);
  }
  std::sort(rows.begin(), rows.end(), [](const QJsonObject& a, const QJsonObject& b) {
    return text(a, QLatin1String("id")) < text(b, QLatin1String("id"));
  });
  QVariantList list;
  for (const QJsonObject& row : std::as_const(rows)) list.append(row.toVariantMap());
  return list;
}

// What the MC said when it refused: the error's own message, else its tag.
QString refusal(const QJsonValue& detail, const QString& error) {
  const QString message = detail.toObject().value(QLatin1String("message")).toString();
  return message.isEmpty() ? error : message;
}
} // namespace

FlowsController::FlowsController(ShellBridge* bridge, McClient* client, QObject* parent)
    : QObject(parent), m_bridge(bridge), m_client(client) {}

void FlowsController::activate() {
  if (m_active) return;
  m_active = true;
  auto* navigation = NativeShell::of(this)->controller<NavigationController>();
  if (auto* keys = NativeShell::of(this)->controller<KeybindingController>()) {
    keys->commands()->add(kOpen, tr("Open flows"), [this] { handle(kOpen, QVariantMap()); });
    keys->commands()->setTerms(kOpen, {QStringLiteral("flows"), QStringLiteral("nodes"), QStringLiteral("automation"),
                                       QStringLiteral("workflow"), QStringLiteral("trigger")});
  }
  if (navigation) {
    connect(navigation, &NavigationController::changed, this,
            [this, navigation] { setRouteOpen(navigation->route().kind == kRoute); });
  }
  connect(m_client, &McClient::readyChanged, this, [this](bool ready) {
    // The catalog is the MC's: a new connection may be a newer MC.
    if (!ready) m_nodeTypesAsked = false;
    if (ready) follow();
  });
  setRouteOpen(navigation && navigation->route().kind == kRoute);
  publish();
}

void FlowsController::setRouteOpen(bool open) {
  if (std::exchange(m_routeOpen, open) == open) return;
  follow();
}

void FlowsController::follow() {
  followIndex();
  followFlow();
  if (m_client->isReady() && (m_routeOpen || !m_openFlowId.isEmpty())) askNodeTypes();
}

void FlowsController::followIndex() {
  const bool wanted = m_routeOpen || !m_openFlowId.isEmpty();
  if (!wanted) {
    if (m_indexSubscription) m_client->unsubscribe(std::exchange(m_indexSubscription, 0));
    return;
  }
  if (m_indexSubscription || !m_client->isReady() || m_client->environment().isEmpty()) return;
  m_indexSubscription = m_client->subscribe(
      this, shape(m_client->environment(), QStringLiteral("flows")),
      [this](const QJsonObject& frame) {
        if (frame.value(QLatin1String("t")).toString() == QLatin1String("end")) m_indexSubscription = 0;
        if (m_index.receive(frame)) publish();
      },
      [this] { return m_index.subscribing(); });
}

void FlowsController::followFlow() {
  if (m_followedFlow == m_openFlowId && m_followedRuns == m_followsRuns &&
      (m_flowSubscription || m_openFlowId.isEmpty())) {
    return;
  }
  if (m_flowSubscription) m_client->unsubscribe(std::exchange(m_flowSubscription, 0));
  ++m_flowGeneration;
  // A copy of another flow, or one taken without the runs, is no copy of this one.
  if (m_followedFlow != m_openFlowId || m_followedRuns != m_followsRuns) m_flow.clear();
  m_followedFlow = m_openFlowId;
  m_followedRuns = m_followsRuns;
  if (m_openFlowId.isEmpty() || !m_client->isReady() || m_client->environment().isEmpty()) return;
  QJsonObject kinds{{QStringLiteral("flowNode"), QJsonObject()}, {QStringLiteral("flowEdge"), QJsonObject()}};
  if (m_followsRuns) kinds.insert(QStringLiteral("flowRun"), QJsonObject());
  const int followed = ++m_flowGeneration;
  m_flowSubscription = m_client->subscribe(
      this, shape(m_client->environment(), QStringLiteral("flow:") + m_openFlowId, kinds),
      [this, followed](const QJsonObject& frame) {
        if (followed != m_flowGeneration) return;
        const QString type = frame.value(QLatin1String("t")).toString();
        if (type == QLatin1String("end") || type == QLatin1String("error")) {
          // The flow went (deleted here or elsewhere), or the MC never had it.
          if (type == QLatin1String("end")) m_flowSubscription = 0;
          const QString reason = frame.value(QLatin1String("reason")).toString();
          closeFlow();
          if (type == QLatin1String("error")) refuse(reason.isEmpty() ? tr("This flow is not on the MC.") : reason);
          return;
        }
        const bool wasLoading = !m_flow.hasCopy();
        if (m_flow.receive(frame) || (wasLoading && m_flow.hasCopy())) publish();
      },
      [this, followed] { return followed == m_flowGeneration ? m_flow.subscribing() : QJsonObject(); });
}

void FlowsController::openFlow(const QString& flowId, bool runs) {
  if (m_openFlowId == flowId && m_followsRuns == runs) return;
  m_openFlowId = flowId;
  m_followsRuns = runs;
  m_value = QVariant();
  follow();
  publish();
}

void FlowsController::closeFlow() {
  if (m_openFlowId.isEmpty()) return;
  m_openFlowId.clear();
  m_value = QVariant();
  follow();
  publish();
}

void FlowsController::askNodeTypes() {
  if (m_nodeTypesAsked) return;
  m_nodeTypesAsked = true;
  m_client->call(this, m_client->environment(), QStringLiteral("flow.nodeTypes"), QJsonObject(),
                 [this](const QJsonValue& result, const std::optional<QString>& error) {
                   if (error) {
                     // Asked again on the next connection, or the next time it is wanted.
                     m_nodeTypesAsked = false;
                     return;
                   }
                   m_nodeTypes = result.toObject().value(QLatin1String("nodeTypes")).toArray();
                   publish();
                 });
}

void FlowsController::askValue(const QJsonObject& input) {
  const QString runId = input.value(QLatin1String("runId")).toString();
  const QString nodeId = input.value(QLatin1String("nodeId")).toString();
  const QString port = input.value(QLatin1String("port")).toString();
  const auto asked = [runId, nodeId, port](const QVariant& value) {
    const QVariantMap map = value.toMap();
    return map.value(QStringLiteral("runId")) == runId && map.value(QStringLiteral("nodeId")) == nodeId &&
           map.value(QStringLiteral("port")) == port;
  };
  m_value = QVariantMap{{QStringLiteral("runId"), runId},
                        {QStringLiteral("nodeId"), nodeId},
                        {QStringLiteral("port"), port},
                        {QStringLiteral("type"), QVariant::fromValue(nullptr)},
                        {QStringLiteral("value"), QVariant::fromValue(nullptr)},
                        {QStringLiteral("loading"), true},
                        {QStringLiteral("error"), QString()}};
  publish();
  QJsonObject payload = input;
  const QString token = payload.take(QStringLiteral("token")).toString();
  m_client->call(this, m_client->environment(), QStringLiteral("flow.run.value"), payload,
                 [this, asked, token](const QJsonValue& result, const std::optional<QString>& error) {
                   if (!token.isEmpty()) remember(token, result, error ? refusal(result, *error) : QString());
                   // Another value was asked for since, or the view let it go.
                   if (!asked(m_value)) {
                     if (!token.isEmpty()) publish();
                     return;
                   }
                   QVariantMap value = m_value.toMap();
                   value.insert(QStringLiteral("loading"), false);
                   if (error) {
                     value.insert(QStringLiteral("error"), refusal(result, *error));
                   } else {
                     const QJsonObject answer = result.toObject();
                     value.insert(QStringLiteral("type"), answer.value(QLatin1String("type")).toString());
                     value.insert(QStringLiteral("value"), answer.value(QLatin1String("value")).toVariant());
                   }
                   m_value = value;
                   publish();
                 });
}

void FlowsController::call(const QString& method, QJsonObject input, Done done) {
  const QString token = input.take(QStringLiteral("token")).toString();
  m_client->call(this, m_client->environment(), method, input,
                 [this, token, done](const QJsonValue& result, const std::optional<QString>& error) {
                   const QString refused = error ? refusal(result, *error) : QString();
                   if (!token.isEmpty()) remember(token, result, refused);
                   if (error) {
                     refuse(refused);
                     return;
                   }
                   m_error.clear();
                   if (done) done(result.toObject());
                   publish();
                 });
}

void FlowsController::remember(const QString& token, const QJsonValue& result, const QString& error) {
  m_replyOrder.removeAll(token);
  m_replyOrder.append(token);
  m_replies.insert(token, QVariantMap{{QStringLiteral("result"), error.isEmpty() ? result.toVariant() : QVariant()},
                                      {QStringLiteral("error"), error}});
  while (m_replyOrder.size() > kRepliesKept) m_replies.remove(m_replyOrder.takeFirst());
}

void FlowsController::refuse(const QString& message) {
  m_error = message;
  publish();
  if (auto* toasts = NativeShell::of(this)->controller<ToastController>()) toasts->show(QStringLiteral("error"), message);
}

bool FlowsController::handle(const QString& action, const QVariant& payload) {
  QJsonObject input = QJsonObject::fromVariantMap(payload.toMap());
  if (action == kOpen) {
    if (auto* navigation = NativeShell::of(this)->controller<NavigationController>()) {
      navigation->open(NavigationController::Route::of(kRoute));
    }
    const QString flowId = text(input, QLatin1String("flowId"));
    if (!flowId.isEmpty()) openFlow(flowId, true);
    return true;
  }
  if (action == QLatin1String("flow.open")) {
    const QString flowId = text(input, QLatin1String("flowId"));
    if (flowId.isEmpty()) return true;
    openFlow(flowId, input.value(QLatin1String("runs")).toBool(true));
    return true;
  }
  if (action == QLatin1String("flow.close")) {
    closeFlow();
    return true;
  }
  if (action == QLatin1String("flow.run.value.clear")) {
    m_value = QVariant();
    publish();
    return true;
  }
  if (action == QLatin1String("flow.create")) {
    call(action, input, [this](const QJsonObject& result) {
      const QString flowId = text(result, QLatin1String("flowId"));
      if (!flowId.isEmpty()) openFlow(flowId, true);
    });
    return true;
  }
  if (!kOnFlow.contains(action)) return false;
  if (text(input, QLatin1String("flowId")).isEmpty()) {
    if (m_openFlowId.isEmpty()) {
      // Answered like the MC's refusals, so whoever waits on the token hears.
      const QString token = text(input, QLatin1String("token"));
      if (!token.isEmpty()) remember(token, QJsonValue(), tr("Open a flow first."));
      refuse(tr("Open a flow first."));
      return true;
    }
    input.insert(QStringLiteral("flowId"), m_openFlowId);
  }
  if (action == QLatin1String("flow.run.value")) {
    askValue(input);
    return true;
  }
  const QString flowId = text(input, QLatin1String("flowId"));
  call(action, input, [this, action, flowId](const QJsonObject&) {
    if (action == QLatin1String("flow.delete") && flowId == m_openFlowId) closeFlow();
  });
  return true;
}

QVariantMap FlowsController::state() const {
  QList<QJsonObject> flows = m_index.of(QStringLiteral("flow")).values();
  std::sort(flows.begin(), flows.end(), [](const QJsonObject& a, const QJsonObject& b) {
    const int order = QString::compare(text(a, QLatin1String("name")), text(b, QLatin1String("name")), Qt::CaseInsensitive);
    return order != 0 ? order < 0 : text(a, QLatin1String("id")) < text(b, QLatin1String("id"));
  });
  QVariantList flowList;
  for (const QJsonObject& flow : std::as_const(flows)) flowList.append(flow.toVariantMap());

  const bool open = !m_openFlowId.isEmpty();
  const QJsonObject flow = m_index.entity(QStringLiteral("flow"), m_openFlowId);
  QList<QJsonObject> runs = open ? m_flow.of(QStringLiteral("flowRun")).values() : QList<QJsonObject>();
  std::sort(runs.begin(), runs.end(), [](const QJsonObject& a, const QJsonObject& b) {
    const QString aStarted = text(a, QLatin1String("startedAt"));
    const QString bStarted = text(b, QLatin1String("startedAt"));
    return aStarted != bStarted ? aStarted > bStarted : text(a, QLatin1String("id")) > text(b, QLatin1String("id"));
  });
  if (runs.size() > kRunsShown) runs.resize(kRunsShown);
  QVariantList runList;
  for (const QJsonObject& run : std::as_const(runs)) runList.append(run.toVariantMap());

  const QVariant none = QVariant::fromValue(nullptr);
  return {
      {QStringLiteral("flows"), flowList},
      {QStringLiteral("openFlowId"), m_openFlowId},
      {QStringLiteral("flow"), open && !flow.isEmpty() ? QVariant(flow.toVariantMap()) : none},
      {QStringLiteral("loading"), open && !m_flow.hasCopy()},
      {QStringLiteral("nodes"), open ? shown(m_flow.of(QStringLiteral("flowNode"))) : QVariantList()},
      {QStringLiteral("edges"), open ? shown(m_flow.of(QStringLiteral("flowEdge"))) : QVariantList()},
      {QStringLiteral("run"), runList.isEmpty() ? none : runList.first()},
      {QStringLiteral("runs"), runList},
      {QStringLiteral("nodeTypes"), m_nodeTypes.toVariantList()},
      {QStringLiteral("value"), m_value.isValid() ? m_value : none},
      {QStringLiteral("error"), m_error},
      {QStringLiteral("followsRuns"), open && m_followsRuns},
      {QStringLiteral("replies"), m_replies},
  };
}

void FlowsController::publish() {
  if (!m_active) return;
  m_bridge->publish(QStringLiteral("flows"), state());
}
