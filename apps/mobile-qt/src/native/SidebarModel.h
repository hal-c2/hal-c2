#pragma once

#include <QDateTime>
#include <QHash>
#include <QJsonObject>
#include <QList>
#include <QLocale>
#include <QSet>
#include <QString>
#include <QStringList>
#include <QTimeZone>
#include <QVariantMap>

#include <functional>
#include <optional>

// The native sidebar's rules: the MC's thread rows in, the `sidebar` view
// model out. Pure: every clock is passed in.
namespace sidebar {

using Nullable = std::optional<QString>;

struct RunSummary {
  QString runId;
  QString status;
  Nullable requestedAt;
  Nullable startedAt;
  Nullable completedAt;
};

struct RuntimeSummary {
  QString status;
  Nullable activeRunId;
  Nullable lastErrorClass;
  QString updatedAt;
};

// One thread row of the MC's shell shape, as the sidebar and composer read it.
struct Thread {
  QString environmentId;
  QString id;
  QString projectId;
  QString title;
  Nullable branch;
  QString createdAt;
  QString updatedAt;
  Nullable latestUserMessageAt;
  // The latest message the user typed, which a wake or an agent's message does
  // not move; nothing at all from an MC that does not send it.
  std::optional<Nullable> latestUserAuthoredMessageAt;
  Nullable archivedAt;
  bool subagent = false;
  QString interactionMode;
  QString runtimeMode;
  QJsonObject modelSelection;
  // Counts changes to the thread's model, runtime mode and interaction mode; a
  // composer pick holds the one it was made against. Nothing from an older MC.
  std::optional<qint64> selectionRevision;
  Nullable settledOverride;
  Nullable settledAt;
  Nullable unsettledAt;
  Nullable snoozedUntil;
  Nullable snoozedAt;
  Nullable pinnedAt;
  Nullable pinOrderKey;
  Nullable activeOrderKey;
  Nullable lastVisitedAt;
  // The machine the thread is on its way to, while a move is under way.
  Nullable movingTo;
  Nullable latestRunId;
  Nullable activeRunId;
  Nullable activityRunStatus;
  std::optional<RunSummary> latestRun;
  std::optional<RuntimeSummary> runtime;
  bool hasPendingApprovals = false;
  bool hasPendingUserInput = false;
  bool hasActionableProposedPlan = false;
  int pendingBackgroundTasks = 0;
  // The plugin that started it and what kind of thread it is to that plugin
  // (ThreadPluginMark); one it keeps unlisted opens by id but is not in the list.
  QString pluginId;
  QString pluginKind;
  bool listed = true;
  // Who started it: the user (or a row from before the field), a plugin or an agent.
  QString createdBy;

