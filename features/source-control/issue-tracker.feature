# Sources:
#   plugins/issue-tracker/plugin.json (settings, permissions, page, shipped flow, node types)
#   plugins/issue-tracker/flows/triage.json (shipped opened-issue triage flow)
#   plugins/issue-tracker/mc/issue_tracker.ex (looking, triage runs, proposals, implementing)
#   plugins/issue-tracker/mc/flow_nodes.ex (issue-tracker.triage and issue-tracker.apply flow nodes)
#   plugins/issue-tracker/mc/triage.ex (report shape, what applying a proposal asks GitHub for)
#   plugins/issue-tracker/ui/IssuesPage.qml, IssueTrackerSettings.qml
#   apps/server-ex/lib/hal_c2/issues.ex (issues through gh: list, detail, update, comment)
#   apps/server-ex/lib/hal_c2/plugins/host.ex (issues, projects, providers, threads for plugins)
#   docs/user/issue-tracker.md
#   https://github.com/hal-c2/hal-c2/issues/3906 (the Issues page on a phone or in a narrow window)
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features source-control/issue-tracker.feature
# (steps in test/steps/source_control/issue_tracker_steps.exs and
# test/steps/source_control/issue_tracker_flow_steps.exs). The page is covered
# by the QML tests in plugins/issue-tracker/test against a fake MC part, and its
# desktop scenarios run in apps/desktop/shell/tests/features against a fake of
# the MC part (steps in apps/desktop/shell/tests/features/steps/issue_tracker.rs).

