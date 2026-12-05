#pragma once

#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QVariantMap>

#include <functional>
#include <optional>

#include "NativeController.h"

class McClient;
class ShellBridge;
class ShellStore;

// The header and the composer's context strip for the route's thread (a
// draft too), from the MC: publishes `workspace` in the
// ShellWorkspaceState shape (packages/contracts shell.ts) less the terminal
// fields, which the Terminals singleton owns. The thread and its project are
// ShellStore rows, the checkout's git status the MC's `vcs` shape, the refs
// `vcs.listRefs`, the editors each environment's `config`.
//
// It takes every `workspace.*` action: `workspace.newThread` opens a draft
// in the header's project (`thread.new`), `workspace.openPullRequest` the
// checkout's pull request in the browser, `workspace.previousWorktree` points
// a draft at the worktree `previousWorktree` ({label} or null) offers. `workspace.titleMenu` is
// ThreadMenuController's, which sees it first.
//
// A draft's checkout (mode, start from origin, branch, worktree, the machine
// it runs on) lives here, keyed by draft id, and launch() turns it into the
// thread ComposerController launches.
class WorkspaceController : public QObject, public NativeController {
  Q_OBJECT

public:
  // Which thread a draft is, and where: DraftController's answer for an id.
  struct DraftPlace {
    QString environmentId;
    QString projectId;
    QString threadId;
  };
  // A new thread's checkout, or the mode picked for a server thread that has
  // not started yet.
  struct Checkout {
    QString envMode = QStringLiteral("local");
    bool startFromOrigin = false;
    std::optional<QString> branch;
    std::optional<QString> worktreePath;
    // "Run on" another machine's checkout; empty keeps the draft's own.
    QString environmentId;
    QString projectId;
    // The user picked the machine, their own included: balancing leaves the
    // thread there (Launch::tied).
    bool manual = false;
  };
  // Where the route's thread is and what its terminals start in.
  struct Place {
    QString environmentId;
    QString threadId;
    QString projectId;
    QString draftId;  // empty for a server thread
    QString root;  // empty while the MC does not know the project
    QString worktreePath;  // empty without a worktree
    bool trusted = true;
    QJsonArray scripts;

    QString threadKey() const { return environmentId + QLatin1Char(':') + threadId; }
    QString cwd() const { return worktreePath.isEmpty() ? root : worktreePath; }
  };
  // The checkout's git status as the MC's `vcs` shape has it.
  struct Git {
    QJsonObject local;
    QJsonObject remote;  // empty while unknown
  };

  WorkspaceController(ShellBridge* bridge, McClient* client, ShellStore* store, QObject* parent = nullptr);
  ~WorkspaceController() override;

  void activate() override;
  bool handle(const QString& action, const QVariant& payload) override;

  const std::optional<Place>& place() const { return m_place; }
  // The route's checkout status; none while unknown or not followed.
  const std::optional<Git>& git() const { return m_git; }
  // Why the checkout's status could not be followed (a machine that is unreachable).
  const QString& gitError() const { return m_gitError; }
  // Asks the MC to read the checkout's status again.
  void refreshGit();
  // How drafts resolve; without one a draft route has no workspace.
  void setDraftResolver(std::function<std::optional<DraftPlace>(const QString& draftId)> resolve);
  // A draft's checkout as the user left it (defaults for one never touched).
  Checkout checkout(const QString& draftId) const { return m_checkouts.value(draftId); }
  // Sets a draft's checkout (a new thread on another thread's branch).
  void setCheckout(const QString& draftId, const Checkout& checkout);
  // Where a draft's first message starts its thread: the environment and
  // project it runs in, and the MC's `workspaceStrategy` for
  // `orchestration.launchThread` ({type: "root" | "existing_worktree" |
  // "worktree", ...}), or `problem` when it cannot start yet. `tied` when the
  // user chose where it runs (a machine, a branch or a worktree), so it is
  // not placed on another machine (ComposerController::place); an untied
  // draft is what the machine picker calls "Auto balance" while balancing is on.
  struct Launch {
    QString environmentId;
    QString projectId;
    QJsonObject strategy;
    QString problem;
    bool tied = false;
  };
  Launch launch(const QString& draftId) const;
  // The draft is gone (sent or discarded).
  void forgetDraft(const QString& draftId) { m_checkouts.remove(draftId); }
  // Resolves the route again (a draft moved, say).
  void refresh();
  void publish();
  // The ServerConfig of the route's environment: the shell's own
  // (SettingsController::config()), or the one watched on the other machine
  // the route is on (empty until it arrives).
  QJsonObject environmentConfig() const;
  // The ServerConfig of this machine, whose editors and file manager open the
  // route's files: environmentConfig() when the route runs here, else the
  // shell's own (SettingsController::config()).
  QJsonObject localConfig() const;
  // Opens `path` of the route's environment in `editorId` of this machine
  // (the preferred one when empty), or shows it in the file manager
  // (`reveal`), through openHere(). False when this machine has no such editor.
  bool openInEditor(const QString& editorId, const QString& path, bool reveal = false);
  // Where a file of an environment is on this machine: `path`, and the MC on
  // this machine that starts apps there (`launcher`), or why there is none
  // (`problem`, what the user is told).
  struct LocalPath {
    QString path;
    QString launcher;
    QString problem;
  };
  // `path` on `environmentId` as a path on this machine, handed to `done`.
  // Every editor and file manager the shell starts goes through it: another
  // cluster member's files are in the folder the shell's MC mounts for it.
  void localPathFor(const QString& environmentId, const QString& path, std::function<void(const LocalPath&)> done);
  // Starts `editor` (`file-manager` with `reveal`) on this machine at `path`
  // of `environmentId`, through an MC that runs here; never on another
  // machine. When localPathFor() has nothing it tells the user why.
  // `failure` titles the toast of an MC that could not start it, and `done`
  // hears its error (empty on success) instead when set.
  void openHere(const QString& environmentId, const QString& path, const QString& editor, bool reveal,
                const QString& failure, std::function<void(const std::optional<QString>&)> done = {});

signals:
  // The route's thread, its root or worktree changed.
  void placeChanged();
  // git() changed.
  void gitChanged();
  // environmentConfig() may have changed.
  void configChanged();

private:
  std::optional<Place> resolve() const;
  void follow(const QString& cwd);
  void watchConfig(const QString& environmentId);
  // Keeps what an environment reported of its providers, for when it is not
  // reachable.
  void keepProviders(const QString& environmentId, const QJsonValue& providers);
  void loadRefs();
  // The next page of the ref list, after the ones shown.
  void loadMoreRefs();
  // The open thread's branch follows its checkout when the checkout it was
  // on moves to another branch (the agent's `git switch`).
  void followCheckout(const QString& previousRef, const QString& ref);
  QVariantMap build() const;
  QJsonObject threadRow() const;
  bool locked() const;
  QString envMode() const;
  bool envModeChangeable() const;
  bool eachModelGetsWorktree() const;
  // The checkout is a Git repository, as far as is known.
  bool repository() const;
  QString currentBranch() const;
  std::optional<QString> baseBranch(bool fromOrigin) const;
  bool clustered() const;
  // Neither the thread's machine nor the shell's MC is the one the user sits at:
  // no folder here holds its files, and an editor opens them only over SSH.
  bool farFromHere() const;
  QString sshHost() const;
  QJsonArray sshEditors() const;
  QString placeLabel() const;
  QString sshNote() const;
  QString noSshRoute() const;
  QJsonArray editors() const;
  QString preferredEditor(const QJsonArray& editors) const;
  // `severalMachines`, when given, hears whether the project is on more than one.
  QVariantList environmentChoices(bool* severalMachines = nullptr) const;
  // A machine as its owner knows it (BranchToolbar.logic resolveEnvironmentOptionLabel).
  QString machineLabel(const QString& environmentId) const;
  // The draft can be left to load balancing: it is on and more than one
  // machine is connected.
  bool autoBalanceOffered() const;
  // The draft is left to it: offered, no file is attached, and the user chose
  // no machine, branch or worktree.
  bool autoBalanced() const;
  // "Auto balance": the draft goes back to its own project, untied.
  void autoBalance();

