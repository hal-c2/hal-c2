# Sources:
#   https://github.com/hal-c2/hal-c2/issues/1411
#   https://github.com/hal-c2/hal-c2/issues/1417 (the MC's client certificate comes from a CA of its own)
#   https://github.com/hal-c2/hal-c2/issues/1418 (one gateway per HAL-C2 environment)
#   https://github.com/hal-c2/hal-c2/pull/1421 (Copilot review 5819948882: homes, probe cleanup, Docker)
#   https://github.com/hal-c2/hal-c2/pull/1421 (Copilot review 5820095093: a home by two spellings, the unit after a failed stop)
#   https://github.com/hal-c2/hal-c2/pull/1421 (Copilot review 5820437968: one lifecycle command at a time)
#   https://github.com/hal-c2/hal-c2/pull/1421 (Copilot review 5820535766: Docker Desktop's bridge, lingering)
#   https://github.com/hal-c2/hal-c2/pull/1421 (Copilot reviews of 2026-11-09: rootless Docker, cgroup limits, unit escaping, limits only, the database URL)
#   https://github.com/hal-c2/hal-c2/issues/1449 (rootless Docker's network namespace)
#   https://github.com/hal-c2/hal-c2/issues/4462 (the gateway's log grew without limit)
#   apps/server-ex/lib/hal_c2/open_shell.ex (where the gateway's files live, the owner label)
#   apps/server-ex/lib/hal_c2/open_shell/install.ex (install, update, rollback, drain, rotate, reuse, smoke, status, uninstall)
#   apps/server-ex/lib/hal_c2/open_shell/platform.ex (the support matrix: rootless runtimes that enforce cgroup v2 limits)
#   apps/server-ex/lib/hal_c2/open_shell/manifest.ex (the pinned release and its hashes)
#   apps/server-ex/lib/hal_c2/open_shell/config.ex (mTLS only, telemetry off, the pids limit)
#   apps/server-ex/lib/hal_c2/open_shell/service.ex (the gateway's systemd user unit and launchd agent)
#   apps/server-ex/lib/hal_c2/open_shell/client.ex (openshell.v1 over mTLS)
#   apps/server-ex/lib/hal_c2/open_shell/command.ex, apps/server-ex/lib/mix/tasks/hal_c2.openshell.ex
#   apps/server-ex/rel/overlays/bin/hal-c2-service (hal-c2-service openshell ...)
#   mise-tasks/openshell/_default (the dev run)
#   https://github.com/hal-c2/hal-c2/issues/1420 (Settings shows whether review sandboxes can run)
#   https://github.com/hal-c2/hal-c2/issues/1777 (Settings installs, checks, rotates and uninstalls OpenShell)
#   apps/server-ex/lib/hal_c2/open_shell/operations.ex (one operation at a time, its steps and outcome)
#   packages/contracts/src/rpc.ts (server.getOpenShellStatus, server.runOpenShellOperation),
#   packages/contracts/src/server.ts (ServerOpenShellStatus, OpenShellOperationState)
#   apps/server-ex/lib/hal_c2/open_shell/review.ex (ready?/0, machines/2: which machines of the cluster can open review sandboxes now)
#   The user's Mac with no container runtime, whose Settings said its code reviews run without a sandbox while they went to its cluster's Linux MC
#   apps/desktop-qt/src/native/SandboxSettingsController.cpp, packages/qml/HalC2/Bricks/SandboxSettings.qml
#   apps/tui/src/host/sections/sandboxes.ts
#   docs/user/openshell.md
#   docs/operations/openshell.md

