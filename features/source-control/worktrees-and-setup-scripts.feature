# Sources:
#   https://github.com/pingdotgg/t3code/pull/37538
#   https://github.com/pingdotgg/t3code/pull/37267
#   https://github.com/pingdotgg/t3code/pull/37084
#   https://github.com/pingdotgg/t3code/pull/34065
#   https://github.com/pingdotgg/t3code/pull/35769
#   https://github.com/pingdotgg/t3code/pull/35718
#   https://github.com/pingdotgg/t3code/pull/25472
#   https://github.com/pingdotgg/t3code/pull/31882
#   https://github.com/pingdotgg/t3code/pull/31662
#   https://github.com/pingdotgg/t3code/pull/36760
#   https://github.com/pingdotgg/t3code/pull/32927
#   https://github.com/pingdotgg/t3code/pull/32934
#   https://github.com/pingdotgg/t3code/pull/27778
#   https://github.com/pingdotgg/t3code/pull/28373
#   https://github.com/pingdotgg/t3code/pull/25212
#   https://github.com/pingdotgg/t3code/pull/27815
#   https://github.com/pingdotgg/t3code/pull/15833
#   https://github.com/pingdotgg/t3code/pull/21032
#   https://github.com/pingdotgg/t3code/pull/11773
#   https://github.com/pingdotgg/t3code/pull/19411
#   https://github.com/pingdotgg/t3code/pull/14917
#   https://github.com/pingdotgg/t3code/pull/20079
#   https://github.com/pingdotgg/t3code/pull/15594
#   https://github.com/pingdotgg/t3code/pull/16167
#   https://github.com/pingdotgg/t3code/pull/16220
#   https://github.com/pingdotgg/t3code/pull/16231
#   https://github.com/pingdotgg/t3code/pull/13314
#   https://github.com/pingdotgg/t3code/pull/21099
#   https://github.com/pingdotgg/t3code/pull/18359
#   https://github.com/pingdotgg/t3code/pull/25700
#   https://github.com/pingdotgg/t3code/pull/26758
#   docs/user/source-control.md
#   packages/contracts/src/vcs.ts (VcsCreateWorktreeInput, VcsRemoveWorktreeInput)
#   packages/contracts/src/worktreeSetup.ts (WorktreeSetupSnapshot, stages, phases)
#   packages/contracts/src/worktreeMcp.ts (hal_c2_worktree_handoff, hal_c2_worktree_status, hal_c2_worktree_list)
#   packages/contracts/src/rpc.ts (vcs.createWorktree, vcs.removeWorktree, subscribeWorktreeSetup, worktreeSetup.cancel)
#   apps/server-ex/lib/hal_c2/vcs.ex (create_worktree, remove_worktree)
#   apps/server-ex/lib/hal_c2/worktree_setup.ex (temporary_branch, temporary?)
#   apps/server/src/orchestration-v2/ThreadLaunchService.ts (temporary branch rename)
#   packages/shared/src/git.ts (WORKTREE_BRANCH_PREFIX, isTemporaryWorktreeBranch)
#   apps/server-ex/lib/hal_c2/mcp/tools/projects.ex (hal_c2_worktree_handoff, hal_c2_worktree_status, hal_c2_worktree_list)
#   apps/web/src/components/BranchToolbarEnvModeSelector.tsx
#   apps/web/src/components/BranchToolbar.logic.ts (Previous worktree, worktree submodules)
#   apps/web/src/components/WorktreeBaseBranchPicker.tsx
#   apps/web/src/components/chat/WorktreeSetupCard.tsx
#   packages/qml/HalC2/Bricks/Composer.qml (checkout mode)
#   packages/contracts/src/shell.ts (workspace.envMode.set)
#   apps/desktop-qt/src/native/WorkspaceController.cpp (a new thread's checkout, the previous worktree)
#   apps/server/src/vcs/GitVcsDriverCore.ts (renameBranch, resolveAvailableBranchName)
#   apps/server/src/vcs/GitVcsDriverCore.ts (createWorktree: checkout progress, timeouts, base ref, folder name)
#   apps/server/src/project/ProjectSetupScriptRunner.ts, WorktreeSetupTracker.ts (output cleaning and caps)
#   https://github.com/pingdotgg/t3code/pull/23576
#   https://github.com/pingdotgg/t3code/pull/29645
#   https://github.com/pingdotgg/t3code/pull/23241
#   https://github.com/pingdotgg/t3code/pull/26601
#   https://github.com/pingdotgg/t3code/pull/34889
#   https://github.com/pingdotgg/t3code/pull/35121
#   https://github.com/pingdotgg/t3code/pull/34774
#   https://github.com/pingdotgg/t3code/pull/33687
#   https://github.com/pingdotgg/t3code/pull/29461
#   https://github.com/pingdotgg/t3code/pull/24604
#   https://github.com/pingdotgg/t3code/pull/23802

