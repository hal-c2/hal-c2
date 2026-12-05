#include "SlowRequestController.h"

#include <QJsonObject>
#include <QLocale>

#include "McClient.h"
#include "ShellBridge.h"
#include "ShellStore.h"

namespace {

const QString kKey = QStringLiteral("slowRequests");
const NativeControllerRegistrar<SlowRequestController> registrar(kKey, {kKey});

}  // namespace

SlowRequestController::SlowRequestController(ShellBridge* bridge, McClient* client, ShellStore* store, QObject* parent)
    : QObject(parent), m_bridge(bridge), m_client(client), m_store(store) {
  m_timer.setSingleShot(true);
  connect(&m_timer, &QTimer::timeout, this, &SlowRequestController::expire);
  connect(client, &McClient::callStarted, this, [this](int id, const QString& environment, const QString& method) {
    const bool changed = m_requests.start(id, environment, method, nowMs());
    schedule();
    if (changed) publish();
  });
  connect(client, &McClient::callEnded, this, [this](int id) {
    const bool changed = m_requests.end(id);
    schedule();
    if (changed) publish();
  });
}

void SlowRequestController::expire() {
  const bool changed = m_requests.advance(nowMs());
  schedule();
  if (changed) publish();
}

void SlowRequestController::schedule() {
  const auto deadline = m_requests.nextDeadline();
  if (!deadline) {
    m_timer.stop();
    return;
  }
  m_timer.start(int(std::clamp<qint64>(*deadline - nowMs(), 0, 120'000)));
}

QString SlowRequestController::environmentLabel(const QString& environment) const {
  const QString label =
      m_store ? m_store->environment(environment).value(QLatin1String("label")).toString() : QString();
  return label.isEmpty() ? environment : label;
}

// `slowRequests`: null while none is slow, else {title, description,
// requests: [{id, method, environment, started}]}, which the window's status
// chip (ConnectionNotice) shows.
void SlowRequestController::publish() {
  const QList<SlowRequests::Request>& slow = m_requests.slow();
  if (slow.isEmpty()) {
    m_bridge->publish(kKey, QVariant::fromValue(nullptr));
    return;
  }
  const QLocale locale;
  QVariantList requests;
  for (const SlowRequests::Request& request : slow) {
    const QDateTime started = QDateTime::fromMSecsSinceEpoch(request.startedAtMs).toLocalTime();
    requests.append(QVariantMap{
        {QStringLiteral("id"), QString::number(request.id)},
        {QStringLiteral("method"), request.method},
        {QStringLiteral("environment"), environmentLabel(request.environment)},
        {QStringLiteral("started"), tr("Started %1").arg(locale.toString(started.time(), QLocale::ShortFormat))}});
  }
  m_bridge->publish(kKey, QVariantMap{{QStringLiteral("title"), tr("Some requests are slow")},
                                      {QStringLiteral("description"), m_requests.description()},
                                      {QStringLiteral("requests"), requests}});
}