Feature: The OpenShell gateway review sandboxes run in
  An MC installs NVIDIA OpenShell's gateway at a version HAL-C2 pinned, runs it as the
  user's own service on loopback, and talks to it only over mutual TLS with a client
  identity that is not an operator. It refuses machines it cannot run it safely on, puts
  the previous gateway back when an update fails its check, and touches only the
  sandboxes it labelled as its own. A gateway belongs to one HAL-C2 environment: the MC
  refuses one that holds another environment's sandboxes, and leaves those alone. Each
  HAL-C2 home on a machine runs a gateway of its own, under a service of its own.

  Background:
    Given a Linux machine with rootless Podman

  @mc
  Scenario: Installing runs the gateway as the user's own service
    When the user installs OpenShell
    Then the gateway runs as a service of the user's, on loopback
    And its keys are readable by the user alone, and the CA's key is gone
    And the gateway accepts only mutual TLS, with no operator identity
    And the gateway sends no telemetry

  @mc
  Scenario: The gateway trusts the MC's client certificate and not its own
    When the user installs OpenShell
    Then the MC's client certificate comes from a CA that is not the gateway's
    And the gateway is set to trust only that CA's certificates as clients
    And no CA's key is left

  @mc
  Scenario Outline: A machine OpenShell cannot run on safely is refused before anything is fetched
    Given a machine that <machine>
    When the user installs OpenShell
    Then the install is refused because "<problem>"
    And no gateway is installed

    Examples:
      | machine                                 | problem                    |
      | is an Intel Mac                         | intel-mac                  |
      | is Linux on riscv64                     | unsupported-arch           |
      | is Linux without Landlock               | landlock-missing           |
      | has no Podman                           | podman-missing             |
      | runs Podman as root                     | runtime-not-rootless       |
      | names the root Docker daemon's socket   | root-docker                |
      | names a rootless Docker daemon's socket | rootless-docker            |
      | runs Podman on cgroup v1                | cgroup-v1                  |
      | has not delegated the cpu controller    | cgroup-controllers-missing |
      | names Docker Desktop for Linux's socket | docker-desktop-linux       |
      | names a Docker socket that is not there | docker-socket-missing      |
      | is a Mac with Podman instead of Docker  | podman-on-mac              |

  @mc
  Scenario: A Docker socket that rootless Podman answers on is used as Podman
    Given a machine whose named Docker socket is answered by the user's rootless Podman
    When the user installs OpenShell
    Then the gateway drives Podman over that socket

  @mc
  Scenario: On a Mac, sandboxes reach the gateway through Docker Desktop
    Given a Mac with Docker Desktop
    When the user installs OpenShell
    Then Docker's supervisors reach the gateway over Docker Desktop's bridge
    And the gateway still listens on loopback only

  @mc
  Scenario: A home whose path has special characters runs its own gateway
    Given the MC's home is at a path with "%", "%20", "?", "$" and quotes in it
    When the user installs OpenShell
    Then the gateway's service runs the gateway from that path, as written
    And the gateway opens the database in that home
    And the gateway's service is this home's own

  # Started for the install's checks, set to start at login only once the gateway
  # runs, and undone by the uninstall: what installing changed and nothing else.
  @mc
  Scenario: Installing starts Podman's socket when Podman is installed but its socket is not running
    Given a machine whose Podman is installed with its socket stopped
    When the user installs OpenShell
    Then Podman's socket was started for the user, and set to start at login
    And the gateway runs as a service of the user's, on loopback
    When the user uninstalls OpenShell
    Then Podman's socket is stopped again, and no longer starts at login

  @mc
  Scenario: An install that fails stops the Podman socket it started
    Given a machine whose Podman is installed with its socket stopped
    And the gateway rejects its configuration
    When the user installs OpenShell
    Then the install is refused because the preflight failed
    And Podman's socket is stopped again, and was never set to start at login

  @mc
  Scenario: Installing starts no Podman socket where Podman is not installed
    Given a machine that has no Podman
    When the user installs OpenShell
    Then the install is refused because "podman-missing"
    And the service manager was asked nothing

  @mc
  Scenario: Installing lets the gateway keep running after the user logs out
    Given the user's services stop when they log out
    When the user installs OpenShell
    Then their services are set to keep running after logout, before the gateway's starts

  @mc
  Scenario: A gateway archive that is not the pinned one is refused
    When the user installs OpenShell from an archive whose hash is not the pinned one
    Then the install is refused because "hash-mismatch"
    And no gateway is installed

  @mc
  Scenario: An archive holding anything but the gateway is refused
    When the user installs OpenShell from an archive that also holds another file
    Then the install is refused because "bad-archive"
    And no gateway is installed

  @mc
  Scenario: A gateway whose configuration fails its preflight is not installed
    Given the gateway rejects its configuration
    When the user installs OpenShell
    Then the install is refused because the preflight failed
    And no gateway is installed

  @mc
  Scenario: An update whose new gateway fails its check puts the previous one back
    Given OpenShell 0.1.6 is installed and has a database
    When the user updates to OpenShell 0.1.7 and the new gateway fails its check
    Then the user is told the previous gateway is back in place
    And OpenShell 0.1.6 runs with its database, certificates and service as they were

  @mc
  Scenario: An update waits for this MC's sandboxes, and a drain removes only those
    Given an OpenShell gateway this MC runs, with a sandbox of this MC's and one of someone else's
    When the user updates OpenShell
    Then the update is refused because "sandboxes-running"
    When the user updates OpenShell with a drain
    Then the update succeeds
    And only the other sandbox remains

  @mc
  Scenario: An update whose gateway will not stop changes nothing
    Given OpenShell 0.1.6 is installed and has a database
    And the gateway's service will not stop
    When the user updates to OpenShell 0.1.7
    Then the install is refused because "gateway-stop-failed"
    And OpenShell 0.1.6 runs with its database, certificates and service as they were
    And its reaper runs

  @mc
  Scenario: An update whose reaper will not stop changes nothing
    Given OpenShell 0.1.6 is installed and has a database
    And the gateway's reaper will not stop
    When the user updates to OpenShell 0.1.7
    Then the install is refused because "gateway-stop-failed"
    And OpenShell 0.1.6 runs with its database, certificates and service as they were
    And its reaper runs

  @mc
  Scenario: An update whose reaper stops only partway keeps its reaper running
    Given OpenShell 0.1.6 is installed and has a database
    And the gateway's reap service will not stop
    When the user updates to OpenShell 0.1.7
    Then the install is refused because "gateway-stop-failed"
    And OpenShell 0.1.6 runs with its database, certificates and service as they were
    And its reaper runs

  @mc
  Scenario: An update whose backup cannot be written changes nothing
    Given OpenShell 0.1.6 is installed and has a database
    And the gateway's backup cannot be written
    When the user updates to OpenShell 0.1.7
    Then the install is refused because "backup-failed"
    And OpenShell 0.1.6 runs with its database, certificates and service as they were
    And the gateway's service is running again

  @mc
  Scenario Outline: One OpenShell command runs at a time on a home
    Given OpenShell 0.1.6 is installed and has a database
    When the user updates to OpenShell 0.1.7 and, while it switches gateways, runs "<command>"
    Then that command is refused because "busy"
    And status answered while the update ran
    And the update succeeds
    And the gateway's service is running again

    Examples:
      | command   |
      | install   |
      | rotate    |
      | reuse     |
      | uninstall |
      | check     |

  @mc
  Scenario: An update waits while this MC's sandboxes cannot be counted, unless forced
    Given an OpenShell gateway this MC runs that does not answer the MC, with a sandbox of this MC's and one of someone else's
    When the user updates OpenShell with a drain
    Then the update is refused because "sandboxes-unknown"
    When the user updates OpenShell with force
    Then the update succeeds

  @mc
  Scenario: The dev run's gateway is not changed while it runs
    Given a developer has staged the gateway with the dev run, and it is running
    When the user rotates the gateway's certificates
    Then the MC refuses because "gateway-running"
    And the gateway has its old certificates

  @mc
  Scenario: Rotating the certificates restarts the gateway on new ones
    Given OpenShell is installed
    When the user rotates the gateway's certificates
    Then the gateway has new certificates, and the CA's key is gone
    And the gateway's service restarted

  @mc
  Scenario: Rotating the certificates replaces the client certificate's CA too
    Given OpenShell is installed
    When the user rotates the gateway's certificates
    Then the MC's client certificate comes from a new CA of its own
    And no CA's key is left

  @mc
  Scenario: A rotation whose gateway fails its check keeps the old certificates
    Given OpenShell is installed
    When the user rotates the gateway's certificates and the gateway fails its check
    Then the user is told the previous certificates are back in place
    And the gateway has its old certificates

  @mc
  Scenario: The check after start keeps a sandbox from reaching the gateway or the runtime
    Given a gateway whose sandboxes can reach the container runtime's socket
    When the MC checks the gateway
    Then the check fails because "sandbox-not-isolated"
    And the probe sandbox is deleted

  @mc
  Scenario: A check whose probe sandbox cannot be deleted fails
    Given a gateway that does not delete the check's sandboxes
    When the MC checks the gateway
    Then the check fails because "probe-cleanup-failed"
    And the probe sandbox is left, labelled as the check's

  @mc
  Scenario: A probe sandbox an earlier check left is deleted before the next check
    Given a gateway with a probe sandbox an earlier check left
    When the MC checks the gateway
    Then the check passes
    And the probe sandbox is deleted

  @mc
  Scenario: The check after start refuses an operator identity
    Given a gateway that gives the MC an operator's identity
    When the MC checks the gateway
    Then the check fails because "operator-identity"

  @mc
  Scenario: A gateway the user runs is used once it passes the checks
    Given a gateway the user runs, with its CA and a client certificate
    When the user points the MC at it
    Then the MC uses that gateway without running one of its own
    When the user uninstalls OpenShell
    Then the MC forgets the gateway and leaves its sandboxes alone

  @mc
  Scenario: A sandbox the MC makes asks the gateway for limits only
    Given a gateway the user runs, with its CA and a client certificate
    And the user points the MC at it
    When the MC makes a sandbox with CPU and memory limits
    Then the gateway is asked for those limits and no requests

  @mc
  Scenario: A gateway that holds another HAL-C2 environment's sandboxes is refused
    Given a gateway the user runs, with another HAL-C2 environment's sandbox on it
    When the user points the MC at it
    Then the MC refuses because "shared-gateway"
    And no gateway is installed
    And the MC made no sandbox there and left the other environment's alone

  @mc
  Scenario: A refused gateway leaves the one the MC already uses
    Given a gateway the user runs, with its CA and a client certificate
    And the user points the MC at it
    And a second gateway with another HAL-C2 environment's sandbox on it
    When the user points the MC at the second gateway
    Then the MC refuses because "shared-gateway"
    And the MC still uses the first gateway

  @mc
  Scenario: A gateway that becomes shared later is reported and gets no new sandboxes
    Given a gateway the user runs, with its CA and a client certificate
    And the user points the MC at it
    When another HAL-C2 environment makes a sandbox on that gateway
    And the user asks for OpenShell's status
    Then the status says "gateway-shared"
    And the MC connects but makes no sandbox there, and leaves the other environment's alone

  @mc
  Scenario: A gateway without TLS is never used
    When the user points the MC at a plaintext gateway
    Then the MC refuses because "plaintext-refused"
    And no gateway is installed

  @mc
  Scenario: Status names what needs attention
    When the user asks for OpenShell's status
    Then the status says "not-installed"
    Given OpenShell is installed
    When the user asks for OpenShell's status
    Then the status says "gateway-unreachable"

  @mc
  Scenario: The dev run runs the gateway in the foreground, not as a service
    Given OpenShell is installed as a service
    When a developer starts the gateway with the dev run
    Then the gateway runs in the foreground without telemetry it inherited
    And no service of the gateway's is left

  @mc
  Scenario: Two HAL-C2 homes on one machine each run a gateway of their own
    Given OpenShell is installed
    And another HAL-C2 home on this machine has installed OpenShell
    When the other home updates its OpenShell and then uninstalls it
    Then the other home never asked the service manager about this home's service or its reaper
    And this home's gateway, service, reaper and certificates are as they were

  @mc
  Scenario: A reaper written for another home's directory reaps nothing
    Given OpenShell is installed
    When the reaper runs naming another home's OpenShell directory
    Then the reap is refused because "reaper-wrong-home"

  @mc
  Scenario: The gateway's log is kept to a limited size while the gateway runs
    Given OpenShell is installed
    And the gateway's log has grown past its size while the gateway writes to it
    When the reaper runs
    Then the log is back within its size, with its newest lines
    And what the gateway writes next is in the log
    And the service manager was asked nothing

  @mc
  Scenario: A service under this home's name that another home wrote is left alone
    Given OpenShell is installed
    And the service under this home's name runs another HAL-C2 home's gateway
    When the user installs OpenShell
    Then the install is refused because "unit-not-ours"
    And the service manager was asked nothing
    When the user asks for OpenShell's status
    Then the status says "service-not-ours"

  @mc
  Scenario Outline: A HAL-C2 home reached through a link runs one gateway
    Given OpenShell is installed
    When the MC reaches its home through a link to <link>
    Then the gateway's service is the one OpenShell was installed under
    When the user uninstalls OpenShell
    Then the service OpenShell was installed under is stopped and removed

    Examples:
      | link              |
      | its home          |
      | its home's parent |

  @mc
  Scenario: A home whose path changed leaves the service it was installed under alone
    Given OpenShell is installed
    And OpenShell was installed when this home was at another path, whose service is still there
    When the user installs OpenShell
    Then the install is refused because "home-moved"
    And the service manager was asked nothing
    When the user asks for OpenShell's status
    Then the status says "home-moved"

  @mc
  Scenario: Uninstalling removes the gateway and its files
    Given OpenShell is installed
    When the user uninstalls OpenShell
    Then no gateway is installed
    And the gateway's service is gone

  # https://github.com/hal-c2/hal-c2/issues/1420: server.getOpenShellStatus, read when Settings
  # shows the section; never pushed or polled.
  @mc @shared
  Scenario: Settings shows whether review sandboxes can run, and what to fix
    Given a machine that is an Intel Mac
    When the user opens the sandbox settings
    Then they read that OpenShell does not run on an Intel Mac
    And they read that code reviews that need a sandbox fail until a machine of the cluster can run them

  # A machine that cannot open review sandboxes hands the reviews that need one to a
  # machine of its cluster that can (agent-code-review.feature): Settings names those
  # connected now, asked when it opens.
  @mc
  Scenario: Settings names the machines of the cluster that take the reviews this machine cannot sandbox
    Given review sandboxes can run on this machine, "desk"
    And the user's machine "laptop" in the cluster is an Intel Mac
    When the user opens the sandbox settings on "laptop"
    Then they read that OpenShell does not run on an Intel Mac
    And they read that code reviews that need a sandbox go to "desk"

  @shared
  Scenario: Settings says which machines take the reviews that need a sandbox
    Given a machine that is an Intel Mac, in a cluster with "desk", which can run review sandboxes
    When the user opens the sandbox settings
    Then they read that code reviews that need a sandbox go to "desk"

  @mc @shared
  Scenario: Settings says how to install OpenShell where it can run
    When the user opens the sandbox settings
    Then they read that OpenShell is not installed, and how to install it

  @mc @shared
  Scenario: Settings says review sandboxes can run once the MC has a gateway
    Given a gateway the user runs, with its CA and a client certificate
    And the user points the MC at it
    When the user opens the sandbox settings
    Then they read that review sandboxes can run here

  @shared
  Scenario: Settings says when the MC could not answer, and can ask again
    Given the MC cannot say whether review sandboxes can run
    When the user opens the sandbox settings
    Then they read that the sandbox status could not be read
    When the MC can say again and the user refreshes the sandbox settings
    Then they read that OpenShell is not installed, and how to install it

  # https://github.com/hal-c2/hal-c2/issues/1777: server.runOpenShellOperation runs the CLI's own
  # commands; the openShell shape shows every device the steps and the outcome.
  @mc @shared
  Scenario: Settings installs OpenShell and shows each step
    When the user opens the sandbox settings
    And they press "Install" in the sandbox settings
    Then the sandbox settings show the install's steps
    And they read that OpenShell was installed
    And the sandbox settings offer to uninstall it

  @mc @shared
  Scenario: Settings asks before an uninstall stops this MC's reviews
    Given an OpenShell gateway this MC runs, with a sandbox of this MC's and one of someone else's
    When the user opens the sandbox settings
    And they press "Uninstall" in the sandbox settings
    Then they are asked whether to stop 1 review
    When they agree to stop it
    Then they read that OpenShell was removed, its review stopped first
    And the sandbox settings offer to install it

  # A yes names the reviews it was asked about; one that started since is not
  # stopped on that yes.
  @mc @shared
  Scenario: Settings asks again when another review started before the user agreed
    Given an OpenShell gateway this MC runs, with a sandbox of this MC's and one of someone else's
    When the user opens the sandbox settings
    And they press "Uninstall" in the sandbox settings
    Then they are asked whether to stop 1 review
    When another of this MC's reviews starts on the gateway
    And they agree to stop it
    Then they are asked again whether to stop 2 reviews, as the reviews changed
    And no review was stopped

  @mc @shared
  Scenario: Settings' actions are off on a device that cannot manage the MC's machine
    Given the user's device was paired without the right to manage the MC's machine
    When the user opens the sandbox settings
    Then the sandbox settings' actions are off, and say which access the device lacks

  # The outcome's message can name the gateway's address and paths on the MC's
  # machine: a device that cannot manage it reads only how the operation ended.
  @mc
  Scenario: A device that cannot manage the MC's machine sees how an operation ended, not its detail
    Given a device paired without the right to manage the MC's machine watches the sandbox settings
    When the user opens the sandbox settings
    And they press "Install" in the sandbox settings
    Then they read that OpenShell was installed
    And the watching device reads only that the install finished

  @mc
  Scenario: Settings runs one OpenShell operation at a time
    When the user presses "Install" in the sandbox settings and, while it runs, presses "Check"
    Then the check is refused because the install is running
    And the install succeeds

  @mc
  Scenario: An operation still running when Settings' operations restart is shown going on, and how it ends
    When the user presses "Install" in the sandbox settings and, while it runs, the MC's operations restart
    Then the sandbox settings show the install still running, under its number
    And the install succeeds

  @mc @shared
  Scenario: Settings says what to install on a machine without Podman or Docker
    Given a machine that has no Podman
    When the user opens the sandbox settings
    Then they read that Podman must be installed first, and that Install starts its socket
