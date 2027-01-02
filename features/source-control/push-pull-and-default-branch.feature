# Sources:
#   https://github.com/pingdotgg/t3code/pull/39264
#   https://github.com/pingdotgg/t3code/pull/36695
#   https://github.com/pingdotgg/t3code/pull/24047
#   https://github.com/pingdotgg/t3code/pull/30059
#   https://github.com/pingdotgg/t3code/pull/29619
#   https://github.com/pingdotgg/t3code/pull/36786
#   https://github.com/pingdotgg/t3code/pull/29845
#   https://github.com/pingdotgg/t3code/pull/33581
#   https://github.com/pingdotgg/t3code/pull/22107
#   https://github.com/pingdotgg/t3code/pull/18716
#   https://github.com/pingdotgg/t3code/pull/17376
#   docs/user/source-control.md
#   packages/contracts/src/git.ts (GitRunStackedActionResult, GitActionToastCta)
#   packages/contracts/src/rpc.ts (git.runStackedAction, vcs.pull)
#   apps/server-ex/lib/hal_c2/git_actions.ex (push step, toast, pull request head)
#   apps/server-ex/lib/hal_c2/vcs.ex (pull)
#   apps/server-ex/lib/hal_c2/projects.ex (auto_pull), apps/server-ex/lib/hal_c2/application.ex (boot task)
#   packages/contracts/src/settings.ts (defaultAutoPull)
#   apps/web/src/components/GitActionsControl.logic.ts (default-branch confirmation, toasts)
#   packages/qml/HalC2/Bricks/GitActions.qml (default-branch dialog)
#   apps/desktop-qt/src/native/GitController.cpp (runs the desktop's actions through gitAction)
#   packages/qml/HalC2/Bricks/Notifications.qml
#   apps/tui/src/store.ts (pullGit, runGitAction)
#   apps/server/src/vcs/GitVcsDriverCore.ts (resolvePushRemoteName)
#   apps/server/src/vcs/GitVcsDriverCore.ts (pushCurrentBranch: base-branch upstream, aliases, chosen remote)
#   https://github.com/pingdotgg/t3code/pull/22098
#   https://github.com/pingdotgg/t3code/pull/35014
#   https://github.com/pingdotgg/t3code/pull/35386
#   https://github.com/pingdotgg/t3code/pull/26568
#   https://github.com/pingdotgg/t3code/pull/28815

