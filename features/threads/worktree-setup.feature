# Sources:
#   https://github.com/pingdotgg/t3code/pull/38163
#   https://github.com/pingdotgg/t3code/pull/36616
#   https://github.com/pingdotgg/t3code/pull/37811
#   https://github.com/pingdotgg/t3code/pull/37797
#   https://github.com/pingdotgg/t3code/pull/36379
#   https://github.com/pingdotgg/t3code/pull/31738
#   https://github.com/pingdotgg/t3code/pull/34452
#   https://github.com/pingdotgg/t3code/pull/14753
#   https://github.com/pingdotgg/t3code/pull/18443
#   https://github.com/pingdotgg/t3code/pull/17654
#   https://github.com/pingdotgg/t3code/pull/24775
#   https://github.com/pingdotgg/t3code/pull/29781
#   apps/server-ex/lib/hal_c2/worktree_setup.ex
#   apps/web/src/components/chat/WorktreeSetupCard.tsx
#   packages/contracts/src/rpc.ts (subscribeWorktreeSetup, worktreeSetup.cancel)
#   apps/mobile/src/features/threads/worktree-setup-card.tsx (Work locally, background setup script, output tail)
#   apps/mobile/src/features/threads/worktree-setup-state.ts
#   packages/client-runtime/src/worktreeSetup.ts (which setup the conversation shows)
#   https://github.com/pingdotgg/t3code/pull/13673 (setup shell closes after a successful script)
#   https://github.com/pingdotgg/t3code/pull/34781
#   https://github.com/pingdotgg/t3code/pull/34813
#   https://github.com/pingdotgg/t3code/pull/23618
#   https://github.com/pingdotgg/t3code/pull/34894

