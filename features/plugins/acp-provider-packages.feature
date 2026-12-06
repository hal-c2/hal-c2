# Sources:
#   apps/server-ex/lib/hal_c2/plugins/bundled.ex (HalC2.Plugins.Bundled.AcpAgent and the stand-ins)
#   apps/server-ex/lib/hal_c2/plugins.ex (provider/1 routes an instance to its driver's plugin)
#   apps/server-ex/lib/hal_c2/orchestration.ex (runtime/1 runs a bundled plugin's agent on the core engine)
#   plugins/<id>/plugin.json and plugins/<id>/mc/*.ex for each of the six packages
#   apps/desktop-ljos/shell/tests/hub/provider_settings.rs, apps/mobile-qt/tests/native/tst_ProviderDriversManifest.cpp
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/acp-provider-packages.feature

Feature: The ACP providers ship as plugin packages
  Cursor, Antigravity, Pi, Muse Code, OpenCode and the ACP registry each ship as a
  bundled plugin package, as Grok does. The ACP engine and each agent's protocol
  stay in the core; the package is what offers the provider. Instances saved
  before the move keep working with their settings untouched, and with a package
  off or absent its provider is not offered, its threads refuse a new turn naming
  the missing provider, and nothing else changes.

  @mc @plugin-cursor
  Scenario: A Cursor instance saved before Cursor became a plugin keeps working
    Given a "cursor" provider instance saved before its driver became a plugin
    When the MC starts with the bundled plugin package "cursor"
    Then the instance is offered with its settings as saved
    And a new turn on the instance starts

  @mc @plugin-cursor
  Scenario: With the Cursor plugin absent, Cursor is not offered and nothing else changes
    Given a "cursor" provider instance saved before its driver became a plugin
    And an MC with no "cursor" plugin
    Then the "cursor" driver is not offered as a provider
    And a new turn on the instance is refused naming the missing provider
    And Claude and Codex are still offered

  @mc @plugin-cursor
  Scenario: Turning the Cursor plugin off stops offering Cursor and nothing else
    Given the bundled plugin package "cursor"
    When the user disables the "cursor" plugin
    Then the "cursor" driver is not offered as a provider
    And Claude keeps working

  @mc @plugin-antigravity
  Scenario: An Antigravity instance saved before Antigravity became a plugin keeps working
    Given a "antigravity" provider instance saved before its driver became a plugin
    When the MC starts with the bundled plugin package "antigravity"
    Then the instance is offered with its settings as saved
    And a new turn on the instance starts

  @mc @plugin-antigravity
  Scenario: With the Antigravity plugin absent, Antigravity is not offered and nothing else changes
    Given a "antigravity" provider instance saved before its driver became a plugin
    And an MC with no "antigravity" plugin
    Then the "antigravity" driver is not offered as a provider
    And a new turn on the instance is refused naming the missing provider
    And Claude and Codex are still offered

  @mc @plugin-antigravity
  Scenario: Turning the Antigravity plugin off stops offering Antigravity and nothing else
    Given the bundled plugin package "antigravity"
    When the user disables the "antigravity" plugin
    Then the "antigravity" driver is not offered as a provider
    And Claude keeps working

  # Proved by apps/desktop-ljos/shell/tests/hub/provider_settings.rs and
  # apps/mobile-qt/tests/native/tst_ProviderDriversManifest.cpp, which build the
  # form from plugins/antigravity/plugin.json and check the same fields in the same order.
  @desktop @mobile @plugin-antigravity @backlog-desktop @backlog-mobile
  Scenario: Antigravity's Providers form shows its sign-in choice and its secret API key
    Given the MC reports Antigravity's instance settings from the "antigravity" package
    When the user opens Settings → Providers
    Then Antigravity's form shows the fields the package declares, in their order, on the desktop and the phone

  @mc @plugin-pi
  Scenario: A Pi instance saved before Pi became a plugin keeps working
    Given a "pi" provider instance saved before its driver became a plugin
    When the MC starts with the bundled plugin package "pi"
    Then the instance is offered with its settings as saved
    And a new turn on the instance starts

  @mc @plugin-pi
  Scenario: With the Pi plugin absent, Pi is not offered and nothing else changes
    Given a "pi" provider instance saved before its driver became a plugin
    And an MC with no "pi" plugin
    Then the "pi" driver is not offered as a provider
    And a new turn on the instance is refused naming the missing provider
    And Claude and Codex are still offered

  @mc @plugin-pi
  Scenario: Turning the Pi plugin off stops offering Pi and nothing else
    Given the bundled plugin package "pi"
    When the user disables the "pi" plugin
    Then the "pi" driver is not offered as a provider
    And Claude keeps working

  @mc @plugin-muse
  Scenario: A Muse Code instance saved before Muse Code became a plugin keeps working
    Given a "muse" provider instance saved before its driver became a plugin
    When the MC starts with the bundled plugin package "muse"
    Then the instance is offered with its settings as saved
    And a new turn on the instance starts

  @mc @plugin-muse
  Scenario: With the Muse Code plugin absent, Muse Code is not offered and nothing else changes
    Given a "muse" provider instance saved before its driver became a plugin
    And an MC with no "muse" plugin
    Then the "muse" driver is not offered as a provider
    And a new turn on the instance is refused naming the missing provider
    And Claude and Codex are still offered

  @mc @plugin-muse
  Scenario: Turning the Muse Code plugin off stops offering Muse Code and nothing else
    Given the bundled plugin package "muse"
    When the user disables the "muse" plugin
    Then the "muse" driver is not offered as a provider
    And Claude keeps working

  @mc @plugin-opencode
  Scenario: An OpenCode instance saved before OpenCode became a plugin keeps working
    Given a "opencode" provider instance saved before its driver became a plugin
    When the MC starts with the bundled plugin package "opencode"
    Then the instance is offered with its settings as saved
    And a new turn on the instance starts

  @mc @plugin-opencode
  Scenario: With the OpenCode plugin absent, OpenCode is not offered and nothing else changes
    Given a "opencode" provider instance saved before its driver became a plugin
    And an MC with no "opencode" plugin
    Then the "opencode" driver is not offered as a provider
    And a new turn on the instance is refused naming the missing provider
    And Claude and Codex are still offered

  @mc @plugin-opencode
  Scenario: Turning the OpenCode plugin off stops offering OpenCode and nothing else
    Given the bundled plugin package "opencode"
    When the user disables the "opencode" plugin
    Then the "opencode" driver is not offered as a provider
    And Claude keeps working

  # Proved by apps/desktop-ljos/shell/tests/hub/provider_settings.rs and
  # apps/mobile-qt/tests/native/tst_ProviderDriversManifest.cpp, which build the
  # form from plugins/opencode/plugin.json and check the same fields in the same order.
  @desktop @mobile @plugin-opencode @backlog-desktop @backlog-mobile
  Scenario: OpenCode's Providers form keeps its server password secret
    Given the MC reports OpenCode's instance settings from the "opencode" package
    When the user opens Settings → Providers
    Then OpenCode's form shows the fields the package declares, in their order, on the desktop and the phone

  @mc @plugin-acp-registry
  Scenario: An ACP registry agent saved before the ACP registry became a plugin keeps working
    Given a "acpRegistry" provider instance saved before its driver became a plugin
    When the MC starts with the bundled plugin package "acp-registry"
    Then the instance is offered with its settings as saved
    And a new turn on the instance starts

  @mc @plugin-acp-registry
  Scenario: With the ACP registry plugin absent, registry agents are not offered and nothing else changes
    Given a "acpRegistry" provider instance saved before its driver became a plugin
    And an MC with no "acp-registry" plugin
    Then the "acpRegistry" driver is not offered as a provider
    And a new turn on the instance is refused naming the missing provider
    And Claude and Codex are still offered

  @mc @plugin-acp-registry
  Scenario: Turning the ACP registry plugin off stops offering registry agents and nothing else
    Given the bundled plugin package "acp-registry"
    When the user disables the "acp-registry" plugin
    Then the "acpRegistry" driver is not offered as a provider
    And Claude keeps working

  # Proved by apps/desktop-ljos/shell/tests/hub/provider_settings.rs and
  # apps/mobile-qt/tests/native/tst_ProviderDriversManifest.cpp, which build the
  # form from plugins/acp-registry/plugin.json and check the same fields in the same order.
  @desktop @mobile @plugin-acp-registry @backlog-desktop @backlog-mobile
  Scenario: The ACP registry's Providers form keeps its distribution choice hidden
    Given the MC reports the ACP registry's instance settings from the "acp-registry" package
    When the user opens Settings → Providers
    Then the ACP registry's form shows the fields the package declares, in their order, on the desktop and the phone
