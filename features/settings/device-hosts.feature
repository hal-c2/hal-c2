# Sources:
#   https://github.com/pingdotgg/t3code/pull/39328
#   https://github.com/pingdotgg/t3code/pull/35928
#   https://github.com/pingdotgg/t3code/pull/35774
#   https://github.com/pingdotgg/t3code/pull/31695
#   https://github.com/pingdotgg/t3code/pull/36951
#   https://github.com/pingdotgg/t3code/pull/29466
#   https://github.com/pingdotgg/t3code/pull/29490
#   https://github.com/pingdotgg/t3code/pull/26706
#   https://github.com/pingdotgg/t3code/pull/25259
#   https://github.com/pingdotgg/t3code/pull/17440
#   https://github.com/pingdotgg/t3code/pull/21842
#   https://github.com/pingdotgg/t3code/pull/21843
#   https://github.com/pingdotgg/t3code/pull/21844
#   https://github.com/pingdotgg/t3code/pull/21846
#   https://github.com/pingdotgg/t3code/pull/29912
#   https://github.com/pingdotgg/t3code/pull/31652
#   https://github.com/pingdotgg/t3code/pull/30941
#   https://github.com/pingdotgg/t3code/pull/27763
#   https://github.com/pingdotgg/t3code/pull/30159
#   https://github.com/pingdotgg/t3code/pull/33554
#   https://github.com/pingdotgg/t3code/pull/33325
#   https://github.com/pingdotgg/t3code/pull/32587
#   apps/web/src/components/settings/DeviceHostsSettings.tsx
#   apps/web/src/components/settings/DeviceHostEditor.tsx
#   apps/web/src/components/settings/deviceHostsSettings.logic.ts (updateDeviceHosts)
#   apps/web/src/components/settings/deviceHostConnectionChecks.ts
#   apps/web/src/components/settings/useHostConnectionChecks.ts
#   docs/user/devices.md (SSH device hosts)
#   apps/server-ex/lib/hal_c2/devices.ex (device.testHost, ssh hosts reported unavailable)
#   apps/server-ex/lib/hal_c2/rpc.ex (device.testHost, device.list retryHostId)
#   apps/server-ex/lib/hal_c2/devices/host_tokens.ex (EAS and Simlock hosts and their tokens)
#   apps/server-ex/lib/hal_c2/devices/expo.ex (device.easAccount)
#   apps/server-ex/lib/hal_c2/devices/simlock.ex (Simlock pools, device.simlockIdentity)
#   apps/server/src/device/SshDeviceHost.ts, sshDeviceScript.ts, localSshDeviceHost.ts, DeviceHost.ts,
#     and their tests, DeviceMultiHost.test.ts (the SSH transport, remote helper lifecycle, skipping a host
#     that is this machine, several hosts side by side; all dropped with SSH hosts, a remote machine is
#     an MC of the cluster)
#   https://github.com/pingdotgg/t3code/pull/27564
#   https://github.com/pingdotgg/t3code/pull/35991
#   https://github.com/pingdotgg/t3code/pull/24566 (dropped)

