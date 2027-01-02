# Sources:
#   https://github.com/pingdotgg/t3code/pull/37879
#   https://github.com/pingdotgg/t3code/pull/36606
#   https://github.com/pingdotgg/t3code/pull/36332
#   https://github.com/pingdotgg/t3code/pull/36343
#   https://github.com/pingdotgg/t3code/pull/29579
#   https://github.com/pingdotgg/t3code/pull/19533
#   https://github.com/pingdotgg/t3code/pull/18152
#   https://github.com/pingdotgg/t3code/pull/17161
#   https://github.com/pingdotgg/t3code/pull/29852
#   https://github.com/pingdotgg/t3code/pull/28361
#   https://github.com/pingdotgg/t3code/pull/29124
#   packages/contracts/src/checkpointDiff.ts (TurnCountRange, getTurnDiff, getFullThreadDiff)
#   packages/contracts/src/rpc.ts (orchestration.getTurnDiff, orchestration.getFullThreadDiff)
#   apps/server-ex/lib/hal_c2/checkpoint.ex (turn_diff, capture, start_ref)
#   apps/server-ex/lib/hal_c2/orchestration.ex (orchestration.getTurnDiff, orchestration.getFullThreadDiff)
#   apps/web/src/components/DiffPanel.tsx (Latest turn, Turn N)
#   apps/tui/src/components/ChatView.tsx (diff scopes)
#   apps/tui/src/components/DiffViewer.tsx
#   apps/tui/src/connection.ts (getTurnDiff, getFullThreadDiff)
#   apps/desktop-qt/src/native/ThreadDiff.cpp (turn picker, loading, retry)
#   apps/desktop-qt/src/native/DiffModel.cpp (collapsed large files, split view)
#   packages/qml/HalC2/Bricks/DiffPanel.qml
#   apps/desktop-qt/tests/native/features/PanelSteps.cpp
#   https://github.com/pingdotgg/t3code/pull/35075
#   https://github.com/pingdotgg/t3code/pull/36079

