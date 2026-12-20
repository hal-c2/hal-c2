# Sources:
#   https://github.com/pingdotgg/t3code/pull/26078
#   https://github.com/pingdotgg/t3code/pull/36909
#   https://github.com/pingdotgg/t3code/pull/36800
#   https://github.com/pingdotgg/t3code/pull/30428
#   https://github.com/pingdotgg/t3code/pull/29564
#   https://github.com/pingdotgg/t3code/pull/34199
#   https://github.com/pingdotgg/t3code/pull/24489
#   https://github.com/pingdotgg/t3code/pull/22160
#   https://github.com/pingdotgg/t3code/pull/24109
#   https://github.com/pingdotgg/t3code/pull/23900
#   https://github.com/pingdotgg/t3code/pull/20073
#   https://github.com/pingdotgg/t3code/pull/29643
#   apps/web/src/components/threadActionMenu.logic.ts (Archive thread, Delete)
#   apps/web/src/hooks/useThreadActions.ts (archiveThread and deleteThread: where the open thread's window goes)
#   apps/web/src/components/Sidebar.logic.ts (getFallbackThreadIdAfterDelete)
#   apps/web/src/components/Sidebar.tsx (confirm archive, confirm delete, orphaned worktree prompt, navigation after delete)
#   apps/tui/src/commands.ts (Archive thread, Unarchive thread, Delete thread)
#   apps/tui/src/components/ThreadOverlays.tsx (delete confirmation)
#   packages/contracts/src/orchestrationV2.ts (thread.archive, thread.unarchive, thread.delete, thread.archived, thread.unarchived, thread.deleted)
#   packages/contracts/src/rpc.ts (getArchivedShellSnapshot, subscribeArchivedShell)
#   apps/server-ex/lib/hal_c2/orchestration.ex (archive, unarchive, delete, getArchivedShellSnapshot)
#   apps/web/src/components/settings/SettingsPanels.tsx (ArchivedThreadsPanel: loading, empty, error, per-project groups)
#   apps/desktop-qt/src/native/ArchivedThreadsController.cpp (the desktop's Archive section)
#   apps/desktop-qt/src/native/SidebarController.cpp (park: where the window goes)
#   apps/desktop-qt/src/native/SidebarModel.cpp (fallbackAfterDelete)
#   https://github.com/pingdotgg/t3code/pull/29164
#   https://github.com/pingdotgg/t3code/pull/29832
#   https://github.com/pingdotgg/t3code/pull/30370
#   https://github.com/pingdotgg/t3code/pull/33953

