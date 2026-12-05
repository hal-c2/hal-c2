#pragma once

#include <QJsonArray>
#include <QJsonObject>
#include <QObject>
#include <QStringList>
#include <QVariant>

#include <functional>

#include "NativeController.h"
#include "SpaceController.h"

class McClient;
class ShellBridge;

// Flows (features/flows/): the `flows` index and the open flow's `flow:<id>`
// stream, published as `Shell.state.flows`, and the `flow.*` RPCs the editor and
// the phone's outline dispatch. desktop-ljos's Rust controller publishes the
// same keys for the same bricks; the contract both follow is in
// features/flows/editor.feature and features/flows/mobile.feature.
//
// The index is followed while the route is `flows` or a flow is open; the open
// flow's stream while it is open. Nothing is applied optimistically: a refusal
// sets `error` and raises a toast, and the stream's patch is what moves the view.
class FlowsController : public QObject, public NativeController {
  Q_OBJECT

public:
  static inline const QString kOpen = QStringLiteral("flows.open");
  static inline const QString kRoute = QStringLiteral("flows");

  FlowsController(ShellBridge* bridge, McClient* client, QObject* parent = nullptr);

  void activate() override;
  bool handle(const QString& action, const QVariant& payload) override;

  // What the bricks see, as published.
  QVariantMap state() const;

private:
  using Done = std::function<void(const QJsonObject&)>;

  void setRouteOpen(bool open);
  void follow();
  void followIndex();
  void followFlow();
  void openFlow(const QString& flowId, bool runs);
  void closeFlow();
  void askNodeTypes();
  void askValue(const QJsonObject& input);
  // Sends `flow.<method>`; a `token` in the input is kept off the wire and its
  // answer lands in `replies`.
  void call(const QString& method, QJsonObject input, Done done = {});
  void remember(const QString& token, const QJsonValue& result, const QString& error);
  void refuse(const QString& message);
  void publish();

  ShellBridge* m_bridge;
  McClient* m_client;
  bool m_active = false;
  bool m_routeOpen = false;

  SpaceStream m_index;
  int m_indexSubscription = 0;
  SpaceStream m_flow;
  int m_flowSubscription = 0;
  QString m_openFlowId;
  bool m_followsRuns = true;
  // What m_flowSubscription follows; a frame from an earlier generation is dropped.
  QString m_followedFlow;
  bool m_followedRuns = true;
  int m_flowGeneration = 0;

  bool m_nodeTypesAsked = false;
  QJsonArray m_nodeTypes;
  QVariant m_value;
  QString m_error;
  QVariantMap m_replies;
  QStringList m_replyOrder;
};
