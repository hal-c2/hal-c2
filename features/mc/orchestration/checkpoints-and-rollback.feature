# Sources:
#   https://github.com/pingdotgg/t3code/pull/39702
#   https://github.com/pingdotgg/t3code/pull/31874
#   https://github.com/pingdotgg/t3code/pull/38862
#   https://github.com/pingdotgg/t3code/pull/29196
#   https://github.com/pingdotgg/t3code/pull/37482
#   https://github.com/pingdotgg/t3code/pull/23671
#   https://github.com/pingdotgg/t3code/pull/36687
#   https://github.com/pingdotgg/t3code/pull/23715
#   https://github.com/pingdotgg/t3code/pull/36308
#   https://github.com/pingdotgg/t3code/pull/24140
#   https://github.com/pingdotgg/t3code/pull/30829
#   https://github.com/pingdotgg/t3code/pull/28431
#   https://github.com/pingdotgg/t3code/pull/23624
#   https://github.com/pingdotgg/t3code/pull/18395
#   https://github.com/pingdotgg/t3code/pull/30830
#   https://github.com/pingdotgg/t3code/pull/32252
#   https://github.com/pingdotgg/t3code/pull/14892
#   https://github.com/pingdotgg/t3code/pull/13538
#   https://github.com/pingdotgg/t3code/pull/17150
#   https://github.com/pingdotgg/t3code/pull/11340
#   https://github.com/pingdotgg/t3code/pull/14411
#   https://github.com/pingdotgg/t3code/pull/17074
#   https://github.com/pingdotgg/t3code/pull/20195
#   https://github.com/pingdotgg/t3code/pull/17079
#   https://github.com/pingdotgg/t3code/pull/14874
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/13481 (Codex 0.156 rollback through thread/revert only)
#   https://github.com/pingdotgg/t3code/pull/29795
#   https://github.com/pingdotgg/t3code/pull/28647
#   https://github.com/pingdotgg/t3code/pull/29826
#   https://github.com/pingdotgg/t3code/pull/32374
#   packages/contracts/src/orchestrationV2.ts (checkpoint.captured, checkpoint-scope.created,
#     checkpoint.rollback, checkpoint.rollback-requested, run.updated, provider-thread.updated)
#   packages/contracts/src/rpc.ts (orchestration.getTurnDiff, orchestration.getFullThreadDiff)
#   apps/server-ex/lib/hal_c2/checkpoint.ex
#   apps/server-ex/lib/hal_c2/checkpoint/left_out.ex (https://github.com/hal-c2/hal-c2/issues/623)
#   apps/server-ex/lib/hal_c2/orchestration/rollback.ex
#   apps/server/src/checkpointing/ (checkpoint reactor, rollback)
#   apps/server/src/checkpointing/CheckpointStore.ts, CheckpointDiffQuery.ts (file summaries,
#     path prefixes, which turns count)
#   apps/server/src/vcs/GitVcsDriver.ts (checkpoint capture and restore corners)
#   apps/server/src/orchestration-v2/CheckpointCaptureService.ts, CheckpointRollbackService.ts,
#     CheckpointRestoreSafety.ts (repeated captures, shared workspaces, provider changes)
#   apps/server/src/orchestration-v2/Adapters/CodexAdapterV2.ts (which turns a rewind drops)
#   docs/user/ (diffs and rewinding a thread)
#   https://github.com/pingdotgg/t3code/pull/18379
#   https://github.com/pingdotgg/t3code/pull/28957
#   https://github.com/pingdotgg/t3code/pull/34849
#   https://github.com/pingdotgg/t3code/pull/35194
#   https://github.com/pingdotgg/t3code/pull/35291
Feature: Checkpoints, diffs and rewinding
  Each finished run captures its workspace as a hidden git commit, so every turn
  can be diffed and the thread can be rewound to any of them. Captures never touch
  the user's staging area.

  Background:
    Given an MC with a project "demo" rooted at a git repository
    And thread "t1" exists in "demo" in its own worktree

  @mc
  Scenario: A finished run captures a checkpoint under a hidden ref
    When a run of "t1" completes after changing "src/a.ts"
    Then a ready checkpoint for that run exists under a hidden checkpoint ref
    And the checkpoint lists "src/a.ts" with its added and removed line counts

  @mc
  Scenario: Capturing a checkpoint leaves the user's staging area alone
    Given the user has staged "README.md" in the worktree
    When a run of "t1" completes
    Then "README.md" is still the only staged change

  @mc
  Scenario: A thread whose workspace is not a git repository gets missing checkpoints
    Given thread "t2" works in a folder that is not a git repository
    When a run of "t2" completes
    Then the run's checkpoint is missing

  @mc
  Scenario: A capture that fails marks the checkpoint as an error
    Given capturing the workspace of "t1" fails
    When a run of "t1" completes
    Then the run's checkpoint has status error

  # Upstream #20195: a saved checkpoint is not captured again when the status refresh after it fails.
  @mc
  Scenario: A status refresh that fails after a saved checkpoint does not hold the next turn
    Given a run's checkpoint has been saved
    When reading the project's status afterwards times out
    Then the checkpoint stays saved and is not captured again
    And the user's next message starts its turn at once

  # Upstream #28431: forge commands (Forgejo, GitLab, Azure DevOps, GitCafe) shared git's slots,
  # so a slow forge held checkpoints back, and finishing a turn waited on a pull request lookup.
  @mc @priority-high
  Scenario: A slow forge does not hold up checkpoints or the next turn
    Given the project's Forgejo answers each pull request lookup after six seconds
    And twelve pull request lookups are waiting on it
    When a run of "t1" completes and the user sends the next message
    Then the run's checkpoint is captured without waiting on the forge
    And the next turn starts without waiting on the pull request status of "t1"

  @mc
  Scenario: A failed baseline does not stop the run
    Given capturing the baseline of "t1" fails
    When the user sends "Hi" to "t1"
    Then the turn starts anyway

  @mc
  Scenario: Checkpoint refs survive an unclean shutdown
    Given a run of "t1" completed and captured a checkpoint
    When the host loses power right after the capture
    Then the checkpoint ref is readable after the MC restarts

  # Upstream #14411: a checkpoint whose full flush is refused retries that git command with a plain flush.
  @mc @priority-low
  Scenario: A checkpoint is captured on a filesystem that refuses a full flush
    Given the worktree of "t1" is on a macOS network mount that refuses Git's full flush
    When a run of "t1" completes
    Then the checkpoint is captured with a plain flush instead
    And a capture that fails for another reason is still marked as an error

  # Upstream #32252: Git following the system language printed its lock failures in that
  # language, so a held lock was neither retried nor explained. A capture stages into an
  # index of its own, so the lock it can meet is on the checkpoint's ref.
  @mc
  Scenario: A held git lock is retried whatever language the system speaks
    Given the MC runs without a language set and Git would answer in Chinese
    And another git process briefly holds a lock the checkpoint capture of "t1" needs
    When a run of "t1" completes
    Then the checkpoint capture is retried once the lock is free and is captured
    And git hooks the capture runs still see the user's own locale

  # Upstream #30830: a message sent after Stop started the next run before the stopped
  # run's late capture, which then recorded its baselines under the next run.
  @mc
  Scenario: A stopped run's late capture is recorded under the stopped run
    Given the user stopped a run of "t1"
    And the user sent "Next" before the stopped run's checkpoint was captured
    When the stopped run's checkpoint is captured
    Then its baselines name the stopped run and the time it was asked for
    And the run "Next" started keeps its own baselines

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: sparse checkout)
  # Likely already implemented: apps/server-ex/lib/hal_c2/checkpoint.ex
  @mc
  Scenario: A sparse checkout is captured without counting the folders it leaves out as deleted
    Given the worktree of "t1" is a sparse checkout that leaves out the folder "docs"
    When a run of "t1" completes
    Then the checkpoint still holds "docs"
    And the turn's diff does not list the files of "docs" as removed

  # Upstream #23624: one tracked entry marked skip-worktree or assume-unchanged made capture rebuild
  # the index from scratch and rehash every file, so large worktrees timed out.
  @mc @priority-high
  Scenario Outline: A worktree with a <flag> entry is captured without rehashing every file
    Given the worktree of "t1" has 25,000 tracked files, one of them marked <flag>
    And the user edited that file without changing its size
    When a run of "t1" completes
    Then the checkpoint is captured in about the time of a worktree with no such entry
    And the checkpoint holds the edited content of that file

    Examples:
      | flag             |
      | skip-worktree    |
      | assume-unchanged |

  # Upstream #37482: 2 GB of untracked files that had not changed added seconds to every turn.
  @backlog @mc
  Scenario: Untracked files that have not changed are not read again for the next checkpoint
    Given the worktree of "t1" holds 2,000 untracked files of 1 MB and a run of "t1" has been checkpointed
    When another run of "t1" completes after changing only "a.txt"
    Then the untracked files are in the checkpoint without having been read again
    But an untracked file changed since, or one whose Git filter changed, is read again

  # Upstream #13538: checkpoint capture and restore failed past Windows' 260-character path limit;
  # they now turn on git's long paths for themselves.
  @mc @priority-low
  Scenario: A Windows workspace with very long paths is checkpointed and restored
    Given the MC runs on Windows and git's long paths setting is off
    And the worktree of "t1" holds a file whose path is longer than 260 characters
    When a run of "t1" completes
    Then the checkpoint holds that file
    And rewinding "t1" to that checkpoint restores it

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: CHECKPOINT_RECOVERY_MAX_CANDIDATES, CHECKPOINT_RECOVERY_TIMEOUT)
  @mc
  Scenario: A repository inside the workspace that has no commit yet does not fail the capture
    Given the worktree of "t1" holds a folder "vendor/lib" that is its own repository with no commits
    When a run of "t1" completes
    Then the checkpoint is captured without "vendor/lib"

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: recovery limits)
  @mc
  Scenario Outline: A capture that would take too much work to recover from fails instead
    Given the worktree of "t1" holds <situation>
    When a run of "t1" completes
    Then the checkpoint is marked as an error

    Examples:
      | situation                                                                    |
      | more than 64 untracked folders that need checking for their own repositories |
      | untracked folders that take longer than 5 seconds to check                   |

  # Upstream #38862: one file the server could not read left every turn without a checkpoint.
  @mc @backlog @priority-high
  Scenario: A workspace with files the MC cannot read is still checkpointed
    Given the worktree of "t1" has a changed "locked.txt" and a new "secret.txt" that the MC may not read
    When a run of "t1" completes
    Then the run's checkpoint is ready with the turn's other changes
    And it holds "locked.txt" as last committed and leaves out "secret.txt"

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (legacyCheckpointRef, deleteCheckpointRefs)
  # Likely already implemented: apps/server-ex/lib/hal_c2/checkpoint.ex
  @mc
  Scenario: Checkpoints made before the hidden namespace was renamed are still used
    Given a checkpoint of "t1" exists only under the old hidden namespace
    When the user views that turn's diff or rewinds to it
    Then the old checkpoint is used
    When the thread's checkpoints are deleted
    Then the old checkpoint is deleted along with the new ones

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: commit identity)
  # Likely already implemented: apps/server-ex/lib/hal_c2/checkpoint.ex
  @mc
  Scenario: A checkpoint is committed under HAL-C2's own identity
    Given the user has no git name or email configured
    When a run of "t1" completes
    Then the checkpoint is captured

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: racy index timestamps)
  @mc
  Scenario: A file edited again within the same second of an earlier capture is captured as edited
    Given a checkpoint of "t1" was captured a moment ago
    And "src/a.ts" was edited again within the same second without its size or modification time changing
    When a run of "t1" completes
    Then the checkpoint holds the new content of "src/a.ts"

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: user index fallback)
  @mc
  Scenario Outline: A damaged git index does not stop a checkpoint and is left as it was
    Given the index of the worktree of "t1" is <state>
    When a run of "t1" completes
    Then the checkpoint holds the files as they are on disk
    And the index is still <state>

    Examples:
      | state                  |
      | missing                |
      | not a valid index file |

  # Upstream #17074: capturing a checkpoint leaves the repository's split index alone.
  @mc @priority-high
  Scenario: A checkpoint leaves a split index the repository still uses
    Given a repository that keeps its git index split, with shared index files that expire
    When a checkpoint is captured
    Then the shared index the repository uses is still there
    And git commands in the repository keep working

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: filter runs, temp index cleanup)
  @mc
  Scenario: Capturing a checkpoint leaves no work files behind and skips filters for unchanged files
    Given the worktree of "t1" has a content filter configured and one file changed since the last commit
    When a run of "t1" completes
    Then the filter ran only for the changed file
    And the repository's metadata folder holds no leftover checkpoint files

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (captureCheckpoint: non-cone sparse checkout)
  @mc
  Scenario: A checkpoint that would record false deletions fails instead
    Given the worktree of "t1" is a sparse checkout that is not folder-based
    And the checkpoint cannot reuse the worktree's index
    When a run of "t1" completes
    Then the run's checkpoint has status error
    And the error says the checkpoint index cannot be rebuilt for a non-cone sparse checkout

  # Legacy: apps/server/src/vcs/GitVcsDriver.ts (restoreCheckpoint: empty workspace)
  # Likely already implemented: apps/server-ex/lib/hal_c2/checkpoint.ex
  @mc
  Scenario: Restoring a checkpoint with no files leaves the workspace folder in place
    Given the checkpoint of run 1 holds no files
    When the user rewinds "t1" to before run 2
    Then the workspace folder still exists and is empty

  # Upstream #14874: on Windows, cleaning an emptied subfolder removes the folder itself and
  # still succeeds, so the restore reported success with the project's folder gone.
  @mc
  Scenario: Restoring an empty checkpoint keeps a project folder that sits inside a repository
    Given "demo" is rooted at the folder "packages/app" inside a git repository
    And the checkpoint of run 1 holds no files
    When the user rewinds "t1" to before run 2
    Then the rewind succeeds
    And the folder "packages/app" still exists and is empty

  @mc
  Scenario: The diff of one turn
    Given runs 1 and 2 of "t1" completed with checkpoints
    When a client asks for the diff from turn 1 to turn 2 of "t1"
    Then the patch shows what run 2 changed

  @mc
  Scenario: The full thread diff starts before the first run
    Given runs 1 and 2 of "t1" completed with checkpoints
    When a client asks for the full diff of "t1" through turn 2
    Then the patch shows everything runs 1 and 2 changed

  @mc
  Scenario: A diff between the same turn is empty
    When a client asks for the diff from turn 2 to turn 2 of "t1"
    Then the patch is empty

  @mc
  Scenario: Diffs ignore whitespace unless asked not to
    Given run 1 of "t1" only re-indented a file
    When a client asks for the diff of turn 1
    Then the patch is empty
    And asking again without ignoring whitespace shows the re-indentation

  @mc
  Scenario: A turn without a ready checkpoint of a completed run cannot be diffed
    Given run 3 of "t1" failed
    When a client asks for the diff from turn 2 to turn 3 of "t1"
    Then it fails with "turn 3 has no checkpoint"

  # Upstream #17150: the turn after a stopped turn could not be diffed because the stopped turn's
  # checkpoint was not taken as its start; the ready checkpoint just before the turn's
  # run is used. A stopped run is no turn of its own (turn counts name the completed
  # runs), so run 3 is turn 2.
  @mc
  Scenario: The turn after a stopped turn can be diffed
    Given run 2 of "t1" was stopped and run 3 of "t1" completed
    When a client asks for the diff of turn 2 of "t1"
    Then the patch shows only what run 3 changed

  # Review of #2514: a run whose provider turn failed is no turn either, and what it
  # wrote before failing is its own, not the next turn's.
  @mc
  Scenario: The turn after a failed run shows only its own changes
    Given run 2 of "t1" failed after writing a file and run 3 of "t1" completed
    When a client asks for the diff of turn 2 of "t1"
    Then the patch shows only what run 3 changed
    And the failed run keeps what it wrote in a checkpoint of its own

  # Upstream #39702: git before 2.36, such as Ubuntu 22.04's, refused the option used to read what a
  # commit changed.
  @backlog @mc
  Scenario: A turn that commits is checkpointed with its own files on an older git
    Given the MC's machine has git 2.34
    When a run of "t1" merges an older commit from upstream and commits "new.ts"
    Then the run's checkpoint is captured without an error
    And it lists "new.ts" and not the files the merge brought in cleanly
    But a file whose merge conflict the run resolved is listed

  # Upstream #18395: the 10 MB diff cap counts every batch of a turn together
  @mc
  Scenario: Very large diffs are capped
    Given run 1 of "t1" produced a diff larger than 10 MB
    When a client asks for the diff of turn 1
    Then the request fails instead of sending the whole patch

  @mc
  Scenario: A fork's full diff starts from its source's first checkpoint
    Given thread "f1" is a fork of "t1" after run 2
    When a client asks for the full diff of "f1" through turn 2
    Then the patch starts from the workspace before the first run of "t1"

  @mc
  Scenario: Turns that were rewound do not count in diff turn numbers
    Given runs 1, 2 and 3 of "t1" completed and the thread was rewound to run 1
    And a new run of "t1" completed afterwards
    When a client asks for the diff of turn 2 of "t1"
    Then the patch shows what the new run changed

  @mc
  Scenario: A patch keeps its path prefixes whatever the repository's diff settings
    Given the repository of "demo" is configured to show diffs without path prefixes
    When a client asks for the diff of turn 1 of "t1"
    Then every file in the patch is still named with its "a/" and "b/" prefixes

  @mc
  Scenario Outline: A checkpoint's file list counts each kind of change
    When a run of "t1" completes after <change>
    Then the checkpoint lists <listed>

    Examples:
      | change                                                     | listed                                   |
      | renaming "old.ts" to "new.ts"                              | "new.ts" and not "old.ts"                |
      | adding an image                                            | the image with no added or removed lines |
      | adding an empty file                                       | the file with no added or removed lines  |
      | editing a file whose name has spaces and non-Latin letters | the file under its exact name            |
      | editing "b.ts" and then "a.ts"                             | "a.ts" before "b.ts"                     |

  @mc
  Scenario: A checkpoint lists its files even when its patch is very large
    When a run of "t1" completes after writing a file of tens of megabytes
    Then the checkpoint still lists that file with its line counts

  @mc
  Scenario: A checkpoint whose file list cannot be worked out is still ready
    Given listing the files a run of "t1" changed fails
    When the run completes
    Then a ready checkpoint for that run exists with no files listed

  @mc
  Scenario: A workspace folder inside a repository is checkpointed
    Given thread "t3" works in a subfolder of a repository, with no git folder of its own
    When a run of "t3" completes after changing a file
    Then a ready checkpoint for that run exists

  # Upstream #14892: a project folder its repository ignores gets missing checkpoints instead of errors
  @mc
  Scenario: A workspace folder its repository ignores gets missing checkpoints
    Given thread "t3" works in a subfolder that its repository ignores, with no tracked files
    When a run of "t3" completes
    Then the run's checkpoint is missing, not an error

  # Upstream #14892: tracked files in an ignored folder are still captured
  @mc
  Scenario: Tracked files in an ignored workspace folder are still checkpointed
    Given thread "t3" works in an ignored subfolder that holds tracked files
    When a run of "t3" completes after changing a tracked file
    Then a ready checkpoint holds that change
    And new files the repository ignores are left out

  @mc
  Scenario: A capture asked for twice leaves the first checkpoint in place
    Given a run of "t1" completed with a checkpoint
    When the capture for that run is asked for again after a restart
    Then the run keeps the checkpoint it had
    And no second checkpoint item is added to the run

  @mc
  Scenario: A placeholder never replaces a checkpoint that was really captured
    Given a run of "t1" completed with a captured checkpoint
    When the provider's own diff for that run arrives as a placeholder because no checkpoint was found
    Then the run keeps the checkpoint it had
    And the command fails saying the turn already has a captured checkpoint

  @mc
  Scenario: Rewinding a thread to a checkpoint
    Given runs 1, 2 and 3 of "t1" completed with checkpoints
    When the user rewinds "t1" to the checkpoint of run 1
    Then runs 2 and 3 are rolled back and their root nodes too
    And the checkpoints of runs 2 and 3 are stale and their refs are deleted
    And the provider conversation continues from run 1
    And the worktree matches the checkpoint of run 1

  @mc
  Scenario: Rewinding hides the rolled-back turns from the timeline
    Given "t1" was rewound past runs 2 and 3
    When a client reads the timeline of "t1"
    Then the items of runs 2 and 3 are not shown

  @mc
  Scenario: Rewinding to before the first run
    Given run 1 of "t1" completed
    When the user rewinds "t1" to the baseline checkpoint
    Then run 1 is rolled back
    And the worktree matches the workspace before run 1

  @mc
  Scenario: Rewinding the conversation without restoring files
    Given runs 1 and 2 of "t1" completed with checkpoints
    When the user rewinds "t1" to run 1 without restoring files
    Then run 2 is rolled back
    And the worktree is unchanged

  @mc
  Scenario: Restoring files removes files the checkpoint lacks but keeps ignored files
    Given run 2 of "t1" created "new.txt" and the ignored "build/out.js"
    When the user rewinds "t1" to run 1
    # "the file" keeps this step apart from the theme editor's `"<name>" is gone`.
    Then the file "new.txt" is gone
    And "build/out.js" is still there
    And nothing is left staged

  # hal-c2#623: a build cache or a large data file nobody ignored went into git with every turn.
  @mc
  Scenario: A checkpoint leaves out build caches and very large untracked files
    Given the worktree of "t1" holds the build cache "target", the untracked file "model.bin" over 50 MB and the tracked file "assets.bin" over 50 MB
    When a run of "t1" completes after changing "a.txt"
    Then the checkpoint holds "a.txt" and "assets.bin" and nothing of "target" or "model.bin"
    And the checkpoint says it left out the build cache "target" and the large file "model.bin"

  @mc
  Scenario: Restoring files keeps the build caches and very large files checkpoints leave out
    Given run 1 of "t1" completed beside the build cache "target" and the untracked file "model.bin" over 50 MB
    And run 2 of "t1" created "new.txt", rebuilt "target" and left "later.bin" over 50 MB and the build cache "dist"
    When the user rewinds "t1" to run 1
    Then the file "new.txt" is gone
    And "target", "dist", "model.bin" and "later.bin" are as they were before the rewind
    And the thread names them as not kept in the checkpoint

  # Upstream #28647: in a repository with no commits yet, a restore left every file from the
  # checkpoint staged, so a plain commit took files the user never added.
  @mc @priority-high
  Scenario: Restoring files in a repository with no commits leaves nothing staged
    Given the worktree of "t1" is a repository with no commits yet and the untracked file "file.txt"
    And run 2 of "t1" changed "file.txt"
    When the user rewinds "t1" to run 1
    Then "file.txt" is untracked again, as it was before run 2
    And nothing is left staged

  # Upstream #29826: with core.safecrlf=true and a line-ending conversion, git refused every
  # LF-only file, so the turn got no checkpoint, no diff and no restore point.
  @mc @priority-high
  Scenario: A turn's checkpoint is taken when the user's git refuses line-ending changes
    Given the user's git has "core.safecrlf" set to true and converts line endings to CRLF
    And run 2 of "t1" wrote a file with only LF line endings
    When run 2 completes
    Then run 2 has a checkpoint with its diff
    And the user's own git settings and index are unchanged

  # Upstream #29795: one clean pass removed the turn's new .gitignore but skipped what it had hidden,
  # which then crept into the next checkpoint.
  @mc @priority-high
  Scenario: Restoring files removes what a .gitignore from the undone runs was hiding
    Given run 2 of "t1" created "web/.gitignore" ignoring "node_modules/" and ".env"
    And run 2 then created "web/node_modules/a.js" and "web/.env"
    When the user rewinds "t1" to run 1 and restores files
    Then "web/.gitignore", "web/node_modules/a.js" and "web/.env" are gone
    And the next checkpoint of "t1" holds none of them

  # Upstream #29795: after four passes the restore checks again and fails rather than leave files behind.
  @mc @priority-low
  Scenario: A restore that cannot clear what nested .gitignore files hid fails
    Given run 2 of "t1" created a chain of more than four nested .gitignore files, each hiding the next
    When the user rewinds "t1" to run 1 and restores files
    Then the restore fails with the clean error rather than reporting success

  @mc
  Scenario: Rewinding refreshes source control state
    When the user rewinds "t1" to run 1
    Then clients see the worktree's git status after the restore

  @mc
  Scenario Outline: Rewinding is refused when it cannot be done safely
    Given <situation>
    When the user rewinds "t1" to the checkpoint of run 1
    Then the command fails with "<message>"

    Examples:
      | situation                                             | message                                                       |
      | "t1" has a running turn                               | Interrupt the current turn before rewinding.                  |
      | the checkpoint of run 1 is missing                    | Checkpoint checkpoint-1 cannot be restored.                   |
      | the checkpoint is named with a different scope        | Checkpoint checkpoint-1 is not in scope other-scope.          |
      | "t1" has no active provider thread                    | No active provider thread exists for rollback.                |

  @mc
  Scenario: Restoring files is refused in a shared workspace
    Given thread "t1" works in the project root
    When the user rewinds "t1" to run 1 restoring files
    Then the command fails explaining that file restore requires an isolated worktree
    And suggests rewinding the conversation without restoring files

  @mc
  Scenario: Restoring files is refused when another thread uses the same worktree
    Given thread "t2" also points at the worktree of "t1"
    When the user rewinds "t1" to run 1 restoring files
    Then the command fails explaining that file restore requires an isolated worktree

  @mc
  Scenario Outline: A worktree another thread has worked in counts as shared
    Given <other>
    When the user rewinds "t1" to run 1 restoring files
    Then the command fails explaining that file restore requires an isolated worktree

    Examples:
      | other                                                                  |
      | an archived thread "t2" also points at the worktree of "t1"            |
      | thread "t2" points at the worktree of "t1" through a symbolic link     |
      | thread "t2" ran turns in the worktree of "t1" before moving elsewhere  |

  # Upstream #31874: a thread whose subagents had finished could no longer restore its own files.
  @backlog @mc @shared
  Scenario: Restoring files is allowed once the thread's own subagents have finished
    Given "t1" delegated work to subagents in its worktree and all of it has finished
    When the user rewinds "t1" to run 1 restoring files
    Then the worktree of "t1" holds its files as of run 1

  # Upstream #31874: a finished subagent can still have work left in the worktree.
  @backlog @mc
  Scenario Outline: Restoring files is refused while a subagent may still write to the worktree
    Given a subagent of "t1" in the worktree of "t1" <state>
    When the user rewinds "t1" to run 1 restoring files
    Then the rewind is refused and no file in the worktree of "t1" is changed

    Examples:
      | state                                             |
      | is still running                                  |
      | has a queued follow-up                            |
      | finished and left a background command running    |
      | finished and was forked into a thread beside it    |

  # hal-c2#3168: only another thread at exactly the same folder was looked for, so a restore
  # wrote over the files a running turn was working on.
  @mc
  Scenario Outline: Restoring files is refused while another thread's turn runs in an overlapping folder
    Given thread "t2" is running a turn in <folder>
    When the user rewinds "t1" to run 1 restoring files
    Then the command fails saying that "t2" is running a turn in that folder
    And no file in the worktree of "t1" is changed

    Examples:
      | folder                                          |
      | a folder inside the worktree of "t1"            |
      | a folder around the worktree of "t1"            |
      | the worktree of "t1" through a symbolic link    |

  # hal-c2#3169: git keeps a linked worktree apart from the checkout it sits in, such as a
  # project that keeps its worktrees in a folder of its own.
  @mc
  Scenario: A linked worktree inside another thread's worktree is not shared with it
    Given thread "t2" is running a turn in a linked worktree inside the worktree of "t1"
    When the user rewinds "t1" to run 1 restoring files
    Then the worktree of "t1" holds its files as of run 1
    And the files in the folder of "t2" are as they were

  # Git removes a folder, any repository in it too, to write a file or link where it is, and
  # the commits only that repository had were gone.
  @mc @priority-high
  Scenario: Restoring files never deletes a git repository inside the workspace
    Given runs 1 and 2 of "t1" completed with checkpoints
    And a git repository in the worktree of "t1" stands where the checkpoint of run 1 has a file
    When the user rewinds "t1" to run 1 and restores the files
    Then the rewind is refused, naming the repository's folder and saying to move it out of the workspace
    And says that the conversation can be rewound without restoring files
    And the files, the thread and git's refs are as they were before the rewind

  # To the git around it, a repository whose folder is not named `.git` is untracked files.
  @mc @priority-high
  Scenario: Restoring files keeps a bare git repository that the checkpoint does not have
    Given runs 1 and 2 of "t1" completed with checkpoints
    And a bare git repository was made in the worktree of "t1" after run 2
    When the user rewinds "t1" to run 1 and restores the files
    Then the worktree of "t1" holds its files as of run 1
    And the bare repository is as it was

  @mc
  Scenario: A rewind is refused when the thread moved to another provider meanwhile
    Given runs 1 and 2 of "t1" completed with checkpoints
    When the user rewinds "t1" to run 1 and the thread's active provider changes before the rewind runs
    Then the rewind fails saying the active provider changed before the rewind could run

  @mc
  Scenario: Rewinding an unknown thread is refused
    When the user rewinds thread "missing" to a checkpoint
    Then the command fails with "Thread missing was not found."

  @mc @plugin-claude
  Scenario: A Claude thread without a recorded message for the target turn cannot rewind
    Given a Claude thread whose run 1 recorded no provider message
    When the user rewinds it to run 1
    Then the command fails with "Cannot rewind this Claude thread: no message was recorded for that turn."

  @mc
  Scenario: Rewinding when every later run is already gone does not ask the provider
    Given every run after run 1 of "t1" is already rolled back
    When the user rewinds "t1" to run 1
    Then the provider is not asked to drop any turns

  @mc
  Scenario: Rewinding twice keeps the provider's history right
    Given runs 1, 2 and 3 of "t1" completed and "t1" was rewound to run 2 and then to run 1
    When the user sends "Again" to "t1"
    Then the provider receives the history through run 1
    And neither rolled-back run is replayed

  # Upstream #17079: a message read before the rewind's result was written put the old
  # provider session back, so the next turn ran on the history the rewind removed.
  @mc @priority-high
  Scenario: A message sent while a rewind runs continues from the rewound history
    Given runs 1 and 2 of "t1" completed
    When the user rewinds "t1" to run 1
    And the user sends "Again" to "t1" before the rewind has finished
    Then the provider receives the history through run 1
    And run 2 is not replayed

  @mc
  Scenario: A rewind whose restore fails ends with an error
    Given runs 1 and 2 of "t1" completed with checkpoints
    When the user rewinds "t1" to run 1 and restoring the files fails
    Then the rewind ends with an error
    And "t1" is not left waiting
    And the checkpoint of run 1 is still the last valid checkpoint

  # Upstream #11340: a restore blocked by git's index lock ended with a generic error.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A rewind blocked by git's index lock says so
    Given runs 1 and 2 of "t1" completed with checkpoints
    And another git process holds the index lock of the workspace
    When the user rewinds "t1" to run 1 and restores the files
    Then the rewind ends with an error saying git's index lock is held and to try again once it is free
    And the lock file and the workspace files are left as they were

  # The files are restored before the provider is asked to drop the later turns, so a
  # failed restore leaves its conversation matching what the thread still shows.
  @mc
  Scenario: A rewind whose restore fails leaves the provider's conversation whole
    Given runs 1 and 2 of "t1" completed with checkpoints
    When the user rewinds "t1" to run 1 and restoring the files fails
    Then the provider still holds the conversation through run 2
    And the next message to "t1" continues after run 2

  # #3181: the files were restored without the snapshot that undoes a rewind, and the
  # user's uncommitted work was gone.
  @mc @priority-high
  Scenario: A rewind does not restore files that cannot be saved first
    Given runs 1 and 2 of "t1" completed with checkpoints
    And the user has uncommitted work in the worktree of "t1" that git cannot save
    When the user rewinds "t1" to run 1 and restores the files
    Then the rewind is refused, saying the files could not be saved first and git's reason
    And suggests rewinding the conversation without restoring files
    And the files, the thread and git's refs are as they were before the rewind

  @mc @priority-high
  Scenario: The conversation still rewinds when the files cannot be saved
    Given runs 1 and 2 of "t1" completed with checkpoints
    And the user has uncommitted work in the worktree of "t1" that git cannot save
    When the user rewinds "t1" to run 1 without restoring files
    Then run 2 is rolled back
    And the user's uncommitted work is untouched

  # #3738: a rewind whose last step failed ran again from the start, asked the agent to
  # drop its turns again, and never said that the user's files were saved.
  @mc @priority-high
  Scenario: A rewind that cannot be recorded says so and is finished with the next message
    Given runs 1 and 2 of "t1" completed with checkpoints
    And the user has uncommitted work in the worktree of "t1"
    And the MC cannot store changes to "t1"
    When the user rewinds "t1" to run 1 and restores the files
    Then the rewind ends with an error saying what was rewound and how to get the uncommitted work back
    And the thread still shows run 2
    When storage takes changes to "t1" again and the user sends "Next"
    Then run 2 is hidden and "Next" continues after run 1
    And the agent was asked to rewind once
    And the saved copy of the uncommitted work is removed

  @mc @priority-high
  Scenario: A rewind the MC stopped before recording is finished when it starts again
    Given runs 1 and 2 of "t1" completed with checkpoints
    And the MC stopped after rewinding "t1" to run 1 but before recording it
    And the user edited the files since
    When the MC starts again
    Then run 2 is hidden and the user's newer edits are untouched
    And the agent was asked to rewind once
    And the saved copy of the uncommitted work is removed

  @mc @priority-high
  Scenario: A rewind cut short while the agent was rewinding says what is not known
    Given runs 1 and 2 of "t1" completed with checkpoints
    And the MC stopped while the agent was rewinding "t1" to run 1
    And the user edited the files since
    When the MC starts again
    Then the thread says it cannot tell whether the conversation was rewound and how to get the uncommitted work back
    And the thread still shows run 2 and the user's newer edits are untouched
    And the agent was asked to rewind once

  @mc
  Scenario: Editing from a message after a stopped run starts from that message
    Given run 2 of "t1" was stopped by the user after an assistant message
    When the user edits from that message
    Then the new turn starts from the checkpoint before that message
    And the stopped run stays in the history

  @mc @plugin-codex
  Scenario: A Codex rollback whose history is paginated is reported as a rollback failure
    Given a Codex thread whose history needs more than one page to rewind
    When the user rewinds it to an early run
    Then the command fails explaining the provider could not roll back
    And no run is marked rolled back

  # Codex 0.156 has no thread/rollback. A thread with legacy history (created before Codex 0.151)
  # is refused by thread/revert, and the refusal reaches the user rather than falling back.
  @mc @plugin-codex @priority-high
  Scenario: A Codex rollback that Codex refuses for legacy history is reported as a failure
    Given a Codex thread created before Codex 0.151 with a run to rewind to
    When the user rewinds it to that run
    Then the command fails with Codex's reason for refusing the rollback
    And no run is marked rolled back

  # CodexAdapterV2.ts resolveCodexRollbackTurnCount.
  @mc @plugin-codex
  Scenario: A Codex thread whose target turn is not in its recorded history cannot rewind
    Given a Codex thread whose run 1 has no turn in the history the MC recorded for Codex
    When the user rewinds it to run 1
    Then the command fails saying the target turn was not found in the provider's turn history
    And Codex is not asked to drop any turns

  # Dropped: a subagent works in its run's worktree, so the run's own checkpoint already
  # holds its changes and a rewind already undoes them. Upstream never wrote a nested
  # scope either: every scope it creates has no parent.
  @dropped @mc
  Scenario: Nested checkpoint scopes for subagent runs
    Given a run of "t1" delegated work to a subagent in the same worktree
    Then the subagent's work is captured in a nested checkpoint scope under the run

  # Upstream #32374: a blank line in .gitignore left the turn's new files out of its checkpoint.
  @mc @priority-high
  Scenario: Blank lines in .gitignore do not leave new files out of a checkpoint
    Given the project's ".gitignore" has blank lines
    When the agent creates "src/new.ts" in a turn
    Then the turn's checkpoint holds "src/new.ts"
    And rolling back the turn removes it
  # Upstream #18379: a thread in a folder that is not a git repository could not rewind its
  # conversation, because its checkpoints held no files.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui
  Scenario: A thread outside git rewinds its conversation without its files
    Given thread "t2" works in a folder that is not a git repository
    And runs 1 and 2 of "t2" completed
    When the user rewinds "t2" to run 1 without restoring files
    Then run 2 is rolled back
    And restoring files is not offered

  # Upstream #28957: a git failure such as a bad .git/config read as "not a repository", so the
  # turn's checkpoints were recorded as missing and its changed files disappeared without a word.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: A git failure while checkpointing is reported instead of recording the checkpoint as missing
    Given the thread's project is a git repository whose config git cannot read
    When a turn ends
    Then the turn's checkpoint is not recorded as missing
    And the thread says git failed and why
  # Upstream #34849: a slow baseline git checkpoint held up every prompt for 30 seconds before
  # timing out; capping it at 5 seconds keeps turns responsive on slow repositories.
  @mc
  Scenario: A slow baseline checkpoint times out after 5 seconds without stalling the turn
    Given capturing the baseline git checkpoint takes longer than 5 seconds
    When the user sends a message
    Then baseline checkpoint capture gives up after 5 seconds and the turn proceeds

  # Upstream #29196: in a repository too slow to capture, every turn waited the full five seconds.
  @backlog @mc
  Scenario: After two captures in a row time out, turns stop waiting for a baseline checkpoint
    Given the last two checkpoint captures in the worktree of "t1" timed out
    When the user starts the next turn of "t1"
    Then the turn starts without waiting for a baseline checkpoint
    And the MC still tries to capture a checkpoint when that turn ends
    And once a capture after a turn succeeds, later turns get a baseline checkpoint again
    And threads in other workspaces keep their baseline checkpoints
  # Upstream #35194: rewinding with file restore failed when a managed worktree folder still
  # existed without its ".git" checkout, and had to verify isolation before removing leftover
  # files so a shared workspace is never wiped.
  @mc
  Scenario: File-restoring rewind recreates an isolated worktree folder that lost its checkout
    Given runs 1 and 2 of "t1" completed with checkpoints in its isolated managed worktree
    And the worktree folder still exists on disk without its ".git" checkout
    When the user rewinds "t1" to run 1 restoring files
    Then the managed worktree checkout is recreated and restored to run 1

  # Upstream #35194: when another thread shares a leftover worktree folder without ".git",
  # file-restoring rewind must reject before touching leftover files.
  @mc
  Scenario: File-restoring rewind refuses a shared leftover worktree folder without deleting files
    Given thread "t2" shares the managed worktree path of "t1"
    And the worktree folder exists without ".git" and holds an unsaved file
    When the user rewinds "t1" to run 1 restoring files
    Then the command fails explaining that file restore requires an isolated worktree
    And the unsaved file in the leftover folder is left untouched

  # Upstream #35291: when recreating a leftover managed worktree folder failed during file-
  # restoring rewind, the folder's untracked files had already been deleted; it is now set aside
  # and restored if recreation fails or is interrupted.
  @mc
  Scenario: A failed file-restoring rewind puts a leftover worktree folder back
    Given runs 1 and 2 of "t1" completed in its isolated managed worktree
    And the worktree folder exists without ".git" and holds an untracked file
    And recreating the worktree checkout fails because its branch is gone
    When the user rewinds "t1" to run 1 restoring files
    Then the rewind fails
    And the leftover worktree folder and its untracked file are put back in place

  # Upstream #23671: new turns wait for overlapping checkpoint file restores.
  @mc @priority-high
  Scenario: New turns wait for overlapping file restores
    Given a thread is restoring checkpoint files while provider rollback is pending
    When another turn starts in the same checkout through a symlink or an overlapping parent or child folder
    Then provider work waits until the restore finishes

  # Upstream #23715: interrupted checkpoints no longer leak temporary packs.
  @mc
  Scenario: Interrupted checkpoints release unfinished packs
    When a checkpoint times out or is cancelled while writing a temporary Git pack
    Then the unfinished pack no longer takes up disk space
    And the repository keeps its other packs

  # hal-c2#3110: a capture stopped part way left its private index in the user's .git, one
  # file per stopped capture.
  @mc
  Scenario: An interrupted checkpoint leaves no temporary index in the repository
    Given a checkpoint of a finished run is being captured
    When the worker is stopped during the capture
    Then the repository's metadata folder holds no leftover checkpoint files
    And the user's staged files and HEAD are as they were

  # hal-c2#3119: an MC killed outright, or a machine that lost power, cleans up nothing.
  @mc
  Scenario: Temporary indexes a killed MC left are removed, a running one's are not
    Given an MC was killed while it captured a checkpoint of the repository of "t1"
    And another MC is capturing a checkpoint of the repository of "t1"
    When a run of "t1" completes after changing "a.txt"
    Then the repository's metadata folder holds only the running MC's temporary index

  # hal-c2#3826: a capture also writes its objects to a folder of its own.
  @mc
  Scenario: Temporary object folders a killed MC left are removed, a running one's are not
    Given an MC was killed while it captured a checkpoint of the repository of "t1"
    And another MC is capturing a checkpoint of the repository of "t1"
    When a run of "t1" completes after changing "a.txt"
    Then the repository's object store holds only the running MC's temporary folder
    And the repository keeps its other objects

  # Upstream #36687: interrupted checkpoint restores no longer leave files staged.
  @mc @priority-high
  Scenario: An interrupted restore leaves no checkpoint files staged
    Given restoring files from a checkpoint has begun changing the worktree
    When the worker is stopped during the restore
    Then temporary staging is cleared and HEAD remains unchanged

  # Upstream #36308: reverting restores files marked skip-worktree.
  @mc @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario: Reverting restores files marked skip-worktree
    Given a tracked file marked skip-worktree changed after a checkpoint
    When the user restores the checkpoint's files
    Then the file on disk matches the checkpoint
    And the user's index still marks that file skip-worktree

  # Upstream #36308: a sparse checkout marks the files it leaves out skip-worktree too; a restore
  # writes back only the flagged files its rules select.
  @mc @priority-high
  Scenario: Reverting in a sparse checkout keeps the folders it leaves out
    Given the worktree of "t1" is a sparse checkout that leaves out the folder "docs"
    And a tracked file marked skip-worktree changed after a checkpoint
    When the user restores the checkpoint's files
    Then the file on disk matches the checkpoint
    And the files of "docs" are still left out of the worktree

  # Upstream #24140: deleting threads left their checkpoint refs in Git forever, slowing fetches
  # as thousands of orphaned checkpoint refs accumulated.
  @mc
  Scenario: Deleting threads prunes their owned checkpoint refs during storage cleanup
    Given a thread created checkpoints and is later deleted with no surviving active or archived fork depending on those refs
    When storage cleanup runs
    Then the MC prunes the checkpoint refs owned by the deleted thread while preserving refs needed by active, archived, or forked threads

  # Upstream #30829: restoring a checkpoint restored only superproject gitlinks and left edits
  # an agent made inside populated git submodules behind.
  @mc @priority-high
  Scenario: Checkpoint capture and restore include edits inside populated git submodules
    Given a workspace contains a populated git submodule and a checkpoint is captured before a turn
    And the agent modifies files inside that git submodule
    When the user restores the checkpoint
    Then both the superproject and the populated git submodule are reverted to their captured state
