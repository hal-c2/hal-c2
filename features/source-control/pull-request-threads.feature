# Sources:
#   https://github.com/pingdotgg/t3code/pull/39557
#   https://github.com/pingdotgg/t3code/pull/38926
#   https://github.com/pingdotgg/t3code/pull/39554
#   https://github.com/pingdotgg/t3code/pull/37638
#   https://github.com/pingdotgg/t3code/pull/38854
#   https://github.com/pingdotgg/t3code/pull/38294
#   https://github.com/pingdotgg/t3code/pull/35768
#   https://github.com/pingdotgg/t3code/pull/33214
#   https://github.com/pingdotgg/t3code/pull/33389
#   https://github.com/pingdotgg/t3code/pull/27853
#   https://github.com/pingdotgg/t3code/pull/29867
#   https://github.com/pingdotgg/t3code/pull/29791
#   https://github.com/pingdotgg/t3code/pull/29595
#   https://github.com/pingdotgg/t3code/pull/23848
#   https://github.com/pingdotgg/t3code/pull/25052
#   https://github.com/pingdotgg/t3code/pull/24738
#   https://github.com/pingdotgg/t3code/pull/18823
#   https://github.com/pingdotgg/t3code/pull/19801
#   https://github.com/pingdotgg/t3code/pull/24808
#   https://github.com/pingdotgg/t3code/pull/20533
#   https://github.com/pingdotgg/t3code/pull/15007
#   https://github.com/pingdotgg/t3code/pull/18432
#   https://github.com/pingdotgg/t3code/pull/18413
#   https://github.com/pingdotgg/t3code/pull/18407
#   https://github.com/pingdotgg/t3code/pull/21250
#   https://github.com/pingdotgg/t3code/pull/18408
#   https://github.com/pingdotgg/t3code/pull/17725
#   https://github.com/pingdotgg/t3code/pull/20160
#   https://github.com/pingdotgg/t3code/pull/15946
#   https://github.com/pingdotgg/t3code/pull/17167
#   https://github.com/pingdotgg/t3code/pull/17635
#   https://github.com/pingdotgg/t3code/pull/16627
#   https://github.com/pingdotgg/t3code/pull/16612
#   https://github.com/pingdotgg/t3code/pull/14918
#   https://github.com/pingdotgg/t3code/pull/15415
#   https://github.com/pingdotgg/t3code/pull/15804
#   https://github.com/pingdotgg/t3code/pull/16002
#   https://github.com/pingdotgg/t3code/pull/16095
#   https://github.com/pingdotgg/t3code/pull/16203
#   https://github.com/pingdotgg/t3code/pull/16204
#   https://github.com/pingdotgg/t3code/pull/16208
#   https://github.com/pingdotgg/t3code/pull/16235
#   https://github.com/pingdotgg/t3code/pull/16270
#   https://github.com/pingdotgg/t3code/pull/13061
#   https://github.com/pingdotgg/t3code/pull/13211
#   docs/user/source-control.md (Linked pull requests)
#   packages/contracts/src/git.ts (GitResolvePullRequestInput, GitPreparePullRequestThreadInput, GitPreparePullRequestThreadResult)
#   packages/contracts/src/rpc.ts (git.resolvePullRequest, git.preparePullRequestThread, pullRequests.linkedThreads, pullRequests.preview)
#   packages/contracts/src/orchestrationV2.ts (thread.pull-request.link, thread.pull-request.unlink, thread.pull-request-link.sync, thread.pull-request-synced)
#   apps/server-ex/lib/hal_c2/pull_requests/checkout.ex
#   apps/server-ex/lib/hal_c2/pull_requests/discovery.ex
#   apps/server-ex/lib/hal_c2/pull_requests/opened.ex (pull requests a thread's command created, or headed by its worktree's commit)
#   apps/server-ex/lib/hal_c2/orchestration/turn_writer.ex (finish_item)
#   apps/server-ex/lib/hal_c2/pull_requests/sync.ex
#   apps/server-ex/lib/hal_c2/mcp/tools/pull_requests.ex (link_pull_request, unlink_pull_request, list_thread_pull_requests)
#   apps/server-ex/lib/hal_c2/orchestration.ex (thread.pull-request.link)
#   apps/web/src/components/PullRequestThreadDialog.tsx
#   apps/web/src/components/PullRequestContextDetails.tsx
#   apps/web/src/components/pullRequest/LinkPullRequestDialog.tsx
#   apps/web/src/components/pullRequest/PullRequestLinkPreview.tsx
#   apps/web/src/lib/openPullRequestLink.ts, openPullRequestLink.test.ts (modifier click, lookalike hosts, issue-route numbers)
#   apps/server/src/pullRequest/PullRequestService.ts (preview, previewFields)
#   apps/web/src/components/pullRequest/pullRequestLinkContextMenu.ts
#   apps/web/src/pullRequestReference.ts (pasted references and checkout commands)
#   apps/web/src/components/pullRequest/PullRequestThreadLinks.tsx
#   apps/web/src/components/pullRequest/PullRequestStackPopover.tsx
#   packages/qml/HalC2/Bricks/Composer.qml (open pull request)
#   apps/desktop-qt/src/native/ThreadPullRequests.cpp (the right panel's Pull requests tab)
#   packages/qml/HalC2/Bricks/PullRequestsPanel.qml
#   apps/desktop-qt/tests/native/features/PullRequestSteps.cpp
#   apps/web/src/components/pullRequest/ThreadPullRequestsPanel.tsx
#   apps/tui/src/features.backlog.test.ts (pull request checkout)
#   apps/server/src/git/GitManager.ts (preparePullRequestThread, reused worktrees, fork remotes)
#   apps/server/src/vcs/GitVcsDriverCore.ts (refreshCheckedOutBranch, ensureRemote)
#   apps/server/src/sourceControl/gitHubPullRequests.ts, gitLabMergeRequests.ts, bitbucketPullRequests.ts, forgejoPullRequests.ts (cross-repository detection)
#   apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (checkoutChangeRequest, listChangeRequests, createChangeRequest)
#   https://github.com/pingdotgg/t3code/pull/15057
#   https://github.com/pingdotgg/t3code/pull/15061
#   https://github.com/pingdotgg/t3code/pull/14242
#   https://github.com/pingdotgg/t3code/pull/22022
#   https://github.com/pingdotgg/t3code/pull/29892
#   https://github.com/pingdotgg/t3code/pull/29763
#   https://github.com/pingdotgg/t3code/pull/29170
#   https://github.com/pingdotgg/t3code/pull/24674

