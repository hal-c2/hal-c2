# Sources:
#   https://github.com/pingdotgg/t3code/pull/39184
#   https://github.com/pingdotgg/t3code/pull/39807
#   https://github.com/pingdotgg/t3code/pull/39802
#   https://github.com/pingdotgg/t3code/pull/29428
#   https://github.com/pingdotgg/t3code/pull/30616
#   https://github.com/pingdotgg/t3code/pull/35268
#   https://github.com/pingdotgg/t3code/pull/37150
#   https://github.com/pingdotgg/t3code/pull/38208
#   https://github.com/pingdotgg/t3code/pull/38184
#   https://github.com/pingdotgg/t3code/pull/35307
#   https://github.com/pingdotgg/t3code/pull/33199
#   https://github.com/pingdotgg/t3code/pull/37840
#   https://github.com/pingdotgg/t3code/pull/31396
#   https://github.com/pingdotgg/t3code/pull/37818
#   https://github.com/pingdotgg/t3code/pull/34742
#   https://github.com/pingdotgg/t3code/pull/35874
#   https://github.com/pingdotgg/t3code/pull/35771
#   https://github.com/pingdotgg/t3code/pull/35779
#   https://github.com/pingdotgg/t3code/pull/35775
#   https://github.com/pingdotgg/t3code/pull/26191
#   https://github.com/pingdotgg/t3code/pull/28297
#   https://github.com/pingdotgg/t3code/pull/36672
#   https://github.com/pingdotgg/t3code/pull/36351
#   https://github.com/pingdotgg/t3code/pull/32157
#   https://github.com/pingdotgg/t3code/pull/32140
#   https://github.com/pingdotgg/t3code/pull/35479
#   https://github.com/pingdotgg/t3code/pull/33273
#   https://github.com/pingdotgg/t3code/pull/29264
#   https://github.com/pingdotgg/t3code/pull/25187
#   https://github.com/pingdotgg/t3code/pull/30910
#   https://github.com/pingdotgg/t3code/pull/23437
#   https://github.com/pingdotgg/t3code/pull/25217
#   https://github.com/pingdotgg/t3code/pull/27101
#   https://github.com/pingdotgg/t3code/pull/24474
#   https://github.com/pingdotgg/t3code/pull/24588
#   https://github.com/pingdotgg/t3code/pull/19666
#   https://github.com/pingdotgg/t3code/pull/23647
#   https://github.com/pingdotgg/t3code/pull/20272
#   https://github.com/pingdotgg/t3code/pull/15630
#   https://github.com/pingdotgg/t3code/pull/20059
#   https://github.com/pingdotgg/t3code/pull/15753
#   https://github.com/pingdotgg/t3code/pull/18832
#   https://github.com/pingdotgg/t3code/pull/20445
#   https://github.com/pingdotgg/t3code/pull/17158
#   https://github.com/pingdotgg/t3code/pull/19372
#   https://github.com/pingdotgg/t3code/pull/19432
#   https://github.com/pingdotgg/t3code/pull/15468
#   https://github.com/pingdotgg/t3code/pull/25239
#   https://github.com/pingdotgg/t3code/pull/26160
#   docs/user/remote-access.md (Pair over a LAN or private network, Tailscale HTTPS, Hosted web app,
#     Desktop-managed SSH)
#   docs/internals/remote.md
#   packages/contracts/src/remoteAccess.ts (advertised endpoint kinds, reachability, hosted HTTPS compatibility)
#   apps/server-ex/lib/hal_c2/web.ex (listener on loopback by default)
#   apps/server-ex/lib/hal_c2/cluster/tailscale.ex (tailnet discovery for cluster members)
#   apps/web/src/components/settings/ConnectionsSettings.tsx (Network access, Tailscale HTTPS,
#     "Only this machine can connect. Restart with a non-loopback host for remote pairing.")
#   apps/web/src/components/settings/EnvironmentRow.tsx (SshConnectionTarget, SshConnectionProfile)
#   apps/desktop-qt/parity/features.backlog.test.ts (ssh-environments, network-access)
#   apps/web/src/components/desktop/SshPasswordPromptDialog.tsx (the password prompt)
#   apps/web/src/connection/platform.ts (SSH provisioning, secondary backends)
#   apps/tui/src/features.backlog.test.ts (environment-connections)
#   apps/server/src/cli/sshHelper.ts (the remote half of an SSH launch: reuse a live loopback server,
#     pick a free port from the last one used, wait until the server answers)
#   apps/desktop/src/main.ts (the SSH host runs the release the app is on, from a self-contained archive)
#   packages/ssh/src/tunnel.ts, command.ts (launch script: install, checksum, lock, reuse, log tail, stop;
#     password retries; target resolution; error redaction)
#   Shared domain: mc/platform/mc-startup.feature holds the MC's own listening address;
#   connections/cluster.feature holds MCs reaching each other over the tailnet;
#   connections/hal-c2-connect.feature holds the dropped HAL-C2 Connect relay;
#   settings/connections.feature holds the desktop network access, Tailscale HTTPS and add-over-SSH controls.
#   https://github.com/pingdotgg/t3code/pull/22123
#   https://github.com/pingdotgg/t3code/pull/23025
#   https://github.com/pingdotgg/t3code/pull/34192
#   https://github.com/pingdotgg/t3code/pull/26963
#   https://github.com/pingdotgg/t3code/pull/23785
#   https://github.com/pingdotgg/t3code/pull/34928
#   https://github.com/pingdotgg/t3code/pull/35018
#   https://github.com/pingdotgg/t3code/pull/35063
#   https://github.com/pingdotgg/t3code/pull/35389
#   https://github.com/pingdotgg/t3code/pull/35418
#   https://github.com/pingdotgg/t3code/pull/35538
#   https://github.com/pingdotgg/t3code/pull/35547
#   https://github.com/pingdotgg/t3code/pull/35545
#   https://github.com/pingdotgg/t3code/pull/35544
#   https://github.com/pingdotgg/t3code/pull/35556
#   https://github.com/pingdotgg/t3code/pull/35717
#   https://github.com/pingdotgg/t3code/pull/24570

