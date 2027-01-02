# Sources:
#   https://github.com/pingdotgg/t3code/pull/39305
#   https://github.com/pingdotgg/t3code/pull/38182
#   https://github.com/pingdotgg/t3code/pull/32705
#   https://github.com/pingdotgg/t3code/pull/29651
#   https://github.com/pingdotgg/t3code/pull/34324
#   https://github.com/pingdotgg/t3code/pull/24473
#   https://github.com/pingdotgg/t3code/pull/24117
#   https://github.com/pingdotgg/t3code/pull/23999
#   https://github.com/pingdotgg/t3code/pull/15625
#   https://github.com/pingdotgg/t3code/pull/18862
#   https://github.com/pingdotgg/t3code/pull/22119
#   https://github.com/pingdotgg/t3code/pull/23242
#   https://github.com/pingdotgg/t3code/pull/28494
#   https://github.com/pingdotgg/t3code/pull/33695
#   https://github.com/pingdotgg/t3code/pull/31972
#   docs/user/source-control.md
#   docs/internals/consistency-action-names.md
#   apps/web/src/components/GitActionsControl.logic.ts (buildMenuItems, resolveQuickAction)
#   apps/web/src/components/GitActionsControl.tsx
#   apps/web/src/shell/ShellGitBridge.tsx
#   apps/web/src/hooks/useGitActions.ts (the reasons an action is unavailable)
#   packages/contracts/src/shell.ts (ShellGitState, git.quick, git.menu, git.refresh, git.publish)
#   packages/qml/HalC2/Bricks/GitActions.qml
#   apps/desktop-qt/src/native/GitController.cpp (the desktop's recommended action and menu, results, init)
#   apps/server-ex/lib/hal_c2/vcs.ex (vcs.init)
#   apps/server-ex/lib/hal_c2/web/socket.ex (the error while a cluster member is offline)
#   apps/tui/src/gitActions.logic.ts (resolveGitQuickAction, buildGitMenuItems, buildGitPanelActions)
#   apps/tui/src/components/RightPanel.tsx
#   https://github.com/pingdotgg/t3code/pull/34788

