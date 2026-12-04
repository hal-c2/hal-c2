#include "SnapShotPluginSettings.h"

#include <QJsonArray>

#include <algorithm>

std::optional<QJsonValue> SnapShotPendingSettings::value(const QString& environment, const QString& key) const {
  if (environment != m_environment || !m_values.contains(key)) return std::nullopt;
  return m_values.value(key);
}

void SnapShotPendingSettings::save(const QString& environment, const QString& key, const QJsonValue& value) {
  on(environment);
  if (m_queued.isEmpty()) m_fillFirst = !m_filling.isEmpty();
  m_values.insert(key, value);
  m_queued.insert(key, value);
}

std::optional<quint64> SnapShotPendingSettings::takeOver(const QString& environment, const QJsonObject& settings) {
  on(environment);
  const bool started = m_filling.isEmpty();
  bool took = false;
  for (auto it = settings.begin(); it != settings.end(); ++it) {
    if (m_values.contains(it.key())) continue;
    m_values.insert(it.key(), it.value());
    m_filling.insert(it.key(), it.value());
    took = true;
  }
  if (!took) return std::nullopt;
  if (started) m_fillFirst = m_queued.isEmpty();
  return m_attempt + 1 + (!m_fillFirst && !m_queued.isEmpty() ? 1 : 0);
}

std::optional<quint64> SnapShotPendingSettings::carrier(const QString& environment, const QString& key) const {
  if (environment != m_environment) return std::nullopt;
  if (m_queued.contains(key)) return m_attempt + 1 + (m_fillFirst && !m_filling.isEmpty() ? 1 : 0);
  if (m_filling.contains(key)) return m_attempt + 1 + (!m_fillFirst && !m_queued.isEmpty() ? 1 : 0);
  if (m_sending && m_sending->environment == environment && !m_sending->taken && m_sending->sent.contains(key))
    return m_sending->attempt;
  return std::nullopt;
}

bool SnapShotPendingSettings::waiting(const QString& environment, quint64 attempt) const {
  const quint64 queued = (m_filling.isEmpty() ? 0 : 1) + (m_queued.isEmpty() ? 0 : 1);
  if (environment == m_environment && attempt > m_attempt && attempt <= m_attempt + queued) return true;
  return m_sending && m_sending->environment == environment && m_sending->attempt == attempt && !m_sending->taken;
}

void SnapShotPendingSettings::answered(const QString& environment, quint64 attempt,
                                       const std::optional<QJsonObject>& taken, quint64 revision) {
  if (!m_sending || m_sending->environment != environment || m_sending->attempt != attempt || m_sending->taken) return;
  Sending sending = std::move(*m_sending);
  m_sending.reset();
  if (!taken || sending.dropped || environment != m_environment) {
    if (environment == m_environment) settle(sending.sent, !taken);
    return;
  }
  if (sending.heard && *sending.heard >= revision) return settle(sending.sent, false);
  for (auto it = sending.sent.begin(); it != sending.sent.end(); ++it) {
    if (m_queued.contains(it.key()) || m_filling.contains(it.key())) continue;
    m_values.insert(it.key(), taken->contains(it.key()) ? taken->value(it.key()) : it.value());
  }
  sending.taken = revision;
  m_sending = std::move(sending);
}

bool SnapShotPendingSettings::listed(const QString& environment, quint64 revision) {
  if (!m_sending || m_sending->environment != environment) return false;
  if (!m_sending->taken) {
    m_sending->heard = std::max(m_sending->heard.value_or(0), revision);
    return false;
  }
  if (revision < *m_sending->taken) return false;
  const QJsonObject keys = m_sending->sent;
  m_sending.reset();
  settle(keys, false);
  return true;
}

void SnapShotPendingSettings::unlisted(const QString& environment) {
  if (environment == m_environment) {
    m_values = {};
    m_filling = {};
    m_queued = {};
  }
  if (!m_sending || m_sending->environment != environment) return;
  if (m_sending->taken) m_sending.reset();
  else m_sending->dropped = true;
}

std::optional<SnapShotPendingSettings::Save> SnapShotPendingSettings::nextSave() {
  if (m_sending) return std::nullopt;
  const bool fill = !m_filling.isEmpty() && (m_fillFirst || m_queued.isEmpty());
  QJsonObject settings;
  if (fill) std::swap(settings, m_filling);
  else if (!m_queued.isEmpty()) std::swap(settings, m_queued);
  else return std::nullopt;
  ++m_attempt;
  m_sending = Sending{m_environment, m_attempt, settings, std::nullopt, std::nullopt, false};
  return Save{m_environment, m_attempt, settings, fill};
}

void SnapShotPendingSettings::on(const QString& environment) {
  if (environment == m_environment) return;
  m_environment = environment;
  m_values = {};
  m_filling = {};
  m_queued = {};
  if (m_sending && m_sending->taken) m_sending.reset();
}

void SnapShotPendingSettings::settle(const QJsonObject& keys, bool refused) {
  for (auto it = keys.begin(); it != keys.end(); ++it) {
    if (m_queued.contains(it.key())) continue;
    if (!m_filling.contains(it.key())) m_values.remove(it.key());
    else if (refused) m_values.insert(it.key(), m_filling.value(it.key()));
  }
}

quint64 snapShotSettingsRevision(const QJsonObject& entry) {
  const QJsonValue revision = entry.value(QLatin1String("settingsRevision"));
  return revision.isDouble() && revision.toDouble() >= 0 ? static_cast<quint64>(revision.toDouble()) : 0;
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
