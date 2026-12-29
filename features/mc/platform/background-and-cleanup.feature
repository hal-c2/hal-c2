# Sources:
#   https://github.com/pingdotgg/t3code/pull/36649
#   https://github.com/pingdotgg/t3code/pull/29027
#   https://github.com/pingdotgg/t3code/pull/15738
#   https://github.com/pingdotgg/t3code/pull/2829
#   apps/server-ex/lib/hal_c2/background_policy.ex (presets, leases, run_scope_work?)
#   apps/server-ex/lib/hal_c2/vcs/watch.ex (automatic git fetch and status under the policy)
#   apps/server-ex/lib/hal_c2/provider_usage_limits.ex, usage_limit_sources.ex (provider health refresh)
#   apps/server-ex/lib/hal_c2/storage_cleanup.ex (worktree and browser artifact sweeps)
#   apps/server-ex/lib/hal_c2/web/socket.ex (server.reportClientActivity lease per socket)
#   packages/contracts/src/server.ts (server.reportClientActivity, server.reportHostPowerState,
#     server.getBackgroundPolicy, subscribeBackgroundPolicy)
#   packages/contracts/src/settings.ts (backgroundActivity, storageCleanup)
#   apps/web/src/components/settings/SettingsPanels.tsx (background activity, storage cleanup)
#   docs/internals/resource-telemetry.md (host power feed)
#   apps/server/src/background/BackgroundPolicy.ts (foreground rule, thermal, suspended, stale power)
#   apps/server/src/background/HostPowerMonitor.ts (older reports ignored)
#   https://github.com/pingdotgg/t3code/pull/24362
#   https://github.com/pingdotgg/t3code/pull/25241