@plugin-issue-tracker
Feature: Issue tracker
  The issue-tracker plugin is the triage queue in front of a repository's GitHub
  issues. It lists the open issues of the repositories it follows, and agents the
  user picks prioritise them, draft follow-up questions for their reporters, and
  summarise them. What an agent wants to change comes back as a proposal: nothing
  reaches GitHub until the user applies it. From an issue, the implementing agent
  starts work in a thread of its own and is asked to open a pull request that
  closes the issue.

  Background:
    Given an MC running the plugin "issue-tracker" over GitHub issues
    And the project "api" whose remote is "acme/api" on GitHub
    And "issue-tracker" follows "acme/api"

  Rule: The queue lists what GitHub has

    @mc @desktop
    Scenario: The open issues of a followed repository are listed
      Given "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      When the tracker looks at GitHub
      Then #7 and #9 are listed with their titles, authors and labels

    @mc
    Scenario: Only issues with the followed label are listed
      Given "issue-tracker" follows only issues labelled "triage"
      And "acme/api" has the open issue #7 labelled "triage" and #9 without it
      When the tracker looks at GitHub
      Then GitHub is asked only for issues labelled "triage"
      And #7 is listed and #9 is not

    @mc
    Scenario: With no repositories chosen, every GitHub project on the MC is followed
      Given "issue-tracker" follows no repositories in particular
      And "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      When the tracker looks at GitHub
      Then #7 and #9 are listed with their titles, authors and labels

    @mc @desktop
    Scenario: A repository GitHub cannot be read for says so, and the rest still list
      Given "issue-tracker" also follows "acme/web"
      And "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      And the issues of "acme/web" cannot be read
      When the tracker looks at GitHub
      Then #7 and #9 are listed with their titles, authors and labels
      And the tracker says "acme/web" could not be read

    @mc @desktop
    Scenario: Looking again is the user's to ask for
      Given "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      And the tracker has looked at GitHub
      When the user asks the plugin to look now
      Then the tracker looks at GitHub again

    @desktop
    Scenario: The queue lists the highest priority first
      Given "acme/api" has the open issues #7 labelled "priority: low", #9 labelled "priority: high" and #3 with no priority
      When the user opens the Issues page
      Then the queue lists #9, then #7, then #3
      And issues of the same priority list newest activity first

    @desktop
    Scenario: The queue can be ordered by activity or by when issues were opened
      Given "acme/api" has the open issues #7 and #9, #9 opened later and #7 updated later
      When the user sorts the queue by "Newest"
      Then the queue lists #9, then #7
      When the user sorts the queue by "Recently updated"
      Then the queue lists #7, then #9

    @desktop
    Scenario: Searching narrows the queue
      Given "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      When the user searches the queue for "flaky"
      Then only #9 is listed
      When the user searches the queue for "#7"
      Then only #7 is listed

    @mc @desktop
    Scenario: An issue opens with its body and where it stands
      Given "acme/api" has the open issue #7, blocked by #5, in the milestone "Beta"
      When the user opens #7
      Then they get #7 with its body, milestone and the issue blocking it

    # The page's QML tests cover this (tst_IssuesNarrow); the feature runners have no step
    # that narrows a plugin's page.
    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: In a narrow window the Issues page shows the issue under the list
      Given a narrow window
      And "acme/api" has the open issue #7 "Add limits"
      When the user opens #7
      Then its body and buttons are shown under the list of issues

  Rule: Triage agents propose; the user decides what reaches GitHub

    @mc @desktop
    Scenario: The prioritising agent ranks a repository's queue
      Given "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      And the tracker has looked at GitHub
      When the user asks for "acme/api" to be prioritised
      Then a prioritising run is running in a thread of the configured agent
      And its thread is asked with the queue of "acme/api" filled in

    @mc
    Scenario: A prioritising report waits as a proposal
      Given a prioritising run on "acme/api"
      When its agent reports #9 before #7, #9 "high" and #7 "low", each with a reason
      Then the run is proposed with that order and those priorities
      And GitHub is asked for nothing

    @mc @desktop
    Scenario: Applying a prioritising proposal sets the priority labels
      Given a proposed prioritising run with #9 "high" and #7 "low"
      When the user applies the proposal
      Then GitHub is asked to label #9 "backend" and "priority: high"
      And GitHub is asked to label #7 "priority: low"
      And the triage run is applied

    @mc @desktop
    Scenario: The follow-up agent drafts a question for an issue's reporter
      Given #7 "Add limits" by "dana" says "Limits would be nice."
      When the user asks for a follow-up on #7
      Then a follow-up run is running in a thread of the configured agent
      And its thread is asked with #7, its body and its reporter filled in

    @mc @desktop
    Scenario: Applying a follow-up proposal posts its comment
      Given a proposed follow-up run on #7 with the comment "Which limits, and per what?"
      When the user applies the proposal
      Then GitHub is asked to comment "Which limits, and per what?" on #7
      And the triage run is applied

    @mc
    Scenario: A follow-up report on another issue is sent back
      Given a follow-up run on #7
      When its agent reports a comment for #9
      Then the triage agent is told "Report on acme/api#7 and nothing else."
      And the triage run is still running

    @mc
    Scenario: A follow-up that finds nothing missing has nothing to apply
      Given a follow-up run on #7
      When its agent reports that #7 is ready to work on, with no comment
      Then the run is done with that summary
      And GitHub is asked for nothing

    @mc @desktop
    Scenario: The summarising agent summarises an issue and names its duplicates
      Given "acme/api" has the open issues #7 "Add limits" and #11 "Rate limiting"
      And the tracker has looked at GitHub
      When the user asks for #7 to be summarised
      Then a summarising run is running in a thread of the configured agent
      And its thread is asked with #7 and the other open titles filled in

    @mc
    Scenario: A summarising report shows its summary and duplicates as a proposal
      Given a summarising run on #7
      When its agent reports a summary of #7 naming #11 its duplicate
      Then the run is proposed with the summary and #11 named
      And GitHub is asked for nothing

    @mc
    Scenario: An apply that raises leaves the run proposed, not applying
      Given a proposed prioritising run with #9 "high" and #7 "low"
      And GitHub answers a malformed label for #9
      When the user applies the proposal
      Then the user is told applying raised
      And the run is proposed again
      When GitHub answers #9 normally again
      And the user applies the proposal
      Then the triage run is applied

    @mc @desktop
    Scenario: A proposal the user dismisses reaches nothing
      Given a proposed follow-up run on #7 with the comment "Which limits, and per what?"
      When the user dismisses the proposal
      Then the run is discarded
      And GitHub is asked for nothing

    @mc
    Scenario: A triage agent that ends its turn without reporting fails its run
      Given a follow-up run on #7
      When its agent's turn ends and it never reported
      Then the run is failed, saying it finished without reporting

    @mc
    Scenario: A triage thread reads the queue through the plugin's tools
      Given a prioritising run on "acme/api"
      When its agent reads the queue with the "issue_tracker_read" tool
      Then it gets the open issues the plugin last saw, with their bodies left out

    @mc
    Scenario: An implementing thread cannot report a triage proposal
      Given an implementing thread on #7
      Then it is offered the read tool but not the report tool

    @mc @desktop @backlog-desktop
    Scenario: Each triage action runs on the agent access picked for it
      Given the prioritising agent must ask before acting and the follow-up agent runs automatically
      And "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      And the tracker has looked at GitHub
      When the user asks for "acme/api" to be prioritised
      Then that thread runs with "approval-required"
      When the user asks for a follow-up on #7
      Then that thread runs with "auto"

    @mc
    Scenario: A proposal that only partly reaches GitHub says which part failed
      Given a proposed prioritising run with #9 "high" and #7 "low"
      And GitHub refuses to label #7
      When the user applies the proposal
      Then GitHub is asked to label #9 "backend" and "priority: high"
      And the run stays proposed, told #7 failed

    @mc
    Scenario: Applying again after a partial failure posts nothing twice
      Given a proposed summarising run on #7 with a comment and the label "summary"
      And GitHub refuses to label #7
      When the user applies the proposal
      Then GitHub is asked to comment "The short of it: per-key limits." on #7
      And the run stays proposed, told #7 failed
      When GitHub accepts labelling #7 again
      And the user applies the proposal
      Then GitHub is asked to label #7 "backend" and "summary"
      And the comment was posted exactly once
      And the triage run is applied

    @mc
    Scenario: Applying again after the MC stopped mid-apply finds the comment that landed
      Given a proposed follow-up run on #7 with the comment "Which limits, and per what?"
      And the MC stopped while applying it, after the comment reached GitHub
      When the user applies the proposal
      Then GitHub is not asked to comment on #7 again
      And the triage run is applied

    @mc
    Scenario: Applying again after the MC stopped before the comment landed posts it once
      Given a proposed follow-up run on #7 with the comment "Which limits, and per what?"
      And the MC stopped while applying it, before the comment reached GitHub
      When the user applies the proposal
      Then GitHub is asked to comment "Which limits, and per what?" on #7
      And the comment was posted exactly once
      And the triage run is applied

    @desktop @tui
    Scenario: The queue shows every triage run and how it stands
      Given triage runs on #7 that are running, failed, and done with nothing to apply
      Then the queue lists each run with how it stands
      And of those only the run with nothing to apply offers anything, to dismiss it

    @desktop @tui
    Scenario: An Apply another caller took over is applied only once the run says so
      Given #7 is listed with a proposed follow-up
      And another caller takes over applying it as the user applies it
      When the user applies the proposal in the queue
      Then the user is told it is still being applied
      When the other caller's apply fails with "#7: gone"
      Then the user is told applying failed with "#7: gone"

  Rule: The shipped triage flow runs opened issues through a proposal

    @mc
    Scenario: The triage flow ships turned off by default
      Then the shipped triage flow is present and turned off

    @mc
    Scenario: Opening an issue runs the triage flow through a proposal to GitHub
      Given the shipped triage flow is enabled for "acme/api"
      When issue #12 "Crash on empty input" by "dana" saying "No stack trace." is opened on "acme/api"
      Then the triage flow starts a triage agent on #12
      When the flow's triage agent reports the follow-up comment "Can you share the stack trace?" on #12
      Then the triage flow waits on a proposal naming #12 and "Can you share the stack trace?"
      And GitHub is asked for nothing
      When the user approves the triage flow's proposal
      Then the triage flow finishes
      And GitHub is asked to comment "Can you share the stack trace?" on #12

    @mc
    Scenario: Rejecting the triage flow's proposal leaves GitHub untouched
      Given the shipped triage flow is enabled for "acme/api"
      When issue #12 "Crash on empty input" by "dana" saying "No stack trace." is opened on "acme/api"
      Then the triage flow starts a triage agent on #12
      When the flow's triage agent reports the follow-up comment "Can you share the stack trace?" on #12
      Then the triage flow waits on a proposal naming #12 and "Can you share the stack trace?"
      When the user rejects the triage flow's proposal
      Then the triage flow finishes
      And GitHub is asked for nothing

    @mc
    Scenario: A triage report with nothing to change finishes without proposing
      Given the shipped triage flow is enabled for "acme/api"
      When issue #12 "Crash on empty input" by "dana" saying "Full repro attached." is opened on "acme/api"
      Then the triage flow starts a triage agent on #12
      When the flow's triage agent reports that #12 needs no follow-up
      Then the triage flow finishes without proposing
      And GitHub is asked for nothing

    @mc
    Scenario: Opening a pull request does not start triage
      Given the shipped triage flow is enabled for "acme/api"
      When pull request #15 "Fix crash" by "dana" is opened on "acme/api"
      Then the triage flow finishes without starting a triage agent
      And GitHub is asked for nothing

  Rule: Implementing an issue is work in a thread of its own

    @mc @desktop
    Scenario: Implementing starts the implementing agent on the issue
      Given #7 "Add limits" by "dana" says "Limits would be nice."
      When the user asks to implement #7
      Then a thread in a new worktree of "api" starts on #7
      And it is asked to open a pull request that closes #7

    @mc @desktop
    Scenario: The last implementing thread of an issue shows beside it
      Given an implementing thread on #7 whose turn has finished
      Then #7 shows its implementing thread done

    @mc
    Scenario: Implementing the same issue again starts fresh work
      Given an implementing thread on #7 whose turn has finished
      When the user asks to implement #7
      Then another thread in a new worktree of "api" starts on #7

    # An MC started from a git hook has these (hal-c2/hal-c2#3101).
    @mc
    Scenario: The branch for fresh work is free in the project whatever repository the MC's environment names
      Given an implementing thread on #7 whose turn has finished
      And the MC's own environment has GIT_DIR or GIT_WORK_TREE pointing at another repository
      When the user asks to implement #7
      Then another thread in a new worktree of "api" starts on #7

    @mc
    Scenario: Implementing an issue of a repository with no project on the MC says so
      When the user asks to implement #3 of "acme/web"
      Then no implementing thread starts
      And the user is told to add a checkout of "acme/web" as a project

  Rule: Settings the plugin refuses stay unsaved

    @mc @desktop
    Scenario Outline: Settings that name nothing to follow or no agent are refused
      When the user saves the settings with <setting>
      Then the save is refused, told "<reason>"

      Examples: Reached from the page
        | setting                             | reason                                          |
        | an empty follow-up prompt           | followUpPrompt: the prompt cannot be empty.     |

      # The page offers only the MC's GitHub repositories, always names an
      # agent, and looks at most once a minute: these reach the MC by hand.
      @backlog-desktop
      Examples: Only the MC is asked
        | setting                             | reason                                          |
        | a repository "acme"                 | repositories: give each as owner/name.         |
        | no agent for prioritising           | prioritising: name the agent that runs it.      |
        | looking every 0 minutes             | pollMinutes: look at most once a minute.        |

  Rule: The terminal reaches every machine's queue and starts agents from it

    @tui
    Scenario: The terminal picks whose queue to read
      Given this machine is clustered with "studio", which is connected
      When the user opens the issue queue of "studio"
      Then the queue lists #3 of "acme/web"

    @tui
    Scenario: A machine that is offline says so instead of showing an empty queue
      Given this machine is clustered with "studio", which is connected, and "attic", which is offline
      When the user opens the issue queue of "attic"
      Then the user is told "attic" is offline

    @tui
    Scenario: The terminal reaches a queue on another machine when its own MC lacks the plugin
      Given this machine is clustered with "studio", which is connected
      And only "studio" runs the plugin "issue-tracker"
      When the user opens the issue queue, which offers only "studio"
      Then the queue lists #3 of "acme/web"

    @tui
    Scenario: The terminal asks for a repository's queue to be prioritised
      When the user asks the queue to prioritise "acme/api"
      Then the prioritising agent is started on "acme/api"

    @tui
    Scenario: The terminal asks the prioritising agent on another machine
      Given this machine is clustered with "studio", which is connected
      When the user prioritises "acme/web" from the queue of "studio"
      Then "env-studio" is asked to prioritise "acme/web", not this machine

    @tui
    Scenario: The terminal starts the implementing agent on an issue
      Given #7 is listed with a proposed follow-up
      When the user implements #7 from the queue
      Then the implementing agent is started on #7

  Rule: The other clients come later

    @backlog-mobile @mobile @tui
    Scenario: The queue and its proposals show on the phone and in the terminal
      Given #7 is listed with a proposed follow-up
      Then the phone and the terminal show the queue, the proposal, and applying it posts its comment