Feature: Pushing, pulling and guarding the default branch
  Pushing publishes the branch to its upstream, pulling only fast-forwards, and anything
  that would land on the default branch asks first.

  Background:
    Given a connected environment with a thread in the git project "shop" with the remote "origin"

  @mc @desktop @tui
  Scenario: Pushing a branch that tracks an upstream
    Given "feature/tax" tracks "origin/feature/tax" and is 1 commit ahead
    When the user pushes
    Then "origin/feature/tax" has the new commit
    # Both servers name only the upstream for a plain push: "Pushed to origin/feature/tax" (GitManager.ts, git_actions.ex).
    And the user is told where the branch was pushed

  @mc
  Scenario: The first push sets the upstream on the primary remote
    Given "feature/tax" has never been pushed
    When the user pushes
    Then the branch is pushed to "origin/feature/tax" and tracks it from now on

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (resolvePushRemoteName)
  @mc @priority-high
  Scenario Outline: The first push goes to the remote the repository's settings name
    Given "feature/tax" has never been pushed
    And <settings>
    When the user pushes
    Then the branch is pushed to "<remote>"

    Examples:
      | settings                                                                              | remote                  |
      | the branch is set to push to "fork" and the repository's push default is "backup"     | fork/feature/tax        |
      | the repository's push default is "backup" and the branch has no push remote           | backup/feature/tax      |
      | no push remote or push default is set and "origin" and "upstream" exist               | origin/feature/tax      |

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (pushCurrentBranch: upstream is the branch's base)
  @mc @priority-high
  Scenario: A branch cut from another branch is pushed under its own name
    Given "feature/tax" was cut from "origin/dev" and tracks it
    And "feature/tax" is 1 commit ahead
    When the user pushes
    Then "origin/feature/tax" has the new commit and "origin/dev" is unchanged
    And "feature/tax" tracks "origin/feature/tax" from now on
    And "dev" is remembered as the base the pull request will target

  # Review of hal-c2#1837: only a remote's prefix makes a branch an alias of its upstream,
  # so "fix/dev" cut from "origin/dev" must not push its commits onto "dev".
  @mc @priority-high
  Scenario: A branch whose name ends in the branch it was cut from is pushed under its own name
    Given "fix/dev" was cut from "origin/dev" and tracks it
    And "fix/dev" is 1 commit ahead
    When the user pushes
    Then "origin/fix/dev" has the new commit and "origin/dev" is unchanged
    And "fix/dev" tracks "origin/fix/dev" from now on

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (pushCurrentBranch: isAliasOfUpstreamHead)
  @mc
  Scenario: A branch that tracks a remote branch of the same name under another prefix is pushed to it
    Given the repository has the remote "upstream"
    And the local branch "upstream/effect-atom" tracks "origin/effect-atom"
    And "upstream/effect-atom" is 1 commit ahead
    When the user pushes
    Then "origin/effect-atom" has the new commit

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (pushCurrentBranch: remoteName option)
  @mc @priority-high
  Scenario: Pushing to a chosen remote publishes the branch there and tracks it
    Given "feature/tax" tracks "origin/feature/tax" and is 1 commit ahead
    And the repository also has the remote "fork"
    When the user pushes "feature/tax" to "fork"
    Then "fork/feature/tax" has the new commit
    And "feature/tax" tracks "fork/feature/tax" from now on

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (pushCurrentBranch: resolvePublishBranchName)
  @mc
  Scenario: A branch named after a remote branch is published without the remote's prefix
    Given the checkout is on a local branch named "origin/hotfix"
    When the user pushes it to "origin"
    Then "origin/hotfix" has the new commit

  # hal-c2#1887: a remote that fetches from the base repository and pushes to a fork
  # (`pushurl`) updates the same remote-tracking branch either way, so an in-sync branch
  # with no pull request yet may live on either; the fork is asked before one is opened.
  # A branch only the base repository holds is published to the fork first: see
  # "Create PR publishes to a separate push address" below.
  @mc @priority-high
  Scenario Outline: A pull request for an in-sync branch that pushes to a fork is opened from where the branch lives
    Given "origin" fetches from "acme/shop" and pushes to the fork "forker/shop"
    And "feature/tax" is level with its upstream and lives on <where>
    When the user creates a pull request
    Then nothing is pushed and the pull request is opened from "<head>"

    Examples:
      | where                    | head               |
      | "forker/shop" only       | forker:feature/tax |
      | both of them             | forker:feature/tax |

  # Upstream #36695: publish Create PR branches to split push URLs.
  # This replaces the base-only case of hal-c2#1887 above.
  @mc @shared @priority-high
  Scenario: Create PR publishes to a separate push address
    Given the branch is level with its upstream in the fetch repository but absent from the push repository
    When the user creates a pull request
    Then the branch is published to the push repository before the pull request opens

  @mc
  Scenario: Pushing an up to date branch does nothing
    Given "feature/tax" is level with its upstream
    When the user pushes
    Then nothing is pushed and the push step is reported as already up to date

  @mc
  Scenario: The result of a push offers the next step
    Given "feature/tax" is not the default branch and has no pull request
    When the user pushes
    Then the result offers to create a pull request

  @mc
  Scenario: The result of a commit offers to push it
    When the user commits on a branch with an upstream
    Then the result offers to push the commit

  @desktop
  Scenario: A finished action's result goes away by itself
    When a push finishes
    Then the user is told what was pushed
    And the message goes away by itself after a while

  @mc @desktop @tui
  Scenario: Pulling fast-forwards the branch
    Given "feature/tax" is 2 commits behind its upstream and has no local commits
    When the user pulls
    Then the branch has the 2 new commits

  # Upstream #17376: git's diffstat for a large fast-forward ran past the output cap, so a
  # pull that had applied was reported as failed.
  @mc @priority-low
  Scenario: A fast-forward that prints more than a megabyte is still a pull
    Given "feature/tax" is 13,000 files behind its upstream and git prints 1.5 MB while pulling
    When the user pulls, or the MC pulls it automatically
    Then the pull is reported as done and the branch is at its upstream
    And pulling again reports it is already up to date

  @desktop
  Scenario: A refused pull is reported
    Given "feature/tax" is 2 commits behind its upstream and has no local commits
    And the MC refuses to pull with "Cannot fast-forward."
    When the user pulls
    Then the user sees an "error" toast "Pull failed" saying "Cannot fast-forward."

  # Upstream #22107: a pull recovers from a stale lock on an unrelated remote-tracking ref.
  @mc
  Scenario: A stale lock on another branch's remote ref does not fail the pull
    Given the remote-tracking ref of another branch is locked by a git process that is gone
    When the user pulls "feature/tax"
    Then "feature/tax" is brought up to date with its upstream
    And the pull is not reported as failed

  # Upstream #22107: status waits at most 5 seconds for a shared fetch that is still running.
  @mc
  Scenario: The branch status does not wait long on a background fetch
    Given a background fetch of the checkout is still running
    When a client asks for the branch status
    Then the status is answered within 5 seconds
    And the fetch goes on

  # Upstream #39264: each fetch that was cut off left its partial download in the repository for good.
  @backlog @mc
  Scenario: A background fetch that is cut off leaves nothing in the repository
    Given the connection to the checkout's remote breaks partway through every download
    When three background fetches of the checkout have failed
    Then the repository holds no partial downloads
    And another git program's download in progress there is left alone

  @mc
  Scenario: Pulling a diverged branch is refused
    Given "feature/tax" is 1 commit ahead and 1 behind its upstream
    When the user pulls
    Then the pull fails without merging or rebasing anything

  @mc
  Scenario Outline: Pulling is refused when there is nothing to pull from
    Given the checkout <state>
    When the user pulls
    Then the pull fails with "<message>"

    Examples:
      | state                     | message                                                                |
      | is on a detached HEAD     | Cannot pull from detached HEAD.                                        |
      | has no upstream           | Current branch has no upstream configured. Push with upstream first.   |

  # The desktop runs the first three rows. On the default branch it never offers "Commit, push & PR":
  # the web it follows (apps/web GitActionsControl.logic.ts) made the quick action "Commit & push" there
  # and had no menu entry for it, and GitController decides the same, so that row has no desktop test.
  @desktop
  Scenario Outline: Actions that would land on the default branch ask first
    Given the checkout is on the default branch "main"
    When the user runs "<action>"
    Then the user is asked to confirm before anything reaches "main"

    Examples:
      | action            |
      | Push              |
      | Create PR         |
      | Commit & push     |

    @backlog-desktop
    Examples:
      | action            |
      | Commit, push & PR |

  @desktop
  Scenario: Continuing on the default branch
    Given the user was asked to confirm pushing to "main"
    When the user continues
    Then the push runs against "main"

  @desktop
  Scenario: Aborting on the default branch
    Given the user was asked to confirm pushing to "main"
    When the user aborts
    Then nothing is committed or pushed

  @desktop
  Scenario: Moving the work onto a new branch instead
    Given the user was asked to confirm committing and pushing to "main"
    When the user chooses to create a feature branch and continue
    Then the work is committed on a new branch and pushed there instead of "main"

  # Upstream #22098: the phone chose the new branch's name from branches it had not finished
  # reading, so it could pick a name that already existed.
  # Dropped: the phone offers the move only while the action commits changes (#29845, as the
  # desktop does) and leaves the name to the MC, which reads the branches itself and skips a
  # taken name ("A new branch name that is taken gets a number" in
  # commit-and-generated-messages.feature). The phone never names a branch, so neither bug exists.
  @dropped @mobile
  Scenario: Moving work onto a new branch never picks a name that is taken
    Given the branch "feature/update" exists but the phone has not read its branches yet
    And the user was asked to confirm pushing to "main"
    When the user chooses to create a feature branch and continue
    Then the work moves to "feature/update-2"

  # Upstream #22098: a failed read of the branches stops the move before any branch is made.
  # Dropped with the scenario above.
  @dropped @mobile
  Scenario: A move onto a new branch stops when the branches cannot be read
    Given the branches of the checkout cannot be read
    And the user was asked to confirm pushing to "main"
    When the user chooses to create a feature branch and continue
    Then the user is told the git action failed
    And no branch is created

  # Upstream #18716: with nothing to commit, the default-branch confirmation offered a feature
  # branch it could not create.
  @desktop
  Scenario: With nothing to commit the confirmation does not offer a new branch
    Given the user was asked to confirm pushing to "main" with nothing to commit
    Then moving the work onto a new branch is not offered
    And the confirmation says there are no changes to move

  @tui @mobile @priority-high
  Scenario: The default-branch confirmation on the terminal client and phone
    Given the checkout is on the default branch "main"
    When the user runs "Commit & push"
    Then the user is asked to confirm before anything reaches "main"

  @mc
  Scenario: A project set to pull automatically is brought up to date when the MC starts
    Given "shop" is set to pull automatically
    And its checkout is clean on "main" and 2 commits behind "origin/main"
    When the MC starts
    Then "main" is fast-forwarded to "origin/main"

  @mc
  Scenario Outline: Pulling at start skips a checkout that <situation>
    Given "shop" is set to pull automatically
    And its checkout <situation>
    When the MC starts
    Then the checkout is left as it was

    Examples:
      | situation                              |
      | has uncommitted changes                |
      | is on a branch other than the default  |
      | has no upstream                        |
      | has commits of its own to push         |
      | has nothing new to pull                |

  @mc
  Scenario: Projects sharing a checkout pull it once at start
    Given two projects set to pull automatically share one checkout that is behind its upstream
    When the MC starts
    Then the checkout is pulled once

  @mc
  Scenario: A failed pull at start is logged and does not stop the MC
    Given "shop" is set to pull automatically and is behind its upstream
    And the pull fails
    When the MC starts
    Then the failure is written to the MC's log
    And the MC finishes starting

  # Upstream #33581: push failed for a branch tracking another local branch, and a local parent
  # with a slash in its name was lost as the branch's base.
  @mc
  Scenario: Pushing a branch that tracks a local branch publishes it
    Given the branch "child" tracks the local branch "feature/base"
    When the user pushes "child"
    Then "child" is published to the remote
    And "feature/base" stays the base that "child" is compared with and opens pull requests against
  # Upstream #35014: automatic pulls and pull request branch refreshes hit a hard 30-second
  # timeout in repositories with slow checkout filters such as Git LFS smudge filters.
  @mc
  Scenario: Automatic pulls and pull request branch refreshes do not abort after 30 seconds
    Given a repository uses slow checkout filters such as Git LFS that take longer than 30 seconds
    When the MC runs an automatic pull or refreshes a pull request branch
    Then the Git command is allowed to finish instead of being aborted at 30 seconds

  # Upstream #24047: honor the configured push remote on tracked branches.
  @mc @shared @priority-high
  Scenario: A tracked branch honours its configured push remote
    Given "topic" tracks "origin/topic" but Git is configured to push to "fork"
    When the user pushes "topic"
    Then the commits go to "fork/topic" and the branch still tracks "origin/topic"

  # Upstream #24047: honor the configured push remote on tracked branches.
  @mc @shared @priority-high
  Scenario: Push and create PR checks the configured destination
    Given "topic" matches its upstream but the configured push remote lacks the branch
    When the user pushes and creates a pull request
    Then the new pull request uses the newly published branch on the push remote as its head

  # Upstream #35386: non-fast-forward push rejection detection matched only English Git output,
  # so users running Git in another locale saw a raw error instead of the pull-and-rebase explanation.
  @mc
  Scenario: A rejected non-fast-forward push explains itself even under a translated Git locale
    Given Git runs with a non-English locale and "feature/tax" is behind its remote branch
    When the user pushes "feature/tax" and the remote rejects the non-fast-forward update
    Then the MC recognizes the rejection and shows the pull-and-rebase explanation

  # Upstream #26568: background status fetches overwrote .git/FETCH_HEAD and caused concurrent git pull commands to fail with "Cannot fast-forward to multiple branches".
  @mc
  Scenario: Background status fetches do not overwrite FETCH_HEAD
    Given a thread is open in a repository where the user runs "git pull"
    When the MC performs a background fetch to refresh upstream branch counts
    Then the fetch does not overwrite ".git/FETCH_HEAD"
    And a concurrent "git pull" in the checkout is not disrupted

  # Upstream #28815: default branch detection fell back to guessing main/master whenever the sole remote was not named origin.
  @mc
  Scenario: Default branch detection uses the sole remote even when it is not named origin
    Given a repository has a single remote named "github" whose default branch is "trunk"
    When the MC reads git status for the repository
    Then the default branch is detected as "trunk" from "github" rather than guessing "main" or "master"

  # Upstream #30059: clicking Pull waited behind queued background status fetches for other open
  # repositories instead of claiming its own queued fetch and starting immediately.
  @mc
  Scenario: Pulling a repository does not wait behind queued background fetches for other repositories
    Given several repositories have background status fetches queued ahead of the active repository
    When the user triggers Pull on the active repository
    Then Pull claims its queued background fetch and starts immediately while still waiting if a fetch for the same repository is already running

  # Upstream #29619: after a remote branch was deleted and its tracking ref pruned, status still
  # reported an upstream with no divergence so Push returned "up to date" without republishing it.
  @mc
  Scenario: Pushing a branch whose remote branch was deleted republishes it
    Given a local branch previously tracked a remote branch that was deleted and pruned
    When the user pushes or runs Commit & push on that branch
    Then HAL-C2 treats the gone remote tracking branch as unpublished and pushes it to its configured remote again

  # Upstream #36786: when Push was disabled on a dirty worktree (either with no commits to push
  # or behind upstream), its tooltip wrongly blamed uncommitted local changes even though Push
  # works with uncommitted edits.
  @desktop @priority-low
  Scenario Outline: A disabled Push tooltip names the real blocker even with local uncommitted edits
    Given the branch has uncommitted local edits and <branch_state>
    When the user hovers over the disabled Push action
    Then the tooltip explains "<reason>" rather than asking to commit or stash local changes

    Examples:
      | branch_state                    | reason                    |
      | no local commits ahead          | no local commits to push  |
      | upstream commits behind         | branch is behind upstream |

  # Upstream #29845: on the default branch with unpushed commits and local edits, the confirmation
  # dialog for Push and Create PR offered "Check out feature branch & continue" even though the
  # server rejects feature-branch checkout for non-committing actions.
  @desktop
  Scenario Outline: Push and Create PR on the default branch disable "Check out feature branch & continue"
    Given the thread is on the default branch with unpushed commits and uncommitted local edits
    When the user opens the confirmation dialog for <action>
    Then "Check out feature branch & continue" is disabled with an explanation while continuing on the current branch remains available

    Examples:
      | action    |
      | Push      |
      | Create PR |
