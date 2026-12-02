# Sources:
#   apps/server-ex/lib/hal_c2/plugins/sandbox.ex (one sandboxed VM per plugin, its calls and restarts)
#   apps/server-ex/lib/hal_c2/plugins/sandbox/runner.ex (what runs inside: the plugin's pure code only)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (`pure` and `module` on a node type, pure/*.ex)
#   apps/server-ex/lib/hal_c2/plugins.ex (the sandbox starts and stops with its plugin; `sandboxed`)
#   packages/contracts/src/plugin.ts (PluginNodeTypeContribution.pure, the listing's sandboxed)
#   apps/desktop-ljos/shell/src/controllers/mc_plugin.rs, apps/mobile-qt/src/native/McPluginController.cpp
#     (the consent line)

Feature: A plugin's pure nodes run in a sandbox
  A plugin can mark a node type pure: it only turns its inputs into outputs. Its code
  then never runs in the MC. Each plugin with pure node types gets one sandbox of its
  own, a separate runtime holding nothing but that code, with no network, no home
  folder, no environment, no programs to start and nowhere to write but a scratch
  folder. A pure node is called exactly as a node that runs in the MC is, and a call
  that fails fails that node, not the flow or the plugin.

  Background:
    Given a connected environment

  @mc
  Rule: Pure code cannot reach out of its sandbox

    Scenario: A pure node cannot open a socket, read the home folder, see the environment or start a program
      Given the package "pure-probe" whose pure node "escape" tries to get out is enabled
      When the node "escape" of "pure-probe" runs
      Then it could not open a socket, not even to the MC's own machine
      And it could not read the home folder or the file the MC user keeps there
      And it saw none of the MC's environment
      And it could not start a program, not even a shell
      And it could write only to its scratch folder

    Scenario: A pure node is called as a node in the MC is, and offers its spec
      Given the package "pure-probe" whose pure node "escape" tries to get out is enabled
      When the node "sum" of "pure-probe" runs with 1 and 2
      Then it answers 3
      And "pure-probe" offers the spec of its node "sum"

  @mc
  Rule: A failed call fails that node alone

    Scenario: A node that raises fails, and the next call runs
      Given the package "pure-probe" whose pure node "escape" tries to get out is enabled
      When the node "boom" of "pure-probe" runs
      Then the node fails saying it raised "no"
      And the node "sum" of "pure-probe" still runs

    Scenario: A node that runs past its time fails, and the next call runs
      Given the package "pure-probe" whose pure node "escape" tries to get out is enabled
      When the node "spin" of "pure-probe" runs for at most 200 ms
      Then the node fails saying it did not finish within 200 ms
      And the node "sum" of "pure-probe" still runs

    Scenario: A sandbox that stops fails its call and starts again on the next
      Given the package "pure-probe" whose pure node "escape" tries to get out is enabled
      When the node "halt" of "pure-probe" runs
      Then the node fails saying its sandbox stopped
      And the node "sum" of "pure-probe" still runs

    Scenario: The sandbox starts and stops with its plugin
      Given the package "pure-probe" whose pure node "escape" tries to get out is enabled
      When the user turns the plugin "pure-probe" off
      Then the node "sum" of "pure-probe" fails saying its sandbox is not running
      And the node "sum" of "pure-probe" runs again once the user turns the plugin "pure-probe" on

  @mc
  Rule: The consent says where a plugin's code runs

    Scenario: A plugin of pure code only is listed as sandboxed, running nothing in the MC
      Given the package "pure-probe" whose pure node "escape" tries to get out
      When the user lists the plugins
      Then "pure-probe" is marked as running its nodes in a sandbox
      And "pure-probe" is not marked as running code with the MC's own access

  @mc
  Rule: A pure node type names the code that runs it

    Scenario: A node type marked pure without a module is refused
      Given the package "pure-probe" whose pure node type names no module
      Then "pure-probe" is listed with an error saying its pure node type names no module

    Scenario: A pure node type that asks for permissions is refused
      Given the package "pure-probe" whose pure node type asks for a permission
      Then "pure-probe" is listed with an error saying no permission applies to a pure node type

  # bubblewrap is Linux's. On macOS the same lock is the Seatbelt profile
  # `sandbox-exec` applies (#1907: deny network*, deny file-read outside the runtime and the
  # plugin, an empty environment), with `ulimit -v` for memory.
  @mc @backlog
  Rule: Pure nodes are sandboxed on macOS too

    Scenario: A pure node on a Mac cannot open a socket or read the home folder
      Given an MC on macOS
      And the package "pure-probe" whose pure node "escape" tries to get out is enabled
      When the node "escape" of "pure-probe" runs
      Then it could not open a socket, not even to the MC's own machine
      And it could not read the home folder or the file the MC user keeps there
