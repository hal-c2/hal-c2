# Sources:
#   https://github.com/pingdotgg/t3code/pull/39771
#   https://github.com/pingdotgg/t3code/pull/38281
#   https://github.com/pingdotgg/t3code/pull/37151
#   https://github.com/pingdotgg/t3code/pull/34944
#   https://github.com/pingdotgg/t3code/pull/22629
#   https://github.com/pingdotgg/t3code/pull/24716
#   https://github.com/pingdotgg/t3code/pull/21658
#   https://github.com/pingdotgg/t3code/pull/21070
#   https://github.com/pingdotgg/t3code/pull/18575
#   https://github.com/pingdotgg/t3code/pull/19402
#   https://github.com/pingdotgg/t3code/pull/16886
#   https://github.com/pingdotgg/t3code/pull/12919
#   docs/user/remote-access.md (Load balancing, Local environment off)
#   docs/user/install.md (Windows Subsystem for Linux)
#   docs/internals/connection-runtime.md (saved environments, registry)
#   apps/server-ex/lib/hal_c2/environment.ex (descriptor, label, environmentIcon capability, platform.machine)
#   apps/server-ex/lib/hal_c2/environment/machine.ex
#   apps/tui/src/environments.ts, apps/tui/src/host/sections/environments.ts (the terminal client's list)
#   apps/server/src/environment/ServerEnvironmentLabel.ts (friendly machine name)
#   apps/server/src/environment/ServerEnvironmentMachine.ts (machine kind from hardware)
#   apps/server/src/environment/RemoteOpenTargets.ts (SSH names the MC advertises)
#   packages/contracts/src/environment.ts (ENVIRONMENT_MACHINE_KINDS, environmentIcon capability)
#   packages/contracts/src/settings.ts (environmentIcon, loadBalancingEnabled, loadBalancingWeights)
#   apps/web/src/components/settings/ConnectionsSettings.tsx (environment list, Primary environment,
#     Remove from this device, WSL backend, "The environment is saved and will reconnect on app startup.")
#   apps/web/src/components/settings/EnvironmentRow.tsx (This machine, HAL-C2 Connect, Remote link, SSH)
#   apps/web/src/components/settings/EnvironmentIconPicker.tsx
#   apps/web/src/components/settings/LoadBalancingSettings.tsx
#   apps/desktop-qt/src/native/LoadBalancingController.cpp, qml/HalC2/Bricks/LoadBalancingGroup.qml
#   apps/web/src/components/settings/LocalEnvironmentSetting.tsx
#   apps/desktop/src/wsl/DesktopWslBackend.ts, DesktopWslEnvironment.ts (preflight failures, Windows fallback, connecting splash,
#     runtime install/verify/prune/invalidate, login-shell PATH, distro address)
#   apps/desktop/src/ipc/methods/window.ts (getLocalEnvironmentBootstraps lists a starting WSL backend as pending)
#   apps/desktop/src/app/DesktopConnectionCatalogStore.ts, settings/DesktopSavedEnvironments.ts (saved credentials need system secret storage)
#   apps/web/src/connection/platform.ts, desktopLocal.ts (local backends kept while the topology cannot be read)
#   apps/mobile/src/features/connection/ConnectionsRouteScreen.tsx, LocalEnvironmentList.tsx,
#     ConnectionEnvironmentRow.tsx, environmentSections.ts, CloudEnvironmentRows.tsx
#   apps/tui/src/features.backlog.test.ts (environment-connections)
#   Shared domain: connections/cluster.feature holds the MC cluster and its sidebar;
#   settings/connections.feature holds the desktop Connections page (remove, switch off, icon, WSL);
#   settings/local-environment.feature and settings/load-balancing.feature hold those controls;
#   mobile/pairing-and-environments.feature holds managing environments from a phone.
#   https://github.com/pingdotgg/t3code/pull/14972
#   https://github.com/pingdotgg/t3code/pull/15467
#   https://github.com/pingdotgg/t3code/pull/22962
#   https://github.com/pingdotgg/t3code/pull/34745
#   https://github.com/pingdotgg/t3code/pull/35971
#   https://github.com/pingdotgg/t3code/pull/35589
#   https://github.com/pingdotgg/t3code/pull/23934
#   https://github.com/pingdotgg/t3code/pull/35607
#   https://github.com/pingdotgg/t3code/pull/25734
#   https://github.com/pingdotgg/t3code/pull/35719

