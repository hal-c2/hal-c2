# Sources:
#   https://github.com/pingdotgg/t3code/pull/39202
#   https://github.com/pingdotgg/t3code/pull/39017
#   https://github.com/pingdotgg/t3code/pull/34967
#   https://github.com/pingdotgg/t3code/pull/38174
#   https://github.com/pingdotgg/t3code/pull/34065
#   https://github.com/pingdotgg/t3code/pull/35941
#   https://github.com/pingdotgg/t3code/pull/25735
#   https://github.com/pingdotgg/t3code/pull/36369
#   https://github.com/pingdotgg/t3code/pull/34196
#   https://github.com/pingdotgg/t3code/pull/34984
#   https://github.com/pingdotgg/t3code/pull/33586
#   https://github.com/pingdotgg/t3code/pull/25883
#   https://github.com/pingdotgg/t3code/pull/32941
#   https://github.com/pingdotgg/t3code/pull/31069
#   https://github.com/pingdotgg/t3code/pull/26038
#   https://github.com/pingdotgg/t3code/pull/24097
#   https://github.com/pingdotgg/t3code/pull/24689
#   https://github.com/pingdotgg/t3code/pull/16473
#   https://github.com/pingdotgg/t3code/pull/17910
#   https://github.com/pingdotgg/t3code/pull/17909
#   https://github.com/pingdotgg/t3code/pull/20211
#   https://github.com/pingdotgg/t3code/pull/20368
#   https://github.com/pingdotgg/t3code/pull/15834
#   https://github.com/pingdotgg/t3code/pull/14847
#   https://github.com/pingdotgg/t3code/pull/15150
#   https://github.com/pingdotgg/t3code/pull/15208
#   https://github.com/pingdotgg/t3code/pull/17563
#   https://github.com/pingdotgg/t3code/pull/19748
#   https://github.com/pingdotgg/t3code/pull/19749
#   https://github.com/pingdotgg/t3code/pull/19437
#   https://github.com/pingdotgg/t3code/pull/16231
#   https://github.com/pingdotgg/t3code/pull/22575
#   https://github.com/pingdotgg/t3code/pull/22713
#   apps/server-ex/lib/hal_c2/storage_cleanup.ex (hourly sweep, worktree rules, merged branches, browser artifacts)
#   apps/server-ex/lib/hal_c2/vcs.ex (delete_merged_branch, restore_worktree)
#   https://github.com/hal-c2/hal-c2/issues/1183
#   apps/server/src/storageCleanup.ts (deletion effects finished, symbolic links, numbered rotations, settings re-read, independent steps)
#   apps/server/src/workspace/workspaceLease.ts (removal and terminal start share one lease per folder)
#   apps/web/src/components/settings/StorageSettings.tsx (project worktree modes, retention limits and default)
#   packages/contracts/src/settings.ts (storageCleanup, project worktree cleanup)
#   apps/tui/src/host/sections/storage.ts
#   https://github.com/pingdotgg/t3code/pull/21545
#   https://github.com/pingdotgg/t3code/pull/27175
#   https://github.com/pingdotgg/t3code/pull/30026
#   https://github.com/pingdotgg/t3code/pull/22208
#   https://github.com/pingdotgg/t3code/pull/26594
#   https://github.com/pingdotgg/t3code/pull/26593
#   https://github.com/pingdotgg/t3code/pull/35397
#   https://github.com/pingdotgg/t3code/pull/24963
#   https://github.com/hal-c2/hal-c2/issues/3996
#   apps/server-ex/lib/hal_c2/thread_directories.ex (registered directories)
#   apps/server-ex/lib/hal_c2/drives.ex (free space, waking a thread below its limit)

