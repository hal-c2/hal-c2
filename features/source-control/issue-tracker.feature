# Sources:
#   https://github.com/pingdotgg/t3code/pull/38854
#   https://github.com/pingdotgg/t3code/pull/38294
#   https://github.com/pingdotgg/t3code/pull/38799
#   https://github.com/pingdotgg/t3code/pull/39809
#   https://github.com/pingdotgg/t3code/pull/39738
#   https://github.com/pingdotgg/t3code/pull/39000
#   https://github.com/pingdotgg/t3code/pull/38986
#   https://github.com/pingdotgg/t3code/pull/37930
#   https://github.com/pingdotgg/t3code/pull/37760
#   https://github.com/pingdotgg/t3code/pull/37040
#   https://github.com/pingdotgg/t3code/pull/37814
#   https://github.com/pingdotgg/t3code/pull/19274
#   https://github.com/pingdotgg/t3code/pull/19270
#   https://github.com/pingdotgg/t3code/pull/19261
#   https://github.com/pingdotgg/t3code/pull/19260
#   https://github.com/pingdotgg/t3code/pull/19259
#   https://github.com/pingdotgg/t3code/pull/39232
#   https://github.com/pingdotgg/t3code/pull/39621
#   https://github.com/pingdotgg/t3code/pull/39351
#   https://github.com/pingdotgg/t3code/pull/39159
#   https://github.com/pingdotgg/t3code/pull/38190
#   https://github.com/pingdotgg/t3code/pull/38269
#   https://github.com/pingdotgg/t3code/pull/37968
#   https://github.com/pingdotgg/t3code/pull/38205
#   https://github.com/pingdotgg/t3code/pull/38101
#   https://github.com/pingdotgg/t3code/pull/38069
#   https://github.com/pingdotgg/t3code/pull/38019
#   https://github.com/pingdotgg/t3code/pull/38085
#   https://github.com/pingdotgg/t3code/pull/37971
#   https://github.com/pingdotgg/t3code/pull/37963
#   https://github.com/pingdotgg/t3code/pull/38425
#   https://github.com/pingdotgg/t3code/pull/38537
#   https://github.com/pingdotgg/t3code/pull/38489
#   https://github.com/pingdotgg/t3code/pull/38487
#   https://github.com/pingdotgg/t3code/pull/38423
#   https://github.com/pingdotgg/t3code/pull/38431
#   https://github.com/pingdotgg/t3code/pull/38508
#   https://github.com/pingdotgg/t3code/pull/38263
#   https://github.com/pingdotgg/t3code/pull/38387
#   https://github.com/pingdotgg/t3code/pull/38383
#   https://github.com/pingdotgg/t3code/pull/38309
#   https://github.com/pingdotgg/t3code/pull/38657
#   https://github.com/pingdotgg/t3code/pull/38654
#   https://github.com/pingdotgg/t3code/pull/38256
#   https://github.com/pingdotgg/t3code/pull/38282
#   https://github.com/pingdotgg/t3code/pull/38771
#   https://github.com/pingdotgg/t3code/pull/38356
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

    # Upstream #39159: a project cloned from a fork listed only the repository it was forked from.
    @backlog @mc @desktop
    Scenario: A project cloned from a fork lists the issues of both repositories
      Given the project "fork" has the origin "ana/api" and the upstream "acme/api", both on GitHub
      When the user opens the Issues page
      Then the open issues of "acme/api" and of "ana/api" are listed
      And an issue of either can be opened and commented on
      But an origin on another host, or on another port of the same host, is not followed with it

    @mc @desktop
    Scenario: A repository GitHub cannot be read for says so, and the rest still list
      Given "issue-tracker" also follows "acme/web"
      And "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      And the issues of "acme/web" cannot be read
      When the tracker looks at GitHub
      Then #7 and #9 are listed with their titles, authors and labels
      And the tracker says "acme/web" could not be read

    # Upstream #19261: issues of repositories on GitLab, Azure DevOps and Forgejo.
    @mc @desktop @mobile @backlog
    Scenario Outline: Issues of a repository on <host> are listed and worked on
      Given "issue-tracker" follows the project "web", whose remote is on <host>
      When the tracker looks at <host>
      Then the open <issues> of "web" are listed beside GitHub's
      And the user can comment on one, close it and reopen it, through the sign-in pull requests use

      Examples:
        | host          | issues      |
        | GitLab        | issues      |
        | Azure DevOps  | work items  |
        | Forgejo       | issues      |

    # Upstream #37814: the phone connects Linear and picks each project's team too.
    # Upstream #19274: Linear, a tracker that is no git host, is connected with an API key and bound to a project by team.
    @mc @desktop @mobile @backlog
    Scenario: A Linear team's issues are listed with the project they are bound to
      Given the user connected Linear with an API key and bound the project "api" to the team "ENG"
      When the user opens the Issues page
      Then the open issues of "ENG" are listed beside the GitHub issues of "acme/api"
      And the user can comment on one and close it
      But a change to an issue of a team no project is bound to is refused

    # Upstream #19274: the key is kept as a secret and can be replaced or removed.
    @mc @desktop @mobile @backlog @priority-high
    Scenario: The Linear API key is kept as a secret and can be taken back
      Given the user connected Linear with an API key
      Then the key is not in the settings file nor in anything a client receives
      When the user disconnects Linear
      Then the key is deleted and no Linear issues are listed
      And the user can connect again with another key

    # Upstream #19261: Azure DevOps keeps work items by project, not by repository.
    @mc @backlog @priority-low
    Scenario: Work items shared by several Azure DevOps repositories are listed once
      Given two projects on the MC are checkouts of two repositories of one Azure DevOps project
      When the tracker looks at Azure DevOps
      Then each open work item of that Azure DevOps project is listed once
      And a work item in a state the project counts as finished is listed as closed

    @mc @desktop
    Scenario: Looking again is the user's to ask for
      Given "acme/api" has the open issues #7 "Add limits" and #9 "Flaky test"
      And the tracker has looked at GitHub
      When the user asks the plugin to look now
      Then the tracker looks at GitHub again

    # Upstream #38986: a finished state added to an Azure DevOps project was not known until a restart.
    @backlog @mc @desktop @mobile @priority-low
    Scenario: Looking again at Azure DevOps work items uses the states the project has now
      Given the closed work items of an Azure DevOps project are listed
      And the project gained the finished state "Released" and a work item was moved to it
      When the user asks for the list again
      Then that work item is among the closed ones
      But when Azure DevOps cannot say which states the project has, the user is told so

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

    # Upstream #19260: the list can be narrowed to open or closed issues and to the user's own.
    @mc @desktop @mobile @backlog
    Scenario Outline: The queue can be narrowed to <kind>
      Given "issue-tracker" follows "acme/api" and "acme/web"
      When the user narrows the queue to <kind>
      Then only those are listed, from both repositories
      And scrolling on loads further pages of each repository

      Examples:
        | kind                             |
        | closed issues                    |
        | issues assigned to the user      |
        | issues the user opened           |
        | issues that mention the user     |

    # Upstream #37760: the list can be filtered by labels and assignee and sorted by when issues were opened.
    @mc @desktop @mobile @backlog
    Scenario: The queue is narrowed by labels and by assignee
      Given the open issues of "acme/api" carry the labels "bug" and "docs" and are assigned to "dana" and "lee"
      When the user narrows the queue to the labels "bug" and "docs" and the assignee "dana"
      Then only issues that carry both labels and are assigned to "dana" are listed, on every host
      And the labels and people to choose from can be searched by typing
      And ordering by when issues were opened keeps that narrowing

    @mc @desktop
    Scenario: An issue opens with its body and where it stands
      Given "acme/api" has the open issue #7, blocked by #5, in the milestone "Beta"
      When the user opens #7
      Then they get #7 with its body, milestone and the issue blocking it

    # Upstream #39000: a refresh the host refused took the older comments away.
    @backlog @desktop @mobile
    Scenario: A refresh of an issue that fails keeps the older comments already loaded
      Given the user opened issue #7 and loaded its older comments
      When the user refreshes the issue and the host answers that its rate limit is used up
      Then the user is told why the refresh failed
      And the older comments are still shown

    # Upstream #19260: the issue panel shows the description, the linked pull requests and the activity.
    @desktop @mobile @backlog
    Scenario: An issue shows its conversation and the pull requests linked to it
      Given #7 of "acme/api" has two comments, was relabelled, and pull request #12 closes it
      When the user opens #7
      Then its comments and what happened to it are shown in order
      And pull request #12 is named with its state, and opens from there

    # Upstream #37040: the phone shares one tab between pull requests and issues.
    @mobile @backlog @priority-low
    Scenario: The phone switches between pull requests and issues in one place
      Given the user last looked at pull requests on the phone
      When the user switches that page to issues
      Then the issues of every connected machine are listed
      And the phone opens on issues there the next time, also after it is started again
      And following a link to a pull request switches it back

    # Upstream #19259: issues can be commented on, edited, closed, reopened and reacted to.
    @mc @desktop @mobile @backlog
    Scenario Outline: The user <acts> an issue without leaving HAL-C2
      Given the user has #7 of "acme/api" open
      When the user <acts> it
      Then GitHub <result>, and the open issue shows it
      And a change GitHub refuses is taken back with the reason

      Examples:
        | acts         | result                                   |
        | comments on  | has the comment under the user's account |
        | edits        | has the new title and description        |
        | labels       | has the label on #7                      |
        | assigns      | has the assignee on #7                   |
        | reacts to    | has the reaction on #7                   |

    # Upstream #37930: an issue moves between its tracker's own states instead of only open and closed.
    @mc @desktop @mobile @backlog
    Scenario Outline: An issue on <tracker> moves between that tracker's own states
      Given the user has an open issue on <tracker>
      When the user changes its state
      Then the states offered are <states>, and the chosen one is set on <tracker>
      And an agent can set the same states by name, and is refused a state the issue does not have

      Examples:
        | tracker      | states                                                 |
        | GitHub       | Open, Completed, Not planned and Duplicate             |
        | GitLab       | Open and Closed                                        |
        | Forgejo      | Open and Closed                                        |
        | Linear       | those of the team's workflow, in its order             |
        | Azure DevOps | those of the work item's own type                      |

    # Upstream #19259: an issue outside a project's own repository can be read but not changed.
    @mc @desktop @mobile @backlog
    Scenario: An issue of a repository no project is on can only be read
      Given no project on the MC is a checkout of "other/lib"
      When the user opens #3 of "other/lib" from a link
      Then its body and comments are shown
      And nothing offers to change it, and the MC refuses a change asked for anyway

    # The page's QML tests cover this (tst_IssuesNarrow); the feature runners have no step
    # that narrows a plugin's page.
    @desktop @mobile @backlog-desktop @backlog-mobile
    Scenario: In a narrow window the Issues page shows the issue under the list
      Given a narrow window
      And "acme/api" has the open issue #7 "Add limits"
      When the user opens #7
      Then its body and buttons are shown under the list of issues

    # Upstream #38256: the Issues page showed every project's issues at once; one could then be chosen.
    # Upstream #38799: the choice of one project became a set of projects to hide.
    @mc @desktop @backlog
    Scenario: The user hides the projects whose issues they do not want to see
      Given "issue-tracker" follows "acme/api", "acme/web" and "acme/docs", each with a project on the MC
      When the user hides the project "docs" from the queue
      Then only issues of "acme/api" and "acme/web" are listed, also after the app restarts
      And a project added to the MC later is listed
      When the user hides every project
      Then no issues are read and the user is offered to show all projects again

    # Upstream #38654: Retry restarted every machine's listing and threw away one still on its way.
    @desktop @backlog @priority-low
    Scenario: Trying a failed queue again leaves the other machines' queues alone
      Given the issues of "studio" could not be read and those of "laptop" are still being read
      When the user tries again
      Then only the issues of "studio" are asked for again
      And those of "laptop" show as soon as the read already under way finishes

    # Upstream #38657: Post comment did nothing while an older page of comments was loading.
    @mobile @backlog @priority-low
    Scenario: A comment on an issue is posted while older comments still load
      Given the user opened #7 of "acme/api" on the phone and its older comments are still loading
      When the user posts the comment "Seen on main too"
      Then the comment is posted and shown in the activity of #7
      And a failure to load older comments is told apart from a failure to post

    # Upstream #38309: the shortcut shown on the panel's button did nothing on the Issues page.
    @backlog @desktop
    Scenario: The right panel's shortcut works on the Issues page
      Given the user has #7 open in the right panel of the Issues page
      When the user presses the right panel's shortcut
      Then the right panel closes and the queue stays
      When the user presses the shortcut again
      Then #7 is shown in the right panel again

    # Upstream #38383: GitLab refused the whole read over a field it does not have, so no GitLab issue opened.
    @backlog @mc @desktop
    Scenario: A GitLab issue opens with its description and reactions
      Given the project "runner" is hosted on gitlab.com and its issue #40509 has comments and reactions
      When the user opens the GitLab issue #40509
      Then its description, its comments and the reactions on both are shown

    # Upstream #39621: GitLab before 16.1 does not know reactions on comments, and no issue opened.
    @backlog @mc @desktop
    Scenario: An issue on an older self-managed GitLab opens without its comments' reactions
      Given the project "runner" is hosted on a self-managed GitLab older than 16.1
      When the user opens an issue of it that has comments
      Then its description and comments are shown, without reactions on the comments
      But a sign-in or rate limit error is still reported

    # Upstream #38387: a project whose work item types carry large form layouts failed with an unreadable response.
    @backlog @mc @desktop
    Scenario: Azure DevOps work items are listed whatever the size of the project's form layouts
      Given an Azure DevOps project with 30 work item types whose form layouts take 2 MB
      When the user opens the Issues page
      Then the project's open work items are listed

    # Upstream #38263: a remote on a legacy host, or of a project named after its repository, was called unsupported.
    @backlog @mc @desktop
    Scenario Outline: The work items of an Azure DevOps project are found from any of its remote addresses
      Given the project's remote is "<remote>"
      When the user opens the Issues page
      Then the work items of the Azure DevOps project "Web" are listed
      And a work item's link with or without "DefaultCollection" opens that work item in the project

      Examples:
        | remote                                                  |
        | https://dev.azure.com/acme/_git/Web                     |
        | https://acme.visualstudio.com/Web/_git/shop             |
        | https://acme.visualstudio.com/_git/Web                  |
        | https://acme.visualstudio.com/DefaultCollection/_git/Web |
        | acme@vs-ssh.visualstudio.com:v3/acme/Web/shop           |

    # Upstream #38508: returning to the window cancelled a list still loading, which could take half a minute, and began it again.
    @backlog @desktop
    Scenario: Coming back to the window does not start a loading queue over
      Given the queue of 13 Azure DevOps projects is still loading
      When the user leaves the window and comes back to it
      Then the load goes on from where it was and the queue fills in
      And once it is loaded, coming back to the window refreshes it

    # Upstream #38508: every list read each Azure DevOps project's work item states again.
    @backlog @mc @priority-low
    Scenario: Listing Azure DevOps work items again reuses what is known of the project
      Given the MC listed the work items of an Azure DevOps project a minute ago
      When the MC lists them again
      Then the work items are read again
      But the project's work item states are not, until ten minutes have passed

    # Upstream #39738: a Bug keeps its text in Repro Steps, and read as having no description.
    @backlog @mc @desktop
    Scenario: An Azure DevOps Bug opens with its repro steps
      Given an Azure DevOps Bug whose description is empty and whose repro steps say "Open the cart twice"
      When the user opens it, or an agent reads it
      Then its text is "Open the cart twice"

    # Upstream #39738: an edit went to a description the Bug's form does not show.
    @backlog @mc @desktop
    Scenario: Editing an Azure DevOps Bug's text changes its repro steps
      Given an Azure DevOps Bug whose text is kept in its repro steps
      When its text is changed from HAL-C2
      Then Azure DevOps shows the new text under the Bug's repro steps
      And its description is still empty

    # Upstream #38431: every page of all issues first asked the host who was signed in, doubling the requests.
    @backlog @mc @priority-low
    Scenario: Listing everyone's issues does not ask the host who is signed in
      Given "acme/api" has two pages of open issues
      When both pages are listed without narrowing them to the user's own
      Then GitHub gets one request for each page and none for the signed-in account
      But a list narrowed to the issues assigned to the user asks for the account

    # Upstream #38423: retrying one repository's filter options read every repository's again.
    @backlog @desktop @mobile @priority-low
    Scenario: Retrying the queue's filter choices asks only the repositories that failed
      Given the labels of "acme/api" are offered as filters and those of "acme/web" could not be read
      When the user retries the filter choices twice in a row
      Then only "acme/web" is asked for its labels, once
      And the labels of "acme/api" stay offered

    # Upstream #38487: only the first twenty pull requests that close an issue were read.
    @backlog @mc @desktop
    Scenario: An issue names every pull request that closes it
      Given 21 pull requests are linked as closing #7
      When the user opens #7
      Then all 21 pull requests are named with it

    # Upstream #38489: older comments asked for before a refresh came back after it.
    @backlog @desktop @mobile
    Scenario: Refreshing an issue clears the older comments loaded before it
      Given the user is loading an older page of the comments on #7
      When the user refreshes #7 and the older page arrives afterwards
      Then only the refreshed comments are shown
      And older comments can be loaded again once the refresh is done

    # Upstream #38537: a refresh that failed looked as if it had worked.
    @backlog @desktop @mobile
    Scenario: An issue that could not be refreshed says why
      Given the user has #7 open
      When the user refreshes #7 and GitHub answers that its rate limit is exceeded
      Then #7 stays as it was read before, with a notice that says the rate limit is exceeded
      And the notice goes away when the user refreshes again

    # Upstream #38425: given a Linear link, the issue was read twice, and a rate limit on the second read failed the agent's call.
    @backlog @mc @priority-low
    Scenario: An agent given a Linear issue's link reads the issue once
      Given the MC is connected to the Linear workspace "acme"
      When an agent reads or links the issue at "https://linear.app/acme/issue/ENG-12"
      Then Linear gets one request for the issue
      And the agent is given the issue

    # Upstream #39809: searching for one team's issue also found the same number of every other team.
    @backlog @mc @desktop @mobile @priority-low
    Scenario: A Linear identifier finds the issue of the team it names
      Given the queue follows the Linear teams "ENG" and "OPS", each with an issue 42
      When the user searches the queue for "eng-42"
      Then "ENG-42" is listed and "OPS-42" is not
      And an issue that mentions "ENG-42" in its title is listed too
      But searching for "42" lists both

    # Upstream #37963: an issues filter setup had to be rebuilt by hand every time.
    @backlog @desktop @mobile
    Scenario: A filtered issue queue is saved as a named view and restored
      Given the user narrowed the queue to closed issues assigned to them that mention "crash"
      When the user saves the queue's view as "Issues Assigned to Me"
      And the user clears the filters and then chooses "Issues Assigned to Me"
      Then the queue's search, filters and sort order are as they were saved
      And the issue that was open stays open
      And the saved view can be updated, renamed and deleted

    # Upstream #37971: a search with no matches emptied the label and assignee filters, so the user
    # could not change them to find something.
    @backlog @mc @desktop @mobile
    Scenario: The issue filters keep their choices when nothing matches
      Given "acme/api" has open issues with the labels "bug" and "docs", assigned to "dana" and "lee"
      When the user searches the queue for "zzz" and nothing matches
      Then the label filter still offers "bug" and "docs"
      And the assignee filter still offers "dana" and "lee"

    # Upstream #38085: choosing one tracker removed every other one from the menu until All was chosen.
    @backlog @mc @desktop @mobile
    Scenario: Choosing one tracker keeps the others on offer
      Given "issue-tracker" follows repositories on GitHub and on GitLab
      When the user narrows the queue to GitHub
      Then only GitHub's issues are listed
      And GitLab is still offered as a tracker to narrow to

    # Upstream #38019: the Azure CLI failed on the call that read the work items, so the list was an error.
    # Upstream #38069: an organization without a profile service failed on looking up who is signed in.
    @backlog @mc @desktop @mobile @priority-low
    Scenario Outline: The work items of an Azure DevOps project are listed
      Given "issue-tracker" follows a project on Azure DevOps with the open work item 1 "Ship it"
      And the user is signed in to <organization>
      When the tracker looks at Azure DevOps
      Then work item 1 is listed with its title, and no error is shown

      Examples:
        | organization                                             |
        | an organization that can say who the user is             |
        | an organization that has no profile service to ask       |

    # Upstream #38101: GitLab answered the notes in pages shorter than asked for, which was taken for the
    # end, so a close, an assignment or a rename after the first page was never shown.
    @backlog @mc @desktop @mobile
    Scenario: A long GitLab issue shows everything that happened to it
      Given a GitLab issue has 100 comments and was then closed, reopened, assigned and renamed
      When the user opens the issue and loads its older comments
      Then the closing, the reopening, the assignment and the new title are all in its history, in order

    # Upstream #38205: each environment holding the repository listed its issues again.
    @backlog @desktop @mobile
    Scenario: An issue two machines follow is listed once
      Given this machine is clustered with "studio", which is connected
      And "issue-tracker" follows "acme/api" on both machines
      When the user opens the Issues page
      Then each open issue of "acme/api" is listed once
      And two issues called "ENG-1" in different Linear workspaces are both listed

    # Upstream #37968: agents could read a Linear issue by its key but not by its web address.
    @backlog @mc
    Scenario: An agent reads a Linear issue by its web address
      Given the project "api" is bound to the team "ENG" of the Linear workspace "acme"
      When an agent of "api" asks for "https://linear.app/acme/issue/ENG-7/add-limits"
      Then it gets issue ENG-7
      When it asks for issue ENG-7 of the Linear workspace "other" by its web address
      Then it is refused, and ENG-7 of "acme" is not given in its place

    # Upstream #19270: agents get tools to list, read, file, comment on, close and link issues.
    @mc @backlog
    Scenario: An agent works with issues through HAL-C2's tools
      Given a thread runs in the project "api"
      When its agent lists the open issues, reads #7, files a new issue, comments on it and closes it
      Then each is done on GitHub for "acme/api" and answered with the issue as it then is
      And an issue the agent links to its thread is listed on the thread
      But an agent that may not change source control can only list and read

    # Upstream #38269: an issue address on a GitHub Enterprise server whose name does not hold "github"
    # was not recognised, by agents or in the thread.
    @backlog @mc @desktop @mobile
    Scenario: An issue's web address on a company's GitHub server opens the issue
      Given the project "api" has the remote "code.acme.test/acme/web" and the GitHub CLI is signed in to "code.acme.test"
      When an agent asks for the issue "https://code.acme.test/acme/web/issues/7"
      Then it gets issue 7 with its body and comments
      And following that address in the thread opens the issue in HAL-C2

    # Upstream #38190: an Issues address with a malformed host filter crashed the page.
    # Dropped: HAL-C2 has no web client, and its Issues page is not opened by an address with filters.
    @dropped @desktop
    Scenario: An Issues address with a malformed filter still opens the page
      When the user opens the Issues page from an address whose host filter is not a host
      Then the page opens without that filter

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

    # Upstream #19270: a thread can hold links to issues, made and removed by hand.
    @mc @desktop @mobile @backlog
    Scenario: An issue is linked to the thread it is open beside and unlinked again
      Given #7 of "acme/api" is open beside the thread "Add limits"
      When the user links #7 to the thread
      Then the details of "Add limits" list #7 "Add limits" beside its pull requests
      When the user unlinks it
      Then the thread no longer lists #7

    # Upstream #19270: a link to an issue opens it in the app.
    @desktop @mobile @backlog
    Scenario Outline: A link to an issue opens the issue in HAL-C2
      Given <place> links to #7 of "acme/api"
      When the user follows the link
      Then #7 opens <where>, and an issue that is already open is brought forward instead

      Examples:
        | place                              | where               |
        | a message in a thread of "api"     | beside the thread   |
        | the text of a pull request         | on the Issues page  |

    # Upstream #38854: a Linear issue link in a reply opened the browser while a GitHub one opened beside the
    # thread.
    @desktop @mobile @backlog
    Scenario Outline: A Linear issue link opens in HAL-C2 when the project's issues come from that team
      Given the project of "Tax work" gets its issues from <tracker>
      And a reply in "Tax work" links to "https://linear.app/acme/issue/SHOP-18/tax"
      When the user opens the issue link
      Then <outcome>

      Examples:
        | tracker                | outcome                                     |
        | the Linear team "SHOP" | the issue opens in HAL-C2 beside the thread |
        | "acme/shop" on GitHub  | the browser opens the link                  |

    # Upstream #38294: a pull request link had a card and an issue link showed only its address.
    @backlog @desktop
    Scenario: Hovering an issue link shows what it points to
      Given a message in "Tax work" mentions "https://github.com/acme/shop/issues/51"
      When the user rests the pointer on the issue link
      Then a card shows "acme/shop" #51 with its state, title and author
      And an issue that cannot be read shows its address instead

    # Upstream #37040: a bare number is asked of the host, which numbers issues and pull requests together.
    @desktop @mobile @backlog
    Scenario Outline: A bare number opens the issue or the pull request it is
      Given a message in a thread of "api" mentions "#12", which is <what> on GitHub
      When the user follows it
      Then <what> opens in HAL-C2

      Examples:
        | what           |
        | an issue       |
        | a pull request |

    # Upstream #39351: several issues linked to one thread had a neutral badge though one of them was
    # open.
    @backlog @desktop @priority-low
    Scenario: Several issues linked to a thread show as open while one of them is
      Given a thread is linked to the completed issue #5 and the open issue #7
      Then the thread's row in the sidebar shows its issues as open
      When #7 is completed too
      Then the row shows them as completed
      But while the state of its issues is not known yet, the row names no state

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

    # Upstream #38356: agents were told to link the pull requests they worked on, not the issues.
    @mc @backlog
    Scenario: An agent links the issue it takes on to its thread
      Given the agent of a thread in "api" can link issues
      When the agent takes on #7 of "acme/api" or files a new issue, also through a command
      Then that issue is linked to the thread
      But an issue it only reads or mentions is not

    # Upstream #38771: an issue showed only its link to the thread it was opened beside.
    @mc @desktop @mobile @backlog
    Scenario: An issue shows every thread it is linked to
      Given #7 of "acme/api" is linked to an active, a settled and an archived thread
      When the user opens #7
      Then it lists the three threads, the one active last first
      And choosing one opens that thread
      When another thread links #7
      Then the list shows it without opening #7 again

    # Upstream #38771: an issue opened from the Issues page could not be linked to a thread at all.
    @desktop @backlog
    Scenario: An issue is linked to a thread chosen on the Issues page
      Given the user opened #7 of "acme/api" on the Issues page, with no thread beside it
      When the user links #7 and picks the thread "Add limits"
      Then "Add limits" shows #7 among its linked issues
      And the user can unlink it from "Add limits" again

    # Upstream #38282: a thread's linked issues were harder to find than its pull requests.
    @desktop @backlog
    Scenario: A thread shows its linked issues beside its pull requests
      Given the thread "Add limits" links pull request #12 and the open issue #7 "Add limits" of "acme/api"
      When the user looks at "Add limits" in the thread list, its details and its linked items
      Then each shows #7 and that it is open, beside pull request #12
      When #7 was closed on GitHub and the user opens it from there
      Then it shows as closed everywhere in the client

    # Upstream #39232: every linked issue took its own row in the thread details.
    @desktop @backlog @priority-low
    Scenario: Thread details show the first linked issue and fold the others
      Given the thread "Add limits" links the issues #7, #8 and #9 of "acme/api"
      When the user looks at the details of "Add limits"
      Then #7 is shown with a way to show 2 more
      When the user shows them
      Then all three issues are shown with a way to show fewer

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
