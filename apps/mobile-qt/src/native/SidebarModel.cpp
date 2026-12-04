#include "SidebarModel.h"

#include <QHash>
#include <QJsonArray>
#include <QRegularExpression>

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <functional>
#include <limits>
#include <utility>
#include <vector>

namespace sidebar {

namespace {

constexpr qint64 kMinuteMs = 60 * 1000;
constexpr qint64 kHourMs = 60 * kMinuteMs;
constexpr qint64 kDayMs = 24 * kHourMs;
constexpr qint64 kQueuedTurnStartGraceMs = 2 * kMinuteMs;

Nullable stringField(const QJsonObject& row, const char* key) {
  const QJsonValue value = row.value(QLatin1String(key));
  return value.isString() ? Nullable(value.toString()) : std::nullopt;
}

bool present(const QJsonObject& row, const char* key) {
  const QJsonValue value = row.value(QLatin1String(key));
  return !value.isUndefined() && !value.isNull();
}

bool terminalRunStatus(const QString& status) {
  return status == QLatin1String("completed") || status == QLatin1String("interrupted") ||
         status == QLatin1String("failed") || status == QLatin1String("cancelled") ||
         status == QLatin1String("rolled_back");
}

bool activeRunStatus(const QString& status) {
  return status == QLatin1String("preparing") || status == QLatin1String("queued") ||
         status == QLatin1String("starting") || status == QLatin1String("running") ||
         status == QLatin1String("waiting");
}

QVariant nullable(const Nullable& value) {
  return value ? QVariant(*value) : QVariant::fromValue(nullptr);
}

// Missing and malformed timestamps sort as the epoch.
qint64 sortableMs(const Nullable& iso) {
  return parseIso(iso).value_or(0);
}

int compareIdentity(const Thread& left, const Thread& right) {
  if (const int byId = QString::compare(left.id, right.id)) return byId;
  return QString::compare(left.environmentId, right.environmentId);
}

// Stable-sorts `threads` by a timestamp read once per thread, not once per
// comparison: parsing ISO text is the cost, and the lists run to thousands.
// `before(leftMs, rightMs, left, right)` orders two threads.
template <class MsOf, class Before>
void sortByMs(QList<Thread>& threads, MsOf msOf, Before before) {
  std::vector<std::pair<qint64, qsizetype>> order;
  order.reserve(size_t(threads.size()));
  for (qsizetype i = 0; i < threads.size(); ++i) order.emplace_back(msOf(threads.at(i)), i);
  std::stable_sort(order.begin(), order.end(), [&](const auto& left, const auto& right) {
    return before(left.first, right.first, threads.at(left.second), threads.at(right.second));
  });
  QList<Thread> sorted;
  sorted.reserve(threads.size());
  for (const auto& [ms, i] : order) sorted.append(std::move(threads[i]));
  threads = std::move(sorted);
}

void sortPinned(QList<Thread>& threads) {
  sortByMs(threads, [](const Thread& thread) { return sortableMs(thread.createdAt); },
           [](qint64 leftMs, qint64 rightMs, const Thread& left, const Thread& right) {
             // User-arranged keys first, keyless pins newest-created below.
             if (left.pinOrderKey.has_value() != right.pinOrderKey.has_value()) {
               return left.pinOrderKey.has_value();
             }
             if (left.pinOrderKey) {
               if (*left.pinOrderKey != *right.pinOrderKey) return *left.pinOrderKey < *right.pinOrderKey;
             } else if (leftMs != rightMs) {
               return leftMs > rightMs;
             }
             return compareIdentity(left, right) < 0;
           });
}

void sortActive(QList<Thread>& threads) {
  const auto anchor = [](const Thread& thread) {
    return std::max(sortableMs(thread.createdAt), sortableMs(thread.unsettledAt));
  };
  sortByMs(threads, anchor, [](qint64 leftMs, qint64 rightMs, const Thread& left, const Thread& right) {
    // New and reopened threads lead; arranged threads follow their keys.
    if (left.activeOrderKey.has_value() != right.activeOrderKey.has_value()) {
      return !left.activeOrderKey.has_value();
    }
    if (left.activeOrderKey) {
      if (*left.activeOrderKey != *right.activeOrderKey) {
        return *left.activeOrderKey < *right.activeOrderKey;
      }
    } else if (leftMs != rightMs) {
      return leftMs > rightMs;
    }
    return compareIdentity(left, right) < 0;
  });
}

// Settled rows are history: they order by when the work ended.
Nullable settledTimestamp(const Thread& thread) {
  if (parseIso(thread.settledAt)) return thread.settledAt;
  Nullable latest;
  qint64 latestMs = std::numeric_limits<qint64>::min();
  const Nullable candidates[] = {
      thread.latestUserMessageAt,
      thread.latestRun ? thread.latestRun->requestedAt : std::nullopt,
      thread.latestRun ? thread.latestRun->startedAt : std::nullopt,
      thread.latestRun ? thread.latestRun->completedAt : std::nullopt,
  };
  for (const Nullable& candidate : candidates) {
    const auto parsed = parseIso(candidate);
    if (parsed && *parsed > latestMs) {
      latest = candidate;
      latestMs = *parsed;
    }
  }
  if (latest) return latest;
  return parseIso(thread.updatedAt) ? Nullable(thread.updatedAt) : std::nullopt;
}

void sortSettled(QList<Thread>& threads) {
  sortByMs(threads, [](const Thread& thread) { return sortableMs(settledTimestamp(thread)); },
           [](qint64 leftMs, qint64 rightMs, const Thread& left, const Thread& right) {
             if (leftMs != rightMs) return leftMs > rightMs;
             return QString::compare(left.id, right.id) < 0;
           });
}

bool latestRunSettled(const Thread& thread) {
  if (!thread.latestRun) return false;
  if (activeRunStatus(thread.latestRun->status)) return false;
  return !(thread.runtime && thread.runtime->activeRunId == thread.latestRun->runId);
}

bool latestRunCompletedAfterSnooze(const Thread& thread) {
  const auto snoozedAt = parseIso(thread.snoozedAt);
  if (!snoozedAt || !thread.latestRun || thread.latestRun->status != QLatin1String("completed")) {
    return false;
  }
  const auto completedAt = parseIso(thread.latestRun->completedAt);
  return completedAt && *completedAt > *snoozedAt;
}

// The inbox while the Working section is on: newest return first, a return
// being a new thread, an un-settle, a run asked for or ended, or this device
// seeing the thread leave the section.
void sortByReturn(QList<Thread>& threads, const WorkingTracker& tracker) {
  const auto returned = [&tracker](const Thread& thread) {
    qint64 at = std::max(sortableMs(thread.createdAt), sortableMs(thread.unsettledAt));
    if (thread.latestRun) {
      at = std::max({at, sortableMs(thread.latestRun->requestedAt), sortableMs(thread.latestRun->completedAt)});
    }
    return std::max(at, tracker.returnedAt(thread.key()).value_or(0));
  };
  sortByMs(threads, returned, [](qint64 leftMs, qint64 rightMs, const Thread& left, const Thread& right) {
    if (leftMs != rightMs) return leftMs > rightMs;
    return compareIdentity(left, right) < 0;
  });
}

// The Working section: the thread the user last sent work to first. A wake or
// an agent's message is not the user's, so it moves no row; an MC that does
// not say which messages the user typed leaves the latest run's request.
void sortBySend(QList<Thread>& threads) {
  const auto sent = [](const Thread& thread) {
    const Nullable at = thread.latestUserAuthoredMessageAt ? *thread.latestUserAuthoredMessageAt
                        : thread.latestRun                 ? thread.latestRun->requestedAt
                                                           : std::nullopt;
    return std::max(sortableMs(thread.createdAt), sortableMs(at));
  };
  sortByMs(threads, sent, [](qint64 leftMs, qint64 rightMs, const Thread& left, const Thread& right) {
    if (leftMs != rightMs) return leftMs > rightMs;
    return compareIdentity(left, right) < 0;
  });
}

QDateTime localAt(const QDate& date, int hour) {
  return QDateTime(date, QTime(hour, 0));
}

}  // namespace

std::optional<qint64> parseIso(const Nullable& iso) {
  if (!iso || iso->isEmpty()) return std::nullopt;
  const QDateTime parsed = QDateTime::fromString(*iso, Qt::ISODateWithMs);
  if (!parsed.isValid()) return std::nullopt;
  return parsed.toMSecsSinceEpoch();
}

QString formatIso(const QDateTime& time) {
  return time.toUTC().toString(Qt::ISODateWithMs);
}

Thread threadFromRow(const QString& environmentId, const QJsonObject& row) {
  Thread thread;
  thread.environmentId = environmentId;
  thread.id = row.value(QLatin1String("id")).toString();
  thread.projectId = row.value(QLatin1String("projectId")).toString();
  thread.title = row.value(QLatin1String("title")).toString();
  thread.branch = stringField(row, "branch");
  thread.createdAt = row.value(QLatin1String("createdAt")).toString();
  thread.updatedAt = row.value(QLatin1String("updatedAt")).toString();
  thread.latestUserMessageAt = stringField(row, "latestUserMessageAt");
  if (row.contains(QLatin1String("latestUserAuthoredMessageAt"))) {
    thread.latestUserAuthoredMessageAt = stringField(row, "latestUserAuthoredMessageAt");
  }
  thread.archivedAt = stringField(row, "archivedAt");
  thread.subagent = row.value(QLatin1String("lineage")).toObject().value(QLatin1String("relationshipToParent")).toString() ==
                    QLatin1String("subagent");
  thread.interactionMode = row.value(QLatin1String("interactionMode")).toString(QStringLiteral("default"));
  thread.runtimeMode = row.value(QLatin1String("runtimeMode")).toString();
  thread.modelSelection = row.value(QLatin1String("modelSelection")).toObject();
  if (const auto revision = row.value(QLatin1String("selectionRevision")); revision.isDouble()) {
    thread.selectionRevision = qint64(revision.toDouble());
  }
  thread.settledOverride = stringField(row, "settledOverride");
  thread.settledAt = stringField(row, "settledAt");
  thread.unsettledAt = stringField(row, "unsettledAt");
  thread.snoozedUntil = stringField(row, "snoozedUntil");
  thread.snoozedAt = stringField(row, "snoozedAt");
  thread.pinnedAt = stringField(row, "pinnedAt");
  thread.pinOrderKey = stringField(row, "pinOrderKey");
  thread.activeOrderKey = stringField(row, "activeOrderKey");
  thread.lastVisitedAt = stringField(row, "lastVisitedAt");
  thread.movingTo = stringField(row.value(QLatin1String("moving")).toObject(), "label");
  thread.latestRunId = stringField(row, "latestRunId");
  thread.activeRunId = stringField(row, "activeRunId");
  thread.activityRunStatus = stringField(row, "activityRunStatus");
  thread.hasActionableProposedPlan = row.value(QLatin1String("hasActionableProposedPlan")).toBool();
  thread.pendingBackgroundTasks = row.value(QLatin1String("pendingBackgroundTasks")).toArray().size();
  const QJsonObject plugin = row.value(QLatin1String("plugin")).toObject();
  thread.pluginId = plugin.value(QLatin1String("id")).toString();
  thread.pluginKind = plugin.value(QLatin1String("kind")).toString();
  thread.listed = plugin.value(QLatin1String("listed")).toBool(true);
  thread.createdBy = row.value(QLatin1String("createdBy")).toString();

  const QString status = row.value(QLatin1String("status")).toString(QStringLiteral("idle"));
  if (thread.latestRunId) {
    RunSummary run;
    run.runId = *thread.latestRunId;
    run.status = status == QLatin1String("idle") ? QStringLiteral("completed") : status;
    run.requestedAt = stringField(row, "latestRunRequestedAt");
    run.startedAt = stringField(row, "latestRunStartedAt");
    // Rows from before the MC stamped completion close the run at updatedAt.
    if (row.contains(QLatin1String("latestRunCompletedAt"))) {
      run.completedAt = stringField(row, "latestRunCompletedAt");
    } else if (status == QLatin1String("idle") || terminalRunStatus(status)) {
      run.completedAt = thread.updatedAt;
    }
    thread.latestRun = run;
  }
  if (thread.latestRunId || present(row, "activeProviderThreadId")) {
    RuntimeSummary runtime;
    runtime.lastErrorClass = stringField(row, "lastErrorClass");
    // Background tasks still open after the run park the runtime at idle
    // ("Waiting"), unless the run stopped on a usage limit: the limit is
    // what needs the user (its recovery actions), the tasks are not.
    const bool limited = status == QLatin1String("failed") && runtime.lastErrorClass.value_or(QString()) == QLatin1String("usage_limit");
    runtime.status = thread.pendingBackgroundTasks > 0 && !limited ? QStringLiteral("idle")
                                                                    : thread.activityRunStatus.value_or(status);
    runtime.activeRunId = thread.activeRunId;
    runtime.updatedAt = thread.updatedAt;
    thread.runtime = runtime;
  }
  const QJsonValue request = row.value(QLatin1String("pendingRuntimeRequest"));
  if (request.isObject()) {
    const QString kind = request.toObject().value(QLatin1String("kind")).toString();
    thread.hasPendingUserInput = kind == QLatin1String("user_input");
    thread.hasPendingApprovals = kind != QLatin1String("user_input") && kind != QLatin1String("auth_refresh");
  }
  return thread;
}

bool hasQueuedTurnStart(const Thread& thread, qint64 nowMs) {
  if (thread.runtime && (thread.runtime->status == QLatin1String("preparing") ||
                         thread.runtime->status == QLatin1String("queued") ||
                         thread.runtime->status == QLatin1String("starting"))) {
    return true;
  }
  const auto messageAt = parseIso(thread.latestUserMessageAt);
  if (!messageAt) return false;
  if (thread.runtime && thread.runtime->status == QLatin1String("error")) return false;
  // Bounded both ways: the message clock may run ahead of this one.
  if (std::abs(nowMs - *messageAt) > kQueuedTurnStartGraceMs) return false;
  if (!thread.latestRun) return true;
  for (const Nullable& candidate :
       {thread.latestRun->requestedAt, thread.latestRun->startedAt, thread.latestRun->completedAt}) {
    if (!candidate) continue;
    const auto at = parseIso(candidate);
    if (!at || *at >= *messageAt) return false;
  }
  return true;
}

bool raisedHandWhileSnoozed(const Thread& thread) {
  if (thread.hasPendingApprovals || thread.hasPendingUserInput) return true;
  // Only a failure newer than the snooze raises the hand.
  if (thread.runtime && (thread.runtime->status == QLatin1String("error") ||
                         thread.runtime->status == QLatin1String("failed"))) {
    if (!thread.snoozedAt) return true;
    const auto failedAt = parseIso(thread.runtime->updatedAt);
    const auto snoozedAt = parseIso(thread.snoozedAt);
    if (failedAt && snoozedAt && *failedAt > *snoozedAt) return true;
  }
  return latestRunCompletedAfterSnooze(thread);
}

bool canSnooze(const Thread& thread, qint64 nowMs) {
  if (thread.hasPendingApprovals || thread.hasPendingUserInput) return false;
  return !hasQueuedTurnStart(thread, nowMs);
}

bool effectiveSnoozed(const Thread& thread, qint64 nowMs) {
  const auto wakeMs = parseIso(thread.snoozedUntil);
  // Malformed data never hides a thread.
  if (!wakeMs || *wakeMs <= nowMs) return false;
  return !raisedHandWhileSnoozed(thread);
}

Nullable wokeAt(const Thread& thread, qint64 nowMs) {
  const auto wakeMs = parseIso(thread.snoozedUntil);
  if (!wakeMs) return std::nullopt;
  if (raisedHandWhileSnoozed(thread)) {
    if (latestRunCompletedAfterSnooze(thread)) return thread.latestRun->completedAt;
    if (thread.runtime) return thread.runtime->updatedAt;
    return thread.snoozedAt;
  }
  return *wakeMs <= nowMs ? thread.snoozedUntil : std::nullopt;
}

QString wakeLabel(const QString& snoozedUntil, qint64 nowMs) {
  const auto wakeMs = parseIso(snoozedUntil);
  if (!wakeMs) return QStringLiteral("now");
  const qint64 remaining = *wakeMs - nowMs;
  const auto ceilDiv = [](qint64 value, qint64 unit) { return (value + unit - 1) / unit; };
  if (remaining <= 0) return QStringLiteral("now");
  if (remaining < kHourMs) return QStringLiteral("%1m").arg(std::max<qint64>(1, ceilDiv(remaining, kMinuteMs)));
  if (remaining < kDayMs) return QStringLiteral("%1h").arg(ceilDiv(remaining, kHourMs));
  return QStringLiteral("%1d").arg(ceilDiv(remaining, kDayMs));
}

QString status(const Thread& thread) {
  if (thread.hasPendingApprovals) return QStringLiteral("approval");
  if (thread.hasPendingUserInput) return QStringLiteral("input");
  if (!thread.runtime) return QStringLiteral("ready");
  const QString& runtime = thread.runtime->status;
  if (activeRunStatus(runtime)) return QStringLiteral("working");
  if (runtime == QLatin1String("idle")) return QStringLiteral("waiting");
  if (runtime == QLatin1String("failed")) {
    return thread.runtime->lastErrorClass == QStringLiteral("usage_limit") ? QStringLiteral("limited")
                                                                           : QStringLiteral("failed");
  }
  return QStringLiteral("ready");
}

QString mostUrgentStatus(const QStringList& statuses) {
  static const QStringList order{QStringLiteral("approval"), QStringLiteral("input"), QStringLiteral("working"),
                                 QStringLiteral("waiting"), QStringLiteral("limited"), QStringLiteral("failed")};
  for (const QString& candidate : order) {
    if (statuses.contains(candidate)) return candidate;
  }
  return QStringLiteral("ready");
}

QString workingLabel(const Thread& thread, qint64 nowMs) {
  if (status(thread) != QLatin1String("working") || !thread.latestRun) return {};
  const auto startedAt = parseIso(thread.latestRun->startedAt ? thread.latestRun->startedAt : thread.latestRun->requestedAt);
  if (!startedAt) return {};
  const qint64 minutes = std::max<qint64>(0, nowMs - *startedAt) / kMinuteMs;
  if (minutes < 1) return {};
  if (minutes < 60) return QStringLiteral("%1m").arg(minutes);
  return QStringLiteral("%1h %2m").arg(minutes / 60).arg(minutes % 60);
}

bool unread(const Thread& thread) {
  if (!thread.latestRun) return false;
  const auto completedAt = parseIso(thread.latestRun->completedAt);
  if (!completedAt) return false;
  if (!thread.lastVisitedAt || thread.lastVisitedAt->isEmpty()) return false;
  const auto visitedAt = parseIso(thread.lastVisitedAt);
  if (!visitedAt) return true;
  return *completedAt > *visitedAt;
}

Nullable statusLabel(const Thread& thread) {
  if (thread.hasPendingApprovals) return QStringLiteral("Pending Approval");
  if (thread.hasPendingUserInput) return QStringLiteral("Awaiting Input");
  const QString runtime = thread.runtime ? thread.runtime->status : QString();
  if (runtime == QLatin1String("running") || runtime == QLatin1String("waiting")) {
    return QStringLiteral("Working");
  }
  if (runtime == QLatin1String("preparing") || runtime == QLatin1String("starting") ||
      runtime == QLatin1String("queued")) {
    return QStringLiteral("Connecting");
  }
  // A run stopped on a usage limit needs the user, not its background work:
  // as in threadFromRow, the limit wins over the work it still waits on.
  if (thread.pendingBackgroundTasks > 0 && status(thread) != QLatin1String("limited")) {
    return QStringLiteral("Waiting");
  }
  if (thread.interactionMode == QLatin1String("plan") && latestRunSettled(thread) &&
      thread.hasActionableProposedPlan) {
    return QStringLiteral("Plan Ready");
  }
  if (unread(thread)) return QStringLiteral("Completed");
  return std::nullopt;
}

Nullable visibleWokeAt(const Thread& thread, qint64 nowMs) {
  // A thread settled by hand has nothing left to wake for.
  if (thread.settledOverride == QStringLiteral("settled")) return std::nullopt;
  const Nullable woke = wokeAt(thread, nowMs);
  if (!woke) return std::nullopt;
  if (!thread.lastVisitedAt) return woke;
  const auto visitedAt = parseIso(thread.lastVisitedAt);
  const auto wokeMs = parseIso(woke);
  if (!visitedAt || (wokeMs && *visitedAt < *wokeMs)) return woke;
  return std::nullopt;
}

bool working(const Thread& thread) {
  if (thread.hasPendingApprovals || thread.hasPendingUserInput) return false;
  // A thread returns to the inbox when its run fails on a usage limit, even
  // with background work it waits on still open.
  if (status(thread) == QLatin1String("limited")) return false;
  const bool busy = (thread.runtime && activeRunStatus(thread.runtime->status)) || thread.pendingBackgroundTasks > 0;
  if (!busy) return false;
  return !(thread.interactionMode == QLatin1String("plan") && thread.hasActionableProposedPlan && latestRunSettled(thread));
}

void WorkingTracker::observe(const QList<Thread>& threads, qint64 nowMs) {
  QSet<QString> present;
  for (const Thread& thread : threads) {
    const QString key = thread.key();
    present.insert(key);
    const auto found = m_states.constFind(key);
    const std::optional<State> previous = found == m_states.constEnd() ? std::nullopt : std::optional<State>(*found);
    const bool wasWorking = previous && previous->working;
    const bool actual = working(thread);
    std::optional<QString> placement;
    if (actual || wasWorking) {
      QStringList fields;
      for (const Nullable& field : {thread.archivedAt, thread.pinnedAt, thread.settledOverride, thread.settledAt,
                                    thread.snoozedAt, thread.snoozedUntil, thread.activeOrderKey}) {
        fields.append(field ? QLatin1Char('=') + *field : QStringLiteral("-"));
      }
      placement = fields.join(QLatin1Char('\x1f'));
    }
    // Asking for something or failing is news: it is never held back.
    const bool actionable = thread.hasPendingApprovals || thread.hasPendingUserInput ||
                            (thread.interactionMode == QLatin1String("plan") && thread.hasActionableProposedPlan) ||
                            (thread.runtime && thread.runtime->lastErrorClass) ||
                            (thread.latestRun && thread.latestRun->status == QLatin1String("failed"));
    const bool moved = previous && previous->placement != placement;
    const bool excluded = thread.archivedAt || thread.pinnedAt || thread.settledOverride == QLatin1String("settled") ||
                          effectiveSnoozed(thread, nowMs);
    std::optional<qint64> deadline;
    if (!actual && wasWorking && !actionable && !moved && !excluded) {
      deadline = previous->deadline.value_or(nowMs + kWorkingExitGraceMs);
    }
    const bool stillWorking = actual || (deadline && *deadline > nowMs);
    if (wasWorking && !stillWorking) m_returns.insert(key, nowMs);
    m_states.insert(key, State{stillWorking, stillWorking ? deadline : std::nullopt, placement});
  }
  m_states.removeIf([&present](const auto& entry) { return !present.contains(entry.key()); });
  m_returns.removeIf([&present](const auto& entry) { return !present.contains(entry.key()); });
}

void WorkingTracker::clear() {
  m_states.clear();
  m_returns.clear();
}

bool WorkingTracker::isWorking(const Thread& thread) const {
  const auto found = m_states.constFind(thread.key());
  return found != m_states.constEnd() ? found->working : working(thread);
}

std::optional<qint64> WorkingTracker::returnedAt(const QString& key) const {
  const auto found = m_returns.constFind(key);
  return found != m_returns.constEnd() ? std::optional<qint64>(*found) : std::nullopt;
}

std::optional<qint64> WorkingTracker::nextDeadline() const {
  std::optional<qint64> next;
  for (const State& state : m_states) {
    if (state.deadline && (!next || *state.deadline < *next)) next = state.deadline;
  }
  return next;
}

Partition partition(const QList<Thread>& threads, const std::optional<QSet<QString>>& scopedProjectKeys,
                    const CapabilitiesFor& capabilitiesFor, qint64 nowMs) {
  Partition result;
  for (const Thread& thread : threads) {
    // Archived threads are hidden; subagents live in their parent's Agents
    // surface, and a plugin's unlisted threads in what the plugin shows.
    if (thread.archivedAt || thread.subagent || !thread.listed) continue;
    if (scopedProjectKeys &&
        !scopedProjectKeys->contains(thread.environmentId + QLatin1Char(':') + thread.projectId)) {
      continue;
    }
    // Environments without the capability never shelve a thread the user
    // could not bring back.
    const Capabilities capabilities = capabilitiesFor(thread.environmentId);
    if (capabilities.snooze && effectiveSnoozed(thread, nowMs)) {
      result.snoozed.append(thread);
    } else if (capabilities.settlement && thread.settledOverride == QStringLiteral("settled")) {
      result.settled.append(thread);
    } else if (thread.pinnedAt) {
      result.pinned.append(thread);
    } else {
      result.active.append(thread);
    }
  }
  sortPinned(result.pinned);
  sortActive(result.active);
  // Soonest wake first; a tie reads the same whichever MC sent its rows first.
  sortByMs(result.snoozed, [](const Thread& thread) { return sortableMs(thread.snoozedUntil); },
           [](qint64 leftMs, qint64 rightMs, const Thread& left, const Thread& right) {
             if (leftMs != rightMs) return leftMs < rightMs;
             return compareIdentity(left, right) < 0;
           });
  sortSettled(result.settled);
  return result;
}

Project projectFromRow(const QString& environmentId, const QJsonObject& row) {
  Project project;
  project.environmentId = environmentId;
  project.id = row.value(QLatin1String("id")).toString();
  project.title = row.value(QLatin1String("title")).toString();
  project.workspaceRoot = row.value(QLatin1String("workspaceRoot")).toString();
  project.createdAt = row.value(QLatin1String("createdAt")).toString();
  project.updatedAt = row.value(QLatin1String("updatedAt")).toString();
  project.trusted = row.value(QLatin1String("trusted")).toBool(true);
  const QJsonValue identity = row.value(QLatin1String("repositoryIdentity"));
  if (identity.isObject()) {
    const QJsonObject fields = identity.toObject();
    project.repositoryIdentity = RepositoryIdentity{
        fields.value(QLatin1String("canonicalKey")).toString(),
        stringField(fields, "rootPath"),
        stringField(fields, "displayName"),
        stringField(fields, "name"),
    };
  }
  return project;
}

namespace {

bool isWindowsDrivePath(const QString& value) {
  static const QRegularExpression drive(QStringLiteral("^[a-zA-Z]:([/\\\\]|$)"));
  return drive.match(value).hasMatch();
}

QString trimTrailingSeparators(const QString& value) {
  static const QRegularExpression root(QStringLiteral("^([/\\\\]|[a-zA-Z]:[/\\\\])$"));
  if (value.isEmpty() || root.match(value).hasMatch()) return value;
  static const QRegularExpression unixTrailing(QStringLiteral("/+$"));
  static const QRegularExpression anyTrailing(QStringLiteral("[\\\\/]+$"));
  QString trimmed = value;
  trimmed.remove(value.startsWith(QLatin1Char('/')) ? unixTrailing : anyTrailing);
  if (trimmed.isEmpty()) return value;
  static const QRegularExpression bareDrive(QStringLiteral("^[a-zA-Z]:$"));
  return bareDrive.match(trimmed).hasMatch() ? trimmed + QLatin1Char('\\') : trimmed;
}

// Where a project sits under its repository root, "" at the root itself, or
// nothing when it is outside it.
Nullable repositoryRelativePath(const Project& project) {
  const QString rootPath = project.repositoryIdentity->rootPath.value_or(QString()).trimmed();
  if (rootPath.isEmpty()) return std::nullopt;
  const QString projectPath = normalizePath(project.workspaceRoot);
  const QString normalizedRoot = normalizePath(rootPath);
  if (projectPath.isEmpty() || normalizedRoot.isEmpty()) return std::nullopt;
  if (projectPath == normalizedRoot) return QString();
  const QString prefix = normalizedRoot + (normalizedRoot.contains(QLatin1Char('\\')) ? QLatin1Char('\\') : QLatin1Char('/'));
  if (!projectPath.startsWith(prefix)) return std::nullopt;
  return projectPath.mid(prefix.size()).replace(QLatin1Char('\\'), QLatin1Char('/'));
}

QString logicalKey(const Project& project, const QString& mode) {
  if (mode == QLatin1String("separate") || !project.repositoryIdentity ||
      project.repositoryIdentity->canonicalKey.isEmpty()) {
    return physicalKey(project);
  }
  const QString& canonicalKey = project.repositoryIdentity->canonicalKey;
  if (mode == QLatin1String("repository")) return canonicalKey;
  const Nullable relative = repositoryRelativePath(project);
  if (!relative || relative->isEmpty()) return canonicalKey;
  return canonicalKey + QStringLiteral("::") + *relative;
}

qint64 freshness(const Project& project) {
  if (const auto updated = parseIso(project.updatedAt)) return *updated;
  return parseIso(project.createdAt).value_or(0);
}

bool fresher(const Project& candidate, const Project& existing) {
  const qint64 delta = freshness(candidate) - freshness(existing);
  return delta > 0 || (delta == 0 && candidate.id > existing.id);
}

QStringList uniqueNonEmpty(const QStringList& values) {
  QStringList unique;
  for (const QString& value : values) {
    const QString trimmed = value.trimmed();
    if (!trimmed.isEmpty() && !unique.contains(trimmed)) unique.append(trimmed);
  }
  return unique;
}

QString groupLabel(const Project& representative, const QList<Project>& members) {
  QStringList titles, displayNames, names;
  for (const Project& member : members) {
    titles.append(member.title);
    if (member.repositoryIdentity) {
      displayNames.append(member.repositoryIdentity->displayName.value_or(QString()));
      names.append(member.repositoryIdentity->name.value_or(QString()));
    }
  }
  titles = uniqueNonEmpty(titles);
  displayNames = uniqueNonEmpty(displayNames);
  names = uniqueNonEmpty(names);
  if (titles.size() == 1 && !displayNames.contains(titles.first()) && !names.contains(titles.first())) {
    return titles.first();
  }
  if (displayNames.size() == 1) return displayNames.first();
  if (names.size() == 1) return names.first();
  return representative.title;
}

constexpr double kNever = -std::numeric_limits<double>::infinity();

double timestamp(const Nullable& iso) {
  const auto ms = parseIso(iso);
  return ms ? double(*ms) : kNever;
}

double firstTimestamp(const Nullable& first, const Nullable& second) {
  if (const auto ms = parseIso(first)) return double(*ms);
  return timestamp(second);
}

double threadSortTimestamp(const Thread& thread, const QString& sortOrder) {
  if (sortOrder == QLatin1String("created_at")) return firstTimestamp(thread.createdAt, thread.updatedAt);
  if (const auto ms = parseIso(thread.latestUserMessageAt)) return double(*ms);
  return firstTimestamp(thread.updatedAt, thread.createdAt);
}

// The legacy tree's projects (Tree), each {key, displayName, environmentId,
// projectId, workspaceRoot, memberKeys, threadCount, status, expanded,
// threads, more ("more", "less", or null when every thread shows)}. `row`
// makes a thread's row, adding it to the view's order.
QVariantList buildTree(const Input& input, const Tree& tree, const Partition& sections, const ProjectGroup* scoped,
                       const QHash<QString, QString>& logicalKeyByPhysicalKey, const QHash<QString, int>& threadCounts,
                       const QHash<QString, QStringList>& threadStatuses,
                       const std::function<QVariant(const Thread&, bool snoozed, bool parked)>& row) {
  QHash<QString, QList<const Thread*>> byProject;
  QSet<const Thread*> snoozed;
  QSet<const Thread*> parked;
  for (const QList<Thread>* section : {&sections.pinned, &sections.active, &sections.snoozed, &sections.settled}) {
    for (const Thread& thread : *section) {
      const QString physical = thread.environmentId + QLatin1Char(':') + thread.projectId;
      const auto logical = logicalKeyByPhysicalKey.constFind(physical);
      if (logical == logicalKeyByPhysicalKey.constEnd()) continue;
      byProject[*logical].append(&thread);
      if (section == &sections.snoozed) snoozed.insert(&thread);
      if (section == &sections.snoozed || section == &sections.settled) parked.insert(&thread);
    }
  }
  const QString open = input.activeThreadKey.value_or(QString());
  const int limit = clampThreadPreviewCount(tree.previewCount);
  QVariantList projects;
  for (const ProjectGroup& group : input.projects) {
    if (scoped && group.key != scoped->key) continue;
    QList<const Thread*> listed = byProject.value(group.key);
    QHash<const Thread*, double> at;
    for (const Thread* thread : std::as_const(listed)) at.insert(thread, threadSortTimestamp(*thread, tree.threadSortOrder));
    // Newest first; ties go to the greater id, as the web's sortThreads.
    std::stable_sort(listed.begin(), listed.end(), [&at](const Thread* left, const Thread* right) {
      if (at.value(left) != at.value(right)) return at.value(left) > at.value(right);
      return left->id > right->id;
    });
    const bool expanded = !tree.folded.contains(group.key);
    const bool all = tree.showingAll.contains(group.key);
    const bool overflowing = listed.size() > limit;
    QVariantList rows;
    for (qsizetype i = 0; i < listed.size(); ++i) {
      const Thread* thread = listed.at(i);
      // Folded, the open thread still shows under its project.
      const bool shown = expanded ? (all || i < limit) : thread->key() == open;
      if (!shown) continue;
      QVariantMap made = row(*thread, snoozed.contains(thread), parked.contains(thread)).toMap();
      // The section it would sit in, for the row's actions.
      made.insert(QStringLiteral("section"), snoozed.contains(thread)  ? QStringLiteral("snoozed")
                                             : parked.contains(thread) ? QStringLiteral("settled")
                                             : thread->pinnedAt        ? QStringLiteral("pinned")
                                                                       : QStringLiteral("active"));
      rows.append(made);
    }
    QVariantMap project = group.summary;
    project.insert(QStringLiteral("memberKeys"), group.memberKeys);
    project.insert(QStringLiteral("threadCount"), threadCounts.value(group.key));
    project.insert(QStringLiteral("status"), mostUrgentStatus(threadStatuses.value(group.key)));
    project.insert(QStringLiteral("expanded"), expanded);
    project.insert(QStringLiteral("draggable"), tree.manual);
    project.insert(QStringLiteral("threads"), rows);
    project.insert(QStringLiteral("more"), !expanded || !overflowing ? QVariant::fromValue(nullptr)
                                                                     : QVariant(all ? QStringLiteral("less") : QStringLiteral("more")));
    projects.append(project);
  }
  return projects;
}

}  // namespace

QString normalizePath(const QString& path) {
  const QString normalized = trimTrailingSeparators(path.trimmed());
  if (isWindowsDrivePath(normalized) || normalized.startsWith(QStringLiteral("\\\\"))) {
    return QString(normalized).replace(QLatin1Char('/'), QLatin1Char('\\')).toLower();
  }
  return normalized;
}

QString physicalKey(const Project& project) {
  return project.environmentId + QLatin1Char(':') + normalizePath(project.workspaceRoot);
}

QList<ProjectGroup> groupProjects(const QList<Project>& given, const GroupingSettings& settings,
                                  const QString& preferredEnvironmentId, const QList<Thread>& threads) {
  // By hand, the folders the user arranged lead in that order; the rest keep theirs.
  QList<Project> arranged;
  const bool byHand = settings.sortOrder == QLatin1String("manual") && !settings.manualOrder.isEmpty();
  if (byHand) {
    arranged = given;
    QHash<QString, qsizetype> place;
    for (qsizetype i = 0; i < settings.manualOrder.size(); ++i) place.insert(settings.manualOrder.at(i), i);
    const auto rank = [&place](const Project& project) { return place.value(physicalKey(project), place.size()); };
    std::stable_sort(arranged.begin(), arranged.end(), [&rank](const Project& left, const Project& right) { return rank(left) < rank(right); });
  }
  const QList<Project>& projects = byHand ? arranged : given;
  // Folders in first-seen order, each with every project row claiming it.
  QStringList folderOrder;
  QHash<QString, QList<Project>> byFolder;
  for (const Project& project : projects) {
    const QString folder = physicalKey(project);
    if (!byFolder.contains(folder)) folderOrder.append(folder);
    byFolder[folder].append(project);
  }

  QStringList groupOrder;
  QHash<QString, QList<Project>> members;
  QHash<QString, QString> logicalByFolder;
  for (const QString& folder : std::as_const(folderOrder)) {
    const QList<Project>& claims = byFolder.value(folder);
    const Project* winner = &claims.first();
    for (const Project& candidate : claims) {
      if (fresher(candidate, *winner)) winner = &candidate;
    }
    // The winner names the repository unless only an older row knows it.
    const Project* identitySource = winner;
    if (!winner->repositoryIdentity) {
      const Project* identified = nullptr;
      for (const Project& candidate : claims) {
        if (candidate.repositoryIdentity && (!identified || fresher(candidate, *identified))) identified = &candidate;
      }
      if (identified) identitySource = identified;
    }
    const QString key = logicalKey(*identitySource, settings.overrides.value(folder, settings.mode));
    logicalByFolder.insert(folder, key);
    if (!members.contains(key)) groupOrder.append(key);
    members[key].append(*winner);
  }

  QHash<QString, QStringList> memberKeys;
  QSet<QString> seen;
  for (const Project& project : projects) {
    if (seen.contains(project.key())) continue;
    seen.insert(project.key());
    memberKeys[logicalByFolder.value(physicalKey(project))].append(project.key());
  }

  struct Sorted {
    ProjectGroup group;
    QString title;
    double at = kNever;
  };
  QList<Sorted> sorted;
  QHash<QString, qsizetype> indexByProjectKey;
  for (const QString& key : std::as_const(groupOrder)) {
    const QList<Project>& grouped = members.value(key);
    const Project* representative = &grouped.first();
    for (const Project& member : grouped) {
      if (!preferredEnvironmentId.isEmpty() && member.environmentId == preferredEnvironmentId) {
        representative = &member;
        break;
      }
    }
    Sorted entry;
    entry.group.key = key;
    entry.group.memberKeys = memberKeys.value(key);
    entry.group.members = grouped;
    entry.group.summary = QVariantMap{
        {QStringLiteral("key"), key},
        {QStringLiteral("displayName"),
         grouped.size() > 1 ? groupLabel(*representative, grouped) : representative->title},
        {QStringLiteral("environmentId"), representative->environmentId},
        {QStringLiteral("projectId"), representative->id},
        {QStringLiteral("workspaceRoot"), representative->workspaceRoot},
    };
    entry.title = representative->title;
    // A group without threads sorts by the representative's own stamps.
    entry.at = settings.sortOrder == QLatin1String("created_at")
                   ? timestamp(representative->createdAt)
                   : firstTimestamp(representative->updatedAt, representative->createdAt);
    for (const QString& member : std::as_const(entry.group.memberKeys)) indexByProjectKey.insert(member, sorted.size());
    sorted.append(entry);
  }

  // "manual" keeps the given order.
  if (settings.sortOrder != QLatin1String("manual")) {
    QSet<qsizetype> withThreads;
    for (const Thread& thread : threads) {
      if (thread.archivedAt) continue;
      const auto index = indexByProjectKey.constFind(thread.environmentId + QLatin1Char(':') + thread.projectId);
      if (index == indexByProjectKey.constEnd()) continue;
      Sorted& entry = sorted[*index];
      const double at = threadSortTimestamp(thread, settings.sortOrder);
      if (!withThreads.contains(*index)) {
        withThreads.insert(*index);
        entry.at = at;
      } else {
        entry.at = std::max(entry.at, at);
      }
    }
    std::stable_sort(sorted.begin(), sorted.end(), [](const Sorted& left, const Sorted& right) {
      if (left.at != right.at) return left.at > right.at;
      if (const int byTitle = left.title.localeAwareCompare(right.title)) return byTitle < 0;
      return left.group.key.localeAwareCompare(right.group.key) < 0;
    });
  }
  QList<ProjectGroup> groups;
  for (const Sorted& entry : std::as_const(sorted)) groups.append(entry.group);
  return groups;
}

std::optional<Project> mostRecentProject(const QList<Project>& projects, const QList<Thread>& threads) {
  const QString sortOrder = QStringLiteral("updated_at");
  QHash<QString, double> latest;
  for (const Thread& thread : threads) {
    if (thread.archivedAt) continue;
    const QString key = thread.environmentId + QLatin1Char(':') + thread.projectId;
    const double at = threadSortTimestamp(thread, sortOrder);
    const auto found = latest.constFind(key);
    latest.insert(key, found == latest.constEnd() ? at : std::max(*found, at));
  }
  const auto stamp = [&latest](const Project& project) {
    return latest.value(project.key(), firstTimestamp(project.updatedAt, project.createdAt));
  };
  // Ties go by title, then environment, then id.
  const auto before = [](const Project& left, const Project& right) {
    if (const int byTitle = left.title.localeAwareCompare(right.title)) return byTitle < 0;
    if (const int byEnvironment = left.environmentId.compare(right.environmentId)) return byEnvironment < 0;
    return left.id.compare(right.id) < 0;
  };
  const Project* best = nullptr;
  double bestAt = kNever;
  for (const Project& project : projects) {
    const double at = stamp(project);
    if (!best || at > bestAt || (at == bestAt && before(project, *best))) {
      best = &project;
      bestAt = at;
    }
  }
  return best ? std::optional<Project>(*best) : std::nullopt;
}

std::optional<QString> fallbackAfterDelete(const QList<Thread>& threads, const QString& key, const QString& sortOrder) {
  const auto deleted = std::find_if(threads.cbegin(), threads.cend(), [&key](const Thread& thread) { return thread.key() == key; });
  if (deleted == threads.cend()) return std::nullopt;
  const Thread* best = nullptr;
  double bestAt = kNever;
  for (const Thread& thread : threads) {
    if (thread.environmentId != deleted->environmentId || thread.projectId != deleted->projectId || thread.id == deleted->id ||
        thread.archivedAt || thread.subagent || !thread.listed) {
      continue;
    }
    // Ties go to the greater id, as sortThreads.
    const double at = threadSortTimestamp(thread, sortOrder);
    if (!best || at > bestAt || (at == bestAt && thread.id > best->id)) {
      best = &thread;
      bestAt = at;
    }
  }
  return best ? std::optional<QString>(best->key()) : std::nullopt;
}

int clampThreadPreviewCount(int count) {
  return std::clamp(count, kMinThreadPreviewCount, kMaxThreadPreviewCount);
}

QStringList reorderProjects(const QStringList& order, const QStringList& dragged, const QStringList& target) {
  // As the web's uiStateStore reorderProjects, which dnd-kit's drop over a
  // project feeds.
  const QSet<QString> draggedSet(dragged.cbegin(), dragged.cend());
  const QSet<QString> targetSet(target.cbegin(), target.cend());
  if (dragged.isEmpty() || targetSet.contains(draggedSet)) return order;
  const auto found = std::find_if(order.cbegin(), order.cend(), [&targetSet](const QString& key) { return targetSet.contains(key); });
  if (found == order.cend()) return order;
  const qsizetype targetIndex = found - order.cbegin();
  QStringList next;
  QStringList removed;
  qsizetype draggedBeforeTarget = 0;
  for (qsizetype i = 0; i < order.size(); ++i) {
    if (!draggedSet.contains(order.at(i))) {
      next.append(order.at(i));
      continue;
    }
    removed.append(order.at(i));
    if (i < targetIndex) ++draggedBeforeTarget;
  }
  if (removed.isEmpty()) return order;
  // Past the end appends, as the web's splice: a dragged folder can be the target's first.
  const qsizetype insertAt = std::min(next.size(), targetIndex - std::max<qsizetype>(0, draggedBeforeTarget - 1));
  for (qsizetype i = 0; i < removed.size(); ++i) next.insert(insertAt + i, removed.at(i));
  return next;
}

const ProjectGroup* Input::group(const QString& key) const {
  for (const ProjectGroup& group : projects) {
    if (group.key == key) return &group;
  }
  return nullptr;
}

View build(const QList<Thread>& threads, const Input& input, const Nullable& scopeProjectKey,
           const CapabilitiesFor& capabilitiesFor, qint64 nowMs) {
  QHash<QString, QString> logicalKeyByPhysicalKey;
  for (const ProjectGroup& group : input.projects) {
    for (const QString& member : group.memberKeys) logicalKeyByPhysicalKey.insert(member, group.key);
  }
  QHash<QString, int> threadCounts;
  QHash<QString, QStringList> threadStatuses;
  for (const Thread& thread : threads) {
    if (thread.archivedAt) continue;
    const auto logical = logicalKeyByPhysicalKey.constFind(thread.environmentId + QLatin1Char(':') + thread.projectId);
    if (logical == logicalKeyByPhysicalKey.constEnd()) continue;
    threadCounts[*logical] += 1;
    if (!thread.subagent && thread.listed) threadStatuses[*logical].append(status(thread));
  }

  const ProjectGroup* scoped = scopeProjectKey ? input.group(*scopeProjectKey) : nullptr;
  std::optional<QSet<QString>> scopedProjectKeys;
  if (scoped) scopedProjectKeys = QSet<QString>(scoped->memberKeys.begin(), scoped->memberKeys.end());
  Partition sections = partition(threads, scopedProjectKeys, capabilitiesFor, nowMs);
  // Hidden before the shelf pages and counts; search and the plugin's page still find them.
  if (!input.showSettledPluginThreads) {
    const QString open = input.activeThreadKey.value_or(QString());
    sections.settled.removeIf([&open](const Thread& thread) { return !thread.pluginId.isEmpty() && thread.key() != open; });
  }
  // The tree lists every thread under its project, so it has no Working section.
  const WorkingTracker* const workingShelf = input.tree ? nullptr : input.working;
  QList<Thread> working;
  if (workingShelf) {
    QList<Thread> inbox;
    for (Thread& thread : sections.active) (workingShelf->isWorking(thread) ? working : inbox).append(std::move(thread));
    sections.active = std::move(inbox);
    sortByReturn(sections.active, *workingShelf);
    sortBySend(working);
  }

  QHash<QString, QString> projectNames;
  for (const ProjectGroup& group : input.projects) projectNames.insert(group.key, group.summary.value(QStringLiteral("displayName")).toString());
  // "5m ago", as the rows' own ages.
  const auto ago = [nowMs](const QString& iso) {
    const auto at = parseIso(iso);
    if (!at) return QString();
    const qint64 seconds = std::max<qint64>(0, nowMs - *at) / 1000;
    if (seconds < 60) return QStringLiteral("just now");
    if (seconds < 3600) return QStringLiteral("%1m ago").arg(seconds / 60);
    if (seconds < 86400) return QStringLiteral("%1h ago").arg(seconds / 3600);
    return QStringLiteral("%1d ago").arg(seconds / 86400);
  };
  View view;
  const auto convert = [&](const QList<Thread>& section, bool snoozed, bool parked, qsizetype limit) {
    QVariantList rows;
    for (const Thread& thread : section) {
      const qsizetype place = view.orderedKeys.size();
      view.orderedKeys.append(thread.key());
      if (parked) view.parkedKeys.insert(thread.key());
      // The open thread keeps its row past the cap, so opening one from search shows it.
      if (rows.size() >= limit && thread.key() != input.activeThreadKey.value_or(QString())) continue;
      const QString physical = thread.environmentId + QLatin1Char(':') + thread.projectId;
      const Capabilities capabilities = capabilitiesFor(thread.environmentId);
      const bool offline = input.offlineEnvironments.contains(thread.environmentId);
      rows.append(QVariantMap{
          {QStringLiteral("key"), thread.key()},
          {QStringLiteral("threadId"), thread.id},
          {QStringLiteral("environmentId"), thread.environmentId},
          {QStringLiteral("projectKey"), logicalKeyByPhysicalKey.value(physical, physical)},
          {QStringLiteral("title"), thread.title},
          {QStringLiteral("status"), status(thread)},
          {QStringLiteral("statusLabel"), nullable(statusLabel(thread))},
          {QStringLiteral("unread"), unread(thread)},
          {QStringLiteral("branch"), nullable(thread.branch)},
          {QStringLiteral("createdAt"), thread.createdAt},
          {QStringLiteral("latestUserMessageAt"), nullable(thread.latestUserMessageAt)},
          {QStringLiteral("updatedAt"), thread.updatedAt},
          // The time the row's age counts from: a settled row's is the
          // one that orders its shelf, any other's its last message. Never just `updatedAt`,
          // which pinning, snoozing and settling also move.
          {QStringLiteral("timeAt"), parked && !snoozed ? nullable(settledTimestamp(thread))
                                                        : QVariant(thread.latestUserMessageAt.value_or(thread.updatedAt))},
          {QStringLiteral("pinned"), thread.pinnedAt.has_value()},
          {QStringLiteral("snoozedUntil"), nullable(thread.snoozedUntil)},
          {QStringLiteral("wakeLabel"),
           snoozed && thread.snoozedUntil ? QVariant(wakeLabel(*thread.snoozedUntil, nowMs))
                                          : QVariant::fromValue(nullptr)},
          {QStringLiteral("wakeDescription"),
           snoozed && thread.snoozedUntil && input.describeWake ? QVariant(input.describeWake(*thread.snoozedUntil))
                                                                : QVariant::fromValue(nullptr)},
          {QStringLiteral("workingLabel"), workingLabel(thread, nowMs)},
          {QStringLiteral("selected"), input.selectedKeys.contains(thread.key())},
          {QStringLiteral("jumpLabel"), input.showJumpHints && place < input.jumpLabels.size() ? QVariant(input.jumpLabels.at(place))
                                                                                                : QVariant::fromValue(nullptr)},
          // What resting the pointer on the row shows: its project, branch and latest activity.
          {QStringLiteral("preview"),
           QVariantMap{{QStringLiteral("project"), projectNames.value(logicalKeyByPhysicalKey.value(physical, physical))},
                       {QStringLiteral("branch"), nullable(thread.branch)},
                       {QStringLiteral("activity"), statusLabel(thread) ? *statusLabel(thread) + QStringLiteral(" · ") + ago(thread.updatedAt)
                                                                        : QStringLiteral("Active ") + ago(thread.updatedAt)}}},
          {QStringLiteral("wokeAt"), nullable(visibleWokeAt(thread, nowMs))},
          {QStringLiteral("offline"), offline},
          {QStringLiteral("unsentDraft"), input.unsentDraftKeys.contains(thread.key()) &&
                                              thread.key() != input.activeThreadKey.value_or(QString())},
          {QStringLiteral("movingTo"), nullable(thread.movingTo)},
          {QStringLiteral("canSettle"), !offline && capabilities.settlement},
          {QStringLiteral("canSnooze"), !offline && capabilities.snooze && canSnooze(thread, nowMs)},
          {QStringLiteral("plugin"), thread.pluginId.isEmpty() ? QVariant::fromValue(nullptr)
                                                               : QVariant(QVariantMap{{QStringLiteral("id"), thread.pluginId},
                                                                                      {QStringLiteral("kind"), thread.pluginKind}})},
      });
    }
    return rows;
  };
  const qsizetype unlimited = std::numeric_limits<qsizetype>::max();
  QVariantList pinned, active, workingRows, snoozed, settled, tree;
  if (input.tree) {
    tree = buildTree(input, *input.tree, sections, scoped, logicalKeyByPhysicalKey, threadCounts, threadStatuses,
                     [&](const Thread& thread, bool isSnoozed, bool parked) { return convert({thread}, isSnoozed, parked, unlimited).value(0); });
    sections = {};
  } else {
    pinned = convert(sections.pinned, false, false, unlimited);
    active = convert(sections.active, false, false, unlimited);
    workingRows = convert(working, false, false, unlimited);
    snoozed = convert(sections.snoozed, true, true, unlimited);
    settled = convert(sections.settled, false, true, input.settledLimit);
  }

  QVariantList projects;
  for (const ProjectGroup& group : input.projects) {
    QVariantMap project = group.summary;
    project.insert(QStringLiteral("memberKeys"), group.memberKeys);
    project.insert(QStringLiteral("threadCount"), threadCounts.value(group.key));
    project.insert(QStringLiteral("status"), mostUrgentStatus(threadStatuses.value(group.key)));
    projects.append(project);
  }
  QVariantList drafts;
  for (const QVariant& draft : input.drafts) {
    if (scoped && draft.toMap().value(QStringLiteral("projectKey")).toString() != scoped->key) continue;
    drafts.append(draft);
  }
  QVariantList localProjects;
  if (input.localEnvironmentId) {
    for (const ProjectGroup& group : input.projects) {
      for (const Project& member : group.members) {
        if (member.environmentId != *input.localEnvironmentId) continue;
        localProjects.append(QVariantMap{
            {QStringLiteral("key"), member.key()},
            {QStringLiteral("logicalProjectKey"), group.key},
            {QStringLiteral("displayName"), member.title},
            {QStringLiteral("environmentId"), member.environmentId},
            {QStringLiteral("projectId"), member.id},
            {QStringLiteral("workspaceRoot"), member.workspaceRoot},
        });
      }
    }
  }
  view.state = QVariantMap{
      {QStringLiteral("localEnvironmentId"), nullable(input.localEnvironmentId)},
      {QStringLiteral("localProjects"), localProjects},
      {QStringLiteral("localFolders"), input.localFolders},
      {QStringLiteral("projects"), projects},
      {QStringLiteral("scopeProjectKey"), nullable(scopeProjectKey)},
      {QStringLiteral("pinned"), pinned},
      {QStringLiteral("active"), active},
      {QStringLiteral("working"), workingRows},
      // While the Working section is on the inbox keeps its own order: no arranging.
      {QStringLiteral("workingShelf"), workingShelf != nullptr},
      {QStringLiteral("snoozed"), snoozed},
      {QStringLiteral("settled"), settled},
      {QStringLiteral("settledTotal"), sections.settled.size()},
      {QStringLiteral("settledPage"), input.settledPage},
      {QStringLiteral("drafts"), drafts},
      {QStringLiteral("activeThreadKey"), nullable(input.activeThreadKey)},
      {QStringLiteral("activeDraftId"), input.activeDraftId},
      {QStringLiteral("mode"), input.tree ? QStringLiteral("tree") : QStringLiteral("attention")},
      {QStringLiteral("tree"), tree},
  };
  // In the order the rows render.
  QStringList selected;
  for (const QString& key : std::as_const(view.orderedKeys)) {
    if (input.selectedKeys.contains(key)) selected.append(key);
  }
  view.state.insert(QStringLiteral("selectedKeys"), selected);
  return view;
}

namespace {

const QString kOrderDigits = QStringLiteral("abcdefghijklmnopqrstuvwxyz");

bool validOrderKey(const QString& key) {
  if (key.isEmpty()) return false;
  for (const QChar c : key) {
    if (!kOrderDigits.contains(c)) return false;
  }
  // A trailing lowest digit leaves no room for a key just before this one.
  return key.back() != kOrderDigits.front();
}

// The midpoint of two digit strings read as fractions; "" is the open bound.
QString orderMidpoint(const QString& a, const QString& b) {
  if (!b.isEmpty()) {
    qsizetype n = 0;
    while (n < b.size() && (n < a.size() ? a.at(n) : kOrderDigits.front()) == b.at(n)) ++n;
    if (n > 0) return b.left(n) + orderMidpoint(a.mid(n), b.mid(n));
  }
  const qsizetype digitA = a.isEmpty() ? 0 : kOrderDigits.indexOf(a.front());
  const qsizetype digitB = b.isEmpty() ? kOrderDigits.size() : kOrderDigits.indexOf(b.front());
  if (digitB - digitA > 1) return QString(kOrderDigits.at((digitA + digitB + 1) / 2));
  if (b.size() > 1) return QString(b.front());
  return QString(kOrderDigits.at(digitA)) + orderMidpoint(a.mid(1), QString());
}

}  // namespace

Nullable orderKeyBetween(const Nullable& before, const Nullable& after) {
  const QString a = before.value_or(QString());
  const QString b = after.value_or(QString());
  if (!a.isEmpty() && !validOrderKey(a)) return std::nullopt;
  if (!b.isEmpty() && !validOrderKey(b)) return std::nullopt;
  if (!b.isEmpty() && a >= b) return std::nullopt;
  return orderMidpoint(a, b);
}

QStringList spreadOrderKeys(int count) {
  const qsizetype base = kOrderDigits.size();
  int width = 2;
  double space = double(base) * base;
  while (space <= (count + 1) * 2) {
    ++width;
    space *= base;
  }
  const double step = space / (count + 1);
  QStringList keys;
  for (int index = 0; index < count; ++index) {
    qint64 value = std::llround(step * (index + 1));
    if (value % base == 0) ++value;
    QString key;
    for (int digit = 0; digit < width; ++digit) {
      key.prepend(kOrderDigits.at(value % base));
      value /= base;
    }
    keys.append(key);
  }
  return keys;
}

QList<OrderAssignment> planReorder(const QStringList& orderedKeys, const QHash<QString, Nullable>& orderKeys,
                                   const QString& movedKey) {
  const qsizetype moved = orderedKeys.indexOf(movedKey);
  if (moved < 0) return {};
  QSet<QString> reserved;
  for (auto it = orderKeys.cbegin(); it != orderKeys.cend(); ++it) {
    if (!orderedKeys.contains(it.key()) && it.value()) reserved.insert(*it.value());
  }
  const bool hasBefore = moved > 0;
  const bool hasAfter = moved < orderedKeys.size() - 1;
  const Nullable beforeKey = hasBefore ? orderKeys.value(orderedKeys.at(moved - 1)) : std::nullopt;
  const Nullable afterKey = hasAfter ? orderKeys.value(orderedKeys.at(moved + 1)) : std::nullopt;
  if ((!hasBefore || beforeKey) && (!hasAfter || afterKey)) {
    Nullable key = orderKeyBetween(beforeKey, afterKey);
    while (key && reserved.contains(*key)) key = orderKeyBetween(key, afterKey);
    if (key) return {{movedKey, *key}};
  }
  // A neighbour without a key (or corrupt ones): the section gets fresh keys in the new order.
  QStringList fresh = spreadOrderKeys(int(orderedKeys.size() + reserved.size()));
  fresh.removeIf([&reserved](const QString& key) { return reserved.contains(key); });
  QList<OrderAssignment> assignments;
  for (qsizetype index = 0; index < orderedKeys.size(); ++index) {
    if (orderKeys.value(orderedKeys.at(index)) != fresh.at(index)) assignments.append({orderedKeys.at(index), fresh.at(index)});
  }
  return assignments;
}

std::optional<QList<OrderAssignment>> planWritableReorder(const QStringList& orderedKeys, const QHash<QString, Nullable>& orderKeys,
                                                          const QString& movedKey, const QSet<QString>& writable, bool keylessFirst) {
  if (!writable.contains(movedKey)) return std::nullopt;
  const auto frozenKeyless = [&](const QString& key) { return !writable.contains(key) && !orderKeys.value(key); };
  QStringList planned = orderedKeys;
  planned.removeIf(frozenKeyless);
  const QList<OrderAssignment> assignments = planReorder(planned, orderKeys, movedKey);
  QSet<QString> assigned;
  for (const OrderAssignment& assignment : assignments) {
    if (!writable.contains(assignment.key)) return std::nullopt;
    assigned.insert(assignment.key);
  }
  // Keyless rows sort before keyed ones in Active and after them in Pinned, so
  // a key written on the wrong side of a frozen keyless row cannot hold.
  bool frozenBefore = false;
  bool assignedBefore = false;
  for (const QString& key : orderedKeys) {
    const bool frozen = frozenKeyless(key);
    const bool written = assigned.contains(key);
    if (keylessFirst ? frozen && assignedBefore : written && frozenBefore) return std::nullopt;
    frozenBefore = frozenBefore || frozen;
    assignedBefore = assignedBefore || written;
  }
  return assignments;
}

Nullable resolveCustomSnooze(const CustomSnooze& input, const QDateTime& now, const QTimeZone& zone) {
  QDateTime wake;
  if (input.mode == QLatin1String("duration")) {
    bool ok = false;
    const double amount = input.amount.trimmed().toDouble(&ok);
    if (!ok || !std::isfinite(amount) || amount <= 0) return std::nullopt;
    const qint64 unitMs = input.unit == QLatin1String("minutes") ? kMinuteMs : input.unit == QLatin1String("days") ? kDayMs : kHourMs;
    wake = now.addMSecs(std::llround(amount * double(unitMs)));
  } else {
    static const QRegularExpression datePattern(QStringLiteral("^\\d{4}-\\d{2}-\\d{2}$"));
    static const QRegularExpression timePattern(QStringLiteral("^\\d{2}:\\d{2}$"));
    if (!datePattern.match(input.date).hasMatch() || !timePattern.match(input.time).hasMatch()) return std::nullopt;
    const QDate date = QDate::fromString(input.date, Qt::ISODate);
    const QTime time = QTime::fromString(input.time, QStringLiteral("HH:mm"));
    if (!date.isValid() || !time.isValid()) return std::nullopt;
    wake = QDateTime(date, time, zone);
    // A time of day the zone skips resolves to another one: that is not what was asked.
    if (!wake.isValid() || wake.date() != date || wake.time() != time) return std::nullopt;
  }
  if (!wake.isValid() || wake <= now) return std::nullopt;
  return formatIso(wake);
}

// Newer CLDR data puts a narrow no-break space (U+202F) before AM and PM. It
// all but vanishes in the monospace meta lines ("8:46AM"), so the stamp
// carries a plain space. Every such space in the stamp becomes one, not only
// the one before AM/PM. Some locales use a no-break space (U+00A0) for the
// same separator, so both are replaced. The stamp and the snooze labels built
// from it are short labels where a break at that space costs nothing, so they
// give up the no-break property; this is why it is done here and not in the
// timeline's stamp alone. QML reaches it through Format.qml.
QString plainSpaces(QString text) {
  return text.replace(QChar(0x202F), QLatin1Char(' ')).replace(QChar(0x00A0), QLatin1Char(' '));
}

QString timeOfDay(const QDateTime& local, const QString& timestampFormat, const QLocale& locale) {
  QString time;
  if (timestampFormat == QLatin1String("12-hour")) time = locale.toString(local.time(), QStringLiteral("h:mm AP"));
  else if (timestampFormat == QLatin1String("24-hour")) time = locale.toString(local.time(), QStringLiteral("HH:mm"));
  else time = locale.toString(local.time(), QLocale::ShortFormat);
  return plainSpaces(time);
}

QList<SnoozePreset> snoozePresets(const QDateTime& now, const QString& timestampFormat,
                                  const QLocale& locale) {
  const auto time = [&](const QDateTime& at) { return timeOfDay(at, timestampFormat, locale); };
  const QDateTime inAnHour = now.addMSecs(kHourMs);
  const QDateTime inThreeHours = now.addMSecs(3 * kHourMs);
  QList<SnoozePreset> presets{
      {QStringLiteral("hour"), QStringLiteral("In 1 hour"), time(inAnHour), formatIso(inAnHour)},
      {QStringLiteral("three-hours"), QStringLiteral("In 3 hours"), time(inThreeHours), formatIso(inThreeHours)},
  };
  // "This evening" only while it is meaningfully ahead.
  const QDateTime evening = localAt(now.date(), 18);
  if (now.msecsTo(evening) > kHourMs) {
    presets.append({QStringLiteral("evening"), QStringLiteral("This evening"), time(evening), formatIso(evening)});
  }
  // Calendar-day steps, not 24h offsets, so DST days land on the right date.
  const QDateTime tomorrow = localAt(now.date().addDays(1), 9);
  presets.append({QStringLiteral("tomorrow"), QStringLiteral("Tomorrow"), time(tomorrow), formatIso(tomorrow)});
  const int weekday = now.date().dayOfWeek() % 7;  // Sunday = 0, as JavaScript counts
  const int daysUntilMonday = (1 - weekday + 7) % 7 == 0 ? 7 : (1 - weekday + 7) % 7;
  const QDateTime nextWeek = localAt(now.date().addDays(daysUntilMonday), 9);
  // On Sundays "Tomorrow" already is next week.
  if (nextWeek != tomorrow) {
    presets.append({QStringLiteral("next-week"), QStringLiteral("Next week"),
                    locale.toString(nextWeek.date(), QStringLiteral("ddd")) + QLatin1Char(' ') + time(nextWeek),
                    formatIso(nextWeek)});
  }
  return presets;
}

QString wakeDescription(const QString& snoozedUntil, const QDateTime& now,
                        const QString& timestampFormat, const QLocale& locale) {
  const auto wakeMs = parseIso(snoozedUntil);
  if (!wakeMs) return {};
  const QDateTime wake = QDateTime::fromMSecsSinceEpoch(*wakeMs).toLocalTime();
  const QString time = timeOfDay(wake, timestampFormat, locale);
  const qint64 sinceStartOfToday = QDateTime(now.toLocalTime().date(), QTime(0, 0)).msecsTo(wake);
  const qint64 dayDelta = static_cast<qint64>(std::floor(static_cast<double>(sinceStartOfToday) / kDayMs));
  if (dayDelta == 0) return time;
  if (dayDelta == 1) return QStringLiteral("tomorrow ") + time;
  if (dayDelta < 7) return locale.toString(wake.date(), QStringLiteral("ddd")) + QLatin1Char(' ') + time;
  return locale.toString(wake.date(), QStringLiteral("MMM d")) + QStringLiteral(", ") + time;
}

}  // namespace sidebar
