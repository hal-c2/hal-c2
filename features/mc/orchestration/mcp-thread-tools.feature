# Sources:
#   https://github.com/pingdotgg/t3code/pull/39247
#   https://github.com/pingdotgg/t3code/pull/39221
#   https://github.com/pingdotgg/t3code/pull/38842
#   https://github.com/pingdotgg/t3code/pull/39849
#   https://github.com/pingdotgg/t3code/pull/38459
#   https://github.com/pingdotgg/t3code/pull/38301
#   https://github.com/pingdotgg/t3code/pull/38261
#   https://github.com/pingdotgg/t3code/pull/38831
#   https://github.com/pingdotgg/t3code/pull/32727
#   https://github.com/pingdotgg/t3code/pull/37822
#   https://github.com/pingdotgg/t3code/pull/38058
#   https://github.com/pingdotgg/t3code/pull/33428
#   https://github.com/pingdotgg/t3code/pull/27814
#   https://github.com/pingdotgg/t3code/pull/36610
#   https://github.com/pingdotgg/t3code/pull/36251
#   https://github.com/pingdotgg/t3code/pull/36934
#   https://github.com/pingdotgg/t3code/pull/31908
#   https://github.com/pingdotgg/t3code/pull/36961
#   https://github.com/pingdotgg/t3code/pull/30226
#   https://github.com/pingdotgg/t3code/pull/36682
#   https://github.com/pingdotgg/t3code/pull/34489
#   https://github.com/pingdotgg/t3code/pull/29163
#   https://github.com/pingdotgg/t3code/pull/31815
#   https://github.com/pingdotgg/t3code/pull/31819
#   https://github.com/pingdotgg/t3code/pull/26718
#   https://github.com/pingdotgg/t3code/pull/26642
#   https://github.com/pingdotgg/t3code/pull/18194
#   https://github.com/pingdotgg/t3code/pull/18360
#   https://github.com/pingdotgg/t3code/pull/17454
#   https://github.com/pingdotgg/t3code/pull/21027
#   https://github.com/pingdotgg/t3code/pull/17791
#   https://github.com/pingdotgg/t3code/pull/17823
#   https://github.com/pingdotgg/t3code/pull/17145
#   https://github.com/pingdotgg/t3code/pull/16782
#   https://github.com/pingdotgg/t3code/pull/15627
#   https://github.com/pingdotgg/t3code/pull/15617
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/24784
#   https://github.com/pingdotgg/t3code/pull/22732
#   https://github.com/pingdotgg/t3code/pull/22901
#   https://github.com/pingdotgg/t3code/pull/22452
#   https://github.com/pingdotgg/t3code/pull/25306
#   https://github.com/pingdotgg/t3code/pull/16654
#   https://github.com/pingdotgg/t3code/pull/26442
#   https://github.com/pingdotgg/t3code/pull/27273
#   https://github.com/pingdotgg/t3code/pull/27139
#   apps/server-ex/lib/hal_c2/mcp/tools.ex (hal_c2_thread_list, hal_c2_thread_read, hal_c2_thread_send,
#     hal_c2_thread_wait, hal_c2_thread_interrupt, hal_c2_thread_search, hal_c2_environment_read,
#     hal_c2_environment_preferences_update)
#   apps/server-ex/lib/hal_c2/mcp/tools/threads.ex (hal_c2_thread_launch, create_threads,
#     hal_c2_thread_fork, hal_c2_thread_merge_back, hal_c2_thread_update, hal_c2_thread_configure,
#     hal_c2_thread_configuration, hal_c2_thread_organize, hal_c2_thread_transfers,
#     hal_c2_thread_send_attachments, hal_c2_attachment_prepare_upload, hal_c2_attachment_discard,
#     orchestrator_capabilities)
#   apps/server-ex/lib/hal_c2/mcp/tools/elsewhere.ex (hal_c2_thread_read on another machine)
#   apps/server-ex/lib/hal_c2/mcp/tools/cleanup.ex (hal_c2_worktree_cleanup_preview,
#     hal_c2_worktree_cleanup_run)
#   V2 commands issued: message.dispatch (start_immediately, steer_active, restart_active,
#     queue_after_active), run.interrupt, thread.create, thread.fork, thread.merge_back,
#     thread.metadata.update, thread.model-selection.set, provider.switch, thread.pin,
#     thread.unpin, thread.settle, thread.unsettle, thread.snooze, thread.unsnooze,
#     thread.archive, thread.unarchive, thread.mark-unread
#   apps/server/src/mcp/toolkits/thread, orchestrator, environment, attachment, project
#   https://github.com/pingdotgg/t3code/pull/33255
#   https://github.com/pingdotgg/t3code/pull/26525
#   https://github.com/pingdotgg/t3code/pull/26625
#   https://github.com/pingdotgg/t3code/pull/26721
#   https://github.com/pingdotgg/t3code/pull/26765
#   https://github.com/pingdotgg/t3code/pull/29109
#   https://github.com/pingdotgg/t3code/pull/29187
#   https://github.com/pingdotgg/t3code/pull/34674
#   https://github.com/pingdotgg/t3code/pull/34895
#   https://github.com/pingdotgg/t3code/pull/35377
#   https://github.com/pingdotgg/t3code/pull/33455
#   https://github.com/pingdotgg/t3code/pull/35858
#   https://github.com/pingdotgg/t3code/pull/33858
#   https://github.com/pingdotgg/t3code/pull/29268
#   https://github.com/pingdotgg/t3code/pull/35644
#   https://github.com/pingdotgg/t3code/pull/35907
#   https://github.com/pingdotgg/t3code/pull/36083
Feature: Agents working with threads through MCP tools
  An agent reads, messages, creates and organizes threads as the thread it runs in.
  It lists its own project unless it asks for all projects, and can read, message
  and organize any thread of the MC. Writes follow the access rules of the MCP
  server.

  Background:
    Given an MC with a project "demo"
    And thread "caller" in "demo" runs in full-access mode with a turn running on "codex"
    And thread "t2" in "demo" is idle

  @mc
  Scenario: Listing threads shows the caller's project
    Given thread "x" belongs to another project
    When the agent of "caller" lists threads
    Then it receives "caller" and "t2" with the project id and the caller's own id
    And it does not receive "x"

  @mc
  Scenario Outline: Listing threads can be filtered and paged
    When the agent of "caller" lists threads <filter>
    Then only matching threads are returned with a total and a next cursor when more remain

    Examples:
      | filter                                 |
      | with status "running"                  |
      | whose title contains "Fix" in any case |
      | leaving out subagent threads           |
      | with a limit of 1                      |

  # Upstream #25306: an empty status list returned no threads at all.
  @mc
  Scenario: An empty status filter lists threads as if no status were asked for
    When the agent of "caller" lists threads with an empty list of statuses
    Then it receives "caller" and "t2" with a total of 2

  @mc
  Scenario: Reading a thread returns its messages incrementally
    Given "t2" has 5 messages
    When the agent of "caller" reads "t2" after position 2
    Then it receives the messages at positions 3 and 4, the next position and whether more remain
    And the thread's recent runs, newest first

  # Upstream #18194: reading a thread names the thread that sent each agent message
  @mc
  Scenario: Reading a thread says which thread sent a message
    Given the agent of "caller" sent "check the tests" to "t2"
    When another agent reads "t2"
    Then "check the tests" names "caller" as the thread that sent it
    And messages the user typed name no sending thread

  # A prompt can mention a thread of the cluster's other machines (composer/context-references).
  @mc
  Scenario: An agent reads a thread on another machine of the cluster
    Given a cluster of two MCs
    And the second MC has a thread "Deploy the API" where the user said "Roll it out on Friday"
    When the agent of "caller" reads the second MC's "Deploy the API"
    Then it receives "Roll it out on Friday" as a message of the user
    And the answer says the thread is on the second MC, and links to it there

  @mc
  Scenario: A thread on a machine that is offline is not said to be missing
    Given the cluster also holds a machine "Studio" that is offline
    And "Studio" had a thread "Deploy the API" when it was last seen
    When the agent of "caller" reads "Studio"'s "Deploy the API"
    Then it is told "Studio" can't be reached, not that the thread doesn't exist

  @mc
  Scenario: Reading a rolled-back thread marks the messages it no longer shows
    Given "t2" has 5 messages
    And "t2" is rolled back to its first turn
    When the agent of "caller" reads all of "t2"
    Then the two messages of the second turn are marked as rolled back and the rest are not marked
    And every message keeps its position

  @mc
  Scenario: The activity view includes tool work, not just messages
    When the agent of "caller" reads "t2" in the activity view
    Then commands, file changes and other items are included

  @mc
  Scenario: Long items are cut to a character limit and can be continued
    Given a message of "t2" is 30,000 characters long
    When the agent of "caller" reads it with a limit of 20,000 characters
    Then the text is cut to 20,000 characters and can be read on from an offset

  # Upstream #27273: a page could end in half of an emoji and the next start with the other half.
  @mc @priority-low
  Scenario: A page of a long item ends before an emoji, not through it
    Given a message of "t2" reads "a😀bc"
    When the agent of "caller" reads it with a limit of 2 characters
    Then the pages read "a", "😀" and "bc"

  # Upstream #22901: limits above their maximum failed the read.
  @mc
  Scenario Outline: Reading a thread with a limit over its maximum uses the maximum
    When the agent of "caller" reads "t2" with <argument> of <value>
    Then <result>

    Examples:
      | argument          | value  | result                                  |
      | limit             | 500    | it reads with a limit of 100            |
      | runLimit          | 500    | it reads with a run limit of 50         |
      | maxCharsPerItem   | 900000 | it reads with at most 50,000 characters |
      | limit             | 0      | the read is refused                     |

  @mc
  Scenario: Reading without a thread id reads the caller
    When the agent of "caller" reads without naming a thread
    Then it receives "caller"

  # Upstream #17823: agents paging with "cursor" had it dropped and read from the start again.
  @mc @priority-low
  Scenario: Reading a thread with an argument the tool does not take is refused
    When the agent of "caller" reads "t2" with a "cursor" argument
    Then the read is refused because "cursor" is not one of its arguments
    And the tool's description says it takes no arguments other than its own

  @mc
  Scenario Outline: Sending a message picks how it is delivered
    Given "t2" <state>
    When the agent of "caller" sends "check the tests" to "t2" in mode "<mode>"
    Then the message is delivered as <delivery>
    And it is recorded as sent by "caller", created by an agent through MCP

    Examples:
      | state            | mode    | delivery                          |
      | is idle          | auto    | a new turn started immediately    |
      | has a turn running | auto  | a steer of the running turn       |
      | has a turn running | queue | a turn queued after the active one |
      | has a turn running | restart | a restart of the running turn   |

  # A queued send gave no sign of what it waits on, so agents sent again and again
  # into a busy thread.
  @mc
  Scenario: A queued send says what it waits on and how to get through sooner
    Given "t2" has a turn running
    When the agent of "caller" sends "check the tests" to "t2" in mode "queue"
    Then the result names its place in the queue and the turn it waits behind
    And it says how to join that turn instead

  @mc
  Scenario: Restarting needs a running turn
    Given "t2" is idle
    When the agent of "caller" sends a message to "t2" in mode "restart"
    Then it fails with code "thread_not_sendable"

  # Upstream #21027: a send the orchestrator refuses reports the orchestrator's reason, the one
  # a client would show, instead of a generic dispatch failure. Upstream's example, a restart of
  # a turn whose provider session is gone, is not refused by the MC: it starts afresh (below).
  @mc
  Scenario: A send the orchestrator refuses says why
    Given "t2" has a turn running that the user is stopping and the provider has not stopped yet
    When the agent of "caller" sends a message to "t2" in mode "restart"
    Then it fails with the orchestrator's reason for refusing it
    And not only with the name of the command that failed

  @mc
  Scenario: Restarting a turn whose provider session is gone starts a new turn
    Given "t2" has a turn running whose provider session is gone
    When the agent of "caller" sends a message to "t2" in mode "restart"
    Then the turn without a session is interrupted and the message starts a new one

  @mc
  Scenario: An archived thread cannot be messaged
    Given "t2" is archived
    When the agent of "caller" sends a message to "t2"
    Then it fails with code "thread_not_sendable" and "The thread is archived."

  @mc
  Scenario: Waiting returns when the run finishes
    Given "t2" has a turn running
    When the agent of "caller" waits on "t2"
    And that turn completes
    Then the wait returns status "completed" without timing out

  @mc
  Scenario: Waiting gives up at its timeout
    Given "t2" has a turn running that does not finish
    When the agent of "caller" waits on "t2" for 1 second
    Then the wait returns the run's current status and that it timed out

  @mc
  Scenario: A wait gives up before the caller's MCP client would
    Given "t2" has a turn running that does not finish
    And the MCP client of an ACP provider gives up on a tool call after 1 second
    When the agent of "caller" on "opencode" waits on "t2" for 2 hours
    Then the wait returns the run's current status and that it timed out

  @mc
  Scenario Outline: The wait timeout is clamped
    When the agent of "caller" waits on "t2" for <asked>
    Then the wait lasts at most <used>

    Examples:
      | asked            | used                |
      | nothing given    | 10 minutes          |
      | 0 milliseconds   | 1 millisecond       |
      | 2 hours          | 1 hour              |

  @mc
  Scenario: Waiting on an idle thread returns at once
    When the agent of "caller" waits on idle thread "t2"
    Then the wait returns immediately with the latest run's status

  @mc
  Scenario: Interrupting another thread's turn
    Given "t2" has a turn running
    When the agent of "caller" interrupts "t2"
    Then the running turn of "t2" is interrupted

  @mc
  Scenario: Searching threads stays inside the project
    Given threads in "demo" and in another project mention "flaky"
    When the agent of "caller" searches for "flaky"
    Then only matches in "demo" are returned

  @mc
  Scenario: Reading the environment shows enabled providers and their models
    When the agent of "caller" reads the environment
    Then it receives the environment id, label, platform, the caller's thread and project
    And each enabled provider instance with its driver, status and model slugs

  @mc
  Scenario: Updating preferences changes only the allowed settings
    When the agent of "caller" updates the default thread workspace mode and the writing style
    Then those settings change
    And settings outside the allowed list are left alone

  @mc
  Scenario: Long custom writing instructions are cut when an agent reads the environment
    Given the writing style has custom instructions of 5,000 characters
    When the agent of "caller" reads the environment
    Then the custom instructions arrive cut to 4,000 characters
    And they are flagged as truncated

  @mc
  Scenario Outline: A credential from another environment cannot reach this one's preferences
    Given a credential that was issued by another environment
    When its agent <action>
    Then it fails with code "capability_denied" and "This credential belongs to another environment."

    Examples:
      | action                       |
      | reads the environment        |
      | updates the preferences      |

  @mc
  Scenario: Launching a thread starts it with the caller's model and modes
    When the agent of "caller" launches a thread in "demo" with message "Write the release notes"
    Then a new thread is created by an agent through MCP with the caller's model and modes
    And its first turn starts with that message

  # Upstream #22732: a launch from outside any thread ignored the model saved in settings and
  # always took the caller's full access. An agent outside any thread signs in with a credential
  # bound to one project and an approved access (hal-c2/hal-c2#1235).
  @mc @priority-high
  Scenario: A thread launched from outside any thread starts with the project's defaults
    Given the project "demo" defaults to the model "gpt-5.5" in Supervised mode
    And an agent outside HAL-C2 is signed in with Full access approved
    When that agent launches a thread in "demo" with message "Find why the tests are slow"
    Then the thread starts with "gpt-5.5" in Supervised mode

  # Upstream #22732: the defaults never go past what the outside caller was approved for.
  @mc @priority-high
  Scenario: A thread launched from outside any thread stays within the caller's approved access
    Given the project "demo" defaults to Full access
    And an agent outside HAL-C2 is signed in with Supervised access approved
    When that agent launches a thread in "demo"
    Then the thread starts in Supervised mode

  # Upstream #22732: scripts and terminals drive threads with the same thread tools, signed in
  # for the length of one command.
  @mc @priority-low
  Scenario: A thread is started and messaged from the terminal
    Given the MC is running and the terminal is in a folder of the project "demo"
    When the user starts a thread there from the terminal with "Find why the tests are slow"
    Then the thread's id is printed
    And sending "Now fix it" to that id from the terminal queues it behind any running turn
    And the terminal's sign-in is revoked when each command ends

  # Upstream #22732: waiting reports that run's own outcome in the exit status.
  @mc @priority-low
  Scenario Outline: Waiting on a thread from the terminal exits by how its run ended
    Given the user sent a message to a thread from the terminal and waits for it
    When that run <ends>
    Then the terminal prints <printed> and exits with <status>

    Examples:
      | ends                      | printed                  | status |
      | ends with a reply         | the reply                | 0      |
      | fails or is stopped       | the error                | 1      |
      | waits for the user's answer | that it needs an answer | 2      |

  # Upstream #39849: showing a thread said that its run failed but not why.
  @backlog @mc @priority-low
  Scenario Outline: Showing a thread from the terminal says why its latest run failed
    Given the latest run of a thread <state>
    When the user shows the thread from the terminal, as text or as JSON
    Then the output <error>

    Examples:
      | state                                     | error                 |
      | failed with "Usage limit reached"         | gives that error      |
      | was stopped with an error                 | gives that error      |
      | completed after an earlier run had failed | names no error        |

  # Upstream #22732: a launch onto a base ref that does not exist made a thread in the project folder.
  @mc
  Scenario: A launch onto a base ref that does not exist is refused before anything is made
    When the agent of "caller" launches a thread in a new worktree from the base ref "no-such-branch"
    Then the launch is refused naming the ref
    And no thread or worktree is created

  @mc
  Scenario: An agent launches a thread in a new worktree on a named branch
    When the agent of "caller" launches a thread in "demo" in a new worktree based on "feature/base" on branch "feature/demo"
    Then a new thread exists in "demo"
    And its worktree is based on "feature/base"
    And its first run waits until the worktree is ready

  # hal-c2#511: an agent's thread started in a checkout of another repository.
  @mc
  Scenario: A launch into an existing worktree takes only a checkout of the project's repository
    Given a folder that is a checkout of another repository
    When the agent of "caller" launches a thread in "demo" into that folder as an existing worktree
    Then the launch is refused saying the folder is not a checkout of the project
    And a client's launch into that folder is refused the same way
    And no thread is made
    But a launch into "demo"'s own folder or a detached worktree of it is accepted, by a symlink or with a trailing slash

  # A plugin's thread works in a clone of its own, and a new thread or a plan's
  # implementation starts in the workspace of the thread it came from.
  @mc
  Scenario: A launch into a folder a thread of the project works in is accepted
    Given a thread of "demo" works in a clone outside its repository
    When a client launches a thread of "demo" into the clone as an existing worktree
    And the agent of "caller" launches a thread in "demo" into the clone as an existing worktree
    And a client implements that thread's plan in a new thread in the clone
    Then all three threads work in the clone
    But the folder of another project's thread is refused to "demo"
    And so is the folder only a deleted thread of "demo" worked in

  # The launch's first run starts before the new thread's sidebar row is published.
  @mc
  Scenario: A launch into a thread's worktree that is gone makes it again
    Given a thread of "demo" works in a worktree whose folder is gone
    When a client launches a thread of "demo" into that worktree with a message
    Then the gone folder is a worktree again and the new thread's run completes there

  # hal-c2#511: the launch made a thread with no worktree and said nothing.
  @mc
  Scenario: A launch in a new worktree without a message is refused
    When the agent of "caller" launches a thread in "demo" in a new worktree without a message
    Then the launch is refused saying a new worktree needs a message
    And no thread or worktree is created

  # Legacy: apps/server/src/mcp/toolkits/project/tools.ts and handlers.ts (hal_c2_thread_launch)
  @mc
  Scenario: A launch that names no workspace starts in the project root, not in the caller's worktree
    Given thread "caller" works in worktree "/work/x" on branch "feature/x"
    When the agent of "caller" launches a thread in "demo" without saying where it works
    Then the new thread works in the project root with no worktree
    And it does not share the caller's worktree or branch

  # Upstream #38261: a launch from outside the app ignored the default for new threads and worked in the
  # user's own checkout.
  @backlog @mc
  Scenario Outline: A launch from outside HAL-C2 that names no workspace follows the project's default
    Given new threads of "demo" start in a new worktree, as <source> says
    When an MCP client outside HAL-C2 launches a thread in "demo" without saying where it works
    Then <result>

    Examples:
      | source                                       | result                                                                |
      | the environment's setting                    | the thread gets a worktree of its own from the checkout's branch      |
      | the project's setting                        | the thread gets a worktree of its own from the checkout's branch      |
      | the project's own hal-c2.json                | the thread gets a worktree of its own from the checkout's branch      |
      | a setting, but the branch cannot be read     | the launch fails and no thread is created                             |

  # Upstream #31819: an independent worktree inherited the caller's feature branch, which
  # stacked its pull request on unrelated work.
  @mc
  Scenario: A launch in a new worktree that names no base starts from the default branch
    Given thread "caller" works in worktree "/work/x" on branch "feature/x"
    And "demo"'s default branch on its remote is "origin/main"
    When the agent of "caller" launches an independent thread in "demo" in a new worktree without naming a base
    Then the new worktree is based on a freshly fetched "origin/main", not on "feature/x"
    But a launch that names "feature/x" as its base is based on it

  # Upstream #38459: when git could not be read the launch fell back to the shared checkout unasked.
  @backlog @mc
  Scenario Outline: A launch that should get its own worktree never falls back to the shared checkout
    Given project "demo" sets new threads to work in a new worktree
    And <state>
    When the agent of "caller" launches a thread in "demo" without saying where it works
    Then <outcome>

    Examples:
      | state                                         | outcome                                                                         |
      | git fails because its config cannot be read   | the launch is refused, saying no thread was created and to retry or name a workspace |
      | its branch points at a commit that is missing | the launch is refused and no thread is created                                  |
      | its folder is not a git repository            | the new thread works in the project root                                        |
      | its repository has no commit yet              | the new thread works in the project root                                        |

  # Legacy: apps/server/src/mcp/toolkits/project/tools.ts, attachment/tools.ts (input schemas)
  @mc
  Scenario Outline: A launch or an attachment send over the input limits is refused
    When the agent of "caller" <request>
    Then the tool refuses the input as invalid
    And no thread is created and nothing is sent

    Examples:
      | request                                                        |
      | launches a thread with a message of 120,001 characters         |
      | launches a thread with 9 attachments                           |
      | sends 9 attachments to "t2"                                    |
      | sends no attachments to "t2"                                   |
      | sends attachments to "t2" with a message of 120,001 characters |

  @mc
  Scenario: A launched thread accepts only freshly uploaded attachments
    When the agent of "caller" launches a thread with an attachment that already belongs to "t2"
    Then it fails with code "invalid_request" and "A new thread accepts only pending attachment uploads."

  @mc
  Scenario: Launching into an unknown project fails
    When the agent of "caller" launches a thread in project "nowhere"
    Then it fails with code "invalid_request" and "The project was not found."

  # Upstream #17791: the launch said it succeeded and the new thread failed a moment later.
  @mc
  Scenario: A launch in a new worktree on a base that does not exist is refused
    Given "demo" has no branch, tag or commit named "hal-c2/b1ffc1cb" in any namespace
    When the agent of "caller" launches a thread in "demo" in a new worktree based on "hal-c2/b1ffc1cb" without starting from origin
    Then it fails with code "invalid_request" naming "hal-c2/b1ffc1cb", the project and its folder
    And no thread or run is created

  @mc
  Scenario Outline: A launch on a base the MC cannot rule out goes ahead
    Given <situation>
    When the agent of "caller" launches a thread in "demo" in a new worktree based on "feature/base"
    Then a new thread exists in "demo"

    Examples:
      | situation                                                               |
      | "feature/base" exists only as "origin/feature/base"                     |
      | the launch starts from origin and "demo" has an origin remote           |
      | "demo" is a repository with no commit yet                               |

  # Upstream #38842: the guide for agents names the launch's request key.
  # Upstream #16654: an agent whose launch reply was lost could only launch again and make a
  # second thread; the launch tool takes a request key, and a retry returns the same thread.
  @mc @priority-high
  Scenario: Repeating a thread launch with the same request key returns the same thread
    Given the agent of "caller" launched a thread in "demo" with request key "k1" and message "Hello"
    When it repeats the launch with request key "k1"
    Then it is answered with the thread the first launch created
    And that thread has one user message
    And no extra thread is created

  # Upstream #16654: a replayed launch keeps its first model and skips the checks only a new
  # launch needs, which the project may no longer pass.
  @mc
  Scenario Outline: A repeated launch is answered even when a new one would now be refused
    Given the agent of "caller" launched a thread in "demo" with request key "k1"
    And <change>
    When it repeats the launch with request key "k1"
    Then it is answered with the thread the first launch created

    Examples:
      | change                                           |
      | "demo" no longer has a default model             |
      | the base branch of the launch's worktree is gone |

  # Upstream #37822: a repeated launch skipped the checks on the project and the worktree it named.
  @mc @backlog @priority-high
  Scenario Outline: A repeated launch that asks for somewhere else is refused
    Given the agent of "caller" launched a thread in "demo" with request key "k1" into a worktree of "demo"
    When it repeats the launch with request key "k1" <asking>
    Then it fails with code "invalid_request"
    And nothing is started in the thread the first launch created

    Examples:
      | asking                                        |
      | in another project                            |
      | in a folder that is no checkout of "demo"     |

  @mc
  Scenario: Creating threads in a batch puts them beside the caller
    When the agent of "caller" creates 3 threads with prompts
    Then 3 top-level threads exist in the caller's project and workspace
    And each starts its prompt immediately
    And their ids are derived from the caller, the request key and their position

  # Upstream #18360: a repeat of an accepted batch is answered with the threads it created, even
  # once the project has turned its provider off; a new batch is judged by today's settings.
  @mc
  Scenario: Repeating a batch with the same request key answers with the threads it created
    Given the agent of "caller" created threads on "codex-work" with request key "k1"
    And the project then turned "codex-work" off
    When it repeats the request with request key "k1"
    Then it is answered with the threads the first request created
    And no extra threads are created
    But a new batch on "codex-work" is refused because the provider is off for the project

  # Upstream #37822: a repeated request could start work in a thread the user had since given more access than the caller has.
  @mc @backlog @priority-high
  Scenario: A repeated request starts nothing in a thread that now has more access than the caller
    Given the agent of "caller", whose thread asks for approvals, created an empty thread with request key "k1"
    And the user then gave that thread full access
    When the agent repeats the request with request key "k1" and a prompt
    Then it fails with code "runtime_mode_escalation_denied"
    And no run starts in that thread

  @mc
  Scenario Outline: Batch-created thread titles
    When the agent of "caller" creates a thread with <input>
    Then its title is <title>

    Examples:
      | input                              | title                                     |
      | title "Audit deps"                 | "Audit deps"                              |
      | no title and a 100-character prompt | the first 77 characters followed by "..." |
      | no title and no prompt, 2nd in batch | the caller's title followed by " thread 2" |

  # Upstream #29163: a default title cut at 77 characters could end in half of an emoji.
  @mc
  Scenario: A batch-created title cut from its prompt does not end in a broken character
    When the agent of "caller" creates a thread with no title and a prompt whose 77th character is an emoji
    Then its title is cut before the emoji, not through it, and followed by "..."

  @mc
  Scenario: A batch holds at most 20 threads
    When the agent of "caller" asks for 21 threads in one batch
    Then the request is rejected

  @mc
  Scenario Outline: A batch thread's provider must be able to run
    When the agent of "caller" creates a thread on <target>
    Then it fails with code "<code>"

    Examples:
      | target                                        | code                 |
      | a driver with no usable instance              | provider_unavailable |
      | an instance that is not registered            | provider_unavailable |
      | an instance that is not signed in             | provider_unavailable |
      | an instance whose driver differs from the one named | invalid_request |
      | a model the instance does not offer           | model_unavailable    |

  @mc
  Scenario: A failed thread in a batch stops the rest
    When the agent of "caller" creates 3 threads and the second cannot be created
    Then the first exists, the third was not attempted
    And the error is the model the second thread asked for not being offered

  @mc
  Scenario: Forking the caller
    Given "caller" has a completed turn
    When the agent of "caller" forks itself
    Then a fork of "caller" is created by an agent through MCP and its id is returned

  @mc
  Scenario: Merging the caller back into its parent
    Given "caller" is a fork of "t2" with a completed turn
    When the agent of "caller" merges back into "t2"
    Then a merge-back from "caller" to "t2" is pending

  @mc
  Scenario Outline: Updating a thread's metadata
    When the agent of "caller" updates "t2" with action "<action>"
    Then <result>

    Examples:
      | action              | result                                                         |
      | rename              | "t2" has the new title                                         |
      | regenerate_title    | a title for "t2" is generated from its first message           |

  # The pull request tools act on the agent's own thread only, and so do these two.
  @mc
  Scenario Outline: An agent changes the linked pull request of its own thread only
    When the agent of "caller" updates "caller" with action "<action>"
    Then <result>
    But updating "t2" with action "<action>" is refused, as an agent links for its own thread only

    Examples:
      | action              | result                                         |
      | link_pull_request   | "caller" links the pull request in its project |
      | unlink_pull_request | "caller" has no linked pull request            |

  @mc
  Scenario Outline: Metadata updates that cannot be made
    When the agent of "caller" updates "<thread>" with <input>
    Then it fails with code "invalid_request" and "<message>"

    Examples:
      | thread | input                                    | message                                         |
      | t2     | action "rename" and no title             | rename requires title.                          |
      | t2     | action "regenerate_title" and no message | The thread has no message to take a title from. |
      | caller | action "link_pull_request" and no PR     | link_pull_request requires pullRequest.         |
      | t2     | action "shout"                           | Unknown action shout.                           |

  @mc
  Scenario Outline: Configuring the caller's model
    When the agent of "caller" configures model <selection>
    Then <result>
    And the result names the selection for the next turn and the model of the turn in progress

    Examples:
      | selection                      | result                                   |
      | "gpt-5.5" on its own instance  | the caller's model selection changes     |
      | "claude-sonnet-5" on "claudeAgent" | the caller switches provider         |

  @mc
  Scenario: Reading a thread's configuration
    When the agent of "caller" reads the configuration of "t2"
    Then it receives the model selection, runtime mode and interaction mode of "t2"

  # A switch applies from the next turn; the read tells the two apart (#1048).
  @mc
  Scenario: Reading the configuration of a thread switched during its turn
    When the agent of "caller" configures model "claude-sonnet-5" on "claudeAgent"
    And the agent of "caller" reads the configuration of "caller"
    Then the configuration shows "claudeAgent" for the next turn and "codex" for the turn in progress

  @mc
  Scenario: Listing or reading a thread shows whether it can settle
    Given thread "t2" has a settlement decision
    When the agent of "caller" lists or reads "t2"
    Then the response includes the settlement state of "t2"
    And it says why "t2" can or cannot settle

  # Upstream #17454: thread list includes the thread's visible pull request links, the list
  # list_thread_pull_requests returns, without dismissed stack members. A read counts them and
  # previews the open ones (upstream #34895, below).
  @mc
  Scenario: Listing a thread shows every pull request linked to it, and reading counts them
    Given "t2" is linked to pull request 42 in "demo" and pull request 7 in another repository
    When the agent of "caller" lists or reads "t2"
    Then the response names both pull requests with their host, repository, number and state

  # Upstream #16782: agents see snooze state, can filter on it, and are told how to link a thread.
  @mc
  Scenario: Listing or reading a thread shows whether it is snoozed and until when
    Given thread "t2" is snoozed until tomorrow 09:00
    When the agent of "caller" lists or reads "t2"
    Then the response says "t2" is snoozed until tomorrow 09:00

  @mc @priority-low
  Scenario Outline: Listing threads can be filtered by snooze
    Given thread "t2" is snoozed and thread "t3" in "demo" is not
    When the agent of "caller" lists threads with snoozed <filter>
    Then the list holds <listed>

    Examples:
      | filter | listed                      |
      | true   | "t2" and not "t3"           |
      | false  | "t3" and not "t2"           |

  # Upstream #26442: going through the user's snoozed threads took one call per project.
  # Upstream reads and organizes any thread of the server, so every listed id can be acted on.
  @mc
  Scenario: An agent lists the threads of every project in one call
    Given thread "t2" in "shop" and thread "t3" in "demo" are snoozed
    When the agent of "caller" lists threads of all projects with snoozed true
    Then the list holds "t2" and "t3", each naming its project
    And the list names no single project
    And the agent of "caller" can read and unsnooze each listed thread

  @mc
  Scenario: Agents are told how to link to a thread in their answers
    When an agent reads the orchestration instructions
    Then they say a thread is linked by its id with a thread link, not by a copied title

  # Upstream #27139: Claude followed its own tool's description and ran an agent asked for "in the
  # background" as its native subagent.
  @mc @priority-low
  Scenario: Agents are told work asked for in the background goes to delegate_task
    When an agent reads the orchestration instructions
    Then they say a subagent asked for in the background is started with delegate_task
    And that the provider's own subagent is for lookups that finish within the turn

  # Upstream #24784: every thread tool result carries the thread's link ready-made, so agents
  # do not build it from a bare id or a title.
  @mc
  Scenario Outline: A thread tool returns a ready link for each thread it names
    When the agent of "caller" <calls>
    Then each thread in the result carries a thread link holding its exact id

    Examples:
      | calls                                  |
      | lists threads                          |
      | reads "t2"                             |
      | searches threads for "tax"             |
      | launches a thread                      |
      | sends "go on" to "t2"                  |
      | delegates a task and checks its status |
  # Upstream #26642: an agent outside the app got a thread token only the app could draw; it now
  # gets a link it can open. Upstream's is a web URL; HAL-C2 has no web client, so the link opens
  # the thread in a HAL-C2 client. Agents inside HAL-C2 keep the thread link the clients draw.
  @mc
  Scenario Outline: An agent outside HAL-C2 gets thread links it can open
    Given an agent outside HAL-C2 is signed in to the MC's server
    When it <calls>
    Then each thread in the result carries a link that opens that thread in a HAL-C2 client
    And an agent inside HAL-C2 calling the same tool still gets the thread link the clients draw

    Examples:
      | calls                               |
      | launches a thread                   |
      | lists threads                       |
      | reads the thread "t2"               |
      | searches threads for "tax"          |
      | sends "go on" to "t2"               |
      | runs a scheduled task now           |


  @mc
  Scenario Outline: Organizing a thread
    When the agent of "caller" organizes "t2" with action "<action>"
    Then "t2" is <result>

    Examples:
      | action      | result        |
      | pin         | pinned        |
      | unpin       | unpinned      |
      | settle      | settled       |
      | unsettle    | unsettled     |
      | snooze      | snoozed       |
      | unsnooze    | not snoozed   |
      | archive     | archived      |
      | unarchive   | unarchived    |
      | mark_unread | marked unread |

  # Upstream #32727: agents could pin and unpin a thread but not see whether it was pinned.
  @mc @backlog
  Scenario Outline: An agent sees whether a thread is pinned
    Given the agent of "caller" has organized "t2" with action "<action>"
    When it lists threads and reads "t2"
    Then both answers say "t2" is <state>

    Examples:
      | action | state      |
      | pin    | pinned     |
      | unpin  | not pinned |

  @mc
  Scenario: Snoozing needs a time
    When the agent of "caller" snoozes "t2" without a time
    Then it fails with code "invalid_request" and "snooze requires snoozedUntil."

  # Upstream #26718: an agent that named its threads under an undeclared "threadIds" lost them,
  # so organizing fell back to the calling thread and the orchestrator archived itself.
  @mc @priority-high
  Scenario: Organizing with an argument the tool does not take fails without touching the caller
    When the agent of "caller" asks to archive with "threadIds" ["t2", "t3"] instead of a thread id
    Then it fails as invalid arguments naming "threadIds"
    And "caller", "t2" and "t3" are not archived

  @mc
  Scenario: Listing a thread's context transfers
    Given "t2" has a pending merge-back from a fork
    When the agent of "caller" lists the transfers of "t2"
    Then it receives each transfer's id, source, target and status

  @mc
  Scenario: Sending attachments to another thread
    Given the agent of "caller" prepared an upload
    When it sends the uploaded attachment to "t2" with a message
    Then "t2" receives the message with the attachment

  @mc
  Scenario Outline: Attachments that cannot be sent
    Given <situation>
    When the agent of "caller" sends attachments to "t2"
    Then it fails with code "invalid_request" and "<message>"

    Examples:
      | situation                                   | message                                                                 |
      | "t2" is archived                            | Unarchive the target thread before sending attachments.                 |
      | the attachment belongs to a different thread | Attachments must be pending uploads or already belong to the target thread. |

  # Upstream #38058: every refusal of a send with files read "The operation could not be completed.",
  # while the same send without files said why.
  @backlog @mc
  Scenario Outline: Sending files to a thread is refused for the same reason as sending words
    Given <situation>
    When the agent of "caller" sends "t2" a message, once with an attachment and once without
    Then both sends fail with the same code and both say "<reason>"

    Examples:
      | situation                                                  | reason                       |
      | the provider of "t2" is turned off for its project         | is disabled for project      |
      | the missing worktree of "t2" cannot be made again          | the message was not sent     |
      | "t2" is deleted while the message is on its way            | is no longer available       |

  @mc
  Scenario: Preparing and discarding an upload
    When the agent of "caller" prepares an upload
    Then it receives where to upload it
    And discarding the attachment removes it

  @mc
  Scenario: Reporting what the orchestrator can do
    When the agent of "caller" asks for the orchestrator's capabilities
    Then it receives the caller's inherited provider, model and modes
    And each provider instance with its models, options and whether it can run a child task and why not
    And that batches hold at most 20 threads

  # Upstream reads and messages any thread of the server, attached or not (threadAccess.ts).
  @mc
  Scenario: A thread of another project can be read and messaged
    Given thread "elsewhere" of another project has a message
    When the agent of "caller" reads "elsewhere"
    Then it receives the thread's messages
    And sending to and interrupting "elsewhere" work
    But listing its own project does not show "elsewhere"

  @mc
  Scenario: A plugin's work in another project can be read but not messaged
    Given thread "elsewhere" of another project was started by a plugin and has a message
    When the agent of "caller" reads "elsewhere"
    Then it receives the thread's messages
    But sending to or interrupting "elsewhere" is refused as a plugin's work

  # Dropped: read reaches every thread of the MC (upstream #26442 and threadAccess.ts), so a
  # context record, whoever wrote it, no longer decides what an agent can read.
  @dropped @mc
  Scenario: A thread an agent attached does not widen what the agent can read
    Given a message written by an agent of "caller" carries a context record naming thread "elsewhere" of another project
    When the agent of "caller" reads "elsewhere"
    Then the tool fails with code "thread_not_found"

  @mc
  Scenario: A deleted thread cannot be read
    Given thread "t2" was deleted
    When the agent of "caller" reads "t2"
    Then the tool fails with code "thread_not_found" saying "Thread t2 is no longer available."

  # Upstream #22452: an agent naming a thread by its bare id gets pointed at the right one.
  @mc @priority-low
  Scenario Outline: Reading a thread by a bare id suggests the full id only when that thread exists
    Given <thread>
    When the agent of "caller" reads "4f1c"
    Then the tool fails with code "thread_not_found" <hint>

    Examples:
      | thread                                     | hint                                               |
      | thread "mcp:4f1c" exists                   | ending in "Did you mean `mcp:4f1c`?"               |
      | thread "mcp:4f1c" was deleted              | with its usual message                             |
      | no thread "mcp:4f1c" exists                | with its usual message                             |

  # Upstream #38301: an agent that pasted a thread's link was told the thread was gone.
  @backlog @mc @priority-low
  Scenario Outline: Reading a thread by its link says which id to use
    Given thread "t2" exists
    When the agent of "caller" reads "t2" by <link>
    Then the tool fails with code "thread_not_found", saying that is a link and to pass "t2" instead
    And it does not say "t2" is no longer available

    Examples:
      | link                                |
      | its thread link                     |
      | a Markdown link that holds it       |

  @mc
  Scenario Outline: Interrupting a thread says what happened
    Given <situation>
    When the agent of "caller" interrupts "t2"
    Then the answer's status is <status>

    Examples:
      | situation                                              | status                            |
      | "t2" has a turn running                                | interrupt_requested               |
      | "t2" has no turn running                               | no_active_run                     |
      | the agent names a run of "t2" that already finished    | that run's final status           |

  @mc
  Scenario: Repeating a send with the same request key delivers it once
    Given the agent of "caller" sent "run the tests" to "t2" with request key "k1"
    When it repeats the send with request key "k1"
    Then "t2" received the message once

  # Upstream #38831: a steer that was delivered failed when it was repeated after the turn ended.
  @mc @backlog
  Scenario: Repeating a steer after its turn ended answers as the first time
    Given the agent of "caller" steered the running turn of "t2" with request key "k1"
    And that turn of "t2" has since finished
    When it repeats the steer with request key "k1"
    Then it is given the same message and run as before, and "t2" starts no work
    But a steer with a new request key is refused while "t2" is idle

  @mc
  Scenario: Two callers may use the same request key without losing a message
    Given thread "other" in "demo" runs in full-access mode with a turn running on "codex"
    When the agent of "caller" sends "from caller" to "t2" with request key "status"
    And the agent of "other" sends "from other" to "t2" with request key "status"
    Then "t2" received both messages

  @mc
  Scenario: Repeating an interrupt with the same request key interrupts once
    Given the agent of "caller" interrupted "t2" with request key "k1"
    When it repeats the interrupt with request key "k1"
    Then the turn of "t2" was interrupted once

  @mc
  Scenario: Repeating an interrupt that found nothing running leaves a later turn alone
    Given the agent of "caller" interrupted idle "t2" with request key "k1"
    And "t2" has a turn running
    When it repeats the interrupt with request key "k1"
    Then the answer's status is no_active_run
    And the new turn of "t2" was not interrupted

  @mc
  Scenario: A tool that fails as declared is marked as an error
    When an agent asks to read a thread that does not exist
    Then the tool call is marked as an error
    And it carries the failure code "thread_not_found"

  @mc
  Scenario: A refused thread command says why
    Given a thread has an active run
    When an agent asks to settle the thread
    Then the refusal carries the reason the MC gave, up to 1000 characters

  # Upstream #17145: "fix it and then settle this thread" was refused because the asking turn was still running.
  @mc
  Scenario Outline: An agent that settles its own thread settles it when its turn ends
    Given the agent in "Ship checkout" asks to settle "Ship checkout" during its turn
    Then the answer says the thread settles when the turn ends
    When <ending>
    Then "Ship checkout" is <outcome>

    Examples:
      | ending                                                  | outcome |
      | the turn completes                                      | settled |
      | the turn fails                                          | active  |
      | the user interrupts the turn                            | active  |
      | the user queues a message before the turn completes     | active  |

  # Upstream #31815: a notification that started another turn before the settle committed
  # dropped the agent's settle request, leaving the thread active.
  @mc
  Scenario Outline: A settle the agent asked for waits through automatic follow-ups
    Given the agent in "Ship checkout" asked to settle its own thread during its turn
    And <follow-up> starts another turn before the thread settles
    When <ending>
    Then "Ship checkout" is <outcome>

    Examples:
      | follow-up                         | ending                                         | outcome |
      | a background command notification | the follow-up turn completes                   | settled |
      | a delegated task's delivery       | the follow-up turn completes                   | settled |
      | a background command notification | the follow-up turn fails                       | active  |
      | a background command notification | the user sends a message                       | active  |
      | a background command notification | the user steers the follow-up turn             | active  |

  # Upstream #39221: a wake the turn no longer needed, cancelled before it started, kept the thread open.
  @backlog @mc
  Scenario: A settle the agent asked for goes through when a task's wake was cancelled unstarted
    Given the agent in "Ship checkout" delegated a task whose result waits to wake it
    And the agent read the task's result itself, so the wake was cancelled before it started
    And the agent asked to settle "Ship checkout" during the same turn
    When the turn completes
    Then "Ship checkout" is settled

  # Upstream #31815: the settle request is kept in the run's saved events and retried from them,
  # so it is no longer lost with the MC's memory.
  @mc
  Scenario: A settle waiting on the agent's turn survives an MC restart
    Given the agent in "Ship checkout" asked to settle its own thread during its turn
    And the MC restarts before the turn ends
    When the turn then completes
    Then "Ship checkout" is settled

  # Upstream #33255: links in thread tool results dropped the title the MC knew, so a client
  # without that environment showed a generic label.
  @mc
  Scenario Outline: A thread link from a thread tool carries the thread's title
    Given thread "t2" is titled "Fix (checkout)"
    When the agent of "caller" <calls>
    Then the link to "t2" in the result is labelled "Fix (checkout)"
    And the link still holds the exact id of "t2"

    Examples:
      | calls                                  |
      | lists threads                          |
      | reads "t2"                             |
      | sends "go on" to "t2"                  |
  # Upstream #26525: an agent outside any thread saw tools that only work for a thread and
  # failed on them unexplained, and listing threads without a project gave no way forward.
  @mc
  Scenario: An agent outside any thread is told which tools need a thread and how to list threads
    Given an agent outside HAL-C2 is signed in to the MC
    When it lists threads without naming a project
    Then it is told to name a project or ask for every project
    When it asks for threads of every project
    Then it receives the threads of every project
    And the tools that act as the calling thread say they need one

  # Upstream #26625: a launch on a model the provider does not offer made a thread that failed
  # a moment later.
  @mc
  Scenario: Launching a thread on a model the provider does not offer is refused
    When the agent of "caller" launches a thread in "demo" on a model its provider does not offer
    Then it fails with code "model_unavailable"
    And no thread is created

  # Upstream #39247: a launch is checked against the folder its thread will work in.
  @backlog @mc @plugin-opencode
  Scenario: A launched thread may use a model only its own project defines
    Given the project "demo" defines the OpenCode model "uni/medium-local" in its own configuration
    When the agent of "caller" launches a thread in "demo" on "uni/medium-local"
    Then the thread starts on that model

  # Upstream #26721: tools dropped arguments they do not take, so a launch lost its prompt and a
  # thread list its filter, and both said they succeeded.
  @mc @priority-high
  Scenario Outline: A tool given an argument it does not take refuses it
    When the agent of "caller" calls <tool> with "<argument>"
    Then it fails as invalid arguments naming "<argument>"

    Examples:
      | tool                   | argument    |
      | the thread launch tool | prompt      |
      | the thread list tool   | titleFilter |

  # Upstream #26765: agents read "settle this thread" as "finish up" and ended the turn without
  # settling, since only the tool's description said what settling is.
  @mc
  Scenario: Agents are told that settling a thread is done with the organize tool
    When an agent reads the orchestration instructions
    Then they say a request to settle a thread is carried out with the thread organize tool
  # Upstream #34489: only Claude set providerTurn.model, so Codex and Pi runs never reported the model they executed.
  @mc
  Scenario Outline: Codex and Pi runs report the model the provider executed
    Given a parent agent delegates a task to <provider>
    When the delegated turn completes and the parent inspects it with "task_status"
    Then the reported executed model matches the model <provider> ran

    Examples:
      | provider |
      | Codex    |
      | Pi       |
  # Upstream #29109: launching a thread with an unknown projectId failed as a generic internal error
  # instead of an invalid request naming the missing project.
  @mc
  Scenario: Launching a thread with an unknown project id fails as an invalid request
    When an agent calls hal_c2_thread_launch with a projectId that does not exist
    Then the call fails with invalid_request saying the project was not found

  # Upstream #29187: listing threads with an unknown explicit projectId returned an empty list
  # instead of failing with invalid_request.
  @mc
  Scenario: Listing threads with an unknown project id fails as an invalid request
    When an agent calls hal_c2_thread_list with an explicit projectId that does not exist
    Then the call fails with invalid_request saying the project was not found

  # Upstream #34674: threads whose foreground turn ended while waiting on background work were
  # reported as idle instead of waiting in thread lists.
  @mc
  Scenario: Listing threads counts a thread waiting on background work as waiting
    Given thread "t2" ended its foreground turn while waiting on a background command
    When an agent calls hal_c2_thread_list
    Then "t2" is listed with status "waiting" and included when filtering for live threads
  # Upstream #34895: reading a thread sent every merged and closed linked PR on every page.
  # The first page now lists only open/unknown-state PRs with watching and watchStartedAt plus
  # pullRequestCount; later pages and text continuations return only pullRequestCount;
  # list_thread_pull_requests still returns every linked PR.
  # Replaces the read half of "Listing or reading a thread shows every pull request linked to it" above.
  @mc
  Scenario: Reading a thread lists only open linked pull requests with watch state on the first page
    Given "t2" is linked to an open watched pull request and a merged pull request
    When the agent of "caller" reads the first page of "t2"
    Then the response includes pullRequestCount of 2
    And its pullRequests list contains only the open pull request with its watching flag and watchStartedAt time
    When the agent reads a subsequent page or text continuation of "t2"
    Then the response includes pullRequestCount of 2 and omits pullRequests
    And list_thread_pull_requests still returns both the open and merged pull requests
  # Upstream #35377: thread search returned the calling thread as an ordinary hit without saying
  # which thread belonged to the caller, causing agents to read their own thread by mistake.
  @mc
  Scenario: Thread search identifies the calling thread
    Given an agent in thread "t1" calls the thread search MCP tool
    When the search returns matching threads
    Then the result includes "currentThreadId" set to "t1" beside the matches
    And when called outside a thread context "currentThreadId" is null

  # Upstream #33428: t3_thread_read returns the newest items and fits in agent context.
  @mc @priority-high
  Scenario: An agent reads recent history first
    When an agent reads a long thread without a position
    Then the newest items arrive in chronological order within a 30,000-character target, always including at least one item
    And the agent can page backwards from the earliest returned position

  # Upstream #36610: thread reads wait for pending background work.
  @mc @priority-high
  Scenario: Reading a thread waits for required background work
    Given the root turn ended successfully with a background subagent holding completion
    When an agent reads that thread
    Then the read reports waiting just as the thread list does

  # Upstream #27814: t3_thread_list clamps an oversized limit instead of failing.
  @mc @priority-high
  Scenario: An oversized thread list request uses the largest page
    When an agent lists threads with a limit of 500
    Then the request succeeds with a limit of 100 and more threads can be read on subsequent pages

  # Upstream #36251: a send that needs an unrecoverable worktree fails before launch.
  @mc @priority-high
  Scenario: A send that needs an unrecoverable worktree fails before launch
    Given an idle thread whose missing worktree cannot be recreated
    When an agent messages it to start a new turn
    Then the send reports the restore failure and no turn starts

  # Upstream #36251: steering a live turn needs no worktree restore.
  @mc @priority-high
  Scenario: Steering a live turn needs no worktree restore
    Given a thread still running after its worktree disappeared
    When an agent steers that turn
    Then the running provider receives the message even if the checkout cannot be recreated

  # Upstream #31908: send errors now suggest a usable mode or the exact delegated thread id.
  @mc
  Scenario: A failed steer explains how to continue a finished thread
    Given a delegated thread has finished
    When the parent tries to steer or restart it
    Then the refusal explains that "auto" or "queue" starts another turn

  # Upstream #31908: send errors now suggest a usable mode or the exact delegated thread id.
  @mc
  Scenario: A mistyped delegated thread identifier suggests a live match
    Given a delegated thread exists with escaped colons in its command identifier
    When an agent messages the unescaped identifier
    Then the refusal suggests the exact stored identifier without sending anything

  # Upstream #36934: send and interrupt refusals distinguish the target permissions from the caller’s.
  @mc @priority-high
  Scenario: A cross-thread permission refusal explains the way forward
    Given a target thread has broader permissions than the calling agent
    When the agent tries to send to or interrupt that thread
    Then the refusal identifies the target and both modes and explains that an authorized user must act there because no approval is pending

  # Upstream #33455: hal_c2_thread_read could return payloads exceeding MCP clients' output caps
  # and still acknowledged a delegated child's final result even when its text was truncated.
  @mc
  Scenario: Reading a thread stays within the MCP byte budget and acknowledges child results only when untruncated
    Given a delegated child thread finished with a response larger than 30,000 UTF-8 bytes
    When the parent agent calls hal_c2_thread_read
    Then the returned payload fits within 30,000 UTF-8 bytes
    And the child result is not acknowledged until the agent reads its untruncated final turn

  @mc
  Scenario: Reading an answer the child took back does not acknowledge its result
    Given a delegated child thread finished its task and then rolled that turn back
    When the parent agent calls hal_c2_thread_read
    Then the answer is read, marked as rolled back
    And the child result is still to be delivered

  # Upstream #35858: thread reads now preview at most 5 open linked pull requests alongside
  # openPullRequestCount, and list_thread_pull_requests supports state filtering and offset/limit
  # pagination returning chains and total.
  # Refines "Reading a thread lists only open linked pull requests with watch state on the first page" above.
  @mc
  Scenario: Thread reads cap open pull request previews and list_thread_pull_requests filters and pages
    Given "t2" is linked to 7 open pull requests and 2 merged pull requests
    When an agent reads the first page of "t2"
    Then the response reports openPullRequestCount of 7 and pullRequestCount of 9
    And its pullRequests preview contains at most 5 open pull requests
    When the agent calls list_thread_pull_requests filtered by state "open" with limit 3 and offset 3
    Then the response returns the next 3 open pull request chains and total of 7

  # Upstream #33858: MCP thread list and read omitted whether a thread was waiting on a thread wait or background task.
  @mc
  Scenario: Listing and reading threads via MCP reports when a thread is waiting
    Given a thread is waiting on a thread wait or pending background task
    When an agent calls "hal_c2_thread_list" or "hal_c2_thread_read"
    Then the response reports that the thread is waiting, matching the sidebar's Waiting status

  # Upstream #29268: hal_c2_thread_list and hal_c2_thread_read returned large unbounded pages by default, flooding agent context windows.
  @mc
  Scenario: MCP thread list and read return compact pages by default
    Given a project has more than ten threads and a thread has long messages
    When an agent calls "hal_c2_thread_list" or "hal_c2_thread_read" without an explicit limit
    Then each page contains at most ten items and read items are truncated to a compact length
    And explicit limits and pagination cursors still retrieve additional items

  # Upstream #35644: pending request reads stripped each question option's preview field during schema encoding.
  @mc
  Scenario: Reading a pending request via MCP preserves question option previews
    Given a thread has a pending user-input question whose options include preview text
    When an agent reads the pending request with "hal_c2_pending_request_read"
    Then each returned option retains its preview text

  # Upstream #35907: hal_c2_attachment_prepare_upload returned only a relative upload path, so
  # MCP clients without the server base URL could not upload attachments directly.
  @mc
  Scenario: Preparing an MCP attachment upload returns an absolute upload URL
    Given an MCP client prepares an attachment upload for a thread
    When the MCP client calls "hal_c2_attachment_prepare_upload"
    Then the response includes an absolute upload URL alongside the relative upload path

  # Upstream #36083: when the orchestrator refused delegate_task, hal_c2_thread_interrupt,
  # task_cancel or create_threads, the MCP tool returned only a generic outer dispatch error.
  # task_cancel cancels the task either way, so its reply carries the reason the child's stop
  # was refused as interruptFailed.
  @mc
  Scenario Outline: MCP orchestration tools report why the orchestrator refused a command
    Given the orchestrator refuses the agent's "<tool>" with a reason of its own
    When the agent of "caller" calls "<tool>"
    Then the reply carries the orchestrator's own reason, not only a generic dispatch failure

    Examples:
      | tool                    |
      | delegate_task           |
      | hal_c2_thread_interrupt |
      | task_cancel             |
      | create_threads          |

  # Upstream #36961: thread list included threads delegated from a linked environment alongside
  # ordinary user threads.
  @mc
  Scenario: Thread list omits tasks delegated from a linked environment
    Given a project contains ordinary threads and a task thread delegated from a linked environment
    When an agent calls "hal_c2_thread_list"
    Then the delegated task thread is omitted from the listing

  # Upstream #30226: launching a thread with a worktree strategy via MCP started from local baseRef
  # even when newWorktreesStartFromOrigin was enabled.
  @mc
  Scenario: Launching a thread in a worktree via MCP honours the new-worktree origin setting
    Given the server setting to start new worktrees from origin is enabled and "origin/main" is ahead of local "main"
    When an agent calls "hal_c2_thread_launch" with a worktree strategy targeting "main"
    Then the new worktree starts from the fetched "origin/main" rather than the stale local "main"

  # Upstream #36682: launching a thread with an initial message via hal_c2_thread_launch or
  # create_threads committed the thread and its first run as two separate commands, flashing the
  # thread in Inbox before Working and leaving an empty thread if the first message was refused.
  @mc
  Scenario: MCP-launched threads commit their initial run atomically without flashing in Inbox
    When an agent launches a new thread with an initial message via hal_c2_thread_launch or create_threads
    Then the thread and its initial run are committed together so clients see it in Working immediately
    And if the initial message is refused, no empty thread is left behind

  # The storage cleanup is the user's to set (features/settings/storage.feature); an agent reads
  # and runs it as it is set.
  @mc
  Scenario: An agent reads what the storage cleanup would do with its project's worktrees
    Given the user turned on deleting worktrees idle for 8 days
    And "demo" has an idle worktree with nothing to lose and one with uncommitted changes
    When the agent of "caller" reads what the storage cleanup would do
    Then it reads that the first would be removed, why the second stays, and the rules in force
    And both worktrees are still there

  @mc @priority-high
  Scenario: An agent runs the storage cleanup for its own project
    Given the user turned on deleting worktrees idle for 8 days
    And "demo" has an idle worktree with nothing to lose and one with uncommitted changes
    And another project has an idle worktree with nothing to lose
    When the agent of "caller" runs the storage cleanup
    Then it is told that the first was removed, its size, and why the second stays
    And the worktrees with uncommitted changes and of the other project are still there

  @mc @priority-high
  Scenario: An agent's cleanup removes nothing while the user's rules are off
    Given "demo" has an idle worktree with nothing to lose and one with uncommitted changes
    When the agent of "caller" runs the storage cleanup
    Then it is told which settings are off and that only the user can turn one on
    And both worktrees are still there

  # Nothing settles a delegated worker's thread, so no rule may wait for that.
  @mc @priority-high
  Scenario: A delegated worker's worktree goes once its pull request is squash merged
    Given the user turned on deleting merged worktrees
    And the agent of "caller" delegated a task with a worktree of its own, which has finished
    And the worker's pull request was squash merged
    When the agent of "caller" runs the storage cleanup
    Then the worker's worktree is removed although its thread was never settled