  void rename(const QString& title);
  void openInEditor(const QString& editorId);
  // `path` of the route's checkout (or absolute) in the preferred editor: a
  // changed file from the diff or the commit review. Says so when there is
  // no editor to open it in.
  void openFileInEditor(const QString& path);
  void askToTrust();
  void runScript(const QString& scriptId);
  // A shell command from a reply, in the thread's terminal as a script runs;
  // the project's last run script stays as it was.
  void runCommand(const QString& command);
  void setEnvMode(const QString& mode);
  void setEnvironment(const QString& key);
  void selectBranch(const QString& name);
  void createBranch(const QString& name);
  void setThreadBranch(const std::optional<QString>& branch, const std::optional<QString>& worktreePath);
  // BranchToolbar.logic resolvePreviousWorktreeSeed: for a draft, the
  // worktree of the project's most recently updated unarchived thread that
  // the draft does not already point at.
  struct PreviousWorktree {
    std::optional<QString> branch;
    QString worktreePath;
  };
  std::optional<PreviousWorktree> previousWorktree() const;
  // The draft moves into it (composer.previousWorktree).
  void usePreviousWorktree();
  void updateCheckout(const std::function<void(Checkout&)>& edit);
  void openPullRequest();

  ShellBridge* m_bridge;
  McClient* m_client;
  ShellStore* m_store;
  bool m_active = false;
  std::function<std::optional<DraftPlace>(const QString&)> m_resolveDraft;
  std::optional<Place> m_place;
  std::optional<QVariantMap> m_published;

  QHash<QString, Checkout> m_checkouts;
  // Picked before an empty server thread's first message, by thread key.
  QHash<QString, Checkout> m_pending;
  // The branch a switch is taking the thread to, until the checkout says so.
  std::optional<QString> m_optimisticBranch;
  bool m_switching = false;

  // The checkout's git status (`vcs` shape).
  int m_vcs = 0;
  QString m_vcsKey;
  std::optional<Git> m_git;
  QString m_gitError;
  // Editors of environments other than the MC's own (`config` shape); the
  // MC's own come with SettingsController.
  int m_config = 0;
  QString m_configEnvironment;
  QJsonObject m_configElsewhere;
  // The providers each environment last reported (LocalCache), offered while
  // nothing live has arrived.
  QHash<QString, QJsonArray> m_keptProviders;
  mutable std::optional<QJsonArray> m_sshEditors;
  mutable QByteArray m_sshEditorsPath;

  // The ref list: loaded when the picker opens or its search changes.
  QString m_query;
  QString m_refsCwd;
  QJsonArray m_refs;
  int m_refsTotal = 0;
  // Where the next page starts; none once the list is whole.
  std::optional<int> m_refsNextCursor;
  bool m_refsLoadingMore = false;
  bool m_refsLoading = false;
  quint64 m_refsGeneration = 0;
  // Of this generation: the MC answered, or the kept whole list is shown.
  bool m_refsLive = false;
  bool m_refsKept = false;

  // In memory until the shell has somewhere of its own to keep them.
  QHash<QString, QString> m_lastScript;  // by project ("env:projectId")
  int m_renameRequestId = 0;
  QString m_renameWanted;  // a thread asked to rename before it was shown
};