Feature: Preparing a new thread's worktree
  A thread started in a new worktree waits while the worktree is made and the project's
  setup script runs. The user can watch the steps and cancel before the agent starts.

  Background:
    Given the project "shop" has a setup script
    And the user started the thread "Cart totals" in a new worktree from "main"

  @mc
  Scenario: The worktree is prepared in steps before the agent starts
    When the environment prepares the worktree
    Then it fetches "main" when asked, checks out the worktree and runs the setup script
    And the agent starts only after those steps finish

  @mc
  Scenario: A new worktree starts on a temporary branch that is renamed later
    When the worktree is checked out
    Then it is on a temporary branch
    And the branch is renamed from the first message in the background

  @mc
  Scenario: Clients see each step of the setup as it happens
    Given a client is watching the setup of "Cart totals"
    When the setup moves from checkout to the setup script
    Then the client sees the new step and the last lines of its output

  @mc
  Scenario: Cancelling the setup removes the worktree
    Given the setup script is still running
    When the user cancels the setup
    Then the worktree is removed
    And the thread's first run is cancelled

  # Upstream #18443: cancelling the setup stops the background branch rename before the
  # worktree is removed, so the rename cannot land on a worktree that is gone.
  @mc
  Scenario: Cancelling the setup stops the branch rename first
    Given the temporary branch is still being renamed from the first message
    When the user cancels the setup
    Then the rename is stopped before the worktree is removed
    And the thread is left with no worktree and no renamed branch

  # Upstream #29781: the rollback removed the worktree but kept the branch it had created, and
  # the leftover name pushed the next launch to a "-1" suffix.
  @mc
  Scenario Outline: A setup that is <ended> deletes the branch it created
    Given the setup created a new branch for "Cart totals"
    When the setup is <ended> before the agent starts
    Then the worktree and the branch it created are both removed
    And a branch the user already had is never deleted

    Examples:
      | ended     |
      | cancelled |
      | failed    |

  @mc
  Scenario: The setup cannot be cancelled once the agent has started
    Given the agent has started working in "Cart totals"
    When the user tries to cancel the setup
    Then the setup is not cancelled

  @mc
  Scenario: Setup progress is not kept across a restart
    Given the worktree for "Cart totals" was prepared
    When the environment restarts
    Then "Cart totals" shows no setup progress

  @mc
  Scenario Outline: A step that is not needed is skipped
    Given <situation>
    When the environment prepares the worktree
    Then the <step> step is shown as skipped
    And the remaining steps still run

    Examples:
      | situation                                         | step         |
      | the user did not ask to start from origin         | fetch        |
      | the project has no "origin" remote                | fetch        |
      | the project has no script to run on new worktrees | setup script |

  @mc
  Scenario: The worktree starts from the local branch when origin lacks it
    Given the user asked to start from origin
    And "origin" has no branch "main"
    When the environment prepares the worktree
    Then the worktree starts from the local "main"

  @mc
  Scenario: A branch the user named is used as is
    Given the user named the branch "feature/cart-totals" for the new worktree
    When the worktree is checked out
    Then it is on "feature/cart-totals"
    And the branch is not renamed later

  @mc
  Scenario: The setup script runs in the thread's setup terminal
    When the setup script starts
    Then it runs in the worktree in a terminal named "setup" on "Cart totals"
    And the user can open that terminal to follow it

  # Upstream #24775: a shell startup prompt (an rc file asking to install a tool) read the typed
  # setup command as its answer, and setup hung on "Setup Worktree".
  @mc @priority-high
  Scenario: The setup script is typed only once the setup shell is ready for a command
    Given the user's shell startup asks "Do you want to install it? answer [y/N]"
    When the setup script starts
    Then the setup command is not typed while that question is open
    And the setup output shows the question, and the user can open the setup terminal to answer it
    When the user answers the startup question
    Then the setup script runs and its completion is reported

  # Upstream #24775: a setup shell that exits while starting runs nothing.
  @mc
  Scenario: A setup shell that exits while starting runs nothing
    Given the setup shell exits before it is ready for a command
    When the setup script was about to start
    Then nothing is typed and the setup reports no exit code

  @mc
  Scenario: The setup script knows where the project and the worktree are
    Given the setup script records "HAL_C2_PROJECT_ROOT" and "HAL_C2_WORKTREE_PATH"
    When the environment prepares the worktree
    Then the setup script saw the project folder and the new worktree

  @mc
  Scenario: A setup script that must finish first stops the thread when it fails
    Given the setup script must finish before the agent starts
    When the setup script exits with 1
    Then the setup fails with "Setup script exited with 1."
    And the agent does not start

  # Upstream #13673: an idle setup shell closes once its script succeeds, so a finished setup leaves no terminal behind.
  # A failed script already keeps its shell open for the error (apps/server-ex/lib/hal_c2/worktree_setup.ex await_script),
  # so that path is not ledgered as new behaviour here.
  @mc
  Scenario: A setup script that succeeds closes its idle setup terminal
    Given the setup script ran in the terminal "setup" and exited with 0
    Then the "setup" terminal is closed

  @mc
  Scenario: A setup script that runs alongside the agent does not stop it when it fails
    Given the setup script runs alongside the agent
    When the setup script exits with 1 after the agent started
    Then the setup script step is shown as failed with "exited with 1"
    And the agent keeps working in "Cart totals"

  @mc
  Scenario Outline: The setup fails when a step cannot happen
    Given <problem>
    When the environment prepares the worktree
    Then the setup fails with a message starting "<message>"
    And the thread's first run fails

    Examples:
      | problem                            | message                           |
      | the worktree cannot be created     | Could not create the worktree:    |
      | the setup script cannot be started | Could not start the setup script. |
      | the agent cannot be started        | The agent could not start:        |

  @desktop @mobile @backlog-mobile
  Scenario: The user reads the setup details from the conversation
    Given the setup of "Cart totals" failed
    When the user opens the setup details
    Then the user sees why the setup failed and the steps that ran

  @desktop @mobile @backlog-mobile
  Scenario Outline: The conversation shows how the setup is going
    Given the setup of "Cart totals" <state>
    When the user looks at "Cart totals"
    Then the conversation says "<label>"

    Examples:
      | state                                         | label                               |
      | is still running                              | Setting up worktree…                |
      | finished                                      | Worktree ready                      |
      | made the worktree but its setup script failed | Worktree ready, setup script failed |
      | failed                                        | Worktree setup failed               |
      | was cancelled                                 | Worktree setup cancelled            |

  @desktop @mobile @backlog-mobile
  Scenario: The user retries a setup that failed
    Given the setup of "Cart totals" failed
    When the user chooses to retry the setup
    Then the MC is asked to run the setup again

  # Upstream #14753: after a failed worktree setup the composer lost its bottom toolbar.
  @backlog @shared @priority-low
  Scenario: The composer keeps its controls after a setup fails
    Given the setup of "Cart totals" failed
    When the user looks at "Cart totals"
    Then the composer still offers its model picker and send button

  @desktop @mobile @backlog-mobile
  Scenario: A setup that failed once the agent was starting cannot be retried
    Given the setup of "Cart totals" failed as its agent started
    When the user looks at "Cart totals"
    Then the conversation offers no retry

  # Legacy: packages/client-runtime/src/worktreeSetup.ts (resolveVisibleWorktreeSetup)
  @backlog @desktop @mobile @priority-low
  Scenario: A setup that went cleanly leaves the conversation once the agent is replying
    Given the setup of "Cart totals" finished with every step done
    When the agent starts replying in "Cart totals"
    Then the conversation no longer shows the setup
    But a setup that failed, or whose script failed, or that was cancelled, stays shown

  # Legacy: packages/client-runtime/src/worktreeSetup.ts (resolveVisibleWorktreeSetup)
  @backlog @desktop @mobile @priority-low
  Scenario: The setup is history once the user sends a follow-up
    Given the setup of "Cart totals" failed
    When the user sends another message in "Cart totals"
    Then the conversation no longer shows the setup
    And a setup that is still running is always shown

  # Legacy: packages/client-runtime/src/worktreeSetup.ts (findRecordedWorktreeSetup)
  @backlog @desktop @mobile
  Scenario: A reopened conversation shows the setup the MC recorded
    Given the setup of "Cart totals" is still running
    When the user opens "Cart totals" from another client
    Then that client shows the setup as running
    And follows its steps live until it settles

  @backlog @mobile
  Scenario: The user gives up on the worktree and works in the project folder instead
    Given the setup of "Cart totals" is still running and the agent has not started
    When the user chooses to work locally from the setup details
    Then the setup is cancelled
    And the first message of "Cart totals" is sent again to work in the project folder itself

  # Upstream #37811: the setup's own header above the working line is gone on the phone too.
  # Upstream #37797: the running setup rides on the turn's own working line, so there is one working line and not two.
  @backlog @mobile
  Scenario: A setup script that keeps running after the agent started is still reachable
    Given the agent of "Cart totals" started while the setup script is still running
    Then the conversation says how long the agent has been working
    And the user can open the setup progress by naming the script that is still running

  # Upstream #37811: after the hand-off a failed setup script is one line under the message that started the thread.
  @mobile @desktop @backlog @priority-low
  Scenario: A setup script that fails while the agent works is one line under the first message
    Given the agent of "Cart totals" started while the setup script is still running
    When the setup script fails after 16 seconds
    Then the conversation says "Worktree ready, setup script failed" and that it took 16 seconds, under the first message
    And opening that line shows the setup details
    And the agent's turn is not stopped

  @backlog @mobile @priority-low
  Scenario: The setup details show the last lines of the setup script's output
    Given the setup script of "Cart totals" is running or failed
    When the user opens the setup details
    Then the user sees the last few lines of the script's output

  @mc @shared @mobile @backlog-desktop @backlog-mobile @priority-high
  Scenario: A new worktree thread keeps its worktree when the agent starts
    Given a new worktree thread whose setup script runs alongside the agent
    When the agent starts its first turn
    Then the thread stays on its worktree and branch
    And the first turn completes

  @mc @shared @mobile @backlog-desktop @backlog-mobile @priority-high
  Scenario: A message sent while the worktree is being set up is queued
    Given a new worktree thread is still checking out its worktree or running a setup script it must wait for
    When the user sends a follow-up
    Then the follow-up is queued
    And it starts by itself after the first turn finishes

  # A cancel removes the worktree it made, so either way there is none to run in.
  @mc
  Scenario Outline: A follow-up queued during a setup that never made the worktree is held
    Given a follow-up is queued behind a worktree thread's setup
    When the setup <ends> before the worktree exists
    Then the follow-up is held instead of running in the project's own checkout

    Examples:
      | ends         |
      | is cancelled |
      | fails        |

  # Upstream #36616: Resume queue and Send now let a held follow-up run in the project's checkout.
  @mc @shared @backlog @priority-high
  Scenario Outline: <Releasing> after a failed worktree setup does not run the follow-up in the project's checkout
    Given a follow-up is held because its thread's worktree setup failed before the worktree existed
    When the user <releases> it
    Then the follow-up stays held
    And the user is told to retry the setup or choose where the thread works
    And once the setup succeeds or the user has chosen, the follow-up can run there

    Examples:
      | Releasing          | releases                    |
      | Resuming the queue | resumes the queue that holds |
      | Sending now        | sends now                   |

  @mc
  Scenario: Retrying a setup that never made the worktree lets its follow-up go on
    Given a follow-up is queued behind a worktree thread's setup
    And the setup fails before the worktree exists
    When the user retries the setup
    Then the follow-up goes after the first turn, in the new worktree

  # Upstream #34781: a new worktree thread started the agent before the generated branch rename
  # finished, so the agent ran on the temporary branch name.
  @mc
  Scenario: A new worktree thread's agent starts on its renamed branch
    Given the user starts a new worktree thread whose generated branch name is "fix/cart-rounding"
    When workspace preparation runs
    Then the branch rename completes before the agent's first turn starts on "fix/cart-rounding"

  # Upstream #34813: when renaming a new worktree's temporary branch failed, the thread kept the
  # temporary branch silently.
  @backlog @mc @shared @priority-low
  Scenario: A worktree thread whose branch rename fails posts a durable notice
    Given renaming a new worktree's temporary branch fails during workspace preparation
    When the thread proceeds on the temporary branch
    Then a durable "Branch not renamed" notice is posted in the thread

  # Upstream #36379: a draft opened during a clone adopts the discovered default branch.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A draft opened during a clone adopts the discovered default branch
    Given the user starts a new worktree draft while a repository is cloning
    When the clone finishes with staging as its default branch and the user sends
    Then the worktree starts from staging without asking for a base again

  # Upstream #31738: avoid worktree setup flash after editing first message.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Editing the first message leaves completed setup hidden
    Given the first turn in a new worktree finished
    When the user edits and resends its first message
    Then completed setup stays hidden throughout the replacement turn

  # Upstream #34452: a worktree launch from a missing base branch names the branch.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A failed worktree launch identifies the missing base branch
    When the user starts a new worktree thread from the missing branch "release-old"
    Then the launch error says the base branch "release-old" was not found

  # Upstream #23618: sending a fresh message after a stopped or failed worktree setup ran the
  # turn directly in the main project checkout instead of keeping the thread waiting for retry.
  @mc
  Scenario: A message sent after a stopped or failed worktree setup waits instead of running in the main checkout
    Given a new worktree thread's setup was stopped or failed before the worktree was ready
    When the user sends a fresh message in that thread
    Then the turn does not run in the project's main checkout
    And the thread stays waiting until the user retries worktree setup

  # Upstream #34894: if a worktree directory lost its .git checkout file on disk, sending a turn
  # failed instead of recreating the worktree, and archive cleanup risked removing non-git folders.
  @mc
  Scenario: Sending a turn recreates a worktree folder that lost its checkout while archive keeps non-git leftovers safe
    Given a worktree thread's folder on disk lost its ".git" checkout metadata
    When the user sends a turn in that thread
    Then the MC recreates the missing worktree checkout before running the turn
    And archiving a thread whose path is a non-git leftover folder does not delete that folder

  # Upstream #38163: Windows would not delete the emptied folder while a terminal or the agent was in it,
  # so every message to the thread failed.
  @mc @backlog
  Scenario: A worktree is made again on Windows while its folder is in use
    Given a worktree thread's folder on Windows holds only "node_modules" and a terminal is open in it
    When the user sends a turn in that thread
    Then the worktree is checked out again in that same folder and the turn runs
    And a folder that holds files of the user's own is still left alone