@plugin-github @plugin-forgejo
Feature: Threads that work on or link pull requests
  A thread can start from a pull request, checked out locally or in its own worktree,
  and any thread can link the pull requests it relates to and keep them current.

  Background:
    Given a connected environment with the GitHub project "acme/shop"

  @mc
  Scenario Outline: A pull request can be named in several ways
    When the user asks to work on the pull request <reference>
    Then pull request 42 of "acme/shop" is resolved with its title, branches and state

    Examples:
      | reference                                 |
      | 42                                        |
      | #42                                       |
      | https://github.com/acme/shop/pull/42      |

  # Upstream #25052: a Bitbucket pull request link was looked up in the checkout's repository, not the link's.
  @mc
  Scenario: A Bitbucket pull request link names the repository it is looked up in
    Given the project's checkout is the Bitbucket repository "acme/shop"
    When the user asks to work on the pull request "https://bitbucket.org/acme/other/pull-requests/42"
    Then pull request 42 of "acme/other" is resolved, not pull request 42 of "acme/shop"
    And checking it out fetches it from "acme/other"

  @mc
  Scenario: A pull request that does not exist
    When the user asks to work on the pull request 9999
    Then the user is told the pull request was not found

  @mc
  Scenario: Working on a pull request in the local checkout
    When the user starts a thread on pull request 42 in the local checkout
    Then the project's checkout switches to the pull request's branch
    And the new thread is linked to pull request 42

  @mc
  Scenario: Working on a pull request in its own worktree
    When the user starts a thread on pull request 42 in a new worktree
    Then the pull request's head is fetched into a worktree of its own
    And the new thread works in that worktree

  @mc
  Scenario: A pull request from a fork gets a branch of its own
    Given pull request 42 comes from the fork branch "tax"
    When the user starts a thread on pull request 42 in a new worktree
    Then the worktree is on the branch "hal-c2/pr-42/tax" with no upstream

  # Legacy: apps/server/src/sourceControl/gitHubPullRequests.ts, gitLabMergeRequests.ts, bitbucketPullRequests.ts, forgejoPullRequests.ts (isCrossRepository)
  @mc
  Scenario Outline: Each host tells a pull request from another repository in its own way
    Given a pull request on <host> where <given>
    When the user starts a thread on it
    Then it is treated as <treated>

    Examples:
      | host      | given                                                                       | treated                      |
      | GitHub    | the host says it comes from another repository                              | from another repository      |
      | GitLab    | the source and target projects have different ids                           | from another repository      |
      | GitLab    | no ids are given and the source and target paths differ only in case        | from the same repository     |
      | GitLab    | no ids are given and the source and target paths differ                     | from another repository      |
      | Bitbucket | the source and destination repositories have different full names           | from another repository      |
      | Forgejo   | the head and base repositories have different full names                    | from another repository      |
      | Forgejo   | the source repository was deleted                                           | from the same repository     |
      | Bitbucket | the source repository was deleted                                           | from the same repository     |

  # Legacy: apps/server/src/sourceControl/GitHubCli.ts (older gh without headRepositoryOwner)
  @mc
  Scenario: An older GitHub CLI that names only the source repository's owner and name still gives its full name
    Given the GitHub CLI answers with the source repository's name and its owner's login but no full name
    When the user starts a thread on a pull request from that repository
    Then the source repository is taken as "owner/name"

  @mc
  Scenario: An existing worktree for the pull request is reused
    Given a worktree for pull request 42 exists with local commits
    When the user starts a thread on pull request 42 in a new worktree
    Then the existing worktree is reused
    And the user is told the checkout is not on the pull request's head

  # Upstream #18407: the pull request's branch is looked up by name through every page of
  # local branches, not only the first hundred.
  @backlog @mc @priority-low
  Scenario: An existing pull request worktree is found among many branches
    Given the repository has 500 local branches
    And a worktree for pull request 42 exists on a branch that sorts after the first hundred
    When the user starts a thread on pull request 42 in a new worktree
    Then the existing worktree is reused

  @mc
  Scenario: A pull request branch already in the main checkout cannot get a worktree
    Given the main checkout is on pull request 42's branch
    When the user starts a thread on pull request 42 in a new worktree
    Then the user is told to use the local checkout or switch the main checkout off that branch

  @mc
  Scenario: Pull request worktrees do not run the setup script
    Given "acme/shop" has a setup script for new worktrees
    When the user starts a thread on pull request 42 in a new worktree
    Then the setup script does not run

  # Legacy: apps/server/src/git/GitManager.ts (reuseExistingWorktree), GitVcsDriverCore.ts (refreshCheckedOutBranch)
  @mc
  Scenario: A reused pull request worktree that holds nothing of its own follows the pull request
    Given a worktree for pull request 42 exists with no changes or commits of its own
    And the pull request has since received new commits
    When the user starts a thread on pull request 42 in a new worktree
    Then the existing worktree is moved onto the pull request's newest commit
    And the user is not told the checkout is behind

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (refreshCheckedOutBranch: rewritten head)
  @mc
  Scenario: A pull request that was rewritten is taken by a worktree that holds nothing of its own
    Given a worktree for pull request 42 exists with no changes or commits of its own
    And the pull request's author has since rebased it and pushed over the old commits
    When the user starts a thread on pull request 42 in a new worktree
    Then the existing worktree is moved onto the rewritten head
    And the commit it was on can still be found afterwards

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (refreshCheckedOutBranch), GitManager.ts (reuseExistingWorktree)
  @mc
  Scenario Outline: A reused pull request worktree is left as it is when moving it could lose work
    Given a worktree for pull request 42 exists and <state>
    When the user starts a thread on pull request 42 in a new worktree
    Then the existing worktree is handed back unchanged
    And the user is told the checkout is not on the pull request's head

    Examples:
      | state                                                                              |
      | it has uncommitted changes and the pull request has new commits                    |
      | it has commits of its own and the pull request was rewritten                       |
      | the host cannot say what the pull request's head is and the branch was cut from another branch |

  # Upstream #18413: the reused branch's upstream and tracking refs are no longer rewritten to the fork.
  # Legacy: apps/server/src/git/GitManager.ts (reuseExistingWorktree: findLocalHeadBranch)
  @mc
  Scenario: A branch that only shares a fork pull request's branch name is left alone
    Given pull request 42 comes from the fork branch "main"
    And the user's own "main" is checked out in another worktree
    When the user starts a thread on pull request 42 in a new worktree
    Then the user's "main" worktree is not changed
    And the thread is told the checkout is not on the pull request's head

  # Legacy: apps/server/src/git/GitManager.ts (configurePullRequestHeadUpstream, ensureRemote)
  @mc
  Scenario: A pull request branch follows the pull request's own branch so a push lands on it
    Given pull request 42 comes from the fork "sam/shop" branch "tax"
    When the user starts a thread on pull request 42 in a new worktree
    Then the checkout gets a remote for "sam/shop" named after its owner
    And the branch follows "tax" on that remote

  # Legacy: apps/server/src/git/GitManager.ts (shouldPreferSshRemote)
  @mc
  Scenario Outline: A fork is added the way the project's own remote is reached
    Given the project's "origin" is reached over <protocol>
    And pull request 42 comes from the fork "sam/shop"
    When the user starts a thread on pull request 42 in a new worktree
    Then the fork's remote is added with its <protocol> address

    Examples:
      | protocol |
      | ssh      |
      | https    |

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (ensureRemote)
  @mc
  Scenario: A fork the checkout already has a remote for is not added a second time
    Given the checkout already has a remote "sam-fork" for the address of "sam/shop"
    When the user starts a thread on pull request 42 from "sam/shop" in a new worktree
    Then "sam-fork" is used
    And no further remote is added

  # Legacy: apps/server/src/vcs/GitVcsDriverCore.ts (ensureRemote: preferredName collisions)
  @mc
  Scenario: A remote already named after the fork's owner but pointing elsewhere gets a numbered name
    Given the checkout has a remote "sam" that points at another repository
    When the user starts a thread on pull request 42 from "sam/shop" in a new worktree
    Then the fork is added as the remote "sam-1"
    And the existing "sam" remote is not changed

  # Legacy: apps/server/src/git/GitManager.ts (materializePullRequestHeadBranch)
  @mc
  Scenario: A fork that cannot be fetched falls back to the pull request's own ref
    Given pull request 42 comes from the fork "sam/shop" and the fork cannot be fetched from
    When the user starts a thread on pull request 42 in a new worktree
    Then the pull request's head is fetched from the host's own pull request ref instead
    And the thread starts in a worktree on it

  # Legacy: apps/server/src/git/GitManager.ts (GitPullRequestMaterializationError)
  @mc
  Scenario: A pull request that cannot be fetched either way names both failures
    Given pull request 42 comes from the fork "sam/shop"
    And neither the fork nor the host's pull request ref can be fetched
    When the user starts a thread on pull request 42 in a new worktree
    Then the thread is not prepared
    And the user is told that both fetches failed for pull request 42

  # Upstream #15007: a failed checkout showed no reason, or the reason of the attempt before.
  @backlog @desktop
  Scenario: A failed pull request checkout says why this attempt failed
    Given starting a thread on pull request 42 in a new worktree failed because its branch is checked out elsewhere
    When the user tries again and it fails because the fetch was refused
    Then the user is told the fetch was refused, with what to do about it
    And not the reason the first attempt failed

  # Upstream #39554: the last error stayed when another pull request was chosen.
  @backlog @desktop
  Scenario: A checkout's failure is shown only with the pull request it belongs to
    Given checking out pull request 42 failed and the user is told why
    When the user enters pull request 43 instead
    Then the failure of 42 is no longer shown
    And a checkout of 42 that fails only after that is not shown with 43 either

  # Upstream #17725: Azure DevOps publishes only refs/pull/<n>/merge, never a head ref.
  @mc @priority-low
  Scenario: An Azure DevOps pull request from the same repository is checked out by its branch
    Given open Azure DevOps pull request 42 comes from the branch "feature/azure-checkout" of the checkout's own repository
    When the user starts a thread on pull request 42 in a new worktree
    Then "feature/azure-checkout" is fetched from the checkout's remote
    And the thread starts in a worktree on the pull request's head that follows "origin/feature/azure-checkout"

  @mc @priority-low
  Scenario: An Azure DevOps pull request from the same repository is checked out by its branch in the local checkout
    Given open Azure DevOps pull request 42 comes from the branch "feature/azure-checkout" of the checkout's own repository
    When the user starts a thread on pull request 42 in the local checkout
    Then "feature/azure-checkout" is fetched from the checkout's remote
    And the thread starts in the project's checkout on the pull request's head

  @mc @priority-low
  Scenario: An Azure DevOps checkout keeps the commits of a branch the checkout already has
    Given open Azure DevOps pull request 42 comes from the branch "feature/azure-checkout" of the checkout's own repository
    And the checkout already has "feature/azure-checkout" with a commit of its own
    When the user starts a thread on pull request 42 in the local checkout
    Then the checkout is on "feature/azure-checkout" with that commit
    And the user is told the checkout is not on the pull request's head

  @mc @priority-low
  Scenario Outline: An Azure DevOps pull request is not checked out from a branch that only shares its name
    Given Azure DevOps pull request 42 <origin>
    And the checkout's remote has a branch of the same name
    When the user starts a thread on pull request 42 in <place>
    Then that branch is not fetched in place of the pull request

    Examples:
      | origin                                                 | place              |
      | comes from a fork                                      | a new worktree     |
      | belongs to another repository of the same organization | a new worktree     |
      | comes from a fork                                      | the local checkout |
      | belongs to another repository of the same organization | the local checkout |

  # Legacy: apps/server/src/git/GitManager.ts (configurePullRequestHeadUpstream: Effect.catch logs)
  @mc
  Scenario: A pull request thread is still prepared when its branch cannot be set to follow the remote
    Given the remote cannot be reached when the branch is about to be set to follow it
    When the user starts a thread on pull request 42 in the local checkout
    Then the checkout is on the pull request's branch
    And the thread is prepared without an upstream

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (checkoutChangeRequest, fj)
  @mc
  Scenario Outline: A Forgejo pull request is checked out from the server's own pull request ref
    Given the Forgejo CLI is signed in and the checkout's remote is reached over <protocol>
    And <branch state>
    When the user starts a thread on Forgejo pull request 42 in the local checkout
    Then pull request 42's head is fetched from the repository's <protocol> address
    And the checkout is on <result>

    Examples:
      | protocol | branch state                      | result                                         |
      | HTTPS    | the checkout has no "pulls/42"    | a new branch "pulls/42" at the fetched head    |
      | SSH      | the checkout has no "pulls/42"    | a new branch "pulls/42" at the fetched head    |
      | HTTPS    | the checkout has a "pulls/42"     | the existing branch "pulls/42"                 |

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (checkoutChangeRequest, force: reset --keep)
  @mc
  Scenario: A forced Forgejo checkout brings the branch to the pull request's head and keeps uncommitted files
    Given the checkout has a branch "pulls/42" behind pull request 42's head and an uncommitted file
    When the user starts a thread on Forgejo pull request 42 in the local checkout forcing the update
    Then the branch is at pull request 42's head
    And the uncommitted file is still there

  @mc
  Scenario: A Forgejo response cannot turn the preserving reset into a hard reset
    Given Forgejo reports pull request 42's head SHA as "--hard"
    And the checkout has a branch "pulls/42" behind pull request 42's head and an uncommitted file
    When the user starts a thread on Forgejo pull request 42 in the local checkout forcing the update
    Then the user is told the Forgejo pull request head SHA is invalid
    And the uncommitted file is still there
    And the thread is not prepared

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (getPull: number from a reference)
  @mc
  Scenario: A Forgejo reference with no pull request number is refused
    When the user starts a thread on the Forgejo reference "acme/shop"
    Then the user is told to specify a pull request number or Forgejo pull request URL

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (listChangeRequests)
  @mc
  Scenario: Forgejo pull requests of a branch are read newest first until enough are found
    Given the branch "feature/tax" has pull requests on Forgejo among 120 others
    When the MC lists the pull requests of "feature/tax" asking for none in particular
    Then pull requests are read 50 at a time, the most recently updated first
    And only those whose head is "feature/tax" are kept, up to 20
    And reading stops when a page comes back empty

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (listChangeRequests: state merged asks closed)
  @mc
  Scenario Outline: Forgejo has no merged list so merged pull requests are picked out of the closed ones
    Given the branch "feature/tax" has one merged and one closed pull request on Forgejo
    When the MC lists the <state> pull requests of "feature/tax"
    Then only <returned> is returned

    Examples:
      | state  | returned                  |
      | merged | the merged pull request   |
      | closed | the closed pull request   |

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (createChangeRequest)
  @mc
  Scenario: A Forgejo pull request from a fork is opened against the repository it targets
    Given the branch "tax" lives in the fork "sam/shop" of "acme/shop"
    When the user opens a pull request from it on Forgejo
    Then the pull request is created in "acme/shop" with the head "sam:tax"

  # Legacy: apps/server/src/sourceControl/ForgejoSourceControlProvider.ts (createChangeRequest: the existing pull request)
  @mc
  Scenario: Another fork's pull request from a branch of the same name is not taken for this one
    Given "kim/shop" has an open pull request from its own branch "tax"
    And the branch "tax" lives in the fork "sam/shop" of "acme/shop"
    When the user opens a pull request from it on Forgejo
    Then the pull request is created in "acme/shop" with the head "sam:tax"

  @desktop @mobile @tui
  Scenario: Starting a pull request thread from a pasted link
    When the user pastes "https://github.com/acme/shop/pull/42" to start a pull request thread
    Then the user sees the pull request's title and branches before choosing local or worktree

  @desktop
  Scenario Outline: A pull request can be pasted as its host's link or checkout command
    When the user pastes "<reference>" to start a pull request thread
    Then the pull request number is read as <number>

    Examples:
      | reference                                                     | number |
      | https://gitlab.com/acme/shop/-/merge_requests/7               | 7      |
      | https://codeberg.org/acme/shop/pulls/7                        | 7      |
      | https://dev.azure.com/acme/shop/_git/web/pullrequest/7        | 7      |
      | https://acme.visualstudio.com/shop/_git/web/pullrequest/7     | 7      |
      | gh pr checkout 7                                              | 7      |
      | glab mr checkout 7                                            | 7      |
      | tea pr checkout 7                                             | 7      |
      | az repos pr checkout --id 7                                   | 7      |
  # Upstream #23848: self-hosted GitLab links were refused unless the host said "gitlab" and used https
  @backlog @desktop
  Scenario Outline: A self-hosted GitLab merge request link can be checked out
    Given the project is hosted on a self-hosted GitLab
    When the user <action> "<reference>"
    Then merge request 42 can be checked out

    Examples:
      | action                                    | reference                                                   |
      | pastes to start a pull request thread     | https://code.example.com/group/project/-/merge_requests/42  |
      | pastes to start a pull request thread     | http://git.internal/group/project/-/merge_requests/42       |
      | searches the branch list for              | https://code.example.com/group/project/-/merge_requests/42  |
      | searches the branch list for              | http://git.internal/group/project/-/merge_requests/42       |

  # Upstream #29892: GitHub Enterprise Server links were refused because only github.com was accepted
  @backlog @desktop @mobile
  Scenario Outline: A GitHub Enterprise Server pull request link can be checked out
    Given the project is hosted on GitHub Enterprise Server at "git.corp.example"
    When the user <action> "<reference>"
    Then pull request 42 can be checked out

    Examples:
      | action                                | reference                                           |
      | pastes to start a pull request thread | https://git.corp.example/acme/web/pull/42           |
      | pastes to start a pull request thread | gh pr checkout https://git.corp.example/acme/web/pull/42 |
      | searches the branch list for          | https://git.corp.example/acme/web/pull/42           |

  # Upstream #29763: legacy visualstudio.com links with the DefaultCollection segment were refused
  @backlog @desktop @mobile @priority-low
  Scenario Outline: A legacy Azure DevOps pull request link with its collection can be checked out
    Given the project is hosted on Azure DevOps at "fabrikam.visualstudio.com"
    When the user <action> "https://fabrikam.visualstudio.com/DefaultCollection/Project/_git/repo/pullrequest/42"
    Then pull request 42 can be checked out

    Examples:
      | action                                |
      | pastes to start a pull request thread |
      | searches the branch list for          |


  @desktop
  Scenario: A pull request reference nobody can read is refused
    When the user types "see the tax change" to start a pull request thread
    Then the user is told "Use a pull request URL, checkout command, 123, or #123."
    And neither local nor worktree can be chosen

  # hal-c2 #3476: GitLab writes a merge request `!42`, not `#42`.
  @desktop
  Scenario: A GitLab merge request to start a thread on is named as GitLab writes it
    When the user types "https://gitlab.com/acme/shop/-/merge_requests/42" to start a pull request thread
    Then the dialog shows "!42 · feature/tax to main"

  @desktop
  Scenario: Clearing the reference asks for one
    Given the user typed "42" to start a pull request thread
    When the user clears the reference
    Then the user is told "Paste a pull request URL, checkout command, or enter 123 / #123."

  @desktop
  Scenario: Choosing waits until the pull request is resolved
    When the user types "42" to start a pull request thread
    Then the user is told "Resolving pull request..." until its title and branches arrive
    And neither local nor worktree can be chosen until then

  @desktop
  Scenario: A pull request that cannot be resolved says why
    Given the host answers that pull request 9999 does not exist
    When the user types "9999" to start a pull request thread
    Then the user is told the host's reason in the dialog
    And neither local nor worktree can be chosen

  @desktop
  Scenario: A pull request thread is not abandoned while it is prepared
    Given the user chose to start a thread on pull request 42 in a new worktree
    When the checkout is still being prepared
    Then the dialog says "Preparing worktree..." and cannot be cancelled
    And local and worktree cannot be chosen again

  @desktop
  Scenario Outline: A pull request thread that could not be prepared stays open with the reason
    Given the MC fails to prepare pull request 42 <how>
    When the user starts a thread on pull request 42 in a new worktree
    Then the dialog stays open and says "<message>"
    And the user can choose local or worktree again

    Examples:
      | how                             | message                                  |
      | saying "Worktree already used." | Worktree already used.                   |
      | without saying why              | Failed to prepare pull request thread.   |

  @mc @desktop
  Scenario: Linking a pull request to a thread
    Given the thread "Tax work" has no linked pull request
    When the user links pull request 42 to "Tax work"
    Then "Tax work" lists pull request 42 with its current state

  @mc @desktop
  Scenario: Unlinking a pull request from a thread
    Given pull request 42 is linked to "Tax work"
    When the user unlinks pull request 42
    Then "Tax work" no longer lists pull request 42

  @mc @desktop
  Scenario: A thread links several pull requests across repositories
    When the user links "acme/shop" pull request 42 and "acme/api" pull request 7 to "Tax work"
    Then "Tax work" lists both pull requests

  # Mobile's badge is not tappable, so only the desktop carries the badge's open action.
  @backlog @desktop
  Scenario: A badge standing for several linked pull requests opens the thread's pull request list
    Given "Tax work" links pull request 42 of "acme/shop" and pull request 7 of "acme/api"
    When the user clicks the pull request badge of "Tax work"
    Then the thread's Pull requests tab lists both pull requests

  @desktop @mobile
  Scenario: Each linked pull request names its repository, even when two share a number
    Given "Tax work" links pull request 42 of "acme/shop" and pull request 42 of "acme/api"
    When the user looks at the thread's linked pull requests
    Then each row names its pull request's repository

  @mc
  Scenario: The agent links the pull request it opened
    When the agent in "Tax work" opens pull request 43 and links it with its tool
    Then "Tax work" lists pull request 43

  @mc
  Scenario: Creating a pull request from a thread links it
    When the user creates a pull request from "Tax work"
    Then "Tax work" lists the new pull request

  # Every runtime finishes its command items through the turn writer, which reads them.
  @mc
  Scenario: The pull request the agent's command opened is linked
    When the agent in "Tax work" runs "gh pr create --fill" and it prints pull request 43
    Then "Tax work" lists pull request 43

  @mc
  Scenario: A command that only reads a pull request links nothing
    When the agent in "Tax work" runs "gh pr view 43" and it prints pull request 43
    Then "Tax work" still has no linked pull request

  # Linked as one the thread created, not as its branch's pull request: the branch slot
  # holds one pull request and follows the branch, while a worktree's commits can be
  # pushed under several names, and a link the user removes must stay removed.
  @mc
  Scenario: A pull request headed by the worktree's commit under another branch name is linked
    Given "Tax work" works in a worktree of its own on the branch "feature/tax"
    And its own commit was pushed as the open pull request 45 from the branch "fix/tax-rounding"
    When the thread's pull requests are looked for
    Then "Tax work" lists pull request 45
    And "Tax work" shows no pull request as its branch's

  # A detached HEAD has no branch to look up, but its commit can still head a pull request.
  @mc
  Scenario: A detached worktree's commit pushed as an open pull request is linked
    Given "Tax work" works detached in a worktree of its own and shows pull request 40 as its branch's
    And its own commit was pushed as the open pull request 45 from the branch "fix/tax-rounding"
    When the thread's pull requests are looked for
    Then "Tax work" lists pull request 45

  # A failed read says nothing about the commit, so the thread keeps what it shows and
  # is looked at again.
  @mc
  Scenario: A detached worktree whose repository could not be read is looked at again
    Given "Tax work" works detached in a worktree of its own and shows pull request 40 as its branch's
    And its own commit was pushed as the open pull request 45 from the branch "fix/tax-rounding"
    And GitHub fails to list the repository's open pull requests
    When the thread's pull requests are looked for
    Then "Tax work" still shows pull request 40 as its branch's
    When GitHub lists the repository's open pull requests again
    And the thread's pull requests are looked for
    Then "Tax work" lists pull request 45

  # A stacked worktree starts at its parent's head, which is the parent's pull request.
  @mc
  Scenario: A worktree with no commit of its own does not take the pull request it started from
    Given "Tax work" works in a worktree of its own on the branch "feature/tax"
    And the commit it started from heads the open pull request 45 from the branch "feature/base"
    When the thread's pull requests are looked for
    Then "Tax work" links no pull request

  # Catching up with the parent (a fast-forward, a reset, a rebase with nothing to replay)
  # moves the worktree onto a commit someone else made.
  @mc
  Scenario: A worktree that only caught up with its parent does not take the parent's pull request
    Given "Tax work" works in a worktree of its own on the branch "feature/tax"
    And it fast-forwarded to a newer commit that heads the open pull request 45 from the branch "feature/base"
    When the thread's pull requests are looked for
    Then "Tax work" links no pull request

  @mc
  Scenario: The branch's pull request is discovered on its own
    Given "Tax work" is on the branch "feature/tax" with no linked pull request
    When someone opens a pull request for "feature/tax" on GitHub
    Then within a minute "Tax work" shows that pull request as its branch's

  # `gh pr list --head` and the repository's open list both match a fork's branch by name.
  @mc
  Scenario: A fork's pull request from a branch of the same name is not the thread's
    Given "Tax work" is on the branch "feature/tax" with no linked pull request
    And "sam" opens a pull request from their fork's branch "feature/tax"
    When the thread's pull requests are looked for
    Then "Tax work" shows no pull request as its branch's

  @mc
  Scenario: A merged link moves to the branch's open pull request
    Given "Tax work" shows pull request 40 which has merged
    And "feature/tax" now has the open pull request 44
    When the thread's pull requests are checked again
    Then "Tax work" shows pull request 44

  @mc @desktop
  Scenario: Linked pull requests stay current
    Given pull request 42 is linked to "Tax work"
    When a review is submitted on pull request 42 on GitHub
    Then "Tax work" shows the new review state after the next sync

  @mc
  Scenario: Merged links are left alone
    Given pull request 42 is linked to "Tax work" and has merged
    When the sync sweep runs
    Then pull request 42 is not read again

  @mc
  Scenario: A pull request lists every thread linked to it, archived ones included
    Given pull request 42 is linked to "Tax work" and to the archived thread "Old tax"
    When the user asks which threads are linked to pull request 42
    Then both "Tax work" and "Old tax" are listed

  @mc
  Scenario: A thread with many finished pull requests keeps a short sidebar row and is still found by its oldest
    Given "Tax work" has linked 25 pull requests that have merged, pull request 1 first
    Then the sidebar row of "Tax work" carries the 20 latest of them
    When the user asks which threads are linked to pull request 1
    Then "Tax work" is listed

  @desktop @mobile
  Scenario: Linking from a pull request link in the conversation
    Given a message in "Tax work" mentions "https://github.com/acme/shop/pull/42"
    When the user links that pull request from the mention
    Then "Tax work" lists pull request 42

  @desktop
  Scenario: Hovering a pull request link shows what it points to
    Given a message in "Tax work" mentions "https://github.com/acme/shop/pull/42"
    When the user rests the pointer on that link
    Then a card shows "acme/shop" #42, its state, its title, its author and when it was opened

  # Upstream #38294: a pull request link had a card and an issue link showed only its address.
  @backlog @desktop
  Scenario: Hovering an issue link shows what it points to
    Given a message in "Tax work" mentions "https://github.com/acme/shop/issues/51"
    When the user rests the pointer on the issue link
    Then a card shows "acme/shop" #51 with its state, title and author
    And an issue that cannot be read shows its address instead

  @desktop
  Scenario: A pull request link that cannot be read shows the address
    Given a message in "Tax work" mentions "https://github.com/acme/shop/pull/42"
    And the MC cannot read pull request 42
    When the user rests the pointer on that link
    Then the card shows "https://github.com/acme/shop/pull/42"

  @desktop
  Scenario: Clicking a pull request link opens it in HAL-C2
    Given a message in "Tax work" mentions "https://github.com/acme/shop/pull/42"
    When the user clicks that link
    Then pull request 42 opens in HAL-C2

  @desktop
  Scenario: Clicking a pull request link the MC cannot resolve opens it in the browser
    Given a message in "Tax work" mentions "https://github.com/acme/shop/pull/42"
    And the MC cannot read pull request 42
    When the user clicks that link
    Then the browser opens "https://github.com/acme/shop/pull/42"

  # Upstream #38854: a Linear issue link in a reply opened the browser while a GitHub one opened
  # beside the thread. A passing scenario below still sends issue numbers to the browser.
  @backlog @desktop @mobile
  Scenario Outline: An issue link opens in HAL-C2 when the project's tracker holds it
    Given the project of "Tax work" gets its issues from <tracker>
    And a reply in "Tax work" links to <link>
    When the user opens the issue link
    Then <outcome>

    Examples:
      | tracker                    | link                                        | outcome                                   |
      | "acme/shop" on GitHub      | issue 51 of "acme/shop"                     | the issue opens in HAL-C2 beside the thread |
      | the Linear team "SHOP"     | "https://linear.app/acme/issue/SHOP-18/tax" | the issue opens in HAL-C2 beside the thread |
      | "acme/shop" on GitHub      | "https://linear.app/acme/issue/SHOP-18/tax" | the browser opens the link                |

  # Upstream #24738: the phone opened a pull request link in the app only for a project cloned
  # from that exact repository, so a mirror's link went to the GitHub app.
  @backlog @desktop @mobile
  Scenario Outline: A pull request link opens in HAL-C2 when a project can read it
    Given the only project is cloned from <project>
    And a message in "Tax work" mentions "https://github.com/acme/shop/pull/42"
    When the user opens that link
    Then <outcome>

    Examples:
      | project                                                  | outcome                                              |
      | "github.com/acme/shop"                                   | pull request 42 opens in HAL-C2                      |
      | "github.com/acme/tools", and the MC reads by host        | pull request 42 opens in HAL-C2                      |
      | "git.cafe/acme/shop", which mirrors the GitHub one       | pull request 42 opens in HAL-C2                      |
      | "gitlab.com/acme/shop"                                   | the link opens outside HAL-C2                        |
      | "github.com/acme/shop", on an MC that reads no pull requests | the link opens outside HAL-C2                    |

  # Legacy: apps/web/src/lib/openPullRequestLink.test.ts (shouldOpenPullRequestExternally)
  @desktop
  Scenario: A click with the modifier key opens a pull request link in the browser
    Given a message in "Tax work" mentions "https://github.com/acme/shop/pull/42"
    When the user clicks that link holding the modifier key
    Then the browser opens "https://github.com/acme/shop/pull/42"
    And pull request 42 does not open in HAL-C2

  # Legacy: apps/web/src/lib/openPullRequestLink.test.ts (findProjectForChangeRequest keeps two hosts apart, claims nothing for a lookalike host)
  @desktop
  Scenario Outline: A link on a host no project is checked out from goes to the browser
    Given a message in "Tax work" mentions "<link>"
    And no project is checked out from that host
    When the user clicks that link
    Then the browser opens "<link>"
    And it is not opened as a pull request of the public host

    Examples:
      | link                                           |
      | https://github.example.com/acme/shop/pull/42   |
      | https://github.com.evil.test/acme/shop/pull/42 |

  # Legacy: apps/web/src/lib/openPullRequestLink.test.ts (parseChangeRequestUrl claims nothing it cannot be sure of)
  @desktop
  Scenario Outline: A link that is not a pull request is left to the browser
    Given a message in "Tax work" mentions "<link>"
    When the user clicks that link
    Then the browser opens "<link>"

    Examples:
      | link                                            |
      | https://github.com/acme/shop/commit/0a1b2c3     |
      | https://github.com/acme/shop                    |
      | https://github.com/acme/shop/pull/abc           |
      | https://gitlab.com/acme/shop/-/snippets/12      |
      | https://blog.example.test/2026/updates/pull/3   |

  # Legacy: apps/web/src/lib/openPullRequestLink.ts (pullRequestCandidateUrlFromReferenceAutolink), apps/web/src/components/pullRequest/PullRequestLinkPreview.tsx (confirmBeforeOpen)
  @desktop
  Scenario: A written number that is a pull request opens as one
    Given a message in "Tax work" mentions "#42" of "acme/shop", which the message links to GitHub's page for issue 42
    And the host knows 42 as a pull request
    When the user clicks that link
    Then pull request 42 opens in HAL-C2

  # Legacy: apps/web/src/lib/openPullRequestLink.ts (pullRequestCandidateUrlFromReferenceAutolink), apps/web/src/components/pullRequest/PullRequestLinkPreview.tsx (onOpenFallback)
  @desktop
  Scenario: A written number that is an issue opens in the browser
    Given a message in "Tax work" mentions "#42" of "acme/shop", which the message links to GitHub's page for issue 42
    And the host knows 42 as an issue
    When the user clicks that link
    Then the browser opens "https://github.com/acme/shop/issues/42"

  @desktop
  Scenario Outline: A pull request number can be copied or opened where it lives
    When the user opens the menu of the number of a pull request of <host>
    Then the menu offers "Copy link" and "<open>"

    Examples:
      | host         | open                 |
      | GitHub       | Open on GitHub       |
      | GitLab       | Open on GitLab       |
      | Forgejo      | Open on Forgejo      |
      | Bitbucket    | Open on Bitbucket    |
      | Azure DevOps | Open on Azure DevOps |

  @desktop
  Scenario Outline: The pull request number's menu says when it could not act
    Given the clipboard cannot be written and the browser cannot be opened
    When the user chooses "<choice>" from the menu of a pull request number
    Then the user sees an "error" toast "<toast>"

    Examples:
      | choice | toast                    |
      | Copy link | Could not copy the link |
      | Open on GitHub | Could not open the link |

  # Links are decided by host, as the web's usePullRequestLinking and
  # findProjectOnChangeRequestHost do: any project on a host lends the MC its
  # credentials there, so a repository nobody has checked out still links.
  @desktop @mobile
  Scenario: A pull request from another repository on a host a project reads
    When the user links "https://github.com/other/repo/pull/1"
    Then "Tax work" lists pull request 1 of "other/repo"

  @desktop @mobile
  Scenario: A pull request on a host no project can read
    When the user links "https://gitlab.com/other/repo/-/merge_requests/1"
    Then the user is told no project in this environment can read "gitlab.com/other/repo"

  # Upstream #37638: with no GitLab project, HAL-C2 asked for the merge request's own repository though any project there would do.
  @backlog @mc @shared @priority-low
  Scenario: Opening a merge request on a host without projects asks for any project there
    Given no project of the environment is on "gitlab.com"
    When the user opens merge request 4440 of "gitlab-org/cli"
    Then the user is told that no project is on "gitlab.com" and that adding any project from it is enough
    And after a project of another "gitlab.com" repository is added, merge request 4440 opens

  # Azure DevOps reads use the checkout's organization and project, not the
  # host's credentials, so there it takes a project of that repository.
  @desktop @mobile
  Scenario: An Azure DevOps pull request needs a project of its own repository
    Given the environment also has the Azure DevOps project "dev.azure.com/acme/shop/_git/web"
    When the user links "https://dev.azure.com/acme/shop/_git/api/pullrequest/1"
    Then the user is told no project in this environment can read "dev.azure.com/acme/shop/_git/api"
    When the user links "https://dev.azure.com/acme/shop/_git/web/pullrequest/1"
    Then "Tax work" lists pull request 1 of "acme/shop/_git/web"

  # An address may escape any character of a name, and the MC names the repository with one
  # spelling of it.
  @shared
  Scenario: A pull request link whose address escapes its repository's name belongs to that project
    Given the environment also has the Azure DevOps project "dev.azure.com/acme/my%20shop/_git/web-app"
    When the user links "https://dev.azure.com/acme/My%20Shop/_git/web%2Dapp/pullrequest/1"
    Then "Tax work" lists pull request 1 of "acme/my%20shop/_git/web-app"

  @desktop @mobile
  Scenario: A pull request the MC does not link says why
    Given the thread "Tax work" has no linked pull request
    And the MC refuses to link pull requests to "Tax work"
    When the user links pull request 42 to "Tax work"
    Then the user is told pull request 42 could not be linked
    And "Tax work" lists no pull requests

  @desktop
  Scenario: The link dialog asks for a reference before it links
    Given the user is linking a pull request to "Tax work"
    When the user types "tax" as the pull request to link
    Then the user is told "Use a pull request URL, 123, or #123."
    And the pull request cannot be linked
    When the user clears the pull request to link
    Then the user is told "Paste a pull request URL or enter 123 / #123."

  # Upstream #20533: the PR link dialog names the missing repository and asks for a full URL.
  @desktop
  Scenario: A bare number needs the thread's own project to be understood
    Given "Tax work" is not in a project
    When the user links "42" to "Tax work"
    Then the user is told "Paste a full URL to link a pull request from another repository."
    And the pull request cannot be linked

  # Upstream #17167. GitLab, Azure DevOps and self-hosted forges still need a checkout:
  # their reads pick the endpoint from the checkout or the CLI's configuration.
  @mc
  Scenario Outline: A linked pull request is read without any checkout of its host
    Given "Tax work" is not in a project
    And no project in this environment is checked out from <host>
    And the host's command line tool can read pull request 1 of "pixp/theatre"
    When the user links "<url>" to "Tax work"
    Then "Tax work" shows pull request 1 with its title and state
    And watching the pull request keeps it current

    Examples:
      | host          | url                                                 |
      | github.com    | https://github.com/pixp/theatre/pull/1              |
      | bitbucket.org | https://bitbucket.org/pixp/theatre/pull-requests/1  |
      | codeberg.org  | https://codeberg.org/pixp/theatre/pulls/1           |

  # Upstream #29170: a merge request link built from a GitLab remote reached over plain http or a
  # custom port pointed at https on the default port.
  @mc
  Scenario: A bare number on a GitLab reached over http on its own port links to that address
    Given the project of "Tax work" has the remote "http://gitlab.internal:8080/team/app.git"
    When the user links "#5" to "Tax work"
    Then the link points at "http://gitlab.internal:8080/team/app/-/merge_requests/5"

  @desktop
  Scenario: A bare number on a host with no pull request address
    Given the project of "Tax work" is on a host whose pull request addresses are not known
    When the user links "42" to "Tax work"
    Then the user is told "Paste a full URL; this project's host has no known pull request URL."
    And the pull request cannot be linked

  @desktop
  Scenario: Linking shows it is working and says why it failed
    Given the MC takes a while to link pull requests to "Tax work"
    When the user links pull request 42 to "Tax work"
    Then the link dialog shows "Linking..." and cannot be submitted again
    Given the MC refuses to link pull requests to "Tax work"
    When the user links pull request 42 to "Tax work" again
    Then the link dialog says the pull request could not be linked and stays open

  @desktop
  Scenario Outline: A linked pull request says how it came to be linked
    Given pull request 42 was <how> to "Tax work"
    When the user opens the pull requests of "Tax work"
    Then pull request 42 says "<label>"

    Examples:
      | how                                  | label                     |
      | linked by the user                   | Linked by you             |
      | created from the thread              | Created from this thread  |
      | linked by the agent                  | Linked by the agent       |
      | found in the stack of another layer  | Found in the stack        |
      | dismissed from the stack             | Dismissed                 |

  @desktop
  Scenario: A stack layer is dismissed from the thread rather than unlinked
    Given pull request 43 is a layer found in the stack of "Tax work"
    When the user opens the actions of pull request 43 in "Tax work"
    Then the action is "Dismiss from thread"
    And a pull request the user linked is offered "Unlink from thread" instead

  @desktop
  Scenario: A stack the thread's pull request belongs to says what merging does
    Given pull request 42 is a layer of a GitHub stack of 3
    When the user opens the pull requests of "Tax work"
    Then the user is told "GitHub stack of 3: merging a layer lands the ones below it."

  @desktop
  Scenario: Pull requests chained only by their base branches say so
    Given pull requests 42, 43 and 44 are chained by their base branches on a host with no stacks of its own
    When the user opens the pull requests of "Tax work"
    Then the user is told "3 pull requests chained by base branch."

  @shared @backlog @priority-low
  Scenario: Pull requests built on the same pull request stay in one stack under it
    Given pull requests 102 and 103 are both based on the branch of pull request 101
    And all three are linked to "Tax work"
    When the user opens the pull requests of "Tax work"
    Then 101, 102 and 103 are listed as one stack with 101 first
    And 102 and 103 sit one step under 101, side by side
    And the thread is counted as having one stack

  @mc @backlog @priority-low
  Scenario: Pull requests built on the same pull request share a layer for agents
    Given pull requests 102 and 103 are both based on the branch of pull request 101 and linked to "caller"
    When the agent of "caller" lists its pull requests
    Then 102 and 103 are reported at the same stack position
    And the chain lists 101 before 102 and 103

  @desktop
  Scenario: A link the host has not been asked about yet shows what is known
    Given pull request 42 was just linked to "Tax work" and the host has not answered
    When the user opens the pull requests of "Tax work"
    Then pull request 42 is listed with its repository and "Waiting for host state"

  @desktop
  Scenario: A linked pull request says how and when it was linked
    Given pull request 42 was linked to "Tax work" by the user an hour ago
    When the user rests the pointer on the number of pull request 42
    Then the user is told "Linked by you" and how long ago

  @desktop
  Scenario: A linked pull request's link can be copied or opened from its row
    Given pull request 42 is linked to "Tax work"
    When the user opens the actions of pull request 42 in "Tax work"
    Then the user can copy its link
    And the user can open it

  # Upstream #21250: the phone's pull request menu can copy or share the link.
  @backlog @mobile
  Scenario: A linked pull request's link can be copied or shared on the phone
    Given pull request 42 is linked to "Tax work"
    When the user opens the actions of pull request 42 in "Tax work" on the phone
    Then the user can copy its link
    And the user can share it with another app

  @desktop
  Scenario: An environment without several links per thread says so
    Given the environment does not support several linked pull requests per thread
    When the user opens the pull requests of "Tax work"
    Then the user is told "Linked pull requests unavailable"
    And the user is told "This environment does not support multiple linked pull requests."

  @desktop
  Scenario: A thread without pull requests says so
    Given "Tax work" has no linked pull request
    When the user opens the pull requests of "Tax work"
    Then the user is told "No linked pull requests"
    And the user can link one

  @desktop
  Scenario: A pull request says how many threads work on it
    Given pull request 42 is linked to "Tax work" and to "Tax review"
    When the user reads pull request 42
    Then it says "Linked from 2 threads"
    And choosing it searches the threads for pull request 42

  @desktop
  Scenario: Linking a pull request to a thread chosen from a list
    Given pull request 42 is linked to no thread
    When the user chooses to link pull request 42 to a thread
    Then the user sees the active threads, newest first, with a way to search threads and projects
    And archived threads are not offered
    When the user chooses "Tax work"
    Then "Tax work" lists pull request 42

  # Upstream #39557: a search without the accent hid the thread.
  @backlog @desktop @priority-low
  Scenario: The thread to link to is found without typing its accents
    Given the thread "Café planning" is offered to link pull request 42 to
    When the user searches the threads for "cafe"
    Then "Café planning" is still offered, spelled as it is

  @desktop
  Scenario: A thread that already has the pull request cannot be chosen again
    Given pull request 42 is linked to "Tax work"
    When the user chooses to link pull request 42 to a thread
    Then "Tax work" is shown as "Linked" and cannot be chosen
    And the menu offers to unlink pull request 42 from this thread

  @backlog @shared @priority-low
  Scenario: A pull request can be linked when no project is a repository on its host
    Given the only project is a folder of several repositories that is not a repository itself
    When the user links "https://github.com/acme/app/pull/42" to a thread in it
    Then the thread lists pull request 42

  @desktop
  Scenario Outline: A link that could not be changed is reported
    Given the MC refuses to <change> pull request 42 <direction> "Tax work"
    When the user tries to <change> pull request 42 <direction> "Tax work"
    Then the user sees an "error" toast "Could not <change> the pull request"

    Examples:
      | change | direction |
      | link   | to        |
      | unlink | from      |

  @desktop @mobile
  Scenario: Opening a linked pull request in the browser
    Given pull request 42 is linked to "Tax work"
    When the user opens pull request 42 from "Tax work"
    Then the browser opens "https://github.com/acme/shop/pull/42"

  @desktop @mobile
  Scenario: Refreshing the linked pull requests reads them from the host again
    Given pull request 42 is linked to "Tax work"
    And a review is submitted on pull request 42 on GitHub
    When the user refreshes the pull requests of "Tax work"
    Then pull request 42 is read from GitHub again
    And "Tax work" shows the new review state

  @desktop @mobile
  Scenario: Linked pull requests of an unreachable environment stay as last synced
    Given pull request 42 is linked to "Tax work"
    When the environment of "Tax work" becomes unreachable
    Then "Tax work" still lists pull request 42
    And the user cannot link, unlink or refresh pull requests
    When the environment of "Tax work" is reachable again
    Then the user can link, unlink and refresh pull requests

  @desktop
  Scenario: Opening the thread's pull request from the composer
    Given pull request 42 is the branch's pull request of "Tax work"
    When the user opens the pull request from the thread
    Then pull request 42 opens

  @mobile
  Scenario: The phone's git overview lists linked reviews and stacks
    Given pull request 42 is linked to "Tax work"
    When the user opens the git overview of "Tax work" on the phone
    Then pull request 42 is listed with its stack

  @mc
  Scenario: A link preview asks the host for no more than its card needs
    When a client asks for the preview of pull request 42
    Then the answer carries the repository, number, title, link, author, state, draft flag and creation time
    And it carries none of the conversation, checks or files

  # Upstream #29595: git.cafe records a merge run on GitHub before its sync closes the pull request;
  # the detail reads counted it as merged, but the link preview still said open.
  @backlog @mc @shared @priority-low
  Scenario: A GitCafe pull request merged on GitHub previews as merged before the sync catches up
    Given GitCafe pull request 42 of a GitHub-synced repository was merged on GitHub
    And git.cafe has not yet synced its state
    When a client asks for the preview of pull request 42
    Then the preview says it is merged, as pull request 42 does when opened

  @mc
  Scenario: A preview is not read again within a short while
    Given the preview of pull request 42 was read a few seconds ago
    When a client asks for it again
    Then the answer comes without asking the host
    But a change made to pull request 42 from HAL-C2 or a refresh makes the next preview ask the host

  @mc
  Scenario: A preview never waits for a full read of the same pull request
    Given the details of pull request 42 are still being read
    When a client asks for its preview
    Then the preview is answered without waiting for the details

  @mc
  Scenario: A preview is made from details held a moment ago but never from stale ones
    Given the details of pull request 42 were read 10 seconds ago
    When a client asks for its preview
    Then it is answered from those details without asking the host
    When the details were read 20 seconds ago instead
    Then the host is asked for the preview

  @backlog @desktop
  Scenario: A pull request's header follows the newest state its thread knows
    Given the thread linked to pull request 42 already knows it merged
    And an older read of pull request 42 said it was open
    When the user looks at pull request 42
    Then its header shows it merged and offers no merge

  @mc
  Scenario: Previews already held are still shown while a rate limit pauses new ones
    Given the preview of pull request 1 is held
    And the host is rate limited
    When a client asks for the previews of pull requests 1 and 2
    Then the preview of pull request 1 is returned
    And pull request 2 is refused as paused until the limit resets

  @mc
  Scenario: A host without a narrow preview answers from the full pull request
    Given the host has no narrow read for a pull request
    When a client asks for the preview of pull request 42
    Then the preview is made from the host's full answer

  @mc
  Scenario: Another project finishing a turn does not discard previews
    Given the previews of "acme/web" and "acme/docs" are held
    When a turn finishes in "acme/docs"
    Then the preview of "acme/web" is still answered without asking the host

  # The MC: passing checks wake only a thread whose watch asked for that; checks that pass again
  # after failing always do.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: An agent can watch a pull request and be woken
    Given a thread linked to a pull request
    When the agent calls subscribe_pull_request, or the user picks Watch for changes
    Then the MC checks it every minute
    And it wakes the thread when a check fails, someone else comments or reviews, or it starts to conflict
    And it wakes the thread when the required checks pass only if the watch asked for that
    And each change is reported once

  # Upstream #38926: a thread went to the inbox once the checks had finished, although its agent still
  # had the pull request to merge. Only the agent knows who acts next.
  @mc @shared @backlog
  Scenario Outline: A watch keeps its thread working for as long as the agent needs the pull request
    Given the agent of a thread watches pull request 42 <until>
    When every check of pull request 42 has finished
    Then the thread <section>
    And watching pull request 42 again without saying how long changes nothing

    Examples:
      | until                                       | section                                                                     |
      | without saying how long                     | leaves Working and comes back to the user                                   |
      | until its checks finish                     | leaves Working and comes back to the user                                   |
      | until it is merged                          | stays in Working until pull request 42 merges, closes or is no longer watched |

  # Upstream #24808: a delegated child's watch was refused, yet children kept calling it, so the
  # tools are now hidden from them; their parent owns the pull request.
  # Dropped: a child may watch the pull request it works on, so its news wakes the child while it
  # runs. The MC hands its links and watches to the parent as its task ends.
  @dropped @mc
  Scenario: A delegated child cannot see the pull request watch tools
    Given a thread delegated a task to a subagent
    When the subagent lists its MCP tools
    Then watch_pull_request and unwatch_pull_request are not among them
    And calling watch_pull_request from the subagent fails as an unknown tool
    But the delegating thread still lists both tools

  @mc
  Scenario: Watching ends when it can no longer help
    Given a watched pull request
    When it merges or closes, is unwatched, brings ten comment-only wakes in a row, or cannot be read eight times in a row
    Then watching stops and the agent is told why

  # The MC: only reads the host refused access to count, so an outage never ends a watch either.
  @mc
  Scenario: A rate limit never ends a watch
    Given a watched pull request whose host refuses reads until a reset time
    When the watch comes due before the reset
    Then no read is made and the watch carries on
    And reads that fail for another reason are the only ones that count toward giving up

  # Upstream #18432: commit reads for a pull request leave out each commit's file list and
  # signature check, which nothing uses and which pushed large pull requests past the limit.
  @mc @priority-low
  Scenario: A Forgejo pull request with large commits can still be watched
    Given a watched Forgejo pull request with a merge commit that touches thousands of files
    When the watch comes due
    Then the pull request is read
    And the watch does not fail because the host's answer was too large

  @mc @priority-low
  Scenario: Threads watching the same pull request share one read
    Given two threads in one project watch the same pull request
    When the watches are checked
    Then the pull request is read once for both

  # Upstream #22022: GitHub answers "unknown" while it recomputes mergeability, so an unchanged
  # pull request was recorded twice as it went unknown and back.
  @mc @priority-low
  Scenario: GitHub recomputing mergeability is not a change to the pull request
    Given a watched open GitHub pull request is mergeable
    When GitHub reports its mergeability as unknown and then mergeable again, and the pull request was not updated
    Then the pull request is still shown as mergeable
    And no change to it is recorded

  @backlog @mc @priority-low
  Scenario: A pull request with nothing in flight is read only when it changed
    Given a watched pull request whose state, checks, mergeability and review decision have not changed
    When the watch is checked
    Then one cheap question about every watched pull request on the host decides whether to read it in full
    And a pull request with checks still running is read each time
    And one nothing seems to have changed on is still read in full every 30 minutes, to catch edited review comments

  @mc
  Scenario: A bot editing its review comment wakes the agent
    Given a watched pull request with a bot's summary comment the agent has already seen
    When the bot edits that comment, which keeps its id and creation time
    Then the agent is woken once for the edit
    And a reaction on the comment wakes nothing

  # The MC: for a watch that asked to be woken when checks pass.
  @mc @priority-low
  Scenario: A required check that was never seen pending still counts
    Given a watched pull request whose required checks all passed
    When a required check appears and finishes between two reads
    Then the agent is told the required checks passed again, with the new count
    And changing the head commit or a failing gate clears what the watch remembers

  # The MC: the subscriptions stay on the links, and a thread brought back hears what it missed.
  @mc
  Scenario Outline: Putting a thread away stops its watches
    Given a thread watching a pull request
    When the thread is <action>
    Then every watch stops and the pull request links stay
    And no new watch can start until the thread is brought back

    Examples:
      | action                |
      | settled by the user   |
      | settled automatically |
      | archived              |

  # The MC: a stopped thread's watches end until its next run, which hears what it missed.
  @mc
  Scenario: Stop also stops what the thread delegated and watches
    Given a thread with delegated tasks still running and a pull request watch
    When the user stops the thread
    Then the delegated tasks stop and their watches end
    And no watch wake starts another turn on the stopped thread
    And cancelling a finished task also ends the watches its thread left

  # Upstream #19801: a delegated child returns its pull request to its parent instead of watching it.
  # Dropped: a child may watch the pull request it works on. The MC hands its links and watches to
  # the parent as its task ends, so none is left behind on it.
  @dropped @mc @priority-low
  Scenario: A subagent cannot watch a pull request
    Given a subagent of a thread that owns a pull request
    When the subagent asks to watch it
    Then the tool says the parent thread owns the pull request
    And a watch left on a subagent ends on the next pass

  @mc @priority-low
  Scenario: A new subagent does not inherit its parent's pull request links
    Given a parent thread linked to pull request 123
    When it delegates a task
    Then the child thread starts with no pull request links

  # Upstream #33214: a watch holds a thread while checks are pending.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A thread stays in Working between wakes while checks run
    Given a thread whose agent ended its turn while watching a pull request
    When checks are still running and nothing has woken it yet
    Then the thread stays in Working with a "Waiting" status and does not settle by itself
    And it returns to the inbox when the checks finish, the watch ends, the pull request merges or closes, the agent asks a question, or the run fails

  @shared @backlog-desktop @backlog-mobile
  Scenario: The composer names the pull request a waiting thread watches
    Given a thread whose only wait is a watch on pull request 17627
    When the user opens the thread
    Then the composer's status reads "Watching pull request #17627", with nothing put before it
    And the user can still stop the wait from there

  @backlog @desktop @mobile @priority-low
  Scenario: The thread details card shows and stops pull request watches
    Given a thread watching an open pull request
    When the user opens the thread's details
    Then that pull request's row shows it is watched
    And one click stops the watch the same way the pull request panel does

  @backlog @shared @priority-low
  Scenario: The pull request panel opens for any linked pull request
    Given a thread has a pull request linked through the MCP tool or the dialog
    When the user opens the pull request panel
    Then it is enabled and shows that pull request

  # Upstream #18823: switching threads carried another thread's pull request tab into the panel.
  @backlog @shared @priority-low
  Scenario: Each thread's pull request panel keeps the tab chosen in it
    Given the pull request panel of "Cart totals" shows its files
    And the pull request panel of "Checkout" shows its summary
    When the user switches from "Checkout" to "Cart totals"
    Then the panel of "Cart totals" shows its files
    And a tab its pull request no longer has falls back to the summary without forgetting the choice

  @backlog @shared @priority-low
  Scenario: A pull request link that is really an issue says so
    Given a chat link of the form "/pull/N" where N is an issue
    When the user opens it
    Then the viewer says the host has no such pull request, with no retry that cannot succeed

  @backlog @shared @priority-low
  Scenario: A linked pull request's actions open from a secondary click
    Given a thread has a linked pull request
    When the user secondary-clicks the pull request's row
    Then the same actions open as from the row's menu, at the pointer

  @backlog @shared @priority-low
  Scenario: Holding a modifier on a linked pull request offers its quick actions
    Given a thread has a linked pull request
    When the user holds the quick-action modifier over its row
    Then the quick actions of the pull request list appear on the row
    And a closed pull request offers reopen
    And a draft offers ready for review
    And a pull request from another repository acts through that repository's project

  # Upstream #33389: reject PR watches when hosting dependencies are unavailable.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A watch requires the tools to read the pull request
    Given the MC has no glab command
    When an agent asks to watch a GitLab merge request
    Then the request names the missing command and saves no watch

  # Upstream #33214: a watched PR stops holding its thread once its checks finish.
  @mc @shared @priority-high @backlog-desktop @backlog-mobile
  Scenario: Finished checks release the thread without ending the watch
    Given the agent has finished and only its pull request watch is keeping the thread working
    When the last check finishes or needs human approval
    Then the thread returns to the inbox with a completion alert
    And the watch can still wake the agent for comments or conflicts

  # Upstream #33214: a watched PR stops holding its thread once its checks finish.
  @mc @shared @priority-high @backlog-desktop @backlog-mobile
  Scenario: A push invalidates the previous checks
    Given the agent pushes a fix while an earlier check read is in flight
    When the old result arrives as the agent finishes
    Then the thread keeps waiting for checks on the new head

  # Upstream #35768: fork PR worktrees no longer fail when a local branch owns the t3code/pr-<n> prefix.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A fork checkout avoids branch prefix collisions
    Given a local branch already owns the prefix intended for a fork pull request
    When the user opens the pull request in a worktree
    Then the worktree uses a free branch name and preserves the existing branch

  # Upstream #27853: PR checkout respects restricted fetch mappings.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Checking out a pull request preserves restricted fetch rules
    Given a GitHub remote fetches only selected branches excluding the pull request branch
    When the user checks out that pull request
    Then the new local branch tracks its remote branch
    And only that branch is added to the existing fetch mappings

  # Upstream #24674: opening a PR in a new worktree force-reset an existing local branch even when it had unpushed local commits.
  @mc
  Scenario: Opening a pull request in a new worktree keeps unpushed commits on an existing local branch
    Given a pull request's local branch already exists with unpushed commits and is not checked out in any worktree
    When the user opens that pull request in a new worktree
    Then the MC keeps the branch's local commits instead of force-resetting it to the pull request head
    And the thread warns that the checkout is not confirmed on the latest pull request commit

  # Upstream #29867: on web, the linked pull request menu offered "Watch for changes" on settled,
  # archived and subagent threads even though the server always refuses it.
  @backlog @desktop @priority-low
  Scenario Outline: Linked pull requests hide "Watch for changes" on threads that cannot start a watch
    Given <thread_state> has a linked pull request that is not currently watched
    When the user opens the pull request's action menu
    Then "Watch for changes" is not offered
    And if the link is already watched, "Stop watching" remains available

    Examples:
      | thread_state        |
      | a settled thread    |
      | an archived thread  |
      | a subagent thread   |

  # Upstream #29791: GitLab MR discovery queried --per-page 1, so a newer merge request from a
  # fork using the same branch name hid the project's own open merge request.
  @mc
  Scenario: A fork's merge request with the same branch name does not hide a GitLab branch's own MR
    Given a GitLab project has an open merge request for branch "feature"
    And a fork opened a newer merge request from its own branch also named "feature"
    When the MC checks the GitLab merge request for the local "feature" branch
    Then it fetches a full page of candidates, matches by owner and finds the project's own merge request
