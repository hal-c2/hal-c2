# Sources:
#   apps/server-ex/lib/hal_c2/bwrap.ex (the one probe of whether bubblewrap may create user namespaces, kept)
#   apps/server-ex/lib/hal_c2/plugins/sandbox.ex (check/0, and the probe asked again as a sandbox starts)
#   apps/server-ex/lib/hal_c2/plugins.ex (the listing's sandboxError, and why a flow has no such node type)
#   packages/contracts/src/plugin.ts (the listing's sandboxError)
#   packages/qml/HalC2/Bricks/PluginsSettings.qml (the card says why its nodes cannot run)
#   docs/user/plugins.md
#   https://github.com/hal-c2/hal-c2/issues/1909

Feature: A plugin's sandbox that cannot start on this machine
  A plugin's pure nodes run in a sandbox made of unprivileged user namespaces. Some
  machines refuse them: Ubuntu 24.04 and later do, through AppArmor, unless bubblewrap
  has a profile. The plugin list says so for each sandboxed plugin before a flow runs
  one of its nodes, in words that say what to change, and a machine the user fixes runs
  them on the next try, or once the user opens the plugin list.

  Background:
    Given a connected environment

  @mc
  Scenario: A sandboxed plugin says its sandbox cannot start where user namespaces are blocked
    Given this machine blocks unprivileged user namespaces
    And the package "pure-probe" whose pure node "escape" tries to get out is enabled
    When the user lists the plugins
    Then "pure-probe" is marked as unable to start its sandbox, saying the machine's AppArmor blocks user namespaces

  @mc
  Scenario: A sandboxed plugin's node says its sandbox cannot start where user namespaces are blocked
    Given this machine blocks unprivileged user namespaces
    And the package "pure-probe" whose pure node "escape" tries to get out is enabled
    When a flow runs the node "pure-probe.sum"
    Then the node fails saying its sandbox needs unprivileged user namespaces

  @mc
  Scenario: A machine the user fixes runs the plugin's nodes on the next try
    Given this machine blocks unprivileged user namespaces
    And the package "pure-probe" whose pure node "escape" tries to get out is enabled
    And the node "sum" of "pure-probe" fails saying its sandbox needs unprivileged user namespaces
    When the user lets bubblewrap create user namespaces on this machine
    Then the node "sum" of "pure-probe" still runs
    And once the user lists the plugins, "pure-probe" is not marked as unable to start its sandbox

  # The sandbox was refused as the plugin started, so the MC offers none of its node types
  # until it boots: following the plugin list asks it to boot again, at most once a minute
  # so a machine that keeps refusing is not probed on every listing.
  @mc
  Scenario: Opening the plugin list on a machine the user fixed starts the plugin's sandbox
    Given this machine blocks unprivileged user namespaces
    And the package "pure-probe" whose pure node "escape" tries to get out is enabled
    When the user lets bubblewrap create user namespaces on this machine
    And a minute later the user follows the plugin list
    Then the plugin list is pushed with "pure-probe" no longer marked as unable to start its sandbox
    And a flow's node "pure-probe.sum" runs
