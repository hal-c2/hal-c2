#include "SnapShotPluginSettings.h"

#include <QJsonArray>

std::optional<QJsonValue> SnapShotPendingSettings::value(const QString& environment, const QString& key) const {
  if (environment != m_environment || !m_values.contains(key)) return std::nullopt;
  return m_values.value(key);
}

std::optional<SnapShotPendingSettings::Save> SnapShotPendingSettings::save(const QString& environment,
                                                                          const QString& key,
                                                                          const QJsonValue& value) {
  if (environment != m_environment) {
    m_environment = environment;
    m_values = {};
    m_queued = {};
  }
  m_values.insert(key, value);
  m_queued.insert(key, value);
  return next();
}

std::optional<SnapShotPendingSettings::Save> SnapShotPendingSettings::answered(const QString& environment,
                                                                              quint64 attempt) {
  if (!m_sending || m_sending->environment != environment || m_sending->attempt != attempt) return std::nullopt;
  const QStringList keys = m_sending->keys;
  m_sending.reset();
  if (environment == m_environment) {
    for (const QString& key : keys) {
      if (!m_queued.contains(key)) m_values.remove(key);
    }
  }
  return next();
}

void SnapShotPendingSettings::unlisted(const QString& environment) {
  if (environment != m_environment) return;
  m_values = {};
  m_queued = {};
}

std::optional<SnapShotPendingSettings::Save> SnapShotPendingSettings::next() {
  if (m_sending || m_queued.isEmpty()) return std::nullopt;
  ++m_attempt;
  QJsonObject settings;
  std::swap(settings, m_queued);
  m_sending = Sending{m_environment, m_attempt, settings.keys()};
  return Save{m_environment, m_attempt, settings};
}

namespace snapShotPlugin {

bool takesOver(const QJsonObject& entry, const QJsonObject& saved) {
  const QString status = entry.value(QLatin1String("status")).toString();
  if (status != QLatin1String("disabled") && status != QLatin1String("awaitingConsent")) return false;
  for (const QJsonValue& permission : entry.value(QLatin1String("permissions")).toArray()) {
    if (permission[QLatin1String("granted")].toBool()) return false;
  }
  return saved.value(QLatin1String("enabled")) != QJsonValue(false);
}

QJsonObject takenOver(const QJsonObject& saved, const QList<QPair<QString, QJsonValue>>& legacy) {
  QJsonObject settings;
  for (const auto& [key, value] : legacy) {
    if (!saved.contains(key)) settings.insert(key, value);
  }
  return settings;
}

}  // namespace snapShotPlugin
