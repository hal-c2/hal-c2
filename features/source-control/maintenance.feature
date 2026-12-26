# Sources:
#   plugins/maintenance/plugin.json (settings, permissions, page, thread kind, shipped flow, node type)
#   plugins/maintenance/flows/maintenance.json (shipped schedule -> maintenance.runDue flow)
#   plugins/maintenance/mc/maintenance.ex (starting runs, the prompt's rules, publishing, scheduling)
#   plugins/maintenance/mc/run_due_node.ex (the maintenance.runDue flow step)
#   plugins/maintenance/mc/report.ex (report shape, redaction, the pull request body)
#   plugins/maintenance/mc/after_report.ex (what happened to the branch since its report)
#   plugins/maintenance/mc/runs.ex (how a run moves)
#   plugins/maintenance/mc/schedule.ex (when a scheduled run is due and trigger.schedule mapping)
#   plugins/maintenance/skill/SKILL.md (the maintain skill its agents follow)
#   plugins/maintenance/ui/MaintenancePage.qml, MaintenanceSettings.qml, MaintenanceHeader.ljos,
#     MaintenanceRowMark.ljos
#   apps/server-ex/lib/hal_c2/plugins/host.ex (projects, pull requests, threads, shipped flows for plugins)
#   docs/user/maintenance.md
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features source-control/maintenance.feature
# (steps in test/steps/source_control/maintenance_steps.exs). The page, settings
# page, header and row mark are covered by the QML tests in plugins/maintenance/test
# against a fake MC part; desktop tst_Features steps are the follow-up that takes the
# @backlog-desktop tags off.

