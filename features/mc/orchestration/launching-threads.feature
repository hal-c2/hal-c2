# Sources:
#   https://github.com/pingdotgg/t3code/pull/23932
#   https://github.com/pingdotgg/t3code/pull/28029
#   https://github.com/pingdotgg/t3code/pull/36499
#   https://github.com/pingdotgg/t3code/pull/31279
#   https://github.com/pingdotgg/t3code/pull/36268
#   https://github.com/pingdotgg/t3code/pull/31747
#   https://github.com/pingdotgg/t3code/pull/35117
#   https://github.com/pingdotgg/t3code/pull/30898
#   https://github.com/pingdotgg/t3code/pull/34279
#   https://github.com/pingdotgg/t3code/pull/29328
#   https://github.com/pingdotgg/t3code/pull/30802
#   https://github.com/pingdotgg/t3code/pull/29563
#   https://github.com/pingdotgg/t3code/pull/30721
#   https://github.com/pingdotgg/t3code/pull/23802
#   packages/contracts/src/rpc.ts (orchestration.launchThread)
#   packages/contracts/src/orchestrationV2.ts (thread.create, message.dispatch, prepared-run.release,
#     prepared-run.progress, prepared-run.fail, run.created, run.updated)
#   apps/server-ex/lib/hal_c2/orchestration.ex (launch_thread, decide_message, release_prepared,
#     fail_prepared)
#   apps/server-ex/lib/hal_c2/worktree_setup.ex
#   apps/server/src/orchestration-v2/ (launch and prepared run handling)
#   apps/server/src/orchestration-v2/ThreadLaunchService.ts (reusing a thread, cancelled setup)
#   apps/server/src/orchestration-v2/Orchestrator.ts (workspace preparation item, interrupt before start)
#   https://github.com/pingdotgg/t3code/pull/15326
#   https://github.com/pingdotgg/t3code/pull/34529
#   https://github.com/pingdotgg/t3code/pull/34696
#   https://github.com/pingdotgg/t3code/pull/34812
Feature: Launching a thread with its first message
  Launching creates a thread in the project root, an existing worktree, or a new
  worktree, and sends its first message. A new worktree is prepared before the
  agent starts, so the first run waits as preparing until the workspace is ready.

  Background:
    Given an MC with a project "demo" rooted at a git repository

  @mc
  Scenario: Launching in the project root starts the first turn
    When a client launches a thread in "demo" at the project root with message "Hello"
    Then a new thread exists in "demo"
    And the launch reports the thread was not resumed
    And a run for "Hello" starts

  @mc
  Scenario: Launching in the project root on a named branch records the branch
    When a client launches a thread in "demo" at the project root on branch "main"
    Then the new thread records branch "main"

  @mc
  Scenario: Launching in an existing worktree records its path and branch
    When a client launches a thread in "demo" in existing worktree "/work/x" on branch "feature/x"
    Then the new thread records worktree "/work/x" and branch "feature/x"

  @mc
  Scenario: Launching without a first message only creates the thread
    When a client launches a thread in "demo" with no message
    Then a new thread exists in "demo"
    And the thread has no runs

  @mc
  Scenario: Launching a thread id that already exists resumes it
    Given thread "t1" exists in "demo"
    When a client launches thread "t1" with message "Again"
    Then the launch reports the thread was resumed
    And "Again" is sent to "t1" like any other message

  @mc
  Scenario: The first message's command id derives from the launch command
    When a client launches a thread with command "c1" and message "Hello"
    Then the first message is dispatched as command "c1:initial-message"

  # A desktop client that lost a launch's answer to a dropped connection sends the same
  # launch again, while the first may still be running in the old connection.
  @mc
  Scenario: A launch retried after a reconnect starts one thread with one message
    Given a launched thread's first run is preparing its worktree
    When the client sends the same launch again after a reconnect
    Then the launch reports the thread was resumed
    When the worktree and its setup script are ready
    Then the run starts with the message it was waiting with
    And the thread has one user message

  @mc
  Scenario: Launching with title generation titles the thread from its first message
    When a client launches a thread with message "Refactor the parser" asking for a generated title
    Then the thread is later retitled with a generated title

  @mc
  Scenario: Title generation is retried with backoff before giving up
    Given the text generation model fails twice and then succeeds
    When a client launches a thread asking for a generated title
    Then the thread is retitled after the third attempt

  @mc
  Scenario: A generated placeholder title is ignored
    Given the text generation model answers "New thread"
    When a client launches a thread asking for a generated title
    Then the thread keeps its original title

  @mc
  Scenario: A thread without text or attachments is not titled
    When a client launches a thread with an empty message asking for a generated title
    Then no title is generated

  # hal-c2#3132: the generated title landed unguarded, over a rename the user made while
  # it was being generated.
  @mc
  Scenario: A rename during title generation keeps the user's title
    Given title generation waits until it is released
    When a client launches a thread asking for a generated title
    And the user renames the thread to "Parser work" before its title arrives
    Then the thread keeps the title "Parser work" once title generation ends

  @mc
  Scenario: Launching in a new worktree holds the first run until the worktree is ready
    When a client launches a thread in "demo" in a new worktree with message "Hello"
    Then the first run is preparing
    And no turn starts yet

  @mc
  Scenario: A launch retried the moment its thread exists still waits for the new worktree
    When a client launches a thread in "demo" in a new worktree and retries it the moment the thread exists
    Then the launch reports the thread was not resumed
    And the retry reports the thread was resumed
    And the first run is preparing
    And no turn starts yet

  @mc
  Scenario: A prepared worktree releases the waiting run
    Given a launched thread's first run is preparing its worktree
    When the worktree and its setup script are ready
    Then the run starts with the message it was waiting with
    And a baseline checkpoint is captured before the turn

  @mc
  Scenario: A worktree that cannot be prepared fails the waiting run
    Given a launched thread's first run is preparing its worktree
    When adding the worktree fails
    Then the run is failed
    And the thread's next message waits instead of running in the project's own checkout

  # Upstream #23802: a checkout past a fixed five-minute deadline was killed, leaving its branch
  # behind so Retry failed with "branch already exists".
  @mc @priority-low
  Scenario: A slow worktree checkout is left to finish
    Given the project's post-checkout hook takes six minutes
    And a launched thread's first run is preparing its worktree
    When the hook finishes
    Then the worktree is ready and the run starts
    And cancelling the setup before then still stops git and its hook
    And that cancel leaves neither its worktree nor its new branch behind

  @mc
  Scenario: Cancelling worktree preparation cancels the waiting run
    Given a launched thread's first run is preparing its worktree
    When the user cancels the setup before the agent starts
    Then the run is cancelled
    And the new worktree is removed

  @mc
  Scenario: Releasing a run that is not preparing is refused
    Given thread "t1" has a run that already started
    When the MC releases that run as prepared
    Then it fails with "the run is not waiting for its workspace"

  @mc
  Scenario: Launching in a new worktree of a project not on this MC is refused
    When a client launches a thread in a new worktree of a project this MC does not have
    Then it fails with "The project is not on this MC."

  @mc
  Scenario: Attachments of a launch are claimed by the new thread
    Given the user uploaded "shot.png" but has not sent it
    When a client launches a thread with message "Look" attaching "shot.png"
    Then "shot.png" belongs to the new thread
    And the first message carries the attachment

  @mc
  Scenario: Clients drive prepared runs with commands
    Given a launched thread's first run is preparing its worktree
    When a client reports progress for the worktree phase and then the setup phase
    And a client releases the prepared run
    Then the run records each phase and then starts

  @mc
  Scenario: A client fails a prepared run with a provider failure
    Given a launched thread's first run is preparing its worktree
    When a client fails the prepared run with a failure description
    Then the run is failed with that description

  @mc
  Scenario: A run preparing its worktree when the MC restarts is interrupted
    Given a launched thread's first run is preparing its worktree
    When the MC restarts
    Then the run is interrupted
    And that thread's setup reads as failed, to be retried

  @mc
  Scenario: A run whose worktree setup crashes fails rather than wait for good
    Given a launched thread's first run is preparing its worktree
    When the worktree setup crashes
    Then the run is failed because the worktree setup stopped
    And that thread's setup reads as failed, to be retried

  # Upstream #36499: a run stayed on "Preparing workspace" for good when the call that made it was
  # cut off.
  @backlog @mc @priority-high
  Scenario Outline: A run is prepared even when <caller> is gone
    Given <caller> asked for new work in a new worktree
    When its request is cut off right after the run was recorded
    Then the worktree is still prepared and the run starts

    Examples:
      | caller                           |
      | an agent launching a thread      |
      | an agent delegating a task       |
      | a client that lost its connection |

  @mc
  Scenario Outline: A worktree setup that ended early can be retried after <what happened>
    Given a launched thread's first run is preparing its worktree
    When <what happened>
    Then retrying the setup runs what the thread was sent, in its new worktree

    Examples:
      | what happened              |
      | the MC restarts            |
      | the worktree setup crashes |

  @mc
  Scenario: Retrying a failed worktree setup also runs the message that waited
    Given a launched thread's first run is preparing its worktree
    When adding the worktree fails
    And the thread's next message waits instead of running in the project's own checkout
    Then retrying the setup runs what the thread was sent, in its new worktree

  @mc
  Scenario: Reusing an existing thread needs its id
    When a client launches a thread in "demo" asking to reuse an existing thread without naming one
    Then it fails with "Reusing an existing thread requires a thread id."

  @mc
  Scenario Outline: Only an empty, active thread of the project can be reused by a launch
    Given thread "t1" <state>
    When a client launches thread "t1" in "demo" asking to reuse it
    Then it fails with "Only an empty active thread in the target project can change workspace during launch."
    And the refused launch writes nothing to thread "t1"

    Examples:
      | state                        |
      | belongs to another project   |
      | is archived                  |
      | is deleted                   |
      | already has a message        |
      | already has a run            |

  @mc
  Scenario Outline: The waiting run shows how its workspace preparation stands
    Given a launched thread's first run is preparing its worktree
    When <event>
    Then the run's workspace preparation item is titled "<title>" and is <status>

    Examples:
      | event                                  | title                             | status      |
      | nothing has been reported yet          | Preparing workspace               | running     |
      | the worktree phase is reported         | Preparing worktree                | running     |
      | the setup script phase is reported     | Starting setup script             | running     |
      | the run is released                    | Workspace ready                   | completed   |
      | the preparation fails                  | Workspace preparation failed      | failed      |
      | the user stops the run while it waits  | Workspace preparation interrupted | interrupted |

  @mc
  Scenario: A failed preparation records why as an error on the run
    Given a launched thread's first run is preparing its worktree
    When the preparation fails with "Setup script exited with 1."
    Then the run records an error titled "Workspace preparation failed" with that message
    And the failure is marked as not worth retrying

  @mc @priority-low
  Scenario: Progress for a run that is not waiting for its workspace is refused
    Given thread "t1" has a run that already started
    When a client reports workspace progress for that run
    Then it fails saying the run is not awaiting workspace preparation

  @mc
  Scenario: Stopping a run before its agent starts says so
    Given a launched thread's first run is preparing its worktree
    When the user interrupts the run
    Then the run is interrupted without the provider being asked
    And the run records "Run interrupted before provider start"

  # The setup went on after the stop, and its refused release read "The agent could not start".
  @mc
  Scenario: Stopping a run before its agent starts also stops its setup
    Given a launched thread's setup script is running in its setup terminal
    When the user stops the run while it waits
    And the setup script would have finished
    Then the setup ends as cancelled without an error
    And the setup terminal is closed and its history is deleted
    And the run's workspace preparation item is titled "Workspace preparation interrupted" and is interrupted
    And the run records "Run interrupted before provider start"

  @mc @priority-low
  Scenario: Cancelling the setup closes its terminal and forgets what the script printed
    Given a launched thread's setup script is running in its setup terminal
    When the user cancels the setup before the agent starts
    Then the setup terminal is closed and its history is deleted
    And the thread records no branch and no worktree

  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A failed workspace preparation can be retried
    Given a run failed with "Workspace preparation failed"
    When the user chooses Retry
    Then the preparation runs again for the same run, reusing a worktree the failed attempt created

  # Upstream #28029: a setup that failed on a full disk stayed "preparing" until the MC was restarted.
  @mc @backlog @priority-high
  Scenario: A workspace preparation that fails on a full disk ends once there is space again
    Given the MC's disk fills up while the setup script of a launched thread runs
    And the setup script fails and the MC cannot record it
    When disk space is freed
    Then the run fails with "Workspace preparation failed" without restarting the MC
    And a message queued behind it runs
    And a user who stops the run before that ends it as stopped

  # Upstream #29563: `t3 thread start` without --title cut the first line at 80 UTF-16 units,
  # so an emoji at the cut left half a character, stored as U+FFFD.
  @mc
  Scenario: A thread started from the command line without a title is named from its message, never through a character
    When the user starts a thread in "demo" from the command line with no title and a first line of 78 letters, an emoji and more text
    Then the thread's title is that line cut to at most 80 characters before the emoji, not through it

  # Upstream #30721: a quoted "~/…" project path was read beneath the current folder, so a thread
  # could start in the project the user happened to be in.
  @mc @priority-low
  Scenario: A home-relative project path on the command line names the project in the home folder
    Given the projects "shop" at "/home/sam/shop" and "My Project" at "/home/sam/My Project"
    And the operator is in "/home/sam/shop"
    When the operator starts a thread from the command line in "~/My Project"
    Then the thread starts in "My Project", not "shop"
    And listing threads from the command line for "~/My Project" lists that project's threads

  # Upstream #34279: a launch asking for a worktree in a project that is not a git repository was
  # accepted and then failed while the worktree was made.
  @mc
  Scenario: A worktree launch in a project that is not a git repository is refused
    Given the project "notes" is a folder that is not a git repository
    When an agent launches a thread in "notes" in a new worktree
    Then the launch is refused saying "notes" is not a git repository
    And no thread is created

  # Upstream #29328: git cannot hold "werkstatt/baseline" beside a branch "werkstatt", so such a
  # launch was accepted and failed while the worktree was made.
  @mc
  Scenario Outline: A worktree launch refuses a branch an existing branch blocks
    Given the project "shop" has the local branch "<existing>"
    When an agent launches a thread in "shop" in a new worktree on the branch "<asked>"
    Then the launch is refused naming "<existing>" as the branch in the way
    And no thread is created

    Examples:
      | existing     | asked              |
      | werkstatt    | werkstatt/baseline |
      | foo/bar      | foo                |

  # Upstream #31279: a launch on a new worktree naming a branch that already exists was accepted and failed afterwards.
  @mc @backlog
  Scenario Outline: A worktree launch refuses a branch name that is already taken
    Given the project "shop" has the local branch "feature/taken", <where>
    When an agent or the command line launches a thread in "shop" in a new worktree on the branch "feature/taken"
    Then the launch is refused saying the branch already exists, and to pick another name or leave it out
    And no thread is created

    Examples:
      | where                              |
      | checked out in another worktree    |
      | checked out in the project folder  |
      | not checked out anywhere           |
  # Upstream #30802: running hal-c2 thread start or list from inside a git worktree failed to find the parent project.
  # The MC's command line has no `thread list`, so this is `thread start`'s project lookup, which
  # `thread send` and `thread wait` share.
  @mc
  Scenario Outline: Command-line thread start resolves the project from inside its git worktrees
    Given <setup>
    When the operator runs "hal-c2 thread start" from inside a git worktree of "shop"
    Then <outcome>

    Examples:
      | setup                                                                              | outcome                                                                 |
      | "shop" is registered as a project and its worktree is not separately registered    | the command resolves to "shop"                                          |
      | both "shop" and one of its worktrees are separately registered as projects         | the command reports the matching projects and asks the user to pick one |

  # Upstream #23932: the command line could pick a provider and model for a new thread but not the model's options.
  @mc @backlog
  Scenario: A thread started from the command line can choose its model's options
    When the operator runs "hal-c2 thread start" for "shop" with "--provider codex --model gpt-6.1-sol --option reasoningEffort=high --option fastMode=false"
    Then the thread runs on that model with high reasoning effort and fast mode off

  # Upstream #23932: options that make no sense are refused before anything is started.
  @mc @backlog @priority-low
  Scenario Outline: Model options the command line cannot use are refused
    When the operator runs "hal-c2 thread start" for "shop" with "<flags>"
    Then the command fails with one line saying <reason>
    And no thread is created

    Examples:
      | flags                                                                          | reason                                       |
      | --option effort=high                                                           | options need a provider and a model          |
      | --provider codex --model gpt-6.1-sol --option effort                           | "effort" is not written as id=value          |
      | --provider codex --model gpt-6.1-sol --option effort=low --option effort=high  | "effort" is given more than once             |
  # Upstream #34529: CLI thread commands treated a stale server-runtime.json from a dead server as
  # live and failed with a connection error instead of reporting no server is running.
  @mc
  Scenario: Thread CLI commands ignore a stale runtime file whose server process is gone
    Given the runtime state file names a process that is no longer running
    When the operator starts a thread from the command line
    Then the command skips the dead server and reports that no server is running

  # Upstream #34696: "thread --wait" returned an interim reply in the gap after an awaited
  # background task ended and before the resulting wake run started. The MC's terminal
  # waits with "hal-c2 thread wait" (hal_c2_thread_wait) on a thread it started.
  @mc @priority-high
  Scenario: Thread wait returns only after awaited background work and its wake turn finish
    Given a Claude thread whose first turn ended while a background command it awaits runs
    And the operator waits on that thread from the terminal with "hal-c2 thread wait"
    When the background command finishes and triggers the wake turn
    Then the wait stays blocked through the gap and prints the wake turn's final reply

  # Upstream #34812: threads launched in a project's main folder without an explicit branch left
  # their recorded branch empty instead of recording the folder's current git branch.
  @mc @priority-low
  Scenario: A thread launched in the project folder records its current git branch
    Given the project "demo" is checked out on branch "feature/payments"
    When a thread is launched in the project folder without specifying a branch
    Then the thread records "feature/payments" as its branch

  # Upstream #36268: a deleted remote default cannot start a worktree thread.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A deleted remote default cannot start a worktree thread
    Given the remote deleted its previous default branch but the local remote HEAD still points there
    When an agent requests a new worktree from that stale remote reference
    Then the MC refuses the base before creating a thread

  # hal-c2#3146: a fetch-first launch from a branch the remote has since deleted.
  @mc
  Scenario: A branch the remote deleted cannot start a worktree thread
    Given the remote deleted the branch "feature/old" but the project still has its copy
    When a client and an agent each request a new worktree fetched first from "feature/old"
    Then the MC refuses both before creating a thread, naming "feature/old" as deleted on the remote

  # Upstream #31747: re-base worktree launches whose recorded base ref does not resolve.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A missing worktree base falls back to the remote default
    Given a scheduled task names a deleted branch on a remote whose default is "trunk"
    When the task launches in a new worktree
    Then the worktree starts from that remote's "trunk"

  # Upstream #31747: re-base worktree launches whose recorded base ref does not resolve.
  @mc
  Scenario: A missing worktree base can use the current checkout
    Given neither the saved base nor a remote default resolves to a commit
    When a worktree launches from a checkout with a current commit
    Then the new worktree starts from that commit

  # Upstream #35117: keep a launched thread's title when its first message arrives.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: The first message preserves a deliberate launch title
    Given the agent launched an empty thread titled "Retry webhook deliveries"
    When the user first sends "work on this"
    Then the thread keeps "Retry webhook deliveries" while the title is refined
    And the title model receives that title along with the first message

  # Upstream #30898: CLI thread commands in --json mode printed migration or startup log warnings
  # to stdout ahead of the JSON payload, breaking scripted JSON callers.
  @mc
  Scenario: CLI thread commands in --json mode keep non-error log warnings out of stdout
    Given the local database or runtime would normally emit an info or warning log during startup
    When a user or script runs a CLI thread command with "--json"
    Then warnings below error level are suppressed so stdout contains only valid parseable JSON