Feature: Managing environments on a client
  A client keeps a list of the environments it has paired with. Each shows its machine, label
  and how it is reached, and new threads can be spread across them.

  Background:
    Given a client paired with two environments

  @mc
  Scenario: An MC describes itself for the environment list
    When a client reads the MC's descriptor
    Then it names the environment id, label, platform and detected machine kind

  @backlog @mc @priority-low
  Scenario Outline: An MC with no configured label names itself by the friendliest name its machine has
    Given no label is configured
    And the machine <has>
    When a client reads the MC's descriptor
    Then the label is <label>

    Examples:
      | has                                                 | label                            |
      | is a Mac with a computer name                       | the computer name                |
      | is a Linux machine with a pretty host name          | the pretty host name             |
      | is a Linux machine that only has a plain host name  | the host name                    |
      | has no host name at all                             | the name of the MC's working folder |

  @backlog @mc @priority-low
  Scenario Outline: The machine kind is read from the hardware
    When a client reads the descriptor of an MC running on <machine>
    Then the detected machine kind is <kind>

    Examples:
      | machine                                    | kind       |
      | a Mac mini                                 | mac-mini   |
      | a Mac Studio                               | mac-studio |
      | a MacBook                                  | laptop     |
      | an iMac or a Mac Pro                       | desktop    |
      | a Linux machine with a laptop chassis      | laptop     |
      | a Linux machine with a server chassis      | server     |
      | a virtual machine of a cloud or hypervisor | cloud      |
      | Windows Subsystem for Linux                | linux      |
      | a machine that gives no hardware signal    | none, so clients draw a generic server |

  @mc
  Scenario Outline: The MC advertises the SSH names that reach it
    Given <situation>
    When a client asks the MC for its configuration
    Then the MC advertises <targets> for opening workspaces over SSH

    Examples:
      | situation                                                   | targets                                         |
      | no SSH server is listening on this machine                   | no SSH names                                    |
      | the SSH server listens only on IPv6 loopback                 | its names, because it is listening              |
      | Tailscale reports a MagicDNS name and the machine has a name | the tailnet name first, then the .local name    |
      | Tailscale is not available                                   | only the machine's .local name                  |

  @mc
  Scenario Outline: Tailscale SSH alone advertises the tailnet name
    Given no SSH server is listening on this machine
    And Tailscale reports a MagicDNS name and <tailscale>
    When a client asks the MC for its configuration
    Then the MC advertises <targets> for opening workspaces over SSH

    Examples:
      | tailscale                                    | targets                |
      | serves SSH                                   | only the tailnet name  |
      | does not serve SSH                           | no SSH names           |
      | was taken down with SSH still switched on    | no SSH names           |

  @mc
  Scenario: A slow SSH name check does not stall the configuration
    Given finding the machine's SSH names takes longer than a client should wait
    When a client asks the MC for its configuration
    Then the configuration arrives without SSH names

  @mc
  Scenario: A chosen environment icon persists on the MC
    Given a paired administrator's client
    When it sets the environment icon to "mac-studio"
    And the MC restarts
    Then the MC's settings still name "mac-studio" as the environment icon

  @mc
  Scenario: Clearing the environment icon returns to the detected machine
    Given an environment icon was chosen
    When a client clears the environment icon
    Then the MC's settings name no icon
    And the descriptor still names the machine the MC detected

  @tui @priority-high
  Scenario: The user sees every saved environment and how it is reached
    When the user opens the list of environments
    Then each environment shows its label, its icon and whether it is this machine, a remote link or SSH
    And each shows whether it is connected

  @backlog @desktop @mobile
  Scenario: A removed environment can be added back by pairing again
    Given the user removed an environment from this device
    When the user pairs with it again
    Then it returns to the list with its threads

  @backlog @desktop @mobile @priority-high
  Scenario: A saved environment reconnects when the app starts
    Given a saved environment that was offline
    When the app starts
    Then the client reconnects to it without pairing again

  # Legacy: packages/client-runtime/src/platform/storageDocument.ts (disabledEnvironmentIds)
  @backlog @desktop @mobile
  Scenario: A switched-off environment is still off after the app restarts
    Given "Build box" is switched off
    When the app starts
    Then "Build box" is listed as switched off
    And the client does not connect to "Build box"

  # Legacy: packages/client-runtime/src/platform/storageDocument.ts (registerConnectionInCatalog keeps the flag)
  @backlog @desktop @mobile
  Scenario: Editing a switched-off environment leaves it switched off
    Given "Build box" is switched off
    When the user changes its name or address and saves
    Then "Build box" is listed with the change
    And it is still switched off

  # Legacy: packages/client-runtime/src/platform/storageDocument.ts (removeConnectionFromCatalog)
  @backlog @desktop @mobile
  Scenario: A switched-off environment that is removed and paired again starts switched on
    Given "Build box" is switched off
    When the user removes "Build box" and pairs with it again
    Then "Build box" is connected

  # Upstream #16886: a switched-off environment's threads leave the lists until it is back.
  @backlog @desktop @mobile
  Scenario: Switching an environment off hides its threads until it is switched on
    Given "Build box" has the active thread "Fix checkout" and the settled thread "Old docs"
    When the user switches "Build box" off
    Then neither thread is in the thread list or on the settled shelf
    When the user switches "Build box" on
    Then "Fix checkout" is listed again and "Old docs" is back on the settled shelf

  @tui @priority-high
  Scenario: The user switches the terminal client to another environment
    Given the terminal client knows a local and a remote environment
    When the user activates the remote environment
    Then the terminal client shows that environment's projects and threads

  @tui
  Scenario: An unreachable environment cannot be activated
    Given a known environment that is offline
    When the user tries to activate it
    Then the terminal client says it is unreachable
    And stays on the current environment

  @desktop @mobile @backlog-mobile @priority-low
  Scenario Outline: The icon cannot be changed
    Given <situation>
    When the user tries to change the environment's icon
    Then the client says <reason>

    Examples:
      | situation                                        | reason                                                   |
      | the environment is not connected                 | connect to the environment to change its icon            |
      | the environment's server predates icons          | the server is too old to keep an icon and should update  |
      | the user's session cannot change settings        | this session cannot change the environment's settings    |

  @desktop
  Scenario: A preference saved by an older build snaps to the nearest choice
    Given an environment's saved load weight is 80
    When the user opens load balancing
    Then the environment shows "Prefer"

  @desktop
  Scenario: Turning load balancing off keeps the preferences
    Given load balancing is on with preferences set
    When the user turns load balancing off
    And turns it on again
    Then the earlier preferences are back

  # The MC holds the preferences it places threads by (settings/load-balancing.feature), so its clients share them.
  @dropped @desktop
  Scenario: Load preferences belong to each client
    Given two desktop clients paired with the same environments
    When the user sets a preference on one client
    Then the other client keeps its own preferences

  @backlog @mobile @priority-low
  Scenario: Mobile keeps its manual environment choice
    Given load balancing is on in the desktop client
    When the user starts a thread on mobile
    Then mobile uses the environment the user chose

  @backlog @desktop
  Scenario: Choosing a WSL distro runs the local environment inside it
    Given the machine runs Windows with a WSL distro that has the provider CLIs installed
    When the user chooses that distro for the local environment
    Then HAL-C2 installs its own MC runtime in the distro without further steps
    And agents and projects run inside the distro with the provider CLIs installed there

  # Upstream #21070: a cold WSL distro got ten seconds to boot and was abandoned while starting.
  @backlog @desktop @priority-low
  Scenario: A stopped WSL distro gets time to boot before the app gives up on it
    Given the local environment runs in a WSL distro that is stopped
    When the app starts and the distro takes 15 seconds to boot
    Then the local environment starts in the distro
    And the app gives up only after the distro has had 30 seconds

  @backlog @desktop @priority-low
  Scenario: The first launch after an app update prepares the distro again
    Given the local environment runs in a WSL distro
    When the app starts for the first time after an update
    Then the MC runtime in the distro is brought up to the app's version before it connects

  @backlog @desktop
  Scenario: The user switches the WSL distro
    Given the WSL backend runs
    When the user picks another distro and confirms
    Then the WSL backend restarts on that distro
    And sessions running on the old distro are interrupted

  # Upstream #38281: a distro installed while the app ran was not offered until the app restarted.
  @backlog @desktop @priority-low
  Scenario: A WSL distro installed while the app runs is offered when settings are opened again
    Given the user opened the WSL settings when only "Ubuntu" was installed
    When the user installs "Debian" and opens those settings again
    Then "Ubuntu" is shown at once and "Debian" joins it when Windows has answered
    And searching the settings or the command palette finds "Debian" too

  @backlog @desktop
  Scenario: Windows runs when WSL is unavailable
    Given the user chose to run only WSL
    And WSL is unavailable
    When the app starts
    Then the Windows backend runs instead
    And the client says to turn WSL off to clear the preference

  # Legacy: apps/desktop/src/wsl/DesktopWslBackend.ts, apps/desktop/src/wsl/DesktopWslEnvironment.ts (preflight failures)
  @backlog @desktop @priority-low
  Scenario: A WSL start that cannot be fixed falls back to Windows for good
    Given the user chose to run only WSL
    And the distro lacks something HAL-C2 cannot supply
    When the app starts
    Then the user is told "WSL backend couldn't start" with the reason
    And the Windows backend runs instead
    And the next start uses Windows too until the user turns WSL on again in the Connections settings

  # Upstream #21658: a runtime that failed to install in the distro lost its loader error behind
  # the fallback's; the reason given is now the install's own.
  @backlog @desktop @priority-low
  Scenario: A WSL runtime that fails to install names what is missing
    Given the user chose to run only WSL
    And the distro lacks a library HAL-C2's runtime needs
    When the app installs its runtime in the distro and the runtime cannot start
    Then the user is told "WSL backend couldn't start" with the missing library named

  @backlog @desktop @priority-low
  Scenario: A WSL start that keeps failing for a passing reason falls back to Windows for this launch only
    Given the user chose to run only WSL
    And WSL answers too slowly or not at all for several attempts in a row
    When the app starts
    Then the user is told "WSL backend is still unavailable"
    And the Windows backend runs for this launch
    And the next start tries WSL again

  @backlog @desktop @priority-low
  Scenario: A WSL backend that fails beside Windows leaves Windows running
    Given the user chose to run both Windows and WSL
    And the WSL backend cannot start
    When the app starts
    Then the Windows backend runs normally
    And the Connections settings say why the WSL backend could not start

  # Upstream #18575: unregistering the WSL backend stops it for good instead of leaving it
  # to be restarted as if it had crashed.
  @backlog @desktop @priority-low
  Scenario: Turning off the WSL backend while the app runs keeps it off
    Given the user chose to run both Windows and WSL and both are running
    When the user turns the WSL backend off
    Then the WSL backend stops
    And it is not started again when its process exits

  @backlog @desktop @priority-low
  Scenario: A WSL backend that is still starting shows as connecting
    Given the user chose to run both Windows and WSL
    And the WSL backend is still starting
    When the user looks at the environments
    Then the WSL environment shows as connecting
    And no client tries to reach it until it is ready

  # Upstream #37151: with both backends running only Windows could be chosen in the sharing settings.
  @backlog @desktop @priority-low
  Scenario: A WSL backend that runs beside Windows can be chosen in the sharing settings
    Given the user runs both the Windows backend and the WSL distro "Ubuntu"
    When the user opens the settings for sharing and access
    Then both can be chosen there, each with its own paired clients
    And a change made for "Ubuntu" leaves Windows as it was

  # Legacy: apps/web/src/connection/platform.ts, desktopLocal.ts (topology read failure vs empty topology)
  @backlog @desktop @priority-low
  Scenario: A local backend stays listed while the app cannot read which backends are running
    Given the app reached the WSL backend beside the Windows one
    When the app cannot read which local backends are running
    Then the WSL environment stays listed while its last credential is still valid
    And an environment whose credential has run out is no longer shown as reachable

  @backlog @desktop @priority-low
  Scenario: A local backend that stopped is removed once the app can read the list again
    Given the app reached the WSL backend beside the Windows one
    When the app reads which local backends are running and the WSL one is not among them
    Then the WSL environment is no longer listed

  @backlog @desktop @priority-low
  Scenario: Starting only WSL shows that WSL is connecting
    Given the user chose to run only WSL
    When the app starts
    Then a small window says it is connecting to WSL until the main window opens
    And bringing the app forward while it waits shows that window again

  # Uncertain: the checks were about Node, build tools and node-pty in the distro; the MC's runtime needs differ.
  @backlog @desktop @priority-low
  Scenario Outline: A distro that cannot run the MC says what is wrong
    Given the user chose a WSL distro that <problem>
    When the app prepares the WSL backend
    Then the user is told what is missing or wrong in that distro
    And the WSL backend does not start

    Examples:
      | problem                                                  |
      | lacks a tool HAL-C2 needs to run its runtime             |
      | has a runtime HAL-C2 cannot run on that architecture     |
      | runs out of disk space while the runtime is installed    |
      | takes too long to install the runtime                    |

  # Legacy: apps/desktop/src/wsl/DesktopWslEnvironment.ts (buildWslRuntimeInstallScript, sha256 identity)
  @backlog @desktop @priority-low
  Scenario: A runtime installed in the distro is reused while it still runs
    Given the distro already holds the runtime for this version of the app
    When the app prepares the WSL backend
    Then the existing runtime is used without installing it again

  @backlog @desktop @priority-low
  Scenario: A runtime that does not match its recorded checksum is not installed
    Given the runtime shipped with the app does not match the checksum recorded for it
    When the app prepares the WSL backend
    Then the runtime is not installed in the distro
    And the user is told the runtime does not match its checksum

  @backlog @desktop @priority-low
  Scenario: A runtime that was changed after it was installed is installed again
    Given the runtime in the distro no longer matches what the app installed there
    When the app prepares the WSL backend
    Then the runtime is installed again from the app's copy

  @backlog @desktop @priority-low
  Scenario: Two launches preparing the same distro do not interfere
    Given two backends are being prepared at the same time in one distro
    When both need the same runtime
    Then the runtime is installed once
    And neither launch sees a half-installed runtime

  @backlog @desktop @priority-low
  Scenario: A runtime that fails its check at launch is installed again on the next start
    Given the runtime in the distro was installed but does not run on that distro
    When the app prepares the WSL backend
    Then the user is told why the runtime could not run
    And the next start installs the runtime again

  @backlog @desktop @priority-low
  Scenario: Older runtimes in the distro are cleaned up but the previous one is kept
    Given the distro holds runtimes from several earlier versions of the app
    When the app prepares the WSL backend
    Then the runtime in use and the one before it are kept
    And older runtimes that no process uses are removed
    And a runtime that a running backend still uses is never removed

  @backlog @desktop @priority-low
  Scenario: Agents in the distro find the provider CLIs the user's login shell finds
    Given a provider CLI is installed in the distro through a version manager
    When the app starts the WSL backend
    Then the backend runs with the folders the user's login shell in the distro puts on its path
    And the provider CLI is found by name

  @backlog @desktop @priority-low
  Scenario: The WSL backend is reached at the distro's own address
    Given the WSL backend listens inside the distro
    When the app connects to it
    Then it connects at the distro's address rather than waiting for the machine's forwarding to the distro

  # Legacy: apps/desktop/src/backend/DesktopBackendConfiguration.ts (isLocalHostIpv4, getDistroIp)
  @backlog @desktop @priority-low
  Scenario Outline: A distro that shares the machine's network is reached on this machine
    Given the WSL backend listens inside a distro <network>
    When the app connects to it
    Then it connects at <address>

    Examples:
      | network                                             | address                    |
      | that shares the Windows machine's network addresses | this machine's own address |
      | whose address cannot be read                        | this machine's own address |
      | that has its own address                            | the distro's address       |

  # Legacy: apps/desktop/src/backend/DesktopBackendConfiguration.ts (WSL_FORWARDED_ENV_NAMES)
  @backlog @desktop @priority-low
  Scenario: Provider keys and telemetry headers set on Windows reach the WSL backend
    Given the Windows environment holds provider API keys and telemetry headers
    When the WSL backend starts
    Then the backend sees those values
    And values that are empty or not set are not passed on

  # Legacy: apps/desktop/src/backend/DesktopBackendConfiguration.ts (preflight distro match)
  @backlog @desktop @priority-low
  Scenario Outline: The chosen distro is matched by name however it is capitalized
    Given the user chose the distro "<chosen>"
    And Windows lists the distro as "<listed>"
    When the WSL backend starts
    Then the backend runs in the listed distro

    Examples:
      | chosen | listed |
      | ubuntu | Ubuntu |
      | UBUNTU | Ubuntu |

  # Legacy: apps/desktop/src/wsl/DesktopWslBackend.ts (port allocation)
  @backlog @desktop @priority-low
  Scenario: A WSL backend beside Windows that finds no free port is skipped
    Given the Windows backend and the WSL backend run side by side
    And no port is free for the WSL backend
    When the WSL backend starts
    Then the WSL backend is not started
    And the Windows backend keeps running

  # Upstream #22962: under WSL's default networking Windows reaches WSL through localhost, so a
  # port a Windows program already listens on gave a pairing link to the wrong server.
  @mc @priority-low
  Scenario: An MC in WSL with no port configured skips ports Windows already uses
    Given the MC runs inside WSL with no port configured
    And a Windows program already listens on the MC's default port
    When the MC starts
    Then it serves clients on a port that neither WSL nor Windows uses
    And its pairing link names that port

  # Legacy: apps/desktop/src/app/DesktopConnectionCatalogStore.ts, apps/desktop/src/settings/DesktopSavedEnvironments.ts
  # Uncertain: depends on how the Qt desktop stores secrets (see desktop/shell-host.feature, password store).
  @backlog @desktop @priority-low
  Scenario: Saved credentials are not read while the system cannot protect them
    Given the user saved a remote environment with a credential
    And the system's secret storage is unavailable
    When the app starts
    Then the saved environment is not connected with a credential the system could not unlock
    And the user is asked to pair it again

  @backlog-desktop @backlog-mobile @shared
  Scenario: The thread panel names the remote machine a thread runs on
    Given a thread's project lives on one remote machine
    When the user opens the thread details
    Then the panel shows that machine's name and icon

  @backlog @shared
  Scenario: One environment keeps several routes and uses the first that answers
    Given an environment saved with a LAN, a Tailscale and a Connect route, in order
    When the client connects
    Then it checks the direct routes in parallel and uses the first that answers as that environment
    And a route that is blocked is skipped, while an incompatible server stops the walk

  # Upstream #24716: after a reorder, adding one route and removing another left only one route listed.
  @backlog @desktop @mobile
  Scenario: A route added after the routes were reordered stays listed
    Given an environment's routes "A" and "B" were reordered to "B", "A" and saved
    When the user adds route "C" and removes route "A"
    Then the environment's routes list "B" and "C"
    And either can be removed

  @backlog @desktop
  Scenario: The desktop retries a transient failure when signing in to its own MC
    Given the MC answers the desktop's first sign-in with a temporary failure
    Then the desktop retries for up to 15 seconds
    And a rejected credential fails at once

  # Upstream #34745: when sshd listened only on the machine's Tailscale IPv4 address, the MC did
  # not advertise the Tailscale MagicDNS SSH name (or leaked mDNS names).
  @mc
  Scenario: An sshd listening only on the Tailscale IPv4 address advertises the Tailscale MagicDNS name
    Given sshd on the MC listens only on the machine's Tailscale IPv4 address
    When the MC advertises its SSH names
    Then it advertises the Tailscale MagicDNS name and omits mDNS names

  # Upstream #34944: saving keeps a connection catalog this build cannot read.
  @backlog @desktop @priority-high
  Scenario: Saving connections preserves an unreadable catalog
    Given this build cannot decode the existing connection catalog
    When the user saves a new connection
    Then the original catalog is backed up before replacement and the user can find a warning in the log

  # Upstream #34944: saving keeps a connection catalog this build cannot read.
  @backlog @desktop @priority-high
  Scenario: A failed catalog backup prevents replacement
    Given the desktop cannot decrypt the saved catalog or back it up
    When the user saves a connection
    Then the save fails and the original catalog remains intact

  # Upstream #35971: WSL distro validation rejected valid names starting or ending with a dot
  # or hyphen, hiding those distros from the picker.
  @backlog @desktop @priority-low
  Scenario Outline: WSL distro names starting or ending with a dot or hyphen are accepted while dot segments stay rejected
    Given Windows reports the WSL distro "<name>"
    When the app reads the available WSL distros
    Then "<name>" is <outcome>

    Examples:
      | name     | outcome  |
      | .ubuntu  | offered  |
      | -alpine  | offered  |
      | debian.  | offered  |
      | .        | rejected |
      | ..       | rejected |

  # Upstream #35589: a timed-out SSH command discarded the stdout and stderr printed before the timeout.
  # The MC runs git over SSH, and asks GitHub over it whether a key is taken.
  @mc
  Scenario: A timed-out SSH command preserves the output printed before the deadline
    Given the MC runs a command on a remote host over SSH that prints diagnostics and then hangs
    When the SSH command times out
    Then the reported error retains the stdout and stderr captured before the deadline

  # Upstream #23934: SSH startup ran sh -l even when the remote account used Bash or Zsh, breaking Bash/Zsh-specific login profiles.
  # The desktop starts an MC over SSH; an MC never does.
  @backlog @desktop
  Scenario: SSH startup loads remote profiles with the account's login shell
    Given a remote host account uses Bash or Zsh with a shell-specific login profile
    When HAL-C2 bootstraps an SSH connection to that host
    Then remote login profiles are loaded with the account's login shell before running the POSIX bootstrap

  # Upstream #35607: fixed the Node.js SSH launcher's incompatible-Node vs missing-Node diagnostic.
  # HAL-C2's MC is an Elixir/OTP release and does not launch a Node.js server over SSH.
  @dropped @mc
  Scenario: SSH startup checks remote Node.js engine version ranges
    Given a remote host has an incompatible Node.js version
    When HAL-C2 launches an MC over SSH
    Then the launcher reports the Node.js version range mismatch without saying Node.js is missing

  # Upstream #25734: starting a desktop-managed WSL backend relied on wslpath to read the runtime
  # archive from a Windows drive, failing in distros with [automount] enabled=false.
  @backlog @desktop
  Scenario: A WSL backend starts in a distro with Windows drive automount disabled
    Given a WSL distribution has "[automount] enabled=false" so Windows drives are not mounted inside WSL
    When the Windows desktop starts a WSL backend in that distribution
    Then the desktop streams the runtime archive into the distro and starts the backend without relying on wslpath

  # Upstream #35719: Windows desktop launched WSL backends with the inherited Windows working
  # directory instead of the distro user's Linux home directory.
  @backlog @desktop
  Scenario: A WSL backend starts in the distro user's Linux home directory
    Given the Windows desktop launches a managed WSL backend
    When the WSL backend starts
    Then its working directory is the distro user's Linux home directory rather than the inherited Windows folder

  # Upstream #39771: the home set in the distro's shell profile was ignored.
  @backlog @desktop
  Scenario: A WSL backend keeps its files where the distro's profile says
    Given the login shell of "Ubuntu" exports HAL_C2_HOME as "/home/ana/.config/hal"
    When the Windows desktop starts its backend in "Ubuntu"
    Then the backend's database and its downloaded runtime are under "/home/ana/.config/hal"
    But a HAL_C2_HOME that is not an absolute path is ignored

  # Upstream #22629: WSL environments showed inconsistent labels locally versus remotely, making
  # it hard to tell which Windows host a WSL backend belonged to.
  @mc @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: WSL environments include their Windows host name in their label on every client
    Given an MC runs inside a WSL distro on a Windows host
    When any local or remote client lists connected environments
    Then the WSL environment is labelled with both its Windows host name and WSL designation
