# Sources:
#   https://github.com/pingdotgg/t3code/pull/33675
#   apps/server-ex/lib/hal_c2/pull_requests/forgejo.ex (summaries over Forgejo's REST API)
#   apps/server-ex/lib/hal_c2/pull_requests.ex (summaries/1 routes Forgejo links to it)
#   apps/server-ex/lib/hal_c2/pull_requests/wakes.ex (describe/2: tea commands for a Forgejo link)
#   https://forgejo.org/docs/latest/user/api-usage/
#   https://github.com/pingdotgg/t3code/pull/32629
Feature: A thread hears about a pull request it owns on Forgejo

  A pull request linked on a Forgejo (or Gitea) host is read over the server's REST API,
  signed in with fj's or tea's token: its state, its reviews and their inline comments,
  its comments, and the commit statuses of its head, which Forgejo Actions writes. Its
  thread is woken as a GitHub pull request's would be, and told how to read the news
  with `tea`. Forgejo has no native stacks, so the link has none.

  Background:
    Given an MC with a project "shop" on Forgejo "acme/shop"
    And thread "fix" in "shop" links Forgejo pull request "acme/shop#7", which the MC has read once

  @mc
  Scenario: Failing checks on a Forgejo pull request wake its thread
    When its checks start failing and the MC reads it again
    Then the agent of "fix" is woken about "acme/shop#7: checks failing"
    And the message says "Checks are failing."
    And the message says "`https://codeberg.org/api/v1/repos/acme/shop/commits/<head sha>/status`"
    And the message does not say "tea "
    And the message does not say "gh "

  @mc
  Scenario: A collaborator's review wakes the thread; a stranger's comment does not
    When a stranger comments and the MC reads it again
    Then the agent of "fix" is not woken
    When collaborator "maint" requests changes and the MC reads it again
    Then the agent of "fix" is woken about "acme/shop#7: new review"
    And the message says "New review from maint (changes requested)."

  @mc
  Scenario: A merged Forgejo pull request settles its thread instead of waking it
    When it is merged and the MC reads it again
    Then thread "fix" settles
    And the agent of "fix" is not woken

  @mc
  Scenario: A Forgejo pull request has no stack
    Then thread "fix" shows "acme/shop#7" as open with no stack

  # Upstream #33675: a merged Forgejo pull request whose branch was deleted was not found.
  @backlog @mc @plugin-forgejo
  Scenario: A merged Forgejo pull request is found after its branch was deleted
    Given the thread "fix" is on the branch of "acme/shop#7"
    And "acme/shop#7" was merged and its branch deleted
    Then thread "fix" shows "acme/shop#7" as merged

  # Upstream #32629: Forgejo repository renames returned 301 with a relative /api/v1/ Location that PR sync failed to follow.
  @backlog @mc
  Scenario: A renamed Forgejo repository still syncs its linked pull request
    Given a thread is linked to a pull request on a Forgejo repository that was later renamed
    And Forgejo answers requests for the old repository path with a 301 redirect to a relative "/api/v1/" path
    When the MC syncs the pull request
    Then the MC follows the redirect on the same Forgejo host and updates the pull request status
