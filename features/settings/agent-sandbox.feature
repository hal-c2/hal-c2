# Sources:
#   hal-c2/hal-c2#1970 (contain agent processes: workspace-only writes, allowlisted egress)
#   hal-c2/hal-c2#1971 and features/settings/agent-microvm.feature (microVM tier)
#   hal-c2/hal-c2#2001 (remote project sandbox toggle writes the owning MC, or disables when offline)
#   "Clean-Room Requirements and System Design" (Tiered Containment Broker, the OS tier)
#   docs/user/project-settings.md (Agent sandbox)
#   hal-c2/hal-c2#1995 (git over SSH through the egress proxy)
#   hal-c2/hal-c2#2887 (a missing binary or interpreter checked inside the sandbox)
#   apps/server-ex/lib/hal_c2/agent_sandbox.ex, agent_sandbox/bubblewrap.ex,
#     agent_sandbox/seatbelt.ex, agent_sandbox/proxy.ex, apps/server-ex/lib/hal_c2/bwrap.ex
#   apps/server-ex/lib/hal_c2/subprocess.ex (:contain)
#   apps/server-ex/lib/hal_c2/git/contained.ex, git/contained/view.ex (HAL-C2's own git)
#   hal-c2/hal-c2#1999 (the sandbox a session started in outlives an MC restart with it)
#   packages/contracts/src/settings.ts (agentSandbox, agentSandboxAllowedHosts)
#   hal-c2/hal-c2#1997 (a refused host shows in the thread, with Allow)
#   hal-c2/hal-c2#3631 (a sandboxed review starts without the user's session in its environment)
#   hal-c2/hal-c2#3707 (a review's agent that is a mise shim, agent_sandbox/shim.ex)
#   apps/server-ex/lib/hal_c2/agent_sandbox/paths.ex (readable_for_review/0, system_for_review/0:
#     what a review sees of the machine)
#   apps/server-ex/lib/hal_c2/acp/thread_runtime.ex (the ACP file requests a sandboxed agent is refused)
#   hal-c2/hal-c2#3779 (the tools behind mise's shims, in a review)
#   apps/server-ex/lib/hal_c2/agent_sandbox/refusals.ex, packages/contracts/src/orchestrationV2.ts
#     (system_notice sandboxHost/allowed and allowHost, sandbox-host.allow)
#   hal-c2/hal-c2#3993 (agents started outside a turn), apps/server-ex/lib/hal_c2/acp/sessions.ex
#   Decisions:
#   - Off by default, per project. It applies from the provider session that starts next: turning
#     it on or off restarts the thread's idle session before its next turn.
#   - A provider program that outlives the MC keeps the sandbox it started in on its own record
#     (its durable folder's meta), so an MC restart alone never restarts it; a sandbox changed
#     while the MC was down restarts it once.
#   - Linux uses bubblewrap: the whole system read-only, the home folder hidden but for the
#     toolchains on PATH and the provider's own folders, writes only to the thread's checkout
#     (and its repository's git folder), the provider's folders and the thread's temp folder.
#   - A code review sees less: of the system only its programs, libraries and settings, and of the
#     toolchains only the folders that hold programs, never a tool's sign-in, a mounted drive or
#     the MC's own code.
#   - The network is the sandbox's own: the only way out is the MC's egress proxy, which allows
#     the provider's API hosts, the git forges over HTTPS and SSH, the MC itself and the project's
#     own hosts. socat carries the proxy into the sandbox.
#   - git over SSH goes through the same proxy and allowlist (#1995): GIT_SSH_COMMAND's
#     ProxyCommand speaks CONNECT to it, so an SSH host is allowed by its port (github.com:22).
#     The push signs with the user's SSH agent, whose socket alone is bound in; the private keys
#     and the ssh config stay hidden, and only known_hosts is shown, read-only. The microVM has
#     no SSH bridge yet.
#   - A turn the machine cannot sandbox fails and says why; it never runs unsandboxed.
#   - A provider's own sandbox (Codex, Cursor, Claude, Muse) still runs inside HAL-C2's.
#   - Windows has no OS sandbox yet; macOS writes a Seatbelt profile, not yet proven on a Mac.
#   - The MC that owns a project names its sandbox on the project's row (agentSandbox: on, the
#     driver, or why that machine cannot sandbox; HalC2.AgentSandbox.state/3,
#     test/hal_c2/shell_agent_sandbox_test.exs, prop/hal_c2/shell_agent_sandbox_prop_test.exs).
#     Clients read the chip from the row, never from their own MC's settings, so a project on
#     another MC of the cluster shows that MC's sandbox.

