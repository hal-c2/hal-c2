# Sources:
#   https://github.com/pingdotgg/t3code/pull/39116
#   https://github.com/pingdotgg/t3code/pull/39739
#   https://github.com/pingdotgg/t3code/pull/39596
#   https://github.com/pingdotgg/t3code/pull/26271
#   https://github.com/pingdotgg/t3code/pull/37741
#   https://github.com/pingdotgg/t3code/pull/37032
#   https://github.com/pingdotgg/t3code/pull/33452
#   https://github.com/pingdotgg/t3code/pull/34638
#   https://github.com/pingdotgg/t3code/pull/30312
#   https://github.com/pingdotgg/t3code/pull/34624
#   https://github.com/pingdotgg/t3code/pull/25437
#   https://github.com/pingdotgg/t3code/pull/24871
#   https://github.com/pingdotgg/t3code/pull/21314
#   https://github.com/pingdotgg/t3code/pull/23863
#   https://github.com/pingdotgg/t3code/pull/23904
#   https://github.com/pingdotgg/t3code/pull/16668
#   https://github.com/pingdotgg/t3code/pull/18835
#   https://github.com/pingdotgg/t3code/pull/18775
#   https://github.com/pingdotgg/t3code/pull/18120
#   https://github.com/pingdotgg/t3code/pull/21155
#   https://github.com/pingdotgg/t3code/pull/24781
#   https://github.com/pingdotgg/t3code/pull/26183
#   https://github.com/pingdotgg/t3code/pull/29767
#   https://github.com/pingdotgg/t3code/pull/30291
#   https://github.com/pingdotgg/t3code/pull/29450
#   https://github.com/pingdotgg/t3code/pull/30403
#   https://github.com/hal-c2/hal-c2/issues/518
#   https://github.com/pingdotgg/t3code/pull/29633
#   https://github.com/pingdotgg/t3code/pull/24599
#   apps/server-ex/lib/hal_c2/pull_requests/wakes.ex
#   apps/server-ex/lib/hal_c2/orchestration.ex (a watch started drops a settle asked for in the turn)
#   apps/server-ex/lib/hal_c2/pull_requests/sync.ex (the sweep that reads each link's host state)
#   apps/server-ex/lib/hal_c2/pull_requests/gitlab.ex (summary/2: a GitLab merge request as a watch reads it)
#   https://github.com/hal-c2/hal-c2/issues/3422
#   apps/server-ex/lib/hal_c2/pull_requests/github.ex (@summary_selection: the review and comment marker)
#   https://github.com/hal-c2/hal-c2/issues/662
#   https://github.com/hal-c2/hal-c2/pull/1477 (main requires the merge queue)
#   https://github.com/hal-c2/hal-c2/pull/1479 (removed from the queue for failed checks, its thread never told)
#   apps/server-ex/lib/hal_c2/orchestration/delegation.ex (results are notifications that wake the agent; a finished task hands its links to its caller)
#   apps/server-ex/lib/hal_c2/mcp/tools/pull_requests.ex (list_thread_pull_requests, unlink_pull_request)
#   packages/contracts/src/settings.ts (pullRequestWakesEnabled)
#   apps/server-ex/lib/hal_c2/settings.ex (pull_request_wakes?)
#   apps/server-ex/config/runtime.exs (HAL_C2_MC_NO_AUTO_ACTIONS)
#   https://github.com/hal-c2/hal-c2/issues/984
#   packages/contracts/src/orchestration.ts (ThreadPullRequestLink heard, ThreadPullRequestSnapshot activity)
#   packages/contracts/src/orchestrationV2.ts (OrchestrationV2Notification pull_request source)
#   https://github.com/pingdotgg/t3code/pull/21239
#   https://github.com/pingdotgg/t3code/pull/27953
#   https://github.com/pingdotgg/t3code/pull/34884
#   https://github.com/pingdotgg/t3code/pull/35109
#   https://github.com/pingdotgg/t3code/pull/23522
#   https://github.com/pingdotgg/t3code/pull/24141
Feature: A thread hears when a pull request it owns needs attention
  A thread owns the pull requests it links, while it is neither settled nor
  archived. When one of them changes in a way worth acting on, the MC tells the
  thread's agent, the way a delegated task's result does: a notification in the
  timeline that wakes the agent once the thread is idle. What the thread heard
  is remembered, so the same news never wakes it twice. Unlinking the pull
  request or settling the thread stops the wakes.

  Background:
    Given an MC with a project "demo" on GitHub "acme/app"
    And thread "t1" in "demo" links pull request "acme/app#12", which the MC has read once

  @mc
  Scenario Outline: A change worth acting on wakes the thread
    When <change> and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "<says>"
    And the timeline of "t1" shows the notification "<summary>"

    Examples:
      | change                                            | says                                          | summary                     |
      | its checks start failing                          | Checks are failing.                           | acme/app#12: checks failing |
      | a member publishes a review that asks for changes | New review from member-1 (changes requested). | acme/app#12: new review     |
      | the owner comments                                | New comment from owner-1.                     | acme/app#12: new comment    |
      | it comes to conflict with its base branch         | It conflicts with its base branch.            | acme/app#12: merge conflict |
      | it leaves the merge queue because its checks failed there | It left the merge queue: its checks failed there. | acme/app#12: left merge queue |

  # Upstream #24781: agents woken by a watch re-linked or re-watched the pull request.
  @mc
  Scenario: A wake says the pull request stays linked and watched
    When its checks start failing and the MC reads "acme/app#12" again
    Then the message to the agent of "t1" says "acme/app#12" stays linked and watched
    And it tells the agent not to link, watch or list it again

  # Upstream #29767: a push that left the branch conflicting was not news, so the agent never
  # learned its fix did not work.
  @mc
  Scenario Outline: A push that leaves the branch conflicting wakes the thread again
    Given the agent of "t1" was woken because "acme/app#12" conflicts with its base branch
    When <what> and the MC reads "acme/app#12" again
    Then <outcome>

    Examples:
      | what                                                      | outcome                                                           |
      | the agent pushes a new head that still conflicts          | the agent of "t1" is woken again about the conflict              |
      | the host reports no head for "acme/app#12" this time      | the agent of "t1" is not woken                                    |
      | the host has not yet worked out whether the new head merges | the agent of "t1" is not woken until the host says it conflicts |

  # A thread whose pull requests are all done settles on its own, unless the user
  # keeps it active or another of them is still open.
  @mc
  Scenario Outline: A merge or a close wakes a thread that does not settle on its own
    Given the user keeps "t1" active
    When <change> and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "<says>"

    Examples:
      | change                       | says                           |
      | it is merged                 | It was merged.                 |
      | it is closed without merging | It was closed without merging. |

  # Upstream #39739: agents were not told, and polled the pull request or asked the user to look.
  @backlog @mc
  Scenario: An agent is told that a merge or a close of a watched pull request wakes it
    When an agent reads what the tool to watch a pull request does
    Then it says a merge or a close wakes the thread once
    And it tells the agent to end its turn rather than look again itself

  @mc
  Scenario: A merge that settles the thread settles it instead of waking it
    When it is merged and the MC reads "acme/app#12" again
    Then thread "t1" settles
    And the agent of "t1" is not woken

  # Upstream #26271: a merge ended the watch without a word, so the agent went on saying it was
  # still watching. The passing scenario above still settles the thread without waking it.
  @mc @backlog @priority-high
  Scenario: A merge is told to the agent that watches the pull request before its thread settles
    Given the agent of "t1" watches "acme/app#12"
    When member "maint" merges it into "main" as commit "3b2f958" and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says it was merged into main by maint as 3b2f958 and is no longer watched
    And thread "t1" settles after the turn that answers it

  # Upstream #26271: waking an agent about its own merge only costs a turn.
  @mc @backlog
  Scenario: A merge or a close the agent made itself does not wake it
    Given the agent of "t1" watches "acme/app#12"
    When the agent merges or closes "acme/app#12" with a command of its host's command-line tool
    Then the watch ends and the agent of "t1" is not woken
    But a merge the agent only asked for, to happen once the checks pass, wakes it when it happens

  @mc
  Scenario Outline: Reviews and comments wake the thread only from authors it trusts
    When <author> comments and the MC reads "acme/app#12" again
    Then the agent of "t1" <woken>

    Examples:
      | author                                | woken                              |
      | a collaborator                        | is woken once about "acme/app#12"  |
      | the account the MC is signed in as    | is woken once about "acme/app#12"  |
      | Copilot                               | is woken once about "acme/app#12"  |
      | Codex                                 | is woken once about "acme/app#12"  |
      | CodeRabbit                            | is woken once about "acme/app#12"  |
      | a contributor from outside the repository | is not woken                   |

  # CodeRabbit reviews as the `coderabbitai` app, with no association to the
  # repository, and on a re-review edits its summary comment in place.
  @mc
  Scenario: CodeRabbit's review wakes the thread
    When CodeRabbit reviews and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"

  @mc
  Scenario: CodeRabbit editing its summary comment on a re-review wakes the thread once
    Given the agent of "t1" was woken for CodeRabbit's summary comment
    When CodeRabbit edits its summary comment and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"

  # Upstream #18120: Forgejo comments keep their edit time, so an edited comment is news
  # once, the way a new comment is.
  @mc
  Scenario: An edited comment wakes the thread once
    Given the agent of "t1" was woken for a comment from the owner
    When the owner edits that comment and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    When the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken again

  # hal-c2 #3476: GitLab writes a merge request `!12`, not `#12`.
  @mc
  Scenario: A GitLab merge request is named as GitLab writes it
    Given "t1" watches "acme/app!12" on GitLab
    When "acme/app!12" is merged on GitLab and the MC reads it
    Then the agent of "t1" is woken about "acme/app!12" by that name

  # Upstream #30403: GitLab comments carried no edit time, so a bot rewriting its comment never
  # woke the watcher; resolving a thread moves GitLab's stamp on every note, which is no edit.
  @mc @backlog @priority-low
  Scenario Outline: A GitLab comment that is <changed> <wakes>
    Given the agent of "t1" watches GitLab merge request "acme/app!12" and was woken for a bot's comment
    When the comment is <changed> and the MC reads "acme/app!12" again
    Then the agent of "t1" <wakes>

    Examples:
      | changed                       | wakes              |
      | rewritten by the bot          | is woken once      |
      | in a thread that was resolved | is not woken again |

  # Checks that pass are news only for a watch that asked for them.
  @mc
  Scenario Outline: Changes that are not worth acting on wake nothing
    When <change> and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken

    Examples:
      | change                                               |
      | its title changes                                    |
      | its checks start running                             |
      | its checks pass without having failed                |
      | a member starts a review without publishing it       |
      | it enters the merge queue                            |

  # hal-c2 #3948, #3222: an agent that waits for green asks for it with `passingChecks`.
  @mc
  Scenario: Checks that pass wake a thread whose watch asked for that
    Given the agent of "t1" watches "acme/app#12" and asked to be woken when its checks pass
    When its checks pass without having failed and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "All checks passed."
    When the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken again
    When the agent of "t1" watches "acme/app#12" again without asking for that
    And a new commit's checks pass and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken again

  # The queue's checks run on the queue's own commit, so the pull request's head stays
  # green when it is dropped: the wake names the queue's run instead of the head's checks.
  @mc
  Scenario: Leaving the merge queue tells the thread how to see the queue's run
    When it leaves the merge queue because its checks failed there and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "gh run list --repo acme/app --event merge_group"
    And the message says "gh-readonly-queue/main/pr-12-"
    When the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken again

  @mc
  Scenario: A pull request that merged after leaving the queue is told as a merge, not a queue failure
    Given the user keeps "t1" active
    When it is merged after leaving the merge queue and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "It was merged."
    And the message does not say "left the merge queue"

  # The snapshot carries whether the pull request is in the queue; the desktop and the phone
  # do not show it yet.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A client shows that a linked pull request is in the merge queue
    When it enters the merge queue and the MC reads "acme/app#12" again
    Then the client shows "acme/app#12" as in the merge queue on thread "t1"

  @mc
  Scenario: Checks that pass after the thread heard they failed are worth one notice
    Given the agent of "t1" was woken because the checks of "acme/app#12" failed
    When its checks pass and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "Checks pass again."
    When the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken again

  @mc
  Scenario: Changes that land before the thread can take them share one wake
    Given the agent of "t1" is working
    When its checks start failing and the MC reads "acme/app#12" again
    And the owner comments and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken
    When the turn of "t1" ends
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "Checks are failing."
    And the message says "New comment from owner-1."

  # Upstream #21314: a wake queued before another provider took over ran on the old provider.
  @mc @priority-high
  Scenario: A wake queued before a provider takeover runs on the provider that took over
    Given a wake about "acme/app#12" is queued for "t1" while it works on Codex
    When Claude takes over "t1" before the wake is delivered
    Then the wake runs on Claude with the thread's current model and options
    And "t1" stays on Claude

  # Upstream #21314: a queued wake was spent on a provider still at its usage limit.
  @mc
  Scenario: A queued wake waits while the thread's provider is at its usage limit
    Given "t1" is on Codex and Codex has reached its usage limit
    And a wake about "acme/app#12" is queued for "t1"
    When the queue resumes
    Then the wake stays queued until Codex is usable again

  # The account the MC reads GitHub as is often the one the agent posts with, so what
  # it posts while the thread works is the agent's own.
  @mc
  Scenario: A comment the agent posts while it works does not wake it
    Given the agent of "t1" is working
    When the agent comments as the account the MC is signed in as and the MC reads "acme/app#12" again
    And the turn of "t1" ends
    Then the agent of "t1" is not woken

  @mc
  Scenario: A review that lands while the agent works still wakes it after the agent's own comment
    Given the agent of "t1" is working
    When a member publishes a review that asks for changes and the MC reads "acme/app#12" again
    And the agent comments as the account the MC is signed in as and the MC reads "acme/app#12" again
    And the turn of "t1" ends
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "New review from member-1 (changes requested)."

  @mc
  Scenario: The message names the pull request and how to read more
    When its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "acme/app#12 https://github.com/acme/app/pull/12"
    And the message says "gh pr checks https://github.com/acme/app/pull/12"
    And the message says "gh api repos/acme/app/pulls/12/reviews"
    And the message says "list_thread_pull_requests"

  # Upstream #29633: a long comment cut inside an emoji kept half of it, and Codex and the Anthropic
  # API refused the wake.
  @mc
  Scenario: A long comment is shortened in the wake without splitting an emoji
    Given a trusted reviewer comments on "acme/app#12" at length with an emoji where the wake shortens it
    When the MC reads "acme/app#12" again
    Then the message quotes the comment shortened to end on a whole character
    And the agent of "t1" receives the wake

  @mc
  Scenario: News the thread already heard does not wake it again
    Given the agent of "t1" was woken because the checks of "acme/app#12" failed
    When the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken again

  @mc
  Scenario: A restart does not wake a thread for what it already heard
    Given the agent of "t1" was woken because the checks of "acme/app#12" failed
    When the MC restarts and reads "acme/app#12" again
    Then the agent of "t1" is not woken again

  @mc
  Scenario: A newly linked pull request is a baseline, not news
    Given pull request "acme/app#13" has failing checks, a conflict and a comment from its owner
    When a client links pull request "acme/app#13" to "t1" and the MC reads it
    Then the agent of "t1" is not woken

  @mc
  Scenario: A pull request linked to two threads wakes both
    Given thread "t2" in "demo" also links pull request "acme/app#12", which the MC has read once
    When its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the agent of "t2" is woken once about "acme/app#12"

  @mc
  Scenario Outline: A settled or archived thread is never woken
    Given thread "t1" is <put away>
    When its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken

    Examples:
      | put away |
      | settled  |
      | archived |

  # The user can turn the wakes off for the whole MC. Links still sync for
  # the UI; only the waking stops, and the news is not marked heard.
  @mc
  Scenario: With pull request wakes off, news wakes nothing but the link still syncs
    Given the user has turned pull request wakes off
    When its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken
    And thread "t1" shows "acme/app#12" with failing checks

  # A wake starts a real agent, which a scratch MC on a copy of real data must
  # never do: without automatic actions it wakes nothing, whatever the switch.
  @mc
  Scenario: An MC without automatic actions wakes nothing, but the link still syncs
    Given the MC runs without automatic actions
    When its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken
    And thread "t1" shows "acme/app#12" with failing checks

  @mc
  Scenario: Turning pull request wakes back on tells what changed in one message
    Given the user has turned pull request wakes off
    When the owner comments and the MC reads "acme/app#12" again
    And its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken
    When the user turns pull request wakes on
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "New comment from owner-1."
    And the message says "Checks are failing."

  @mc
  Scenario: A wake names the checks that failed, with their links
    When its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "Failing checks: ci/test (https://github.com/acme/app/actions/runs/42)."

  @mc
  Scenario Outline: A thread brought back hears what it missed in one message
    Given thread "t1" is <put away>
    When the owner comments and the MC reads "acme/app#12" again
    And its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken
    When a client <brings it back> "t1"
    And the MC reads "acme/app#12" again
    Then the agent of "t1" is woken once about "acme/app#12"
    And the message says "New comment from owner-1."
    And the message says "Checks are failing."

    Examples:
      | put away | brings it back |
      | settled  | unsettles      |
      | archived | unarchives     |

  # Upstream #21155: a watch that ends keeps the check and conflict state it reported, so
  # watching the pull request again does not repeat news the thread already got.
  @mc
  Scenario Outline: A thread brought back is not told again what it heard before
    Given the agent of "t1" was woken because the checks of "acme/app#12" passed
    And thread "t1" is <put away>
    When a client <brings it back> "t1"
    And the MC reads "acme/app#12" again with nothing changed
    Then the agent of "t1" is not woken

    Examples:
      | put away | brings it back |
      | settled  | unsettles      |
      | archived | unarchives     |

  # A delegated task's child stops owning its pull requests when its task ends, so
  # their reviews wake the thread that delegated it, which may have handed the work
  # to a newer task, instead of reviving the old child beside it.
  @mc
  Scenario: A finished task's pull requests pass to the thread that delegated it
    Given thread "worker" works on a task "t1" delegated and links pull request "acme/app#14", which the MC has read once
    When the task of "worker" ends
    Then thread "t1" links "acme/app#14"
    And thread "worker" no longer links "acme/app#14"
    When a member publishes a review that asks for changes and the MC reads "acme/app#14" again
    Then the agent of "worker" is not woken
    And the agent of "t1" is woken once about "acme/app#14"

  @mc
  Scenario: News the finished task was not told yet reaches the thread that delegated it
    Given thread "worker" works on a task "t1" delegated and links pull request "acme/app#14", which the MC has read once
    And the agent of "worker" is working
    When the owner comments and the MC reads "acme/app#14" again
    And the task of "worker" ends
    And the MC reads "acme/app#14" again
    Then the agent of "worker" is not woken
    And the agent of "t1" is woken once about "acme/app#14"
    And the message says "New comment from owner-1."

  @mc
  Scenario: The thread that delegated keeps what it heard of a pull request it links too
    Given thread "worker" works on a task "t1" delegated and links pull request "acme/app#12", which the MC has read once
    And the agent of "worker" is working
    And the agent of "t1" was woken because the checks of "acme/app#12" failed
    When the task of "worker" ends
    Then thread "worker" no longer links "acme/app#12"
    When the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken again
    And the agent of "worker" is not woken

  @mc
  Scenario: A handover cut short completes once there is news
    Given thread "worker" works on a task "t1" delegated and links pull request "acme/app#14", which the MC has read once
    And the task of "worker" ended without handing its pull requests over
    When the owner comments and the MC reads "acme/app#14" again
    And the MC reads "acme/app#14" again
    Then thread "worker" no longer links "acme/app#14"
    And the agent of "worker" is not woken
    And the agent of "t1" is woken once about "acme/app#14"
    And the message says "New comment from owner-1."

  @mc
  Scenario Outline: A handover cut short completes on a child put away since
    Given thread "worker" works on a task "t1" delegated and links pull request "acme/app#14", which the MC has read once
    And the task of "worker" ended without handing its pull requests over
    And thread "worker" is <put away>
    When the owner comments and the MC reads "acme/app#14" again
    And the MC reads "acme/app#14" again
    Then thread "worker" no longer links "acme/app#14"
    And the agent of "t1" is woken once about "acme/app#14"
    And the message says "New comment from owner-1."

    Examples:
      | put away |
      | settled  |
      | archived |

  @mc
  Scenario: Unlinking the pull request stops the wakes
    When a client unlinks pull request "acme/app#12" from "t1"
    And its checks start failing and the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken

  @mc
  Scenario: A host that cannot be reached wakes nothing
    Given the host cannot be reached
    When the MC reads "acme/app#12" again
    Then the agent of "t1" is not woken
    And thread "t1" still shows "acme/app#12" as open

  # Upstream #29450: a watch stopped after eight failed reads, so a long outage cut off every later
  # check and review update.
  @mc
  Scenario: A watch outlasts a long outage of its host
    Given "t1" watches "acme/app#12"
    And the host cannot be reached for 30 minutes
    When the host answers again and the checks of "acme/app#12" have passed
    Then the agent of "t1" is woken once to say the checks passed

  # Upstream #29450: repeated known permanent failures, such as access refusals, still stop
  # the watch and notify the agent. Each host refuses in its own words (#3298): GitHub with
  # FORBIDDEN, Bitbucket with a 403, Forgejo with a 404 for a repository this account cannot
  # see (as for one that is gone), Azure DevOps with az's TF401019, GitLab with a 403 or a
  # 404 for a project this account cannot see. A sign-in the host
  # rejects (HTTP 401) is no refusal of the pull request, and keeps the watch.
  @mc @priority-low
  Scenario Outline: A watch the host keeps refusing ends and says so
    Given "t1" watches "<pull request>" on <host>
    When the host refuses access to "<pull request>" read after read
    Then the watch of "<pull request>" ends
    And the agent of "t1" is told the watch stopped because the host refused access

    Examples:
      | host         | pull request           |
      | GitHub       | acme/app#12            |
      | Forgejo      | acme/forge#7           |
      | Bitbucket    | acme/shop#5            |
      | Azure DevOps | acme/shop/_git/shop#42 |
      | GitLab       | acme/app!12            |

  # Upstream #29450: a pull request the host refuses from its very first read has nothing to
  # show, and was read every minute for good, its agent never told.
  @mc @priority-low
  Scenario: A watch the host refuses from its first read ends and says so
    When "t1" links "acme/app#13", which the host refuses from its first read on
    Then the watch of "acme/app#13" ends
    And the agent of "t1" is told the watch stopped because the host refused access

  # Upstream #30291: one sweep read no pull request until every host had answered, so one slow
  # host held back every other watched pull request's wake.
  @mc @priority-low
  Scenario: A slow host does not hold back wakes from other hosts
    Given "t1" watches "acme/app#12" on github.com and "t2" watches "corp/api#7" on a GitHub Enterprise host
    And the GitHub Enterprise host is taking many seconds to answer
    When the checks of "acme/app#12" start failing and the MC reads both again
    Then the agent of "t1" is woken without waiting for the GitHub Enterprise host

  # Upstream #18775: a failed optional check stopped a Forgejo watch from passing.
  @mc @priority-low
  Scenario: A Forgejo watch passes when the required checks pass
    Given a thread watches the checks of a Forgejo pull request whose branch requires "ci/test"
    When "ci/test" passes and an optional "ci/lint" fails
    Then the thread hears that the required checks passed

  # Upstream #26183: required-check globs became backtracking regexes, and a pattern with many
  # stars blocked the server for every client.
  @mc @priority-high
  Scenario: A Forgejo required-check pattern with many wildcards does not stall the MC
    Given a thread watches the checks of a Forgejo pull request whose branch requires "*a*a*a*a*a*a*a*a*a*a*a*a*b"
    When the MC compares it with check names 200 characters long
    Then the comparison finishes at once
    And other clients of the MC are answered meanwhile

  # Upstream #26183: "*" and "**" match any run of characters, "/" included, and "?" one
  # character; patterns with classes, choices or escapes are reported as not evaluable.
  @mc @priority-low
  Scenario Outline: A Forgejo required-check pattern is matched as a glob
    Given a thread watches the checks of a Forgejo pull request whose branch requires "<pattern>"
    When a check named "<name>" reports
    Then the requirement <result>

    Examples:
      | pattern | name          | result                       |
      | ci/*    | ci/test/linux | matches it                   |
      | ci/**   | ci/test/linux | matches it                   |
      | ci/tes? | ci/test       | matches it                   |
      | ci/tes? | ci/tests      | does not match it            |
      | ci/[ab] | ci/a          | is reported as not evaluable |

  # Upstream #16668: Forgejo reports a job that did not run as "skipped", which was read as pending
  # and kept the watch open after every job had finished.
  @mc @priority-low
  Scenario Outline: A Forgejo job that did not run does not keep the watch waiting
    Given a thread watches the checks of a Forgejo pull request
    When "ci/test" passes and "ci/docs" reports "<state>"
    Then the watch counts "ci/docs" as <counted> and the checks as finished

    Examples:
      | state   | counted |
      | skipped | skipped |
      | warning | neutral |

  # Upstream #24871: Forgejo dates statuses to the second, so a pending status could replace the
  # final one it shared a second with.
  @mc @priority-low
  Scenario: A Forgejo check that finished within a second of starting counts as finished
    Given a thread watches the checks of a Forgejo pull request and asked to be woken when they pass
    When "ci/test" reports pending and then success in the same second
    Then the watch counts "ci/test" as passed
    And the thread is woken with "All checks passed"

  # Upstream #23904: the watch said the required checks passed while other jobs still ran, and
  # never woke the thread when they finished.
  @mc
  Scenario: A watch that reported required checks early wakes once more when the rest finish
    Given a thread watches the checks of a pull request whose branch requires "ci/test"
    And the thread heard that "ci/test" passed while "ci/e2e" was still running
    When "ci/e2e" passes on the same commit
    Then the thread is woken once with "All 2 checks passed"
    And a later optional job on that commit does not wake it again

  # Upstream #39596: a thread told that a check had failed never heard when the others were done.
  @backlog @mc
  Scenario: A watch that reported a failed check wakes once more when the rest finish
    Given a thread watches the checks of a pull request
    And the thread heard that "ci/lint" failed while "ci/e2e" and "ci/unit" were still running
    When both of them pass on the same commit
    Then the thread is woken once, told that every check has finished, 2 passed and "ci/lint" still failing
    And a later job that passes on that commit does not wake it again
    But a check waiting for a maintainer's approval counts as still running

  # Upstream #23863: a GitHub workflow that skips the change, such as a docs-only one, reports no
  # checks at all, and the watch waited forever.
  @mc
  Scenario: A watched GitHub pull request with no checks wakes the thread once
    Given a thread watches the checks of a GitHub pull request
    When no check appears on its latest commit for more than 15 minutes
    Then the thread is woken once, told no checks have reported
    And the message does not say the checks passed
    And neither a restart nor watching it again wakes the thread for that commit again

  # Upstream #25437: nothing on the host changed when the 15 minutes passed, so the notice waited
  # for the next full reread, about 30 minutes in.
  @backlog @mc @priority-low
  Scenario: A watched pull request with no checks is told within minutes of the deadline
    Given a thread watches the checks of a GitHub pull request
    And nothing about the pull request changes on GitHub
    When 15 minutes pass with no check on its latest commit
    Then the thread is told no checks have reported within the next two minutes
    And its comments are not read any more often

  # Upstream #23863: a watch whose checks were seen is not told that none reported.
  @mc @priority-low
  Scenario: A GitHub pull request whose checks were seen does not count as having none
    Given a thread watches a GitHub pull request whose checks were seen running on its latest commit
    When no check is listed for more than 15 minutes
    Then the thread is not told no checks have reported

  # Upstream #18835: an edit beyond the first page of replies kept the cached reply.
  # Reading every thread's replies each sweep is a cost to decide (hal-c2/hal-c2#3294).
  @backlog @mc @priority-low
  Scenario: An edited reply deep in a review thread reaches the watching agent
    Given a thread watches a review thread with more replies than fit in one page
    When a reviewer edits a reply on a later page
    Then the thread reads the edited reply

  # Upstream #24599: a watched pull request whose workflows wait for a maintainer's approval
  # told the agent nothing, or read as green when the runs could not be read.
  @mc
  Scenario: A watched pull request whose checks await approval tells the agent once
    Given the agent watches pull request 42
    And the workflows of its head commit are waiting for a maintainer to approve them
    When the MC checks the pull request
    Then the agent is woken once for that head, told the checks await approval
    And the hold stays through a failed read or an MC restart
    And checks that could not be read never count as passing
  # Upstream #21239: a pull request wake queued behind other work started after its watch had
  # stopped, its link was gone, its head had moved or the pull request had finished.
  @mc
  Scenario Outline: A queued wake that went stale is dropped when its turn comes
    Given a wake about "acme/app#7" is queued behind the running turn of "t1"
    And "later" is queued after it
    When <change> before the running turn ends
    Then the wake is dropped without reaching the agent
    And "later" runs next

    Examples:
      | change                                   |
      | the user stops watching "acme/app#7"     |
      | "acme/app#7" is unlinked from "t1"       |
      | a new commit is pushed to "acme/app#7"   |

  # Upstream #27953: a closed pull request whose activity could not be read kept its watch going;
  # the watch then told the agent to watch it again, and the agent did, over and over.
  @mc
  Scenario: A watch on a closed pull request ends even when its activity cannot be read
    Given "t1" watches "acme/app#12"
    And "acme/app#12" was closed and its activity cannot be read
    When the watch reads "acme/app#12"
    Then the watch ends as closed
    And a watch that gives up tells the agent to watch again only a pull request that is still open
  # Upstream #34624: GitHub's statusCheckRollup omitted queued workflow runs that had not yet spawned jobs, waking PR watch too early.
  @mc
  Scenario: Pull request watch waits for queued GitHub workflow runs
    Given a pull request watch is waiting for checks to finish on a GitHub pull request
    And a GitHub Actions workflow run for the pull request head is queued with no check runs created yet
    When the MC polls the pull request
    Then the watch keeps waiting until the queued workflow run completes instead of waking as all checks passed
  # Upstream #34884: when an agent started watching a pull request after a mid-turn self-settle
  # request had already been deferred, turn end still settled the thread and stopped the new watch.
  @mc
  Scenario: Starting a pull request watch cancels a deferred mid-turn settle
    Given a running turn asked to settle the thread at turn end
    When the agent starts watching a pull request later in the same turn
    Then the deferred settle is cancelled
    And when the turn ends, the thread stays open and the pull request watch stays active

  @mc
  Scenario: Asking to settle again after starting a watch settles the thread at turn end
    Given a running turn asked to settle the thread at turn end
    And the agent starts watching a pull request later in the same turn
    When the running turn asks to settle the thread again before it ends
    Then when the turn ends, the thread settles

  # Upstream #35109: a sync pass that saw changes on several watched PRs sent one wake per PR,
  # flooding the thread with back-to-back turns; combined wakes now fire once whether idle or queued,
  # and stale PR sections are stripped if a PR is unwatched, merged, closed or superseded before promotion.
  @mc
  Scenario: One sync pass changing several watched pull requests wakes their thread once
    Given a thread watches three pull requests that all change in the same sync pass
    When the watch pass runs while the thread is idle or busy
    Then the thread receives a single combined wake covering all three pull requests
    And if one of those pull requests is unwatched, closed, merged or moves to a new head before a queued combined wake runs, the delivered wake is rebuilt with only the remaining current pull requests
    And if all of them have become stale before promotion, the queued wake is cancelled

  # Upstream #37032: PR watch wakes quote a bot comment's text, not its HTML.
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A review wake quotes the bot's words
    Given a review bot starts a comment with a long HTML badge followed by a warning about `Promise<void>`
    When the comment wakes the thread
    Then the quote omits the badge before shortening the text and keeps `Promise<void>` intact

  # Upstream #33452: a failed comments read no longer hides PR check updates.
  @mc @plugin-github
  Scenario: A failed comment read still lets check updates wake the agent
    Given the agent watches a pull request for check changes
    When a check finishes and the MC can read the checks but cannot read comments
    Then the agent wakes with the new check result

  # Upstream #23522: starting a pull request watch treated the first observed head SHA as a change and woke the thread for checks and conflicts that already existed.
  @mc
  Scenario: Starting a pull request watch baselines existing checks and conflicts
    Given a pull request already has completed check results or merge conflicts on its current head commit
    When a thread starts watching that pull request
    Then the first read establishes a baseline without waking the thread for results that already existed

  # Upstream #39116: checks that failed during the watch's first read were taken for old news.
  @backlog @mc
  Scenario: Checks that fail while a watch is starting wake the thread
    Given the checks of "acme/app#12" are still running
    When the agent of "t1" watches "acme/app#12" and ends its turn
    And the first time the MC reads "acme/app#12" one of its checks has failed
    Then the agent of "t1" is woken about the failed check

  # Upstream #37741: checks that passed before the watch's first read, up to two minutes later, never woke the thread.
  @backlog @mc @priority-high
  Scenario: Checks that pass seconds after a watch starts wake the thread
    Given the checks of "acme/app#12" are still running
    When the agent of "t1" starts watching "acme/app#12" and asks to be woken when its checks pass
    Then "acme/app#12" is read at once, not at the next round of reads
    When its checks pass half a minute later
    Then the agent of "t1" is woken once about them

  # Upstream #24141: watching a pull request never woke the thread when GitHub's merge queue dropped it because the PR head's own checks stayed green.
  @mc
  Scenario: Watching a pull request wakes the thread when GitHub's merge queue drops it
    Given a thread is watching a pull request queued in GitHub's merge queue whose head checks remain green
    When GitHub removes the pull request from the merge queue
    Then the watch wakes the thread once with the merge queue removal reason

  # Upstream #34638: GitLab merge request watches lacked a cheap watch fingerprint and performed
  # full multi-request reads on every poll while a pipeline ran.
  @mc
  Scenario: GitLab merge request watches check a single-query fingerprint before performing full reads
    Given a thread is watching an open GitLab merge request whose state and checks have not changed
    When the watcher polls the merge request
    Then it checks a single-query GraphQL fingerprint first and skips the full multi-call read when nothing changed

  # Upstream #30312: GitLab merge request watches discarded detailed_merge_status "need_rebase" and
  # never woke the watching thread when a rebase became required.
  @mc
  Scenario: GitLab merge request watches wake the thread when a rebase becomes required
    Given a thread is watching an open GitLab merge request whose head SHA and CI checks stay unchanged
    When GitLab begins reporting that the merge request requires a rebase
    Then the watch detects the change and wakes the thread with the rebase-required update