  QString key() const { return environmentId + QLatin1Char(':') + id; }
};

Thread threadFromRow(const QString& environmentId, const QJsonObject& row);

// Epoch milliseconds of an ISO timestamp, or nothing when it does not parse.
std::optional<qint64> parseIso(const Nullable& iso);
QString formatIso(const QDateTime& time);

bool hasQueuedTurnStart(const Thread& thread, qint64 nowMs);
bool raisedHandWhileSnoozed(const Thread& thread);
bool canSnooze(const Thread& thread, qint64 nowMs);
bool effectiveSnoozed(const Thread& thread, qint64 nowMs);
Nullable wokeAt(const Thread& thread, qint64 nowMs);
QString wakeLabel(const QString& snoozedUntil, qint64 nowMs);
QString status(const Thread& thread);
// The most urgent of `statuses` (approval, input, working, waiting, then the
// rest); "ready" when none is.
QString mostUrgentStatus(const QStringList& statuses);
// How long a working thread's run has been going ("3m", "1h 5m"); empty
// under a minute and for a thread that is not working.
QString workingLabel(const Thread& thread, qint64 nowMs);
Nullable statusLabel(const Thread& thread);
bool unread(const Thread& thread);
Nullable visibleWokeAt(const Thread& thread, qint64 nowMs);

// Whether the thread is busy for the Working section: its run is going or
// connecting, or it waits on background work it resumes from. Not while it
// asks for an approval or an answer, nor with a plan to review, nor when its
// run stopped on a usage limit.
bool working(const Thread& thread);

// How long a thread that stopped working stays in the Working section: a run
// can end moments before its continuation starts, or before the MC settles it.
inline constexpr qint64 kWorkingExitGraceMs = 2000;

// The Working section's placement on this device (upstream's
// createInboxReturnTracker): observe() every list of threads the sidebar is
// built from. A thread that stops working stays in the section for
// kWorkingExitGraceMs, unless it asks for something, fails, or the user or
// the MC moves it (pins, snoozes, settles, archives); when it leaves, the time
// is its return to the inbox. Threads not observed since are forgotten.
class WorkingTracker {
public:
  void observe(const QList<Thread>& threads, qint64 nowMs);
  // Forgets everything, as when the section is turned off.
  void clear();
  bool isWorking(const Thread& thread) const;
  // When the thread `key` last left the section, as this device saw it.
  std::optional<qint64> returnedAt(const QString& key) const;
  // The soonest grace that runs out, to observe again then.
  std::optional<qint64> nextDeadline() const;

private:
  struct State {
    bool working = false;
    std::optional<qint64> deadline;
    // Where the thread was placed while it worked; a change is a move.
    std::optional<QString> placement;
  };
  QHash<QString, State> m_states;
  QHash<QString, qint64> m_returns;
};

struct Capabilities {
  bool settlement = false;
  bool snooze = false;
  // The MC keeps the visited watermark; without it there are no unread markers.
  bool visitedTracking = false;
  bool pinning = false;
  bool titleRegeneration = false;
};
using CapabilitiesFor = std::function<Capabilities(const QString& environmentId)>;

struct Partition {
  QList<Thread> pinned;
  QList<Thread> active;
  QList<Thread> snoozed;
  QList<Thread> settled;
};

// `scopedProjectKeys` holds `<environmentId>:<projectId>` keys; none means every project.
Partition partition(const QList<Thread>& threads, const std::optional<QSet<QString>>& scopedProjectKeys,
                    const CapabilitiesFor& capabilitiesFor, qint64 nowMs);

// One project row of the MC's shell shape.
struct RepositoryIdentity {
  QString canonicalKey;
  Nullable rootPath;
  Nullable displayName;
  Nullable name;
};

struct Project {
  QString environmentId;
  QString id;
  QString title;
  QString workspaceRoot;
  QString createdAt;
  QString updatedAt;
  bool trusted = true;
  std::optional<RepositoryIdentity> repositoryIdentity;

