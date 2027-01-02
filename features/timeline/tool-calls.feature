# Sources:
#   https://github.com/pingdotgg/t3code/pull/39146
#   https://github.com/pingdotgg/t3code/pull/32697
#   https://github.com/pingdotgg/t3code/pull/38106
#   https://github.com/pingdotgg/t3code/pull/26751
#   https://github.com/pingdotgg/t3code/pull/32684
#   https://github.com/pingdotgg/t3code/pull/37468
#   https://github.com/pingdotgg/t3code/pull/38946
#   https://github.com/pingdotgg/t3code/pull/38832
#   https://github.com/pingdotgg/t3code/pull/38458
#   https://github.com/pingdotgg/t3code/pull/35680
#   https://github.com/pingdotgg/t3code/pull/30290
#   https://github.com/pingdotgg/t3code/pull/24042
#   https://github.com/pingdotgg/t3code/pull/36321
#   https://github.com/pingdotgg/t3code/pull/34332
#   https://github.com/pingdotgg/t3code/pull/30806
#   https://github.com/pingdotgg/t3code/pull/36793
#   https://github.com/pingdotgg/t3code/pull/21652
#   https://github.com/pingdotgg/t3code/pull/33131
#   https://github.com/pingdotgg/t3code/pull/32833
#   https://github.com/pingdotgg/t3code/pull/34333
#   https://github.com/pingdotgg/t3code/pull/33832
#   https://github.com/pingdotgg/t3code/pull/33829
#   https://github.com/pingdotgg/t3code/pull/34344
#   https://github.com/pingdotgg/t3code/pull/33772
#   https://github.com/pingdotgg/t3code/pull/29878
#   https://github.com/pingdotgg/t3code/pull/23351
#   https://github.com/pingdotgg/t3code/pull/21542
#   https://github.com/pingdotgg/t3code/pull/27110
#   https://github.com/pingdotgg/t3code/pull/26529
#   https://github.com/pingdotgg/t3code/pull/24937
#   https://github.com/pingdotgg/t3code/pull/23227
#   https://github.com/pingdotgg/t3code/pull/23595
#   https://github.com/pingdotgg/t3code/pull/20101
#   https://github.com/pingdotgg/t3code/pull/21146
#   https://github.com/pingdotgg/t3code/pull/24521
#   https://github.com/pingdotgg/t3code/pull/19238
#   https://github.com/pingdotgg/t3code/pull/15674
#   https://github.com/pingdotgg/t3code/pull/15747
#   https://github.com/pingdotgg/t3code/pull/18831
#   https://github.com/pingdotgg/t3code/pull/19810
#   https://github.com/pingdotgg/t3code/pull/19767
#   https://github.com/pingdotgg/t3code/pull/17561
#   https://github.com/pingdotgg/t3code/pull/17211
#   https://github.com/pingdotgg/t3code/pull/17948
#   https://github.com/pingdotgg/t3code/pull/16284
#   https://github.com/pingdotgg/t3code/pull/13140
#   https://github.com/pingdotgg/t3code/pull/15094
#   https://github.com/pingdotgg/t3code/pull/18761
#   https://github.com/pingdotgg/t3code/pull/18865
#   https://github.com/pingdotgg/t3code/pull/18897
#   https://github.com/pingdotgg/t3code/pull/18898
#   https://github.com/pingdotgg/t3code/pull/19654
#   https://github.com/pingdotgg/t3code/pull/20036
#   https://github.com/pingdotgg/t3code/pull/15475
#   https://github.com/pingdotgg/t3code/pull/15037
#   https://github.com/pingdotgg/t3code/pull/16199
#   https://github.com/pingdotgg/t3code/pull/15968
#   https://github.com/pingdotgg/t3code/pull/16283
#   https://github.com/pingdotgg/t3code/pull/13386 (a tool's progress does not split the answer)
#   https://github.com/pingdotgg/t3code/pull/2829
#   docs/user/activity-log.md
#   packages/client-runtime/src/halC2ToolSummary.ts, halC2ToolSummary.test.ts (summary counting rules)
#   packages/client-runtime/src/work-log/commandLabel.ts (a command's program, the shell wrapper left out)
#   packages/client-runtime/src/work-log/presentation.ts (command echo, viewed image, summaries), userInput.ts (answer preview), scrollAnchor.ts (group position)
#   apps/web/src/components/chat/MessagesTimeline.tsx (Tool calls group, Tool call failed, tool statuses, workEntryIconName)
#   apps/web/src/components/chat/V2ItemInspector.tsx (call details, file changes, Open diff)
#   apps/web/src/components/chat/ChangedFilesTree.tsx (heading counts and totals, folder totals, per-turn expansion, right click)
#   apps/web/src/components/chat/DiffStatLabel.tsx
#   apps/web/src/components/DiffPanel.tsx
#   apps/tui/src/timeline.ts (+N previous tool calls, changed files per message)
#   apps/mobile/src/features/threads/thread-work-log.tsx (tool icons, copy on long press, failure and usage limit rows)
#   apps/mobile/src/lib/threadActivity.ts (live row, rows that stand alone, delegations, workspace preparation)
#   apps/tui/src/worklog.ts (tool statuses)
#   packages/shared/src/toolOutput.ts (toolOutputIndicatesFailure: output that says a completed command failed)
#   packages/shared/src/halC2McpToolPresentation.ts (how a call to HAL-C2's own tool is named and recognised)
#   apps/tui/src/diffSplit.ts
#   apps/tui/src/components/MessagesTimeline.tsx (changed-files tree, open diff per turn and per file)
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex (command, file, web and tool items)
#   https://github.com/MoonshotAI/kimi-code/blob/%40moonshot-ai/kimi-code%402.3.1/packages/acp-server/src/events-map.ts (Kimi's tool calls)
#   https://github.com/MoonshotAI/kimi-code/blob/%40moonshot-ai/kimi-code%402.3.1/packages/agent-core-v2/docs/wire-manifest.d.ts (Kimi's session records)
#   apps/server-ex/lib/hal_c2/acp/kimi.ex (Kimi's subagents, read from those records)
#   packages/contracts/src/rpc.ts (orchestration.getTurnDiff, orchestration.getFullThreadDiff)
#   https://github.com/pingdotgg/t3code/pull/15056
#   https://github.com/pingdotgg/t3code/pull/15384
#   https://github.com/pingdotgg/t3code/pull/15505
#   https://github.com/pingdotgg/t3code/pull/15506
#   https://github.com/pingdotgg/t3code/pull/22131
#   https://github.com/pingdotgg/t3code/pull/22895
#   https://github.com/pingdotgg/t3code/pull/26304
#   https://github.com/pingdotgg/t3code/pull/21378
#   https://github.com/pingdotgg/t3code/pull/29844
#   https://github.com/pingdotgg/t3code/pull/27841
#   https://github.com/pingdotgg/t3code/pull/30318
#   https://github.com/pingdotgg/t3code/pull/30479
#   https://github.com/pingdotgg/t3code/pull/30724
#   https://github.com/pingdotgg/t3code/pull/30000
#   https://github.com/pingdotgg/t3code/pull/29736
#   https://github.com/pingdotgg/t3code/pull/29737
#   https://github.com/pingdotgg/t3code/pull/28631
#   https://github.com/pingdotgg/t3code/pull/30389
#   https://github.com/pingdotgg/t3code/pull/29309
#   https://github.com/pingdotgg/t3code/pull/25835
#   https://github.com/pingdotgg/t3code/pull/33647
#   https://github.com/pingdotgg/t3code/pull/33957
#   https://github.com/pingdotgg/t3code/pull/30473
#   https://github.com/pingdotgg/t3code/pull/22349
#   https://github.com/pingdotgg/t3code/pull/21968
#   https://github.com/pingdotgg/t3code/pull/34883
#   https://github.com/pingdotgg/t3code/pull/35022
#   https://github.com/pingdotgg/t3code/pull/35408
#   https://github.com/pingdotgg/t3code/pull/35549
#   https://github.com/pingdotgg/t3code/pull/33347
#   https://github.com/pingdotgg/t3code/pull/36116
#   https://github.com/pingdotgg/t3code/pull/36497

