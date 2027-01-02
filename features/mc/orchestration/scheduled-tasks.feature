# Sources:
#   https://github.com/pingdotgg/t3code/commit/f2aa99694b9e65b146dedeb4660f5ff00adce6c5
#   https://github.com/pingdotgg/t3code/pull/37299
#   https://github.com/pingdotgg/t3code/pull/37149
#   https://github.com/pingdotgg/t3code/pull/32115
#   https://github.com/pingdotgg/t3code/pull/27716
#   https://github.com/pingdotgg/t3code/pull/36821
#   https://github.com/pingdotgg/t3code/pull/28831
#   https://github.com/pingdotgg/t3code/pull/23609
#   https://github.com/hal-c2/hal-c2/issues/2722
#   https://github.com/hal-c2/hal-c2/issues/2389 (a one-time task cut off by a restart)
#   https://github.com/pingdotgg/t3code/pull/27098
#   https://github.com/pingdotgg/t3code/pull/25647
#   https://github.com/pingdotgg/t3code/pull/17458
#   https://github.com/pingdotgg/t3code/pull/22070
#   https://github.com/pingdotgg/t3code/pull/17451
#   https://github.com/pingdotgg/t3code/pull/18467
#   https://github.com/pingdotgg/t3code/pull/15768
#   https://github.com/pingdotgg/t3code/pull/2829
#   apps/server-ex/lib/hal_c2/scheduled_tasks.ex (scheduledTasks.list, scheduledTasks.upsert,
#     scheduledTasks.delete, scheduledTasks.setEnabled, scheduledTasks.runNow, watchers)
#   apps/server-ex/lib/hal_c2/flows.ex, flows/nodes/steps.ex (agent.send),
#     flows/nodes/triggers.ex (trigger.schedule)
#   apps/server-ex/lib/hal_c2/mcp/tools.ex (list_scheduled_tasks, schedule_task,
#     update_scheduled_task, delete_scheduled_task, run_scheduled_task_now)
#   apps/server-ex/config/runtime.exs (HAL_C2_MC_NO_AUTO_ACTIONS)
#   apps/server/src/scheduledTasks/ScheduledTaskService.ts, Schedule.ts and their tests
#   apps/server/src/mcp/OrchestratorMcpService.ts (scheduled task title)
#   packages/contracts/src/scheduledTask.ts, rpc.ts (scheduledTasks.subscribe)
#   V2 commands issued: message.dispatch (queue_after_active, scheduledTaskId), and a
#     thread launch with an initial message
#   https://github.com/pingdotgg/t3code/pull/27983
#   https://github.com/pingdotgg/t3code/pull/28104
#   https://github.com/pingdotgg/t3code/pull/28474
#   https://github.com/pingdotgg/t3code/pull/29889
#   https://github.com/pingdotgg/t3code/pull/29620
#   https://github.com/pingdotgg/t3code/pull/32494
#   https://github.com/pingdotgg/t3code/pull/34801
#   https://github.com/pingdotgg/t3code/pull/34811
#   https://github.com/pingdotgg/t3code/pull/34815
#   https://github.com/pingdotgg/t3code/pull/34950
#   https://github.com/pingdotgg/t3code/pull/36103
#   https://github.com/pingdotgg/t3code/pull/34149
Feature: Scheduled tasks
  A scheduled task sends a prompt on a schedule, either into a thread it is bound
  to or as the first message of a new thread each time. It is a flow — a schedule
  trigger sending its prompt — run by the MC's one timer, the timer every
  flow's schedule arms.

  Background:
    Given an MC with a project "demo"
    And the local time zone of the MC is used for times of day

  @mc
  Scenario: Creating a task with defaults
    When a client saves a new task "Nightly review" every 1 hour in "demo"
    Then the task is enabled, has never run, has run 0 times and is due in 1 hour
    And it was created by the user from the web

  @mc
  Scenario Outline: Only valid schedules are accepted
    When a client saves a task with schedule <schedule>
    Then it fails with "The schedule is not valid."

    Examples:
      | schedule                         |
      | every 30 seconds                 |
      | every "ten" milliseconds         |
      | at time of day "24:00"           |
      | at time of day "9:5"             |
      | of an unknown type               |

  @mc
  Scenario Outline: A fixed time runs at the next matching local time
    Given it is <now> local time on a <today>
    When a client saves a task at "<time>" on <days>
    Then the task is next due <next>

    Examples:
      | now   | today     | time  | days             | next                   |
      | 08:00 | Monday    | 09:00 | every day        | Monday at 09:00        |
      | 10:00 | Monday    | 09:00 | every day        | Tuesday at 09:00       |
      | 10:00 | Friday    | 9:00  | Mondays only     | next Monday at 09:00   |

  @mc
  Scenario: Tasks are listed newest first
    Given tasks "a" then "b" were created
    When a client lists the tasks
    Then it receives "b" then "a"

  @mc
  Scenario: Editing a task that was deleted meanwhile fails
    Given a client opened task "a" for editing and it was then deleted
    When the client saves its edit as an edit of an existing task
    Then it fails with "Schedule task not found."
    And no task is recreated

  @mc
  Scenario: Keeping the schedule keeps the pending run
    Given task "a" is due at 09:00
    When a client renames task "a" without changing its schedule
    Then task "a" is still due at 09:00

  @mc
  Scenario: Changing the schedule aims the next run afresh
    Given task "a" runs every hour and is due at 09:00
    When a client changes it to every 2 hours at 08:30
    Then task "a" is due at 10:30

  @mc
  Scenario: Disabling a task clears its next run and enabling it aims a new one
    When a client disables task "a"
    Then task "a" has no next run
    When a client enables task "a"
    Then task "a" has a next run

  @mc
  Scenario: Deleting a task
    When a client deletes task "a"
    Then task "a" is no longer listed

  @mc
  Scenario Outline: Unknown tasks are refused
    When a client <action> task "missing"
    Then it fails with "Schedule task not found."

    Examples:
      | action  |
      | deletes |
      | enables |
      | runs now |

  @mc
  Scenario: A task bound to a thread queues its prompt there
    Given task "a" is bound to thread "t1"
    When task "a" becomes due
    Then its prompt is sent to "t1" to start after any active turn
    And the message records that it came from task "a"

  # Upstream #18467: a bound task switched its thread back to the provider and model saved with
  # the task; bound runs now take the thread's current selection.
  @mc @priority-high
  Scenario: A task bound to a thread runs on the thread's current provider and model
    Given task "a" was created bound to thread "t1" while "t1" used "codex"
    And the user has since switched "t1" to "claudeAgent"
    When task "a" becomes due
    Then its prompt runs on "claudeAgent" with the model "t1" uses now
    And "t1" is not switched back to "codex"

  @mc
  Scenario: An unbound task starts a new thread each time
    Given task "a" is not bound to a thread and uses a new worktree
    When task "a" becomes due
    Then a new thread titled like the task is launched in "demo" with the task's model and modes
    And its first message is the task's prompt, recorded as coming from task "a"

  # Upstream #17451: a task for No project asking for a new worktree failed on the plain scratch
  # folder; it now runs in a fresh scratch folder, tasks saved that way included.
  @mc @backlog
  Scenario: A task for No project runs in its own scratch folder
    Given task "a" is not bound to a thread, is for "No project" and uses a new worktree
    When task "a" becomes due
    Then a new thread is launched in a fresh scratch folder
    And no worktree is created for it

  @mc
  Scenario: A finished run records its outcome
    When task "a" runs and the prompt is delivered
    Then task "a" last ran successfully, its run count grows by 1 and its next run is aimed

  @mc
  Scenario: A failed run records the error
    Given task "a" is bound to a thread that no longer exists
    When task "a" runs
    Then task "a" last failed with the reason and its run count grows by 1

  # Upstream #29889: a run that failed to start recorded the error with a stack trace and the
  # server's file paths, shown in Settings and to agents listing tasks.
  @mc
  Scenario: A failed run records only the error's message
    Given task "a" is bound to a thread that no longer exists
    When task "a" runs
    Then its last error reads "Thread not found."
    And the error has no stack trace or server file paths

  @mc
  Scenario: Running now answers with the finished task
    When a client runs task "a" now
    Then the answer is task "a" after the run, with its outcome

  # Upstream #25647: a refused run_scheduled_task_now answered "The operation could not be
  # completed." whatever the reason.
  @mc
  Scenario: An agent told a task cannot run now is told why
    Given task "a" runs when its webhook URL receives a request
    When an agent runs task "a" now
    Then the agent is told "Webhook tasks run when their URL receives a request."

  # Upstream #37149: run_scheduled_task_now answered with no thread and no reason when the run started and then failed.
  @backlog @mc
  Scenario: An agent whose scheduled run started and then failed is told why
    Given task "a" cannot start its thread because its project is gone
    When an agent runs task "a" now
    Then the answer says the run failed, with the same reason the task's settings show
    And a run that succeeded is answered without a reason

  # Upstream #29620: Run now replaced the reason a run was refused with "Could not run schedule task."
  @mc @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario Outline: Running a task now that is <state> says so
    Given task "a" is <state>
    When the user runs task "a" now
    Then the run is refused with "<reason>"
    And an agent running it now with run_scheduled_task_now is told the same

    Examples:
      | state                         | reason                            |
      | still dispatching its run     | Schedule task is already running. |
      | deleted just before it starts | Schedule task not found.          |

  # Upstream #17458: run_scheduled_task_now answered with the task's binding, so a run that
  # started a new thread answered with none.
  @mc
  Scenario Outline: An agent running a task now is told the thread the run went to
    Given task "a" <binding>
    When an agent runs task "a" now and <result>
    Then the answer names <thread>
    And task "a" keeps <binding>

    Examples:
      | binding                        | result                     | thread                    |
      | starts a new thread each time  | the run starts "Run 4"     | "Run 4"                   |
      | is bound to the thread "Daily" | the run is queued there    | "Daily"                   |
      | starts a new thread each time  | the run fails to start     | no thread                 |

  # Scheduled runs aim the next run afresh; a manual run leaves the schedule alone.
  @mc
  Scenario: Running a task now leaves its schedule alone
    Given task "a" is due at 09:00 tomorrow
    When a client runs task "a" now
    Then one run starts immediately
    And task "a" is still due at 09:00 tomorrow

  @mc
  Scenario: A task cannot run twice at once
    Given task "a" is running
    When a client runs task "a" now
    Then it fails with "Schedule task is already running."

  # Upstream #28474: an interrupt just as a run began left the task busy until a restart.
  @mc @priority-high
  Scenario: A task whose run was interrupted as it began can run again
    Given a run of task "a" was interrupted just as it began
    When a client runs task "a" now
    Then the task runs
    And its due runs and waiting webhook runs are not skipped

  @mc
  Scenario: A due task that is still running is not started again
    Given task "a" is running and becomes due again
    Then no second run starts

  @mc
  Scenario: A task deleted during its run ends quietly
    Given a client ran task "a" now and deleted it during the run
    When the run ends
    Then the client is told "Schedule task not found."

  @mc
  Scenario: A fixed-time run missed by more than 10 minutes is skipped
    Given task "a" was due at 09:00 and the MC was asleep until 09:30
    When the MC checks its schedule
    Then task "a" does not run and is next due at its following slot

  @mc
  Scenario: An interval run missed while asleep runs when the MC wakes
    Given task "a" runs every hour and was due while the MC was asleep
    When the MC checks its schedule
    Then task "a" runs

  # Upstream #15768: interval tasks count elapsed time across daylight saving changes.
  @mc
  Scenario: An interval task keeps its interval across a clock change
    Given a task runs every two hours in New York
    When the clocks go back an hour between two runs
    Then the next run is two hours after the last one

  # A scratch MC on a copy of real data, started on copied data, names real checkouts.
  @mc
  Scenario: An MC without automatic actions skips a due run
    Given the MC runs without automatic actions
    And task "a" runs every hour and was due while the MC was asleep
    When the MC checks its schedule
    Then task "a" does not run and is next due in an hour

  @mc
  Scenario: An MC without automatic actions still runs a task now
    Given the MC runs without automatic actions
    When a client runs task "a" now
    Then the answer is task "a" after the run, with its outcome

  @mc
  Scenario: The schedule is checked at least once a minute
    Given the next task is due in 3 hours
    Then the MC checks its schedule again within a minute

  # Upstream #27098: idle servers stopped polling every few seconds; in review, a task whose next
  # run was beyond the year 9999 stalled every other task. The once-a-minute check above stays.
  @mc @priority-low
  Scenario: A task due thousands of years from now does not hold up the others
    Given task "a" is next due in the year 11533
    And task "b" is due now
    When the MC checks its schedule
    Then task "b" runs

  @mc
  Scenario: A run cut short by a restart is recorded as failed
    Given task "a" was running when the MC stopped
    When the MC starts
    Then task "a" last failed with "The server stopped during this run."

  @mc
  Scenario: A task cut short by a restart is not run again at once
    Given task "a" runs every hour and was running when the MC stopped
    When the MC starts and checks its schedule
    Then task "a" does not run again straight away
    And its run count includes the interrupted run
    And it is next due one interval after the restart

  # hal-c2#2389: its only run was cut off, so running it again is the user's to ask for.
  @mc
  Scenario Outline: A one-time task cut short by a restart can be run again
    Given task "a" runs once and was running when the MC stopped
    When the MC starts and checks its schedule
    Then task "a" does not run again straight away
    And task "a" last failed with "The server stopped during this run."
    Given task "a" is left switched <state>
    When a client runs task "a" now
    Then task "a" runs once more and shows that run's result

    Examples:
      | state |
      | on    |
      | off   |

  @mc
  Scenario: A task that cannot be read does not stop the others
    Given the stored record of task "a" is corrupt
    And task "b" is due
    When the MC checks its schedule
    Then task "b" runs
    And task "a" is skipped without an error to the clients

  @mc
  Scenario: A corrupt task that was running when the MC stopped is released
    Given the stored record of task "a" is corrupt and shows it running when the MC stopped
    When the MC starts
    Then task "a" is no longer marked running
    And it is not run again

  @mc
  Scenario: A corrupt task set up afresh keeps its run count and last run
    Given task "a" exists
    And only the next run of its stored record is corrupt
    When the MC starts
    Then task "a" is due again, with the run count and last run it had

  @mc
  Scenario: A tasks file that cannot be read when the MC starts is kept
    Given task "a" exists
    And the file of saved tasks was cut off while the MC was stopped
    When the MC starts
    Then task "a" is listed as before and says the saved tasks could not be read
    And the file of saved tasks is still as it was found

  @mc
  Scenario: A tasks file that stops being readable while the MC runs is not written over
    Given task "a" exists
    And the file of saved tasks was cut off while the MC was running
    When task "a" runs on its schedule
    Then task "a" says the saved tasks could not be read
    And the file of saved tasks is still as it was found

  @mc
  Scenario: A change to a task is refused while the saved tasks cannot be read
    Given task "a" exists
    And the file of saved tasks was cut off while the MC was running
    When a client saves a new task "b", pauses task "a" and deletes task "a"
    Then each is refused, saying the saved tasks could not be read
    And task "a" is the only task, still on
    And the file of saved tasks is still as it was found

  @mc
  Scenario: Tasks come back when their file can be read again
    Given task "a" exists
    And the file of saved tasks was cut off while the MC was stopped
    And the MC starts
    When the user repairs the file of saved tasks
    And the MC checks its schedule
    Then task "a" is listed with its schedule and history
    And a client can save a new task "b"

  @mc
  Scenario: Tasks run on while their file cannot be written, and are saved once it can be
    Given task "a" exists
    And the file of saved tasks cannot be written
    When task "a" runs on its schedule
    Then task "a" says the saved tasks could not be written
    When a client saves a new task "b", pauses task "a" and deletes task "a"
    Then each is refused, saying the saved tasks could not be written
    And task "a" is the only task, still on
    When the file of saved tasks can be written again
    And the MC checks its schedule
    Then task "a" is saved with its run and says nothing is wrong
    And a client can save a new task "b"

  @mc
  Scenario: Tasks survive a restart
    Given task "a" exists
    When the MC restarts
    Then task "a" is listed with its schedule and history

  @mc
  Scenario: Watchers see every change
    Given a client watches the scheduled tasks
    When task "a" is saved, runs or is deleted
    Then the client receives the updated task list each time

  @mc
  Scenario: An agent schedules a task bound to its own thread
    Given thread "caller" in "demo" has a turn running
    When the agent of "caller" schedules "Check CI" every hour
    Then the task is bound to "caller", uses its model and modes, and was created by an agent through MCP

  # Upstream #28104: schedule_task and update_scheduled_task take a one-time schedule.
  @mc
  Scenario: An agent schedules a task to run once
    When an agent schedules "Check CI" to run once tomorrow at 09:00
    Then the task's next run is tomorrow at 09:00
    And after that run it has no next run

  @mc
  Scenario: An agent's task title defaults to the start of its prompt
    When an agent schedules a task without a title
    Then the title is the first 60 characters of the prompt

  # Dropped: contradicts the passing scenario above (apps/server-ex/lib/hal_c2/mcp/tools.ex
  # takes the first 60 characters). The Node server cut the first line at 80 characters and fell
  # back to a fixed title. We keep what works today (#241).
  @dropped @mc
  Scenario Outline: An agent's task title comes from the first line of its prompt
    When an agent schedules a task without a title and with a prompt that <prompt>
    Then the title is <title>

    Examples:
      | prompt                              | title                                |
      | starts with a line of 100 characters | the first 80 characters of that line |
      | has several lines                   | the first line, trimmed              |
      | starts with an empty line           | "Scheduled task"                     |

  @mc
  Scenario: Unbinding a task from the thread makes it launch fresh worktrees
    Given thread "caller" has a task bound to it
    When the agent of "caller" updates the task to not be bound to its thread
    Then each run launches a new worktree from origin's main

  # Upstream #27983: unbound tasks hardcoded main, so every run on a repository whose default
  # branch is anything else failed with ref_not_found before the prompt started.
  @mc @priority-high
  Scenario Outline: An agent's unbound task starts from the project's default branch
    Given "demo" is a repository where <repository>
    When an agent schedules a task in "demo" that is not bound to its thread
    Then each run launches a new worktree from <base>

    Examples:
      | repository                                                       | base               |
      | origin's default branch is "master"                              | "origin/master"    |
      | origin has "master" but records no default branch                | "origin/master"    |
      | the only remote is "upstream", whose default branch is "develop" | "upstream/develop" |
      | there is no remote and the local branch is "master"              | "master"           |
      | origin has "main" and a stale local "master" exists              | "origin/main"      |
      | no remote or local branch is named "main" or "master"            | "main"             |

  # Upstream #37299: schedule_task refused a project that takes its default model from the environment.
  @backlog @mc
  Scenario: A task scheduled from outside any thread uses the model the project falls back to
    Given "demo" has no default model of its own and the environment's default is "Opus" at effort High
    When a caller that has no thread schedules an unbound task in "demo" without naming a model
    Then the task is saved with "Opus" at effort High
    And a default model of "demo" itself is used instead when it has one

  # Upstream #22070: tasks bound to a deleted thread were left behind with their webhook deliveries.
  @mc
  Scenario: Deleting a thread deletes the tasks bound to it
    Given "Check CI" is bound to thread "caller" and "Nightly" was unbound from it
    When the user deletes thread "caller"
    Then "Check CI" and its webhook deliveries are deleted
    And "Nightly" is kept

  @mc
  Scenario: Agents see and change only their project's tasks and those they made
    Given a task belongs to another project
    When the agent of "caller" lists, updates, deletes or runs it
    Then it is not listed and every change is refused

  @mc
  Scenario: An agent schedules work in another project
    When the agent of "caller" schedules a task in project "api" without saying where its runs go
    Then each run starts a new thread in "api"
    And the agent of "caller" lists, updates, runs and deletes that task

  @mc
  Scenario: A task in another project cannot post into the agent's thread
    When the agent of "caller" schedules a task in project "api" bound to its own thread
    Then it is refused saying to leave bindToCurrentThread out
    And no task is saved

  @mc
  Scenario: A time that only differs in padding keeps the pending run
    Given task "a" at "9:00" is due at 09:00
    When a client saves it with time "09:00"
    Then task "a" is still due at 09:00

  @mc
  Scenario: A stored legacy task under a minute runs every minute
    Given a stored task from an older version runs every 30 seconds
    When the MC loads it
    Then it runs every minute rather than being refused

  # Upstream #32494: an agent update that passed "not bound" to an unbound task reset the
  # task's saved workspace to a new worktree.
  @mc
  Scenario: Updating an unbound task keeps the workspace it was saved with
    Given task "a" is not bound to a thread and the user set it to use the project checkout
    When an agent updates task "a" and says it is not bound to its thread
    Then task "a" still uses the project checkout
  # Upstream #23609: a recurring task bound to a slow or busy thread piled up multiple queued copies in the thread queue.
  # HAL-C2 #2722: the same pile-up in a held queue. A copy the user edited still waits;
  # one they cancelled or sent as a steer no longer does.
  @mc
  Scenario: A recurring task bound to a busy thread keeps at most one queued occurrence
    Given a recurring scheduled task is bound to an existing thread whose active run stays busy across three due intervals
    When those due intervals elapse
    Then at most one occurrence of that task sits queued in the thread while its next scheduled run time keeps advancing
    And manual "Run now" triggers, webhooks and fresh-thread scheduled tasks are unaffected

  # Upstream f2aa99694b9e65b146dedeb4660f5ff00adce6c5: a task skipped every run without saying that an earlier one was held.
  @backlog @mc @shared
  Scenario: A recurring task whose earlier run is held says what to do
    Given a recurring scheduled task's last run waits in its thread's held queue
    When the task's next run is due
    Then the task shows as failed, saying an earlier run is held in the thread's queue
    And it says to resume or remove that run
    And the task's next run time still moves on

  # HAL-C2 #2790: a task's log (scheduledTasks.listWebhookDeliveries) held only webhook
  # requests and timed runs it skipped, so a client showing it could not show what ran.
  @mc
  Scenario: A task's log keeps the runs it made beside the runs it skipped
    Given a recurring scheduled task is bound to an existing thread whose active run stays busy across three due intervals
    When those due intervals elapse
    And the task is run by hand
    Then the task's log lists, newest first, the run by hand, the two skipped runs as busy and the run on its schedule
  # Upstream #34801: updating a scheduled task ignored changes to freshSession.
  @mc
  Scenario: Updating a scheduled task applies changes to freshSession
    Given a scheduled task exists with freshSession turned off
    When the scheduled task is updated with freshSession turned on
    Then the stored task has freshSession turned on and its next run starts a fresh session

  # A fresh session starts in the task's thread; an unbound task has none to start anew.
  @mc
  Scenario: freshSession is refused on a task bound to no thread
    Given an agent's unbound scheduled task exists with freshSession turned off
    When an agent asks for freshSession on a new unbound task and on that unbound task
    Then both calls are refused as invalid requests and the stored tasks are unchanged

  # Upstream #34811: a fresh-session schedule refused to fire while an older session of the thread
  # still had background work running.
  # Dropped: a thread has one provider conversation, and a fresh-session run replaces it
  # (HalC2.Orchestration.Handoff.fresh_session/6), so no older session is left beside it (#3220).
  @dropped @mc
  Scenario: A fresh-session scheduled task still runs while an older session has background work
    Given a thread has a scheduled task with freshSession turned on
    And an older session of that thread still has a background command running
    When the scheduled task comes due
    Then the scheduled task starts its fresh session without waiting on the older session's background work
  # Upstream #34815: missed fixed-time slots and scheduled runs ending in any terminal status
  # other than completed (failed, stopped, cancelled, rolled back) left the task showing succeeded.
  # Complements "A missed fixed-time run is skipped when the server wakes up" above.
  @mc
  Scenario Outline: A scheduled task records a failure when a slot is missed or its run does not complete
    Given a scheduled task is due to run
    When <event>
    Then the scheduled task records its last run status as failed with "<reason>"
    And a newer run's status is never overwritten by a stale outcome

    Examples:
      | event                                                  | reason                       |
      | a fixed-time slot is missed while the MC is stopped    | missed fixed-time slot       |
      | the scheduled run fails without a provider message     | The run failed.              |
      | the user stops the scheduled run                       | The run was stopped.         |
      | the queued scheduled run is cancelled before starting  | The run was cancelled.       |
      | the scheduled run is rolled back                       | The run was rolled back.     |

  # Upstream #34815: the one run that ends uncompleted without failing the task.
  @mc
  Scenario: Promoting a queued scheduled message to steer does not mark the scheduled task failed
    Given a scheduled task queued a message on a busy thread
    When the queued message is promoted to steer the active run
    Then the cancelled queue wrapper does not mark the scheduled task as failed
  # Upstream #34950: the schedule_task tool schema told agents bindToCurrentThread always
  # defaults to true, even when scheduling into another project where omitted starts a new thread.
  @mc
  Scenario: The schedule_task tool description states the conditional bindToCurrentThread default
    When an agent inspects the schema of "schedule_task"
    Then the description of "bindToCurrentThread" explains that omitting it binds to the current thread only for the thread's own project and otherwise starts a new thread per run

  # Upstream #32115: retain scheduled dispatch refusal reasons.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A scheduled send keeps the reason it was refused
    Given a scheduled task requests a fresh session in its bound thread
    When the MC refuses the send
    Then the task's last error still gives the specific reason when reopened

  # Upstream #36821: scheduled tasks in a non-Git project run in its folder instead of failing.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Scheduled tasks outside Git run in the project folder
    Given a project folder is outside any Git repository
    When the user saves a scheduled task requesting a new worktree
    Then the task is saved to run in the project folder
    And its runs start there

  # Upstream #27716: filter scheduled tasks without exposing webhook URLs.
  @mc @priority-high
  Scenario: Agent task lookup requires both the requested task and project to match
    Given task "nightly" belongs to project "api"
    When the agent lists task "nightly" scoped to another project
    Then no tasks are returned

  # Upstream #27716: filter scheduled tasks without exposing webhook URLs.
  @mc @priority-high
  Scenario Outline: Listing or editing a scheduled task never reveals its webhook URL
    Given a scheduled task has a webhook trigger
    When the agent <action>
    Then the response omits the webhook URL

    Examples:
      | action |
      | lists the task |
      | changes its title |

  # Upstream #36103: a fresh-session scheduled run reused the thread's conversation session record,
  # making later user messages resume the scheduled run's session instead of the user's thread.
  # Dropped: a thread has one provider conversation, and a fresh-session run replaces it
  # (HalC2.Orchestration.Handoff.fresh_session/6), so the user's next message continues the fresh
  # one (#3220).
  @dropped @mc
  Scenario: A fresh-session scheduled run does not take over the thread conversation session
    Given a thread with an existing conversation session has a scheduled task configured to run in a fresh session
    When the scheduled task executes in a fresh session on that thread
    And the user later sends a follow-up message in the thread
    Then the user's follow-up continues the thread's original conversation session rather than the scheduled run's session

  # Upstream #34149: a thread-bound scheduled run queued while the thread was busy ran with the
  # provider and model captured at trigger time instead of the thread's current model when dequeued.
  @mc
  Scenario: A queued thread-bound scheduled run follows the thread's current model when it starts
    Given a thread-bound scheduled task has no explicit model override and queues a delivery while the thread is busy
    When the user switches the thread's model before the queued delivery starts
    Then the scheduled delivery runs on the thread's current provider and model

  # Upstream #28831: truncating a long scheduled-task prompt at 80 UTF-16 code units could split
  # a surrogate pair and store a broken trailing character. In HAL-C2 a task without a title is
  # "Scheduled task" and its runs' threads cut the prompt at 60 graphemes, so no cut lands inside
  # an emoji, and its UTF-8 text cannot carry a lone surrogate to drop or fall back from.
  @dropped @mc @priority-low
  Scenario: Truncating a long scheduled-task prompt for its default title does not split an emoji
    When a scheduled task is created without an explicit title from a long prompt whose 80th UTF-16 unit falls inside an emoji
    Then the derived default title drops the trailing lone surrogate instead of storing a broken character
    And a prompt whose first line contains only a lone surrogate falls back to "Scheduled task"