Feature: Worktrees and setup scripts
  A thread can start in its own worktree. The MC creates it from a base ref, runs the
  project's setup script, starts the agent, and shows each stage while it happens.

  Background:
    Given a connected environment with the git project "shop" whose default branch is "main"

  @desktop
  Scenario: Choosing a new worktree for a new thread
    Given the user is writing the first message of a new thread in "shop"
    When the user picks the new worktree checkout mode
    Then the thread will start in a worktree of its own instead of the project folder

  @desktop
  Scenario: Going back to the project folder
    Given the user picked the new worktree checkout mode for a new thread
    When the user picks the current checkout mode
    Then the thread will start in the project folder

  @tui @mobile
  Scenario: Choosing a new worktree from the terminal client and phone
    When the user starts a thread in a new worktree of "shop"
    Then the thread starts in a worktree of its own

  @desktop @mobile
  Scenario: Picking the base ref for a new worktree
    When the user starts a thread in a new worktree based on "release/2"
    Then the worktree starts from "release/2"

  # Upstream #23241: a base picked before the branch had loaded stayed at "main" (or a stale
  # branch); until the user edits it, the base now follows the branch the checkout is on.
  @shared @backlog-desktop @backlog-mobile
  Scenario: An untouched worktree base follows the branch once it loads
    Given the user is choosing a new worktree before the checkout's branch has loaded
    When the checkout's branch loads as "release/stable"
    Then the new worktree's base is "release/stable"

  # Upstream #23241: a base the user edited is kept, even cleared.
  @backlog @shared @priority-low
  Scenario: A worktree base the user edited is kept when the branch loads
    Given the user is choosing a new worktree before the checkout's branch has loaded
    And the user has cleared the base
    When the checkout's branch loads as "release/stable"
    Then the new worktree's base is still empty

  @mc
  Scenario: A new worktree is made under the HAL-C2 home by default
    When a worktree is created for the branch "feature/tax" with no path given
    Then it is made in the HAL-C2 home's worktrees folder under the repository and branch names

  @mc
  Scenario: Starting from origin fetches the base first
    Given the project starts worktrees from origin and "shop" has the remote "origin"
    When the user sends the first message of a thread in a new worktree
    Then the fetch stage runs before the files are checked out

  # Upstream #21032: a new worktree fetched origin even when its base branch tracks another
  # remote; it now fetches the base's own upstream, and a base that tracks nothing still uses origin.
  @mc
  Scenario: A new worktree starts from the remote its base branch tracks
    Given the project starts worktrees from origin and "shop" has the remotes "origin" and "upstream"
    And the base branch "main" tracks "upstream/main"
    When the user sends the first message of a thread in a new worktree from "main"
    Then "upstream/main" is fetched and the worktree starts from it

  # Upstream #21032: a base whose remote branch was deleted starts from the local branch.
  @mc @priority-low
  Scenario: A base whose remote branch is gone starts from the local branch
    Given the project starts worktrees from origin
    And the base branch "feature/tax" tracks a remote branch that was deleted
    When the user sends the first message of a thread in a new worktree from "feature/tax"
    Then the worktree starts from the local "feature/tax"
    And no stale remote-tracking ref is used

  @mc
  Scenario: A fetch that loses a ref race with another fetch is tried again
    Given the project starts worktrees from origin
    And a background fetch of "origin" holds "origin/main" while the worktree's fetch runs
    When git reports it could not update "refs/remotes/origin/main"
    Then the worktree's fetch is tried once more and the worktree is made
    And a lock failure that persists tells the user a local reference could not be updated

  # Upstream #25700: worktrees share one Git config, and parallel launches lost the race for its
  # lock: branches without worktrees, renames that failed, lost base records and upstreams.
  # The MC gives a new branch no upstream (a branch started from origin/main must not push to main),
  # so of upstream's records only the base is kept here.
  @mc @priority-high
  Scenario: Threads launched in new worktrees of one repository at once all get their worktrees
    Given the project starts worktrees from origin
    When 12 threads are launched in new worktrees of the project at the same moment
    Then each thread has its own worktree on its own branch
    And each branch records the base it started from
    And each temporary branch is renamed from its thread's first message

  @mc
  Scenario: Without a remote the fetch stage is skipped
    Given "shop" has no remote
    When the user sends the first message of a thread in a new worktree
    Then the fetch stage is reported as skipped

  @mc
  Scenario: The temporary branch is renamed from the first message
    When the user sends "Add tax to the cart" as the first message of a thread in a new worktree
    Then the worktree first sits on a temporary branch
    And the branch is renamed to a name the writer model derives from the message

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (resolveAvailableBranchName, renameBranch)
  @mc
  Scenario: A renamed temporary branch whose new name is taken gets a number
    Given the branch "feature/add-tax" already exists
    When the temporary branch of a new worktree is renamed to "feature/add-tax"
    Then the worktree's branch is "feature/add-tax-1"

  # Upstream #27815: with a branch named like the prefix, git refused every nested generated name
  # and the thread stayed on its temporary branch with only a logged warning.
  @mc
  Scenario Outline: A generated name blocked by a branch at its parent path is flattened
    Given the branch "<existing>" already exists
    When the temporary branch of a new worktree is renamed to "hal-c2/fix-login"
    Then the worktree's branch is "<result>"

    Examples:
      | existing                              | result               |
      | hal-c2                                | hal-c2-fix-login     |
      | hal-c2 and hal-c2-fix-login           | hal-c2-fix-login-1   |
      | hal-c2 and hal-c2-fix-login/child     | hal-c2-fix-login-1   |

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (resolveAvailableBranchName: 100 candidates)
  @mc
  Scenario: A rename that finds no free name fails and keeps the temporary branch
    Given "feature/add-tax" and the hundred numbered names after it already exist
    When the temporary branch of a new worktree is renamed to "feature/add-tax"
    Then the user is told no available branch name could be found for "feature/add-tax"
    And the worktree stays on its temporary branch

  @mc
  Scenario: A client that names the temporary branch itself gets it renamed too
    Given the client names the new worktree's temporary branch "hal-c2/42a5d641"
    When the user sends "Add tax to the cart" as the first message of a thread in a new worktree
    Then the worktree first sits on the temporary branch "hal-c2/42a5d641"
    And the branch is renamed to a name the writer model derives from the message

  @mc @backlog @priority-low
  Scenario: Subagents made before the temporary branch is renamed pick up the new name
    Given a thread in a new worktree delegated to two subagents while the worktree was on its temporary branch
    And one of the subagent threads is archived
    When the temporary branch is renamed to "feature/add-tax"
    Then the thread and both subagent threads record the branch "feature/add-tax"

  @mc @backlog @priority-low
  Scenario: A thread that moved off the worktree keeps its branch when the temporary branch is renamed
    Given a subagent recorded the new worktree's temporary branch
    And it was moved to another worktree before the rename
    When the temporary branch is renamed to "feature/add-tax"
    Then the subagent keeps the branch of the worktree it moved to

  # Upstream #35718: native subagents recheck the branch after a prefixed rename.
  @mc @backlog @priority-low
  Scenario: A provider's own subagent made on the temporary branch records the worktree's current branch
    Given the temporary branch of a new worktree was renamed to "feature/add-tax"
    When the provider starts its own subagent carrying the temporary branch from the turn's start
    Then the subagent thread records the branch "feature/add-tax" read from git

  @mc
  Scenario: A branch named "hal-c2" does not stop a new worktree
    Given "shop" has a branch named "hal-c2"
    When the user sends the first message of a thread in a new worktree
    Then the worktree is made on a temporary branch beside "hal-c2"

  @mc
  Scenario Outline: Setup reports each stage as it runs
    When the user sends the first message of a thread in a new worktree
    Then the setup reports the stage "<stage>" with its status

    Examples:
      | stage              |
      | Fetch base branch  |
      | Check out files    |
      | Run setup script   |
      | Start agent        |

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (createWorktree: onCheckoutProgress, parseGitCheckoutProgressLine)
  @mc
  Scenario: Checking out a large worktree reports how far it is
    Given "shop" is large enough that checking out its files takes a while
    When the user sends the first message of a thread in a new worktree
    Then the "Check out files" stage reports the share of files checked out as it grows
    And the stage ends at its full share when the checkout finishes

  # A launched thread's checkout has no time limit (launching-threads.feature, upstream
  # #23802), so these are the worktree the user creates by hand.
  @mc
  Scenario: A checkout stopped by the time limit leaves nothing behind
    Given git hangs on "shop" once its new worktree is made
    When the user creates a worktree for a new branch
    Then it fails when the limit stops git
    And neither the worktree nor its new branch is left in "shop"

  @mc
  Scenario: A checkout stopped while it is filling the worktree leaves nothing behind
    Given git is stopped on "shop" while it is still filling its new worktree
    When the user creates a worktree for a new branch
    Then it fails when the limit stops git
    And nothing is still writing where the worktree was
    And neither the worktree nor its new branch is left in "shop"

  # Upstream #28373: a worktree that git could not add, as when its folder already existed, left
  # its new branch behind, so a retry with the same name failed on the branch.
  @mc
  Scenario: A worktree git cannot add leaves no new branch behind
    Given the folder for the new worktree of "shop" already exists
    When the user sends the first message of a thread in a new worktree
    Then the setup fails with git's own error
    And the new branch is not left in "shop"
    And trying again with the same branch name is not refused for the branch

  # Upstream #27778: git commands whose errors the MC reads forced the C locale on the hooks they
  # ran, so a hook that needs UTF-8 failed only inside HAL-C2.
  @mc
  Scenario: A worktree's checkout hook runs in the user's locale
    Given "shop" has a post-checkout hook that fails unless the locale is UTF-8
    And the user's locale is UTF-8
    When the user sends the first message of a thread in a new worktree
    Then the hook passes and the worktree is ready
    And an existing branch of the same name is still reported as already existing

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (WORKTREE_ADD_TIMEOUT_MS, WORKTREE_REMOVE_TIMEOUT_MS)
  # A launched thread's own checkout has no deadline at all (launching-threads.feature,
  # upstream #23802); this is the worktree the user creates or removes by hand.
  @mc
  Scenario Outline: Creating and removing a worktree is given minutes, not seconds
    Given "shop" is so large that <action> takes <duration>
    When the user <request>
    Then the git command is not stopped by the usual 30 second limit
    And it is stopped only after 5 minutes

    Examples:
      | action                | duration  | request                             |
      | checking out files    | 2 minutes | creates a worktree for a new branch |
      | removing the worktree | 2 minutes | removes the worktree                |

  # Upstream #14917: Git for Windows refuses paths over 260 characters unless core.longpaths is
  # set, and a removal that fails partway strands the folder where nothing cleans it up.
  @mc @priority-low
  Scenario Outline: A worktree with long paths works on Windows whatever Git's long-path setting
    Given the MC runs on Windows and Git's long-path setting is <setting>
    And "shop" tracks a file whose path in the worktree is longer than 260 characters
    When the user <request>
    Then it succeeds
    And the user's Git configuration is unchanged

    Examples:
      | setting       | request                                               |
      | not set       | sends the first message of a thread in a new worktree |
      | not set       | removes the worktree                                  |
      | set to false  | removes the worktree                                  |

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (createWorktree: gh-merge-base)
  @mc
  Scenario: A new worktree's branch remembers the branch it started from
    Given a worktree is created for the new branch "feature/tax" based on "origin/dev"
    When the pull request for "feature/tax" is created
    Then it targets "dev"

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (createWorktree: sanitizedBranch)
  @mc
  Scenario: A branch with slashes gets a single folder name
    When a worktree is created for the branch "feature/tax/rates" with no path given
    Then its folder under the repository's name is "feature-tax-rates"
  # Upstream #25212: a long branch name made a folder past the filesystem's limit, so checkout failed.
  @mc
  Scenario: A long branch gets a short folder name of its own
    Given two branches of 280 characters that share their first 200
    When a worktree is created for each with no path given
    Then each folder name is 40 characters: the start of the branch and a hash of the whole name
    And the two folders differ
    And each branch keeps its full name

  # Upstream #25212: names cut short never split a character.
  @mc @priority-low
  Scenario: A long branch name is never cut through a character
    When a worktree is created with no path given for a long branch whose 40th character is an emoji
    Then its folder name holds whole characters only

  # Upstream #32934: "feat/a" and "feat-a", or two repositories with the same folder name, got the same worktree folder.
  @mc
  Scenario Outline: Worktrees whose folder names would match get folders of their own
    Given <first> and <second>
    When a worktree is created for each with no path given
    Then the two worktrees are made in different folders

    Examples:
      | first                                       | second                                              |
      | the branch "feat/a" of "shop"               | the branch "feat-a" of "shop"                       |
      | the branch "fix" of "~/work/app"            | the branch "fix" of "~/play/app"                    |
      | the branch "Fix" of "shop" on macOS         | the branch "fix" of "shop" on macOS                 |

  # Upstream #32927: new worktrees on a Mac took seconds to write every file, and their first status re-read them all.
  @backlog @mc @priority-low
  Scenario: On macOS a new worktree can be cloned from a cached checkout
    Given the MC runs on macOS and the user turned on cached checkouts for new worktrees
    And the MC keeps a recent checkout of "shop"
    When a worktree is created for "shop"
    Then it is cloned from the cached checkout without copying its files
    And it holds exactly what a plain worktree would
    And a case the cache cannot reproduce gets a plain worktree


  # Upstream #33687: new worktrees stopped registering the Init submodules stage and left checkout stuck at 100% while submodules downloaded.
  @mc
  Scenario: Submodule initialization is its own setup stage
    Given "shop" has submodules
    When the user sends the first message of a thread in a new worktree
    Then the setup reports the stage "Init submodules" with its status

  @mc
  Scenario Outline: Submodules follow the project's setting
    Given "shop" has nested submodules and the worktree submodules setting is <setting>
    When a worktree is created
    Then <result>

    Examples:
      | setting        | result                                                  |
      | recursive      | every submodule is initialized, nested ones included    |
      | top level only | only the top level submodules are initialized           |
      | skip           | no submodule is initialized                             |

  @mc
  Scenario: The setup script runs in the setup terminal
    Given "shop" has a setup script set to run when a worktree is created
    When the user sends the first message of a thread in a new worktree
    Then the script runs in the thread's "setup" terminal inside the new worktree

  # files/project-scripts-and-actions.feature holds a project without a setup script
  # skipping that stage.
  @mc
  Scenario: The setup script's latest output is shown while it runs
    Given "shop" has a setup script that prints many lines
    When the user sends the first message of a thread in a new worktree
    Then the setup script stage shows the last 5 lines of its output as it runs

  # Legacy: apps/server/src/project/ProjectSetupScriptRunner.ts (stripTerminalControl, OUTPUT_LINE_MAX_LENGTH), WorktreeSetupTracker.ts
  @mc
  Scenario Outline: Setup script output is shown as plain, short lines
    Given "shop" has a setup script that prints <output>
    When the user sends the first message of a thread in a new worktree
    Then the setup script stage shows <shown>

    Examples:
      | output                                                  | shown                                         |
      | colored text and cursor movements                       | the same text without the colors and movement |
      | a progress bar that redraws one line with carriage returns | each redraw as a line of its own           |
      | a single line of 1,000 characters                       | the first 400 characters of it                |
      | output that never ends a line                           | no more than the last few thousand characters kept in memory |

  # Legacy: apps/server/src/project/ProjectSetupScriptRunner.ts (wrapCommandForCompletion, completionSentinel)
  @mc
  Scenario Outline: The end of a setup script is noticed however the script is written
    Given "shop" has a setup script that <script>
    When the user sends the first message of a thread in a new worktree
    Then the setup script stage ends with the script's own exit status
    And nothing the script printed is taken for its end

    Examples:
      | script                                          |
      | ends with a comment line                        |
      | reads from its input until it is closed         |
      | prints a line that looks like a completion mark |
      | is a few lines long with a here-document        |
      | has a syntax error on its last line             |

  # Upstream #23576: the script's end was written for the configured shell, not the one that
  # started, so a fish fallback never saw its end and setup kept waiting.
  @mc
  Scenario Outline: The end of a setup script is noticed in the shell that actually started
    Given the environment's shell setting is <configured>
    And the shell that starts is <started>
    When the user sends the first message of a thread in a new worktree
    Then the setup script stage ends with the script's own exit status

    Examples:
      | configured                  | started                     |
      | a shell that is not there   | the system's fallback shell |

    # The runners have neither fish nor PowerShell.
    @backlog
    Examples:
      | configured                  | started                     |
      | "/usr/bin/fish --login"     | fish                        |
      | PowerShell by its full path | PowerShell                  |

  # Upstream #23576: cmd.exe cannot report a script's end.
  @mc
  Scenario: A setup script is refused when only cmd.exe starts
    Given the only shell that starts on the Windows environment is cmd.exe
    When the user sends the first message of a thread in a new worktree
    Then the setup script stage fails saying the shell is not supported
    And the idle setup terminal is closed

  # Legacy: apps/server/src/project/ProjectSetupScriptRunner.ts (observeTerminalCompletion), ThreadLaunchService.ts
  @mc
  Scenario: A setup terminal that is closed before the script finishes fails the setup script
    Given a setup script that must finish before the agent starts
    And its terminal is closed while it is still running
    When the setup stops waiting for it
    Then the setup fails with "Setup script exited with no exit code."
    And the agent does not start

  # The script is the shell's argument, as a line typed into a starting shell can be
  # read by whatever its startup runs.
  @mc
  Scenario: A shell startup that reads its input does not swallow the setup script
    Given a blocking setup script that writes a file
    And the shell's startup reads whatever is waiting on its input
    When the thread's worktree is prepared
    Then the setup finishes and the script wrote its file

  @mc
  Scenario: A setup script that never begins fails the setup
    Given a blocking setup script that writes a file
    And the shell's startup never finishes
    When the thread's worktree is prepared
    Then the setup fails with a message starting "The setup script did not start within"
    And the setup script stage says it did not start
    And the agent does not start
    And the setup can no longer begin behind the failure

  @mc
  Scenario: A background setup script that never begins does not stop the agent
    Given a background setup script that writes a file
    And the shell's startup never finishes
    When the thread's worktree is prepared
    Then the setup script stage says it did not start
    And the agent starts on the first message

  @mc
  Scenario: A setup script that has begun may take as long as it needs
    Given a setup script that must finish before the agent starts
    And a setup script has 3 seconds to begin
    When the thread's worktree is prepared
    And the script is still running after those 3 seconds
    Then the setup is still running

  @mc
  Scenario: Retrying a failed setup runs its script again in the same worktree
    Given a blocking setup script that fails until a file exists
    And the thread's setup failed on that script
    When the file exists and the user retries the setup
    Then the setup finishes in the same worktree
    And the conversation no longer shows the failure
    And the agent starts on the first message

  @mc
  Scenario: A thread that went on without its setup cannot retry it
    Given a blocking setup script that fails until a file exists
    And the thread's setup failed on that script
    When the user sends another message in that thread
    Then the setup is no longer tracked
    And retrying the setup is refused

  # Legacy: apps/server/src/project/ProjectSetupScriptRunner.ts (runForThread env: COLORTERM, NO_COLOR, FORCE_COLOR)
  # Other terminals advertise truecolour (terminal/sessions.feature). The MC already sets
  # NO_COLOR for the setup terminal (worktree_setup.ex) but still gives it COLORTERM "truecolor".
  @mc
  Scenario: A setup script's terminal, unlike the user's terminals, does not advertise colour
    Given "shop" has a setup script set to run when a worktree is created
    When the user sends the first message of a thread in a new worktree
    Then the script's terminal asks tools for plain output without colour
    And a tool that probes the terminal for truecolour does not wait for an answer

  # Legacy: apps/server/src/project/WorktreeSetupTracker.ts (clampText), packages/contracts/src/worktreeSetup.ts
  @mc
  Scenario Outline: A long setup detail or error is shortened before clients see it
    Given a setup stage reports a <kind> of 5,000 characters
    When a client reads the setup
    Then the <kind> is cut to <limit> characters and ends with an ellipsis

    Examples:
      | kind   | limit |
      | detail | 200   |
      | error  | 1,000 |

  @mc
  Scenario: A failing setup script that must finish first fails the setup
    Given the setup script must finish before the agent starts and it exits with 3
    When the user sends the first message of a thread in a new worktree
    Then the setup fails with "Setup script exited with 3."
    And the agent does not start

  @mc
  Scenario: A failing background setup script does not stop the agent
    Given the setup script runs in the background and it exits with 3
    When the user sends the first message of a thread in a new worktree
    Then the setup script stage is reported as failed
    And the agent still starts

  # Upstream #37538: a finished setup script was still shown as running while the branch was being named.
  @backlog @mc @shared
  Scenario: A background setup script's stage ends when the script does
    Given the setup script runs in the background and its worktree's branch is still being named
    When the setup script exits with 0
    Then the setup script stage is reported as done while the branch is still being named

  @mc
  Scenario: A worktree that cannot be created fails the setup
    Given the branch cannot be checked out into a new worktree
    When the user sends the first message of a thread in a new worktree
    Then the setup fails with a message starting "Could not create the worktree:"

  @mc
  Scenario: A checkout that fails partway leaves no branch behind
    Given the checkout of a new worktree in "shop" fails partway
    When the user sends the first message of a thread in a new worktree
    Then the setup fails with a message starting "Could not create the worktree:"
    And neither the worktree nor its new branch is left in "shop"

  # Upstream #11773: writing the new branch's base into git's config is optional; a locked config
  # no longer fails a worktree git already made.
  @mc
  Scenario: A locked git config does not fail a worktree git has made
    Given another program holds the lock on the git config of "shop"
    When the user sends the first message of a thread in a new worktree
    Then the thread starts in the new worktree
    And the branch's base is taken from the default branch when it is needed

  @mc
  Scenario: Cancelling setup before the agent starts
    Given a thread's worktree setup is still checking out files
    When the user cancels the setup
    Then what the checkout started is no longer running
    And the worktree is removed
    And neither the worktree nor its new branch is left in "shop"
    And the thread no longer points at a worktree
    And the setup is reported as cancelled

  @mc
  Scenario: Cancelling setup after its branch was named takes the named branch
    Given a thread's worktree setup is running its script after its branch was named
    When the user cancels the setup
    Then the branch "claude-branch" is not left in "shop"
    And neither the worktree nor its new branch is left in "shop"

  @mc
  Scenario: Cancelling setup just as its branch is renamed takes the named branch
    Given a thread's worktree setup has renamed its branch and not yet said so
    When the user cancels the setup
    Then the branch "claude-branch" is not left in "shop"
    And neither the worktree nor its new branch is left in "shop"

  @mc
  Scenario: Cancelling setup keeps a branch its script switched to
    Given a thread's setup script has switched its worktree to the branch "kept"
    When the user cancels the setup
    Then the branch "kept" is still in "shop"
    And neither the worktree nor its new branch is left in "shop"

  @mc
  Scenario: Cancelling setup while its branch is being named
    Given a thread's worktree setup is running its script while its branch is being named
    When the user cancels the setup
    Then the branch is no longer being named
    And neither the worktree nor its new branch is left in "shop"
    And the thread no longer points at a worktree
    And the setup is reported as cancelled

  # Upstream #37538: a writer model that never answered kept a new thread's agent from starting for three minutes.
  @backlog @mc @shared @priority-high
  Scenario: A branch name that does not come does not hold up the agent
    Given the model that names branches does not answer
    When the user sends the first message of a thread in a new worktree
    Then the agent starts on the temporary branch after at most 20 seconds
    And the user is told the branch was not renamed
    And the branch is not renamed later under the running agent

  @mc
  Scenario: Setup cannot be cancelled once the agent is starting
    Given a thread's worktree setup has reached the agent stage
    When the user cancels the setup
    Then the setup is not cancelled
    And the worktree stays

  @mc
  Scenario: An agent that cannot start fails the setup
    Given a thread's worktree is ready and its setup script finished
    And the thread's run cannot be released to the agent
    When the setup reaches the agent stage
    Then the setup fails with a message starting "The agent could not start:"

  @mc
  Scenario: A client that reconnects sees the setup where it is now
    Given a thread's worktree setup is running the setup script
    When the user's client drops and reconnects
    Then it receives the setup's current stages, not a replay

  @mc
  Scenario: Setup progress does not outlive the MC
    Given a thread's worktree setup finished
    When the MC restarts
    Then no setup progress is shown for that thread

  # Legacy: apps/server/src/project/WorktreeSetupTracker.ts (finish, FINISHED_RETENTION)
  @mc
  Scenario Outline: A stage still running when the setup ends is settled with it
    Given a thread's worktree setup is running a stage
    When the setup <ending>
    Then that stage is reported as "<status>"
    And stages that never started are left as they were

    Examples:
      | ending         | status  |
      | finishes       | done    |
      | fails          | failed  |
      | is cancelled   | skipped |

  # Legacy: apps/server/src/project/WorktreeSetupTracker.ts (FINISHED_RETENTION, begin)
  @mc
  Scenario: A finished setup stays readable for half a minute and a new one replaces it
    Given a thread's worktree setup finished
    When a client reads the setup 20 seconds later
    Then it sees the finished setup with its outcome
    When the thread starts another worktree setup
    Then clients see only the new setup from its first stage on

  @desktop @mobile
  Scenario: The setup card shows the base, branch and path
    When the user sends the first message of a thread in a new worktree
    Then the thread shows the worktree's base, branch and path with the stages
    And it reads "Worktree ready" once the agent starts

  # Upstream #37084: the phone showed a label above the composer first and the setup card elsewhere a moment later.
  # Upstream #37267: the setup shows its stages as pending from the start, so it does not grow.
  @backlog @mobile
  Scenario: The phone shows the worktree's setup in one place from the moment of sending
    Given a new task on the phone is to run in a new worktree
    When the user sends its first message
    Then the setup is shown under the message before the environment has reported a stage
    And the stages are filled in there, without the conversation moving, as the environment reports them

  @mc
  Scenario: Removing a worktree
    Given "feature/tax" has a worktree with no changes
    When the user removes that worktree
    Then its folder is gone and git no longer lists it

  @mc
  Scenario: Removing a worktree whose folder was already deleted
    Given the folder of the "feature/tax" worktree was deleted by hand
    When the user removes that worktree
    Then git forgets it without an error

  @mc
  Scenario: Forcing removal of a worktree with changes
    Given the "feature/tax" worktree has uncommitted changes
    When the user removes that worktree with force
    Then its folder is gone

  # Upstream #34065: git-annex replaces a worktree's ".git" file with a symlink to its admin
  # folder, and git then refuses to remove the worktree.
  @mc @backlog @priority-low
  Scenario: A worktree of a git-annex repository can be removed
    Given "feature/tax" has a worktree whose ".git" git-annex replaced with a symlink
    When the user removes that worktree
    Then its folder is gone and git no longer lists it
    But when it holds an untracked file the removal is refused and its annexed files still resolve

  # Upstream #15833: on Windows git can leave junctions behind after removing a worktree, and
  # they blocked making it again.
  @mc @priority-low
  Scenario: A worktree removed on Windows can be made again
    Given the MC runs on Windows and "feature/tax" has a worktree
    When the user removes that worktree
    Then no leftover links or empty folders remain where it was
    And a new worktree for "feature/tax" can be made in the same place
    And files found there are kept

  # Upstream #21099: removing a worktree on Windows followed its junctions and deleted what they
  # pointed to.
  @mc @priority-high
  Scenario: Removing a worktree on Windows never deletes what its links point to
    Given the MC runs on Windows and the "feature/tax" worktree holds a junction to a folder outside it
    When the user removes that worktree
    Then the folder the junction pointed to and its files are untouched

  # Upstream #21099: the cleanup keeps git's refusals.
  @mc @priority-high
  Scenario Outline: A worktree git refuses to remove on Windows is kept
    Given the MC runs on Windows and the "feature/tax" worktree <state>
    When the user removes that worktree without force
    Then the removal is refused and the worktree's files are kept

    Examples:
      | state                         |
      | is locked                     |
      | has uncommitted changes       |
      | has a populated submodule     |

  @desktop @mobile
  Scenario: Returning to the previous worktree
    Given the user just finished a thread in the worktree on "feature/tax"
    When the user starts a new thread in "shop"
    Then the user can pick the previous worktree on "feature/tax" for it

  @mc
  Scenario: The agent moves its thread into a new worktree
    Given the agent works in "shop" without a worktree
    When the agent hands the thread off to a new worktree on "feature/pay" with a continuation prompt
    Then the worktree is created and the thread points at it
    And the setup script is started
    And the agent continues in the worktree with the prompt

  @mc
  Scenario: A cloned repository's setup script waits until imported during agent handoff
    Given the agent works in "shop" without a worktree, and its hal-c2.json marks the setup script
    When the agent hands the thread off to a new worktree on "feature/pay" with a continuation prompt
    Then the handoff skips the setup script until it is imported

  @mc
  Scenario: The agent's new worktree waits for a branch's changed setup script to be imported
    Given the agent works in "shop" without a worktree, and its hal-c2.json marks the setup script
    And the branch "contrib" changes the setup script's command
    When the agent hands the thread off to a new worktree of "contrib"
    Then the handoff skips the setup script until it is imported

  @mc
  Scenario: A thread already in a worktree cannot be handed off again
    Given the thread already works in a worktree
    When the agent hands the thread off to a new worktree
    Then the handoff is refused as already in a worktree

  @mc
  Scenario: The agent asks where its thread is working
    Given the thread works in the worktree on "feature/tax"
    When the agent asks for its worktree status
    Then it learns it is attached, with the worktree path, branch and project root

  # Upstream #29645: once storage cleanup removed a thread's worktree, listing its branches said
  # the project had no repository and no branches.
  @mc
  Scenario Outline: The agent lists the branches of a thread whose worktree folder is out of reach
    Given the thread "t2" in "shop" worked in a worktree on "feature/tax"
    And its worktree folder <state>
    When the agent lists the branches and worktrees of "t2"
    Then <outcome>

    Examples:
      | state                                   | outcome                                                                 |
      | was removed by storage cleanup          | the branches of "shop" are listed from the project root                 |
      | cannot be looked at for lack of access  | the listing fails saying why, rather than listing from the project root |

  @desktop
  Scenario Outline: The workspace choice is named for what it is
    Given the user is writing the first message of a new thread in "shop" <where>
    When the user opens the workspace choice
    Then the choices are "<project>" and "New worktree"

    Examples:
      | where                      | project           |
      | in the project folder      | Current checkout  |
      | in an existing worktree    | Current worktree  |

  @desktop
  Scenario Outline: A thread that has started keeps its workspace
    Given a thread in "shop" has started <where>
    When the user looks at the thread's workspace
    Then it reads "<label>" and cannot be changed

    Examples:
      | where                     | label           |
      | in the project folder     | Local checkout  |
      | in a worktree             | Worktree        |

  @desktop
  Scenario: Several chosen models always get a worktree each
    Given the user chose two models for a new thread in "shop"
    When the user looks at the workspace choice
    Then it reads "New worktree" and cannot be changed
    And it says each model starts in its own worktree

  @desktop
  Scenario: The previous worktree is named after its branch
    Given the most recently used worktree of "shop" is on "feature/tax"
    When the user opens the workspace choice of a new thread
    Then it offers "Previous worktree (feature/tax)"

  @desktop
  Scenario: A previous worktree with no branch is just called the previous worktree
    Given the most recently used worktree of "shop" is on no branch
    When the user opens the workspace choice of a new thread
    Then it offers "Previous worktree"

  @desktop
  Scenario Outline: Some worktrees are not offered as the previous worktree
    Given the most recently used worktree of "shop" <situation>
    And an older thread in "shop" used another worktree
    When the user opens the workspace choice of a new thread
    Then the other worktree is offered as the previous worktree

    Examples:
      | situation                                          |
      | is the worktree the new thread is already in       |
      | belongs only to an archived thread                 |

  @desktop
  Scenario: No previous worktree is offered when there is none
    Given no thread in "shop" has used a worktree
    When the user opens the workspace choice of a new thread
    Then the choices are the current checkout and a new worktree only

  @desktop
  Scenario: The base of a new worktree can be started from origin
    Given the user chose a new worktree for a new thread in "shop"
    When the user opens the base picker
    Then it offers "Start from origin" with a switch for starting the worktree from origin
    And it explains this creates the worktree from the latest matching branch on origin instead of the local branch

  @desktop
  Scenario: The choice to start from origin belongs to the new thread
    Given "Start new worktrees from origin" is off in the settings
    When the user turns on "Start from origin" in a new thread's base picker
    Then that thread's worktree starts from origin
    And the setting stays off

  @desktop
  Scenario: A new worktree starts as the setting says, and the thread can differ
    Given "Start new worktrees from origin" is on in the settings
    When the user turns off "Start from origin" in a new thread's base picker
    Then that thread's worktree starts from the local branch
    And the setting stays on

  @desktop
  Scenario: A project that starts in a new worktree starts it as the setting says
    Given "Start new worktrees from origin" is on in the settings
    And the project's default workspace is a new worktree
    When the user opens a new thread in "shop"
    Then that thread's worktree starts from origin

  # A new worktree from origin starts on the default branch, not on whatever branch the project
  # folder has checked out, and that branch's pull request is not the new thread's.
  @desktop
  Scenario: A new worktree started from origin is based on the default branch
    Given the project is a Git repository
    And "Start new worktrees from origin" is on in the settings
    And the project's default workspace is a new worktree
    When the user opens a new thread in "shop"
    And the checkout's pull request is "https://example.test/shop/pull/7"
    Then the new thread's base reads "main" and no pull request is shown
    And the first turn works in a new worktree based on "main"
    And that thread's worktree starts from origin

  @mc @priority-low
  Scenario: A new worktree honors the submodule setting
    Given the submodule setting is "skip" and the project has no worktree script of its own
    When a worktree is created
    Then submodules are not initialized

  # Upstream #35718: temporary branches use the project's static prefix.
  @mc @priority-low
  Scenario Outline: A temporary worktree branch gets its name from the prefix
    Given <state>
    When a worktree thread is provisioned
    Then its temporary branch is <branch>
    And the background rename to a generated name still runs for it

    Examples:
      | state                                 | branch           |
      | no branch named after the prefix      | "<prefix>/<hex>" |
      | a local branch named exactly <prefix> | "<prefix>-<hex>" |

  # The clients' half is the worktree location field, in settings/storage.feature.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: The user chooses where new worktrees are created
    Given the worktree location setting holds an absolute path, including on another drive
    When a worktree is created
    Then it is at "<location>/<repo>/<branch>" and existing worktrees stay put
    And a path that is not absolute on the MC fails the creation, pointing to the setting
    And storage cleanup accepts both the default and the custom folder

  # Upstream #18359: a thread whose worktree was deleted could never start another turn.
  # Upstream #26758: a deleted thread branch is restored from its fetched copy before the project's
  # branch is used, and a detached project checkout no longer breaks the recovery.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario Outline: A thread whose worktree was deleted gets it back on its next message
    Given the thread "Fix checkout" worked in its own worktree on "feature/cart"
    And the worktree was deleted and <branch>
    When the user sends the next message in "Fix checkout"
    Then the worktree is made again <from>
    And the turn runs in it

    Examples:
      | branch                                                              | from                                                                                                   |
      | "feature/cart" still exists                                         | on "feature/cart"                                                                                      |
      | "feature/cart" was deleted but "origin/feature/cart" was fetched    | with "feature/cart" started from "origin/feature/cart"                                                 |
      | "feature/cart" was deleted too                                      | with "feature/cart" started from the project's current branch                                          |
      | "feature/cart" was deleted too and the project checkout is detached | with "feature/cart" started from the project's remote default branch, or its commit when there is none |

  # Upstream #18359: a thread whose worktree could not be made again stops before the agent starts.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A worktree that cannot be made again stops before the agent starts
    Given the thread "Fix checkout" lost its worktree and making it again fails
    When the user sends the next message in "Fix checkout"
    Then the agent is not started
    And the thread says it could not make the worktree again, naming the branch and the path and how to retry, without raw git output
    And the user can send again to retry

  # Each would only fail the same way, so the rest of the queue waits, as it does behind a usage limit.
  # A message sent now would wait behind them too, so the error says to resume the queue, not to send again.
  @mc
  Scenario: Messages queued behind a worktree that cannot be made again wait for the user
    Given the agent is working in the worktree of "Fix checkout" with two messages queued behind it
    And the worktree was deleted and making it again fails
    When the agent's turn ends
    Then the first queued message fails, saying the worktree could not be made and to resume the queue
    And the other one waits in the queue instead of starting
    And it starts once the worktree can be made and the user resumes the queue

  # Upstream #26601: git commands that timed out but ignored the stop signal held their slots,
  # and a worktree launch waited hours for an error git gives at once.
  @mc
  Scenario: Git commands stuck past their time limit do not hold up other git work
    Given eight git commands on "shop" ignore being stopped after their time limit
    When the user sends the first message of a thread in a new worktree
    Then the worktree is set up without waiting for the stuck commands
  # Upstream #34889: worktree creation failed with a buffer-limit error when a git hook or
  # checkout filter wrote more than 1 MiB to stdout or stderr; output is now truncated in place
  # while still streaming progress lines.
  @mc
  Scenario: Creating a worktree succeeds even when git hooks or filters write more than 1 MiB
    Given a repository has a git hook or checkout filter that emits more than 1 MiB of output
    When the MC creates a new worktree
    Then the command streams progress lines and truncates buffered output instead of failing with a buffer-limit error
    And the worktree is created cleanly

  # Upstream #35121: creating a new worktree failed when an auto-generated folder name collided
  # with an existing folder from an earlier worktree; auto-generated paths now append -2, -3, ...
  # while explicit paths still fail if occupied.
  @backlog @mc
  Scenario: Auto-generated worktree paths pick a numbered suffix when a folder already exists
    Given an auto-generated worktree folder name already exists on disk from an earlier worktree
    When the MC creates a new worktree with an auto-generated path
    Then it creates the worktree at a suffixed folder such as "-2" and leaves the existing folder untouched
    But creating a worktree at an explicit path that already exists still fails
  # Upstream #34774: on Windows, removing a watched worktree left fs.watch firing endless rename
  # events on the deleted git worktree directory, spinning the server until it hung.
  @mc
  Scenario: Removing a watched worktree ends its HEAD watch cleanly instead of spinning
    Given a client is viewing a thread in a worktree whose git HEAD directory is being watched
    When that worktree is removed on Windows or another platform
    Then the HEAD watch checks whether its git directory still exists and closes once it is gone
    And recreating a worktree at the same path starts a fresh watch on the next subscription

  # Upstream #35718: honor worktree prefixes when automatic naming fails.
  @backlog @mc @shared
  Scenario: Automatic naming failure preserves the project prefix
    Given the project uses the branch prefix "team/"
    When automatic naming of a new worktree fails
    Then the temporary branch name still starts with "team/"

  # Upstream #35769: restored worktrees find pushed thread work on a non-origin remote.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Recreating a worktree recovers pushed work from the primary remote
    Given a thread's worktree and branch are gone and its only remote is "upstream"
    When the user restores the worktree
    Then the branch starts at its pushed tip on "upstream"

  # Upstream #25472: setup scripts complete with shell line editors.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A Bash line editor lets worktree setup finish
    Given the worktree uses Bash with a multiline command editor enabled
    When its multiline setup script succeeds
    Then setup reports success and the waiting agent starts

  # Upstream #31662: parallel worktree launches no longer leave all but one branch on its t3/ name.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Parallel launches get distinct generated branch names
    Given three new worktrees in one repository start together
    When all three generate the available name "feat/search"
    Then the branches become "feat/search", "feat/search-1" and "feat/search-2" in some order

  # Upstream #31882: setup script output no longer shows stray bytes of escape sequences.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Setup output omits terminal control sequences
    Given a setup script uses cursor save and restore and curly underline formatting
    When the user reads its output
    Then only the progress text appears without stray digits or formatting codes

  # Upstream #29461: worktree setup and settle scripts hung when the setup terminal's shell was Nushell because of POSIX $? wrapping and line-editor timing.
  # The MC runs no settle script yet (files/project-scripts-and-actions.feature).
  @mc
  Scenario: A worktree setup script completes cleanly in Nushell
    Given the user's setup terminal shell is Nushell ("nu")
    When a worktree setup script runs
    Then the MC runs the script with Nushell-compatible exit-code reporting
    And the setup stage completes and reports the script's real exit code instead of hanging

  # Upstream #24604: fetching a remote base branch while creating a worktree timed out too
  # quickly on slow connections or large repositories.
  @mc
  Scenario: Slow remote base-branch fetches while creating a worktree have up to five minutes
    Given creating a worktree needs to fetch its remote base branch over a slow network
    When the fetch takes longer than a minute but finishes within five minutes
    Then the base-branch fetch completes and the worktree is created instead of timing out prematurely

  # Upstream #36760: cancelling a new worktree setup while its post-checkout hook was still
  # running left the unclaimed worktree registered and its new branch checked out.
  @mc
  Scenario: Cancelling worktree setup removes its unclaimed worktree and branch
    Given a new worktree setup is running a slow post-checkout hook before the caller claims the worktree
    When the user cancels the worktree setup
    Then the MC removes that invocation's unclaimed worktree registration and deletes its newly created branch without disturbing a competing process

  # hal-c2/hal-c2#2796: a setup found its folder free, and another process registered a
  # worktree there before the setup's own add; the cancel removed that worktree and branch.
  @mc
  Scenario: Cancelling worktree setup leaves a worktree another process registered in its folder
    Given another process registers a worktree in the folder a new worktree setup has just found free, on the branch the setup is about to make
    When the user cancels the worktree setup
    Then that process's worktree, its files and its branch are left as they were