Feature: Archiving and deleting threads
  Archiving hides a thread and can be undone. Deleting clears its history for good, and
  can take its worktree with it.

  Background:
    Given a connected environment with the idle thread "Old spike" in the project "shop"

  @tui
  Scenario: Archiving a thread
    When the user archives "Old spike"
    Then "Old spike" is no longer in the thread list
    And the status line reads "Archived."

  @tui
  Scenario: Unarchiving a thread
    Given "Old spike" is archived
    When the user unarchives "Old spike"
    Then "Old spike" is back in the thread list
    And the status line reads "Unarchived."

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Archiving and unarchiving from the desktop and phone
    When the user archives "Old spike"
    And the user restores "Old spike" from the archived threads
    Then "Old spike" is back in the thread list

  @tui
  Scenario: A thread with a running agent cannot be archived
    Given the agent is working in "Old spike"
    When the user opens the thread's menu
    Then archiving is unavailable

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: Archiving waits for the agent on the desktop and phone
    Given the agent is working in "Old spike"
    When the user opens the thread menu
    Then archiving is unavailable

  @mc
  Scenario: Archiving cancels runs that have not started
    Given "Old spike" has a queued turn
    When a client archives "Old spike"
    Then the queued turn is cancelled

  # Upstream #20073: archive cancels a run still preparing its workspace together with its
  # preparation, and reopening the thread does not let that work resume.
  @mc
  Scenario: Archiving cancels a run still preparing its workspace
    Given "Old spike" has a turn whose worktree is still being prepared
    When a client archives "Old spike"
    Then the turn and its preparation are cancelled
    And unarchiving "Old spike" does not start them again

  @mc
  Scenario: Archived threads are listed separately
    Given "Old spike" and "Older spike" are archived
    When a client asks for the archived threads
    Then both threads are returned with their project

  # Dropped with a reason in parity/rpc.feature: no client subscribes to the archived
  # shell; the archived list is fetched as a snapshot when the user opens it.
  @dropped @mc
  Scenario: Archived threads stream to clients that watch them
    Given a client is watching the archived threads
    When "Old spike" is archived
    Then the client sees "Old spike" appear in the archived threads

  @mc
  Scenario: The archived list is fetched fresh when a client opens it
    Given "Old spike" was archived after the client last looked
    When a client asks for the archived threads
    Then "Old spike" is in the answer

  @desktop @mobile @backlog-mobile
  Scenario: Archiving asks first when the user wants confirmation
    Given the user asked to confirm before archiving
    When the user archives "Old spike"
    Then the user is asked "Archive thread 'Old spike'?"

  @desktop @mobile @backlog-mobile
  Scenario: Archiving the open thread opens a new thread in its project
    Given the user is viewing "Old spike"
    And "Newer work" is the top remaining thread in "shop"
    When the user archives "Old spike"
    Then a draft thread opens in "shop"

  @desktop @mobile @backlog-mobile @priority-low
  Scenario: Archiving the open thread when the next thread cannot be opened
    Given the user is viewing "Old spike"
    And opening another thread fails
    When the user archives "Old spike"
    Then the user is told "Thread archived, but navigation failed"

  # Upstream #24109: an archive that finished after the user had moved on opened a draft over where they had gone.
  @backlog @desktop @mobile
  Scenario: Moving elsewhere before the archive finishes keeps the user there
    Given the user is viewing "Old spike"
    And the user archives "Old spike"
    When the user opens "Newer work" before the archive finishes
    Then "Newer work" stays open once "Old spike" is archived
    And the user can still undo the archive

  @tui
  Scenario: Deleting a thread asks for confirmation
    When the user deletes "Old spike"
    Then the user is warned that this can't be undone
    And "Old spike" is kept until the user confirms

  @tui
  Scenario: Confirming a delete
    Given the user was asked to confirm deleting "Old spike"
    When the user confirms
    Then "Old spike" is deleted

  @tui
  Scenario: Cancelling a delete
    Given the user was asked to confirm deleting "Old spike"
    When the user cancels
    Then "Old spike" is still in the thread list

  @desktop @mobile @backlog-mobile
  Scenario: Deleting from the desktop and phone asks when the user wants confirmation
    Given the user asked to confirm before deleting
    When the user deletes "Old spike"
    Then the user is warned that deleting clears the conversation history

  @mc
  Scenario: A deleted thread is gone for every client
    When a client deletes "Old spike"
    Then no client lists "Old spike"
    And its history can no longer be read

  @mc
  Scenario: Deleting a thread with a running agent stops the agent first
    Given the agent is working in "Old spike"
    When the user deletes "Old spike"
    Then the agent session is stopped
    And "Old spike" is deleted

  @desktop @mobile @backlog-mobile
  Scenario: Deleting the last thread in a worktree offers to remove the worktree
    Given "Old spike" is the only thread using its worktree
    When the user deletes "Old spike"
    Then the user is asked whether to delete the worktree too

  # Upstream #24489: a second thread recorded the same worktree with a trailing slash and the prompt called it unshared.
  @backlog @desktop @priority-high
  Scenario: A worktree another thread names with a different spelling is not offered for removal
    Given "Old spike" works in "/repo/wt"
    And another thread works in the same worktree recorded as "/repo/wt/"
    When the user deletes "Old spike"
    Then the user is not offered to delete the worktree

  @desktop @mobile @backlog-mobile
  Scenario: The worktree is removed without asking when the user chose automatic cleanup
    Given "Old spike" is the only thread using its worktree
    And the user chose to always remove orphaned worktrees
    When the user deletes "Old spike"
    Then the thread and its worktree are deleted without a question

  # Upstream #23900: the worktree was counted as the subagent's and left behind.
  @backlog @mc
  Scenario: Deleting a thread whose subagents shared its worktree removes the worktree
    Given "Old spike" and the subagents it started are the only threads using its worktree
    And the user chose to always remove orphaned worktrees
    When the user deletes "Old spike"
    Then the worktree is removed once its subagents are no longer working

  @desktop @mobile @backlog-mobile
  Scenario: A worktree that cannot be removed is reported
    Given the worktree of "Old spike" cannot be removed
    When the user deletes "Old spike" and its worktree
    Then "Old spike" is deleted
    And the user is told "Failed to delete worktree"

  @backlog @desktop @mobile @priority-low
  Scenario: A worktree removed whose Git status cannot be refreshed is reported
    Given the worktree of "Old spike" is removed but the project's Git status cannot be read afterwards
    When the user deletes "Old spike" and its worktree
    Then "Old spike" is deleted
    And the user is told "Worktree deleted, but Git status refresh failed"

  @backlog @desktop @mobile @priority-low
  Scenario: Deleting the open thread when the next thread cannot be opened
    Given the user is viewing "Old spike"
    And the next thread cannot be opened
    When the user deletes "Old spike"
    Then "Old spike" is deleted
    And the user is told "Thread deleted, but navigation failed"

  @desktop @mobile @backlog-mobile
  Scenario: Deleting the open thread opens the next thread in the project
    Given the user is viewing "Old spike"
    And "Newer work" is the top remaining thread in "shop"
    When the user deletes "Old spike"
    Then "Newer work" opens

  # Upstream #29643: the thread opened after a delete could be one parked on the snoozed or settled shelf.
  @backlog @desktop @mobile
  Scenario Outline: Deleting the open thread skips a <parked> thread
    Given the user is viewing "Old spike"
    And "Newer work" is the next thread in "shop" but is <parked>
    And "Older work" is the next thread in "shop" that is neither snoozed nor settled
    When the user deletes "Old spike"
    Then "Older work" opens

    Examples:
      | parked  |
      | snoozed |
      | settled |

  @desktop @mobile @backlog-mobile
  Scenario: Deleting the open thread opens the latest thread left in its project
    Given "Newer work" is the top remaining thread in "shop"
    And "Oldest" is an older thread in "shop"
    And the user is viewing "Newer work"
    When the user deletes "Newer work"
    Then "Old spike" opens

  @desktop @mobile @backlog-mobile
  Scenario: Deleting the open thread, the last in its project, lands on a new thread
    Given the user is viewing "Old spike"
    When the user deletes "Old spike"
    Then a draft thread opens in "shop"

  @desktop
  Scenario: Deleting several threads at once
    Given the user has selected three threads
    When the user deletes the selection
    Then the user is asked "Delete 3 threads?"
    And all three threads are deleted after confirming

  @desktop @tui @backlog-desktop
  Scenario: Deleting is not possible while the environment is offline
    Given the environment is unreachable
    When the user deletes "Old spike"
    Then "Old spike" is kept
    And the user is told the delete failed

  @desktop
  Scenario Outline: The archived threads list says where it stands
    Given <situation>
    When the user opens the archived threads
    Then the user sees "<title>"

    Examples:
      | situation                                | title                           |
      | the environments are still being checked | Loading archived threads        |
      | no thread has been archived              | No archived threads             |
      | the archived threads cannot be loaded    | Could not load archived threads |

  @desktop
  Scenario: Archived threads are grouped by project
    Given "Old spike" in "shop" and "Try vite" in "docs" are archived
    When the user opens the archived threads
    Then "Old spike" is listed under "shop" and "Try vite" under "docs"

  @desktop
  Scenario: The archived threads page does not ask to reconnect a connected environment
    Given "Old spike" is archived
    When the user opens the archived threads
    Then the archived threads page shows no reconnect notice

  @desktop
  Scenario: Deleting an archived thread takes it out of the archive
    Given "Old spike" is archived
    When the user deletes "Old spike" from the archived threads
    Then "Old spike" is no longer in the archived threads

  # Upstream #22160: Settings → Archive offers Delete beside Unarchive on each row, with the same
  # confirmation as the thread menu, which now names the thread.
  @backlog @desktop @priority-low
  Scenario: An archived thread's row offers Delete beside Unarchive, asking first by name
    Given "Old spike" is archived
    When the user chooses Delete on the row of "Old spike" in the archived threads
    Then the confirmation names "Old spike"
    And while the delete is under way the row takes no other action

  @desktop @mobile @backlog-mobile @priority-high
  Scenario: An unarchived thread leaves the archived threads at once
    Given "Old spike" is archived
    When the user restores "Old spike" before the environment lists the archived threads again
    Then "Old spike" is not listed in the archived threads

  @desktop
  Scenario: Archived threads for one project show only that project's threads
    Given "Old spike" in "shop" and "Try vite" in "docs" are archived
    When the user opens the archived threads from the settings of "shop"
    Then only "Old spike" is listed

  @desktop
  Scenario Outline: An archived thread action that fails says why
    Given "Old spike" is archived
    When the user tries to <action> "Old spike" and the environment refuses
    Then the user is told "<message>" and why
    And "Old spike" stays in the archived threads

    Examples:
      | action    | message                    |
      | unarchive | Failed to unarchive thread |
      | delete    | Failed to delete thread    |


  # Upstream #29164: deleting an archived thread left its draft, staged uploads and terminal state behind.
  @backlog @shared
  Scenario: Deleting an archived thread clears what it left in the composer and terminal
    Given "Old spike" has unsent text, a staged attachment and an open terminal
    And "Old spike" is archived
    When the user deletes "Old spike" from the archived threads
    Then its draft and its terminal state are cleared
    And its staged attachment is released

  # Upstream #29832: deleting a thread left its side chats' drafts and uploads behind.
  @backlog @shared
  Scenario: Deleting a thread clears its side chats' drafts
    Given "Old spike" has a side chat with unsent text and a staged attachment
    When the user deletes "Old spike"
    Then the side chat's draft is cleared
    And its staged attachment is released

  # Upstream #30370: the thread opened after deleting the open one could be a side chat or a subagent.
  @backlog @shared
  Scenario: Deleting the open thread opens another of the project's sidebar threads
    Given the user is viewing "Old spike"
    And the newest other threads in "shop" are a side chat and a subagent run, then "Cart totals"
    When the user deletes "Old spike"
    Then "Cart totals" opens
  # Upstream #34199: deleting threads skipped provider sessions that had failed, though such a
  # session can still hold a running provider and its MCP credentials.
  @backlog @mc
  Scenario: Deleting a thread whose provider session failed lets go of the session
    Given thread "t1" has a provider session that failed but still holds a running provider
    When the project of "t1" is removed and its threads are deleted
    Then the session of "t1" is let go and its MCP credentials no longer work

  # Upstream #26078: archive refuses a thread with running delegated tasks.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui @priority-high
  Scenario: Archiving waits for delegated work
    Given an idle thread has a running task delegated through the MC
    When the user tries to archive the thread
    Then the MC refuses and leaves the thread available to receive the result

  # Upstream #36800: deleting a thread with side chats offers to delete its worktree.
  @backlog @shared @priority-high
  Scenario: Side chats being deleted do not prevent offering worktree removal
    Given only a thread and its side chats occupy a worktree
    When the user deletes the parent thread
    Then the user can choose whether to remove the worktree

  # Upstream #36909: refresh open archive when threads are archived elsewhere.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui
  Scenario: An open archive follows changes from another device
    Given the user is viewing archived threads
    When another device archives a thread
    Then the thread appears in the open archive without reopening it

  # Upstream #36909: refresh open archive when threads are archived elsewhere.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui
  Scenario: Deleting an archived thread elsewhere removes it from the open archive
    Given the user is viewing archived threads
    When another device deletes one of those threads
    Then it disappears from the open archive

  # Upstream #33953: if the user switched to another thread while a delete was in flight, finishing the delete jumped away to a fallback thread or Home.
  @backlog @desktop
  Scenario: Opening another thread while a deletion is in flight keeps the newly opened thread open
    Given the user deletes the currently open thread and the deletion request is still in flight
    When the user opens a different thread before the deletion completes
    And the deletion finishes
    Then the newly opened thread stays open instead of jumping to another fallback thread or Home

  # Upstream #30428: opening a project from search or falling back after deleting the open thread
  # could land on a task delegated from a linked environment instead of a normal user thread.
  @backlog @shared
  Scenario: Opening a project or deleting the open thread skips tasks delegated from another environment
    Given a project has both ordinary user threads and a thread delegated from a linked environment
    When the user opens the project from the command palette or deletes the currently open thread
    Then the client selects the latest ordinary thread in that project and skips the delegated task thread

  # Upstream #29564: deleting a thread on mobile left its persisted unsent composer draft and
  # file-backed attachments behind in local storage.
  @backlog @mobile
  Scenario: Deleting a thread on mobile clears its unsent composer draft
    Given the user typed an unsent draft with an attachment in a thread on mobile
    When the user deletes that thread and the server accepts the deletion
    Then the thread's unsent draft is cleared and unused attachment files are cleaned up
    And if deletion fails or is denied, the unsent draft is kept