  QString key() const { return environmentId + QLatin1Char(':') + id; }
};

Project projectFromRow(const QString& environmentId, const QJsonObject& row);

// A workspace path in the form two paths compare in: trimmed, without trailing
// separators, and Windows paths case- and separator-folded.
QString normalizePath(const QString& path);
// `<environmentId>:<normalized workspace root>`: one folder on one machine.
QString physicalKey(const Project& project);

// The client settings grouping and ordering read: sidebarProjectGroupingMode
// ("repository", "repository_path" or "separate"), its per-folder overrides
// keyed by physical key, and sidebarProjectSortOrder ("updated_at",
// "created_at" or "manual"). `manualOrder` is the order the user arranged
// the folders in by hand (`sidebarProjectOrder`, physical keys), which
// "manual" lists first; folders it does not name follow in the order given.
struct GroupingSettings {
  QString mode = QStringLiteral("repository");
  QHash<QString, QString> overrides;
  QString sortOrder = QStringLiteral("updated_at");
  QStringList manualOrder;
};

// A logical project: the folders grouped as one, across environments.
struct ProjectGroup {
  QString key;
  QVariantMap summary;  // key, displayName, environmentId, projectId, workspaceRoot
  // Every `<environmentId>:<projectId>` the group covers.
  QStringList memberKeys;
  // One winning project per folder, the navigation and creation targets.
  QList<Project> members;
};

// The logical grouping and sidebar order of every project the shell sees.
QList<ProjectGroup> groupProjects(const QList<Project>& projects, const GroupingSettings& settings,
                                  const QString& preferredEnvironmentId, const QList<Thread>& threads);

// The project a window with no thread lands in: the first of every project the
// shell sees in "updated_at" order, whatever order the sidebar is set to.
std::optional<Project> mostRecentProject(const QList<Project>& projects, const QList<Thread>& threads);

// Where a window that showed the deleted thread `key` goes: the first other
// thread of its project on its environment in `sortOrder` ("updated_at" or
// "created_at"), leaving out the
// archived and subagent rows the sidebar does not list either.
std::optional<QString> fallbackAfterDelete(const QList<Thread>& threads, const QString& key, const QString& sortOrder);

// The legacy sidebar (legacySidebarEnabled): one tree of threads per project
// instead of the sections. A project lists its threads in `threadSortOrder`
// ("updated_at" is the last message the user sent, or "created_at"), the
// first `previewCount` of them unless the user asked for all; a folded one
// lists only the open thread, when it is one of its own.
struct Tree {
  int previewCount = 6;
  QString threadSortOrder = QStringLiteral("updated_at");
  // Logical project keys.
  QSet<QString> folded;
  QSet<QString> showingAll;
  // Projects are sorted by hand, so their headers can be dragged.
  bool manual = false;
};

// sidebarThreadPreviewCount as the tree reads it: 1 to 15, 6 when unset
// (packages/contracts settings.ts).
inline constexpr int kMinThreadPreviewCount = 1;
inline constexpr int kMaxThreadPreviewCount = 15;
inline constexpr int kDefaultThreadPreviewCount = 6;
int clampThreadPreviewCount(int count);

// The folder order after the user dropped the folders `dragged` on the
// project of the folders `target` (physical keys): dragged up it lands above
// the target, dragged down below it. `order` unchanged when the drop moves
// nothing.
QStringList reorderProjects(const QStringList& order, const QStringList& dragged, const QStringList& target);

// The settled rows the shelf lists at a time.
inline constexpr qsizetype kSettledPage = 50;

struct Input {
  QList<ProjectGroup> projects;
  // The environment of the MC the shell runs against; its folders are the
  // ones the folder explorer lists.
  Nullable localEnvironmentId;
  // Whether that MC runs on this machine (thisMachine::hosts), so a folder
  // picked here is one of its folders.
  bool localFolders = false;
  // Environments that are listed but unreachable; their rows stay, marked
  // offline, with the actions that need the environment off.
  QSet<QString> offlineEnvironments;
  // Drafts as the sidebar lists them: draftId, projectKey (logical), label.
  QVariantList drafts;
  Nullable activeThreadKey;
  QVariant activeDraftId;
  // The threads whose composer holds something unsent; their rows, but the
  // open one's, are marked `unsentDraft`.
  QSet<QString> unsentDraftKeys;
  // The shortcut labels of the first rows' jump commands (thread.jump.1..9),
  // in order; each row carries its own while `showJumpHints`.
  QStringList jumpLabels;
  bool showJumpHints = false;
  // The rows selected for a bulk action.
  QSet<QString> selectedKeys;
  // A snoozed row's wake time in the user's clock format ("tomorrow 9:00");
  // the row has none when unset.
  std::function<QString(const QString& snoozedUntil)> describeWake;
  // How many settled rows are listed, and how many more `sidebar.more` lists
  // (`settledPage` in the view); the open thread is listed past them besides.
  qsizetype settledLimit = kSettledPage;
  qsizetype settledPage = kSettledPage;
  // Whether Settled lists the settled threads a plugin started, such as code
  // reviews (`sidebarShowSettledPluginThreads`); the open one is listed either way.
  bool showSettledPluginThreads = false;
  // Set, the view is the legacy tree: `mode` "tree" and `tree` in place of
  // the sections, which are empty.
  std::optional<Tree> tree;