@priority-high
Feature: What each turn changed
  Every finished turn leaves a hidden checkpoint of the checkout, so the user can see what
  one turn changed or everything the thread has changed since it began.

  Background:
    Given a connected environment with the thread "Tax work" in the git project "shop"
    And the agent finished 3 turns in "Tax work" that each edited files

  @mc
  Scenario: Each finished turn leaves a checkpoint
    When the user lists the checkpoints of "Tax work"
    Then there is one checkpoint for each of the 3 turns
    And the user's branches and staging area are unchanged by them

  @mc @tui
  Scenario: Seeing what one turn changed
    When the user opens the diff of turn 2
    Then only the changes the agent made during turn 2 are shown

  @mc @tui
  Scenario: Seeing everything the thread changed
    When the user opens all changes of "Tax work"
    Then the changes of turns 1 to 3 are shown together against the checkout before turn 1

  @tui
  Scenario: The terminal client opens on all changes and steps through turns
    When the user opens the diff in the terminal client
    Then all changes are shown first
    And the user can step to each turn's own diff

  @mc
  Scenario: Whitespace-only changes are hidden unless asked for
    Given turn 3 only re-indented "src/cart.ts"
    When the user opens the diff of turn 3
    Then no changes are shown
    But asking to keep whitespace shows the re-indentation

  @mc @tui
  Scenario: A turn that changed nothing
    Given turn 2 only answered a question
    When the user opens the diff of turn 2
    Then the user is told there are no changes

  # Upstream #17161: one rebase listed 13,434 changed files. A file counts as the turn's
  # own when it had uncommitted edits at the turn's start or end, a commit made during the
  # turn touched it (rebased commits too), a conflict resolution touched it, or a commit
  # that left the branch did. When unsure, the file is kept.
  @mc
  Scenario: A turn's diff leaves out what git brought in
    Given during turn 2 the agent merged "main", which changed 40 files, and edited "README.md"
    When the user opens the diff of turn 2
    Then only "README.md" is shown
    And the turn's changed files list "README.md" alone, matching the diff
    But restoring turn 2's checkpoint still restores all 41 files

  @mc
  Scenario: A turn that only pulled has no changed files
    Given turn 2 only pulled new commits from the remote
    When the user opens the diff of turn 2
    Then the user is told there are no changes

  @mc
  Scenario: A rebased commit of the agent's own stays in its turn's diff
    Given during turn 2 the agent committed a change to "src/cart.ts" and then rebased it onto "main"
    When the user opens the diff of turn 2
    Then the change to "src/cart.ts" is shown
    And files only "main" changed are not

  # Upstream #28361: with git's diff.relative on, a project in a subfolder of its repository lost
  # the agent's committed files from the turn.
  # Upstream #29124: with log.showSignature on, the first file of each signed commit was read with
  # the signature line in front of it and dropped from the turn.
  @mc
  Scenario Outline: The agent's commits stay in its turn whatever the user's git config says
    Given the user's git config has <setting>
    And during turn 2 the agent committed a change to "src/cart.ts"
    When the user opens the diff of turn 2
    Then the change to "src/cart.ts" is shown
    And the turn's changed files list "src/cart.ts"

    Examples:
      | setting                                                                 |
      | diff.relative on and the project is a subfolder of its repository        |
      | log.showSignature on and the agent's commits are signed                  |

  @mc
  Scenario: A conflict the agent resolved is part of its turn
    Given during turn 2 the agent merged "main" and resolved a conflict in "src/tax.ts"
    When the user opens the diff of turn 2
    Then the resolution in "src/tax.ts" is shown

  @mc
  Scenario: A turn without a finished checkpoint
    Given turn 4 is still running
    When the user opens the diff of turn 4
    Then the user is told turn 4 has no checkpoint

  @tui
  Scenario: A diff that cannot be loaded says so
    Given the MC cannot read the checkpoints of "Tax work"
    When the user opens the diff in the terminal client
    Then the diff viewer reports an error instead of an empty diff

  @mc
  Scenario: Imported threads keep their diffs
    Given "Tax work" was imported with checkpoints made by the previous server
    When the user opens the diff of turn 2
    Then turn 2's changes are shown

  @desktop @mobile
  Scenario: Picking a turn's diff from the thread
    When the user opens the diff of the latest turn
    Then the changes of turn 3 are shown
    And the user can switch to any earlier turn or to all changes

  @desktop @mobile
  Scenario: The diff opens on all changes when the latest turn changed nothing
    Given turn 4 only answered a question after turns that changed files
    When the user opens the diff of the latest turn
    Then the diff shows all changes
    When the user picks the latest turn
    Then the user is told there are no changes

  @desktop @mobile
  Scenario: A turn's diff that cannot be loaded can be asked for again
    Given the MC cannot read the checkpoints of "Tax work"
    When the user opens the diff of the latest turn
    Then the user is told the diff could not be loaded
    When the MC can read the checkpoints again
    And the user asks for the diff again
    Then the changes of turn 3 are shown

  @desktop
  Scenario: A large file's changes start collapsed and can be expanded
    Given turn 3 changed 5000 lines of "src/rates.ts"
    When the user opens the diff of the latest turn
    Then "src/rates.ts" is listed collapsed
    When the user expands "src/rates.ts" in the diff
    Then the 5000 lines of "src/rates.ts" are shown
    When the user collapses "src/rates.ts" in the diff
    Then "src/rates.ts" is listed collapsed

  # Upstream #19533: switching to another side panel tab and back expanded every file again.
  @backlog @desktop @priority-low
  Scenario: Collapsed files stay collapsed across side panel tabs
    Given the user collapsed "src/cart.ts" in the diff of the latest turn
    When the user switches to another side panel tab and back to the diff
    Then "src/cart.ts" is still collapsed
    But after the app starts again the diff opens with its usual folding

  @desktop
  Scenario: Every file of a diff can be collapsed and expanded at once
    When the user opens the diff of the latest turn
    And the user collapses every file in the diff
    Then only the files' headers are shown
    When the user expands every file in the diff
    Then every file's lines are shown

  @desktop
  Scenario: A diff can be shown side by side or as one column
    Given turn 3 rewrote a line of "src/cart.ts"
    When the user opens the diff of the latest turn
    And the user shows the diff side by side
    Then the removed and added line of "src/cart.ts" are shown side by side
    When the user shows the diff as one column
    Then the removed and added line of "src/cart.ts" are shown one above the other

  # Upstream #18152: projects opened through a symlink into a repository's subfolder resolve the right repository.
  @mc
  Scenario: A project opened through a symlink uses the repository it points into
    Given the project folder is a symlink into the "web" folder of the repository "shop"
    And another repository sits next to the symlink
    When a turn finishes
    Then its checkpoint is taken in "shop"
    And the branch list shows the branches of "shop"

  # Upstream #29579: under diff.suppressBlankEmpty a turn's diff wrote blank context lines empty,
  # so the clients dropped them and numbered every later line of the hunk wrong.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A turn's diff keeps blank context lines when git is set to write them empty
    Given the user set git to suppress blank context lines in the project
    And turn 3 changed a line of "src/cart.ts" that follows a blank line
    When the user opens the diff of turn 3
    Then the blank line is shown as context and the changed line keeps its line number

  # Upstream #29852: under diff.submodule=log or diff a moved submodule pointer was listed in the
  # turn's files but had no entry in its diff.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A turn's diff shows a moved submodule when git is set to log submodule changes
    Given the user set git to show submodule changes as a log of their commits
    And turn 3 moved the submodule "vendor/ui" to another commit
    When the user opens the diff of turn 3
    Then "vendor/ui" has an entry showing its old and new commit

  # Upstream #35075: the Changes file tree split paths on both "/" and "\", turning a POSIX
  # filename containing a literal backslash into bogus nested folders.
  @desktop @priority-low
  Scenario: A POSIX file name containing a backslash stays one file in the Changes tree
    Given a checkpoint diff on POSIX touches a file whose name contains a literal backslash
    When the user views the Changes tree
    Then the file appears as a single file entry rather than splitting at the backslash into nested folders

  # Upstream #36606: changed root files with a leading space open in the diff panel.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A leading space in a changed file's name survives selection
    When the user opens the change to " leading.ts" at the repository root from a turn
    Then the diff reveals " leading.ts" including its leading space

  # Upstream #37879: a changed file whose name ends in a space was never shown when chosen from a turn.
  @shared @backlog @priority-low
  Scenario: A trailing space in a changed file's name survives selection
    When the user opens the change to "src/trailing.ts " from a turn
    Then the diff reveals "src/trailing.ts " including its trailing space

  # Upstream #36343: a turn diff follows a branch switch.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A turn diff follows a branch switch
    Given the previous turn added a file on branch A
    When the agent switches to branch B and edits a file there
    Then the diff compares the edit with B and omits the disappearance of A's file

  # Upstream #36332: fast-forwarding past upstream changes excludes them from the turn diff.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Fast-forwarding past upstream changes excludes them from the turn diff
    Given a turn fetches and fast-forwards to an upstream commit
    When the user opens the turn diff
    Then the upstream commit's files do not appear as agent edits

  # Upstream #36332: publishing a turn's own commit preserves its diff.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Publishing a turn's own commit preserves its diff
    Given the agent commits a new file and pushes it
    When the agent fetches a remote branch containing that commit in the same turn
    Then the turn diff still includes the new file

  # Upstream #36079: when a turn diff hit the 10 MB server patch limit, the UI showed the partial
  # diff without telling the user that changes had been cut off.
  @backlog @desktop @mobile
  Scenario: A turn diff cut off at the size limit tells the user changes are incomplete
    Given a turn produced changes whose patch exceeds the 10 MB diff size limit
    When the user opens that turn's diff
    Then the diff panel displays a notice stating that the diff was truncated and some changes are not shown