@plugin-maintenance
Feature: Repository maintenance
  The maintenance plugin runs the maintain skill on the repositories it follows, on
  a schedule or when the user asks. Each run is a thread of the agent the user
  picked. A fix run works on a maintenance branch in a worktree of its own and never
  on the default branch; a report run changes nothing. The agent reports, per
  category, what it applied, what it deferred and the command a human would run,
  and the gate it ran. The report is the pull request's body, and publishing says
  whether the branch stays in HAL-C2, waits for the user to open its pull request,
  or is opened at once.

  Background:
    Given an MC running the maintenance plugin
    And the project "api" whose remote is "acme/api" on GitHub
    And "maintenance" maintains "acme/api"

  Rule: A run is a thread of the configured agent

    @mc @desktop @backlog-desktop
    Scenario: Running now starts a fix run on a maintenance branch
      When the user runs maintenance on "acme/api" now
      Then a maintenance run is running in a thread of the configured agent
      And its thread works in a new worktree of "api" on a branch "maintenance/<today>" from "main"
      And its prompt names the maintain skill shipped with the plugin
      And its prompt keeps it off "main", one commit per category behind the gates, with major bumps deferred

    @mc
    Scenario: A repository's own maintain skill is preferred
      Given "api" has its own maintain skill in ".agents/skills/maintain"
      When the user runs maintenance on "acme/api" now
      Then its prompt names the maintain skill in ".agents/skills/maintain"

    @mc
    Scenario: A report run works in the checkout and changes nothing
      Given "maintenance" runs in "report" mode
      When the user runs maintenance on "acme/api" now
      Then its thread works in the checkout of "api"
      And its prompt tells it to change nothing

    @mc
    Scenario: A security-only run covers only open advisories
      Given "maintenance" fixes only security advisories
      When the user runs maintenance on "acme/api" now
      Then the run covers only "security-alerts"
      And its prompt asks for the smallest upgrade that resolves each advisory

    @mc
    Scenario: The repository's own instructions are added to its prompt
      Given "maintenance" has the instructions "Run make check as the gate." for "acme/api"
      When the user runs maintenance on "acme/api" now
      Then its prompt includes "Run make check as the gate."

    @mc @desktop @backlog-desktop
    Scenario: A run is skipped while a maintenance pull request is open
      Given "acme/api" has an open pull request from "maintenance/2026-10-26"
      When the user runs maintenance on "acme/api" now
      Then the run is skipped, naming that pull request
      And no maintenance thread starts

    @mc
    Scenario: A second run of a repository waits for the first
      Given a maintenance run on "acme/api"
      When the user runs maintenance on "acme/api" now
      Then the run is refused, told "has a maintenance run going already"

    @mc
    Scenario: A repository without a project is refused
      When the user runs maintenance on "acme/web" now
      Then the run is refused, told "No project on this MC has acme/web as its remote"

  Rule: The agent reports through the plugin's tool

    @mc @desktop @backlog-desktop
    Scenario: A fix run that applied commits waits for the user
      Given a maintenance run on "acme/api"
      And its agent committed "chore(deps): bump lodash to 4.17.21" on its branch
      When its agent reports the commit, a deferred major bump and a passing gate
      Then the run waits for the user to open its pull request
      And nothing was pushed
      And its report keeps the deferred bump with its command

    @mc
    Scenario: A run that changed nothing is done
      Given a maintenance run on "acme/api"
      When its agent reports nothing applied in every category
      Then the run is done

    @mc
    Scenario: A report run that claims commits is sent back
      Given "maintenance" runs in "report" mode
      And a maintenance run on "acme/api"
      When its agent reports a commit
      Then the maintenance agent is told "This run is in report mode"
      And the maintenance run is still running

    @mc
    Scenario: A report must cover every category of the run
      Given a maintenance run on "acme/api"
      When its agent reports only "deps"
      Then the maintenance agent is told "Report on every category of this run"
      And the maintenance run is still running

    @mc
    Scenario: Secrets in a report are redacted
      Given a maintenance run on "acme/api"
      When its agent reports a finding quoting the token "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
      Then the report says "[redacted]" where the token was

    @mc
    Scenario: A turn that ends without a report fails the run
      Given a maintenance run on "acme/api"
      When its agent's turn ends without reporting
      Then the maintenance run failed, saying it finished without reporting

    @mc
    Scenario: A run that failed without a report takes the report of its continued thread
      Given a maintenance run on "acme/api"
      And its agent's turn ends without reporting
      And the maintenance run failed, saying it finished without reporting
      When its agent reports nothing applied in every category
      Then the run is done

    @mc
    Scenario: A late report is refused once another run of the repository started
      Given a maintenance run on "acme/api"
      And its agent's turn ends without reporting
      And the maintenance run failed, saying it finished without reporting
      And the user runs maintenance on "acme/api" now
      When the first run's agent reports nothing applied in every category
      Then the maintenance agent is told "started after this one failed"

    @mc
    Scenario: A turn stopped at a usage limit leaves the run running
      Given a maintenance run on "acme/api"
      When its agent's turn stops at a usage limit
      Then the maintenance run is still running
      And its thread is left unsettled for the MC to resume

  Rule: Publishing is the user's choice

    @mc @desktop @backlog-desktop
    Scenario: Opening a waiting run's pull request pushes its branch
      Given a maintenance run on "acme/api" waiting with a commit
      When the user opens its pull request
      Then its branch is pushed to "acme/api"
      And a pull request is opened from its branch into "main" with the report as its body
      And the run is published with the pull request's address

    # An MC started from a git hook has these (hal-c2/hal-c2#3101).
    @mc
    Scenario: A pull request comes from the run's own worktree whatever repository the MC's environment names
      Given a maintenance run on "acme/api" waiting with a commit
      And the MC's own environment has GIT_DIR or GIT_WORK_TREE pointing at another repository
      When the user opens its pull request
      Then its branch is pushed to "acme/api"
      And the run is published with the pull request's address

    @mc
    Scenario: A refused pull request keeps the run waiting
      Given a maintenance run on "acme/api" waiting with a commit
      And GitHub refuses to open the maintenance pull request
      When the user opens its pull request
      Then the run waits again, saying why it was refused

    @mc
    Scenario: Publishing automatically opens the pull request as the agent reports
      Given "maintenance" publishes "automatic"
      And a maintenance run on "acme/api"
      And its agent committed "chore(deps): bump lodash to 4.17.21" on its branch
      When its agent reports the commit, a deferred major bump and a passing gate
      Then the run is published with the pull request's address
      And the maintenance agent is told the pull request is open

    @mc
    Scenario: Keeping runs in HAL-C2 pushes nothing
      Given "maintenance" publishes "local"
      And a maintenance run on "acme/api"
      And its agent committed "chore(deps): bump lodash to 4.17.21" on its branch
      When its agent reports the commit, a deferred major bump and a passing gate
      Then the run is kept in HAL-C2
      And nothing was pushed

    @mc
    Scenario: A kept run can still become a pull request
      Given "maintenance" publishes "local"
      And a maintenance run on "acme/api" kept with a commit
      When the user opens its pull request
      Then the run is published with the pull request's address

    @mc
    Scenario: A changed file keeps the pull request waiting
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has an uncommitted change to "package.json"
      When the user opens its pull request
      Then the run waits again, told "The worktree has uncommitted changes (package.json)."
      And nothing was pushed

    @mc
    Scenario: A changed submodule keeps the pull request waiting even when git is set to ignore it
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has a changed submodule "dep" that git is set to ignore
      When the user opens its pull request
      Then the run waits again, told "The worktree has uncommitted changes (dep)."
      And nothing was pushed

    @mc
    Scenario: A merge waiting on its commit keeps the pull request waiting
      Given a maintenance run on "acme/api" waiting with a commit
      And a merge with no changes against HEAD waits in its worktree
      When the user opens its pull request
      Then the run waits again, told "A merge in the worktree waits on its commit."
      And nothing was pushed

    @mc
    Scenario: A waiting merge is what is said, naming only some of the files
      Given a maintenance run on "acme/api" waiting with a commit
      And a merge with no changes against HEAD waits in its worktree
      And its worktree has 7 untracked files
      When the user opens its pull request
      Then the run waits again, told "A merge in the worktree waits on its commit (note-1.txt, note-2.txt, note-3.txt, note-4.txt, note-5.txt and 2 more)."
      And nothing was pushed

    @mc
    Scenario: A pull request is not opened when git cannot say what is uncommitted
      Given a maintenance run on "acme/api" waiting with a commit
      And git cannot read its worktree's index
      When the user opens its pull request
      Then the run waits again, told "git status failed"
      And nothing was pushed

    @mc
    Scenario: A folder git may not read keeps the pull request waiting
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has a folder "private" that git may not read
      When the user opens its pull request
      Then the run waits again, told "git could not read the whole worktree"
      And nothing was pushed

    @mc
    Scenario: A file git ignores does not keep the pull request waiting
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has a file git ignores
      When the user opens its pull request
      Then its branch is pushed to "acme/api"
      And the run is published with the pull request's address

    @mc
    Scenario: The MC's own files in the worktree do not keep the pull request waiting
      Given a maintenance run on "acme/api" waiting with a commit
      And the MC keeps its own files in its worktree
      When the user opens its pull request
      Then its branch is pushed to "acme/api"
      And the run is published with the pull request's address

    # hal-c2#3841: the submodule shows as changed, and nothing in it can be committed.
    @mc
    Scenario: A submodule with nothing but the MC's own files changed does not keep the pull request waiting
      Given a maintenance run on "acme/api" waiting with a commit
      And the MC keeps its own files in the submodule "dep" of its worktree
      When the user opens its pull request
      Then its branch is pushed to "acme/api"
      And the run is published with the pull request's address

    @mc
    Scenario: The MC's own files are not named among the uncommitted changes
      Given a maintenance run on "acme/api" waiting with a commit
      And the MC keeps its own files in its worktree
      And its worktree has an uncommitted change to "package.json"
      When the user opens its pull request
      Then the run waits again, told "The worktree has uncommitted changes (package.json)."
      And nothing was pushed

    @mc
    Scenario: The pull request opens once the work is committed
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has an uncommitted change to "package.json"
      And the user opens its pull request
      And its agent commits what is uncommitted
      When the user opens its pull request
      Then its branch is pushed to "acme/api"
      And the run is published with the pull request's address

    @mc
    Scenario: The pull request names a commit made after its report
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has an uncommitted change to "package.json"
      And the user opens its pull request
      And its agent commits what is uncommitted
      When the user opens its pull request
      Then the run is published with the pull request's address
      And its description says only "chore(deps): keep what was left" came after the report and its checks

    @mc
    Scenario: A report made again covers the commits before it
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has an uncommitted change to "package.json"
      And the user opens its pull request
      And its agent commits what is uncommitted
      And its agent reports the commit, a deferred major bump and a passing gate
      When the user opens its pull request
      Then the run is published with the pull request's address
      And its description is the report and nothing else

    @mc
    Scenario: The pull request says its branch was rewritten after the report
      Given a maintenance run on "acme/api" waiting with a commit
      And the commit its agent reported is amended
      When the user opens its pull request
      Then the run is published with the pull request's address
      And its description says its branch was rewritten after the report, naming no commit

    @mc
    Scenario: A commit that lands while the pull request opens is not pushed unnamed
      Given a maintenance run on "acme/api" waiting with a commit
      And its worktree has an uncommitted change to "package.json"
      And its agent commits what is uncommitted
      And another commit lands on its branch once its description is made
      When the user opens its pull request
      Then the run is published with the pull request's address
      And its description says only "chore(deps): keep what was left" came after the report and its checks

    @mc
    Scenario: An agent that reports over uncommitted work commits and reports again
      Given "maintenance" publishes "automatic"
      And a maintenance run on "acme/api"
      And its agent committed "chore(deps): bump lodash to 4.17.21" on its branch
      And its worktree has an uncommitted change to "package.json"
      When its agent reports the commit, a deferred major bump and a passing gate
      Then the maintenance agent is told to commit and report again
      And nothing was pushed
      When its agent commits what is uncommitted
      And its agent reports the commit, a deferred major bump and a passing gate
      Then the run is published with the pull request's address
      And the maintenance agent is told the pull request is open

  Rule: The user can stop, dismiss and rerun

    @mc @desktop @backlog-desktop
    Scenario: Cancelling a run stops its agent and refuses its report
      Given a maintenance run on "acme/api"
      When the user cancels the run
      Then the maintenance run is cancelled
      And a report from its agent is refused

    @mc @desktop @backlog-desktop
    Scenario: A dismissed run leaves the page and frees the repository
      Given a maintenance run on "acme/api" waiting with a commit
      When the user dismisses the run
      Then the run is no longer listed
      And the user can run maintenance on "acme/api" again

    @mc
    Scenario: Running again after a run ended starts a new run
      Given a maintenance run on "acme/api" that is done
      When the user runs maintenance on "acme/api" now
      Then a maintenance run is running in a thread of the configured agent
      And both runs are listed

  Rule: Scheduled runs start on their own

    @mc
    Scenario: A slot missed while the MC was off runs once when it is back
      Given "maintenance" runs every day at "06:00"
      And the MC last ran maintenance on "acme/api" for a slot long ago
      When the plugin starts again
      Then a scheduled maintenance run starts on "acme/api"

    @mc
    Scenario: A repository just added waits for its first slot
      Given "maintenance" runs every day at "06:00"
      When the plugin starts again
      Then no maintenance thread starts
      And "acme/api" shows when its next run is

    @mc
    Scenario: The maintenance flow ships turned off and mirrors the schedule settings
      When the maintenance flow is loaded
      Then the maintenance flow is off with its schedule wired to run due maintenance
      When "maintenance" runs every day at "07:30"
      Then the maintenance flow's schedule node is set to every day at "07:30"
      When "maintenance" runs every "friday" at "09:15"
      Then the maintenance flow's schedule node is set to "friday" at "09:15"

    @mc
    Scenario: Turning on the maintenance flow runs due maintenance when the schedule fires
      Given the maintenance flow is on
      And "maintenance" runs every day at "06:00"
      And "acme/api" is waiting for the next maintenance slot
      When the maintenance flow's schedule comes due
      Then the maintenance flow completes one scheduled run
      And a scheduled maintenance run starts on "acme/api"
      When the user runs the maintenance flow now
      Then no second scheduled maintenance run starts on "acme/api"

    @mc
    Scenario: Editing the maintenance flow's schedule node updates the schedule without starting a run
      Given the maintenance flow is loaded
      And "maintenance" runs every day at "06:00"
      When the user edits the maintenance flow's schedule node to "friday" at "09:15"
      Then no maintenance thread starts
      And maintenance's schedule reflects "friday" at "09:15"
      And "acme/api" shows when its next run is

    @mc
    Scenario: Editing the schedule node with string weekdays updates the schedule
      Given the maintenance flow is loaded
      And "maintenance" runs every day at "06:00"
      When the user edits the maintenance flow's schedule node to string weekday " 5 " at "09:15"
      Then no maintenance thread starts
      And maintenance's schedule reflects "friday" at "09:15"
      And "acme/api" shows when its next run is

    @mc
    Scenario: A custom flow schedule drains waiting repositories as earlier runs finish
      Given the project "web" whose remote is "acme/web" on GitHub
      And "maintenance" maintains "acme/api" and "acme/web" with concurrency 1
      And the maintenance flow is loaded
      And the user edits the maintenance flow's schedule node to run every 60 minutes
      When the user runs the maintenance flow now
      Then a scheduled maintenance run starts on "acme/api"
      And no scheduled maintenance run has started on "acme/web"
      When its agent reports nothing applied in every category
      Then a scheduled maintenance run starts on "acme/web"

    @mc
    Scenario: A skipped scheduled run frees its concurrency slot for the next due repository
      Given the project "web" whose remote is "acme/web" on GitHub
      And "acme/api" has an open pull request from "maintenance/2026-10-26"
      And "maintenance" maintains "acme/api" and "acme/web" with concurrency 1
      And the maintenance flow is loaded
      And the user edits the maintenance flow's schedule node to run every 60 minutes
      When the user runs the maintenance flow now
      Then a scheduled maintenance run on "acme/api" is skipped, naming that pull request
      And a scheduled maintenance run starts on "acme/web"

    @mc
    Scenario: Switching back to manual stays manual across restarts
      Given the maintenance flow is loaded
      And "maintenance" runs every day at "07:30"
      And the maintenance flow's schedule node is set to every day at "07:30"
      When "maintenance" runs only when asked
      And the plugin starts again
      Then maintenance's schedule is manual
      And no maintenance thread starts

    @mc
    Scenario: Moving or relabelling the schedule node keeps manual mode across restarts
      Given the maintenance flow is loaded
      When the user moves and relabels the maintenance flow's schedule node
      And the plugin starts again
      Then maintenance's schedule is manual
      And no maintenance thread starts

    @mc
    Scenario: A schedule node edited and edited back while the plugin is off takes the canvas schedule
      Given the maintenance flow is loaded
      And "maintenance" runs only when asked
      And the maintenance plugin is turned off
      When the user edits the maintenance flow's schedule node to "friday" at "09:15"
      And the user edits the maintenance flow's schedule node to "monday" at "06:00"
      And the plugin starts again
      Then maintenance's schedule reflects "monday" at "06:00"

    @mc
    Scenario: A custom flow schedule reports as custom and non-local saved slots heal on restart
      Given the maintenance flow is loaded
      And "maintenance" runs every day at "06:00"
      When the user edits the maintenance flow's schedule node to run every 60 minutes
      Then maintenance's schedule is custom
      And "acme/api" shows when its next run is
      When "maintenance" runs every day at "07:00"
      And the MC last saved a UTC slot for "acme/api"
      And the plugin starts again
      Then no maintenance thread starts
      And "acme/api" shows when its next run is

    @mc
    Scenario: Removing the schedule node clears a canvas schedule override
      Given the maintenance flow is loaded
      And "maintenance" runs every day at "06:00"
      And the user edits the maintenance flow's schedule node to "friday" at "09:15"
      And maintenance's schedule reflects "friday" at "09:15"
      When the user removes the maintenance flow's schedule node
      Then maintenance's schedule reflects every day at "06:00"

  Rule: Repositories are picked from the MC's projects

    @mc
    Scenario: The settings offer the MC's agents and the repositories of its GitHub projects
      Given the project "web" whose remote is "acme/web" on GitLab
      When the user opens the maintenance settings
      Then the MC's agents are offered with their models to maintain
      And "acme/api" is offered to maintain
      And "acme/web" is not offered to maintain

    @desktop @backlog-desktop
    Scenario: A picked repository that is no longer a project stays listed to untick
      Given "maintenance" maintains "acme/gone", which no project has as its remote
      When the user opens the settings of "maintenance"
      Then "acme/gone" is listed as picked beside "acme/api"
      And unticking "acme/gone" and saving stops maintaining it

    @mc @desktop @backlog-desktop
    Scenario: A picked repository without a project says so on the page
      Given "maintenance" maintains "acme/gone", which no project has as its remote
      Then the page says "acme/gone" has no project with it as its remote

  Rule: Settings are checked when saved

    @mc
    Scenario Outline: A save that cannot work is refused
      When the user saves the maintenance settings with <setting>
      Then the save is refused, told "<reason>"

      Examples:
        | setting                       | reason                      |
        | the repository "not a repo"   | give each as owner/name     |
        | the time "25:00"              | give the time of day        |
        | the category "lint"           | categories: pick from       |
        | the mode "yolo"               | must be one of the choices  |
        | the publishing "push-to-main" | must be one of the choices  |
        | an empty prompt               | the prompt cannot be empty  |