Feature: How clients reach an environment
  An MC listens on loopback unless told otherwise. Clients reach it directly on a LAN or
  tailnet, over Tailscale HTTPS, through a desktop-managed SSH forward, or through another MC of
  theirs in the same cluster.

  Background:
    Given a running MC

  @mc
  Scenario: An MC reaches only its own machine by default
    When a client on another machine tries to connect
    Then the connection is refused

  @mc
  Scenario: A client on the same machine connects over loopback
    When a client on the MC's machine connects to the loopback address
    Then it reaches the MC

  @mc
  Scenario: An operator starts an MC that listens on its LAN address
    When an operator starts the MC with a LAN host
    Then clients on the LAN can pair with it

  @backlog @desktop
  Scenario: A loopback-only MC explains how to allow remote pairing
    Given network access is off
    When the user opens Connections settings
    Then the client says only this machine can connect

  @backlog @desktop
  Scenario Outline: Advertised addresses say who can reach them
    Given the MC advertises a <reachability> address
    When the user chooses an address for a pairing link
    Then the address is marked as reachable from <who>

    Examples:
      | reachability    | who                             |
      | loopback        | this machine only               |
      | lan             | the local network               |
      | private-network | the private network or tailnet  |
      | public          | anywhere                        |

  @backlog @desktop
  Scenario Outline: Advertised addresses say whether a hosted HTTPS client can use them
    Given the MC advertises an address whose hosted HTTPS compatibility is <compatibility>
    When the user chooses an address for a pairing link
    Then the client <advice>

    Examples:
      | compatibility          | advice                                                    |
      | compatible             | offers it for HTTPS clients                               |
      | mixed-content-blocked  | warns that an HTTPS client cannot reach a plain HTTP link |
      | requires-configuration | says the address needs HTTPS set up first                 |
      | unknown                | offers it without a promise                               |

  # Upstream #24474: after moving to another network, the LAN address and pairing links stayed on the old address.
  @mc
  Scenario: The advertised LAN address follows the machine to a new network
    Given network access is on
    And the MC's machine moves to another network and gets a new LAN address
    When the user creates a pairing link for the local network
    Then the link and the reachable address name the new LAN address
    And the MC is not restarted

  @backlog @desktop @priority-low
  Scenario: Turning off network access keeps Tailscale HTTPS working
    Given network access is on
    And the environment is also reachable through Tailscale HTTPS
    When the user turns network access off
    Then devices on the local network disconnect
    And Tailscale HTTPS keeps working

  @backlog @desktop @priority-low
  Scenario: Tailscale HTTPS without Tailscale explains itself
    Given Tailscale is not running on this machine
    When the user turns on Tailscale HTTPS
    Then the client says to start Tailscale to set up HTTPS through MagicDNS

  # Replaces the hosted HAL-C2 Connect relay: the rendezvous is a member the user runs.
  # Waits for a cluster protocol change: members connect to each other directly, and none
  # forwards for another.
  @backlog @blocked @mc
  Scenario: A machine behind NAT is reached through the user's MC with a public address
    Given the user runs an MC on a machine with a public address
    And another of the user's MCs is behind NAT with no address the user's devices can reach
    When the MC behind NAT joins the public MC's cluster
    Then the user's devices and other MCs reach the MC behind NAT through the public MC
    And no HAL-C2-hosted service carries the traffic

  @mc
  Scenario: An operator pairs over Tailscale HTTPS from the command line
    Given the MC's machine is on a tailnet
    When an operator asks for a Tailscale pairing link
    Then the MC is served at its tailnet HTTPS name
    And the printed link uses that name

  @mc
  Scenario: The Tailscale route survives a restart
    Given an operator created a Tailscale pairing link
    When the MC restarts
    Then the tailnet HTTPS name still reaches it

  @mc
  Scenario: A taken Tailscale port can be replaced
    Given the default tailnet HTTPS port is in use
    When an operator asks for a Tailscale pairing link on another port
    Then the link uses that port

  # An installed MC has no Mix: its operator runs the single file (hal-c2-service pair).
  @mc
  Scenario: A taken Tailscale port names the command an installed MC is paired with
    Given the default tailnet HTTPS port is in use
    And the MC was started from an installed release
    When an operator asks for a Tailscale pairing link on the taken port
    Then the refusal tells them to run "hal-c2-service pair"

  # `Pair.on_its_way/1` sees a starting MC by its home lock, which the MC takes early but not
  # first: between the service being asked to start and that lock, nothing on disk says an MC
  # is coming, so pairing gives up. Seeing it needs the OS service's own state
  # (systemd/launchd), not a file.
  @backlog @mc @priority-low
  Scenario: Pairing waits for an MC the service has been asked to start
    Given the OS service for an installed MC has been asked to start
    And that MC has not yet taken its home lock
    When an operator runs the pairing command for that home
    Then it waits for the service to bring the MC up rather than saying no server is running

  @backlog @desktop @priority-high
  Scenario: The first SSH launch installs the server on the host
    Given a host that has never run HAL-C2
    When the user adds it as an SSH environment
    Then the server is downloaded to the host's runtime folder before it starts

  # Upstream #39184: a home linked to a folder that does not exist yet, as on shared network homes, stopped the launch.
  @backlog @desktop
  Scenario: An SSH launch makes the folder that the host's HAL-C2 folder links to
    Given the HAL-C2 folder on the host is a symbolic link to a folder that does not exist yet
    When the user adds the host as an SSH environment
    Then the missing folder is made and the server is installed in it
    And the environment connects

  # Upstream #15630: discovery listed both a configured alias and its known-hosts address.
  @backlog @desktop
  Scenario: A configured SSH host is suggested by its alias only
    Given the SSH config names "build" with the address "10.0.0.5" and a user and port of its own
    And "10.0.0.5" is in the known hosts
    When the user looks for an SSH host to add
    Then "build" is suggested and "10.0.0.5" is not
    And searching for "10.0.0.5" finds "build"
  # Upstream #25187: an Include naming a directory stopped discovery with EISDIR.
  @backlog @desktop
  Scenario Outline: An SSH config include that names a directory is skipped
    Given the SSH config includes <include>, which matches a directory
    And an included file names "build" and the known hosts hold "10.0.0.7"
    When the user looks for an SSH host to add
    Then "build" and "10.0.0.7" are suggested

    Examples:
      | include              |
      | "config.d"           |
      | "config.d/*"         |

  # Upstream #30910: discovery read hidden files a wildcard Include matched, unlike OpenSSH,
  # and a stale ".backup.conf" showed the wrong host name.
  @backlog @desktop @priority-low
  Scenario Outline: An SSH config include reads hidden files only when it names them
    Given the SSH config includes <include>
    And "config.d/work.conf" names "work" and the hidden "config.d/.backup.conf" names "obsolete"
    When the user looks for an SSH host to add
    Then <suggested>

    Examples:
      | include                   | suggested                                  |
      | "config.d/*"              | "work" is suggested and "obsolete" is not  |
      | "config.d/.*"             | "obsolete" is suggested                    |
      | "config.d/.backup.conf"   | "obsolete" is suggested                    |

  # Upstream #26160: the add dialog reopened with the SSH choice still picked after an SSH add.
  @backlog @desktop @priority-low
  Scenario: Adding an environment starts afresh each time
    Given the user added an SSH environment, or closed the add dialog with SSH chosen
    When the user opens the add dialog again
    Then a pairing link is the chosen way to add, with every field empty

  # Legacy: apps/desktop/src/main.ts (resolveDesktopSshCliRunner: the release the app is on, no Node on the host)
  @backlog @desktop
  Scenario: An SSH host runs the same release as the desktop app
    Given the desktop app is version "1.4.0"
    And a host that has never run HAL-C2
    When the user adds it as an SSH environment
    Then the host runs version "1.4.0" of the server
    And the host needs neither Node nor a compiler for it

  # Upstream #35268: a host whose own install matched the app still had to run a downloaded one,
  # which cannot start on every Linux.
  @backlog @desktop @priority-low
  Scenario: An SSH host that already has the app's version runs its own install
    Given the desktop app is version "1.4.0" and "hal-c2" on the host's path is version "1.4.0"
    When the user adds the host as an SSH environment
    Then the host runs its own "hal-c2" and nothing is downloaded to it
    But a host whose "hal-c2" is another version runs the app's version from a download

  @backlog @desktop
  Scenario: After an app update an SSH host is launched on the new release
    Given an SSH environment whose host last ran version "1.3.0"
    And the desktop app is now version "1.4.0"
    When the app reconnects to the environment
    Then the host runs version "1.4.0" of the server

  # Upstream #29428: two desktop apps on different releases replaced each other's server on the host at every connect.
  @backlog @desktop @priority-high
  Scenario Outline: An SSH host's running server is replaced only by a newer app
    Given the host runs a server of version <running> that a desktop app launched, with an agent at work
    When a desktop app of version <app> connects to the host
    Then <result>

    Examples:
      | running | app   | result                                                       |
      | 1.4.0   | 1.3.0 | it uses the running server and the agent goes on working     |
      | 1.4.0   | 1.4.0 | it uses the running server and the agent goes on working     |
      | 1.3.0   | 1.4.0 | the server is replaced with version 1.4.0                    |

  @backlog @desktop @priority-high
  Scenario: An SSH launch reuses a server already running on the host
    Given the host already runs a HAL-C2 server for its own user on its loopback address
    When the user adds it as an SSH environment
    Then the desktop app connects to that server
    And no second server is started on the host

  # Upstream #23647: after an update, an older server reused on the host could not read the
  # pairing the desktop made, and the environment showed reconnecting for good.
  @backlog @desktop
  Scenario: An SSH host running an older server it cannot pair with says why
    Given the host already runs a HAL-C2 server older than the desktop app
    And that server cannot accept the pairing the desktop app makes
    When the user connects to the SSH environment
    Then the connection is blocked, naming both versions and asking to restart or update the host's server
    And it does not keep reconnecting

  @backlog @desktop
  Scenario: An SSH launch ignores a runtime record whose server has gone
    Given the host's runtime record names a server that is no longer running
    When the user adds it as an SSH environment
    Then a new server is started on the host

  @backlog @desktop @priority-low
  Scenario: An SSH launch keeps the port the host used last when it is free
    Given the host's server last ran on a port that is free
    When the user connects to the SSH environment
    Then the server starts on that port

  @backlog @desktop @priority-low
  Scenario: An SSH launch takes the next free port when the usual one is taken
    Given the port the host's server used last is taken by another program
    When the user connects to the SSH environment
    Then the server starts on the next free port after it

  # Upstream #19372: an SSH launch no longer picks a port another server answers on
  @backlog @desktop
  Scenario: An SSH launch skips a port another server already answers on
    Given another server on the host listens on every address on the port the launch would pick
    And the host lets a loopback test bind succeed on that port anyway
    When the user connects to the SSH environment
    Then the server starts on a port nothing answers on
    And the host shows no firewall prompt for the check

  @backlog @desktop @priority-low
  Scenario: An SSH launch fails when no port is free in the range it tries
    Given every port in the range the launch tries is taken
    When the user connects to the SSH environment
    Then the connection fails saying no port was available on the host

  @backlog @desktop
  Scenario: An SSH launch fails when the server never answers
    Given the server on the host starts but does not answer its health check in time
    When the user connects to the SSH environment
    Then the connection fails saying the server did not become ready

  # Upstream #39807: a server that was shutting down held every reconnect for a minute.
  @backlog @desktop
  Scenario: Connecting to an SSH host whose server is shutting down does not wait for it
    Given the server on the host has closed its port but has not exited yet
    When the user connects to the SSH environment
    Then a new server is started once the old one exits
    But when the old one has not exited within seconds, connecting fails naming the process that is still shutting down

  # Upstream #19666: retrying an interrupted SSH pairing started a second setup on a slow host.
  @backlog @desktop @priority-low
  Scenario: Retrying an interrupted SSH connection finishes the setup already under way
    Given the user's first connection to an SSH host was interrupted while the host was still setting up
    When the user connects to the SSH environment again
    Then the desktop app waits for that setup and pairs with it once
    And no second setup is started on the host

  @backlog @desktop @priority-high
  Scenario: An SSH host that asks for a password
    Given an SSH host that needs a password
    When the desktop app connects
    Then the user is asked for the password
    And the password is not kept after the connection

  @backlog @desktop @priority-low
  Scenario: The password prompt names the host and the user it is for
    Given an SSH host that needs a password for "olafur@build-box"
    When the desktop app connects
    Then the prompt names "olafur@build-box"
    And it says the password is used for this connection attempt only and is not saved

  # Upstream #23437: a key in an agent that will not sign while the Mac is locked, like
  # 1Password or Secretive, opened a password prompt on every background reconnect.
  @backlog @desktop
  Scenario: An SSH agent that cannot sign does not bring up a password prompt
    Given the key for "build-box" is held by an SSH agent that refuses to sign while the Mac is locked
    When the desktop app reconnects to "build-box" in the background
    Then no password prompt is shown
    And the connection fails with the agent's signing error

  # Upstream #20272: the SSH prompt asks for a password or verification code.
  @backlog @desktop
  Scenario: An SSH host that asks for a verification code gets one
    Given an SSH host that asks for a verification code after the password
    When the user connects to it
    Then the prompt asks for a password or verification code
    And the code the user enters is sent to the host

  # Upstream #30616: the port forward signed in anew, which a second sign-in factor always refused.
  @backlog @desktop
  Scenario: An SSH host with a second sign-in factor is reached over the user's open connection
    Given the user signed in to the SSH host "build-box" in a terminal with connection sharing on
    And a new sign-in to "build-box" would ask for a second factor
    When the desktop app connects to "build-box"
    Then it connects over the connection the user already has
    And disconnecting closes the app's forward and leaves the user's connection open
    But without an open connection the user is asked to sign in as before

  @backlog @desktop @priority-low
  Scenario: A password prompt that was not answered in time expires
    Given the password prompt for an SSH host is showing a countdown
    When the time runs out
    Then the prompt says it expired and cannot be answered
    And the user is told to try connecting again

  # Upstream #22123: every command after an answered password prompt left a new helper folder
  # in the system's temporary folder.
  @backlog @desktop @priority-low
  Scenario: Answering a password prompt leaves no new temporary folder per command
    Given the user answered the password prompt for "build"
    When the app launches, pairs with and reconnects to "build" several times
    Then the system's temporary folder gains at most one folder for the app's password helper

  # Upstream #23025: a command whose connection dropped silently held recovery for its whole
  # 15-minute limit.
  @backlog @desktop
  Scenario: An SSH command whose connection drops is noticed within a minute
    Given the app is installing or pairing with the server on "build" over SSH
    When the network to "build" goes silent without closing the connection
    Then the command fails as disconnected within about a minute
    And a healthy install may still take as long as it needs

  @backlog @desktop @priority-low
  Scenario: Cancelling the password prompt stops the connection without retrying
    Given an SSH host that needs a password
    When the user cancels the password prompt
    Then the connection stops
    And it is not retried until the user connects again

  @backlog @desktop @priority-low
  Scenario: Several hosts asking for a password are asked one at a time
    Given two SSH hosts that each need a password
    When the desktop app connects to both
    Then the user is asked for the first host's password
    And the second host's prompt follows once the first is answered or cancelled

  # Legacy: apps/desktop/src/ssh/DesktopSshPasswordPrompts.ts
  @backlog @desktop @priority-low
  Scenario: The password prompt comes to the front of a minimized window
    Given an SSH host that needs a password
    And the app's window is minimized
    When the desktop app connects
    Then the window is restored and brought forward
    And the user is asked for the password

  # Upstream #25239: a prompt that came while pairing, signing in or on any page outside the
  # main window's views was dropped.
  @backlog @desktop @priority-low
  Scenario: A password prompt that comes before the app is ready is still shown
    Given an SSH host that needs a password
    And the user is still pairing or signing in
    When the desktop app connects to that host
    Then the user is asked for the password once the app can show it

  @backlog @desktop @priority-low
  Scenario: Closing the window cancels a waiting password prompt
    Given the user is being asked for an SSH host's password
    When the user closes the app's window
    Then the connection fails saying the authentication was cancelled because the window closed

  @backlog @desktop @priority-low
  Scenario: A password cannot be asked for when there is no window
    Given an SSH host that needs a password
    And the app has no window open
    When the desktop app connects
    Then the connection fails saying no window is available for SSH authentication

  @backlog @desktop
  Scenario: An SSH environment is only offered on the desktop app
    When a client that is not the desktop app tries to add an SSH environment
    Then it is told that SSH environments are only available in the desktop app

  @backlog @desktop
  Scenario: An SSH host whose server cannot be described is not paired
    Given an SSH host whose server started but cannot describe itself
    When the desktop app connects
    Then the connection fails and can be retried
    And the one-time pairing credential is not consumed

  @backlog @desktop @priority-high
  Scenario: A saved SSH environment reconnects without pairing again
    Given a saved SSH environment
    When the desktop app restarts
    Then it reconnects over SSH without a new pairing link

  # Upstream #20445: one host session per desktop and SSH route, instead of a new one per connect.
  @backlog @desktop @priority-high
  Scenario: Reconnecting to an SSH environment reuses its session on the host
    Given a saved SSH environment the desktop app has connected to once
    When the desktop app reconnects or restarts
    Then it signs in with the session it saved for that route
    And the host has no new session for this desktop

  # Upstream #39802: one slow answer closed a working tunnel and launched the server again.
  @backlog @desktop
  Scenario: A slow server on an SSH host keeps its tunnel
    Given an SSH environment is connected and its server stops answering for 20 seconds
    When the desktop app reconnects
    Then it keeps the tunnel it has and does not launch the server again
    But a tunnel whose server is gone is replaced

  # Upstream #20445: a session that can no longer be used is replaced by pairing once.
  @backlog @desktop
  Scenario Outline: An SSH environment whose saved session cannot be used pairs once more
    Given a saved SSH environment whose session on the host <state>
    When the desktop app reconnects
    Then it pairs once and saves the new session
    And the next reconnect reuses that session

    Examples:
      | state                      |
      | was revoked                |
      | has expired                |
      | lacks a scope clients need |

  # Upstream #20445: a failed session check is retried and never pairs.
  @backlog @desktop
  Scenario: A failed check of a saved SSH session is retried without pairing
    Given a saved SSH environment whose host cannot answer the session check
    When the desktop app reconnects
    Then the connection attempt fails and is tried again
    And the desktop app does not pair

  # Upstream #20445: a saved SSH route that now reaches another environment is refused.
  @backlog @desktop @priority-high
  Scenario: A saved SSH route that reaches a different environment is refused
    Given a saved SSH environment whose host now runs a different environment
    When the desktop app reconnects
    Then the connection fails before pairing or sending the saved session

  # Upstream #37818: adding an SSH host without naming an environment could add a route to one already saved.
  @backlog @desktop
  Scenario: An SSH host that turns out to be a saved environment is not added behind the user's back
    Given the client has saved the environment "devbox" without an SSH route
    When the user adds an SSH host as a new environment and it answers as "devbox"
    Then the host is not added, and the user is told "devbox" is already saved
    And "devbox" keeps the routes it had
    But adding the same host as a route from "devbox" itself is accepted

  # Legacy: apps/desktop/src/ipc/methods/sshEnvironment.ts (DesktopSshEnvironmentRequestError)
  @backlog @desktop @priority-low
  Scenario Outline: A request to an SSH host's server that is refused says what the server answered
    Given a saved SSH environment whose server answers with <status>
    When the desktop app asks it to <operation>
    Then the failure names the operation and the status the server gave

    Examples:
      | status                      | operation          |
      | not authorized              | describe itself    |
      | forbidden                   | issue a credential |
      | an internal error           | describe itself    |

  @backlog @desktop
  Scenario: An SSH host that cannot run the server explains why
    Given an SSH host that is not Linux or an Apple Silicon Mac
    When the user adds it as an SSH environment
    Then the client says the host is not supported

  @backlog @desktop
  Scenario: Removing an SSH environment stops only a server the app launched
    Given an SSH environment whose server the desktop app launched
    When the user removes it
    Then that server stops

  @backlog @desktop
  Scenario: Removing an SSH environment leaves a server that was already running
    Given an SSH environment that reused a running server
    When the user removes it
    Then that server keeps running

  # Upstream #19432: reconnecting keeps the remote server and its agents running
  @backlog @desktop @priority-high
  Scenario: Reconnecting reuses the server the app launched
    Given an SSH environment whose server the desktop app launched
    And that server recorded itself in the host's runtime record
    When the laptop wakes from sleep and the app reconnects
    Then the app connects to the same server
    And the agents running on the host keep running

  # Upstream #19432: reconnecting keeps the remote server and its agents running
  @backlog @desktop
  Scenario: Reconnecting waits for a busy server instead of replacing it
    Given an SSH environment whose launched server is slow to answer but still running
    When the app reconnects
    Then it waits as long as it would for a cold start
    And if the server still does not answer the reconnect fails and can be retried
    And the server keeps running

  # Upstream #19432: reconnecting keeps the remote server and its agents running
  @backlog @desktop
  Scenario: Replacing a dead forward closes only the local tunnel
    Given an SSH environment whose local forward died while the network was down
    When the app reconnects
    Then a new forward is opened to the same server
    And the server on the host is not stopped

  # Upstream #18832: an SSH tunnel keeps working while ssh keeps printing diagnostics.
  # Waits for an SSH client: nothing in HAL-C2 connects over SSH yet, only the host's pairing
  # half exists. "The first SSH launch installs the server on the host" has to land first.
  @backlog @blocked @mc @priority-low
  Scenario: A talkative SSH connection keeps forwarding
    Given the user's SSH configuration makes ssh print verbose diagnostics
    When an SSH environment's tunnel is ready and ssh keeps printing
    Then the environment stays reachable through the tunnel

  # Upstream #19432: reconnecting keeps the remote server and its agents running
  @backlog @desktop @priority-high
  Scenario: A crashed launched server is replaced on reconnect
    Given an SSH environment whose launched server crashed and was not reaped
    When the app reconnects
    Then a new server is started on the host

  @backlog @desktop @priority-low
  Scenario: A failed SSH reconnect after an update can be retried
    Given an SSH environment fails to reconnect after an app update
    When the user retries the launch
    Then the environment reconnects

  # Legacy: packages/ssh/src/tunnel.ts (handleSshAuthFailure: promptCount >= 2)
  @backlog @desktop @priority-low
  Scenario: A wrong SSH password is asked for once more and then the connection fails
    Given an SSH host that needs a password
    When the user enters a wrong password
    Then the user is asked for the password again
    When the user enters a wrong password a second time
    Then the connection fails with the host's authentication error
    And the user is not asked a third time

  # Legacy: packages/ssh/src/tunnel.ts (the runner script: Checksum mismatch)
  @backlog @desktop
  Scenario: A server download that does not match its published checksum is not installed on the host
    Given a host that has never run HAL-C2
    And the download of the server on it does not match the checksum published for the release
    When the user adds it as an SSH environment
    Then the connection fails saying the checksum does not match
    And the host is left without that server install

  # Upstream #37150: a good download was refused when the host's home folder had a line break in its name.
  @backlog @desktop @priority-low
  Scenario: A good server download is accepted whatever the host's home folder is called
    Given a host that has never run HAL-C2 and whose home folder has a line break in its name
    When the user adds it as an SSH environment
    Then the download is checked against its published checksum and installed

  # Upstream #31396: the desktop never passed a release mirror on, so an SSH host behind a network that blocks GitHub could not be set up.
  @backlog @desktop @priority-low
  Scenario Outline: An SSH host downloads the server from the release mirror the user set
    Given the release mirror "https://mirror.example/hal-c2" is set <where>
    And a host that has never run HAL-C2 and cannot reach GitHub
    When the user adds it as an SSH environment
    Then the host downloads the server and its checksums from the mirror
    And the download is still checked against its checksum

    Examples:
      | where                                        |
      | in the environment the desktop app starts in |
      | in the user's login shell                    |

  # Legacy: packages/ssh/src/tunnel.ts (the runner script: executable does not run on this host)
  @backlog @desktop @priority-low
  Scenario: A downloaded server that cannot run on the host is not kept for later launches
    Given a host that has never run HAL-C2
    And the downloaded server cannot run on that host
    When the user adds it as an SSH environment
    Then the connection fails saying the server does not run on the host
    And the next connection downloads and checks it again

  # Legacy: packages/ssh/src/tunnel.ts (hal_c2_fetch: curl or wget)
  @backlog @desktop @priority-low
  Scenario: A host that can download neither with curl nor with wget says what it needs
    Given a host that has never run HAL-C2 and has neither curl nor wget
    When the user adds it as an SSH environment
    Then the connection fails saying the host needs curl or wget to download the server

  # Upstream #20059: two installs racing on a mkdir that wrongly succeeds no longer unpack the server twice.
  # Legacy: packages/ssh/src/tunnel.ts (REMOTE_RUNNER_SCRIPT install lock)
  @backlog @desktop @priority-low
  Scenario: Two launches onto one host install the server once
    Given a host that has never run HAL-C2
    And two environments reach that host as the same user
    When both are connected at once
    Then the server is downloaded and installed once
    And both launches use that install

  # Legacy: packages/ssh/src/tunnel.ts (REMOTE_LAUNCH_SCRIPT: tail -n 80 "$LOG_FILE")
  @backlog @desktop
  Scenario: A server that fails to start on the host shows the end of its log
    Given the server started on the host exits before it answers
    When the user connects to the SSH environment
    Then the connection fails with the last lines the server wrote
    And the failed start leaves nothing running or recorded on the host

  # Legacy: packages/ssh/src/tunnel.ts (REMOTE_LAUNCH_SCRIPT: wrote nothing)
  @backlog @desktop @priority-low
  Scenario: A server that fails to start without writing anything says so
    Given the server started on the host exits before writing any output
    When the user connects to the SSH environment
    Then the connection fails saying the server exited before producing any output

  # Legacy: packages/ssh/src/tunnel.ts (REMOTE_LAUNCH_SCRIPT: DEFAULT_RUNTIME_FILE, managed -> external)
  @backlog @desktop
  Scenario: A server the user starts on the host themselves replaces the one the app launched
    Given the app launched a server on the host for an SSH environment
    And the user then starts their own HAL-C2 server on that host
    When the user connects to the SSH environment
    Then the app's launched server stops
    And the environment connects to the user's own server
    And removing the environment leaves that server running

  # Legacy: packages/ssh/src/tunnel.ts (REMOTE_STOP_SCRIPT: did not stop within 2 seconds)
  @backlog @desktop @priority-low
  Scenario: A launched server that does not stop in time is reported and still owned
    Given an SSH environment whose server the desktop app launched
    And that server does not stop when asked
    When the user removes it
    Then the user is told the server did not stop within two seconds
    And the app still counts the server as its own for the next attempt

  # Legacy: packages/ssh/src/tunnel.ts (ensureTunnelEntry: existing.stale, withTargetLock)
  @backlog @desktop
  Scenario: A connection that went stale is rebuilt when the environment is used again
    Given a connected SSH environment whose forwarded connection no longer answers
    When the app connects to the environment again
    Then the old forwarded connection is closed
    And a new one is made to the same server

  # Legacy: packages/ssh/src/tunnel.ts (withTargetLock: reconnect cannot reuse a server while stop is pending)
  @backlog @desktop @priority-low
  Scenario: Reconnecting waits for a stop that is still in progress
    Given the user is removing an SSH environment whose server the app launched
    When the same host is connected again before the server has stopped
    Then the connection waits for the stop to finish
    And it does not reuse the server that is stopping

  # Legacy: packages/ssh/src/tunnel.ts (targetConnectionKey, remoteStateKey)
  @backlog @desktop @priority-low
  Scenario Outline: The same host as another user or on another port is a separate environment
    Given an SSH environment to "devbox" as "ada" on port 22
    When the user adds another SSH environment to "devbox" with <difference>
    Then it has its own server, tunnel and record on the host
    And removing one leaves the other running

    Examples:
      | difference         |
      | the user "grace"   |
      | the port 2222      |

  # Legacy: packages/ssh/src/command.ts (redactSshErrorOutput, MAX_SSH_ERROR_OUTPUT_LENGTH)
  @backlog @desktop @priority-low
  Scenario: An SSH failure never shows the credentials in the host's output
    Given the host's output on a failed launch includes a pairing token or a bearer token
    When the connection fails
    Then the failure message shows the output with those secrets hidden

  # Legacy: packages/ssh/src/command.ts (MAX_SSH_ERROR_OUTPUT_LENGTH = 4000)
  @backlog @desktop @priority-low
  Scenario: A very long SSH failure is cut short and says so
    Given the host's output on a failed launch is far longer than a dialog can show
    When the connection fails
    Then the failure message shows the beginning of that output
    And it says the rest was left out

  # Legacy: packages/ssh/src/command.ts (ConnectTimeout=10), tunnel.ts (SSH_READY_TIMEOUT_MS)
  @backlog @desktop @priority-low
  Scenario: A host that does not answer is given up on instead of waited on
    Given the SSH host does not answer at all
    When the user connects to the SSH environment
    Then the connection fails after a short wait rather than hanging
    And the user can try again

  # Legacy: packages/ssh/src/tunnel.ts (startSshTunnel: tunnel process exit surfaces ssh message)
  @backlog @desktop @priority-low
  Scenario: A tunnel that ssh closes at once shows ssh's own message
    Given the host accepts the launch but ssh refuses to forward the port
    When the user connects to the SSH environment
    Then the connection fails with the message ssh printed

  # Legacy: packages/ssh/src/command.ts (resolveSshTarget: ssh -G, falls back to the typed name)
  @backlog @desktop
  Scenario: A host name is resolved with the user's SSH config before connecting
    Given the user's SSH config maps "devbox" to a host name, a user and a port
    When the user adds an SSH environment to "devbox"
    Then the connection uses that host name, user and port
    And a user or port typed in the dialog wins over the config's

  # Legacy: packages/ssh/src/command.ts (resolveSshTarget fallback)
  @backlog @desktop @priority-low
  Scenario: A host name the SSH config cannot resolve is connected to as typed
    Given the user's SSH config does not name "build.example"
    When the user adds an SSH environment to "build.example"
    Then the connection goes to "build.example" as typed

  # The hosted app at app.hal-c2.example connects to an MC over HTTPS. HAL-C2 has no hosted web
  # client; QML clients connect over plain HTTP on a LAN or tailnet.
  @dropped @mc
  Scenario: A hosted HTTPS client connects only to HTTPS environments
    Given the environment offers only a plain HTTP address
    When the hosted app tries to connect
    Then the browser blocks the connection

  # Upstream #15468: clients learn an environment's LAN and tailnet addresses
  @mc @shared @backlog-desktop @backlog-mobile
  Scenario: A client learns an environment's other addresses once connected
    Given an MC bound to a LAN address and a tailnet address
    And a client paired over only one of them
    When the client's session is ready
    Then the MC reports the addresses it is bound to
    And the client saves the new ones as routes marked as found automatically, ranked by kind
    And a loopback-only MC reports none

  # Upstream #34742: an MC told to listen on its Tailscale IPv6 address reported no address at all.
  @mc @backlog @priority-low
  Scenario Outline: An MC told to listen on its Tailscale <family> address reports it as a tailnet route
    Given an MC told to listen only on its Tailscale <family> address "<address>"
    When a client asks the MC for its configuration
    Then the MC reports the one tailnet route "<route>"

    Examples:
      | family | address             | route                             |
      | IPv6   | fd7a:115c:a1e0::1   | http://[fd7a:115c:a1e0::1]:3780/  |
      | IPv4   | 100.101.245.32      | http://100.101.245.32:3780/       |

  # Upstream #15468: clients learn an environment's LAN and tailnet addresses
  @shared @backlog-desktop @backlog-mobile
  Scenario: A learned route follows the host's address
    Given a client holds a route it learned from the MC
    When the MC stops reporting that address and reports a new one
    Then the old learned route is dropped and the new one saved
    And a route the user paired is never rewritten
    And the live session is not replaced by the change, only by the better-route check

  # Upstream #24588: a dead LAN address held up every other route for the whole check. The
  # same change made upstream's background service listen on private networks by default; the
  # MC keeps listening on loopback unless told otherwise.
  @shared @backlog-desktop @backlog-mobile
  Scenario: A dead route does not hold up the others
    Given a client holds a learned LAN route that never answers and a tailnet route
    When the client checks its routes
    Then the tailnet route is tried after a head start of half a second, not after the LAN check gives up
    And a route that answered late is tried before routes that are still silent

  # Upstream #27101: the better-route check probed a dead route every minute, each probe waiting
  # out its timeout.
  @shared @backlog-desktop @backlog-mobile @priority-low
  Scenario: A route that keeps not answering is checked less and less often
    Given a client connected over its tailnet route holds a LAN route that never answers
    When the client keeps checking for a better route
    Then the LAN route is checked again after 2, 4, 8, 16 and then every 30 minutes
    And a route that answers is checked on the usual schedule again

  # Upstream #33199: a route whose sign-in had expired looked healthy while the client quietly used another.
  @backlog @shared @priority-high
  Scenario: A route whose host refused this device's sign-in says so
    Given an environment has a LAN route and a tailnet route, each paired on its own
    And the host no longer accepts this device's sign-in on the LAN route
    When the client connects
    Then it connects over the tailnet route
    And the LAN route is marked as refused, saying to pair that address again
    When the user pairs it again
    Then the mark is gone
    But a route that is only unreachable is not marked as refused

  # Upstream #27101
  @backlog @shared @priority-low
  Scenario: A network change checks a quiet route at once
    Given the client's LAN route has been silent long enough to be checked only every 30 minutes
    When the device's network changes or it wakes from a long sleep
    Then the LAN route is checked at once
    And the client moves to it if it answers

  # Upstream #20445: a credential paired over HTTPS, loopback or the tailnet is not copied to a
  # learned plain-HTTP address on the local network or the internet; tailnet addresses are still learned.
  @shared @backlog-desktop @backlog-mobile @priority-high
  Scenario Outline: A credential paired over a secure route is not lent to a plain HTTP address off the tailnet
    Given a client paired with the environment over <paired>
    When the client learns a plain HTTP address on <learned>
    Then the learned address <outcome>

    Examples:
      | paired                          | learned           | outcome                           |
      | HTTPS                           | the local network | is not saved with that credential |
      | loopback                        | the internet      | is not saved with that credential |
      | the tailnet                     | the local network | is not saved with that credential |
      | plain HTTP on the local network | the local network | is saved with that credential     |
      | HTTPS                           | the tailnet       | is saved with that credential     |

  # Upstream #15753: a Proton VPN address in 100.64/10 is no longer advertised as Tailscale in pairing links
  # Upstream #17158: Cloudflare and other VPN addresses no longer show as Tailscale
  @mc @priority-low
  Scenario Outline: An address in the shared 100.64/10 range is a tailnet address only on Tailscale's own interface
    Given the MC's machine has the address "100.96.0.1" on <interface>
    When the MC reports the addresses it is bound to
    Then "100.96.0.1" is reported as <kind>

    Examples:
      | interface                                | kind                    |
      | Tailscale's network interface            | a tailnet address       |
      | a Cloudflare WARP or other VPN interface | a local network address |

  # Upstream #25217: renamed or localized VirtualBox and VMware host-only adapters on Windows
  # slipped past the name filter and were advertised as LAN routes.
  @mc @priority-low
  Scenario: A Windows MC listening on every address does not advertise its virtual machine host adapters
    Given an MC on Windows listens on every address
    And the machine has a VirtualBox and a VMware host-only adapter under renamed connection names
    When the MC reports the addresses it can be reached on
    Then the host-only adapters' addresses are not advertised
    And its LAN and tailnet addresses still are
    And an MC bound explicitly to a host-only address still advertises it

  # Upstream #17158: Cloudflare and other VPN addresses no longer show as Tailscale
  @backlog @shared @priority-low
  Scenario Outline: A route is labelled Tailscale only with proof
    Given a client has a route to "<host>"
    And <proof>
    When the user looks at the environment's routes
    Then the route is labelled "<label>"

    Examples:
      | host                | proof                                                   | label     |
      | 100.101.102.103     | the MC reported that address as a tailnet address       | Tailscale |
      | devbox.tail1.ts.net | the host is a Tailscale name                            | Tailscale |
      | 100.96.0.1          | the MC reported that address as a local network address | VPN       |

  # Upstream #34192: the window was never told when a password request ended, so after sleep or
  # an unanswered background reconnect expired prompts stacked and only a restart cleared them.
  @backlog @desktop
  Scenario: A password prompt whose request ended leaves instead of stacking
    Given the desktop app asked for the password of "build" during a background reconnect
    When the request times out or is cancelled before the user answers
    Then its prompt closes
    And no expired prompt is left behind it for the user to dismiss
  # Upstream #26963: after a host restart the saved process id could name another process, so
  # every reconnect waited a minute and failed as "still running but not ready".
  @backlog @desktop
  Scenario: An SSH reconnect ignores a saved process that is no longer the server
    Given the host "build" restarted and its saved server process id now names another process
    When the user reconnects to the SSH environment "build"
    Then a new server is started on "build"
    And disconnecting leaves the other process running

  # Upstream #23785: an untrusted host key failed with only "Host key verification failed".
  @backlog @desktop
  Scenario: An SSH host whose key is not trusted says how to recover
    Given the SSH host "build" offers a key this machine does not trust
    When the user adds it as an SSH environment
    Then adding fails saying the host key could not be verified
    And the message says how to check and trust the host's key
  # Upstream #33273: an Include file name with a non-breaking space was split in two, and one
  # with a line separator dropped the whole line.
  @backlog @desktop @priority-low
  Scenario: An SSH config include whose file name has Unicode spaces is read
    Given the SSH config includes "team one.conf" written with a non-breaking space
    And that file names the host "build"
    When the user looks for an SSH host to add
    Then "build" is suggested

  # Upstream #38184: OpenSSH matches Host patterns byte by byte, so "svc?x" does not match "svcøx"; the
  # suggestion showed another address than ssh connects to.
  @backlog @desktop @priority-low
  Scenario: A suggested SSH host shows the address ssh itself would use
    Given the SSH config gives "svc?x" the address "wrong.example.com" and then "svcøx" the address "right.example.com"
    When the user looks for an SSH host to add
    Then "svcøx" is suggested with "right.example.com"

  # Upstream #38208: files a wildcard Include matched were read in another order than OpenSSH reads them,
  # and the first address wins.
  @backlog @desktop @priority-low
  Scenario: Wildcard SSH includes are read in the order ssh reads them
    Given the SSH config includes "config.d/*", and "Ｚ.conf" and "🚀.conf" there give "build" different addresses
    When the user looks for an SSH host to add
    Then "build" is suggested with the address in "Ｚ.conf", as "ssh -G build" answers

  # Upstream #37840: a "?" in an Include matched a whole character where OpenSSH matches one byte.
  @backlog @desktop @priority-low
  Scenario Outline: A question mark in an SSH config include matches what OpenSSH matches
    Given the SSH config includes "<include>"
    And the file "teamøone.conf" names the host "build"
    When the user looks for an SSH host to add
    Then "build" is <suggested>

    Examples:
      | include         | suggested     |
      | team?one.conf   | not suggested |
      | team??one.conf  | suggested     |
  # Upstream #29264: a slow or failing SSH runtime download was masked as a generic startup timeout.
  @backlog @shared
  Scenario: A slow SSH runtime download reports its download error instead of a startup timeout
    Given reconnecting to an SSH environment needs to download a newer MC runtime on the remote host
    When that download fails or stalls
    Then the user sees the runtime download error rather than a generic startup timeout
  # Upstream #34928: when downloading the remote runtime archive over SSH failed, curl/wget
  # stderr was discarded; the error now keeps the downloader output and names the version, URL
  # and manual install command.
  @backlog @desktop
  Scenario: A failed remote runtime download over SSH reports the cause and manual install command
    Given provisioning an SSH environment fails while downloading the remote runtime archive
    When the download command exits with an error
    Then the error keeps the downloader's stderr output and names the target version, download URL and manual install command

  # Upstream #35018: installing a desktop update relaunched without closing active SSH tunnel
  # child processes, leaving orphaned ssh port-forward processes behind.
  @backlog @desktop
  Scenario: Installing a desktop update closes active SSH tunnels before relaunching
    Given the desktop app has active SSH port forwards open to remote environments
    When the user installs a desktop update and the app quits to relaunch
    Then all active SSH tunnel processes are closed before relaunch so no orphaned ssh processes remain

  # Upstream #35063: saving an SSH environment from an ~/.ssh/config alias stored the resolved
  # port as explicit, so later Port edits in ~/.ssh/config were ignored on reconnect.
  @backlog @desktop
  Scenario: An SSH environment from an SSH config alias follows later Port edits unless pinned
    Given the user saves an SSH environment from an SSH config alias without entering an explicit port
    When the user later changes the Port for that alias in their SSH config and reconnects
    Then the desktop connects using the updated port from the SSH config
    But if the user entered an explicit port, reconnect keeps using that explicit port
  # Upstream #35389: SSH setup on a remote host with GNU tar and no gzip failed with a raw tar
  # child error instead of telling the user to install gzip, while BusyBox tar hosts still work.
  @backlog @desktop
  Scenario: SSH setup on a host without gzip explains that gzip is missing
    Given an SSH host has GNU tar but no gzip executable
    When the user adds that host as an SSH environment and unpacking the release archive fails
    Then the error tells the user the remote host needs gzip to unpack the archive and to install gzip and try again
    And a host whose tar unpacks gzip internally without a separate gzip binary still succeeds

  # Upstream #35307: a host without tar downloaded the whole release before failing to unpack it.
  @backlog @desktop @priority-low
  Scenario: SSH setup on a host without tar fails before downloading anything
    Given an SSH host has no tar and no HAL-C2 server installed
    When the user adds that host as an SSH environment
    Then adding fails saying the remote host needs tar
    And the release was not downloaded to the host

  # Upstream #35418: SSH tunnel readiness probes timed out at 1 second per probe, so links with
  # around a second of round-trip latency could never connect inside the 20-second budget.
  @backlog @desktop
  Scenario: An SSH environment connects over a high-latency link
    Given an SSH host is reachable over a link with roughly one second of round-trip time
    When the user connects to that SSH environment
    Then each tunnel readiness probe allows up to five seconds inside the overall connection budget
    And the SSH environment connects instead of timing out every probe at one second

  # Upstream #35538: Tailscale Serve setup trusted `tailscale serve --bg`'s exit code even when
  # the tailnet lacked the HTTPS capability, falsely logging success with nothing served.
  @mc
  Scenario: Tailscale Serve setup fails explicitly when the tailnet has not enabled HTTPS
    Given the tailnet reports HTTPS certificates are disabled in Tailscale status
    When the MC attempts to configure Tailscale Serve
    Then setup fails with an error explaining that HTTPS certificates must be enabled on the tailnet
    And it does not invoke "tailscale serve --bg" or report Serve as configured

  # Upstream #35547: `pair --tailscale` only checked the Serve port by fetching MagicDNS, so a
  # DNS or connection error let it overwrite another live app's Tailscale Serve route.
  @mc
  Scenario: Tailscale pairing refuses to replace another live app's Serve route
    Given another live local app already holds the Tailscale Serve root on the target HTTPS port
    And the host's MagicDNS name cannot be reached or resolved from the machine
    When an operator asks for a Tailscale pairing link on that port
    Then pairing reads Tailscale Serve status and refuses without overwriting the existing route
    And the error suggests picking another Serve port

  # Upstream #35545: when Tailscale Serve refused a non-loopback bind address (such as on macOS
  # where Serve rejects non-default-route destinations), callers showed only a generic error.
  @mc
  Scenario: A bind address refused by Tailscale Serve tells the user to bind 127.0.0.1 or 0.0.0.0
    Given the MC is bound to a specific non-loopback address that Tailscale Serve refuses to proxy
    When Tailscale Serve is configured at startup or through Tailscale pairing
    Then the warning or error names the refused bind address and advises binding "127.0.0.1" or "0.0.0.0"

  # Upstream #35544: probing the Tailscale HTTPS endpoint accepted any valid environment
  # descriptor, so a Serve route pointing at a different MC made this desktop advertise HTTPS
  # as available and create pairing links to the wrong server.
  @desktop @mc @backlog-desktop
  Scenario: Tailscale HTTPS counts as available only when Serve reaches this MC
    Given Tailscale Serve on port 8443 proxies to a different MC's environment
    When this desktop or MC checks whether its Tailscale HTTPS endpoint is available
    Then it compares the served descriptor's environment ID against its own environment ID
    And reports Tailscale HTTPS unavailable and omits the foreign URL from pairing links

  # Upstream #35556: SSH host suggestions collapsed known_hosts entries that differed only by
  # port (and dropped explicit ports in favor of port 22), and IPv6 host:port keys could collide.
  @backlog @desktop
  Scenario: SSH host suggestions from known_hosts preserve distinct ports including IPv6
    Given known_hosts contains "[100.64.0.1]:2222", "[100.64.0.1]:2223" and "[fd7a:115c:a1e0::1]:2222"
    When the user opens SSH host suggestions in Add environment
    Then all three host-and-port suggestions appear separately without collapsing or colliding with bare IPv6 addresses
    And choosing "[100.64.0.1]:2222" connects using port 2222 rather than defaulting to port 22

  # Upstream #26191: an SSH reconnect during a desktop update no longer locks the updated app out of its T3 home.
  @mc @desktop @backlog-desktop @priority-high
  Scenario: SSH reconnect waits out a desktop update
    Given a remote desktop has stopped its MC to install an update
    When the SSH client reconnects during the restart
    Then it joins the updated MC without claiming its home for a second server

  # Upstream #35775: timed-out SSH commands no longer leave a proxy helper running.
  # Waits for an SSH client: nothing in HAL-C2 connects over SSH yet, only the host's pairing
  # half exists. "The first SSH launch installs the server on the host" has to land first.
  @backlog @blocked @mc @desktop @priority-low
  Scenario: A timed-out SSH command leaves no proxy running
    Given a proxy helper ignores the request to terminate
    When the SSH command times out
    Then the helper is forcibly stopped after one second

  # Upstream #35779: an alias no longer hides known_hosts entries on other ports.
  @backlog @desktop @priority-low
  Scenario: SSH aliases hide only matching ports
    Given an alias names a host on port 22 and known_hosts lists it on port 2222 too
    When the user looks for SSH hosts
    Then the alias and the address on port 2222 are both available

  # Upstream #35771: host discovery follows Include globs in directory components.
  @backlog @desktop @priority-low
  Scenario: SSH discovery follows wildcard directories
    Given the SSH configuration includes "teams/*/hosts.conf"
    When the user looks for SSH hosts
    Then aliases from each matching file are suggested

  # Upstream #35874: a slow reconnect no longer replaces a healthy port forward.
  @backlog @desktop
  Scenario: A slow healthy SSH forward survives reconnect
    Given an existing SSH forward takes three seconds to answer
    When the desktop reconnects
    Then it keeps the existing forward

  # Upstream #36672: wait for a boot service's server instead of starting a second one.
  @mc @desktop @backlog-desktop @priority-high
  Scenario: SSH waits for a service that is still starting
    Given the remote boot service is starting the MC but it cannot accept connections yet
    When the user connects over SSH
    Then the desktop waits for that MC without launching another

  # Upstream #28297: SSH port field no longer turns 22.5 into port 22.
  @backlog @desktop @priority-high
  Scenario: An SSH port must be a complete decimal number
    When the user adds an SSH environment with port "22.5"
    Then the user sees an invalid port error and no connection is attempted

  # Upstream #36351: a renamed SSH connection still manages the server it started.
  @backlog @desktop
  Scenario: A renamed SSH connection still manages the server it started
    Given the desktop launched the remote MC through an SSH alias
    When the user renames the alias and reconnects to the same host
    Then the desktop still recognizes the running MC as its own to update or stop

  # Upstream #32140: NixOS container and systemd-nspawn veths are no longer advertised as LAN routes.
  @mc @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Container interfaces stay out of automatic LAN routes
    Given a Linux host has a LAN bridge and systemd container interfaces named "ve-app", "vb-app" and "vz-app"
    When the MC advertises its LAN addresses
    Then the bridge address appears and the container addresses are absent

  # Upstream #32157: Add Environment drops the old tab's error when switching mode.
  @backlog @desktop
  Scenario: Changing connection methods clears the previous error
    Given adding an environment over SSH failed validation
    When the user switches to entering a remote link
    Then the SSH error disappears

  # Upstream #35479: include hosts from wildcard filenames with line separators.
  @backlog @mc @shared @priority-low
  Scenario: SSH wildcard includes match filenames containing line separators
    Given the SSH config includes "config.d/*"
    And two files there have a Unicode line separator and a paragraph separator respectively in their names
    When the user looks for SSH hosts
    Then the hosts from both files are offered

  # Upstream #35717: a failed managed SSH launch tailed stale lines left in server.log from an
  # earlier run, reporting misleading errors from a previous launch.
  @backlog @desktop
  Scenario: A failed SSH launch reports only output from that launch
    Given an SSH host has an older server.log left behind from a previous failed launch
    When a new managed SSH launch starts and fails
    Then the previous server.log is removed before launching so the failure reports only output from the current attempt

  # Upstream #24570: SSH config aliases with RemoteCommand or RequestTTY intercepted HAL-C2's
  # remote scripts and broke piped commands.
  @backlog @desktop
  Scenario: Managed SSH connections ignore alias RemoteCommand and RequestTTY directives
    Given the user's SSH config defines RemoteCommand and RequestTTY on an alias "build"
    When HAL-C2 connects to "build" to install, launch or tunnel the MC
    Then the managed SSH invocations override RemoteCommand and RequestTTY so HAL-C2's commands and piped scripts succeed