@plugin-devices
Feature: Device hosts
  Simulators and emulators on another machine used to be reached over SSH from an environment.
  On hal-c2 every machine is its own MC: a remote machine joins the cluster and its devices
  appear under its own environment, so SSH device hosts are dropped and the MC says so.

  Background:
    Given the user has opened the Integrations settings for the environment "Laptop"

  Rule: The MC explains that SSH device hosts moved to cluster MCs

    @mc
    Scenario: Testing an SSH device host tells the user to add that machine as an MC
      Given a device host "Mac mini" with the SSH target "mac-mini"
      When the MC tests the connection to "Mac mini"
      Then "Mac mini" is reported unavailable
      And the reason says to run HAL-C2 on "mac-mini" and add it to this cluster as an MC

    @mc
    Scenario: A configured SSH device host is listed as unavailable
      Given the settings list a device host "Mac mini"
      When the MC lists devices
      Then "Mac mini" is listed as unavailable with the same reason

    @mc
    Scenario: Retrying an SSH device host keeps it unavailable
      Given "Mac mini" is listed as unavailable
      When the user retries "Mac mini"
      Then "Mac mini" is still unavailable

    # Upstream #29912: a failed host check shows the server's message, not an error class and stack.
    @backlog @desktop @mobile @priority-low
    Scenario: A failed device host test shows the MC's reason without a stack trace
      Given a device host "Mac mini" with the SSH target "mac-mini"
      When the user tests the connection to "Mac mini" and it fails
      Then the error shown for "Mac mini" is the reason the MC gave
      And it names no error type and shows no stack trace

  Rule: Managing SSH device hosts from settings

    # Upstream #35928: interrupted SSH device bootstrap no longer leaks its forward.
    # Dropped because clustered MCs host devices without SSH tunnels.
    @dropped @mc
    Scenario: Interrupted SSH device setup releases its tunnel
      When an SSH device connection is interrupted as it becomes ready
      Then the tunnel closes and a retry opens a new connection

    # Upstream #35774: IPv4-mapped loopback SSH device targets count as this machine.
    # Dropped because SSH device hosts have moved to clustered MCs.
    @dropped @mc
    Scenario: Mapped loopback device targets count as local
      When an SSH device target resolves to "::ffff:127.0.0.1"
      Then it is treated as this machine

    @dropped @desktop
    Scenario: Adding a device host saves it on every selected environment
      When the user adds a device host named "Mac mini" with the SSH target "ada@mac-mini"
      Then "Mac mini" is listed as a device host on each selected environment

    @dropped @desktop
    Scenario: A device host needs a name and an SSH target
      When the user adds a device host without an SSH target
      Then the host cannot be saved

    @dropped @desktop
    Scenario: Editing a device host keeps its identity
      Given "Mac mini" is a device host
      When the user changes its port to 2222
      Then "Mac mini" uses port 2222
      And no second host is added

    @dropped @desktop
    Scenario: Removing a device host closes its device sessions
      Given "Mac mini" is a device host with an open simulator
      When the user removes "Mac mini"
      Then "Mac mini" is no longer listed
      And its device sessions are closed

    @dropped @desktop
    Scenario: An edit that matches several hosts asks the user to pick an environment
      Given two environments list different hosts with the same SSH destination
      When the user edits that destination across all environments
      Then the user is told several hosts match and to select the environment to edit

    @dropped @desktop
    Scenario Outline: Testing a device host reports a result per environment
      Given the environment "<environment>" <state>
      When the user tests the connection to "Mac mini"
      Then the result for "<environment>" is "<result>"

      Examples:
        | environment | state                                   | result                        |
        | Laptop      | reaches the host with Xcode installed   | iOS available                 |
        | Build box   | is the same machine as the host         | already available locally     |
        | Old box     | is disconnected                         | Environment disconnected      |

    @dropped @desktop
    Scenario: A host that some environments cannot reach is reported
      Given "Build box" cannot reach "Mac mini"
      When the user tests the connection to "Mac mini"
      Then the user is told 1 of 2 environments failed and could not connect from "Build box"

    @dropped @desktop
    Scenario: Saving on some environments but not all is reported
      Given saving on "Build box" fails
      When the user adds a device host
      Then the user is told the device hosts were not saved on all environments

    # Upstream #17440: SSH device-host tunnels keep their own connection under ControlMaster.
    # SSH device hosts are dropped; a remote machine's devices come from its own MC.
    @dropped @mc
    Scenario: An SSH device host's tunnel does not share the user's SSH connection
      Given the user's SSH configuration shares connections to "mac-mini"
      When the MC opens a tunnel to the device host "mac-mini"
      Then the tunnel uses a connection of its own
      And closing it leaves no forwards behind

    # Upstream #30941: a Windows machine signed in over SSH and then refused the device host's
    # setup behind a generic error; it now says Windows cannot host devices over SSH and to run
    # the app there instead. SSH device hosts are dropped; a Windows machine joins as its own MC.
    @dropped @mc
    Scenario: Testing a Windows SSH device host explains that Windows cannot host devices over SSH
      Given the device host "Gaming PC" signs in over SSH and runs Windows
      When the user tests its connection
      Then the user is told Windows cannot host devices over SSH and to run HAL-C2 on it instead

    # Upstream #30159: one slow health check on a loaded host tore down the SSH forward devices
    # were using; it now takes three in a row. SSH device hosts are dropped; a remote machine's
    # devices come from its own MC.
    @dropped @mc
    Scenario: An SSH device host reconnects only after three missed health checks
      Given the MC forwards the device host "mac-mini" over SSH
      When one health check of "mac-mini" times out and the next answers
      Then the forward is kept
      And it is reconnected only after three health checks in a row are missed

    # Upstream #33554: an SSH device host's tunnel was used before it was ready.
    # Dropped: SSH device hosts are dropped; a remote machine's devices come from its own MC.
    @dropped @mc
    Scenario: An SSH device host's tunnel is used only once it is ready
      Given the MC opens a tunnel to the device host "mac-mini"
      When a device is opened before the tunnel answers
      Then the device waits for the tunnel instead of failing

    # Upstream #33325: an Intel Mac device host got the wrong helper archive.
    # Dropped: SSH device hosts are dropped; a remote machine's devices come from its own MC.
    @dropped @mc
    Scenario: An Intel Mac device host gets a helper built for it
      Given the device host "old-mac" is an Intel Mac
      When the MC sets the host up
      Then it installs the helper built for Intel Macs

    # Upstream #31695: SSH device host probe failures say what ssh refused.
    # HAL-C2 uses cluster MCs in place of SSH device hosts.
    @dropped @mc @desktop
    Scenario: An SSH device test reports the SSH diagnostic
      Given SSH refuses a device host because host key verification failed
      When the user tests the connection
      Then the failure names the host key problem

    # Upstream #32587: two launches on one SSH device host at once broke each other.
    # Dropped: SSH device hosts are dropped; a remote machine's devices come from its own MC.
    @dropped @mc
    Scenario: Two devices launched at once on one SSH device host both start
      Given the device host "mac-mini" is set up
      When two threads launch a device on it at the same moment
      Then both devices start

    # Upstream #24566: SSH device host probes reported hosts with only adb as Android-capable
    # instead of requiring a complete Android SDK matching the host's shared setup.
    # Dropped: SSH device hosts are dropped; a remote machine's devices come from its own MC.
    @dropped @mc
    Scenario: An SSH device host is reported Android-capable only with a complete Android SDK
      Given an SSH device host has adb installed without a complete Android SDK
      When the MC probes the SSH device host
      Then the host is not reported as Android-capable

  # Upstream #21846: an EAS Simulator host runs iOS simulators in Expo's cloud for one
  # environment, which holds the Expo credential and starts the sessions. Sessions bill the
  # Expo account until they stop, so every session is bounded. Not an SSH host and not a
  # machine of the cluster, so this is not dropped with SSH hosts.
    # Dropped with SSH device hosts above: on HAL-C2 remote machines join as cluster MCs rather
    # than SSH device hosts, so there is no SSH host Node version preflight.
    # Upstream #35991: SSH device host testing rejects remote Node versions below agent-device's 22.12 floor.
    @dropped @mc
    Scenario: Testing an SSH device host rejects remote Node versions below 22.12
      Given an SSH device host whose remote machine runs Node 20
      When the user tests that SSH device host
      Then the test fails stating that Node 22.12 or newer is required for agent-device

    # Upstream #39328: testing a host a second time hid the check still running. Dropped: SSH device hosts
    # are; a remote machine joins the cluster as an MC of its own.
    @dropped @desktop
    Scenario: Testing an SSH device host again keeps the running check in view
      Given a connection check of the SSH device host "Mac mini" is still running
      When the user tests the connection to "Mac mini" again
      Then "Mac mini" is shown as being tested until every check of it has finished

  Rule: EAS Simulator hosts

    # Upstream #21842: a host holds a label, an optional EAS project and its session bounds.
    @backlog @desktop @priority-low
    Scenario: An EAS Simulator host is added with bounds on its sessions
      When the user adds an EAS Simulator host "Cloud iPhone" to "Laptop" with sessions of at most 60 minutes, 10 idle minutes and 2 at once
      Then "Cloud iPhone" is listed with those limits

    # Upstream #21842: EAS caps a session at 115 minutes and its idle time below its length.
    @backlog @desktop @priority-low
    Scenario Outline: EAS Simulator session limits EAS would refuse cannot be saved
      When the user sets an EAS Simulator host's sessions to <length> minutes with <idle> idle minutes
      Then the host cannot be saved and the user is told why

      Examples:
        | length | idle |
        | 120    | 10   |
        | 30     | 30   |

    # Upstream #21843: the credential is the host's saved token, then EXPO_TOKEN, then the
    # session "eas login" keeps; no Expo CLI is needed.
    @mc @priority-low
    Scenario Outline: An EAS Simulator host signs in with the first credential it finds
      Given <available>
      When the MC signs in to Expo for the EAS Simulator host
      Then it uses <used>

      Examples:
        | available                                                          | used                   |
        | a token saved for the host, EXPO_TOKEN and an "eas login" session | the saved token        |
        | EXPO_TOKEN and an "eas login" session                              | EXPO_TOKEN             |
        | only an "eas login" session                                        | the "eas login" session |

    # Upstream #21843: the saved token is a secret setting.
    @mc @priority-low
    Scenario: An EAS Simulator host's token never reaches clients
      Given the EAS Simulator host has a saved access token
      When a client reads the settings
      Then the token is redacted
      And saving the redacted value back keeps the saved token

    # Upstream #21843: a credential that is not printable text is refused without echoing it.
    @mc @priority-low
    Scenario: A malformed Expo credential is refused naming where it came from
      Given EXPO_TOKEN holds a token with a newline in it
      When the MC signs in to Expo for the EAS Simulator host
      Then the sign-in is refused naming EXPO_TOKEN
      And the token is not shown

    # Upstream #27763: the Expo access token can come from a secret provider instead of being pasted in.
    @backlog-desktop @backlog-mobile @backlog-tui @mc @shared @priority-low
    Scenario: An EAS Simulator host's token can come from a secret provider
      Given the 1Password secret provider "Work" is set up
      When the user points the access token of "Cloud iPhone" at "op://vault/expo/token" in "Work"
      Then settings keep only "Work" and the reference
      And the Expo account check reads the token through the reference
      And refreshing secrets reads the token again

    # Upstream #27763: every EAS session bills the account behind the token, so an unreadable
    # reference must not quietly sign in as another Expo account.
    @mc @priority-high
    Scenario: An EAS token that cannot be read never falls back to another Expo login
      Given the access token of "Cloud iPhone" is a reference to "Work", which cannot be read
      And EXPO_TOKEN and an "eas login" session are available
      When the MC signs in to Expo for the EAS Simulator host
      Then the sign-in fails saying the token could not be read from the secret provider
      And neither EXPO_TOKEN nor the "eas login" session is used

    # Upstream #21843: without a project on the host, sessions run under the EAS project the
    # thread's app config names.
    @backlog @mc @priority-low
    Scenario: An EAS Simulator session runs under the thread's EAS project
      Given the EAS Simulator host names no project
      And the thread's project has an app config naming the EAS project "shop-app"
      When the thread opens the host's iPhone
      Then the session runs under "shop-app"

    # Upstream #21844: opening the host's iPhone starts a session and shows it like any device.
    @backlog @mc @desktop @priority-low
    Scenario: Opening an EAS Simulator host's iPhone starts a cloud session
      When the user opens the iPhone of the EAS Simulator host "Cloud iPhone"
      Then an EAS Simulator session starts with the host's limits
      And once it runs the thread shows it like any other device

    # Upstream #21844: powering off stops the session; closing the panel leaves it to its idle limit.
    @backlog @mc @priority-low
    Scenario: Powering off an EAS Simulator stops its session
      Given an EAS Simulator session is running for the thread
      When the user powers the device off
      Then the session is stopped and stops billing the account

    # Upstream #21844: the host refuses to start past its concurrent session limit.
    @backlog @mc @priority-low
    Scenario: An EAS Simulator host refuses a session past its limit
      Given the EAS Simulator host allows 2 sessions at once and 2 are running
      When another thread opens the host's iPhone
      Then the session is refused and the user is told the host's limit is reached

    # Upstream #21844: a session is recorded before it is created, so one a crashed MC left
    # behind is found and stopped; sessions started elsewhere on the account are left alone.
    @backlog @mc @priority-low
    Scenario: EAS Simulator sessions an MC left behind are stopped when it starts again
      Given the MC stopped while an EAS Simulator session it started was running
      And another session on the same Expo account was started elsewhere
      When the MC starts again
      Then the session it started is stopped
      And the other session keeps running

    # Upstream #21844: removing or changing the host, or turning device support off, stops its sessions.
    @backlog @mc @priority-low
    Scenario: Removing an EAS Simulator host stops its sessions
      Given an EAS Simulator session is running on the host "Cloud iPhone"
      When the user removes "Cloud iPhone"
      Then the session is stopped

    # Upstream #21846: the editor checks the account as it opens and on "Check account".
    @backlog @desktop @priority-low
    Scenario: The EAS Simulator editor names the Expo account and its projects
      Given the MC signs in to Expo as "julius" through its "eas login" session
      When the user opens the EAS Simulator host editor
      Then it says the host signs in as "julius" through "eas login"
      And the user can pick the session project from that account's projects

    # Upstream #21846: a rejected token is shown in the editor.
    @backlog @desktop @priority-low
    Scenario: A rejected Expo token is called out in the EAS Simulator editor
      Given the EAS Simulator host's saved token was revoked
      When the user chooses "Check account"
      Then the editor says the token was rejected

    # Upstream #21846: an MC that does not know EAS hosts would drop them on save.
    @backlog @desktop @priority-low
    Scenario: EAS Simulator hosts are offered only for MCs that support them
      Given the environment "Old" runs an MC that does not know EAS Simulator hosts
      When the user opens the Integrations settings for "Old"
      Then no EAS Simulator section is shown

    # Upstream #36951: Expo renamed EAS Simulator to Expo Simulators and updated session limits
    # to paid accounts with 115-minute sessions and 30-minute idle shutdown.
    @backlog @desktop @priority-low
    Scenario: Cloud Expo simulator hosts are labelled Expo Simulators with current session limit help
      When the user manages or opens an Expo cloud simulator host in Settings or the Devices panel
      Then the UI labels the feature "Expo Simulators", each device an "Expo Simulator", and fields as "Expo host" and "Expo project"
      And the session limit help states that Expo Simulators requires a paid Expo account with sessions up to 115 minutes and 30-minute idle stop

    # Upstream #29466: variant app.config.js files failed EAS project detection with "No EAS
    # project to run the session under".
    @backlog @mc @priority-low
    Scenario: Expo Simulators finds the Expo project of variant app.config.js configurations
      Given a thread's project defines its Expo project ID inside a variant "app.config.js"
      When the user starts an Expo Simulator session for that thread
      Then the MC resolves the Expo project from the variant config instead of failing with no project found

    # Upstream #29490: HAL-C2 pre-checked the Expo owner's device-run-sessions gate and could
    # refuse accounts that Expo's own session API would allow.
    @backlog @mc @priority-low
    Scenario: Expo Simulators lets Expo's API decide account access directly
      Given the user starts an Expo Simulator session on an account
      When the MC requests the session from Expo
      Then it submits the session request directly without a separate client-side access pre-check
      And any refusal returned by Expo is still recorded and shown to the user

  # Upstream #25259: a Simlock pool leases iOS simulators and Android emulators from a gateway the
  # user runs; HAL-C2 never installs Simlock. It is an alpha behind Labs.
  @priority-low
  Rule: Simlock pool hosts

    # Upstream #25259: the Simlock source is hidden until Labs turns it on.
    @backlog @desktop @mobile
    Scenario: A Simlock pool can be added only once Labs turns it on
      Given Simlock is off in Labs
      When the user adds a device source
      Then a Simlock pool is not offered
      And once the user turns Simlock on in Labs, it is offered

    # Upstream #25259: the source holds a gateway URL, one agent token per environment, a device limit and a lease age limit.
    @backlog @desktop @mobile
    Scenario: A Simlock pool is added with a token per environment and its limits
      When the user adds a Simlock pool at "https://pool.example/v1/agent-device" with at most 2 devices leased for at most 60 minutes
      Then the pool is listed with those limits
      And each environment holds its own agent token for it

    # Upstream #26706: the editor saves with an environment's token left blank.
    @backlog @desktop @mobile
    Scenario: A Simlock pool saves with an environment's token left blank
      Given the user leaves the agent token for "Build box" blank
      When the user saves the Simlock pool
      Then it is saved

    # Upstream #26706: a blank token uses the machine's own agent-device token, only for the gateway it names.
    @mc
    Scenario Outline: A blank Simlock token uses the machine's own agent-device token only for its gateway
      Given the machine's agent-device settings name the gateway "https://pool.example/v1/agent-device" with a token
      And the Simlock pool on that environment has no token saved
      When the pool's URL is "<url>"
      Then the MC <outcome>

      Examples:
        | url                                   | outcome                                             |
        | https://pool.example/v1/agent-device  | leases with the machine's token, which never leaves it |
        | https://other.example/v1/agent-device | asks for a token for the pool                        |

    # Upstream #31652: a Simlock agent token can come from a secret provider, read each time it is
    # needed, so an unlocked or rotated secret works without a restart.
    @backlog-desktop @backlog-mobile @backlog-tui @mc @shared
    Scenario: A Simlock agent token can come from a secret provider
      Given the 1Password secret provider "Work" is set up
      When the user points the Simlock pool's agent token for "Build box" at "op://vault/simlock/token" in "Work"
      Then settings keep only "Work" and the reference
      And the token is checked against the gateway through the reference
      And a rotated token in 1Password is used on the next lease without a restart

    # Upstream #31652: an unreadable reference is not a blank token.
    @mc @priority-high
    Scenario: A Simlock token that cannot be read never falls back to the machine's own token
      Given the Simlock pool's agent token is a reference to "Work", which cannot be read
      And the machine's agent-device settings hold a token for the pool's gateway
      When an agent asks to lease a device from the pool
      Then the lease fails saying the credential could not be read from the secret provider
      And the machine's token is not used
      But a device leased before the secret became unreadable can still be released

    # Upstream #26706: a saved token is only ever sent to the gateway it was saved for.
    @mc @priority-high
    Scenario: Changing a Simlock pool's URL never sends its token to the new gateway
      Given a Simlock pool has a token saved for "https://pool.example"
      When the user changes the pool's URL to "https://other.example"
      Then the saved token is not sent to "https://other.example"

    # Upstream #26706: each token is checked against the gateway as it is entered.
    @backlog-desktop @backlog-mobile @mc @desktop @mobile
    Scenario Outline: The Simlock editor checks each environment's token
      When the user enters a token the gateway <answer>
      Then the editor says <shown>

      Examples:
        | answer                                  | shown                                         |
        | accepts as "cups"                       | "Accepted as cups"                            |
        | does not get, so the machine's is used  | "Using this machine's agent-device token (cups)" |
        | refuses                                 | the gateway refused the token                 |
        | cannot be reached for                   | the gateway could not be reached              |
        | knows as a token without the agent role | the token is not an agent token               |

    # Upstream #26706: platform availability comes from the pool's catalog, not a fixed answer.
    @backlog-desktop @backlog-mobile @mc @desktop @mobile
    Scenario: A Simlock pool says which platforms it has devices for
      Given the Simlock pool has iPhones but no Android devices
      When the user looks at the pool's platforms
      Then iOS reads as available
      And Android reads "The pool has no Android devices."

    # Upstream #26706: an incomplete catalog is not cached, so workers reconnecting do not hide devices for a minute.
    @mc
    Scenario: Devices of a pool whose workers are reconnecting are listed on the next look
      Given the pool's Android workers were reconnecting when the MC last listed its devices
      When an agent lists devices again once they are back
      Then the pool's Android devices are listed

    # Upstream #25259: an open device's lease is renewed while it is used and released at the age limit.
    @mc
    Scenario: A leased Simlock device is kept while open and released at the age limit
      Given the user opened a device from the Simlock pool with a lease age limit of 60 minutes
      When the device stays open
      Then its lease is renewed while it is open
      And the lease is returned to the pool after 60 minutes

    # Upstream #25259: closing the device or removing the source returns the lease to the pool.
    @mc
    Scenario Outline: A Simlock lease returns to the pool when it is no longer used
      Given a device is leased from the Simlock pool
      When the user <action>
      Then the lease is returned to the pool

      Examples:
        | action                  |
        | closes the device       |
        | removes the Simlock pool |

    # Upstream #25259: a pool refuses a lease past its device limit.
    @mc
    Scenario: A Simlock pool refuses a device past its limit
      Given the Simlock pool allows 2 devices and 2 are leased
      When another thread opens a device from the pool
      Then the user is told the pool's device limit is reached

    # Upstream #25259: a Simlock device offers only the controls the pool serves.
    @backlog @desktop @mobile
    Scenario: A Simlock device offers only the controls the pool serves
      Given the user opened an Android emulator from the Simlock pool
      Then they can go Home, Back and to Recents
      And rotation, appearance, text size and screenshots are not offered

    # Upstream #27564: a Simlock device that failed to open said only "The device host sent no
    # details" though the device tool had said why.
    @backlog @desktop @mobile
    Scenario: A Simlock device that fails to open says what the pool reported
      Given the Simlock gateway answers an open with "404 Not Found"
      When the user opens a device from the Simlock pool
      Then the failure shows "404 Not Found"
      And an agent opening the device is told the same