  // The Working section (sidebarWorkingShelfEnabled), off without one: busy
  // inbox threads list in `working`, ordered by when the user last sent work,
  // and the inbox orders by when each came back, so it cannot be arranged.
  const WorkingTracker* working = nullptr;

  const ProjectGroup* group(const QString& key) const;
};

struct View {
  QVariantMap state;
  // Rows in the order they render (pinned, active, working, snoozed, settled;
  // the tree's shown rows, project by project), and
  // which of them are parked (snoozed or settled).
  QStringList orderedKeys;
  QSet<QString> parkedKeys;
};

View build(const QList<Thread>& threads, const Input& input, const Nullable& scopeProjectKey,
           const CapabilitiesFor& capabilitiesFor, qint64 nowMs);

// The order of the pinned and the active threads is kept as one key per
// thread (pinOrderKey, activeOrderKey): base-26 strings that sort as text, so
// moving a thread writes its own key only.
//
// A key strictly between two neighbours; no bound is the section's edge.
// Nothing when the bounds are corrupt or out of order.
Nullable orderKeyBetween(const Nullable& before, const Nullable& after);
// `count` evenly spaced keys, for a section whose threads have none yet.
QStringList spreadOrderKeys(int count);
struct OrderAssignment {
  QString key;  // the thread's key
  QString orderKey;
};
// The writes that put `movedKey` where `orderedKeys` (the section as it
// should read) has it: one for the moved thread between keyed neighbours, or
// fresh keys for the whole section when a neighbour has none. `orderKeys`
// holds every thread of the section, the ones not shown too, whose keys stay.
QList<OrderAssignment> planReorder(const QStringList& orderedKeys, const QHash<QString, Nullable>& orderKeys,
                                   const QString& movedKey);
// planReorder for a section with rows that cannot store an order (their
// environment is offline): only `writable` rows are written, a frozen row's
// key is a bound, and a frozen keyless row (first in Active, last in Pinned,
// `keylessFirst`) is left out. Nothing when the drop cannot be stored so that
// it reads as dropped.
std::optional<QList<OrderAssignment>> planWritableReorder(const QStringList& orderedKeys, const QHash<QString, Nullable>& orderKeys,
                                                          const QString& movedKey, const QSet<QString>& writable, bool keylessFirst);

struct SnoozePreset {
  QString id;
  QString label;
  QString whenLabel;
  QString snoozedUntil;
};

// A wake time the user wrote: a date and a time of day in `zone`
// ("2026-09-25", "08:30"), or an amount of minutes, hours or days from now.
// Nothing for what cannot be read, is not in the future, or is a time of day
// the zone skips (a daylight saving change).
struct CustomSnooze {
  QString mode;  // "date" or "duration"
  QString date;
  QString time;
  QString amount;
  QString unit;  // "minutes", "hours" or "days"
};
Nullable resolveCustomSnooze(const CustomSnooze& input, const QDateTime& now, const QTimeZone& zone);

// Locale AM/PM separators with plain spaces (see plainSpaces in SidebarModel.cpp).
QString plainSpaces(QString text);
// "12-hour", "24-hour" or "locale", the timestampFormat setting.
QString timeOfDay(const QDateTime& local, const QString& timestampFormat, const QLocale& locale);
QList<SnoozePreset> snoozePresets(const QDateTime& now, const QString& timestampFormat,
                                  const QLocale& locale);
// "17:30" today, "tomorrow 9:00", "Mon 9:00", "Jan 5, 9:00".
QString wakeDescription(const QString& snoozedUntil, const QDateTime& now,
                        const QString& timestampFormat, const QLocale& locale);

}  // namespace sidebar
