# Sources:
#   https://github.com/pingdotgg/t3code/pull/38856
#   https://github.com/pingdotgg/t3code/pull/31969
#   https://github.com/pingdotgg/t3code/pull/35709
#   https://github.com/pingdotgg/t3code/pull/36309
#   https://github.com/pingdotgg/t3code/pull/32042
#   https://github.com/pingdotgg/t3code/pull/36901
#   https://github.com/pingdotgg/t3code/pull/24803
#   https://github.com/pingdotgg/t3code/pull/14626
#   https://github.com/pingdotgg/t3code/pull/18854
#   https://github.com/pingdotgg/t3code/pull/20223
#   https://github.com/pingdotgg/t3code/pull/16762
#   https://github.com/pingdotgg/t3code/pull/16761
#   https://github.com/pingdotgg/t3code/pull/17148
#   https://github.com/pingdotgg/t3code/pull/13463
#   https://github.com/pingdotgg/t3code/pull/13689
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/30071
#   https://github.com/pingdotgg/t3code/pull/33752
#   https://github.com/pingdotgg/t3code/pull/33548
#   https://github.com/pingdotgg/t3code/pull/22861
#   packages/contracts/src/orchestrationV2.ts (thread.pull-request.link, thread.pull-request.unlink,
#     thread.pull-request-link.sync, thread.pull-request.sync, thread.pull-request-synced,
#     thread.metadata.update linkedPullRequest)
#   apps/server-ex/lib/hal_c2/orchestration.ex (pull request link fields)
#   apps/server-ex/lib/hal_c2/pull_requests.ex
#   apps/server-ex/lib/hal_c2/pull_requests/opened.ex (links the MC finds a thread created)
#   apps/server/src/orchestration-v2/ (pull request projector)
#   apps/server/src/orchestration-v2/ThreadPullRequestService.ts (branch discovery triggers, settled
#     threads, other repositories, missing worktrees, stale results)
#   apps/server/src/orchestration/PullRequestSyncReactor.ts (sweep cadence, stack auto-link)
#   apps/server-ex/config/runtime.exs (HAL_C2_MC_NO_AUTO_ACTIONS)
#   https://github.com/hal-c2/hal-c2/issues/984
#   apps/server/src/pullRequest/linkedThreads.ts (pullRequests.linkedThreads)
#   apps/server/src/pullRequest/pullRequestSyncKey.ts (checkout-scoped reference to host-level key)
#   https://github.com/pingdotgg/t3code/pull/34218
#   https://github.com/pingdotgg/t3code/pull/17800
#   https://github.com/pingdotgg/t3code/pull/24099
Feature: Pull requests linked to a thread
  A thread can carry several pull requests: ones the user or an agent linked,
  the one discovered for its branch, and the layers of a native stack. The
  engine keeps these links; host state arrives through quiet syncs that do not
  count as activity.

  Background:
    Given an MC with a project "demo"
    And thread "t1" exists in "demo" on branch "feature/x"

  # Legacy: packages/shared/src/threadPullRequests.ts (legacyLinkedPullRequestOf with no host)
  @mc
  Scenario: A project whose remote is a plain local path loads its threads
    Given the project's "origin" is a local folder path with no hosting provider
    When the MC starts
    Then the MC starts and the project's threads load with their pull request rows

  @mc
  Scenario: Linking a pull request adds it to the thread
    When a client links pull request 12 of "acme/app" on "github.com" to "t1"
    Then thread "t1" lists pull request "acme/app#12"
    And the thread's activity time moves to the link time

  @mc
  Scenario: Linking the same pull request twice changes nothing
    Given pull request "acme/app#12" is linked to "t1"
    When a client links pull request "acme/app#12" to "t1" again
    Then thread "t1" lists pull request "acme/app#12" once
    And no event is recorded

  @mc
  Scenario: A first manual link keeps the branch's pull request beside it
    Given the MC discovered pull request "acme/app#7" for the branch of "t1"
    And "t1" has no visible linked pull requests
    When the user links pull request "acme/app#12" to "t1"
    Then thread "t1" lists pull requests "acme/app#7" and "acme/app#12"

  @mc
  Scenario: Unlinking a pull request removes it
    Given pull request "acme/app#12" was linked to "t1" by the user
    When a client unlinks pull request "acme/app#12" from "t1"
    Then thread "t1" no longer lists "acme/app#12"

  @mc
  Scenario: Unlinking a pull request that is not linked changes nothing
    When a client unlinks pull request "acme/app#99" from "t1"
    Then no event is recorded

  @mc
  Scenario: A settled thread whose pull request merged is not an active pull request thread
    Given "t1" links pull request "acme/app#12" and settled after it merged
    When the MC refreshes pull request state
    Then "t1" is not listed among the threads with an active pull request

  @mc
  Scenario: Unlinking a stack layer leaves a tombstone so the sync does not add it back
    Given pull request "acme/app#13" is linked to "t1" as a layer of a native stack
    When a client unlinks pull request "acme/app#13" from "t1"
    Then thread "t1" does not show "acme/app#13"
    And a later stack sync does not link "acme/app#13" again

  @mc
  Scenario Outline: A user or agent can bring back an unlinked stack layer
    Given pull request "acme/app#13" was unlinked from the stack of "t1"
    When <who> links pull request "acme/app#13" to "t1"
    Then thread "t1" shows "acme/app#13" again

    Examples:
      | who       |
      | the user  |
      | an agent  |

  @mc
  Scenario: Unlinking a pull request the thread created leaves a tombstone so the MC does not add it back
    Given pull request "acme/app#21" was linked to "t1" as one the thread created
    When a client unlinks pull request "acme/app#21" from "t1"
    Then thread "t1" does not show "acme/app#21"
    And the MC finding "acme/app#21" for "t1" again does not link it

  @mc
  Scenario: A user can bring back an unlinked pull request the thread created
    Given pull request "acme/app#21" was linked to "t1" as one the thread created and then unlinked
    When the user links pull request "acme/app#21" to "t1"
    Then thread "t1" shows "acme/app#21" again

  @mc
  Scenario: The legacy single link follows the visible links
    Given pull request "acme/app#12" is the thread's legacy linked pull request
    When a client unlinks pull request "acme/app#12" from "t1"
    Then thread "t1" has no legacy linked pull request

  @mc
  Scenario: A legacy metadata update replaces the previous single link
    Given pull request "acme/app#12" is linked to "t1" through metadata
    When a client updates the metadata of "t1" with linked pull request "acme/app#14"
    Then thread "t1" lists "acme/app#14"
    And thread "t1" no longer lists "acme/app#12"

  @mc
  Scenario: A host sync updates a link's state without counting as activity
    Given pull request "acme/app#12" is linked to "t1"
    When the MC syncs the host state of "acme/app#12" as merged
    Then the link shows state merged
    And the thread's activity time is unchanged

  @mc
  Scenario: A host sync for a pull request that is no longer linked changes nothing
    When the MC syncs the host state of "acme/app#99" for "t1"
    Then no event is recorded

  # hal-c2#3225.
  @mc
  Scenario: An answer for a link that was removed and added back changes nothing on the new link
    Given the MC is waiting for the host to answer about "acme/app#20", linked to "t1"
    When "acme/app#20" is unlinked from "t1" and linked again before the host answers
    And the host's answer arrives and says merged
    Then the new link of "t1" to "acme/app#20" shows no state and "t1" is not settled
    And the MC's read of "acme/app#20" for the new link says merged, which the link then shows and "t1" is settled

  @mc
  Scenario: Branch discovery records the branch's pull request
    When the MC discovers pull request "acme/app#7" for the branch of "t1"
    Then thread "t1" records "acme/app#7" as its branch pull request

  @mc
  Scenario Outline: Branch discovery is refused when the thread changed first
    Given the MC started discovering the pull request for "t1"
    And <change> before discovery finished
    When the discovery result is applied
    Then the command fails with "Thread t1 changed before pull request discovery."

    Examples:
      | change                                      |
      | the thread's branch changed                  |
      | the thread's worktree changed                |
      | the project's workspace root changed         |
      | the thread's linked pull request changed     |

  @mc
  Scenario: Branch discovery is refused for an archived thread
    Given thread "t1" is archived
    When the MC applies a discovered pull request for "t1"
    Then the command fails with "Thread t1 is archived."

  @mc
  Scenario Outline: The MC looks for a branch's pull request when the thread changes
    When <trigger>
    Then the MC looks for the pull request of the branch of "t1"

    Examples:
      | trigger                                   |
      | "t1" is created                           |
      | "t1" is unarchived                        |
      | the branch or worktree of "t1" is changed |
      | the user un-settles "t1"                  |
      | a turn of "t1" ends                       |
      | a checkpoint of "t1" is captured          |
      | a minute passes                           |

  # A scratch MC on a copy of real data (`HAL_C2_MC_NO_AUTO_ACTIONS`) asks the
  # host nothing on its own: its minute sweep looks nothing up, while a thread
  # that changes is still looked up.
  @mc
  Scenario: An MC without automatic actions does not look for branch pull requests on its own
    Given the MC runs without automatic actions
    When a minute passes
    Then the MC does not look for the pull request of the branch of "t1"

  @mc
  Scenario: An MC without automatic actions still looks for a changed thread's branch pull request
    Given the MC runs without automatic actions
    When the branch or worktree of "t1" is changed
    Then the MC looks for the pull request of the branch of "t1"

  @mc
  Scenario: Threads on the same branch and worktree cost one branch look-up
    Given thread "t2" exists in "demo" on branch "feature/x" in the same worktree as "t1"
    When the MC looks for branch pull requests
    Then the host is asked about "feature/x" once
    And both "t1" and "t2" record the pull request it answered

  # A sweep reads the repository's open pull requests once and matches every branch
  # and head commit against them; a branch is asked about alone only when it shows
  # no open pull request.
  @mc
  Scenario: Threads in different worktrees of one repository share one read of it
    Given thread "t2" exists in "demo" on branch "feature/y" in a worktree of its own
    And "feature/y" has the open pull request "acme/app#8"
    When the MC looks for branch pull requests
    Then the open pull requests of "acme/app" are read once
    And neither "feature/x" nor "feature/y" is asked about on its own
    And "t1" records "acme/app#7" and "t2" records "acme/app#8" as their branch pull requests

  # Settled threads are otherwise left alone: threads/pull-request-links.feature.
  @mc
  Scenario: A settled thread with no branch pull request is looked up when the MC starts
    Given thread "t1" is settled and records no branch pull request
    And pull request "acme/app#7" exists for "feature/x"
    When the MC starts
    Then thread "t1" records "acme/app#7" as its branch pull request

  @mc
  Scenario: The start-up look-up for a settled thread gives up after five failures
    Given thread "t1" is settled and records no branch pull request
    And the host cannot be reached
    When the MC starts and five look-ups for "t1" have failed
    Then the MC no longer looks for the branch pull request of "t1" on its periodic sweep

  @mc
  Scenario: A pull request that belongs to another repository is not recorded
    Given the branch "feature/x" has a pull request in a repository that is not the one of "demo"
    When the MC looks for branch pull requests
    Then thread "t1" records no branch pull request

  @mc
  Scenario: A project that is not a recognised repository gets no branch look-up
    Given the folder of "demo" has no remote the MC recognises
    When the MC looks for branch pull requests
    Then the host is not asked about "feature/x"

  @mc
  Scenario: Discovery reads from the project folder when the worktree is gone
    Given thread "t1" is in a worktree that has been removed
    When the MC looks for branch pull requests
    Then the pull request of "feature/x" is looked up from the folder of "demo"

  # Upstream #24803: a worktree folder that was left without its .git sent the branch look-ups and
  # the auto-settle sweep to a folder git could not read, so they found nothing.
  @mc
  Scenario: Discovery reads from the project folder when the worktree folder is no checkout
    Given thread "t1" is in a worktree folder that still exists but no longer has a .git
    When the MC looks for branch pull requests
    Then the pull request of "feature/x" is looked up from the folder of "demo"
    And the auto-settle sweep reads the pull request of "t1" from the folder of "demo" too

  # A thread in the project folder shares its checkout, so a branch that stops
  # showing a pull request there says nothing about work that already landed.
  @mc
  Scenario Outline: A branch that stops showing a pull request keeps only finished ones
    Given thread "t1" has no worktree of its own and records "acme/app#7" as its branch pull request
    And "acme/app#7" is <state>
    When the MC looks for branch pull requests and finds none for "feature/x"
    Then thread "t1" <outcome>

    Examples:
      | state  | outcome                                              |
      | merged | still records "acme/app#7" as its branch pull request |
      | closed | still records "acme/app#7" as its branch pull request |
      | open   | records no branch pull request                       |

  # A summary read that fails (GitHub unreachable, rate limited) is no answer: the thread
  # keeps what it showed until GitHub says otherwise (hal-c2#2582).
  @mc
  Scenario Outline: A branch pull request GitHub cannot be asked about is kept
    Given thread "t1" has no worktree of its own and records "acme/app#7" as its branch pull request
    And "acme/app#7" is merged
    And GitHub <answer> about "acme/app#7"
    When the MC looks for branch pull requests and finds none for "feature/x"
    Then thread "t1" <outcome>

    Examples:
      | answer          | outcome                                              |
      | cannot be asked | still records "acme/app#7" as its branch pull request |
      | knows nothing   | records no branch pull request                       |

  # Upstream #20223: a finished pull request found automatically is kept only while the thread is
  # on its source branch; links the user made stay.
  @mc
  Scenario: A finished pull request of another branch is dropped when the thread's branch changes
    Given thread "t1" has no worktree of its own and records the merged "acme/app#7" of "feature/x" as its branch pull request
    And the user linked "acme/app#9" to "t1"
    When the folder of "t1" moves to "main" and the MC finds no branch pull request for "main"
    Then thread "t1" records no branch pull request
    And "acme/app#9" is still linked to "t1"

  @mc
  Scenario: A thread in its own worktree drops the branch pull request once the branch shows none
    Given thread "t1" is in its own worktree and records the merged "acme/app#7" as its branch pull request
    When the MC looks for branch pull requests and finds none for "feature/x"
    Then thread "t1" records no branch pull request

  @mc
  Scenario: A finished legacy link gives way to the branch's new open pull request
    Given thread "t1" has only the legacy single link, to the merged "acme/app#7"
    And a new pull request "acme/app#9" is open for "feature/x"
    When the MC looks for branch pull requests
    Then the linked pull request of "t1" is "acme/app#9"

  @mc
  Scenario: An open legacy link is not replaced by the branch's pull request
    Given thread "t1" has only the legacy single link, to the open "acme/app#7"
    And a new pull request "acme/app#9" is open for "feature/x"
    When the MC looks for branch pull requests
    Then the linked pull request of "t1" is still "acme/app#7"

  @mc
  Scenario Outline: A discovery result that went stale during the look-up is thrown away
    Given the MC found "acme/app#7" for the branch of "t1"
    And <change> before the result was recorded
    When the look-up finishes
    Then thread "t1" records no branch pull request from that look-up

    Examples:
      | change                                       |
      | the branch came to show another pull request |
      | "acme/app#7" changed state                   |
      | the folder of "demo" was changed             |
      | project "demo" was deleted                   |

  @mc
  Scenario: One branch look-up that fails does not stop the others
    Given thread "t2" exists in "demo" on branch "feature/y" with pull request "acme/app#8"
    And the look-up for "feature/x" fails
    When the MC looks for branch pull requests
    Then thread "t2" records "acme/app#8" as its branch pull request

  @mc
  Scenario: Threads sharing a pull request cost one host read per sweep
    Given pull request "acme/app#12" is linked to "t1" and to "t2"
    When the sync sweep runs
    Then the host is asked about "acme/app#12" once
    And both "t1" and "t2" show the state it answered

  @mc
  Scenario: A pull request linked to a thread is read without waiting for the next sweep
    When a client links pull request "acme/app#12" to "t1"
    Then the MC reads "acme/app#12" from the host and records its state on "t1"

  @mc
  Scenario Outline: Closed and settled pull requests are read on a slow cadence
    Given pull request "acme/app#12" is linked to "t1" and its last read said <state>
    And "t1" is <thread>
    When the sync sweep runs <after> after the last read
    Then the host <asked> about "acme/app#12"

    Examples:
      | state  | thread    | after      | asked          |
      | open   | active    | a minute   | is asked       |
      | open   | settled   | a minute   | is not asked   |
      | closed | active    | a minute   | is not asked   |
      | closed | active    | 15 minutes | is asked       |

  # Upstream #16762: a settled thread's links leave the sweep altogether. A link never
  # synced, or a read a client asks for, still goes.
  @mc
  Scenario Outline: A settled thread's pull requests are not read on the sweep
    Given pull request "acme/app#12" is linked to "t1" and <synced>
    And "t1" is settled
    When the sync sweep runs 15 minutes after the last read
    Then the host <asked> about "acme/app#12"

    Examples:
      | synced                         | asked        |
      | its last read said open        | is not asked |
      | it has never been read         | is asked     |

  @mc
  Scenario: A settled thread's pull request is still read when a client asks
    Given pull request "acme/app#12" is linked to the settled thread "t1"
    When a client asks to refresh "acme/app#12"
    Then the MC reads "acme/app#12" from the host

  @mc
  Scenario: Unsettling a thread brings its pull requests back to the sweep
    Given pull request "acme/app#12" is linked to the settled thread "t1"
    When the user unsettles "t1"
    And the sync sweep runs
    Then the host is asked about "acme/app#12"

  # Without automatic actions the minute sweep reads nothing; a link that
  # appears and a client's refresh still go.
  @mc
  Scenario: An MC without automatic actions does not poll its pull requests
    Given the MC runs without automatic actions
    And pull request "acme/app#12" is linked to "t1" and its last read said open
    When the sync timer fires a minute after the last read
    Then the host is not asked about "acme/app#12"

  @mc
  Scenario: An MC without automatic actions still reads a pull request linked to a thread
    Given the MC runs without automatic actions
    When a client links pull request "acme/app#12" to "t1"
    Then the MC reads "acme/app#12" from the host and records its state on "t1"

  @mc
  Scenario: An MC without automatic actions still reads a pull request a client refreshes
    Given the MC runs without automatic actions
    And pull request "acme/app#12" is linked to "t1" and its last read said open
    When a client asks to refresh "acme/app#12"
    Then the MC reads "acme/app#12" from the host

  # Upstream #16761: a read anywhere that sees the state change syncs the link at
  # once; the minute sweep is only the fallback.
  # Upstream #17148: same change as #16761.
  @mc
  Scenario Outline: A pull request state seen by any read syncs the thread's link at once
    Given pull request "acme/app#12" is linked to "t1" and its last read said open
    When <read> sees "acme/app#12" merged
    Then "t1" shows "acme/app#12" as merged without waiting for the sweep
    And "t1" settles if merge settling is on

    Examples:
      | read                                         |
      | a client opening the pull request's details |
      | a branch status look-up                      |

  @mc
  Scenario: A late read cannot unmerge a pull request
    Given "t1" shows "acme/app#12" as merged
    When a read that started before the merge answers that "acme/app#12" is open
    Then "t1" still shows "acme/app#12" as merged

  @mc
  Scenario: A closed pull request that was reopened is noticed
    Given pull request "acme/app#12" is linked to "t1" and its last read said closed
    And "acme/app#12" was reopened on the host
    When the sync sweep runs 15 minutes after the last read
    Then thread "t1" shows "acme/app#12" as open

  # Upstream #30071: closed links on unsettled threads were read every 15 minutes for as long as
  # the thread stayed unsettled. The "closed | active | 15 minutes" row above and the sweep in
  # "A closed pull request that was reopened is noticed" hold for links closed under a day ago.
  @mc
  Scenario Outline: A pull request closed over a day ago leaves the sweep
    Given pull request "acme/app#12" is linked to the active thread "t1" and its last read said closed <when>
    When the sync sweep runs 15 minutes after the last read
    Then the host <asked> about "acme/app#12"

    Examples:
      | when                       | asked        |
      | 8 days ago                 | is not asked |
      | an hour ago                | is asked     |
      | without saying when        | is asked     |

  # Upstream #30071: a reopened pull request is still picked up once it has left the sweep.
  @mc
  Scenario Outline: A pull request that left the sweep is read again when something asks
    Given pull request "acme/app#12" is linked to "t1" and its last read said closed 8 days ago
    When <what>
    Then the MC reads "acme/app#12" from the host

    Examples:
      | what                                                        |
      | a client asks to refresh "acme/app#12"                      |
      | a branch status look-up sees "acme/app#12" open             |
      | the user closes or merges "acme/app#12" from HAL-C2         |

  @mc
  Scenario: Archived threads' pull requests are not read
    Given pull request "acme/app#12" is linked only to the archived thread "t1"
    When the sync sweep runs
    Then the host is not asked about "acme/app#12"

  @mc
  Scenario: A host that cannot be reached leaves the last known state in place
    Given pull request "acme/app#12" is linked to "t1" with the state "open"
    And the host cannot be reached
    When the sync sweep runs
    Then thread "t1" still shows "acme/app#12" as open
    And no event is recorded
    And the sweep goes on to the other linked pull requests

  # Upstream #18854: sync read a pull request linked in several projects through the first
  # project's checkout; reads are now per project and each failed project retries on its own.
  @mc
  Scenario: A pull request linked in two projects is read through each of them
    Given pull request "acme/app#12" is linked to "t1" in project "app" and to "t2" in project "app-fork"
    And "acme/app#12" changed state on the host
    And the host cannot be reached through the checkout of "app"
    When the sync sweep runs
    Then thread "t2" shows the new state of "acme/app#12"
    And "acme/app#12" is read again through "app" on the next sweep

  @mc
  Scenario: A stack the host failed to report is asked for again on the next sweep
    Given pull request "acme/app#12" changed state on the host
    And the host answers the state of "acme/app#12" but fails to report its stack
    When the sync sweep runs
    Then thread "t1" has not recorded the new state
    When the host recovers and the sync sweep runs again
    Then thread "t1" shows the new state and the layers of the stack

  @mc
  Scenario: A refresh asked for during a host read is not lost
    Given the MC is reading "acme/app#12" from the host
    When a client asks to refresh "acme/app#12"
    And the read in flight finishes
    Then the next sweep reads "acme/app#12" again, even if its last read was a minute ago

  @mc
  Scenario: Asking which threads are linked to a pull request lists live and archived ones
    Given pull request "acme/app#12" on "github.com" is linked to thread "t1"
    And pull request "acme/app#12" on "github.com" is linked to the archived thread "t2"
    And thread "t3" was deleted and still carries a link to "acme/app#12"
    When a client asks which threads are linked to "acme/app#12" on "github.com"
    Then "t1" and "t2" are listed
    And "t3" is not listed

  @mc
  Scenario: Linked threads are listed most recently updated first
    Given "t1" and "t2" are both linked to pull request "acme/app#12"
    And "t2" was updated more recently than "t1"
    When a client asks which threads are linked to "acme/app#12"
    Then "t2" comes before "t1"

  @mc
  Scenario Outline: A pull request is told apart from lookalikes in other places
    Given thread "t9" is linked to a pull request <other>
    When a client asks which threads are linked to pull request 12 of "acme/app" on "github.com"
    Then "t9" is not listed

    Examples:
      | other                                      |
      | numbered 13 in "acme/app" on "github.com"  |
      | numbered 12 in "acme/web" on "github.com"  |
      | numbered 12 in "acme/app" on "gitlab.com"  |
      | numbered 12 in "acme/app" on "forge.test:4000" |

  @mc
  Scenario: A stack layer the user dismissed from a thread does not make the thread linked
    Given pull request "acme/app#12" is a layer of the stack of "t1"
    And the user dismissed it from "t1"
    When a client asks which threads are linked to "acme/app#12"
    Then "t1" is not listed

  @mc
  Scenario: A thread that only has the legacy single link is still listed
    Given thread "t1" carries only the legacy single link to "acme/app#12"
    When a client asks which threads are linked to "acme/app#12" on "github.com"
    Then "t1" is listed

  @mc
  Scenario: Linked threads that cannot be read are reported
    Given the MC cannot read its thread records
    When a client asks which threads are linked to "acme/app#12"
    Then the request fails with "Could not load linked threads."

  @mc
  Scenario Outline: A reference tied to a checkout gets the host it belongs to
    Given the project's checkout is on <provider>
    When a client names pull request <number> of "<repository>" <host>
    Then the pull request is identified as number <number> of "<identified>" on "<identified host>"

    Examples:
      | provider     | number | repository | host                        | identified               | identified host |
      | GitHub       | 7      | acme/web   | without a host              | acme/web                 | github.com      |
      | GitHub       | 7      | acme/web   | on "gitlab.com"             | acme/web                 | gitlab.com      |
      | Azure DevOps | 7      | web        | without a host              | org/project/_git/web     | dev.azure.com   |

  @mc
  Scenario Outline: An Azure DevOps reference only names the checkout's own repository
    Given the project's checkout is the Azure DevOps repository "web" of "org/project"
    When a client names pull request 7 of "<repository>" <host>
    Then the pull request is not identified

    Examples:
      | repository | host                      |
      | other      | without a host            |
      | web        | on "unrelated.test"       |

  @mc
  Scenario Outline: Every spelling of an Azure DevOps host names the same pull request
    Given the project's checkout was cloned from "<remote>"
    When a client names pull request 7 of "web"
    Then the pull request is identified as number 7 of "org/project/_git/web" on "dev.azure.com"

    Examples:
      | remote                                                         |
      | https://dev.azure.com/org/project/_git/web                     |
      | git@ssh.dev.azure.com:v3/org/project/web                       |
      | org@vs-ssh.visualstudio.com:v3/org/project/web                 |
      | https://org.visualstudio.com/defaultcollection/project/_git/web |

  # Upstream #14626: Azure DevOps Server pull request links on a self-hosted host were refused; they
  # are linked by their /_git/<repo>/pullrequest/<n> path, keeping the host's port.
  @mc @priority-low
  Scenario: A pull request on a self-hosted Azure DevOps Server can be linked
    Given the project's checkout was cloned from "https://devops.acme.test:8443/tfs/acme/shop/_git/web"
    When a client links "https://devops.acme.test:8443/tfs/acme/shop/_git/web/pullrequest/7"
    Then pull request 7 of "web" on "devops.acme.test:8443" is linked to the thread
    And naming pull request 7 of "web" links that same pull request

  # Upstream #13689: a turn that adds a remote must not leave its pull request unlinked until a
  # cached repository identity expires.
  @mc
  Scenario: A pull request opened in a turn that added the remote is linked when the turn ends
    Given the thread's project had no remote when the turn started
    When the turn adds the remote "origin" and opens a pull request for its branch
    Then the pull request is linked to the thread when the turn ends

  # Upstream #33752: one finished turn looked up the thread's pull request several times.
  @backlog @mc @priority-low
  Scenario: A finished turn looks up its pull request once
    Given the thread's branch has a pull request
    When a turn finishes
    Then the MC looks up the pull request once
  # Upstream #33548: watched pull requests noticed a push, review, merge or conflict only at the next
  # sweep; GitHub's event stream now reports them as they happen.
  @backlog @mc @plugin-github
  Scenario: A watched GitHub pull request is read again as soon as GitHub reports a change
    Given the user is signed in to GitHub through the app and watches pull request 42
    When a review is submitted on pull request 42
    Then the MC reads pull request 42 again without waiting for the sweep
    And a pull request on a host that reports no events is still read on the sweep

  # Upstream #22861: a worktree cut from a non-default base such as "dev" tracked "origin/dev" and
  # showed the newest merged "dev" release pull request, though the branch had none.
  @mc
  Scenario: A worktree cut from a non-default base is not given the base's pull request
    Given "feature/cart" was cut from "dev" and tracks "origin/dev"
    And "dev" has a merged pull request into "main"
    When the environment looks for pull requests
    Then "feature/cart" is not linked to the pull request of "dev"
  # Upstream #34218: a new thread on a long-lived branch took a pull request of that branch that
  # was merged or closed before the thread existed. A thread checked out from a finished pull
  # request keeps it.
  @mc @priority-high
  Scenario Outline: A new thread takes a finished pull request of its branch only when it checked it out
    Given pull request "acme/app#12" of branch "develop" was <state> before the thread was created
    When a thread is created on "develop" <how>
    Then pull request "acme/app#12" <linked> linked to the thread

    Examples:
      | state  | how                                 | linked |
      | merged | from the branch                     | is not |
      | closed | from the branch                     | is not |
      | merged | by checking out "acme/app#12"       | is     |

  # Upstream #17800: a pull request the host said was missing was read on every one-minute sweep.
  @mc
  Scenario: A pull request the host says is missing is read again only every 15 minutes
    Given pull request "acme/app#12" is linked to an active thread and its last read said it is missing
    When the sync sweep runs a minute after the last read
    Then the host is not asked about "acme/app#12"
    When the sync sweep runs 15 minutes after the last read
    Then the host is asked about "acme/app#12"
    And a read a client asks for reaches the host at once

  # Upstream #35709: watched GitHub pull requests react when a check suite completes.
  @backlog @mc @shared @plugin-github
  Scenario: A completed GitHub check suite refreshes a watched pull request
    When GitHub reports a completed check suite on the watched head commit
    Then the MC refreshes the checks for the agent and open clients before the next sweep

  # Upstream #36309: a feature branch does not inherit the fork's main pull request.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: A feature branch does not inherit the fork's main pull request
    Given a feature branch tracks the fork's main branch which has an open pull request
    When the user views the feature branch
    Then the thread does not claim the main branch's pull request

  # Upstream #32042: threads show the new branch's pull request after a branch switch.
  @backlog-desktop @backlog-mobile @mc @shared
  Scenario: Visiting during branch discovery still shows the new pull request
    Given a thread switched branches and the MC is looking up the new branch's pull request
    When the user visits the thread before the lookup returns
    Then the new branch's open pull request appears without waiting for a periodic refresh

  # Upstream #36901: PR sync backs off links on hosts it cannot read.
  @mc @plugin-github
  Scenario: An unreadable pull request waits for the slower refresh interval
    Given the host reported a linked pull request as unavailable
    When another routine sync runs within 15 minutes
    Then the MC skips that pull request

  # Upstream #31969: a link whose host read kept failing for any reason was read every minute for good.
  @mc @backlog
  Scenario: A linked pull request whose reads keep failing is read less and less often
    Given "t1" links a pull request in a project that does not exist on its host
    When every read of it fails
    Then it is read again after 1, 2, 4 and 8 minutes and then every 15 minutes
    And a read a client asks for reaches the host at once without restarting the waits
    And the first read that succeeds puts it back on the usual schedule

  # Upstream #24099: warm periodic PR sync re-read git state every minute for threads whose linked PR was already merged or closed with automatic settlement off.
  @mc
  Scenario: Periodic PR sync does not re-read git state for already merged or closed pull requests
    Given a thread has a saved linked pull request that is already merged or closed
    And automatic merge settlement is disabled
    When periodic background pull request sync runs
    Then the MC reuses the cached terminal pull request state without repeatedly inspecting git state

  # Upstream #38856: the minute's sweep took every slot of the host's command-line tool, and a pull
  # request the user opened waited behind all of it.
  @mc @backlog
  Scenario: The background refresh of pull requests does not hold up one the user opens
    Given 25 linked GitLab merge requests are due for a refresh and glab answers each after a second
    When the refresh is under way and the user opens a merge request
    Then that merge request is read before the rest of the refresh
