# Sources:
#   https://github.com/pingdotgg/t3code/pull/37873
#   https://github.com/pingdotgg/t3code/pull/38072
#   https://github.com/pingdotgg/t3code/pull/39490
#   https://github.com/pingdotgg/t3code/pull/38505
#   https://github.com/pingdotgg/t3code/pull/38494
#   https://github.com/pingdotgg/t3code/pull/35968
#   https://github.com/pingdotgg/t3code/pull/35966
#   https://github.com/pingdotgg/t3code/pull/35958
#   https://github.com/pingdotgg/t3code/pull/34128
#   https://github.com/pingdotgg/t3code/pull/35691
#   https://github.com/pingdotgg/t3code/pull/25924
#   https://github.com/pingdotgg/t3code/pull/36359
#   https://github.com/pingdotgg/t3code/pull/31906
#   https://github.com/pingdotgg/t3code/pull/34524
#   https://github.com/pingdotgg/t3code/pull/29244
#   https://github.com/pingdotgg/t3code/pull/23541 (dropped)
#   https://github.com/pingdotgg/t3code/pull/19486
#   https://github.com/pingdotgg/t3code/pull/14361
#   https://github.com/pingdotgg/t3code/pull/22856
#   https://github.com/pingdotgg/t3code/pull/27996
#   https://github.com/pingdotgg/t3code/pull/24673
#   https://github.com/pingdotgg/t3code/pull/29901
#   https://github.com/pingdotgg/t3code/pull/29872
#   https://github.com/pingdotgg/t3code/pull/23878
#   docs/user/background-service.md
#   apps/server-ex/lib/hal_c2/background_policy.ex (profiles, leases, host power, pause rules)
#   apps/server-ex/lib/hal_c2/keep_awake.ex, packages/contracts/src/settings.ts (keepAwakeWhileAgentsWork)
#   apps/server-ex/lib/hal_c2/web/socket.ex (server.reportClientActivity)
#   apps/server-ex/test/mc_parity_test.exs (reportHostPowerState, getBackgroundPolicy, reportClientActivity aligned)
#   apps/server-ex/lib/hal_c2/service.ex, apps/server-ex/lib/hal_c2/service/env.ex
#   apps/server-ex/rel/overlays/bin/hal-c2-service
#   packages/contracts/src/rpc.ts (server.getBackgroundPolicy, server.reportHostPowerState, server.reportClientActivity)
#   apps/web/src/components/settings/SettingsPanels.tsx (background activity profile and dialog)
#   apps/web/src/components/settings/SourceControlSettings.tsx, apps/web/src/components/ui/number-field.tsx (interval steps)
#   apps/server/src/cli (hal-c2 service install, status, restart, uninstall)
#   apps/server/src/serviceLauncher.ts
#   apps/server/src/cloud/bootService.ts (status problems, the lingering prerequisite, restart-pending)
#   apps/server-ex/lib/hal_c2/service.ex
#   apps/tui/src/host/clientActivity.ts (what the terminal client reports)
#   apps/web/src/lib/backgroundActivityReporter.ts (renewal cadence, scopes, interaction)
#   apps/tui/src/host/sections/backgroundActivity.ts (custom intervals)
#   https://github.com/pingdotgg/t3code/pull/29923
#   https://github.com/pingdotgg/t3code/pull/34886
#   https://github.com/pingdotgg/t3code/pull/35976
#   https://github.com/pingdotgg/t3code/pull/25237
#   https://github.com/pingdotgg/t3code/pull/30487 (dropped)