Feature: Storage cleanup
  The MC can remove worktrees and old files it created so disk use does not
  grow forever. Every rule but the one for temporary files is off until the user
  turns it on, and cleanup errs
  on the side of keeping work.

  Background:
    Given an MC with a project "api"

  Rule: The MC removes worktrees only when nothing can be lost

    # Upstream #35941: unchanged-worktree cleanup waits for the thread to settle or archive.
    @mc @priority-high
    Scenario: Unchanged worktrees stay until settlement or archive
      Given only unchanged worktree cleanup is enabled for an idle thread without new commits
      When the MC sweeps before the thread is settled or archived
      Then the sweep keeps the worktree

    # Upstream #25735: storage cleanup treats symlinked spellings of a worktree as one checkout.
    @mc @priority-high
    Scenario: A symlink cannot hide a shared checkout from cleanup
      Given two independent threads use the same worktree through real and symlinked paths
      When one becomes eligible for storage cleanup
      Then the MC keeps the checkout as shared

    # Upstream #34196: keep files when submodule checks retain a worktree.
    @mc @priority-high
    Scenario: A failed submodule check leaves untracked and ignored files intact
      Given cleanup may discard untracked and ignored files in an idle worktree
      When the MC cannot inspect a nested submodule during cleanup
      Then the worktree is kept with all its untracked and ignored files

    # Upstream #34984: storage cleanup removes idle worktrees whose branch was renamed or switched.
    @mc
    Scenario: An idle worktree on a renamed branch becomes eligible on the next sweep
      Given an idle worktree qualifies for removal except that its branch was renamed while nobody was watching
      When the MC sweeps storage
      Then it keeps the worktree and records the new branch on the thread
      When the MC next sweeps storage
      Then it removes the worktree

    # Upstream #33586: remove worktrees through their owning repository.
    @mc
    Scenario: Cleanup removes a worktree through the clone that owns it
      Given the project moved to another clone and an idle worktree of the old clone qualifies for removal
      When the MC sweeps storage
      Then the old clone no longer lists the worktree and its folder is gone

    @mc
    Scenario Outline: A worktree is removed by the rule the user turned on
      Given the user turned on <rule>
      And a thread's worktree <condition>
      When the MC sweeps storage
      Then the worktree is removed
      And the thread keeps its branch so it can be checked out again

      Examples:
        | rule                                | condition                                     |
        | deleting worktrees of deleted threads | belongs to a deleted thread                 |
        | deleting worktrees idle for 8 days  | has been idle for 9 days                      |
        | deleting merged worktrees           | has a merged pull request                     |
        | deleting unchanged worktrees        | has no commits beyond the default branch      |

    @mc
    Scenario: A settled thread's worktree is removed after the chosen days
      Given the user turned on deleting worktrees of threads settled for 2 days
      And a thread was settled 3 days ago and its session has stopped
      When the MC sweeps storage
      Then the worktree is removed
      And the thread keeps its branch and its history
      When the user sends the thread a new message
      Then its worktree is checked out again from the branch

    @mc @priority-high
    Scenario: A worktree is never removed in the minute after its thread settles
      Given the user turned on deleting worktrees of threads settled for 0 days
      When a thread settles and the MC sweeps storage within a minute
      Then the worktree is kept so the project's settle script can run in it
      And the next sweep after that minute removes it

    # Upstream #30026: a finished subagent's worktree was kept forever. It goes by the thread that
    # started it, whether or not the subagent's own thread has settled with it yet.
    @mc
    Scenario: A subagent's worktree is removed once the thread that started it has settled
      Given the user turned on only deleting worktrees of threads settled for 0 days
      And a finished subagent of "parent" has a worktree of its own
      When "parent" settles and the MC sweeps storage after the settle script's minute
      Then the subagent's worktree is removed
      But it is kept while the subagent or any thread between it and "parent" is still working

    # The subagent's own thread stays settled, so its own settlement does not say that its work
    # is over.
    @mc
    Scenario: A settled subagent keeps its worktree while the thread that started it is active again
      Given the user turned on only deleting worktrees of threads settled for 0 days
      And a finished subagent of "parent" has a worktree of its own
      And "parent" settled and the subagent settled with it
      When the user takes "parent" up again and the MC sweeps storage
      Then the subagent's worktree is kept
      And it is removed only once "parent" has been settled again for the settle script's minute

    @mc
    Scenario: Delete now runs when settled retention is the only rule on
      Given the only cleanup rule on is deleting worktrees of settled threads
      When the user chooses Delete now in Storage settings
      Then the rule runs once

    @mc
    Scenario Outline: A worktree with something to lose is kept
      Given the user turned on deleting worktrees idle for 8 days
      And an idle thread's worktree <condition>
      When the MC sweeps storage
      Then the worktree is kept

      Examples:
        | condition                               |
        | has uncommitted changes                 |
        | has an open terminal                    |
        | is shared with another thread           |
        | is checked out on a different branch    |
        | holds ignored files besides node_modules |

    # Upstream #21545: on Windows, a terminal or live session at the worktree was missed when the
    # path's case differed, and the worktree was removed.
    @mc
    Scenario Outline: A Windows worktree in use is kept whatever the case of its path
      Given the MC runs on Windows
      And the user turned on deleting worktrees idle for 8 days
      And an idle thread's worktree is "C:\work\shop-wt"
      And <user> is open at "c:\Work\Shop-WT"
      When the MC sweeps storage
      Then the worktree is kept

      Examples:
        | user                 |
        | a terminal           |
        | a live agent session |

    # Upstream #27175: in a repository with no remote, unchanged-worktree cleanup failed with
    # "No git remote is configured" and left the worktrees behind.
    # Upstream #35941: the unchanged rule waits for settlement or archive.
    @mc
    Scenario Outline: Unchanged worktrees of a repository without a remote are compared with its checkout
      Given "api" has no remote and its own checkout is on <checkout>
      And the user turned on deleting unchanged worktrees
      And a settled thread's worktree <commits>
      When the MC sweeps storage
      Then the worktree is <outcome>

      Examples:
        | checkout          | commits                           | outcome |
        | the branch "main" | has no commits beyond "main"      | removed |
        | the branch "main" | has a commit "main" does not have | kept    |
        | a detached HEAD   | has no commits of its own         | kept    |

    # Upstream #17563 made what counts as local changes a choice. HAL-C2 keeps "Any local files"
    # as the default on purpose, where upstream's is "Uncommitted changes": ignored files such as
    # ".env" are often secrets that exist nowhere else, so a worktree holding them is kept unless
    # the user chooses otherwise (hal-c2#1144). The "holds ignored files" row further up is that default.
    @mc @shared
    Scenario Outline: The user chooses which local changes keep a worktree
      Given the user turned on deleting worktrees idle for 8 days
      And "Keep worktrees with local changes" is set to <choice>
      And an idle thread's worktree has <changes>
      When the MC sweeps storage
      Then the worktree is <outcome>

      Examples:
        | choice                         | changes                                                 | outcome |
        | "Any local files", the default | only an ignored ".env" file                             | kept    |
        | "Any local files", the default | an untracked file                                       | kept    |
        | "Any local files", the default | only "node_modules"                                     | removed |
        | "Uncommitted changes"          | an untracked file                                       | kept    |
        | "Uncommitted changes"          | only an ignored ".env" file                             | removed |
        | "Edited tracked files"         | an edited tracked file                                  | kept    |
        | "Edited tracked files"         | an untracked file                                       | removed |
        | "Edited tracked files"         | only an ignored ".env" file                             | removed |
        | "Edited tracked files"         | a repository with unpushed commits in an ignored folder | kept    |
        | "Uncommitted changes"          | a repository with unpushed commits in an ignored folder | kept    |
        | "One this MC does not know"    | only an ignored ".env" file                             | kept    |

    # hal-c2#1148 review: what the choice counts is looked for once more inside the worktree's
    # lease, right before removal, and "Edited tracked files" cleans untracked files only then,
    # so a change the agent makes meanwhile loses nothing.
    @mc @priority-high
    Scenario Outline: A worktree changed just as it is being removed is kept with every file
      Given the user turned on deleting worktrees idle for 8 days
      And "Keep worktrees with local changes" is set to <choice>
      And an idle thread's worktree has <changes>
      And the agent <change> just as the sweep removes the worktree
      When the MC sweeps storage
      Then the worktree is kept with every file in it

      Examples:
        | choice                         | changes                     | change                      |
        | "Edited tracked files"         | only an ignored ".env" file | edits a tracked file        |
        | "Uncommitted changes"          | only an ignored ".env" file | adds an untracked file      |
        | "Any local files", the default | only "node_modules"         | adds an ignored ".env" file |

    @mc @shared
    Scenario: Delete now runs the cleanup rules at once and says what happened
      Given the user turned on worktree cleanup rules
      When the user chooses Delete now in Storage settings
      Then the rules run once, never alongside the automatic sweep
      And the last run lists each worktree removed, kept or failed, with removed sizes, why each was kept, and each failure's reason
      And it shows how much space was recovered

    # Upstream #17910: files hardlinked from a shared store were counted as recovered space; only
    # space the removal really frees is counted.
    @mc @priority-low
    Scenario: Space still held by another link is not counted as recovered
      Given a worktree about to be removed has dependencies hardlinked from a shared package store
      When the rules remove it
      Then the space recovered leaves out the hardlinked files

    # Upstream #22713: pnpm clones or reflinks its store's files into a worktree on the same
    # disk, and those share their space with the store.
    @mc @priority-low
    Scenario Outline: Dependencies cloned from a package store count only when they are copies
      Given a worktree about to be removed has pnpm dependencies from a store <where>
      When the rules remove it
      Then the space recovered <counts> those dependencies

      Examples:
        | where                     | counts           |
        | on the same disk          | leaves out       |
        | on another disk           | includes         |

    # Upstream #20211: cleanup results name the machine, the checkout, the full folder and the thread.
    @mc @shared
    Scenario: Each cleanup result says which machine and folder it was
      Given two machines each kept a worktree named "feature-cart"
      When the user chooses Delete now in Storage settings
      Then each result names its machine, its checkout, its full folder and its thread

    @mc @priority-high
    Scenario: A worktree that gets busy while it is being measured is kept
      Given a worktree about to be removed is being measured
      When its thread starts a turn before the measuring ends
      Then the worktree is kept

    @mc
    Scenario: A thread that becomes active during a sweep keeps its worktree
      Given a worktree about to be removed as idle
      When the user sends a message in its thread before removal
      Then the worktree is kept

    # Legacy: apps/server/src/workspace/workspaceLease.ts (withWorkspaceLease), storageCleanup.ts (cleanWorktree), terminal/Manager.ts (open, restart)
    @mc @priority-high
    Scenario Outline: A terminal started in a worktree and the worktree's removal never overlap
      Given a worktree about to be removed as idle
      When a terminal is <action> in that worktree while the sweep is removing it
      Then the sweep and the terminal's start run one after the other
      And the terminal is never started inside a folder that is being deleted

      Examples:
        | action    |
        | opened    |
        | restarted |

    @mc
    Scenario: Cleanup is off by default
      Given a fresh MC
      When the MC sweeps storage
      Then nothing is removed

    @mc
    Scenario: Changing a cleanup rule sweeps right away
      Given an old worktree that no rule covers
      When the user turns on a rule that covers it
      Then the MC sweeps without waiting for the next hour

    @mc
    Scenario: A project can override the worktree cleanup rules
      Given worktree cleanup is off for the environment
      And project "api" turns on deleting merged worktrees
      When the MC sweeps storage
      Then merged worktrees in "api" are removed
      And merged worktrees in other projects are kept

    @mc
    Scenario: Old browser captures are deleted
      Given the user turned on deleting browser captures after 14 days
      And a capture from 20 days ago
      When the MC sweeps storage
      Then the capture is deleted
      And its old link no longer opens

    @mc
    Scenario: Old rotated logs are deleted
      Given the user turned on deleting rotated logs after 30 days
      When the MC sweeps storage
      Then rotated logs older than 30 days are deleted
      And the current logs are kept

    @mc @priority-high
    Scenario: A deleted thread's worktree is kept until its deletion has finished
      Given the user turned on deleting worktrees of deleted threads
      And a thread was deleted and its cleanup steps have not all finished
      When the MC sweeps storage
      Then its worktree is kept
      When the cleanup steps have finished and the MC sweeps storage again
      Then the worktree is removed

    # Upstream #26038: with deleting worktrees of deleted threads on, every session that stopped
    # started a full sweep, back to back on busy machines.
    @mc
    Scenario Outline: A stopped session sweeps storage only when a deleted thread's worktree waits on it
      Given the user turned on deleting worktrees of deleted threads
      And <state>
      When a thread's agent session stops
      Then the MC <sweeps>

      Examples:
        | state                                                                                            | sweeps                    |
        | no deleted thread's worktree was kept by the last sweep                                          | does not sweep storage    |
        | the last sweep kept a deleted thread's worktree for its open session                             | sweeps storage on its own |
        | the last sweep kept a deleted thread's worktree for its local changes, and the session ran in it | sweeps storage on its own |
        | a thread was deleted and no sweep has finished since                                             | sweeps storage on its own |

    # hal-c2#1148 review: a failed step is kept a week for diagnosis but never runs again.
    @mc
    Scenario: A deleted thread's cleanup step that failed for good does not keep its worktree
      Given the user turned on deleting worktrees of deleted threads
      And a thread was deleted and one of its cleanup steps failed for good
      When the MC sweeps storage
      Then the worktree is removed

    @mc @priority-high
    Scenario Outline: A worktree with work the default branch lacks is kept by the merge and unchanged rules
      Given the user turned on <rule>
      And a thread's worktree has commits the default branch does not have
      And no merged pull request covers them
      When the MC sweeps storage
      Then the worktree is kept

      Examples:
        | rule                         |
        | deleting merged worktrees    |
        | deleting unchanged worktrees |

    # Upstream #34967: a clean worktree on no branch was always kept, so those piled up.
    @backlog @mc
    Scenario Outline: A worktree on no branch is removed only when nothing in it would be lost
      Given the user turned on deleting unchanged worktrees
      And an idle thread's worktree is on a detached commit and <state>
      When the MC sweeps storage
      Then the worktree is <outcome>

      Examples:
        | state                                                     | outcome |
        | clean, with every commit on a local or remote branch      | removed |
        | clean, with a commit that is on no branch                 | kept    |
        | in the middle of a rebase                                 | kept    |
        | in the middle of a merge with edits git set aside         | kept    |
        | in the middle of a bisect                                 | kept    |

    @mc @priority-high
    Scenario Outline: A worktree whose pull request was squash merged is removed only at the merged head
      Given the user turned on deleting merged worktrees
      And a thread's worktree on branch "cart" has commits the default branch does not have
      And GitHub says pull request 42 from "cart" was squash merged <detail>
      When the MC sweeps storage
      Then the worktree is <outcome>

      Examples:
        | detail                                                  | outcome |
        | into the default branch at the worktree's current head  | removed |
        | into the default branch, but the worktree has a later commit | kept |
        | into a release branch at the worktree's current head    | kept    |

    @mc
    Scenario: The unchanged rule does not take a squash merge as merged
      Given the user turned on deleting unchanged worktrees only
      And a thread's worktree whose pull request was squash merged at its current head
      When the MC sweeps storage
      Then the worktree is kept
      And its pull request was not read

    # The host's proof of the merge is the one the rule for merged worktrees asks for.
    @mc @priority-high
    Scenario: A merged branch goes with its worktree, and both come back with the commits
      Given the user turned on deleting merged worktrees and merged branches
      And a thread's pull request was squash merged at its worktree's current head and its session has stopped
      When the MC sweeps storage
      Then the worktree is removed
      And its branch is deleted on this machine but not on the remote
      When the remote deletes the merged branch
      And the user sends the thread a new message
      Then its worktree is checked out again from the branch
      And it has the commits the branch had

    @mc
    Scenario: The merged branch a removed worktree left behind is deleted
      Given a thread's worktree is gone and its branch was squash merged at its last commit
      And the user turned on deleting merged branches
      When the MC sweeps storage
      Then its branch is deleted on this machine but not on the remote

    @mc @priority-high
    Scenario Outline: A merged branch someone may still need is kept
      Given a thread's worktree is gone and its branch was squash merged at its last commit
      But <situation>
      And the user turned on deleting merged branches
      When the MC sweeps storage
      Then the branch is kept as it is with the reason "<reason>"

      Examples:
        | situation                                        | reason                  |
        | the branch got a later commit                    | Not merged              |
        | the branch is checked out in a folder of the user | It is checked out      |
        | another thread is on the branch                  | Another thread is on it |
        | the branch is the project's default branch       | It is a default branch  |

    # hal-c2#1183: the names of the ignored files alone, however harmless the files, ran into the
    # limit on what the sweep reads from Git, on every sweep.
    @mc
    Scenario: A long list of ignored files does not keep a worktree
      Given the user turned on deleting worktrees idle for 8 days
      And "Keep worktrees with local changes" is set to "Uncommitted changes"
      And an idle thread's worktree holds ignored files whose names take over 64 KB
      When the MC sweeps storage
      Then the worktree is removed

    # Upstream #17909: with no local record of the remote's default branch, cleanup asks the remote
    # for it once per sweep and never guesses "main" or "master".
    @mc @priority-high
    Scenario Outline: A repository that does not know its remote's default branch asks the remote
      Given the user turned on deleting merged worktrees
      And the repository's remote was added by hand, so the checkout does not record its default branch
      And <remote>
      When the MC sweeps storage
      Then the worktree <outcome>

      Examples:
        | remote                                                                               | outcome    |
        | the remote says its default is "trunk" and the worktree's commits are on "trunk"     | is removed |
        | the remote says its default is "trunk" and the worktree's commits are only on "main" | is kept    |
        | the remote cannot be asked for its default branch                                    | is kept    |

    # Upstream #39202: every worktree repeated the same failing fetch and only a generic git failure was given.
    @backlog @mc
    Scenario: A broken git ref is named in the report and fetched only once a sweep
      Given two archived threads have worktrees of a repository with a broken local ref
      When the MC sweeps storage
      Then the repository's default branch is fetched once
      And both worktrees are kept
      And the report's reason for each says git found a broken local ref

    # Upstream #38174: the fetch before the merge check was given up after 30 seconds, leaving a partial
    # pack each hour, and the worktree was never checked.
    @mc @backlog
    Scenario: Cleanup waits for a slow fetch of the default branch
      Given the user turned on deleting merged worktrees
      And fetching the default branch takes two minutes
      When the MC sweeps storage
      Then the fetch is left to finish, for up to five minutes
      And the merged worktree is removed
      And no partial pack is left and git's own garbage collection is not started

    @mc @priority-high
    Scenario: An untracked file the repository's status settings hide still keeps the worktree
      Given the user turned on deleting worktrees of deleted threads
      And a deleted thread's worktree is set not to show untracked files in its status
      And it holds an untracked file "notes.txt"
      When the MC sweeps storage
      Then the worktree is kept with "notes.txt"

    # Upstream #31069: storage cleanup deleted worktrees whose only edits were hidden from git status
    # via assume-unchanged or skip-worktree.
    @mc
    Scenario Outline: A worktree with uncommitted edits hidden from git status is kept
      Given a thread's worktree has an edit to tracked file "config.local.json" marked <flag>
      When the MC sweeps storage
      Then the worktree is kept and reports "Has uncommitted changes hidden from git status (config.local.json)"

      Examples:
        | flag             |
        | assume-unchanged |
        | skip-worktree    |


    @mc
    Scenario Outline: An idle thread's worktree is removed however its last turn ended
      Given the user turned on deleting worktrees idle for 8 days
      And a thread whose last turn <ended> has been idle for 9 days with no pending work
      When the MC sweeps storage
      Then the worktree is removed

      Examples:
        | ended            |
        | completed        |
        | was interrupted  |
        | failed           |
        | was cancelled    |
        | was rolled back  |

    # Upstream #24689: a new worktree whose first prompt hit a usage limit was removed as unchanged
    # while the thread waited for the reset.
    @mc @priority-high
    Scenario Outline: A worktree waiting for its usage limit to reset is kept
      Given the user turned on deleting unchanged worktrees
      And a thread in a new worktree with no commits stopped on a usage limit and <waits>
      When the MC sweeps storage
      Then the worktree is kept because its thread has pending work

      Examples:
        | waits                                         |
        | is set to resume at the reset                 |
        | is snoozed until a reset that has not come    |
        | auto-resume is on but nothing is scheduled yet |

    # Upstream #36369: cleanup removes idle No project folders.
    # The three No project scenarios wait on the MC starting threads without a project
    # (threads/creating.feature, "A thread can start without a project"): it has no such
    # threads or folders yet.
    @backlog @mc @shared @blocked
    Scenario: Cleanup removes idle No project folders
      Given an empty No project folder has passed the cleanup delay and its thread has settled
      When storage cleanup runs
      Then the folder is removed and the thread history remains

    # Upstream #36369: default cleanup protects files in a No project folder.
    @backlog @mc @shared @priority-high @blocked
    Scenario: Default cleanup protects files in a No project folder
      Given an old No project folder contains a file the user created
      When cleanup runs with uncommitted changes protected
      Then the folder and file remain

    # Upstream #36369: cleanup leaves busy No project folders alone.
    @backlog @mc @shared @priority-high @blocked
    Scenario: Cleanup leaves busy No project folders alone
      Given a No project thread has work running or queued
      When the user runs storage cleanup
      Then the folder is kept and the result explains that work is pending

    @mc @priority-high
    Scenario: Cleanup never follows a symbolic link out of the folder it cleans
      Given the user turned on deleting browser captures after 14 days
      And the captures folder holds a symbolic link to an old file elsewhere
      When the MC sweeps storage
      Then the file the link points to is untouched
      And the link is left in place
    # Upstream #24097: any link above the folder made every sweep report "No expired files"
    @mc
    Scenario Outline: Cleanup runs when the HAL-C2 home is reached through a link
      Given the user turned on deleting <kind> after 30 days
      And <link>
      And the folder holds <kind> 40 days old
      When the MC sweeps storage
      Then the old <kind> are <outcome>

      Examples:
        | kind             | link                                             | outcome |
        | rotated logs     | the HAL-C2 home is a symbolic link to another disk | deleted |
        | browser captures | the HAL-C2 home is a symbolic link to another disk | deleted |
        | rotated logs     | the logs folder itself is a symbolic link         | kept    |


    @mc @priority-low
    Scenario: Only numbered rotations of a log are deleted
      Given the user turned on deleting rotated logs after 30 days
      And a log file of the current name and a numbered rotation of it are both 40 days old
      And a file in the logs folder that is not a log is 40 days old
      When the MC sweeps storage
      Then the numbered rotation is deleted
      And the log of the current name and the other file are kept

    @mc @priority-low
    Scenario: Turning a retention rule off during a sweep stops its deletions
      Given a sweep of browser captures is under way
      When the user turns off deleting browser captures
      Then the sweep deletes no further captures

    @mc @priority-low
    Scenario: A failed cleanup step does not stop the others
      Given the user turned on worktree and rotated log cleanup
      And the worktree cleanup fails
      When the MC sweeps storage
      Then rotated logs older than the limit are still deleted
      And the failure is logged

    @mc
    Scenario: A thread and the subagents working in its worktree count as one owner
      Given the user turned on deleting worktrees idle for 8 days
      And a thread and two subagents it delegated to share its worktree on its branch
      And all three have been idle for 9 days with no pending work
      When the MC sweeps storage
      Then the worktree is removed

    # Upstream #16473: cleanup read only active threads, missing archived threads' worktrees.
    @mc
    Scenario: Cleanup rules reach the worktrees of archived threads
      Given the user turned on deleting worktrees idle for 8 days
      And an archived thread's worktree has been idle for 9 days with nothing to lose
      When the MC sweeps storage
      Then the worktree is removed
      But a worktree an archived thread shares with one that could lose work is kept

    @mc @priority-high
    Scenario Outline: A worktree shared with subagents is kept when one of them could lose work
      Given the user turned on deleting worktrees idle for 8 days
      And a thread and a subagent it delegated to share its worktree
      And <condition>
      When the MC sweeps storage
      Then the worktree is kept with the reason "<reason>"

      Examples:
        | condition                                              | reason                                                      |
        | the subagent is on another branch                      | A subagent thread's branch differs from this worktree's branch |
        | the subagent has no branch                             | A subagent thread's branch differs from this worktree's branch |
        | a forked thread also works in the worktree             | Shared by 3 threads                                         |
        | an unrelated thread also works in the worktree         | Shared by 3 threads                                         |

    @mc
    Scenario: The newest work of a thread's subagents keeps their shared worktree
      Given the user turned on deleting worktrees idle for 8 days
      And a thread idle for 9 days shares its worktree with a subagent that worked 2 days ago
      When the MC sweeps storage
      Then the worktree is kept

    @mc
    Scenario Outline: A folder in the managed worktrees no thread uses is reported and kept
      Given <kind> in the MC's worktrees directory that no thread, deleted or not, uses
      And it was last changed more than an hour ago
      When the MC sweeps storage
      Then the report lists it as kept with its full path and its size
      And its reason reads "<reason>"
      And its files stay on disk
      And its size does not count toward the bytes recovered

      Examples:
        | kind                  | reason                                                      |
        | a linked git worktree | No thread uses this worktree                                |
        | a plain folder        | No thread uses this folder, and it isn't a git worktree     |

    # Upstream #39017: the report kept the size a folder had when it was first measured.
    @backlog @mc
    Scenario: Delete now measures a kept worktree again
      Given the last report lists an unused worktree as kept with a size of 8 MB
      And a build file of 8 MB has since been removed from it
      When the user chooses Delete now
      Then the report lists the worktree with its smaller size
      But a worktree that cannot be measured this time keeps the size it had

    @mc
    Scenario Outline: A folder in the managed worktrees is not reported as unused
      Given a folder in the MC's worktrees directory that <situation>
      When the MC sweeps storage
      Then it is not reported as unused

      Examples:
        | situation                                         |
        | an archived, deleted or subagent thread uses      |
        | holds a folder a thread uses                      |
        | is the root of a project, deleted or not          |
        | is a symbolic link                                |
        | was changed within the last hour                  |
        | cannot be read                                    |

    # Upstream #25883: a project worktree added below a plain folder was missed, and its folder reported instead.
    @mc
    Scenario: A project worktree nested below a plain folder in the managed worktrees is reported
      Given a project worktree was added at "replay/1376" inside the MC's worktrees directory for that project
      And no thread uses it
      When the MC sweeps storage
      Then the report lists "replay/1376" as an unused git worktree
      And the folder "replay" is not reported as a plain folder

    # Upstream #34065: cleanup kept every git-annex worktree as "not a linked worktree" and the
    # unused folder report left them out, so they piled up unseen.
    @mc @backlog @priority-low
    Scenario: Cleanup and the unused folder report recognise git-annex worktrees
      Given git-annex replaced the ".git" of two worktrees with symlinks
      And one is due for cleanup and no thread uses the other
      When the MC sweeps storage
      Then the one that is due is removed
      And the other is listed as an unused git worktree

    @mc
    Scenario: Unused worktree folders are listed ahead of the threads' results
      Given 300 threads' worktrees were kept and 2 unused folders were found
      When the MC sweeps storage
      Then the 200-entry report lists failed and removed entries first, then the unused folders, then the other kept entries

    @mc @priority-low
    Scenario: Measuring unused folders has a time budget per sweep
      Given unused folders too large to measure in 30 seconds
      When the MC sweeps storage
      Then the folders it did not finish measuring are reported with an unknown size
      And they are measured again on the next sweep
      And a folder already measured is not walked again while it stays unused

    # Upstream #20368: worktrees with initialized submodules are removed when nothing in them would be lost.
    @mc
    Scenario: A worktree with initialized submodules is removed when nothing would be lost
      Given the user turned on deleting worktrees idle for 8 days
      And an idle thread's worktree has initialized submodules with nothing to lose
      When the MC sweeps storage
      Then the worktree is removed

    # hal-c2#3227 review: the commit a checkpoint writes into each populated submodule is no
    # one's work, so it alone does not keep the worktree.
    @mc
    Scenario: A worktree whose submodules hold only checkpoint commits is removed when nothing would be lost
      Given the user turned on deleting worktrees idle for 8 days
      And an idle thread's worktree has a submodule whose only unpushed commits are checkpoints
      When the MC sweeps storage
      Then the worktree is removed

    # Upstream #20368: a submodule commit that is not pushed anywhere still keeps the worktree.
    @mc @priority-high
    Scenario: A worktree whose submodule has unpublished work is kept
      Given the user turned on deleting worktrees idle for 8 days
      And an idle thread's worktree has a submodule with a commit not pushed anywhere
      When the MC sweeps storage
      Then the worktree is kept

    # Upstream #26594: a thread whose stored worktree path sat under what is now a regular file
    # was reported as failed on every sweep.
    @mc
    Scenario: A worktree path under a file is treated as gone
      Given the user turned on deleting worktrees idle for 8 days
      And an idle thread's stored worktree path is below a regular file
      When the MC sweeps storage
      Then the thread's worktree counts as already gone
      And the sweep reports no failure for it

    # Upstream #26593: a worktree whose list of local files was over the inspection limit was
    # reported as failed instead of kept.
    @mc
    Scenario: A worktree with too many local files to inspect is kept
      Given the user turned on deleting worktrees idle for 8 days
      And an idle thread's worktree holds 3,000 untracked files
      When the MC sweeps storage
      Then the worktree is kept because its local changes exceed the inspection limit
    # Upstream #35397: storage cleanup held an unarmed usage-limited thread's worktree forever
    # even when its reset was more than 24 hours overdue and auto-resume would never arm it.
    @mc
    Scenario: Storage cleanup releases an unarmed usage-limited worktree too overdue to auto-resume
      Given auto-resume for usage-limited threads is turned on
      And deleting worktrees inactive for 1 day is turned on
      And an idle thread failed on a usage limit six days ago with its reset five days overdue and recovery unarmed
      When the MC sweeps storage
      Then the stale worktree is removed instead of being held as pending work

  # Issue #3996: an agent's build directories on another drive filled it, and nothing knew whose they were.
  Rule: A thread's directories are known, and go once its work is over

    @mc
    Scenario: An agent registers a directory to its thread
      Given a thread "build" whose agent is at work in a worktree
      When its agent registers a directory holding 3 files of 1,000 bytes
      Then the thread's directories are its worktree, its temporary folder and the registered one
      And the registered one's size counts at least those 3,000 bytes
      And registering it again changes nothing

    @mc
    Scenario: Taking a registration back deletes nothing
      Given a thread "build" whose agent registered a directory with a file in it
      When its agent takes the registration back
      Then the directory is no longer among the thread's directories
      And the directory still holds its file

    @mc
    Scenario Outline: A directory that is not the thread's own is refused
      Given a thread "build" whose agent is at work in a worktree
      When its agent tries to register <directory>
      Then the registration is refused because <reason>
      And nothing is registered

      Examples:
        | directory                                        | reason                                     |
        | the root of the filesystem                       | it is the root of the filesystem           |
        | the user's home folder                           | it is a home folder                        |
        | the folder holding the user's home folder        | it holds a home folder                     |
        | the MC's data folder                             | it belongs to HAL-C2                       |
        | the folder holding the installed MC's folders    | it holds a folder of HAL-C2                |
        | the installed MC's data folder                   | it belongs to HAL-C2                       |
        | the project's checkout                           | it is a project's checkout                 |
        | the folder holding the project's checkout        | it holds a project's checkout              |
        | a link to the project's checkout                 | it is a project's checkout                 |
        | a mount point                                    | it is a mount point                        |
        | a directory of another user                      | it belongs to another user                 |
        | a directory inside one another thread registered | it overlaps a directory of another thread  |
        | a directory holding another thread's worktree    | it overlaps a directory of another thread  |
        | a file                                           | it is not a directory                      |
        | a relative path                                  | it is not an absolute path                 |

    @mc
    Scenario: Registered directories go once every linked pull request is merged or closed
      Given the user turned on deleting registered directories
      And an idle thread "build" with a registered directory, a merged pull request and a closed one
      When the MC sweeps storage
      Then the registered directory is deleted
      And it is no longer among the thread's directories

    @mc
    Scenario: The rule is off until the user turns it on, and what would go can be read first
      Given an idle thread "build" with a registered directory, a merged pull request and a closed one
      When the MC sweeps storage
      Then the registered directory is kept with its files
      And the list says it stays because the rule is off
      When the user turns on deleting registered directories
      Then the registered directory is deleted

    @mc
    Scenario Outline: A registered directory stays while something may still need it
      Given the user turned on deleting registered directories
      And an idle thread "build" with a registered directory, a merged pull request and a closed one
      But <exception>
      When the MC sweeps storage
      Then the registered directory is kept with its files
      And the list says it stays because <reason>

      Examples:
        | exception                                           | reason                                          |
        | a third linked pull request is open                 | a linked pull request is not merged or closed   |
        | the thread has no linked pull request               | the thread has no linked pull request           |
        | the thread's agent is at work                       | the thread still has work                       |
        | the thread waits on a background command            | the thread still has work                       |
        | a subagent of the thread is at work                 | the thread still has work                       |
        | a terminal is open in the directory                 | a terminal is open in it                        |
        | the directory is a git checkout with changes        | a git checkout in it has changes                |
        | the directory holds a git checkout with a commit not pushed anywhere | a git checkout in it has unpushed commits |
        | another directory took its place                    | another directory took its place                |
        | a link took its place                               | it is no longer a directory                     |
        | the folder holding it became a project              | it is inside a project's checkout               |

    @mc
    Scenario: Deleting a registered directory leaves what its links lead to
      Given the user turned on deleting registered directories
      And an idle thread "build" with a registered directory, a merged pull request and a closed one
      But the directory holds a link to a folder outside it
      When the MC sweeps storage
      Then the registered directory is deleted
      And the folder outside it still holds its files

    @mc
    Scenario: A folder nobody registered is unknown and stays
      Given the user turned on deleting registered directories
      And an idle thread "build" with a registered directory, a merged pull request and a closed one
      And a folder beside it that no thread registered
      When an agent asks about both folders
      Then the registered one will go, and the one beside it is unknown and will not
      When the MC sweeps storage
      Then the registered directory is deleted
      And the folder beside it still holds its files

    @mc
    Scenario: An agent reads the free space of each drive that holds a thread's directories
      Given a thread "build" whose agent registered a directory with a file in it
      When its agent lists the drives
      Then the drive holding the registered directory is listed with its size and free space

    @mc
    Scenario: A drive falling below its limit wakes the thread that asked, once
      Given a thread "build" whose agent asked to be woken below 50 GB free on a drive with 80 GB free
      And a thread "other" that did not ask
      When the drive falls to 40 GB free, and then to 30 GB
      Then "build" was woken once, told of the drive, its 40 GB free and the limit
      And "other" was not woken
      When the drive recovers to 90 GB free and falls to 20 GB
      Then "build" was woken a second time

    @mc
    Scenario: A thread that stops watching a drive is left alone
      Given a thread "build" whose agent asked to be woken below 50 GB free on a drive with 80 GB free
      When its agent stops watching the drive
      And the drive falls to 40 GB free
      Then "build" was not woken

    @shared @backlog-desktop @backlog-mobile
    Scenario: The user turns the rule for registered directories on
      Given the rule deleting registered directories is off
      When the user turns it on in storage settings
      Then the machine deletes a thread's registered directories once its pull requests are merged or closed

    @shared @backlog-desktop @backlog-mobile
    Scenario: Storage settings list which registered directories will go
      Given one registered directory that will go and one that stays
      When the user opens storage settings
      Then each shows its thread, its size and whether it will go
      And the one that stays says why

    @mc
    Scenario: The MC says which registered directories will go, without waiting for their sizes
      Given one registered directory that will go and one with an open pull request
      When a client asks for the registered directories
      Then each comes with its thread, and as not measured yet
      And only the one that stays is judged already, and says why
      When they have been measured and the client asks again
      Then each has its size and whether it will go, as an agent is told

    @shared @backlog-desktop @backlog-mobile
    Scenario: A thread shows the total size of its directories
      Given a thread with a worktree of 2 GB and a registered directory of 5 GB
      When the user opens the thread's details
      Then they say its directories take 7 GB

    @mc
    Scenario: The MC adds up what a thread keeps on disk once all of it is measured
      Given a thread "build" whose agent is at work in a worktree
      And its agent registers a directory holding 3 files of 1,000 bytes
      When a client asks for the thread's directories
      Then it gets the worktree and the registered directory, without a total
      When they have been measured and the client asks again
      Then the total is the size of both

    @shared @backlog-desktop @backlog-mobile
    Scenario: A drive below its limit shows on every client
      Given a drive with a limit of 50 GB
      When it falls to 40 GB free
      Then the user sees which machine's drive is low and that it has 40 GB free

    @mc
    Scenario: The MC tells its clients when a drive falls below its limit and when it recovers
      Given a thread "build" whose agent asked to be woken below 50 GB free on a drive with 80 GB free
      And a client that was told of no low drive
      When the drive falls to 40 GB free
      Then the client is told the drive is low, with its 40 GB free and the limit
      When the drive goes on to 30 GB free
      Then the client is told nothing
      When the drive recovers to 90 GB free
      Then the client is told that no drive is low

  Rule: Storage settings

    @shared @priority-low
    Scenario: Settings for several machines show mixed values
      Given "laptop" deletes inactive worktrees and "server" does not
      When the user views storage settings for both machines
      Then that rule shows as mixed

    @shared @priority-low
    Scenario: The rule for idle threads' temporary files reads seven days until changed
      When the user opens storage settings
      Then deleting idle threads' temporary files reads 7 days

    @shared @priority-low
    Scenario: The user chooses the folder for temporary files
      When the user opens storage settings
      And the user sets the temporary files folder to "/mnt/scratch"
      Then the machine's temporary files folder is "/mnt/scratch"

    @shared @priority-low
    Scenario: Blanking the temporary files folder goes back to the default
      Given the machine's temporary files folder is set to "/mnt/scratch"
      When the user opens storage settings
      And the user sets the temporary files folder to ""
      Then the machine's temporary files folder is ""

    @shared @priority-low
    Scenario: A machine too old for storage cleanup asks to be updated
      Given the selected machine does not support storage cleanup
      When the user opens storage settings
      Then the user is asked to update that machine first

    @mc @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario: A store with much space to reclaim suggests the doctor command
      Given the machine's store cannot give space back while running
      And it has 2.7 GiB it could reclaim
      When the user opens storage settings
      Then a notice offers to reclaim 2.7 GiB
      And the user can copy the doctor command that targets that machine's data
      And the user can dismiss the notice

    # Upstream #32941: reclaiming space needed quitting and running the doctor command by hand.
    @mc @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario: Reclaiming a store's space from settings restarts its MC
      Given the machine's MC runs as a service and its store could reclaim 2.7 GiB
      When the user chooses to reclaim the space and confirms
      Then the MC checks there is enough free disk, stops, repairs its store and starts again
      And a repair that fails says why in storage settings

    # Upstream #22575: with several machines connected the notice is one section, explained
    # once, with a row per machine.
    @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario: Several machines with space to reclaim share one notice
      Given "Office Mac" could reclaim 1.1 GiB and "Studio" 2.4 GiB
      When the user opens storage settings
      Then one notice explains reclaiming space once
      And it lists "Studio" with 2.4 GiB before "Office Mac" with 1.1 GiB
      And each machine's row copies the doctor command for that machine

    # Upstream #22575: dismissing one machine's row hides only that row, and it stays hidden.
    @desktop @backlog @priority-low
    Scenario: Dismissing one machine's reclaim row keeps the others
      Given the reclaim notice lists "Studio" and "Office Mac"
      When the user dismisses the row for "Office Mac"
      Then the reclaim notice lists only "Studio"
      And "Office Mac" stays hidden after HAL-C2 restarts

    @mc @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario Outline: The reclaim notice is not shown
      Given <situation>
      When the user opens storage settings
      Then no reclaim notice is shown

      Examples:
        | situation                                                  |
        | the machine's store has less than 1 GiB it could reclaim   |
        | the machine's store already gives space back while running |
        | the MC runs from a dev checkout with its own dev store     |
        | the user dismissed the notice                              |

    @mc @priority-low
    Scenario: The store's size is published again only when it changed
      Given a client follows the store's size
      When the log is compacted and nothing it reports changed
      Then the client is sent nothing

    @desktop @priority-low
    Scenario: A machine too old for project worktree cleanup asks to be updated
      Given the selected machine supports storage cleanup but not per-project worktree cleanup
      When the user opens storage settings for project "api"
      Then the user is told to update the selected machines to configure project worktree cleanup

    @desktop @backlog
    Scenario: The user turns on deleting merged branches
      When the user opens storage settings
      Then deleting merged branches is off
      And it says that a thread used again gets its branch and commits back
      When the user turns on deleting merged branches
      Then the machine deletes the local branch of a merged pull request and leaves the remote's

    @desktop
    Scenario Outline: A project chooses how its worktrees are cleaned up
      When the user sets automatic worktree cleanup for project "api" to <choice>
      Then <result>

      Examples:
        | choice  | result                                                                           |
        | Inherit | the project follows each machine's cleanup settings and its own rules are removed |
        | Off     | the project's worktrees are kept until the user deletes them                      |
        | Custom  | the project gets its own rules, starting with none turned on                      |

    @desktop
    Scenario: A project's own rules are shown only when it uses custom rules
      Given project "api" inherits worktree cleanup
      When the user opens storage settings for project "api"
      Then the worktree rules are not shown
      And choosing custom rules shows them

    @desktop @priority-low
    Scenario: A project with different cleanup modes on two machines shows as mixed
      Given project "api" uses custom rules on "laptop" and inherits on "server"
      When the user views storage settings for "api" on both machines
      Then automatic worktree cleanup shows as mixed
      And the project rules are not shown until one mode is chosen

    @desktop @priority-low
    Scenario: A project has no artifact or log retention
      When the user opens storage settings for project "api"
      Then only the worktree rules are shown
      And browser artifact and rotated log retention are left to the machine

    @desktop @priority-low
    Scenario: A retention rule is turned on at eight days
      Given deleting old browser artifacts is off
      When the user turns the rule on
      Then it deletes artifacts older than 8 days
      And the same default applies to inactive worktrees and rotated logs

    @desktop @priority-low
    Scenario Outline: A retention period is kept between one day and ten years
      Given deleting old rotated logs is on
      When the user sets the period to <typed>
      Then the period becomes <kept> days

      Examples:
        | typed    | kept |
        | 0        | 1    |
        | 12       | 12   |
        | 5000     | 3650 |

    @desktop @priority-low
    Scenario: Clearing a retention period keeps the previous one
      Given deleting old rotated logs is on at 30 days
      When the user clears the period and leaves the field
      Then it is still 30 days

    @desktop
    Scenario: Turning a retention rule off keeps files
      Given deleting old rotated logs is on at 30 days
      When the user turns the rule off
      Then the rule shows as off
      And no rotated log is deleted by age

    @shared @backlog-desktop @backlog-mobile @priority-low
    Scenario: Worktree location is a per-machine setting
      When the user opens the storage settings
      Then the worktree location is at the top of the worktrees section, empty for the default
      And it is hidden at project scope

    # Upstream #22208: switching a retention rule on saved 8 days at once, and any age saved on the
    # way could start a sweep before the user had picked the one they wanted.
    @desktop
    Scenario: A retention age is saved only once the user settles on it
      Given the rule deleting worktrees of settled threads is off
      When the user switches it on
      Then it shows 8 days and nothing is saved yet
      When the user steps the age up to 14 and leaves the rule
      Then 14 days is saved, and no shorter age was saved on the way
      But switching the rule back off before leaving it saves nothing

    # Upstream #24963: doctor --fix did not hold the server ownership lock while compacting and did not name the live process holding the home.
    @mc
    Scenario: Database repair holds the home ownership lock and names any existing holder
      Given the user runs database repair against a HAL-C2 home
      When another server tries to start during compaction
      Then the repair holds the home ownership lock so the starting server exits cleanly instead of hitting a locked database
      And if a live process already owns the home when repair starts, the refusal names that process
