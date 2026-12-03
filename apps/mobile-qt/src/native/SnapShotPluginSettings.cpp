#include "SnapShotPluginSettings.h"

#include <QJsonArray>

std::optional<QJsonValue> SnapShotPendingSettings::value(const QString& environment, const QString& key) const {
  if (environment != m_environment || !m_values.contains(key)) return std::nullopt;
  return m_values.value(key);
}

QPair<quint64, QJsonObject> SnapShotPendingSettings::save(const QString& environment, const QString& key,
                                                          const QJsonValue& value, const QJsonObject& listed) {
  if (environment != m_environment) {
    m_values = {};
    m_environment = environment;
  }
  ++m_attempt;
  m_confirmed.reset();
  m_values.insert(key, value);
  QJsonObject settings = listed;
  for (auto it = m_values.constBegin(); it != m_values.constEnd(); ++it) settings.insert(it.key(), it.value());
  return {m_attempt, settings};
}

void SnapShotPendingSettings::answered(const QString& environment, quint64 attempt, bool ok,
                                       const std::optional<QJsonObject>& listed) {
  if (environment != m_environment || attempt != m_attempt || m_values.isEmpty()) return;
  if (!ok) {
    m_values = {};
    return;
  }
  m_confirmed = listed.value_or(QJsonObject());
  settle(listed);
}

void SnapShotPendingSettings::listed(const QString& environment, const std::optional<QJsonObject>& listed) {
  if (environment == m_environment) settle(listed);
}

void SnapShotPendingSettings::settle(const std::optional<QJsonObject>& listed) {
  if (!listed) {
    m_values = {};
    return;
  }
  bool shown = true;
  for (auto it = m_values.constBegin(); it != m_values.constEnd(); ++it) {
    if (!listed->contains(it.key()) || listed->value(it.key()) != it.value()) shown = false;
  }
  if (shown || (m_confirmed && *m_confirmed != *listed)) {
    m_values = {};
    m_confirmed.reset();
  }
}

namespace snapShotPlugin {

bool takesOver(const QJsonObject& entry) {
  const QString status = entry.value(QLatin1String("status")).toString();
  if (status != QLatin1String("disabled") && status != QLatin1String("awaitingConsent")) return false;
  for (const QJsonValue& permission : entry.value(QLatin1String("permissions")).toArray()) {
    if (permission[QLatin1String("granted")].toBool()) return false;
  }
  return true;
}

QJsonObject takenOver(const QJsonObject& entry, const QList<QPair<QString, QJsonValue>>& legacy) {
  QJsonObject settings = entry.value(QLatin1String("settings")).toObject();
  const QJsonArray fields = entry.value(QLatin1String("settingsSchema")).toArray();
  const auto defaultOf = [&fields](const QString& key) -> std::optional<QJsonValue> {
    for (const QJsonValue& field : fields) {
      if (field[QLatin1String("key")].toString() == key && field.toObject().contains(QLatin1String("default")))
        return field[QLatin1String("default")];
    }
    return std::nullopt;
  };
  for (const auto& [key, value] : legacy) {
    const auto listed = settings.constFind(key);
    if (listed == settings.constEnd() || defaultOf(key) == std::optional<QJsonValue>(*listed)) settings.insert(key, value);
  }
  return settings;
}

}  // namespace snapShotPlugin