Feature: Background activity and the background service
  The MC does periodic work such as fetching git and checking providers only
  while someone is looking, and backs off on battery or when the machine is
  locked. The background service keeps the MC running without a client.

  # Upstream #23541: when an update needs a newer `t3` launcher, the error names both launcher
  # protocols, the CLI that ran, and how to install the right one. Dropped: the MC runs as its own
  # OS service and updates through release upgrades, with no separate launcher to fall behind.
  @dropped @mc
  Scenario: An update that needs a newer launcher says which launcher ran and how to replace it
    Given the installed service launcher is older than an update requires
    When the user installs the update
    Then the user is told which launcher ran, which version the update needs, and how to install it

  # Upstream #25924: pause service restart when disk is full.
  @mc
  Scenario: A service waits for space before restarting
    Given the MC home or database filesystem has less than 64 MiB free
    When the service starts or its MC exits
    Then the service checks space every 30 seconds without repeatedly launching the MC
    And it starts the MC once both locations have enough space

  Rule: Background activity follows the user's profile

    # Upstream #34128: keep the computer awake while agents work.
    @mc
    Scenario: An MC crash releases its hold on idle sleep
      Given an agent is keeping the computer awake
      When the MC exits unexpectedly
      Then the computer can sleep again

    # Upstream #34128: keep the computer awake while agents work.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: The user can allow idle sleep during agent work
      When the user disables keeping the computer awake during agent work
      Then the MC lets the computer sleep even during a turn
      And enabling it again keeps the machine awake during active work

    # Upstream #34128: keep the computer awake while agents work.
    @mc
    Scenario: Idle sleep returns after the last active run
      Given the last active agent finishes or starts waiting for an answer or approval
      When 60 seconds pass without another active run
      Then the MC releases its hold on idle sleep

    # Upstream #34128: keep the computer awake while agents work.
    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: Agent work prevents idle sleep by default
      When an agent begins preparing a turn with the default settings
      Then the MC keeps the computer awake through startup and execution

    # Upstream #39490: holding off idle as well kept screen lockers from locking the screen on Linux.
    # Likely already implemented: apps/server-ex/lib/hal_c2/keep_awake.ex holds off only sleep while
    # someone is at the screen.
    @backlog @mc
    Scenario: The screen still locks and turns off while agents work on Linux
      Given the user is logged in at the screen of a Linux computer
      When an agent works there for longer than the screen's idle time
      Then the computer does not sleep
      But its screen locks and turns off as the user set it to

    # Linux: a hold on `idle` tells the desktop that somebody is there, and hypridle and
    # swayidle then never lock the screen. A hold on `sleep` leaves the screen alone.
    @mc
    Scenario: The screen may still turn off and lock while agents work
      Given the user is logged in at the computer's screen
      When an agent starts working there
      Then the MC holds off sleep without telling the desktop that someone is active
      And if the system refuses that, the MC holds nothing that would keep the screen unlocked

    # Linux allows a hold on `sleep` only to a user with a session at the computer.
    @mc
    Scenario: A computer with nobody at its screen stays awake while agents work
      Given nobody is logged in at the computer's screen and the system refuses to hold off sleep
      When an agent starts working there
      Then the MC keeps the system from counting as idle instead and reports no failure
      And it holds off sleep again soon after the user logs in at the screen

    # Upstream #38072: a server inside WSL kept only its own Linux awake, and Windows slept under it.
    @backlog @mc @priority-low
    Scenario: Agents working inside WSL keep Windows awake
      Given the MC runs inside a WSL distribution and keeping the computer awake is on
      When an agent starts working there
      Then Windows itself is kept from sleeping
      And Windows may sleep again 60 seconds after the last active run ends

    # Upstream #38505: the log claimed a hold on sleep that the system had refused, and never said why it failed.
    @backlog @mc @priority-low
    Scenario: A hold on sleep the system refuses is logged with the reason
      Given the system refuses to hold off sleep, saying "Permission denied"
      When an agent starts working there
      Then the MC's log has a warning with "Permission denied" and how the attempt ended
      And the log never says sleep was held off or allowed again

    @mc
    Scenario Outline: Each profile sets how often background work runs
      Given the background profile is <profile>
      Then git is fetched <fetch> and providers are checked every <health>

      Examples:
        | profile       | fetch             | health       |
        | performance   | every 15 seconds  | 60 seconds   |
        | balanced      | every 30 seconds  | 5 minutes    |
        | battery saver | never             | 15 minutes   |

    @mc
    Scenario Outline: Background work pauses when the host is constrained
      Given the background profile is <profile>
      And the host reports it is <state>
      Then periodic background work <result>

      Examples:
        | profile       | state         | result   |
        | balanced      | locked        | pauses   |
        | balanced      | on low power  | pauses   |
        | balanced      | on battery    | continues |
        | battery saver | on battery    | pauses   |
        | performance   | on low power  | continues |

    @mc
    Scenario: Background work runs only while a client is watching
      Given a client reported it is watching git status for thread "Fix login"
      When the client closes its connection
      Then the MC stops fetching git for "Fix login"

    @mc
    Scenario: A client's activity report expires if not renewed
      Given a client reported it is watching provider status
      When the client does not renew the report for its lifetime
      Then the MC stops checking provider health for it

    @shared @backlog-mobile
    Scenario: Clients report what the user is looking at
      When the user opens a thread in the client
      Then the client tells the MC it is watching that thread's git status

    # Legacy: apps/web/src/lib/backgroundActivityReporter.ts (REPORT_INTERVAL_MS, LEASE_TTL_MS, debounce)
    @backlog @desktop @priority-low
    Scenario: A client renews its activity report well before the MC would let it lapse
      Given a client connected to an MC
      When nothing changes for a minute
      Then the client has told the MC it is watching at least once every 25 seconds
      And each report asks to be kept for 45 seconds

    @backlog @desktop
    Scenario: A client tells the MC at once when the user comes back to it
      Given the client is in the background
      When the user brings it to the front
      Then the client tells the MC it is in front within a moment

    @backlog @desktop @priority-low
    Scenario: A burst of changes is reported once
      Given the user switches threads, focus and windows within a fraction of a second
      Then the client sends one report to each MC for that burst

    @backlog @desktop @priority-low
    Scenario: A client that has been left alone reports itself as not in use
      Given the client is in front
      And the user has not touched it for 45 seconds
      Then the client reports it as in front but not recently used

    @backlog @desktop
    Scenario: Every connected MC hears the client's activity
      Given a client connected to "studio" and "laptop"
      When the client reports its activity
      Then both "studio" and "laptop" receive the report
      And a report that cannot reach "laptop" does not stop the one to "studio"

    @backlog @desktop @priority-low
    Scenario: Two views of one checkout are reported as one and end together
      Given two views of the same checkout's git status are open
      Then the client reports that checkout once
      When one view is closed
      Then the checkout is still reported
      When the other view is closed
      Then the checkout is no longer reported

    @backlog @desktop
    Scenario: Provider health is always reported and diagnostics only while shown
      Given a client that has just connected
      Then it reports watching provider status
      And it does not report watching diagnostics
      When the user opens diagnostics
      Then it also reports watching diagnostics

    @shared @backlog-mobile @priority-low
    Scenario: The user sets custom background intervals
      When the user chooses advanced background activity for the environment
      And the user sets git fetch to every 2 minutes and turns off pausing when locked
      Then the MC fetches git every 2 minutes, even when locked

    @backlog-desktop @backlog-mobile @desktop @mobile @tui @priority-low
    Scenario: Changing the profile keeps the custom intervals
      Given the user set git fetch to every 2 minutes
      When the user changes the background profile to performance
      Then git fetch is still every 2 minutes
      And the other intervals follow the performance profile

    @backlog @desktop @mobile @tui @priority-low
    Scenario Outline: Background intervals are whole seconds with a floor
      When the user enters <entry> for the <interval> interval
      Then the interval is <result>

      Examples:
        | interval                | entry | result                       |
        | git fetch               | 0     | off, so git is never fetched |
        | git fetch               | 7.4   | 7 seconds                    |
        | git fetch               | -5    | 0 seconds                    |
        | provider health         | empty | the smallest allowed         |

    # Upstream #24673: retyping 300 as 120 saved 30, 3, 0, 1 and 12 on the way, and 0 turns
    # health checks off.
    @backlog-desktop @backlog-mobile @shared
    Scenario: An interval is saved when the user finishes editing it
      Given the provider health check interval is 300 seconds
      When the user deletes it and types 120
      Then nothing is saved while the user types
      When the user leaves the field
      Then the interval is saved as 120 seconds, once

    # Upstream #24673
    @backlog-desktop @backlog-mobile @shared @priority-low
    Scenario: An interval cleared and left keeps its saved value
      Given the provider health check interval is 300 seconds
      When the user clears it and leaves the field
      Then the interval is still 300 seconds

    # Legacy: apps/web/src/components/settings/SettingsPanels.tsx (host power monitor intervals, minimum 5, normalizeIntervalSeconds)
    @backlog @desktop @priority-low
    Scenario Outline: Host power checks cannot be set faster than every 5 seconds
      When the user enters <entry> for the <interval> interval
      Then the interval is <result>

      Examples:
        | interval                | entry | result     |
        | active host power check | 2     | 5 seconds  |
        | active host power check | empty | 5 seconds  |
        | idle host power check   | 0     | 5 seconds  |
        | idle host power check   | 12.4  | 12 seconds |

    # Legacy: apps/web/src/components/settings/SettingsPanels.tsx, SourceControlSettings.tsx,
    # apps/web/src/components/ui/number-field.tsx (Increase and Decrease, arrow keys; steps of 5 or 30)
    @backlog @desktop @priority-low
    Scenario Outline: The interval buttons and arrow keys step by the interval's own amount
      Given the <interval> interval is <from> seconds
      When the user chooses Increase, or presses the up arrow in the field
      Then the interval is <up> seconds
      When the user chooses Decrease, or presses the down arrow in the field
      Then the interval is <from> seconds again

      Examples:
        | interval                | from | up  |
        | git fetch               | 60   | 65  |
        | provider health         | 300  | 330 |
        | active host power check | 10   | 15  |
        | idle host power check   | 60   | 90  |

    @backlog @desktop @priority-low
    Scenario: Decreasing an interval stops at its smallest allowed value
      Given the git fetch interval is 3 seconds
      When the user chooses Decrease
      Then the interval is 0 seconds
      When the user chooses Decrease again
      Then the interval is still 0 seconds

    # Legacy: apps/web/src/components/settings/SettingsPanels.tsx (BackgroundActivityDialog, resetBackgroundActivitySettings)
    @backlog @desktop @priority-low
    Scenario: Resetting all background activity settings returns to the default profile
      Given the user set custom background intervals and turned off pausing when locked
      When the user chooses to reset all background activity settings
      Then every interval and every pause rule is back at its default
      And the background profile is the default one

    # Legacy: apps/web/src/components/settings/SettingsPanels.tsx (background activity profile select, isEnvironmentScope)
    @backlog @desktop
    Scenario: Advanced background activity needs a single environment
      Given the settings apply to "laptop" and "server" together
      When the user looks at the background profile choices
      Then the advanced choice is listed as needing one environment and cannot be chosen
      When the user picks only "laptop"
      Then the advanced choice can be chosen

    # Legacy: apps/web/src/components/settings/SettingsPanels.tsx (BACKGROUND_ACTIVITY_BOOLEAN_OVERRIDES)
    @backlog @desktop @priority-low
    Scenario Outline: Each pause rule can be turned off separately
      Given the user chose advanced background activity for the environment
      When the user turns off <rule>
      Then <condition> no longer pauses background work
      And the other pause rules keep their setting

      Examples:
        | rule                        | condition                          |
        | pausing when locked         | the host being locked              |
        | pausing on host low power   | the host being in low power mode   |
        | pausing on client low power | the client being in low power mode |
        | pausing on battery          | the host being on battery          |

    @backlog @desktop @mobile @tui @priority-low
    Scenario: A legacy interval setting shows up as advanced
      Given the settings file still holds a git fetch interval from before profiles existed
      When the user opens background activity
      Then the profile reads as advanced
      And restoring defaults clears the legacy interval too

  Rule: The background service keeps the MC running

    # Upstream #35968 refused a home whose path systemd could not load. The MC quotes and
    # escapes every value it writes into the unit instead (`HalC2.Service.unit_value/2`), so
    # any home installs.
    @mc
    Scenario: A home whose path systemd would misread still gets a unit that runs it
      Given the HAL-C2 home's path holds a quote, a backslash, a percent sign and a dollar sign
      When the user installs the background service for that home
      Then systemd reads the unit as starting the MC with that exact home and logging into it
      And service status reads the same home back from the unit

    # Upstream #35966: the launcher repointed the unit the systemd manager loads at each update.
    # Dropped: the MC's unit runs the release's own bin/hal-c2-service, and an update installs
    # into that release and names its version in releases/start_erl.data, so the unit never
    # changes ("The service starts the MC again after an update restart"). Where the unit is
    # written is "On Linux the service is installed where the user's service manager looks".
    @dropped @mc
    Scenario: An update repairs the unit systemd actually loads
      Given the Linux service and the user manager have different configuration directories
      When the service updates its runtime
      Then the unit loaded by the manager points to the updated executable

    # Upstream #35958: service launcher keeps a T3 home that ends in a space.
    @mc @priority-low
    Scenario: The service keeps a trailing space in its home
      When the background service starts with a home whose name ends in a space
      Then it reads service state from that exact home

    # Upstream #35691: t3 status no longer suggests --no-lan under a T3CODE_HOST override.
    # Dropped: the MC never listened on the network by default, so there is no --no-lan to
    # suggest, and the unit sets the address it listens on itself (`install --lan`), which is
    # what status reports ("The service status shows how other devices reach this machine").
    @dropped @mc @priority-low
    Scenario: Service status respects an explicit listen address
      Given a host override decides where the service listens
      When the user checks service status
      Then the advice omits the suggestion to disable the old LAN default

    @mc
    Scenario: The service starts the MC again after an update restart
      Given the MC runs under its service
      When the MC stops to finish an update
      Then the service starts it again on the new version

    @mc
    Scenario: The user installs and removes the background service
      When the user installs the background service
      Then the server starts at login and runs without a client
      When the user uninstalls the service
      Then the server no longer starts at login

    @mc
    Scenario Outline: Service status explains what needs fixing
      Given the service <problem>
      When the user checks the service status
      Then the status names the problem and how to fix it

      Examples:
        | problem                                  |
        | cannot linger after logout on Linux      |
        | is disabled                              |
        | is stopped                               |
        | is waiting for a restart                 |

    # Upstream #36359: a repaired service can start again after systemd throttled it.
    @mc
    Scenario: A repaired service can start again after systemd throttled it
      Given the MC hit systemd's start limit and the user repaired the cause
      When the user reinstalls the service before the limit expires
      Then the service starts without a manual reset

    @mc
    Scenario: Reinstalling repairs a broken service
      Given the service definition was damaged
      When the user installs the background service again
      Then the service runs normally

    # Upstream #23878: a plain install rewrote a service that served another home onto the empty
    # default one, so the user's projects and threads disappeared from the app, and upstream
    # refused such an install. The MC keeps its documented repair instead
    # (docs/user/background-service.md): an install names the home the service gets, so a repair
    # gives the same flag again and one without it moves the service back to the usual
    # directories, leaving the other home's files where they are. status, restart and uninstall
    # read the home from the unit and need no flag.
    @mc
    Scenario: Installing the service sets the HAL-C2 home it serves
      Given the background service serves the HAL-C2 home "/srv/hal-c2"
      When the user installs the background service again for "/srv/hal-c2"
      Then the service serves "/srv/hal-c2"
      And service status without a flag reads "/srv/hal-c2" from the service
      When the user installs the background service without naming a home
      Then the service serves the usual HAL-C2 directories
      And the files in "/srv/hal-c2" are left as they were

    @mc
    Scenario: The service survives an agent process being killed for memory
      Given the background service is running a provider's agent process
      When the system kills that agent process for using too much memory
      Then the service and the MC keep running

    @mc
    Scenario: The service finds provider tools on the installer's search path
      Given a provider tool that is on the user's PATH at install time
      When the user installs the background service
      Then the service can start that provider tool
      And the folders where providers are usually installed are searched as well

    # Upstream #22856: emulators did not boot from the service without the shell's JAVA_HOME.
    @mc @priority-low
    Scenario Outline: The service takes JAVA_HOME from the login shell only when it has none
      Given the user's login shell sets JAVA_HOME to "/opt/homebrew/opt/openjdk@17"
      And the service's own environment <own>
      When the background service starts the MC
      Then the MC uses JAVA_HOME "<used>"

      Examples:
        | own                                  | used                          |
        | has no JAVA_HOME                     | /opt/homebrew/opt/openjdk@17  |
        | sets JAVA_HOME to "/usr/lib/jvm/21"  | /usr/lib/jvm/21               |

    # Upstream #19486: installing or updating rewrote the unit or plist and lost custom entries.
    @mc
    Scenario: The service's own environment file survives reinstalls and updates
      Given the user set "HTTPS_PROXY" in the service environment file in the HAL-C2 home
      When the background service is installed again or updated
      Then the file is left as it was
      And the MC the service starts next has "HTTPS_PROXY" set
      But a variable the service sets for itself cannot be overridden from that file

    @mc
    Scenario: Installing an older version over a newer service is refused
      Given the background service runs version 1.4.0
      When the user installs the background service from version 1.3.0
      Then the install is refused as a downgrade
      And it goes ahead only when the user explicitly allows a downgrade

    # hal-c2#3734: the version was unpacked on the machine before, so the file ran the newer one.
    @mc
    Scenario: An allowed downgrade by a single file installs the version of that file
      Given the single-file MC of 1.3.0 installed the background service before 1.4.0 did
      When the user runs the single file of 1.3.0 with "install --allow-downgrade"
      Then the install says the service was updated, and restarts it
      And the service starts 1.3.0 next, with the launchers of 1.3.0

    # Upstream #37873: a move to an older build did not ask that build whether it knows the database, as an update from the app does.
    @mc @backlog @priority-high
    Scenario: An allowed downgrade to a version that does not know the database is refused
      Given the background service of 1.4.0 has migrated the database past what 1.3.0 knows
      When the user runs the single file of 1.3.0 with "install --allow-downgrade"
      Then the install is refused, saying 1.3.0 does not know the database's newer migrations and to stay on the newer release
      And the service starts 1.4.0 next
      And a version that cannot say whether it supports the database is refused too

    @mc
    Scenario: A refused install by an older single file leaves the release as it was
      Given the single-file MC of 1.4.0 installed the background service
      When the user runs the single file of 1.3.0 with "install"
      Then the install is refused as a downgrade
      And the service starts 1.4.0 next, with the launchers of 1.4.0
      And asking the single file of 1.3.0 for the status changes neither

    @mc
    Scenario: A single file stopped half way leaves no release behind the launchers of another
      Given the single-file MC of 1.4.0 installed the background service
      When the single file of 1.3.0 is stopped at each step of "install"
      Then every time the service starts 1.4.0 next, with the launchers of 1.4.0
      When the single file of 1.3.0 is stopped at each step of a start
      Then every time the next run of either file leaves one version with its own launchers

    @mc
    Scenario: Installing the service is refused while a remote update is pending
      Given a remote update is waiting to be applied
      When the user installs the background service
      Then the install is refused saying an update is pending
      And the service is left as it was

    @mc @priority-low
    Scenario: Installing without starting only rewrites the service files
      When the user installs the background service without starting it
      Then the service definition is rewritten
      And a running service is marked as waiting for a restart

    # Upstream #29901: an update run again without restarting said the service ran the new version
    # it had not switched to yet.
    @mc @priority-low
    Scenario: An update that leaves the service waiting for a restart says which version still runs
      Given the background service was pointed at 0.1.6 and is waiting for a restart
      When the user updates to 0.1.6 again without restarting the service
      Then the update ends saying the service is still running the version before 0.1.6

    @mc @priority-low
    Scenario: Restarting the service leaves a service for another HAL-C2 home alone
      Given a background service that serves a different HAL-C2 home
      When the user restarts the service from this home
      Then the other home's service is not restarted

    # Upstream #29872: uninstalling the service from a test home removed the live service of
    # another home.
    @mc @priority-low
    Scenario Outline: Uninstalling the service leaves a service for another HAL-C2 home alone
      Given a background service that <serves>
      When the user uninstalls the service from this home
      Then <outcome>

      Examples:
        | serves                                    | outcome                                                                   |
        | serves a different HAL-C2 home            | the service is kept and the user is told to name its home to remove it    |
        | names no HAL-C2 home                      | the service is removed                                                    |
        | has a status that cannot be read          | the service is removed                                                    |

    @mc
    Scenario: A repair that fails does not leave the service stopped
      Given the background service is running
      When the user repairs it and the repair fails
      Then the service that was running before is started again

    @mc @priority-low
    Scenario: On Linux the service gets lingering before it is installed
      Given the user's account cannot keep services running after logout
      When the user installs the background service
      Then the installer turns lingering on if it may
      And otherwise the status says to run the loginctl enable-linger command as an administrator

    # Upstream #29244: with the XDG config root relocated, setup wrote the unit outside systemd's
    # search path, and the installer's shell could disagree with the user manager about that root.
    @backlog @mc @priority-low
    Scenario: On Linux the service is installed where the user's service manager looks
      Given the user's service manager reads its user units from a relocated config folder
      And the installing shell names a different config folder
      When the user installs the background service
      Then the service is written where the service manager looks, and starts at login
      And its status, restart and uninstall use that same folder

    # Windows runs the background service through Task Scheduler now (the Rule "Running the
    # background service on Windows" below), so the install no longer refuses there.
    @dropped @mc @priority-low
    Scenario: Windows has no background service yet
      Given the MC runs on Windows
      When the user installs the background service
      Then the install fails closed saying the background service is not available on Windows

    # Upstream #14361: a restart or update run from inside the service stopped its own caller
    # before starting the service again; it now hands the work to the service manager.
    @mc
    Scenario: Restarting the service from a terminal inside HAL-C2 brings it back
      Given the MC runs under its service
      When the user restarts the service from a terminal in one of its threads
      Then the user is told the restart is under way
      And the MC comes back running under the service


    # Upstream #27996: the background service listened on the whole local network with a pairing
    # code as its only lock, and nothing said so. Setting up now asks how other devices reach the
    # machine. Its HAL-C2 Connect route is left out (Connect is not supported yet).
    @mc @priority-high
    Scenario: A new background service answers only on this machine until the local network is chosen
      Given the background service is not installed
      When the user installs the background service without choosing the local network
      Then the MC answers only on this machine
      When the user chooses to let other devices reach it over the local network
      Then the MC also answers on the local network with a pairing code as its lock

    # Upstream #27996: a service installed before the choice existed keeps listening on the network.
    # Dropped: an MC service never listened on the network before `install --lan` (the MC's
    # listen address has always defaulted to 127.0.0.1), so there is no old default to keep.
    @dropped @mc
    Scenario: A service from before the choice keeps the local network and says so
      Given the background service was installed before the local network was a choice
      When the user checks the service status
      Then the status shows the local network as on, the old default

    # Upstream #27996: one command sets up how devices reach the machine, from a terminal or a script.
    # Dropped: the MC's install never asks. It answers on this machine only unless `--lan` is
    # given, with or without a terminal ("A new background service answers only on this machine
    # until the local network is chosen"); row 2 is `install --lan`.
    @dropped @mc
    Scenario Outline: Setting up the service <how>
      Given the background service is not installed
      When the user sets up the service <how>
      Then <outcome>

      Examples:
        | how                                         | outcome                                                       |
        | from a terminal                             | the user is asked whether other devices use the local network |
        | with the local network named on the command | nothing is asked and the local network is on                  |
        | with no terminal and no choice given        | setup stops and prints the options to pass                    |

    # Upstream #27996: running setup again restarts only for a setting read at start.
    # Dropped: the MC's install is also its repair and always starts the unit it writes, and
    # `install --no-start` is the way to leave what runs running ("Installing without starting
    # only rewrites the service files"). Agents keep working through the restart, so there are
    # no running turns to warn about.
    @dropped @mc
    Scenario: Setting up again restarts the service only when its listening changed
      Given the background service runs with the local network on
      When the user sets up the service again with the local network on
      Then the service is not restarted
      When the user sets up the service again with the local network off
      Then the user is warned that running agent turns will stop
      And the service restarts answering only on this machine

    # Upstream #27996: the status shows the service and how other devices reach it together.
    @mc
    Scenario: The service status shows how other devices reach this machine
      Given the background service runs with the local network on
      When the user checks the service status
      Then the status shows the service's version and that the local network is on with a pairing code as its lock
      And it says anyone on the local network or tailnet can reach the port

    # hal-c2#3733: the restart said that no service is installed.
    @mc
    Scenario Outline: Restarting where only T3 Code's service is installed names it, as the status does
      Given T3 Code installed the background service on <system>
      When the user restarts the background service
      Then the restart fails naming T3 Code's service and the install that replaces it
      And T3 Code's service is left as it was
      And the service status names the same service

      Examples:
        | system |
        | Linux  |
        | macOS  |

    # T3 Code's unit does not say who reaches its server: that choice is in a file of T3 Code's.
    @mc
    Scenario: The status of a service T3 Code installed does not guess who can reach it
      Given T3 Code installed the background service
      When the user checks the service status
      Then the status says it does not know whether other devices reach the service
      And it names the installs that keep the service to this machine and open it to the network

    # Upstream #27996: where no background service can run, setup prints the command to run instead.
    @mc @priority-low
    Scenario Outline: Without a background service install names the command to run the MC in a terminal
      Given the machine <why>
      When the user installs the background service on the local network for the HAL-C2 home "/srv/hal-c2"
      Then the install changes nothing and names the command that runs the MC in a terminal with that home on the local network

      Examples:
        | why                                       |
        | has no service manager HAL-C2 supports    |
        | runs systemd without a user manager       |

    # Upstream #31906: service hints lost the custom home passed on the command line.
    @mc
    Scenario: Service instructions keep the selected home
      Given the user requests service status for a custom HAL-C2 home
      When the command suggests installing the service
      Then the suggested command selects that same home

    # Upstream #29923: on a Linux host with no login session, such as a container or a remote
    # workspace, installing the service stopped at once.
    @mc
    Scenario: The service installs on a Linux host without a login session
      Given a Linux host whose user has no login session but a running user service manager
      When the user installs the background service
      Then the service is installed and starts the MC

    # Upstream #30487: the npm launcher forwarded SIGTERM and waited forever when a stalled runtime
    # could not exit, so launchd killed only the launcher and left the runtime behind.
    # Dropped: HAL-C2 ships a native release with no Node npm launcher wrapper.
    @dropped @mc
    Scenario: The npm launcher forces a stalled runtime to stop after a stop signal
      Given the npm launcher receives a stop signal while the runtime is stalled shutting down
      When the runtime does not exit within the shutdown grace period
      Then the launcher escalates to force-stop the runtime before exiting

  # Upstream #34524: Windows hosts can install and run the background service via Task Scheduler so remote Update reaches them.
    # Upstream #35976: updating service.env split or corrupted quoted multiline values (such as
    # PEM keys or certificates) when rewriting the file line by line. The MC only reads it.
    @mc @priority-low
    Scenario: A quoted multiline value in service.env reaches the MC intact
      Given service.env contains a quoted multiline variable alongside another setting
      When the MC starts as the background service
      Then it has both variables, the multiline one with its newlines and quotes intact
      And the file is left as it was

    # Upstream #25237: after another server claimed the home directory, the background service launcher stayed idle forever even after the other server exited.
    @backlog @mc
    Scenario: The background service restarts once another server releases the home directory
      Given the background service yielded because another server owned the HAL-C2 home
      When that other server exits and releases ownership
      Then the background service launcher detects ownership has cleared and restarts the active MC runtime
      And any pending update resumes once ownership clears

  Rule: Running the background service on Windows

    # The MC runs this against a fake schtasks.exe; a real Windows host is hal-c2#3258.
    @mc
    Scenario: A Windows host runs the background service and supports remote updates
      Given HAL-C2 runs on Windows
      When the user installs the background service
      Then a per-account logon scheduled task runs the headless MC launcher without duplicate instances
      And the running MC reports that it is managed as a background service so remote Update and Update all can update and restart it

    # Upstream #38494: a home folder with characters outside the system's code page was garbled in the Windows task.
    @backlog @mc
    Scenario: The Windows background service keeps a home folder named in any script
      Given HAL-C2 runs on Windows with its home in "C:\Users\sam\张三\hal-c2"
      When the user installs the background service
      Then the scheduled task starts the launcher from "C:\Users\sam\张三\hal-c2"
      And updating HAL-C2 keeps the version that task starts
    # Upstream #34886: systemd and launchd appended indefinitely to boot-service.log; the launcher
    # now discovers the log path from the installed service definition and truncates it in place once
    # it exceeds 10 MiB.
    @backlog @mc @priority-low
    Scenario: The boot service log is emptied in place once it passes 10 MiB
      Given the installed background service writes its output to a log file over 10 MiB
      When the service launcher starts or checks the log size
      Then the log file is truncated in place so it does not grow without bound
