# Sources:
#   plugins/github/plugin.json, plugins/github/mc/github.ex (the GitHub package on the GitHost kind)
#   plugins/forgejo/plugin.json, plugins/forgejo/mc/forgejo.ex (the Forgejo package on the GitHost kind)
#   apps/server-ex/lib/hal_c2/plugins/kinds.ex (HalC2.Plugins.GitHost)
#   apps/server-ex/lib/hal_c2/pull_requests.ex (host_plugin_on?/1: the gate every pull request read and change passes)
#   apps/server-ex/priv/bundled-plugins.txt (github and forgejo ship with every MC)
#   features/source-control/pull-request-list.feature, pull-request-review.feature,
#     pull-request-actions.feature, pull-request-threads.feature, pull-request-routing.feature,
#     stacked-pull-requests.feature (the behaviour the two plugins provide)

# The @mc scenarios are proven today by
# apps/server-ex/test/hal_c2/pull_requests/host_plugin_gate_test.exs (both
# packages bundled, running by default, and the gate opening and closing);
# they keep @backlog until the MC feature runner has steps for them.

Feature: Git hosting as bundled plugins
  GitHub and Forgejo hosting ship as the bundled plugin packages "github"
  and "forgejo" on the GitHost kind. They were core, so both are on by
  default and nobody loses a feature on upgrade: linked pull requests,
  subscriptions and settings are kept. Core keeps local git, worktrees,
  checkpoints and commits, and works with both plugins absent. The pull
  request screens on every surface are host-contributed: core shows them
  for a host only while that host's plugin is on.

  @mc @backlog
  Scenario: Both host plugins ship bundled and on
    Given an MC with a plugins directory
    When the MC starts
    Then "github" is listed as bundled and running
    And "forgejo" is listed as bundled and running

  @mc @backlog
  Scenario: A host whose plugin is off cannot be browsed, and can again when it is on
    Given a project whose repository is on GitHub
    When the user turns the "github" plugin off
    Then the project's pull requests cannot be browsed
    And its linked threads are not woken by pull request news
    When the user turns the "github" plugin on
    Then the project's pull requests can be browsed again
    And its linked pull requests and subscriptions are still there

  @mc @backlog
  Scenario: Local git works with both host plugins off
    Given a project whose repository is on GitHub
    When the user turns the "github" plugin off
    And the user turns the "forgejo" plugin off
    Then the project's git status, branches, worktrees, checkpoints and commits still work

  @mc @backlog
  Scenario: The agent pull request tools work while the host plugin is on
    Given a thread and a pull request on GitHub
    When the agent links the pull request to the thread and subscribes to its news
    Then the pull request is linked and its news wakes the thread

  # The screens themselves are the shared QML pull request screens; what is
  # missing per surface is hiding them when no host plugin serves the
  # project's host. The gate above is proven at the MC by
  # apps/server-ex/test/hal_c2/pull_requests/host_plugin_gate_test.exs.
  @shared @backlog
  Scenario: A project on a host whose plugin is off shows no pull request screens
    Given a project whose repository is on GitHub
    When the user turns the "github" plugin off
    Then the project offers no pull request list, review or actions
    And it still offers its branches, worktrees and commits

  # pullRequestWakesEnabled, pullRequestMergeMethod and its overrides are
  # shared by both hosts and still core settings; moving them into the two
  # plugins' settings (and out of packages/contracts/src/settings.ts) is
  # the remaining half of the settings move.
  @mc @backlog
  Scenario: The old pull request settings live in the host plugins' settings
    Given a user who had set a pull request merge method and turned wakes off
    When the MC first starts with the "github" and "forgejo" plugins
    Then those choices are the plugins' settings and no longer core settings