Feature: Background work and storage cleanup on the MC
  The MC only does periodic work that a client in front is looking at, and within the
  user's power settings. It sweeps away worktrees and artifacts the user said may go.

  Background:
    Given a running MC

  @mc
  Scenario Outline: Background activity presets
    Given the background activity profile is "<profile>"
    Then git fetches run every <fetch>
    And provider health refreshes every <health>
    And background work pauses when <pauses>

    Examples:
      | profile       | fetch      | health     | pauses                                                          |
      | performance   | 15 seconds | 1 minute   | the host is locked                                              |
      | balanced      | 30 seconds | 5 minutes  | the host is locked or low on power, or the client is low power  |
      | battery-saver | never      | 15 minutes | locked, low power on either side, or on battery                 |

  @mc
  Scenario: A custom profile overrides one preset value
    Given a custom background profile based on "balanced" with git fetch every minute
    Then git fetches run every minute
    And the other values come from "balanced"

  @mc
  Scenario: A client in front keeps a checkout's status fresh
    Given a client in front reports it shows a checkout's status
    Then the MC refreshes that checkout's git status periodically

  @mc
  Scenario: Nobody looking means no background work
    Given no client reports it shows a checkout
    Then the MC does not poll that checkout's git status

  @mc
  Scenario: A client lease expires unless renewed
    Given a client reported activity with the default lease 46 seconds ago and did not renew it
    Then the MC treats that client as gone for background work

  @mc
  Scenario: A lease cannot be longer than two minutes
    When a client reports activity with a ten-minute lease
    Then the MC holds the lease for two minutes at most

  @mc
  Scenario: One connection holds at most sixteen leases
    When one connection reports activity for twenty different client views
    Then the MC holds at most sixteen leases for it

  @mc
  Scenario: A client's leases end with its socket
    Given a client holds activity leases
    When its socket closes
    Then its leases end at once

  # Upstream #15738: an activity report cut off by a reconnect no longer stops later reports.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A client keeps reporting activity after a report is cut off
    Given a client in front reports it shows a checkout's status
    When its connection is replaced while a report is on its way
    Then the client's next report still reaches the MC
    And the MC keeps refreshing that checkout's git status

  # Upstream #24362: a report the MC never answered on a live connection stopped every later
  # report, and the client's leases ran out.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A report the MC never answers does not stop later reports
    Given a client in front reports it shows a checkout's status
    When the MC never answers one report while the connection stays up
    Then the client gives up on it after 15 seconds
    And its next report reaches the MC before its leases run out

  @mc
  Scenario: The performance profile works for clients in the background too
    Given the background activity profile is "performance"
    And a client in the background shows a checkout
    Then the MC still refreshes that checkout

  @mc
  Scenario: A locked host pauses background work
    Given a client in front shows a checkout and provider status
    When the host reports it is locked
    Then the MC pauses periodic git and provider refreshes

  @mc
  Scenario Outline: A host under strain pauses background work whatever the profile
    Given a client in front shows a checkout and provider status
    When the host reports <state>
    Then the MC pauses periodic git and provider refreshes

    Examples:
      | state                         |
      | its thermal state is serious  |
      | its thermal state is critical |
      | it is suspended               |

  @mc
  Scenario: A client that is visible but not focused or recently used does not keep work running
    Given the background activity profile is "balanced"
    And a client shows a checkout but its window is not focused
    And the user has not touched it recently
    Then the MC does no periodic work for that checkout
    When the user interacts with the client again
    Then the MC resumes refreshing that checkout

  @mc
  Scenario Outline: A client on a constrained device does not keep work running
    Given a client in front shows a checkout
    And the client reports <state>
    Then the MC does no periodic work for that checkout on its behalf

    Examples:
      | state                              |
      | low power mode, with pausing on    |
      | being unplugged, with pausing on   |

  @mc @priority-low
  Scenario: A host power reading that has gone stale pauses nothing
    Given a client in front shows a checkout
    And the host's last power report is too old to trust
    Then the MC keeps refreshing that checkout

  @mc @priority-low
  Scenario: A host power report older than one already accepted is ignored
    Given the host reported it is locked
    When an older report that says it is unlocked arrives afterwards
    Then the MC still treats the host as locked

  @mc
  Scenario: A client reads the policy the MC applies
    When a client asks for the background policy
    # BackgroundPolicySnapshot (TS and MC) carries no profile or pause reason.
    Then it receives the host's power state, the active client leases and whether background work may run

  @mc
  Scenario: A client following the background policy sees it change
    Given a client follows the background policy
    When the host goes onto battery
    Then the client receives the new policy

  @mc
  Scenario: An MC without a desktop host learns host power from the operating system
    Given an MC started without the desktop app
    When the laptop it runs on switches to battery
    Then the MC's background policy sees the host on battery

  @mc
  Scenario: The first cleanup sweep runs a minute after start and then hourly
    When the MC starts
    Then it sweeps storage after about a minute
    And again every hour

  @mc
  Scenario: Changing the cleanup settings sweeps again
    When the user changes the storage cleanup settings
    Then the MC sweeps with the new settings

  @mc
  Scenario Outline: A thread's worktree is removed by the rule the user chose
    Given worktree cleanup removes worktrees <rule>
    And a thread's worktree <condition>
    When the MC sweeps storage
    Then the worktree is removed
    And the thread keeps its branch and path

    Examples:
      | rule                             | condition                                  |
      | after 7 idle days                | has been idle for 8 days                   |
      | once merged                      | has a merged pull request                  |
      | once their thread is deleted     | belongs to a deleted thread                |
      | when unchanged from default      | has no commits beyond the default branch   |

  @mc
  Scenario Outline: A worktree the sweep must not touch
    Given worktree cleanup removes worktrees after 7 idle days
    And a thread's worktree idle for 8 days <reason>
    When the MC sweeps storage
    Then the worktree is kept

    Examples:
      | reason                                 |
      | is used by two threads                 |
      | has uncommitted changes                |
      | has ignored files other than node_modules |
      | has a terminal open in it              |
      | has a running provider session         |
      | belongs to a thread that is running    |
      | is another project's root              |

  @mc
  Scenario: A project can turn worktree cleanup off
    Given worktree cleanup is on for the environment
    And one project overrides it to off
    When the MC sweeps storage
    Then that project's worktrees are kept

  @mc
  Scenario: The sweep checks everything again just before removal
    Given a worktree qualified for removal when the sweep began
    And a terminal opened in it during the sweep
    Then the worktree is kept

  @mc
  Scenario: A removed worktree can be checked out again
    Given the sweep removed a thread's worktree
    When the user continues the thread
    Then the worktree can be recreated from the thread's branch

  @mc
  Scenario: Old browser artifacts are removed by age
    Given browser artifacts are kept for 3 days
    When the MC sweeps storage
    Then artifacts older than 3 days are removed
    And newer ones stay

  # Upstream #36649: deleted projects keep their worktree cleanup policy.
  @mc @shared @backlog-desktop @backlog-mobile @backlog-tui @priority-high
  Scenario: Retained worktrees keep the deleted project's cleanup policy
    Given a project overrides automatic worktree cleanup and its worktrees are retained on deletion
    When the user deletes the project and the MC restarts
    Then cleanup still follows the project's override for those worktrees

  # Upstream #25241: worktree storage cleanup could delete clean outer worktrees containing nested independent git repositories or unreadable subdirectories.
  @mc
  Scenario: Worktree cleanup retains worktrees containing nested git repositories or unreadable directories
    Given an idle managed worktree looks clean at its root but contains a nested git repository, a bare repository layout, or an unreadable subdirectory
    When storage cleanup scans managed worktrees
    Then that worktree is retained rather than removed

  # Upstream #29027: storage cleanup kept a finished thread's checkout outside the Scratch folder
  # when it had no branch, but misreported the reason as "Thread is running or has pending work".
  @backlog @mc @priority-low
  Scenario: Storage cleanup names "Thread has no branch" for an idle branchless checkout outside Scratch
    Given a finished idle thread points to a checkout outside the Scratch folder with no branch
    When storage cleanup runs
    Then the folder is kept and reported as "Thread has no branch" rather than busy
