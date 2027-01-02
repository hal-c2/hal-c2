# Sources:
#   https://github.com/pingdotgg/t3code/pull/37364
#   https://github.com/pingdotgg/t3code/pull/24442
#   https://github.com/pingdotgg/t3code/pull/26074
#   https://github.com/pingdotgg/t3code/pull/19704
#   https://github.com/pingdotgg/t3code/pull/21187
#   https://github.com/pingdotgg/t3code/pull/2829
#   packages/contracts/src/orchestrationV2.ts (thread.create, thread.created, thread.metadata.update,
#     thread.metadata-updated, thread.archive, thread.archived, thread.unarchive, thread.unarchived,
#     thread.delete, thread.deleted, thread.removed, thread.visit, thread.visited, thread.mark-unread,
#     thread.marked-unread, thread.runtime-mode.set, thread.runtime-mode-updated,
#     thread.interaction-mode.set, thread.interaction-mode-updated, thread.updated,
#     thread.title.regeneration.complete, thread.created.record)
#   packages/contracts/src/rpc.ts (orchestration.dispatchCommand)
#   apps/server-ex/lib/hal_c2/orchestration.ex
#   apps/server/src/orchestration-v2/ (decider and projector for thread commands)
#   apps/server/src/orchestration-v2/Orchestrator.ts (archive stopping the provider session)
#   apps/server/src/orchestration-v2/ResourceCleanupService.ts, ThreadDeletion.ts, EffectWorker.ts
#     (terminals and attached files cleaned up after archive and delete)
#   docs/internals/glossary.md
#   https://github.com/pingdotgg/t3code/pull/14104
#   https://github.com/pingdotgg/t3code/pull/27990
#   https://github.com/pingdotgg/t3code/pull/29853
#   https://github.com/hal-c2/hal-c2/issues/612 (a turn still starting when its thread is deleted)
#   https://github.com/hal-c2/hal-c2/issues/2416 (a turn running in an archived thread)
Feature: Thread lifecycle in the orchestration engine
  A thread is the durable conversation for a project. The engine creates it,
  records its metadata, and moves it between active, archived and deleted, with
  every change visible as an event on the thread's stream.

  Background:
    Given an MC with a project "demo" rooted at a git repository

  @mc
  Scenario: Creating a thread records it on the project
    When a client creates thread "t1" in "demo" titled "Fix the build"
    Then thread "t1" exists with title "Fix the build"
    And a thread-created event is recorded for "t1"
    And the thread's runtime mode is "full-access" and its interaction mode is "default"

  @mc
  Scenario: Creating a thread with a branch and worktree remembers both
    When a client creates thread "t1" in "demo" on branch "feature/x" in worktree "/work/x"
    Then thread "t1" records branch "feature/x" and worktree "/work/x"

  # Upstream #19704: thread.create for an existing id, live or deleted, is refused instead of overwriting or reviving it
  @mc
  Scenario: Creating a thread with an id that already exists is refused
    Given thread "t1" exists in "demo"
    When a client creates thread "t1" in "demo" again
    Then the command fails with "Thread t1 already exists."
    And thread "t1" is unchanged

  @mc
  Scenario: A command naming an unknown thread is refused
    When a client archives thread "missing"
    Then the command fails with "unknown thread missing"

  @mc
  Scenario: A command type the MC does not implement is refused by name
    When a client dispatches a command of a type the MC does not serve
    Then the command fails saying that type "is not supported by this MC yet"

  @mc
  Scenario: Renaming a thread
    Given thread "t1" exists in "demo" titled "Old"
    When a client updates the metadata of "t1" with title "New"
    Then thread "t1" is titled "New"
    And a thread-metadata-updated event is recorded

  @mc
  Scenario Outline: Metadata updates change only the named field
    Given thread "t1" exists in "demo"
    When a client updates the metadata of "t1" with <field> set to <value>
    Then thread "t1" has <field> <value>

    Examples:
      | field           | value           |
      | branch          | "feature/y"     |
      | worktree path   | "/work/y"       |

  @mc
  Scenario: A metadata update guarded by the expected worktree fails when the worktree moved
    Given thread "t1" is in worktree "/work/a"
    When a client updates the branch of "t1" expecting worktree "/work/b"
    Then the command fails with "the thread's worktree changed"
    And the branch of "t1" is unchanged

  @mc
  Scenario: Asking for a new title marks the thread as regenerating and starts it
    Given thread "t1" has user and assistant messages
    When a client updates the metadata of "t1" asking to regenerate the title
    Then thread "t1" shows title regeneration started by that command
    And a new title is generated from the thread's messages and its previous title

  @mc
  Scenario: A regenerated title that equals the old one clears the mark without renaming
    Given thread "t1" is regenerating its title
    When the generated title equals the current title
    Then thread "t1" keeps its title
    And the title regeneration mark is cleared

  @mc
  Scenario: A failed title regeneration clears the mark
    Given thread "t1" is regenerating its title
    When title generation fails
    Then the title regeneration mark is cleared
    And thread "t1" keeps its title

  @mc
  Scenario: A title that could not be made is told apart from one that was kept
    Given thread "t1" is regenerating its title
    When title generation fails
    Then the row of "t1" says the title of that request could not be made
    When the user asks for a title again and gets the one "t1" has
    Then the row of "t1" says nothing of a title that could not be made

  @mc
  Scenario: A thread with no messages cannot regenerate its title
    Given thread "t1" has no messages
    When a client asks to regenerate the title of "t1"
    Then the title regeneration mark is cleared without asking a model

  # Upstream #27990: a provider subagent's thread copied its parent's pending title mark, which
  # only the parent's title job ever cleared, so the child showed "Regenerating…" forever.
  @mc
  Scenario: A subagent started while its parent's title is generating is not marked regenerating
    Given thread "t1" is regenerating its title
    When the provider in "t1" starts a subagent with a thread of its own
    Then the subagent's thread has no title regeneration mark
    And its title can be regenerated

  # Upstream #37364: threads that had copied another thread's title mark stayed on "Regenerating…" for good.
  @backlog @mc @shared @priority-low
  Scenario: A title mark that no title job will clear is gone after the MC starts
    Given the stored thread "t1" is marked as regenerating its title and no title job for it is waiting or running
    When the MC starts
    Then "t1" is no longer marked as regenerating its title
    And a thread whose title job is still waiting keeps its mark

  @mc
  Scenario: Setting a title explicitly cancels a pending regeneration
    Given thread "t1" is regenerating its title
    When a client updates the metadata of "t1" with title "Chosen"
    Then thread "t1" is titled "Chosen"
    And the title regeneration mark is cleared

  @mc
  Scenario: A client completes title regeneration with a command
    Given thread "t1" is regenerating its title for request "r1"
    When a client completes title regeneration "r1" with title "Done"
    Then thread "t1" is titled "Done"
    And a completion for a different request id changes nothing

  @mc
  Scenario: Archiving a thread records when it was archived
    Given thread "t1" exists in "demo"
    When a client archives "t1"
    Then thread "t1" is archived
    And a thread-archived event is recorded

  # A thread whose agent is running is not archived (thread-organization.feature), so
  # the queue is one a Stop held.
  @mc
  Scenario: Archiving a thread cancels its queued messages
    Given thread "t1" holds two messages the user queued, paused by a Stop
    When a client archives "t1"
    Then both queued runs are cancelled

  @mc
  Scenario: Archiving a thread closes its terminals and deletes their history
    Given thread "t1" has two open terminals with saved output
    When a client archives "t1"
    Then both terminals are closed
    And their saved output is deleted

  @mc
  Scenario: A terminal opened after unarchiving outlives the archive's cleanup
    Given thread "t1" has an open terminal with saved output
    And provider work for "t1" is still running
    When a client archives "t1"
    And a client unarchives "t1"
    And the terminal of "t1" is opened again with new output
    And the provider work finishes
    Then the reopened terminal is still running
    And its new output is kept

  @mc @priority-high
  Scenario: Archiving a thread stops its agent's live session
    Given thread "t1" is idle with a live provider session that left work running in the background
    When a client archives "t1"
    Then the provider session of "t1" is stopped with the reason "Thread archived."
    And the background work ends with it

  # A run its provider finished that the thread has not settled ("waiting", upstream's
  # checkpoint drain, which a thread imported from T3 Code can hold) is over: archiving
  # completes it rather than keep the session alive for it.
  @mc
  Scenario: Archiving a thread whose finished turn has not settled stops its session
    Given thread "t1" is idle with a live provider session that left work running in the background
    And its provider finished the latest turn of "t1", which has not settled
    When a client archives "t1"
    Then the provider session of "t1" is stopped with the reason "Thread archived."
    And the background work ends with it
    And the latest turn of "t1" is completed

  @mc
  Scenario: Unarchiving a thread makes it active again
    Given thread "t1" is archived
    When a client unarchives "t1"
    Then thread "t1" is not archived
    And a thread-unarchived event is recorded

  @mc
  Scenario: Unarchiving does not bring back queued messages that archiving cancelled
    Given thread "t1" was archived with a queued message
    When a client unarchives "t1"
    Then the queued message stays cancelled

  # As on the Node server: archiving does not stop a message sent afterwards from
  # queueing, but nothing starts it until the thread is back, and the queue of an
  # archived thread cannot be resumed (queue-and-steering.feature).
  @mc
  Scenario: An archived thread starts nothing from its queue until it is unarchived
    Given thread "t1" was archived, then given a running turn and a message queued after it
    When the user interrupts the run
    And a client tries to resume the queue of "t1"
    Then the command fails with "Thread t1 is not active."
    And the queued message is still queued
    When a client unarchives "t1"
    And the user resumes the queue of "t1"
    Then the queued message starts

  # The turn there is one of a message sent to the archived thread: a thread is not
  # archived while its agent runs (thread-organization.feature "The engine refuses to
  # archive a thread whose agent is running").
  @mc
  Scenario: The turn running in an archived thread finishes and its session then stops
    Given thread "t1" was archived, then given a running turn and a message queued after it
    When the agent of "t1" answers and its turn ends
    Then the answer of "t1" is kept and its run is completed
    And the provider session of the archived "t1" stops with the reason "Thread archived."
    And the message queued in "t1" has not started

  @mc
  Scenario: Deleting a thread removes it from the shell
    Given thread "t1" exists in "demo"
    When a client deletes "t1"
    Then thread "t1" records when it was deleted
    And "t1" no longer appears among the project's threads

  # The client flow is threads/archive-delete.feature "Deleting a thread with a running
  # agent stops the agent first".
  @mc
  Scenario: Deleting a thread stops its live provider session first
    Given thread "t1" has a live provider session
    When a client deletes "t1"
    Then the provider session of "t1" is stopped before "t1" is removed

  @mc
  Scenario: Deleting a thread closes its terminals and deletes their history
    Given thread "t1" has an open terminal with saved output
    When a client deletes "t1"
    Then the terminal is closed
    And its saved output is deleted

  @mc
  Scenario: Deleting a thread removes the files attached to its messages
    Given thread "t1" has messages with two attached files
    When a client deletes "t1"
    Then both attached files are removed from the MC's attachment storage
    And a file that is already gone does not stop the rest from being removed

  # Upstream #26074: files attached to answers to an agent's questions were left behind when the thread was deleted.
  @mc
  Scenario: Deleting a thread removes the files attached to its question answers
    Given the user answered a question in thread "t1" with an attached file
    When a client deletes "t1"
    Then the attached file and its extracted text are removed from the MC's attachment storage

  # Upstream #29853: an agent's preview recordings stayed in attachment storage after their thread or project was deleted.
  @mc @priority-low
  Scenario Outline: Deleting a thread removes the agent's preview recordings
    Given an agent in thread "t1" recorded the preview
    When a client deletes <what>
    Then the recording is removed from the MC's attachment storage
    But a recording of the thread "t1" was forked from is kept

    Examples:
      | what                  |
      | "t1"                  |
      | the project of "t1"   |

  @mc
  Scenario: Cleanup after deleting a thread is finished after a restart
    Given a client deleted "t1" and the MC stopped before its terminals and attached files were cleaned up
    When the MC starts again
    Then the terminals' saved output and the attached files of "t1" are removed

  @mc @priority-high
  Scenario: Deleting a thread cancels its running and queued work
    Given thread "t1" has a running turn and a queued message "Next"
    When a client deletes "t1"
    Then the running turn and the run for "Next" are cancelled
    And nothing of "t1" starts afterwards

  @mc
  Scenario: Deleting a thread whose turn is still starting sends that turn nowhere
    Given thread "t1" has a turn whose provider session has not started yet
    When a client deletes "t1"
    Then the starting turn is cancelled and never reaches the provider
    And stopping that turn answers "no running turn"

  @mc
  Scenario: Deleting a thread closes the approvals and questions it was waiting on
    Given thread "t1" waits on an approval and on a question
    When a client deletes "t1"
    Then both requests are cancelled with the reason "The thread was deleted."
    And neither can be answered any more

  @mc @priority-low
  Scenario: Deleting a thread that is already deleted keeps the first deletion time
    Given thread "t1" was deleted at 10:00
    When a client deletes "t1" again at 10:05
    Then thread "t1" still records 10:00 as the time it was deleted

  @mc
  Scenario: Deleting a thread emits a removal to shell subscribers
    # The thread must exist before it can be deleted; the MC sends its row marked deleted.
    Given thread "t1" exists in "demo"
    And a client subscribes to the shell
    When a client deletes "t1"
    Then the subscriber receives a thread-removed event for "t1"

  @mc
  Scenario: Visiting a thread marks it read up to the visit
    Given thread "t1" has a completed turn the user has not seen
    When a client records a visit to "t1"
    Then thread "t1" is read as of that visit

  @mc
  Scenario: A late visit never moves the read watermark backwards
    Given thread "t1" was visited at 10:05
    When a client records a visit to "t1" at 10:00
    Then thread "t1" is still read as of 10:05

  # Upstream sets the visit just before the latest turn finished; clearing it left the
  # thread looking never opened, which no client shows as unread.
  @mc
  Scenario: Marking a thread unread moves its last visit to just before its latest turn finished
    Given thread "t1" has a completed turn the user has not seen
    And a client records a visit to "t1"
    When a client marks "t1" unread
    Then thread "t1" was last visited just before its latest turn finished
    And a thread-marked-unread event is recorded

  @mc
  Scenario: Visits and mark-unread do not bump the thread's activity time
    Given thread "t1" was last updated at 09:00
    When a client records a visit to "t1" at 10:00
    Then the last activity of thread "t1" is still 09:00

  @mc
  Scenario Outline: Changing a thread's modes applies to its next turn
    Given thread "t1" exists in "demo"
    When a client sets the <mode> of "t1" to "<value>"
    Then thread "t1" has <mode> "<value>"
    And the next turn of "t1" starts with <mode> "<value>"

    Examples:
      | mode             | value             |
      | runtime mode     | approval-required |
      | runtime mode     | auto-accept-edits |
      | runtime mode     | full-access       |
      | interaction mode | plan              |
      | interaction mode | default           |

  @mc
  Scenario: A parent run records a thread it created
    Given a running turn in thread "parent" created thread "child"
    When the creation is recorded on the parent
    Then the parent's timeline links to "child" and the run that created it

  @mc
  Scenario Outline: A deleted thread refuses further changes
    Given thread "t1" was deleted
    When a client tries to <change> "t1"
    Then the command fails with "Thread t1 is deleted."

    Examples:
      | change                       |
      | record a visit to            |
      | rename                       |
      | archive                      |
      | pin                          |
      | snooze                       |
      | settle                       |
      | mark unread                  |
      | change the model of          |
      | link a pull request to       |

  @mc @priority-low
  Scenario: A thread that never finished a turn cannot be marked unread
    Given thread "t1" exists in "demo" and has no completed run
    When a client marks "t1" unread
    Then the command fails with "Thread t1 has no completed run to mark unread."

  @mc @priority-low
  Scenario: A visit with a time that is not a timestamp is refused
    Given thread "t1" exists in "demo"
    When a client records a visit to "t1" at "yesterday-ish"
    Then the command fails saying the visit time is not a valid timestamp
    And the read watermark of "t1" is unchanged

  @mc @priority-low
  Scenario: A metadata update meant for an empty thread fails once the thread has a message
    Given thread "t1" exists in "demo"
    And a client prepared a workspace change for "t1" while it was empty
    When a message reaches "t1" before the change is applied
    Then the change fails with "Thread t1 is no longer empty."
    And the branch and worktree of "t1" are unchanged

  @mc @priority-low
  Scenario: A metadata update meant for an empty thread fails once the thread has a run
    Given thread "t1" exists in "demo"
    And a client prepared a workspace change for "t1" while it was empty
    When a run the agent started reaches "t1" before the change is applied
    Then the change fails with "Thread t1 is no longer empty."
    And the branch and worktree of "t1" are unchanged

  @mc
  Scenario Outline: Recording a created thread checks where it came from
    Given a running turn in thread "parent" created thread "child"
    When the creation is recorded <how>
    Then the command fails saying <reason>

    Examples:
      | how                                                  | reason                                             |
      | on a node that is not the root of the creating run   | the parent node is not the root of that run        |
      | for a "child" that lives in another project          | the target thread belongs to another project       |
      | with a run that is not a run of "child"              | the target run does not belong to the thread       |

  # Upstream #14104: agent-only history pages by bounded activity rows so earlier turns load
  @mc
  Scenario: An agent-only transcript can be paged back to its start
    Given a thread of an app agent that has no user prompts and a long history
    When a client asks for earlier turns repeatedly
    Then each page is bounded and the full transcript is reached

  # Upstream #21187: an agent-only thread opens on its recent rows however much checkpoint data it has.
  @mc
  Scenario: An agent-only thread with large checkpoints opens on its recent rows
    Given a thread with no user messages whose checkpoints list many files
    When a client opens the thread
    Then its most recent rows are shown
    And earlier turns can still be loaded

  # Upstream #24442: concurrent intake could assign a user message a later run ordinal than an agent message sent after it.
  @mc
  Scenario: Concurrent messages on a thread keep their arrival order across lineage reads
    Given a user message arrives on a thread just before an agent message is dispatched on the same thread
    When both messages are accepted concurrently
    Then intake is serialized per thread before lineage lookup so the user message always keeps an earlier run ordinal