Feature: Recommended git action and the git menu
  Next to every thread sits one recommended git action for the state the checkout is in,
  plus a menu with commit, push and pull request, each explaining why it is unavailable.

  Background:
    Given a connected environment with a thread in the git project "shop"

  @desktop @tui
  Scenario Outline: The recommended action follows the checkout
    Given the checkout <state>
    When the user looks at the thread's git actions
    Then the recommended action is "<action>"

    Examples:
      | state                                                          | action            |
      | has uncommitted changes and no remote                          | Commit            |
      | has uncommitted changes on the default branch                  | Commit & push     |
      | has uncommitted changes on a branch with an open pull request  | Commit & push     |
      | has uncommitted changes on a feature branch with a remote      | Commit, push & PR |
      | has commits on a feature branch with no upstream               | Push & create PR  |
      | is behind its upstream                                         | Pull              |
      | is ahead of its upstream with an open pull request             | Push              |
      | is pushed and ahead of the default branch with no pull request | Create PR         |
      | is up to date with an open pull request                        | View PR           |

  # Upstream #24117: a dirty branch behind its upstream was offered a commit and push whose push could not fast-forward.
  @shared @backlog-mobile
  Scenario Outline: Uncommitted changes on a branch behind its upstream recommend only a commit
    Given the checkout has uncommitted changes on <branch> that is behind its upstream
    When the user looks at the thread's git actions
    Then the recommended action is "Commit"

    Examples:
      | branch                                 |
      | the default branch                     |
      | a branch with an open pull request     |
      | a feature branch with a remote         |

  # The MC decides: a push from behind its upstream cannot fast-forward, so the commit's
  # result carries no Push action for any client to show.
  @mc
  Scenario: A commit on a branch behind its upstream offers no Push
    Given "feature/tax" has uncommitted changes and is behind its upstream
    When the user commits the changes
    Then the commit is made and the result offers no Push

  @desktop @tui
  Scenario Outline: The recommended action is withheld with a reason
    Given the checkout <state>
    When the user looks at the thread's git actions
    Then the recommended action is unavailable
    And the reason given is "<reason>"

    Examples:
      | state                                    | reason                                                  |
      | is running another git action            | Git action in progress.                                 |
      | has no status yet                        | Git status is unavailable.                              |
      | has diverged from its upstream           | Branch has diverged from upstream. Rebase/merge first.  |
      | is up to date with nothing to do         | Branch is up to date. No action needed.                 |
      | has no upstream and no local commits     | No local commits to push.                               |

  @desktop @tui
  Scenario: A detached checkout only allows committing
    Given the checkout is on a detached HEAD with changes
    When the user looks at the thread's git actions
    Then pushing and opening a pull request are unavailable
    And the user is told to create and check out a branch first

  @desktop
  Scenario: A repository without a remote recommends publishing it
    Given the checkout has commits and no remote
    When the user looks at the thread's git actions
    Then the recommended action is "Publish repository"
    And the git menu offers only committing and publishing

  # Upstream #22119: a branch in a repository whose only remote is "github" was offered
  # "Publish repository" and no Push or Create PR.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A repository whose only remote is not called origin can push and open pull requests
    Given the checkout's only remote is "github"
    And the checkout is on a branch with commits that were never pushed
    When the user looks at the thread's git actions
    Then the git menu offers pushing and creating a pull request
    And "Publish repository" is not recommended

  @tui
  Scenario: Publishing a repository from the terminal client
    Given the checkout has commits and no remote
    When the user publishes the repository from the terminal client
    Then the terminal client guides provider, repository, visibility and protocol in place

  @tui
  Scenario: Publishing is explained as unavailable in the terminal client
    Given the checkout has commits and no remote
    When the user looks at the thread's git actions in the terminal client
    Then publishing is unavailable
    And the reason given is "Repository publishing is not available in the TUI yet."

  @desktop @tui
  Scenario Outline: A menu entry that cannot run says why
    Given the checkout <state>
    When the user opens the git menu
    Then "<entry>" is unavailable because "<reason>"

    Examples:
      | state                                     | entry     | reason                                |
      | has no uncommitted changes                | Commit    | No uncommitted changes.               |
      | is behind its upstream                    | Push      | Pull or rebase before pushing.        |
      | is behind its upstream                    | Create PR | Pull or rebase before creating a PR.  |
      | has uncommitted changes                   | Create PR | Commit changes before creating a PR.  |

  # Upstream #15625: unrelated local files no longer block a pull request for what the branch
  # already committed. The "Create PR" row above then holds only for a branch with nothing
  # committed of its own.
  @mc @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A pull request can be created from committed work while other files are changed
    Given a feature branch with commits of its own and staged, unstaged and untracked files besides
    When the user creates a pull request
    Then the pull request holds the branch's commits, and its title and description are written from them
    And the staged, unstaged and untracked files are left as they were

  # Upstream #28494: squash and rebase merges land new commits, so a merged branch still counted
  # its own commit as unpushed and offered "Push & create PR", which then failed.
  @mc @priority-high
  Scenario Outline: A branch whose pull request was <merged> offers nothing to ship
    Given the branch's pull request was <merged> into the default branch
    And the branch has no commits since the pull request's head and no changed files
    When a client reads the branch's remote status
    Then the branch has nothing to push and nothing to include in a pull request
    But a commit added after the merge is counted again

    Examples:
      | merged         |
      | squash-merged  |
      | rebase-merged  |

  # The shell's git bridge words these itself (apps/web/src/hooks/useGitActions.ts).
  @backlog @desktop @priority-high
  Scenario Outline: The shell's git menu names why pushing or creating a pull request cannot run
    Given the checkout <state>
    When the user opens the git menu
    Then "<entry>" is unavailable because "<reason>"

    Examples:
      | state                         | entry     | reason                                                        |
      | has uncommitted changes       | Push      | Commit or stash local changes before pushing.                 |
      | is on a detached HEAD         | Push      | Detached HEAD: check out a branch before pushing.             |
      | has no upstream and no origin | Push      | Add an "origin" remote before pushing.                        |
      | has nothing to push           | Push      | No local commits to push.                                     |
      | has nothing to include        | Create PR | No local commits to include in a PR.                          |
      | has no origin remote          | Create PR | Add an "origin" remote before creating a PR.                  |

  @desktop @tui
  Scenario: Opening the pull request of the branch
    Given the checkout's branch has an open pull request
    When the user chooses to view the pull request
    Then the pull request opens on its host

  # hal-c2 #3476: GitLab writes a merge request `!42`, not `#42`.
  @desktop
  Scenario: The badge of a GitLab merge request is named as GitLab writes it
    Given the checkout's branch has an open merge request on GitLab
    Then the composer's pull request badge reads "!42"

  # hal-c2 #3476.
  @tui
  Scenario: The terminal client names a GitLab merge request as GitLab writes it
    Given the checkout's branch has an open merge request on GitLab
    When the user looks at the source control panel
    Then the panel names it "PR !42"

  @tui
  Scenario: The terminal client copies the pull request link
    Given the checkout's branch has an open pull request
    When the user activates "View PR" with the keyboard in the terminal client
    Then the pull request link is copied

  @desktop
  Scenario: Opening the git menu refreshes status
    Given the checkout changed outside HAL-C2 a moment ago
    When the user opens the git menu
    Then the menu reflects the checkout as it is now

  @desktop @mobile @tui @backlog-mobile
  Scenario Outline: The actions use the host's own name for a pull request
    Given the project's primary remote is on <host>
    When the user opens the git menu
    Then the pull request entry is called "<name>"

    Examples:
      | host   | name                 |
      | GitHub | Create PR            |
      | GitLab | Create MR            |

  # Upstream #23999: GitLab merge requests were called "pull request" and "PR" almost everywhere.
  @backlog @desktop @mobile @tui
  Scenario Outline: A GitLab merge request is called one wherever it is the only one shown
    Given the thread is linked to a GitLab merge request
    When the user looks at <surface>
    Then it says "merge request" or "MR", not "pull request" or "PR"

    Examples:
      | surface                                       |
      | the linked merge request's row and badge      |
      | the merge request's details and review controls |
      | the result of a git action                    |
      | a merge request referenced in the composer    |

  # Upstream #23999: pages about every host keep the term pull requests where the host does.
  @backlog @desktop @mobile @tui @priority-low
  Scenario: Pages about every host's pull requests keep calling them pull requests
    Given one project is on GitHub and another on GitLab
    When the user opens the pull requests page
    Then the page and its rows are titled "Pull requests"

  @backlog @mobile @priority-high
  Scenario: Running the recommended action from the phone
    Given the checkout has uncommitted changes on a feature branch with a remote
    When the user runs the recommended git action from the phone
    Then the changes are committed, pushed and a pull request is opened

  # Upstream #38182: the phone called a pushed branch with no pull request up to date and offered nothing.
  @backlog @mobile
  Scenario: The phone offers a pull request for a branch that is already pushed
    Given the checkout is clean and pushed, and ahead of the default branch with no pull request
    When the user looks at the thread's git actions on the phone
    Then the recommended action is "Create PR"
    And on the default branch it is not offered

  @desktop
  Scenario: A new pull request can be viewed from its result
    Given the checkout has uncommitted changes on a feature branch with a remote
    When the user runs the recommended action
    And the user chooses "View PR" on the toast "Created PR #42"
    Then the browser opens "https://github.com/acme/shop/pull/42"

  # Upstream #23242: a pull request whose lookup failed right after it was opened was reported as
  # a failed action; it is now reported as created, without its link.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A pull request whose lookup fails after it opens is reported as created
    Given the checkout has commits on a feature branch with a remote
    And the host fails to list pull requests once the new one is opened
    When the user creates a pull request
    Then the action is reported as having created a pull request for "feature/tax"
    And no link to it is offered

  # Upstream #32705: work that had already reached the remote was reported as "Action failed" when
  # another program held git's index for the status read that followed.
  @mc @shared @backlog
  Scenario Outline: <Action> that went through is reported as done when the status after it cannot be read
    Given the checkout has work on "feature/tax" to share
    And another program locks git's index as soon as the push lands
    When the user runs "<action>"
    Then the action is reported as having pushed to "feature/tax"
    And a pull request it opened is still linked

    Examples:
      | Action                      | action            |
      | A push                      | Push              |
      | A commit and push           | Commit & push     |
      | A commit, push and new PR   | Commit, push & PR |

  @desktop
  Scenario: An action with nothing to do says why
    Given the checkout is up to date with nothing to do
    When the user runs the recommended action
    Then the user sees an "info" toast "Commit" saying "Branch is up to date. No action needed."

  @desktop
  Scenario: Initializing Git
    Given the checkout is not a repository
    And the git actions offer to initialize Git
    When the user initializes Git
    Then the checkout is a repository

  @desktop
  Scenario: A refused initialization is reported
    Given the checkout is not a repository
    And the MC refuses to initialize Git with "Permission denied"
    When the user initializes Git
    Then the user sees an "error" toast "Git initialization failed" saying "Permission denied"

  @desktop
  Scenario: A machine that is offline says why its git actions cannot run
    Given the MC is clustered with "mc-c", which serves "env-c"
    And "env-c" has the thread "t7" titled "Deploy" in "shop" on the branch "feature/tax"
    And "env-c" becomes unreachable
    When the user goes to "env-c:t7"
    Then the git actions say "MC unavailable: noconnection"
    When "env-c" is reachable again
    Then the git actions are available again

  @shared @backlog-desktop @backlog-mobile
  Scenario: Git actions run on the thread the user switched to
    Given the thread "Deploy" works in the worktree on "feature/tax"
    And the thread "Docs" works in the worktree on "feature/docs"
    When the user goes from "Deploy" to "Docs" and runs "Commit, push & PR"
    Then the commit, push and pull request are made in the "feature/docs" worktree
    And its progress and result are shown on "Docs"

  # Upstream #39305: the message of a commit that failed was filled in for another checkout.
  @backlog @shared
  Scenario: The message of a failed commit stays with its checkout
    Given a commit with the message "Describe tax" failed in the "feature/tax" worktree
    When the user goes to the thread "Docs" and starts a commit
    Then the commit message for the "feature/docs" worktree is empty
  # Upstream #24473: a commit waiting on its generated message resumed on a branch another
  # client had switched to, and Commit & push pushed that branch.
  @mc @priority-high
  Scenario Outline: A commit action and a branch change in the same checkout wait for each other
    Given two clients share a checkout on "feature/tax"
    When one client runs "<action>" and the other <change> before it finishes
    Then the commit, and any push and pull request, are made on "feature/tax"
    And the other client's change happens once the action has finished

    Examples:
      | action            | change                           |
      | Commit            | switches the checkout to "main"  |
      | Commit & push     | switches the checkout to "main"  |
      | Commit, push & PR | checks out pull request 42 there |

  # Upstream #24473: the other way round, a commit that arrives during a switch waits for it.
  @mc @priority-high
  Scenario: A commit started during a branch switch lands on the switched-to branch
    Given one client is checking out pull request 42 in the project's folder
    When another client runs "Commit" before the checkout finishes
    Then the commit starts once the checkout has finished
    And it lands on the pull request's branch

  # Upstream #33695: Commit, push & PR on the base branch pushed the base into itself.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Commit, push and open a pull request refuses on the base branch
    Given the thread's checkout is on "main", the repository's base branch
    When the user runs Commit, push & PR
    Then nothing is pushed and no pull request is opened
    And the user is told to work on another branch first
  # Upstream #31972: on a clean branch up to date with its upstream, the git actions menu
  # opened with every action disabled.
  @backlog @desktop @priority-low
  Scenario: The git actions menu does not open when nothing in it can be used
    Given the thread's branch is clean and up to date with its upstream
    Then the git actions menu is disabled
    But it opens when it has a note to show, such as a detached HEAD or a branch behind its upstream
  # Upstream #29651: an action that failed partway left the git panel showing the state from
  # before it, though a commit or a branch had already been made.
  @mc
  Scenario: A git action that fails partway refreshes the git status
    Given "Commit & push" commits and then the push is rejected
    When the action fails
    Then the git status is read again and shows the new commit
    And the push's failure is reported


  # Upstream #34324: Git remote URLs containing spaces were dropped when listing or ensuring remotes.
  @mc
  Scenario: Git remote URLs containing spaces are preserved
    Given a repository has a remote whose URL is a path containing spaces
    When the MC lists remotes or ensures that remote exists
    Then the remote's fetch and push URLs are preserved intact and the existing remote is reused


  # Upstream #34788: No project threads offered Initialize Git in the shared scratch root and
  # hid linked PR rows when there was no branch selector; Fix/Resolve also failed trying to open
  # a new No project checkout and merge confirmations used the scratch project's merge method.
  @backlog @desktop @priority-high
  Scenario: No project threads hide Git controls and act on linked pull requests in the thread
    Given a thread belongs to "No project" and has a linked pull request
    When the user opens the thread details card
    Then Initialize Git and other Git controls are not offered, and Git controls stay hidden until server config and project data finish loading
    And the linked pull request row is still shown without a branch selector
    When the user chooses Fix or Resolve on that pull request row
    Then the task is added to the current thread's composer telling the agent to check out or switch to the pull request branch rather than claiming a checkout was prepared
    And the merge confirmation uses merge settings from a project that holds the pull request's repository rather than an unrelated project

  Rule: Publishing a repository without a remote

    Background:
      Given the checkout has commits and no remote

    @desktop
    Scenario: Publishing pushes the branch to the new repository
      When the user runs the recommended action
      Then the publish dialog is open
      When the user publishes "acme/shop" as a private GitHub repository
      Then the MC published "acme/shop" to "origin" as private on github
      And the publish dialog is closed
      And the user sees a "success" toast "Published acme/shop" saying "Pushed feature/tax to origin."
      When the user chooses "Open repository" on the toast "Published acme/shop"
      Then the browser opens "https://github.com/acme/shop"

    @desktop
    Scenario: A refused publish keeps the dialog open with the reason
      Given the MC refuses to publish with "Repository already exists"
      When the user runs the recommended action
      And the user publishes "acme/shop" as a public GitHub repository
      Then the publish dialog says "Repository already exists"

    @desktop
    Scenario: A repository name needs its owner
      When the user runs the recommended action
      And the user publishes "shop" as a private GitHub repository
      Then the publish dialog says "Name the repository as owner/name."
      And nothing is published

    @desktop
    Scenario: Cancelling the dialog publishes nothing
      When the user runs the recommended action
      And the user cancels publishing
      Then the publish dialog is closed
      And nothing is published