Feature: Tool calls and file changes
  The agent's work shows as tool calls between its messages. Calls group into a short
  summary, open into their details, and file changes lead to a diff of the turn.

  Background:
    Given a connected environment with the project "shop"
    And the user is looking at a thread in "shop"

  # A new tool call still separates two messages. Progress on a tool already shown does not,
  # so a table or link the agent is writing is not cut in two.
  @mc @shared
  Scenario: A running command's progress does not split the agent's message in two
    Given the agent is writing a message
    And a command it started in the background reports progress in the middle of the message
    Then the message stays one message
    And the text the agent writes after the progress is part of it

  # TUI: implemented in apps/tui/src/timeline.ts
  @shared
  Scenario: Consecutive tool calls in a running turn show only the latest
    Given the agent has run five tool calls in a row in the running turn
    Then the latest tool call is shown
    And the other four are behind "+4 previous tool calls"

  @shared
  Scenario: The previous tool calls can be shown and hidden again
    Given the agent has run five tool calls in a row in the running turn
    When the user shows the previous tool calls
    Then all five tool calls are shown
    When the user hides them again
    Then the other four are behind "+4 previous tool calls"

  # The running group is one line: what the agent is doing now, with the count of the calls
  # before it at its end. It changes as calls land and never animates.
  # Proved by tst_Timeline.qml (test_runningToolCallsReadAsOneLiveRow), not yet by a step (hal-c2/hal-c2#213).
  # TUI: one row, the count in its right-hand part (apps/tui/src/host/timelineState.ts).
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A running turn's tool calls read as one live row
    Given the agent has run five tool calls in a row in the running turn
    Then one row shows the latest tool call with "+4 previous tool calls" beside it
    When the agent starts a sixth tool call
    Then the row shows the sixth tool call with "+5 previous tool calls" beside it
    When the user opens the row
    Then all six tool calls are shown

  # TUI: a subagent's row is never folded away (apps/tui/src/host/timelineState.ts).
  @shared @backlog-desktop @backlog-mobile
  Scenario: A subagent's row stays beside the live row
    Given the agent delegated a task and then ran three tool calls in the running turn
    Then the subagent's row is shown
    And the latest tool call is shown with "+2 previous tool calls" beside it

  @shared @backlog-desktop @backlog-mobile
  Scenario: A command whose output cannot be fetched says so
    Given the agent ran a command that finished
    And the MC cannot supply its output
    When the user opens the command's details
    Then the details read "Output unavailable" rather than loading

  @shared @backlog-desktop @backlog-mobile
  Scenario: An older reply never replaces a newer one
    Given the agent's command is still running and printing
    And the user has opened the command's details
    When the output is fetched again and the second reply arrives before the first
    Then the details show the second reply's output

  # Upstream #16284: the live row also says what the agent is thinking about.
  @backlog-desktop @backlog-mobile @shared
  Scenario: The live row shows the first sentence of the agent's latest thought
    Given the agent is running a tool call in the running turn
    When the agent thinks "Checking the tax tables first. Then the cart."
    Then the live row shows "Checking the tax tables first." above the running tool call
    When the turn ends
    Then the thought folds away with the row

  @shared
  Scenario: A group of tool calls reads as a summary of what the agent did
    Given the agent ran two commands and sent messages to three threads
    When the user reads the activity group
    Then it reads "Ran 2 commands and sent messages to 3 threads"

  @shared
  Scenario: A summary names at most two kinds of work
    Given the agent ran commands, changed files, searched the web and read files
    When the user reads the activity group
    Then the summary names commands and file changes
    And it counts the rest instead of naming them

  @shared
  Scenario: Failed calls are not counted as work done
    Given the agent sent three messages and one of them failed
    When the user reads the activity group
    Then the summary counts two messages sent

  # A lone call reads as itself; the thought, which is not counted, makes each group a summary.
  @desktop @mobile @tui
  Scenario Outline: A summary says what kind of work the calls were
    Given the activity group holds a thought and <calls>
    When the user reads the activity group
    Then it reads "<summary>"

    Examples:
      | calls                                          | summary                             |
      | one file read                                  | Read 1 file                         |
      | edits to three different files                 | Changed 3 files                     |
      | two edits to the same file                     | Changed 1 file                      |
      | one command                                    | Ran 1 command                       |
      | two web searches                               | Searched the web 2 times            |
      | one search of the project's code               | Searched code 1 time                |
      | three browser calls                            | Used browser 3 times                |
      | two device controls                            | Used device controls 2 times        |
      | one tool with no more specific kind            | Used 1 tool                         |
      | two progress updates                           | Received 2 updates                  |
      | one thread the agent created                   | Created 1 thread                    |
      | two links of a pull request and one check      | Linked 2 pull requests and checked linked pull requests |
      | one pull request unlinked                      | Unlinked 1 pull request             |
      | two checks of the linked pull requests         | Checked linked pull requests 2 times |

  @desktop @mobile @tui
  Scenario: Reasoning is left out of a group's counts
    Given the activity group holds two thoughts and one command
    When the user reads the activity group
    Then it reads "Ran 1 command"

  @desktop @mobile @tui
  Scenario Outline: A group of only reasoning reads as a thought
    Given the activity group holds <thoughts>
    When the user reads the activity group
    Then it reads "<summary>"

    Examples:
      | thoughts       | summary       |
      | one thought    | Thought       |
      | three thoughts | Thought (×3)  |

  @desktop @mobile @tui
  Scenario: Calls through a named integration are summarised by its name
    Given the activity group holds two calls through the "Chrome" integration and one command
    When the user reads the activity group
    Then it reads "Used Chrome integration and ran 1 command"

  @desktop @mobile @tui
  Scenario Outline: Several integrations are named in a list
    Given the activity group holds calls through <sources>
    When the user reads the activity group
    Then it reads "<summary>"

    Examples:
      | sources                                         | summary                                  |
      | the "Chrome" and "Slack" integrations           | Used Chrome and Slack integrations       |
      | the "Chrome", "Slack" and "Linear" integrations | Used Chrome, Slack, and Linear integrations |
      | the built-in browser and computer controls      | Used Browser and Computer Use            |

  @desktop @mobile @tui
  Scenario: Calls a summary leaves out are counted
    Given the activity group holds commands, file changes and four web searches
    When the user reads the activity group
    Then the summary names commands and file changes
    And it ends with "Performed 4 other actions"

  # Legacy: packages/client-runtime/src/halC2ToolSummary.ts (summarizeHalC2ToolCalls)
  @desktop @mobile @tui
  Scenario Outline: A summary says what the agent did through HAL-C2's own tools
    Given the activity group holds a thought and <calls>
    When the user reads the activity group
    Then it reads "<summary>"

    Examples:
      | calls                                                   | summary                                  |
      | two tasks delegated to subagents                        | Delegated 2 tasks                        |
      | the same task cancelled twice                           | Requested cancellation of 1 task         |
      | one thread read and the same thread read again          | Read 1 thread                            |
      | one wait on a thread                                    | Waited on 1 thread                       |
      | one scheduled task created                              | Scheduled 1 task                         |
      | one scheduled task run on request                       | Requested 1 scheduled task run           |
      | a queued message edited and another reordered           | Edited 1 queued message and reordered 1 queued run |
      | a pending question answered                             | Answered 1 pending question request      |
      | one handoff to a worktree                               | Handed off to 1 worktree                 |
      | one project registered and one cloned                   | Registered 1 project and cloned 1 repository |
      | two attachments sent to one thread                      | Sent 2 attachments to 1 thread           |

  # Legacy: packages/client-runtime/src/halC2ToolSummary.ts (phrase: "Tried to …")
  @desktop @mobile @tui
  Scenario: A summary of calls that all failed says what the agent tried
    Given the activity group holds two attempts to send a message that both failed
    When the user reads the activity group
    Then it reads "Tried to send 2 messages"
    And the group is marked as having a failure

  # Legacy: packages/client-runtime/src/halC2ToolSummary.ts (readResult, halC2ToolResultIndicatesFailure)
  @desktop @mobile @tui
  Scenario: A HAL-C2 tool call that answered with an error counts as failed though the provider finished it
    Given the provider reported a HAL-C2 tool call as completed
    And the tool's answer says it is an error
    When the user reads the activity group
    Then the call is shown as failed

  # Legacy: packages/shared/src/halC2McpToolPresentation.ts (displayName per tool)
  @desktop @mobile @tui
  Scenario Outline: A call to one of HAL-C2's own tools is named for what it does
    Given the agent called HAL-C2's "<tool>" tool
    Then the call reads "<label>"

    Examples:
      | tool                    | label                              |
      | delegate_task           | Delegate a child task              |
      | hal_c2_thread_wait      | Wait for a HAL-C2 thread           |
      | hal_c2_thread_read      | Read a HAL-C2 thread               |
      | hal_c2_thread_interrupt | Interrupt a HAL-C2 thread          |
      | task_cancel             | Cancel delegated task              |
      | link_pull_request       | Link a pull request                |
      | subscribe_pull_request  | Subscribe to pull request news     |
      | preview_open            | Open a page in the preview browser |
      | device_screenshot       | Take a screenshot of the device    |

  # Upstream #19767 made unwatch calls read as plain sentences. HAL-C2 has no unwatch tool, only
  # unsubscribe_pull_request, and its surfaces name a call once, whatever its state (the status
  # beside it says if it is running or stopped). Review guide and task cancel labels: see above
  # and "An agent's guide requests are named in the thread's work log".
  @tui
  Scenario: Unsubscribing from pull request news is named for what it does
    Given the agent called HAL-C2's "unsubscribe_pull_request" tool
    Then the call reads "Unsubscribe from pull request news"

  # Upstream #26751: the work log says what an agent did to a pull request.
  @backlog @shared
  Scenario Outline: An agent's work on a pull request is named for what it does
    When the agent <action> through HAL-C2's own tools
    Then the work log reads "<label>"

    Examples:
      | action                | label                 |
      | reads a pull request  | Read a pull request   |
      | merges a pull request | Merged a pull request |

  # Legacy: packages/shared/src/halC2McpToolPresentation.ts (resolveHalC2McpToolName: provider prefixes, "completed" suffix)
  @desktop @mobile @tui
  Scenario Outline: HAL-C2's own tools are recognised however the provider writes their names
    Given the agent called HAL-C2's thread-reading tool and the provider named it "<name>"
    Then the call reads "Read a HAL-C2 thread"

    Examples:
      | name                              |
      | mcp__hal-c2__hal_c2_thread_read   |
      | mcp__hal_c2__hal_c2_thread_read   |
      | hal-c2.hal_c2_thread_read         |
      | hal-c2:hal_c2_thread_read         |
      | hal_c2_thread_read                |
      | hal-c2 · hal_c2_thread_read       |
      | hal_c2_thread_read completed      |

  # Upstream #13140: a thread read names the thread by its title now and links to it.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario Outline: Reading another thread names that thread
    Given the agent <state> HAL-C2's thread-reading tool on thread "t2"
    And "t2" is titled "Fix checkout"
    Then the call reads "<label>"
    And the call links to "t2"

    Examples:
      | state             | label                            |
      | is calling        | Reading thread “Fix checkout”    |
      | called            | Read thread “Fix checkout”       |
      | failed to call    | Failed to read thread “Fix checkout” |

  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario Outline: A thread read on a thread the client cannot show stays generic
    Given the agent called HAL-C2's thread-reading tool on thread "t2"
    And "t2" is <state>
    Then the call reads "Read a HAL-C2 thread"
    And the call links nowhere

    Examples:
      | state     |
      | unknown   |
      | archived  |
      | deleted   |

  # Legacy: packages/shared/src/halC2McpToolPresentation.ts (a tool of another server is not claimed)
  @desktop @mobile @tui
  Scenario: A tool of another server with the same name is not shown as HAL-C2's
    Given the agent called a tool named "mcp__other-server__hal_c2_thread_read"
    Then the call is shown as an ordinary tool call
    And it does not carry HAL-C2's name for the tool

  @desktop @mobile @tui
  Scenario: A group with a failed call is marked as having a failure
    Given the activity group holds a command that exited with a failure
    When the user reads the activity group
    Then the group is marked as having a failure

  # Legacy: packages/shared/src/toolOutput.ts (toolOutputIndicatesFailure),
  # packages/client-runtime/src/work-log/presentation.ts, apps/server/src/orchestration-v2/WireProjection.ts
  @desktop @mobile @tui
  Scenario Outline: A command the provider called finished is shown as failed when its output says it failed
    Given the provider reported a command as completed
    And the command's output says <output>
    When the user reads the activity group
    Then the command is shown as failed

    Examples:
      | output                                              |
      | "No such file or directory"                         |
      | "command not found"                                 |
      | "exited with exit code 1"                           |
      | "Cannot find path 'C:\x' because it does not exist" |

  @desktop @mobile @tui
  Scenario: A command whose output merely mentions a zero exit code stays a success
    Given the provider reported a command as completed
    And the command's output says "exited with exit code 0"
    When the user reads the activity group
    Then the command is shown as succeeded

  # Upstream #23351: the failure text heuristic overrode a reported exit code of 0, so a grep for "ENOENT" showed as failed.
  @mc @desktop @mobile @tui @priority-high @backlog-desktop
  Scenario Outline: A command that exited 0 is a success whatever its text says
    Given the provider reported a command as completed with exit code 0
    And the command's <part> says <text>
    When the user reads the activity group
    Then the command is shown as succeeded

    Examples:
      | part    | text                                |
      | output  | "ENOENT: no such file or directory" |
      | output  | "exit code 2"                       |
      | command | "rg \"ENOENT\""                     |

  # Upstream #21146: reasoning rows are no longer scanned for failure text.
  @backlog-desktop @backlog-mobile @desktop @mobile @tui
  Scenario: Reasoning that mentions a failed exit code is not shown as a failed call
    Given the agent's reasoning says "the last command exited with exit code 1"
    When the user reads the activity group
    Then the reasoning is not marked as failed
    And the group is not marked as having a failure

  @shared
  Scenario: A group opens into each call's details
    Given a collapsed group of tool calls
    When the user opens the group
    Then each call shows its command or input, its status and its exit code
    When the user closes the group
    Then the calls collapse back into the summary

  # Upstream #15674: one visible tool call is shown as its own row that opens with one tap;
  # several calls keep their summary group, and a live row keeps its state when a second arrives.
  @backlog @mobile
  Scenario: A lone tool call opens its details with one tap
    Given the agent made a single tool call between two messages
    When the user taps the tool call
    Then its details are shown
    And no group of one call is shown around it
    When the agent makes a second call beside it
    Then the two calls are grouped and the call the user opened stays open

  # Upstream #18831: Enter on a control inside an open tool row collapsed the row instead.
  @backlog @desktop @priority-low
  Scenario: A control inside an open tool row works from the keyboard
    Given the user opened a tool call that offers "Open diff"
    When the user moves the keyboard focus to "Open diff" and presses Enter
    Then the diff opens
    And the tool call stays open

  @desktop
  Scenario Outline: A command's details say how it ended
    Given the agent ran a command that exited with code <code>
    When the user opens the command's details
    Then the details show its input
    And they say "Process exited with code <code>" as <tone>

    Examples:
      | code | tone      |
      | 0    | a success |
      | 2    | a failure |

  @desktop
  Scenario: A command that has not exited gives no exit code
    Given the agent's command is still running
    When the user opens the command's details
    Then the details show its input
    And no exit code is shown

  # Upstream #15094: an opened command streams its output while it runs.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: An opened command shows its output while it runs
    Given the agent's command is still running and printing
    When the user opens the command's details
    Then the output printed so far is shown
    And new output is added as it is printed, at most every 100 ms
    And once the command ends the output is replaced by the output the thread kept

  # Upstream #19810: the Running banner offers the full command when its title is clipped.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A background command too long for the Running banner can be read in full
    Given the agent runs a background command too long for the Running banner
    When the user asks for the command's details from the banner
    Then the whole command is shown
    And no details are offered when the command fits

  # Upstream #15094: a finished command's final output is fetched when its row is opened.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A finished command's output is fetched when it is opened
    Given the agent ran a command that finished
    When the user opens the command's details
    Then the command's final output is shown

  @mc
  Scenario: Command output does not ride the thread
    Given the agent's command prints 17 MB of output
    And no client has opened the command's details
    Then no client receives any of that output
    And the thread's history and stream do not grow by it

  @mc
  Scenario: A running command keeps only the last 64K bytes of output
    Given the agent's command has printed more than 64K bytes
    When the user opens the command's details
    Then the last 64K bytes are shown

  @mc
  Scenario Outline: Output cut to its last 64K bytes shows no stray characters
    Given the 64K bytes kept of a running command's output start inside <part>
    When the user opens the command's details
    Then the output shown starts after it

    Examples:
      | part                   |
      | a colour code          |
      | a multi-byte character |

  @mc
  Scenario: A colour code printed in two pieces shows once it is whole
    Given a running command has printed the first half of a colour code
    When the user opens the command's details
    Then no part of the colour code is shown
    And once the rest is printed the output has the colour

  @mc
  Scenario: A client that falls behind is sent the whole tail again
    Given a client watching a running command falls more than 16 KB behind
    Then it is sent the whole kept output instead of the missed parts, at most every 500 ms
    And what it shows afterwards matches what a client that kept up shows

  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Progress bars in command output show only their latest frame
    Given the agent's command draws a progress bar that redraws its line
    When the user opens the command's details
    Then the progress bar is shown once, at its latest state
    And the output's colours are shown
    And other terminal control codes are not shown

  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Coloured command output stays readable
    Given the agent's command prints dark text on a dark background
    When the user opens the command's details
    Then that text is drawn in a colour readable on its background

  # Upstream #21542: extended underline codes were read as unrelated codes, so a curly
  # underline turned text italic and an underline colour reset bold and red.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario Outline: Underline styles in command output leave the other styles alone
    Given the agent's command prints bold red text and then <code>
    When the user opens the command's details
    Then the text after it is still bold and red
    And <underline>

    Examples:
      | code                                  | underline                         |
      | a curly underline                     | it is underlined, not italic      |
      | underline off, in its colon form      | it is not underlined              |
      | a 24-bit underline colour             | its underline colour is not drawn |
      | a 256-colour underline colour         | its underline colour is not drawn |
      | a colon-form 24-bit underline colour  | its underline colour is not drawn |

  # Upstream #29736: a control code with a fractional or unsupported parameter threw or dropped
  # earlier output.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario Outline: A control code with parameters the output does not support leaves the text alone
    Given the agent's command prints "a", "b" and "c" on three lines, then <code>, then "X"
    When the user opens the command's details
    Then the output reads "a", "b" and "cX" on three lines

    Examples:
      | code                                          |
      | a cursor move up by "1.5" rows                |
      | an erase of the display with an intermediate byte |
      | a cursor move with a colon parameter          |

  # Upstream #30479: a title sequence left open before the next escape swallowed the rest of the line.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: Text after a title sequence left open still shows
    Given the agent's command sets a title without ending it, then prints "red" in red
    When the user opens the command's details
    Then the output reads "red" in red
    And a title or link sequence ended properly, or split across two writes, is still hidden

  # Upstream #30724: only four character-set sequences were read whole; any other escape with
  # intermediate bytes printed its last byte, so "before ESC#8 after" read "before8after".
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario Outline: An escape sequence with intermediate bytes is hidden whole
    Given the agent's command prints "before", then <sequence>, then "after"
    When the user opens the command's details
    Then the output reads "beforeafter"

    Examples:
      | sequence                                |
      | the screen alignment test "ESC # 8"     |
      | the UTF-8 selection "ESC % G"           |
      | the 96-character set "ESC - A"          |
      | the multi-byte designation "ESC ( % 5"  |

  # Upstream #29737: unsupported erase modes were read as erasing the whole line or display.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario Outline: An erase mode the output does not support leaves the text alone
    Given the agent's command prints "a", "b" and "c" on three lines, then <code>, then "X"
    When the user opens the command's details
    Then the output reads "a", "b" and "cX" on three lines

    Examples:
      | code                         |
      | an erase of the line, mode 3 |
      | an erase of the display, mode 4 |

  @desktop
  Scenario: A file search's details list where each match is
    Given the agent searched the files and found "cart.total" in "src/cart.ts" at line 12 column 4
    When the user opens the search's details
    Then the match is listed as "src/cart.ts:12:4" with its preview line

  @desktop
  Scenario Outline: A web search's details link only to safe addresses
    Given the agent searched the web and a result has the address <address>
    When the user opens the search's details
    Then the result is <shown>

    Examples:
      | address                   | shown                                  |
      | "https://example.com/tax" | a link titled with the page's title    |
      | "javascript:alert(1)"     | its title as plain text with no link   |

  @desktop
  Scenario: A web result without a title shows its address or a generic name
    Given the agent searched the web and a result has no title
    When the user opens the search's details
    Then the result shows its address
    And a result with neither is called "Search result"

  @desktop
  Scenario: A to-do list's details show what is done
    Given the agent's plan has one finished step "Add the tax line" and one open step "Write tests"
    When the user opens the plan's details
    Then the finished step is marked done and the open step is marked not done

  @desktop
  Scenario: A file change's details name the file relative to the project
    Given the agent changed "/work/shop/src/cart.ts" adding 3 lines and removing 1
    When the user opens the file change's details
    Then the details show "src/cart.ts" with "+3" and "-1"
    And the details offer "Open diff" for that file

  # Upstream #39146: a file in the home folder was shown as if it were inside the project.
  @backlog @shared
  Scenario: A file in the home folder is shown by its home path
    Given the agent of a thread in "shop" read and then changed "~/.claude/CLAUDE.md"
    When the user looks at the work log and opens both calls' details
    Then each names the file "~/.claude/CLAUDE.md"
    And none of them puts it inside "shop"

  # Upstream #26304: "Open diff" on a tool call opens the patch that call recorded, not the turn's
  # checkpoint diff, so it works in a project that is not a Git repository.
  @desktop @tui @backlog-desktop
  Scenario Outline: Opening a tool call's diff shows the change that call made
    Given the project <kind>
    And the agent changed "src/cart.ts" in a tool call
    When the user chooses "Open diff" on that tool call
    Then the diff view shows the change that tool call made to "src/cart.ts"
    And the diff view says it shows one tool call

    Examples:
      | kind                        |
      | is a Git repository         |
      | is not a Git repository     |
  # Upstream #26529: Claude's edits recorded its raw JSON result, so "Open diff" showed JSON.
  @mc @desktop @tui @backlog-desktop @plugin-claude
  Scenario Outline: Opening a Claude edit's diff shows a diff
    Given Claude <edit> in a tool call
    When the user chooses "Open diff" on that tool call
    Then <shown>

    Examples:
      | edit                                      | shown                                                     |
      | edited "src/cart.ts"                      | the diff view shows the lines Claude changed               |
      | wrote the new file "src/basket.ts"        | the diff view shows "src/basket.ts" as an added file       |
      | wrote an empty new file "src/empty.ts"    | the diff view says there is no patch for this selection    |
      | failed to edit "src/cart.ts"              | the tool call shows Claude's error                         |

  # A failed edit keeps the patch it proposed, which looks like any other (review of #4346).
  @desktop @tui @backlog-desktop
  Scenario: The diff of an edit that failed says it was not applied
    Given the agent's edit of "src/cart.ts" failed after it proposed a patch
    When the user chooses "Open diff" on that tool call
    Then the diff view shows the change that tool call made to "src/cart.ts"
    And the diff view says the edit failed and was not applied

  # Upstream #28631: only the first diff of an ACP tool call that changed several files reached
  # its patch, though every file was listed.
  @mc @desktop @tui @backlog-desktop
  Scenario: Opening the diff of an ACP tool call that changed several files shows each change
    Given an ACP agent changed "src/a.ts" and "src/b.ts" in one tool call
    When the user chooses "Open diff" on that tool call
    Then the diff view shows the change to "src/a.ts" and the change to "src/b.ts"

  # Upstream #29309: Claude and ACP agents record edits by absolute path, so a file named in their
  # tool-call diff opened nothing and had no Open or Reveal items.
  @desktop @tui @backlog-desktop
  Scenario Outline: A file in a tool call's diff named by its absolute path <opens>
    Given the project "shop" is at "/home/me/shop"
    And the agent changed "<path>" in a tool call
    When the user opens that tool call's diff and chooses the file's name
    Then <opens>

    Examples:
      | path                       | opens                                       |
      | /home/me/shop/src/cart.ts  | "src/cart.ts" opens in a file tab           |
      | /home/me/other/notes.md    | nothing opens, as for a file outside "shop" |
      | ~/notes.md                 | nothing opens, as for a file outside "shop" |

  # Upstream #32697: a tool call that recorded an absolute path showed the whole path above its diff.
  @backlog @shared @priority-low
  Scenario Outline: A tool call's diff names files inside the workspace relative to it
    Given the project "shop" is at "/home/me/shop"
    And the agent changed "<path>" in a tool call
    When the user opens that tool call's diff
    Then the diff names the file "<shown>"

    Examples:
      | path                      | shown                  |
      | /home/me/shop/src/cart.ts | src/cart.ts            |
      | /home/me/other/notes.md   | /home/me/other/notes.md |

  # Upstream #32684: a path named from a project folder inside a larger repository was looked for
  # from the top of the repository, so choosing the file did nothing.
  @desktop @tui @backlog
  Scenario: A file in a tool call's diff is found from the project's own folder
    Given the project "web" is the folder "apps/web" of a larger repository
    And the agent changed "src/a.ts" in a tool call there
    When the user opens that tool call's diff and chooses the file's name
    Then "apps/web/src/a.ts" opens in a file tab

  # Upstream #29878: the phone read only the first path of a patch that changed several files, so
  # it said "Changed 1 file" and left a renamed file off the list.
  @backlog @mobile
  Scenario: A patch that changed several files lists every file on the phone
    Given the agent changed "src/a.ts", "src/b.ts" and renamed "src/c.ts" in one patch
    When the user reads the activity group on the phone
    Then it reads "Changed 3 files"
    And the row names "src/a.ts +2 more" and expanding it lists all three files


  @desktop
  Scenario: A file change that renamed a file shows where it came from
    Given the agent renamed "src/cart.ts" to "src/basket.ts"
    When the user opens the file change's details
    Then the details list the rename as "src/cart.ts › src/basket.ts"

  @shared
  Scenario: A call is labelled by what it did
    Given the agent ran "git status" through a shell and changed a file in the workspace
    When the user opens the activity group
    Then the command is labelled "git status" and the file change "src/cart.ts"

  # TUI: implemented in apps/tui/src/worklog.ts
  @shared
  Scenario Outline: A tool call shows how it ended
    Given the agent's tool call <ended>
    Then the call is marked "<status>"

    Examples:
      | ended                    | status   |
      | is still running         | Running  |
      | failed                   | Failed   |
      | was declined by the user | Declined |
      | was interrupted          | Stopped  |

  # TUI: says how a call stands in words alone.
  @desktop @mobile
  Scenario Outline: A tool call that is running, failed or stopped is told apart from a finished one
    Given the agent's tool call <stands>
    Then the call is shown to be <seen>
    And a screen reader hears "<status>" after what the call did

    Examples:
      | stands                   | seen      | status   |
      | is still running         | under way | Running  |
      | failed                   | failed    | Failed   |
      | was declined by the user | stopped   | Declined |
      | was interrupted          | stopped   | Stopped  |

  @desktop @mobile
  Scenario: A tool call that finished carries no mark
    Given the agent's tool call finished
    Then nothing marks the call

  @shared
  Scenario Outline: A tool call's icon says what kind of work it was
    Given the agent's most recent tool call <call>
    Then the call is shown with the "<icon>" icon

    Examples:
      | call               | icon           |
      | ran a command      | terminal       |
      | changed a file     | square-pen     |
      | searched the files | search         |
      | searched the web   | globe          |
      | called an MCP tool | wrench         |
      | asked for approval | message-circle |

  @mobile
  Scenario Outline: A tool call made through a website, an integration or an app shows that one's own icon
    Given the agent's tool call <call>
    Then the call is shown with <icon>

    Examples:
      | call                                       | icon                                                         |
      | used a website                             | that website's own icon                                      |
      | used an integration that has its own logo  | the logo made for the phone's light or dark appearance       |
      | drove an app on the environment's machine  | that app's icon, fetched from the environment                |
      | used a website whose icon cannot be loaded | the generic icon for that kind of work, without a gap        |

  @mobile
  Scenario: Long pressing a tool call or a failure copies what it says
    Given the activity log shows a tool call and a failed turn
    When the user long presses the tool call
    Then its text is copied and the row says "Copied" for a moment
    When the user long presses the failure
    Then the failure message is copied and the row says "Copied" for a moment

  # Upstream #19238: long commands no longer freeze work-log taps on Android.
  @backlog @mobile
  Scenario: A tool call with a very long command stays quick to open
    Given the agent ran a command thousands of characters long
    When the user taps its row in the activity log
    Then the row opens at once
    And its one-line label shows at most 200 characters while its details show the whole command

  # Upstream #23227: the live summary of a running turn still showed a whole approval prompt or thought.
  @backlog @mobile
  Scenario Outline: The live summary of a running turn stays one short line
    Given a turn is running and <activity>
    When the user looks at the activity log's live summary
    Then the summary is one line of at most 200 characters ending in "..." where it was cut
    And opening it shows the whole text, which copies in full

    Examples:
      | activity                                                        |
      | the agent asks to run a command thousands of characters long    |
      | several tools ran and the agent asks to run a very long command |
      | the agent is thinking a long thought without any punctuation    |

  # Upstream #27841: a shortened title or work-log label could end in half of an emoji.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A shortened activity label keeps an emoji whole
    Given a tool call's label is too long and has an emoji where it is cut
    When the user looks at its row in the activity log
    Then the label is cut before the emoji or after it, not through it

  @mobile
  Scenario Outline: A turn that failed says why in the activity log
    Given the turn ended <how>
    Then the activity log shows <row>

    Examples:
      | how                                           | row                                                                    |
      | with an error                                 | the error's title, its message and when it happened                    |
      | at a provider usage limit that resets at 17:00 | "Usage limit reached. Retry after" that time, without the message      |
      | at a provider usage limit with no reset time  | "Usage limit reached." alone                                           |
  # Upstream #24937: a turn stopped at a usage limit listed every tool call on its own row.
  @backlog-desktop @backlog-mobile @shared
  Scenario Outline: A turn stopped at a usage limit keeps its tool calls grouped
    Given a turn ran 3 commands and then <ended>
    When the user reads the turn
    Then <calls>

    Examples:
      | ended                         | calls                                                                       |
      | stopped at its usage limit    | they read "Ran 3 commands" with the usage limit row under the group          |
      | failed with a provider error  | each command is listed on its own row above the error                        |


  @mc @shared
  Scenario Outline: An ACP agent's read, search and fetch tools keep their meaning
    Given an ACP agent's tool call is of kind "<provider kind>"
    When the MC projects the call
    Then the timeline shows it as <timeline kind>

    Examples:
      | provider kind | timeline kind |
      | read          | a file read   |
      | search        | a file search |
      | fetch         | a web search  |

  # OpenCode announces a tool call before it has its input and names it once it runs.
  @mc
  Scenario Outline: An ACP read or search named only once it runs still says what it looked for
    Given an ACP agent announces a call of kind "<provider kind>" and names its input <when>
    When the MC projects the call
    Then the timeline shows it as <timeline kind>

    Examples:
      | provider kind | when             | timeline kind |
      | read          | while it runs    | a file read   |
      | search        | while it runs    | a file search |
      | read          | when it finishes | a file read   |
      | search        | when it finishes | a file search |

  # Upstream #38106: a web search the agent only titled as one was shown as a search for files, its query as a file.
  @backlog @mc @shared
  Scenario: An ACP agent's web search is shown as a web search, not a file search
    Given an ACP agent runs a tool titled "Web search" with the query "kimi release notes"
    When the search answers with the addresses it drew on
    Then the work log shows a web search for "kimi release notes"
    And its details list those addresses
    And no file named "kimi release notes" is listed

  # Upstream #37468: an image an ACP agent read showed only its path, since those agents answer with
  # a line of text and not the picture.
  @backlog @mc @desktop @mobile
  Scenario: An image an ACP agent reads is previewed like one Claude or Codex reads
    Given an ACP agent reads "mockup.png" in the thread's workspace and answers only "View mockup.png"
    When the user opens that read in the work log
    Then the picture "mockup.png" is shown and opens in full size
    But a read of "src/cart.ts" by the same agent shows no picture

  # Kimi Code's text for a running call is its arguments streaming in, and it names a
  # file only by an absolute path.
  @mc
  Scenario Outline: Kimi's tool calls say what they ran
    Given Kimi streams a "<tool>" call's arguments while it runs
    When the MC projects the call
    Then the timeline shows it as <timeline kind>

    Examples:
      | tool  | timeline kind |
      | Bash  | a command     |
      | Read  | a file read   |
      | Grep  | a file search |
      | Write | a file change |

  # Kimi's Agent tool runs a subagent whose work ACP never carries: Kimi writes it only
  # to the session's own records on the MC's machine, which the MC reads while it runs.
  @mc
  Scenario: A Kimi subagent's work shows in its own thread
    Given Kimi hands a task to one of its subagents
    When the MC projects the subagent
    Then the subagent's thread opens with its task
    And the subagent's thinking, commands and replies appear in its thread
    And the subagent's result is the summary Kimi recorded

  # A turn can end, with Kimi still running, before its subagent's end reaches the
  # record or its call.
  @mc
  Scenario: A Kimi subagent ends with its turn
    Given Kimi's turn fails while one of its subagents works
    When the turn fails
    Then the subagent ends with it

  # A subagent Kimi runs in the background outlives its call and its turn.
  @mc
  Scenario: A Kimi background subagent runs on after its turn
    Given Kimi hands a task to a subagent in the background
    When the MC projects the subagent
    Then the subagent is still running
    When Kimi records that the subagent finished
    Then the subagent's result is the summary Kimi recorded

  # TUI: implemented in apps/tui/src/components/MessagesTimeline.tsx
  @shared
  Scenario: Files changed by a turn are listed under its reply
    Given the agent changed "src/cart.ts" and "src/checkout.ts" in one turn
    When the turn completes
    Then the reply lists both files with their added and removed lines

  # TUI: implemented in apps/tui/src/components/MessagesTimeline.tsx
  @shared
  Scenario: The user opens the diff of one turn
    Given a turn changed two files
    When the user opens that turn's changes
    Then the diff shows only what that turn changed, split per file

  # TUI: implemented in apps/tui/src/components/MessagesTimeline.tsx
  @shared
  Scenario: The user opens the diff of a single changed file
    Given a turn changed "src/cart.ts" and "src/checkout.ts"
    When the user opens "src/cart.ts" from the list of changed files
    Then the diff shows only "src/cart.ts"

  # Upstream #20101: a file clicked in a completed turn opened the diff with it still collapsed.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A file opened from a turn's changed files is expanded in the diff
    Given the user collapsed "src/cart.ts" in the diff
    When the user opens "src/cart.ts" from a turn's list of changed files
    Then the diff shows "src/cart.ts" expanded, once its changes have loaded
    And a later refresh of the diff leaves its folds as the user sets them

  @desktop
  Scenario: A turn's changed files are folded under their folders
    Given a turn changed "src/cart.ts" and "src/checkout.ts"
    Then the reply lists the folder "src" with its files hidden
    When the user expands all folders of the changed files
    Then "cart.ts" and "checkout.ts" are listed under their folder
    When the user collapses all folders of the changed files
    Then the reply lists the folder "src" with its files hidden

  @desktop
  Scenario Outline: A turn's changed files say how many there are and how much changed
    Given a turn changed <files>
    Then the changed files' heading reads "<heading>"

    Examples:
      | files                                                              | heading                       |
      | "src/cart.ts" with 3 lines added and 1 removed                     | 1 changed file +3 -1          |
      | "src/cart.ts" and "src/checkout.ts" with 5 lines added in all      | 2 changed files +5            |
      | "src/cart.ts" and "src/checkout.ts" with no line counts            | 2 changed files               |

  # Upstream #27110: a checkpoint over a vendored or generated tree listed every file in each
  # snapshot and live event, up to 1.9 MB for one checkpoint.
  @mc @priority-high
  Scenario: A turn that changed thousands of files sends clients at most 200 of them
    Given a turn changed 15000 files
    When a client receives the turn's checkpoint
    Then it lists at most 200 of the changed files
    And it carries the totals of all 15000 files and their added and removed lines
    And the full list is still kept for the turn's diff

  # Upstream #27110
  @shared @priority-high
  Scenario: A turn's changed files say how many more are only in the full diff
    Given a turn changed 250 files and the client was sent 200 of them
    Then the changed files' heading counts all 250 files and their lines
    And the list ends with "50 more files in the full diff"

  @backlog @shared @mobile @priority-low
  Scenario: Large line counts are grouped the way the user's locale writes numbers
    Given the user's locale is English
    And a turn changed files with 85000 lines added and 30000 removed
    Then every place that shows those counts reads "+85,000 -30,000"

  @desktop
  Scenario: A folder of changed files carries the totals of what is inside it
    Given a turn changed "src/cart.ts" with 3 lines added and "src/checkout.ts" with 2 lines added
    Then the folder "src" is listed with "+5"
    And each file is listed with its own line counts

  @desktop
  Scenario: One folder can be opened without opening the rest
    Given a turn changed "src/cart.ts" and "test/cart.test.ts"
    When the user opens the folder "src" of the changed files
    Then "cart.ts" is listed under "src"
    And the folder "test" is still shown with its files hidden

  @desktop
  Scenario: A turn's changed files stay open or closed as the user left them
    Given a turn's changed files have all their folders expanded
    When the user opens another thread and comes back
    Then the turn's changed files still have all their folders expanded

  @desktop
  Scenario: A turn that changed only files at the project's top has no folders to open
    Given a turn changed "package.json" and "README.md"
    Then the changed files are listed without a control to expand or collapse folders

  @desktop
  Scenario: A changed file offers the file's own actions on right click
    Given a turn changed "src/cart.ts"
    When the user right-clicks "src/cart.ts" in the changed files
    Then the menu offers what the environment can do with that file
    And a file that cannot be located on the environment's machine offers nothing

  @mc
  Scenario: The MC serves a turn's diff and the whole thread's diff
    Given a thread with three finished turns
    When a client asks for the diff of the second turn
    Then it receives the changes made during the second turn
    When a client asks for the whole thread's diff
    Then it receives the changes from before the first turn to after the last

  # The phone keeps exactly one live row at the end of a running turn.
  @mobile
  Scenario Outline: A running turn always has one live row saying what the agent is doing
    Given the agent is working
    And <state>
    Then the last row of the activity log reads "<row>"

    Examples:
      | state                                            | row                     |
      | it has not made a tool call yet                  | Thinking                |
      | its latest tool call is still running            | what that call is doing |
      | its latest tool call succeeded and none followed | what that call did      |
      | its latest tool call failed                      | Thinking                |
      | its latest tool call was stopped                 | Thinking                |

  # Legacy: packages/client-runtime/src/work-log/commandLabel.ts (commandProgramName)
  @desktop @mobile
  Scenario Outline: A command is named by the program it runs, through the shells and set-up around it
    Given the agent's latest command is <command>
    When it finishes
    Then the live row reads "Ran <program>"

    Examples:
      | command                                                | program |
      | "/bin/zsh -lc 'git diff --check'"                      | git     |
      | "bash -lc \"zsh -c 'git status'\""                     | git     |
      | "cd apps/web && vp test run"                           | vp      |
      | "export CI=1 && vp test run"                           | vp      |
      | "CI=1 env -u DEBUG sudo -u root vp test run"           | vp      |
      | "timeout 10 pnpm test"                                 | pnpm    |
      | "vp test && git status"                                | vp      |
      | "pwsh -NoProfile -Command \"Set-Location C:\\work; pnpm test\"" | pnpm |

  # Legacy: packages/client-runtime/src/work-log/commandLabel.ts (commandProgramName falls back)
  @desktop @mobile
  Scenario Outline: A command with no program to name is called "command"
    Given the agent's latest command is <command>
    When it finishes
    Then the live row reads "Ran command"

    Examples:
      | command                                         |
      | "cd packages/client-runtime"                    |
      | "if test -f package.json; then vp test; fi"     |
      | "export NODE_ENV=test"                          |
      | "zsh -lc 'git status"                           |

  # Legacy: apps/web/src/components/chat/MessagesTimeline.logic.ts (liveWorkEntryLabel),
  # apps/mobile/src/lib/threadActivity.ts
  @desktop @mobile
  Scenario Outline: The live row's verb follows how the command ended
    Given the agent's latest command is "npm test"
    When the command <ending>
    Then the live row reads "<label>"

    Examples:
      | ending                      | label          |
      | is running                  | Running npm    |
      | succeeds                    | Ran npm        |
      | fails                       | Failed npm     |
      | is declined by the user     | Declined npm   |
      | is stopped                  | Stopped npm    |

  # Legacy: packages/client-runtime/src/work-log/commandLabel.ts (commandDisplayText)
  @desktop @mobile
  Scenario Outline: A command is shown without the shell the provider wrapped it in
    Given the agent ran <command>
    When the user reads the activity group
    Then the command reads <shown>

    Examples:
      | command                              | shown                            |
      | "/bin/zsh -lc 'git diff --stat'"     | "git diff --stat"                |
      | "bash -c \"printf hi; git status\""  | "printf hi; git status"          |
      | "git status"                         | "git status"                     |
      | "zsh script.sh"                      | "zsh script.sh"                  |
      | "zsh -lc 'echo $1' name value"       | "zsh -lc 'echo $1' name value"   |
      | "zsh -lc 'pwd'; git status"          | "zsh -lc 'pwd'; git status"      |

  # Upstream #38946: on Windows every command row began with PowerShell's path.
  @backlog @desktop @mobile
  Scenario Outline: A command is shown without the Windows shell it was wrapped in
    Given the agent ran <command>
    When the user reads the activity group
    Then the command reads <shown>

    Examples:
      | command                                          | shown                    |
      | "pwsh.exe -Command \"Get-Date -Format u\""       | "Get-Date -Format u"     |
      | "powershell -c \"git status\""                   | "git status"             |
      | "cmd /c \"npm test\""                            | "npm test"               |
      | "cmd /k \"npm test\""                            | "cmd /k \"npm test\""    |

  # Legacy: packages/client-runtime/src/work-log/commandLabel.ts (commandDisplayText keeps the original for details)
  @desktop @mobile
  Scenario: The command as the provider ran it stays available in the call's details
    Given the agent ran "/bin/zsh -lc 'git diff --stat'"
    When the user opens the call's details
    Then the details show "/bin/zsh -lc 'git diff --stat'"

  # Legacy: packages/client-runtime/src/work-log/presentation.ts (commandDetailRepeatsCommand, extractCommandOutputText)
  @desktop @mobile
  Scenario: A command's own text is not shown again as its output
    Given the provider reported the command "npm test" with no output but its own text as the detail
    When the user opens the command's details
    Then the details show the command once
    And no output is shown

  # Legacy: packages/client-runtime/src/work-log/presentation.ts (workEntryViewedImagePath, resolveViewedImageAsset)
  @desktop @mobile
  Scenario Outline: An image the agent looked at is shown in the call's details only when it is in the workspace
    Given the agent viewed <image>
    When the user opens the call's details
    Then <result>

    Examples:
      | image                                   | result                                        |
      | "assets/logo.png" in the thread's workspace | the image is shown                        |
      | "/tmp/outside.png" outside the workspace    | the path is shown and no image is loaded  |
      | "notes.txt" in the thread's workspace       | the path is shown and no image is loaded  |

  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A file read that returned only an image shows the image without a placeholder
    Given Claude read "assets/logo.png" in the thread's workspace and got back only the image
    When the user opens the call's details
    Then the image is shown
    And the details show neither "[image]" nor "No output"

  # Upstream #23595: a result with more than eight images showed eight and hid the rest.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A tool result's images past the first eight are marked
    Given a tool call returned ten images
    When the user opens the call's details
    Then the first eight images are shown
    And the other two are each marked "[image]"

  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: A computer-use or script call reads as the action the agent named
    Given the agent ran a computer-use or JavaScript call titled "Open the billing page"
    When the user looks at the timeline
    Then the call reads "Open the billing page"

  # Legacy: packages/client-runtime/src/work-log/userInput.ts (getQuestionAnswerPreview)
  @desktop @mobile
  Scenario Outline: A question the user answered is previewed in the tool call by what they said
    Given the agent asked a question that the user answered with <answer>
    Then the call's row previews <preview>

    Examples:
      | answer                                       | preview                      |
      | "SQLite" and "WAL on"                        | "SQLite · WAL on"            |
      | only the files "schema.sql" and "seed.sql"   | "schema.sql, seed.sql"       |
      | nothing but the question "Which database?"   | "Which database?"            |

  # Legacy: packages/client-runtime/src/work-log/scrollAnchor.ts, apps/web/src/components/chat/MessagesTimeline.logic.ts (resolveWorkGroupScrollIndex, shouldFollowWorkGroupAppend)
  @desktop @mobile
  Scenario: A long group opens again where the user had left it
    Given a long group of tool calls that the user scrolled partway down
    When the user closes the group and opens it again
    Then the group shows the call the user was reading at the same place

  # Legacy: apps/web/src/components/chat/MessagesTimeline.logic.ts (shouldFollowWorkGroupAppend)
  @desktop
  Scenario: An open group follows new calls only while the user is at its end
    Given the user has a long group of tool calls open and is looking at its last call
    When the agent adds another call to the group
    Then the group scrolls to show the new call
    When the user has scrolled up in the group and the agent adds another call
    Then the group stays where it is
    And a call changing its status or output never moves the group

  # Upstream #15747: an open group of tool calls on the phone stopped following calls the agent added.
  @backlog @mobile
  Scenario: An open group on the phone follows new calls while the user is at its end
    Given the user has a long group of tool calls open on the phone and is looking at its last call
    When the agent adds another call to the group
    Then the group scrolls to show the new call

  @mobile
  Scenario Outline: Some rows stand alone between groups of tool calls
    Given the agent made tool calls, then <event>, then made more tool calls
    Then the tool calls before and after are two groups
    And <event> is shown on its own between them

    Examples:
      | event                       |
      | a context compaction        |
      | a context handoff           |
      | a notification              |
      | a provider error that failed the turn |

  @mobile
  Scenario: A call that never reported an end in a settled turn is not listed
    Given a tool call in a turn that has settled never reported that it ended
    Then the call is not listed among the turn's tool calls

  @mobile
  Scenario: A call that was stopped or declined stays listed
    Given a settled turn has a tool call that was interrupted and one that the user declined
    Then both are listed with "Stopped" and "Declined"

  @mobile
  Scenario: A delegation is not repeated as a tool call once its subagent has a card
    Given the agent delegated "write the tax tests" and the subagent's card is in the timeline
    Then the delegating call is not also listed among the tool calls

  @mobile
  Scenario Outline: A delegation without a card stays visible as a tool call
    Given the agent delegated "write the tax tests" and <case>
    Then the delegating call is listed among the tool calls

    Examples:
      | case                                             |
      | the delegation failed                            |
      | the delegation is still being started            |
      | no subagent card matches the delegation          |

  @mobile
  Scenario: The step that prepares the workspace is not listed as a tool call
    Given the MC prepared the thread's workspace before the first turn
    Then the activity log does not show a command for preparing the workspace

  @mobile
  Scenario: A usage limit is not marked as a failed call
    Given the turn stopped at the provider's usage limit
    Then the row "Usage limit reached" is shown without a failure mark
    And a provider error that is not a usage limit is shown with a failure mark

  @mobile
  Scenario: A turn's failure cannot be opened for more detail
    Given the turn failed with a provider error
    Then the failure row stays open with its message
    And the row has nothing more to expand

  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario: The thinking row after a failed call still opens the run's tool calls
    Given the latest tool call of a running turn failed and the live row reads "Thinking"
    When the user opens that row
    Then the run's tool calls show below it and close again when it is closed

  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: Tool inputs that are JSON are highlighted
    Given a tool call whose input is valid JSON
    When the user inspects the call
    Then the input is highlighted for the current theme
    And an input that is not JSON shows as plain text

  # Upstream #30389: images that MCP and OpenCode tools returned, such as the preview's screenshot, were not shown.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario Outline: An image a tool returned is shown in the call's details
    Given <provider> called a tool that returned text and an image
    When the user inspects the call
    Then the image is shown beside the tool's text

    Examples:
      | provider                |
      | an agent, over MCP      |
      | OpenCode                |

  @mc @shared @backlog-desktop @backlog-mobile
  Scenario Outline: An image a subagent's tool returned is shown in the subagent's call
    Given a subagent of <agent> called a tool that returned text and an image
    When the user inspects the call
    Then the image is shown beside the tool's text

    Examples:
      | agent  |
      | Codex  |
      | Claude |

  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: An image a Codex tool returned before calls had attachments is still shown
    Given a thread whose Codex tool call kept its image in its output
    When the user inspects the call
    Then the image is shown beside the tool's text

  @mc
  Scenario: A tool result too large to show whole says what was left out
    Given a tool call that returned a structured result of more than 256 KiB
    When the user inspects the call
    Then the start of the result is shown as JSON, saying how much was left out

  # Upstream #30389: tool results that were JSON showed as plain text.
  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: Tool results that are JSON are highlighted
    Given a tool call whose result is valid JSON
    When the user inspects the call
    Then the result is highlighted for the current theme
    And a result that is not JSON shows as plain text

  @backlog-desktop @backlog-mobile @shared @priority-high
  Scenario: An expanded command or tool call shows its output
    Given a finished command whose output was not sent with the thread
    When the user expands the call
    Then the MC supplies its stored output, limited to 256 KiB per value
    And a call with nothing more to show does not expand

  # Upstream #15506: an expanded tool call shows the call above a muted result, without cards.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: An expanded call shows the call above a muted result
    When the user expands a tool call
    Then the full call shows first and its result below it, muted, without cards or labels

  @backlog @shared
  Scenario: An MCP tool call reads as the integration it belongs to
    Given an agent calls "firecrawl_scrape" on an MCP server named "Firecrawl"
    When the call is shown
    Then its title is readable rather than "Mcp__claude_ai_Firecrawl__firecrawl_scrape"
    And it shows the server's logo when the provider supplies one
    And a run of calls to that server groups as "Used Firecrawl integration"

  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: An agent's own built-in tools are not shown as an integration
    Given an agent labels its built-in shell and edit tools like MCP tools
    When they are shown
    Then they keep their command and diff display and are not grouped as an integration

  @backlog-desktop @backlog-mobile @shared @priority-low
  Scenario: An expanded shell command is syntax highlighted
    Given a command row with a chained command, or a script inside a heredoc or a shell wrapper
    When the user expands it
    Then the command shows as it ran, wrapper included, with the shell's syntax highlighted
    And a script inside it is highlighted in its own language
    And a PowerShell command is highlighted as PowerShell
    And words wrap whole, control characters show as visible symbols, and a blank command gets no blank label

  @backlog-desktop @backlog-mobile @shared
  Scenario: A tool's screenshot shows as an image
    Given an agent took a device screenshot or a preview snapshot with an image
    When the user expands its tool row
    Then the image is shown, also when the output is larger than the 256 KiB the expanded read allows
    And no base64 text is shown

  # Waits on a decision the maintainers have to make: the MC has no tool for an agent to publish
  # or preview an HTML page, and no browser to render one. Which browser the MC drives, where
  # published pages are stored, and the frame the clients draw around a page all come first, so
  # none of these rows can start.
  @backlog @blocked @shared @priority-low
  Scenario: An agent can show an HTML page inline above its reply
    Given an agent published a self-contained HTML page in the thread
    When the thread is shown
    Then the page renders inline above the agent's final reply
    And it cannot read local files or reach the local network, and a link in it opens only after a user action in the frame

  # Upstream #22131: the measured height wins over the agent's, up to 20,000 pixels; the agent's
  # height came from a preview with other fonts, so pages were cropped and scrolled inside.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: An inline HTML page does not hold the thread's scroll
    Given an inline page that wraps a few pixels taller than its frame
    When the user scrolls the thread with the pointer over it
    Then the thread scrolls
    And the frame grows to the page's measured height, up to 20,000 pixels, whatever height the agent gave

  # Upstream #38832: a report whose script kept its index in view pulled the chat back up.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: A script in an inline HTML page cannot scroll the thread
    Given an inline page whose script scrolls its own index as its sections come into view
    When the user scrolls the thread past the page
    Then the thread stays where the user scrolled it
    And the page's own index still scrolls inside the page

  # Upstream #38458: coming back to a thread with a tall page landed inside the page and then jumped to the end.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: Coming back to a thread with a tall inline page does not jump
    Given the user is at the end of a thread whose last reply has an inline page 3,700 pixels tall
    When the user switches to another thread and back
    Then the thread is at its end from the first frame shown
    And the page takes the height it had before, without growing again

  # Upstream #21652: on Android a sideways swipe over an inline page scrolled the thread once the finger drifted.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mobile @priority-low
  Scenario: A sideways swipe over a wide inline HTML page stays with the page
    Given an inline page wider than the thread
    When the user swipes sideways across it, drifting a little up or down
    Then the page scrolls sideways until the finger lifts
    And the thread does not scroll

  # Upstream #22131: a page sized from the viewport would grow its frame without end.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @priority-low
  Scenario: An HTML page sized in viewport units is refused
    When an agent publishes or previews an HTML page whose style uses "vh", "svh", "lvh" or "dvh" units
    Then the tool refuses it and tells the agent to use fixed pixel heights

  # Upstream #22895: a browser blocked from starting showed the agent an internal error.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @priority-low
  Scenario: An HTML preview whose browser cannot start says so
    Given the browser that renders HTML previews is blocked from starting
    When an agent previews or publishes an HTML page
    Then the tool fails saying the browser could not be started

  # Upstream #24521: an HTML preview kept the light color scheme on a dark theme.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @priority-low
  Scenario: An agent's HTML preview renders in the appearance it was asked for
    Given an agent's HTML page styles itself by the light or dark color scheme
    When the agent previews it in the dark appearance
    Then the page is rendered with the dark color scheme

  # Upstream #29844: a console line cut at 500 characters could keep half an emoji, and strict JSON
  # parsers then rejected the whole preview result.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @priority-low
  Scenario: An HTML preview's long console line is cut without splitting a character
    Given an agent's HTML page logs a line of 600 characters with an emoji at the 500th
    When the agent previews the page
    Then the console line it gets back is cut before the emoji
    And the preview still returns its screenshot

  # Upstream #32833: the HTML tools took only inline HTML, so agents retyped whole pages they had on disk.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @priority-low
  Scenario Outline: An agent previews or publishes an HTML page by its file path
    Given an agent in <mode> wrote its page to "/work/app/report.html"
    When it previews or publishes the page by that path
    Then <outcome>

    Examples:
      | mode        | outcome                                                          |
      | full access | the page is read from the file and the agent need not send it again |
      | supervised  | the tool refuses and tells the agent to send the page itself     |

  # Upstream #30318: under Clash or Mihomo fake-IP DNS, a public CDN resolved into 198.18.0.0/15 and
  # the preview reported only the browser's generic connection error.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @priority-low
  Scenario: An HTML preview explains a resource blocked by fake-IP DNS
    Given the MC's DNS resolves "cdn.example.com" to "198.18.0.7"
    When an agent previews an HTML page that loads a script from "cdn.example.com"
    Then the resource is still blocked
    And the preview warns that "cdn.example.com" resolved to "198.18.0.7", possibly by fake-IP DNS
    And it suggests inlining the resource or exempting the host from fake-IP
    And no more than three such warnings are given for one preview

  # Waits on the inline HTML page decision above.
  @backlog @blocked @mobile @priority-low
  Scenario: Dragging over an inline HTML page taller than its frame scrolls the page, then the thread
    Given an inline page taller than the most its frame can show
    When the user drags up over the page on the phone
    Then the page scrolls its hidden part first
    And once the page is at its end the thread carries on scrolling
    And a page that is only too wide lets vertical drags scroll the thread and sideways drags pan the page

  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @shared @priority-low
  Scenario: An inline HTML page shows the shape of its layout while it loads
    Given an agent published an HTML page with a heading, an image and a table
    When the thread is shown before the page has loaded
    Then the page's frame shows placeholders where its text, image and table will be
    And the MC described that outline when the page was published, in at most 48 boxes
    And a page published before outlines existed shows a generic placeholder

  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @shared @priority-low
  Scenario: An inline HTML page opened full screen is not downloaded again
    Given an inline HTML page has loaded in the thread
    When the user opens it full screen
    Then it opens from the copy already loaded, as long as its address is valid for more than five more minutes
    And addresses the MC hands out for that page within the same half hour are the same address

  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: An inline HTML page opens full screen with zoom
    Given an agent published an HTML page in the thread
    Then the page offers "Open full screen" and no longer offers opening it in the side panel
    When the user opens it full screen
    Then the page fills the window with a close button and zoom from 50% to 200%
    When the user closes it
    Then focus returns to the page in the thread, still loaded

  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: Clicking an image in an inline HTML page opens it in the image viewer
    Given an agent published an HTML page with an image
    When the user clicks the image, inline or full screen
    Then the image opens in the same viewer chat images use, with its alt text
    And an image inside a link still follows the link
    And a click with a modifier key, or one the page itself handled, does not open the viewer
    And closing the viewer leaves the page open

  # Upstream #21378: a video's full screen button was greyed out in an HTML page.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: A video in an inline HTML page can go full screen
    Given an agent published an HTML page with a video that has controls
    When the user presses the video's full screen button
    Then the video fills the screen
    And Escape brings it back into the page

  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario Outline: A link in an inline HTML page opens the way a chat link does
    Given an agent published an HTML page linking to <target>
    When the user <clicks> the link
    Then <result>

    Examples:
      | target                                  | clicks                    | result                                                    |
      | a pull request of the thread's project  | clicks                    | the pull request opens in the thread's side panel          |
      | "https://example.com/docs"              | clicks                    | it opens where the "Open links in" setting says            |
      | "https://example.com/docs"              | Cmd- or Ctrl-clicks       | it opens in the system browser                             |

  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: App shortcuts keep working while an inline HTML page has focus
    Given the user clicked into an inline HTML page
    When the user presses the command palette's shortcut
    Then the command palette opens
    And the page's own handling of a key, or a key typed into a field in the page, stays with the page

  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: An inline HTML page cannot press a shortcut that changes a thread
    Given an inline HTML page sends the app a key it made up itself
    When that key is the shortcut to settle, steer or undo
    Then the thread is unchanged

  # Upstream #30000: a Labs setting, "Tool calls in chat", hides tool calls so a thread reads like
  # a chat. Tool calls are commands, file edits, file and web searches, and MCP tools.
  @backlog @shared @priority-low
  Scenario Outline: The tool calls setting decides what a finished turn shows
    Given "Tool calls in chat" is set to "<level>"
    When a turn that ran a command, edited a file and wrote two messages finishes
    Then the turn shows <shown>

    Examples:
      | level           | shown                                                                    |
      | Show all        | every call and message, its work folded under "Worked for"               |
      | Hide successful | only the calls that failed, with its messages under "Worked for"         |
      | Hide all        | no calls, its in-between message folded under "Worked for"               |
      | Zen             | the user's message and the agent's last reply, with no "Worked for" row  |

  # Upstream #33131: "Tool calls in chat" left Labs for the chat settings, and Restore defaults resets it.
  @backlog @shared @mobile @priority-low
  Scenario: The tool calls setting is an ordinary chat setting
    Given "Tool calls in chat" is set to "Hide all"
    When the user restores the default settings
    Then "Tool calls in chat" is back to "Show all"
    And the setting is found with the chat settings, not in Labs

  # Upstream #30000: part of the Labs "Tool calls in chat" setting.
  @backlog @shared @priority-low
  Scenario: With successful calls hidden, a call shows while it runs
    Given "Tool calls in chat" is set to "Hide successful"
    When the agent runs a command
    Then the command shows while it runs
    And it goes once it succeeds, but stays if it fails

  # Upstream #30000: part of the Labs "Tool calls in chat" setting.
  @backlog @shared @priority-low
  Scenario: A turn with nothing left to fold has no "Worked for" row
    Given "Tool calls in chat" is set to "Hide all"
    When a turn that only ran commands before its reply finishes
    Then the turn shows its reply with no "Worked for" row

  # Upstream #30000: part of the Labs "Tool calls in chat" setting.
  @backlog @shared @priority-low
  Scenario Outline: What needs the user shows whatever tool calls are set to
    Given "Tool calls in chat" is set to "<level>"
    When the turn waits on an approval or a question, hits an error, or the provider retries
    Then that approval, question, error or retry shows and can be answered
    And undo still offers every turn, though their calls are hidden

    Examples:
      | level           |
      | Hide successful |
      | Hide all        |
      | Zen             |

  # Upstream #30000: part of the Labs "Tool calls in chat" setting.
  @backlog @shared @priority-low
  Scenario: A turn in Zen shows one live line while it works
    Given "Tool calls in chat" is set to "Zen"
    When the agent works through several steps
    Then "Working for …" shows above one line with the agent's latest step, replaced in place
    And when the turn ends, both give way to the agent's reply
    And compaction dividers, plans and HTML and MCP app output still show

  # Upstream #30000: part of the Labs "Tool calls in chat" setting.
  @backlog @shared @priority-low
  Scenario: Zen keeps an answer the agent finished before reading a steer
    Given "Tool calls in chat" is set to "Zen"
    And the agent finished an answer before it read the user's steer
    When the turn ends with a later reply
    Then both the earlier answer and the later reply show

  # Upstream #30000: part of the Labs "Tool calls in chat" setting.
  @backlog @shared @priority-low
  Scenario: Find and citations show messages that tool calls settings hide
    Given "Tool calls in chat" is set to "Zen"
    When the user opens find in the thread
    Then the agent's in-between messages show while find is open
    And following a citation shows the message it points to

  # Upstream #30000: the setting belongs to the device, like the boring sidebar.
  @backlog @shared @priority-low
  Scenario: The tool calls setting is kept per device
    Given "Tool calls in chat" is set to "Zen" on the laptop
    When the user opens the same thread on the phone
    Then the phone shows every tool call

  # Upstream #25835: a chat video's full screen only filled the app window, leaving the taskbar
  # and window controls; a preview tab's full screen stays inside the window on purpose.
  @backlog @desktop @priority-low
  Scenario: A video in a message fills the whole screen while a preview's video stays in the window
    Given an agent published an HTML page with a video that has controls
    When the user presses the video's full screen button
    Then the video covers the whole screen, taskbar and window controls included
    When a page in the preview browser makes its video full screen
    Then that video fills only the window
  # Upstream #33647: the background-work banner gained a Details action for a background command
  # that outlives its turn: description, command, state, captured output and the subagent.
  @backlog-desktop @backlog-mobile @shared
  Scenario: A background command's details show what it is and what it printed
    Given the agent started a background command that outlived its turn
    When the user opens the command's details from the background-work banner
    Then they show the task's description, its whole command and whether it is running or waiting
    And the output captured so far, when the provider gives it
    And a way to open the subagent that started it, when one did

  # Upstream #33957: the phone showed a tool call's command as plain proportional text; it now
  # highlights it like the desktop, scripts embedded in it in their own language.
  @backlog @mobile @priority-low
  Scenario: A command in an opened tool call is highlighted on the phone
    Given the agent ran a command that pipes a Python heredoc into "python3"
    When the user opens the tool call on the phone
    Then the command is shown in a monospace font with shell highlighting
    And the heredoc's body is highlighted as Python
  # Upstream #30473: images the agent opened existed only inside the folded tool group, so the user
  # read "I examined the mockups" with nothing to look at.
  @backlog-desktop @backlog-mobile @shared
  Scenario: Images the agent opened stay in view below its folded work
    Given the agent opened "mockups/a.png" and "mockups/b.png" during the turn
    When the turn's work is folded
    Then thumbnails of both images show below the work, in the order they were opened
    When the user opens a thumbnail
    Then the image is shown full size

  # Upstream #22349: a rendered page opened full screen was stretched across the window, sat in
  # a fixed-height frame, and zoom scaled it off the edges instead of reflowing it.
  @backlog @desktop @priority-low
  Scenario: A rendered page opened full screen fits its content and zooms by reflowing
    Given the agent rendered an HTML page in its reply
    When the user opens the page full screen
    Then the page is about as wide as it was written for, and as tall as its content
    When the user zooms in
    Then the page reflows to fit the frame rather than running off its edges
  # Upstream #21968: a work row expanded near the composer while reading history kept its output
  # hidden under the composer.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Expanding a work row near the composer brings its output into view
    Given the user has scrolled up in the history of "t1"
    And a command's row sits just above the composer
    When the user expands it
    Then the command's whole output is in view above the composer
  # Upstream #34333: an image the agent viewed opened alone, so the user could not step to the
  # others it viewed with it.
  @backlog-desktop @backlog-mobile @shared
  Scenario: The images an agent viewed together can be stepped through
    Given the agent viewed four images in one step
    When the user opens the second
    Then the viewer shows it as 2 of 4
    And the user can step to the next and previous images with the arrow keys or the buttons

  # Upstream #33832: the one-line summary of a tool's oversized input or output could end in half
  # an emoji.
  @mc @priority-low
  Scenario: A summary of a tool's oversized output ends on a whole character
    Given a tool's output is too large to send and an emoji falls at the summary's limit
    When the user looks at the tool call
    Then its summary ends on a whole character

  # Upstream #33829: the name of an image opened from an HTML page the agent rendered could end
  # in half an emoji.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared @priority-low
  Scenario: An image opened from a rendered HTML page keeps a whole name
    Given the agent rendered an HTML page with an image whose description is longer than the limit
    When the user opens the image
    Then the image's name is cut on a whole character
  # Upstream #34344: a ">" inside a quoted attribute on <head> or <body> broke html_render bootstrap injection.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @shared
  Scenario: Inline HTML pages with ">" inside quoted head or body attributes render properly
    Given an agent publishes an HTML page whose <head> or <body> tag contains ">" inside a quoted attribute
    When HAL-C2 prepares the page for display
    Then the bootstrap script is inserted after the opening tag rather than inside the attribute value

  # Upstream #33772: MCP App requests whose params held an undefined value failed in the client before reaching the MC.
  @backlog @shared
  Scenario: MCP App requests containing undefined parameter values still reach the MC
    Given an inline MCP App sends a tool or resource request whose params object includes an undefined property
    When the client forwards the request
    Then the request reaches the MC cleanly instead of failing client-side validation
  # Upstream #34883: clicking an image inside an inline HTML page did nothing; it now opens the
  # full-screen image viewer across all eligible images on that page starting at the clicked one.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @desktop @priority-low
  Scenario: Clicking an image in an inline HTML page opens the image viewer
    Given an inline HTML page in the timeline contains multiple standalone images and an image inside a link
    When the user clicks the second standalone image
    Then the image viewer opens showing the standalone images at the second image's index
    And clicking the image inside a link or button does not hijack its normal link or button action

  # Upstream #35022: OpenCode 2 Code Mode wraps tool calls inside an execute tool item, so
  # html_render pages returned inside it were not rendered inline or cleaned up on thread delete.
  # Waits on the inline HTML page decision above.
  @backlog @blocked @mc @shared @plugin-opencode
  Scenario: Inline HTML pages returned from OpenCode 2 Code Mode execute tools render in the timeline
    Given an OpenCode 2 agent calls html_render inside a Code Mode execute tool item
    When the tool completes
    Then the rendered HTML page appears inline in the thread timeline
    And deleting the thread cleans up the stored HTML artifact
  # Upstream #35408: on mobile, a settled turn steered mid-run collapsed both before-steer and
  # after-steer work into a single "Worked for" fold above the steer message.
  @backlog @mobile
  Scenario: A mid-run steer splits a settled turn's work fold on mobile
    Given a settled turn ran work before a mid-run steer and more work after the steer
    When the user views the settled turn on the phone
    Then the pre-steer work folds above the steer message and the post-steer work folds below it
    And expanding the first fold reveals only the work done before the steer

  # Upstream #35549: work rows placed timestamps before a trailing disclosure slot, leaving them
  # inset from the worked-for accordion timestamp.
  @backlog @desktop @priority-low
  Scenario: Timeline activity timestamps align on the right edge without empty disclosure chevrons
    Given a thread timeline shows a worked-for accordion alongside non-expandable watch or work rows
    When the user views the timeline
    Then each work row aligns its timestamp with the right edge of the worked-for timestamp
    And entries without expandable details omit a disclosure chevron

  # Upstream #35680: long MCP app download names no longer split an emoji.
  @backlog @desktop @mobile @priority-low
  Scenario: MCP downloads keep whole characters
    When an MCP app offers a filename of 199 ASCII letters followed by an emoji
    Then the suggested download name ends after the 199 letters

  # Upstream #24042: PASS and FAIL badges stay readable in dark command output.
  @backlog @desktop @mobile @priority-low
  Scenario: Command badges stay readable on dark themes
    When command output shows PASS and FAIL on coloured backgrounds
    Then the fallback text colour gives at least 3:1 contrast against each background

  # Upstream #30290: file changes with an empty list keep their file name.
  @mc @shared @priority-high @backlog-desktop @backlog-mobile
  Scenario: An empty change list keeps the reported filename
    Given the provider reports a file change for "report.md" with an empty list of changes
    Then the work log and handoff history both name "report.md"

  # Upstream #36321: an image opened in an expanded tool belongs to its group.
  @backlog-desktop @backlog-mobile @shared
  Scenario: An image opened in an expanded tool belongs to its group
    Given a group of tool calls viewed three images
    When the user opens the second from its expanded call
    Then the user can go back to the first or forward to the third

  # Upstream #34332: preserve Unicode during command output overwrites.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Command output overwrites respect wide and combining characters
    Given a command printed "界éa"
    When the command replaces the fourth terminal column with "Z"
    Then the output reads "界éZ"

  # Upstream #33347: MCP app tool calls hid their standard tool row and result behind only the
  # inline app card, losing visibility into tool arguments, status, and text output.
  @backlog @mc @desktop @mobile
  Scenario: MCP app tool calls keep their tool row and result beside the inline app card
    Given an agent tool call returns an MCP app resource
    When the user views the turn in the timeline
    Then the timeline shows the tool call row with its bounded tool result alongside the rendered MCP app card

  # Upstream #36116: on mobile, an assistant final answer followed by more work in the same run
  # was folded into "Worked for" and hidden in Zen mode instead of staying visible.
  @backlog @mobile
  Scenario: A final answer followed by more work in the same run stays visible on mobile
    Given an agent emits a final answer and then runs follow-up work within the same run
    When the user views the thread on mobile in standard mode or Zen mode
    Then the final answer stays visible outside any "Worked for" fold

  # Upstream #36497: clicking a <label> inside an inline html_render frame scrolled the outer
  # conversation timeline unexpectedly.
  @backlog @desktop
  Scenario: Clicking a label inside an inline html_render page does not jump the chat scroll
    Given an inline html_render page in the timeline contains form controls with associated labels
    When the user clicks a label inside that rendered page
    Then the associated control activates while the conversation timeline keeps its scroll position

  # Upstream #30806: pretty-printing JSON tool output parsed through JavaScript Number and
  # silently rounded integers beyond 2^53 such as 64-bit IDs.
  @shared @backlog-desktop @backlog-mobile
  Scenario: Tool output displays integers beyond 2^53 without rounding
    Given a tool returns JSON text containing a 64-bit integer such as 9007199254740993 or 1234567890123456789
    When the work log formats that tool output for display
    Then the exact integer digits are preserved without floating-point rounding

  # Upstream #36793: commands that printed a JSON object shaped like a legacy Claude Bash result
  # lost their braces, keys, extra fields and trailing newline when expanded.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Command output that happens to be a JSON object stays literal when expanded
    Given a shell command prints a JSON object containing keys like "stdout" and "requestId" with a trailing newline
    When the user expands that command's output in the work log
    Then the literal JSON object including its braces, "requestId" field and trailing newline is preserved verbatim
    And legacy Claude envelope unpacking applies only to rows recorded by Claude before October 8, 2026