Feature: Running agents in a sandbox
  A project can run its agents contained: they write only to the thread's checkout and reach
  only the hosts they need.

  Background:
    Given a connected environment "laptop" with the project "shop"

  @mc
  Scenario: A sandboxed agent writes in its checkout and nowhere else
    Given "shop" runs its agents in a sandbox
    When a sandboxed agent of "shop" writes a file in its checkout and one outside it
    Then the file in the checkout is written
    And the file outside the checkout is not

  # A sandboxed agent writes the checkout's `.git`, and git runs what that names.
  @mc
  Scenario: A commit HAL-C2 makes runs a sandboxed agent's programs in the sandbox only
    Given "shop" runs its agents in a sandbox
    And an agent of "shop" named programs of its own in the repository's git settings and hooks
    When the user commits the changes of "shop" from HAL-C2
    Then the commit is made
    And the agent's programs wrote in the checkout and nowhere else

  @mc
  Scenario: A fetch HAL-C2 makes runs none of a sandboxed agent's programs
    Given "shop" runs its agents in a sandbox
    And an agent of "shop" named programs of its own in the repository's git settings and hooks
    When HAL-C2 fetches the remote of "shop"
    Then the remote's branch is known in the checkout
    And the agent's programs did not run

  # The check before the agent runs inside the sandbox, so a claude script whose `#!`
  # interpreter is missing there says so rather than closing its stream (hal-c2/hal-c2#2887).
  @mc @plugin-claude
  Scenario: A sandboxed Claude whose interpreter is missing says where its path is set
    Given the claude command is a script whose interpreter is not installed
    And the MC was started on its own, with the project's agents in a sandbox
    When the user sends Claude a message
    Then the turn fails saying Claude could not start and where its binary path is set

  # A review's environment hides the user's session, which the MC needs to start the
  # review's scope (hal-c2/hal-c2#3631).
  @mc
  Scenario: A review in the built-in sandbox starts, without the user's session
    Given the MC runs on Linux under a systemd user manager
    And Claude reviews "shop" in the built-in sandbox
    When the review's agent starts
    Then it answers from a systemd scope of its own
    And it cannot reach the user's session

  # What a review reads is anyone's, so it sees less of the machine than a project's agent
  # does: the folders that hold programs, not what the tools keep beside them.
  @mc
  Scenario: A review in the built-in sandbox reads the machine's programs and nothing else on it
    Given the MC runs on Linux under a systemd user manager
    And the user's Cargo keeps a sign-in beside its programs
    And Claude reviews "shop" in the built-in sandbox
    When the review's agent starts
    Then it answers from a systemd scope of its own
    And it can reach Cargo's programs, but not its sign-in
    And it cannot reach the MC's own code, nor the machine's other folders

  # Claude leaves a stranger's project settings unread. So must the MC, which starts it in the
  # mode the settings allow: a review that asks has nobody to answer it.
  @mc
  Scenario: The code under review has no say in how its reviewer's Claude runs
    Given the MC runs on Linux under a systemd user manager
    And Claude reviews "shop" in the built-in sandbox
    And the code under review has Claude settings that turn off bypassing permissions
    When the review's agent starts
    Then it answers from a systemd scope of its own
    And it runs without asking, as every sandboxed review does

  # mise reads the user's configuration and trust records to find the program a shim stands
  # for, which a review must not see: the MC asks it before the sandbox (hal-c2/hal-c2#3707).
  @mc
  Scenario: A review starts the Claude the user's mise runs, without the user's mise
    Given the MC runs on Linux under a systemd user manager
    And Claude, run through a shim of the user's mise, reviews "shop" in the built-in sandbox
    And the code under review has a mise configuration with a Claude of its own
    When the review's agent starts
    Then it answers from a systemd scope of its own
    And it is the Claude the user's mise runs, not the one of the code under review
    And it cannot reach the user's mise configuration, trust records or variables

  # The other tools behind mise's shims are asked for the same way (hal-c2/hal-c2#3779).
  @mc
  Scenario: A review's agent runs the tools the user's mise installs
    Given the MC runs on Linux under a systemd user manager
    And Claude, run through a shim of the user's mise, reviews "shop" in the built-in sandbox
    And the user's mise has a "node" whose shim is on the PATH
    And the code under review has a mise configuration with a "node" of its own
    When the review's agent starts
    Then it answers from a systemd scope of its own
    And the "node" it runs is the one of the user's mise
    And it cannot reach the user's mise configuration, trust records or variables

  @mc
  Scenario: A review whose Claude the user's mise cannot find says what to do
    Given the MC runs on Linux under a systemd user manager
    And Claude, run through a shim of the user's mise, reviews "shop" in the built-in sandbox
    And the user's mise has no Claude installed
    When the review's agent starts
    Then the review fails saying mise finds no Claude and what to do
    And no agent was started for it

  @mc
  Scenario: A sandboxed agent does not see the user's home folder
    Given "shop" runs its agents in a sandbox
    When a sandboxed agent of "shop" lists the user's home folder
    Then it sees only the folders the sandbox gives it

  @mc
  Scenario: A sandboxed agent reaches an allowed host through the MC's proxy
    Given "shop" runs its agents in a sandbox
    And "shop" allows its agents to reach a test host
    When a sandboxed agent of "shop" connects to the test host
    Then the connection is made

  @mc
  Scenario: A sandboxed agent cannot reach a host that is not allowed
    Given "shop" runs its agents in a sandbox
    When a sandboxed agent of "shop" connects to the test host
    Then the proxy refuses it
    And connecting directly fails too

  # The forge is a fake on the MC's machine that greets in SSH and records the client's
  # greeting: reaching it at all proves the push went through the proxy, since the sandbox has
  # no other way out.
  @mc
  Scenario: A sandboxed agent pushes over SSH to an allowed forge
    Given "shop" runs its agents in a sandbox
    And "shop" allows its agents to reach a test forge over SSH
    And the user's SSH agent is running
    When a sandboxed agent of "shop" pushes over SSH to the test forge
    Then the test forge hears the push's SSH greeting
    And the push could reach the user's SSH agent but not their SSH keys

  @mc
  Scenario: A sandboxed agent cannot push over SSH to a host that is not allowed
    Given "shop" runs its agents in a sandbox
    When a sandboxed agent of "shop" pushes over SSH to the test forge
    Then the proxy refuses the push
    And the test forge hears nothing

  # A refusal by the allowlist shows in the thread once per turn and host, however often the
  # agent retries (#1997, HalC2.AgentSandbox.Refusals); a host that cannot be reached is the
  # agent's own error and does not show.
  @mc
  Scenario: A host the sandbox refuses shows once in the thread, with a way to allow it
    Given "shop" runs its agents in a sandbox
    And a Codex thread in "shop" has run a turn
    When the thread's sandboxed agent connects to the test host three times
    Then the thread shows once that the sandbox refused the test host, with a way to allow it

  @mc
  Scenario: A host that cannot be reached does not show in the thread
    Given "shop" runs its agents in a sandbox
    And "shop" allows its agents to reach a host nothing answers on
    And a Codex thread in "shop" has run a turn
    When the thread's sandboxed agent connects to that host
    Then the thread shows no host the sandbox refused

  # The running session keeps the sandbox it started in; the thread's next turn restarts it
  # with the host allowed, as any change to the allowed hosts does.
  @mc
  Scenario: Allowing a refused host from the thread lets the project's agents reach it
    Given "shop" runs its agents in a sandbox
    And a Codex thread in "shop" has run a turn
    And the thread's sandboxed agent has been refused the test host
    When the user allows the refused host from the thread
    Then "shop" lets its agents reach the test host
    And the thread shows the test host allowed from its next turn

  @mc
  Scenario: Agents are not sandboxed unless the project turns it on
    When a Codex thread in "shop" runs a turn
    Then the Codex session ran outside the sandbox

  @mc
  Scenario: A sandboxed project's Codex turn runs in the sandbox
    Given "shop" runs its agents in a sandbox
    When a Codex thread in "shop" runs a turn
    Then the Codex session ran in the sandbox

  # HAL-C2 is outside the sandbox, so a file it opens for the agent is one the sandbox does
  # not check. Without the offer an agent uses its own tools, inside the sandbox.
  # test/hal_c2/acp_contained_files_test.exs has each kind of sandbox.
  @mc
  Scenario: A sandboxed agent cannot have HAL-C2 read or write files for it
    Given "shop" runs its agents in a sandbox
    When a Grok thread in "shop" asks HAL-C2 to read a file of its checkout
    Then Grok was not offered files through HAL-C2
    And HAL-C2 refused to read the file

  @mc
  Scenario: Turning the sandbox off applies to the thread's next turn
    Given "shop" runs its agents in a sandbox
    And a Codex thread in "shop" has run a turn
    When the user turns off the sandbox of "shop"
    And the Codex thread runs another turn
    Then the Codex session ran outside the sandbox

  @mc
  Scenario: A session keeps running across an MC restart when its sandbox setting has not changed
    Given "shop" runs its agents in a sandbox
    And a Codex thread in "shop" has run a turn on a program that outlives the MC
    When the MC dies
    And the MC restarts
    And the Codex thread runs another turn
    Then the Codex session ran in the sandbox
    And Codex started once

  @mc
  Scenario: A session restarts once when its sandbox setting changed while the MC was down
    Given "shop" runs its agents in a sandbox
    And a Codex thread in "shop" has run a turn on a program that outlives the MC
    When the MC dies
    And the user turns off the sandbox of "shop"
    And the MC restarts
    And the Codex thread runs another turn
    Then the Codex session ran outside the sandbox
    And Codex started twice

  @mc
  Scenario Outline: A turn the machine cannot sandbox fails and says why
    Given "shop" runs its agents in a sandbox
    And this machine <lacks>
    When a Codex thread in "shop" runs a turn
    Then the turn fails saying the sandbox <reason>
    And the Codex agent did not start

    Examples:
      | lacks                                  | reason                             |
      | has no bubblewrap                      | needs bubblewrap                   |
      | has no socat                           | needs socat                        |
      | blocks unprivileged user namespaces    | needs unprivileged user namespaces |
      | runs Windows                           | is not supported on Windows        |

  # The MC also starts agents in a project's folder without a turn: to list, delete or move its
  # sessions, to read its skills and to write a title or a commit message (hal-c2/hal-c2#3993).
  @mc
  Scenario: Listing an agent's sessions in a sandboxed project starts it in the sandbox
    Given "shop" runs its agents in a sandbox
    When the user lists an ACP agent's sessions in "shop"
    Then the agent's sessions are listed
    And the ACP agent ran in the sandbox

  @mc
  Scenario: An agent's sessions are not listed when the machine cannot sandbox it
    Given "shop" runs its agents in a sandbox
    And this machine has no bubblewrap
    When the user lists an ACP agent's sessions in "shop"
    Then the list fails saying the sandbox needs bubblewrap
    And the ACP agent did not start in "shop"

  # The session is placed before the thread is recorded, so the project is not read off the
  # worktree (hal-c2/hal-c2#4061).
  @mc
  Scenario: A thread that arrives in a new worktree brings its OpenCode session in the sandbox
    Given "shop" runs its agents in a sandbox
    When a thread with an OpenCode session arrives from another machine in a new worktree of "shop"
    Then the thread has its OpenCode session in the new worktree
    And every OpenCode started for it ran in the sandbox

  @mc
  Scenario: A thread that arrives in a new worktree of an untrusted project leaves its configuration unread
    Given "shop" is marked untrusted
    When a thread with an OpenCode session arrives from another machine in a new worktree of "shop"
    Then the thread has its OpenCode session in the new worktree
    And no OpenCode started for it read the configuration in the worktree

  # The profile is generated and unit-tested (test/hal_c2/agent_sandbox_test.exs), but no Mac has
  # run an agent under it yet.
  @mc @backlog
  Scenario: A sandboxed agent on a Mac runs under a Seatbelt profile
    Given an MC on macOS
    And "shop" runs its agents in a sandbox
    When a Codex thread in "shop" runs a turn
    Then the Codex session ran under sandbox-exec with a profile that allows writes only to its checkout

  # CLIENT SCENARIOS (settings row, composer indicator) go below this line.

  # Desktop: apps/desktop/shell/tests/features (steps/project_settings.rs). The phone shows
  # the same ProjectSettings brick from the desktop shell's controller (apps/desktop/shell/src/controllers/project_settings.rs),
  # which no test drives yet. The TUI's rows: apps/tui/src/host/sections/projects.test.ts.
  @desktop @mobile @tui @backlog-mobile
  Scenario: The user turns a project's agent sandbox on and back off
    When the user turns on the agent sandbox in the project settings of "shop"
    Then the project settings of "shop" show the agent sandbox on
    And the user can list more hosts the agents of "shop" may reach
    When the user turns off the agent sandbox in the project settings of "shop"
    Then the project settings of "shop" show the agent sandbox off
    And the allowed hosts of "shop" are not offered

  @desktop @mobile @tui @backlog-mobile
  Scenario: The user lets a sandboxed project's agents reach more hosts
    Given "shop" runs its agents in a sandbox
    When the user allows "example.com, *.example.org host:8443" in the project settings of "shop"
    Then "shop" lets its agents reach "example.com", "*.example.org" and "host:8443"

  # A refused host's notice (HalC2.AgentSandbox.Refusals) in the turn: packages/qml Timeline.qml's
  # Allow, desktop steps/sandbox_refusal.rs. The TUI's notice names ^X w, which sends the same
  # sandbox-host.allow (steps/settings-sandbox-refusal.steps.ts).
  @desktop @mobile @tui @backlog-mobile
  Scenario: A host the sandbox refused offers to allow it from the thread
    Given the sandbox refused the agent "example.com" in a turn that is working
    Then the turn shows that the sandbox refused "example.com", offering to allow it
    When the user allows "example.com" from the thread
    Then the thread's MC is asked to allow the refused host
    When the MC allows "example.com"
    Then the notice says "example.com" is allowed from the thread's next turn, offering nothing more

  # The composer shows "OS sandbox" or "MicroVM", or "Can't sandbox" with the reason,
  # from the owning MC's project row (packages/qml Composer.qml and the TUI footer).
  # steps/project_settings.rs. TUI: apps/tui/src/host/host.test.ts.
  @desktop @mobile @tui @backlog-mobile
  Scenario: The composer says when the project's agents run in the sandbox
    Given "shop" runs its agents in a sandbox
    When the user starts a new thread in "shop"
    Then the composer says the thread is sandboxed
    When the user turns off the sandbox of "shop"
    Then the composer no longer says the thread is sandboxed

  # The other MC's row says it sandboxes "farm"; this MC's own settings leave the sandbox off.
  @desktop @mobile @tui @backlog-mobile
  Scenario: A project on another MC shows that MC's sandbox
    Given the project "farm" lives on "attic", another MC of the cluster, which runs its agents in a sandbox
    When the user starts a new thread in "farm"
    Then the composer says the thread is sandboxed

  @desktop @mobile @tui @backlog-mobile
  Scenario: The composer says why the project's MC cannot sandbox its agents
    Given the project "farm" lives on "attic", another MC of the cluster, which runs its agents in a sandbox but needs socat
    When the user starts a new thread in "farm"
    Then the composer says the thread cannot be sandboxed because it needs socat

  @desktop @mobile @tui @backlog-mobile
  Scenario: The user chooses the microVM tier and the composer names it
    When the user picks the "microvm" agent sandbox tier in the project settings of "shop"
    Then the project settings of "shop" show the "microvm" agent sandbox tier
    And the user can list more hosts the agents of "shop" may reach
    When the user starts a new thread in "shop"
    Then the composer says the thread uses the "microvm" tier
    When the user picks the "off" agent sandbox tier in the project settings of "shop"
    Then the project settings of "shop" show the "off" agent sandbox tier
    And the allowed hosts of "shop" are not offered
    When the user starts a new thread in "shop"
    Then the composer no longer says the thread is sandboxed

  # A project on another MC writes its sandbox setting to that MC, never to the connected MC's
  # own settings. Desktop and mobile share ProjectSettingsController, which already routes writes
  # through SettingsScope::write to the owning MC; desktop/mobile feature steps are not wired yet.
  @desktop @mobile @tui @backlog-desktop @backlog-mobile
  Scenario: Turning on the agent sandbox for a project on another MC writes that MC's settings
    Given the project "farm" lives on "attic", another MC of the cluster
    When the user turns on the agent sandbox in the project settings of "farm"
    Then "attic" records the agent sandbox of "farm" as on
    And "laptop" keeps its own settings unchanged
    And the project settings of "farm" show the agent sandbox on

  @desktop @mobile @tui @backlog-desktop @backlog-mobile
  Scenario: The agent sandbox of a project on an offline MC cannot be changed
    Given the project "farm" lives on "attic", another MC of the cluster, which is offline
    When the user opens the project settings of "farm"
    Then the agent sandbox of "farm" cannot be changed because "attic" is offline
    And "laptop" keeps its own settings unchanged
