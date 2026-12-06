# Sources:
#   packages/contracts/src/plugin.ts (PluginSettingField, PluginManifest.provider, PluginEntry.provider)
#   packages/contracts/src/settings.ts (providers and providerInstances decode as open records)
#   packages/contracts/src/server.ts (ServerProvider.instanceSettings)
#   apps/server-ex/lib/hal_c2/plugins/provider_settings.ex (manifest field shape and validation)
#   apps/server-ex/lib/hal_c2/plugins/bundled.ex (Codex, Claude and Grok declare their fields)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (plugin.json provider contribution)
#   apps/server-ex/lib/hal_c2/settings.ex (validate/1 checks instance config against the manifest)
#   plugins/grok/plugin.json, plugins/grok/mc/grok.ex
#   apps/desktop-ljos/shell/src/provider/drivers.rs (static table is only a fallback)
#   apps/mobile-qt/src/native/ProviderDrivers.cpp (static table is only a fallback)
#
# The MC scenarios run from apps/server-ex with
#   mise exec -- mix features plugins/provider-manifest-settings.feature

Feature: Provider instance settings come from the provider plugin's manifest
  A provider plugin declares the settings its instances need in its manifest, as
  plugin setting fields with the form hints a settings page needs. The MC checks
  saved instance settings against that declaration, and clients build the
  Providers form from it. Core holds no per-driver settings schema, so a provider
  HAL-C2 has never heard of still gets a form, and settings saved before this
  change keep decoding as they were written.

  Background:
    Given a connected environment with the project "shop"

  @mc
  Scenario: A provider plugin declares its instance settings with form hints
    Given the provider plugin "acme" declares a binary path with a placeholder, a secret API key, and a sign-in method choice
    When the user adds an "acme" instance
    Then the instance settings shown for "acme" carry the placeholder, the secret, the choices and their order

  @mc
  Scenario: The MC refuses instance settings the manifest cannot take
    Given the provider plugin "acme" declares a binary path with a placeholder, a secret API key, and a sign-in method choice
    When the user saves an "acme" instance whose sign-in method is not one of the choices
    Then the save is refused naming the setting
    And the saved settings are as they were

  @mc
  Scenario: The MC refuses an instance setting of the wrong kind
    Given the provider plugin "acme" declares a binary path with a placeholder, a secret API key, and a sign-in method choice
    When the user saves an "acme" instance whose binary path is a number
    Then the save is refused naming the setting
    And the saved settings are as they were

  @mc
  Scenario: A held value the manifest refuses holds no other change back
    Given the provider plugin "acme" declares a binary path with a placeholder, a secret API key, and a sign-in method choice
    And an "acme" instance was saved before the manifest offered its sign-in methods, with one it does not offer
    When the user changes an unrelated setting
    Then the save succeeds
    And the held sign-in method is still in the saved settings

  @mc
  Scenario: Instance settings the manifest does not declare are kept
    Given the provider plugin "acme" declares a binary path with a placeholder, a secret API key, and a sign-in method choice
    When the user saves an "acme" instance with a setting from a newer plugin version
    Then the save succeeds
    And the newer setting is still in the saved settings

  @mc
  Scenario: Settings saved before manifest fields still decode unchanged
    Given settings saved with a Grok binary path and a Claude auto-compact window
    When the MC reads those settings
    Then the Grok binary path and the Claude auto-compact window are as saved

  @mc
  Scenario: Codex and Claude declare their instance settings in their bundled manifests
    When the user opens the Providers settings
    Then Codex asks for its binary path, homes and launch arguments from its manifest
    And Claude asks for its binary path, home, auto-compact window and launch arguments from its manifest

  @mc @plugin-grok
  Scenario: Grok is a plugin package whose manifest declares its settings
    Given the bundled plugin package "grok"
    When the user opens the Providers settings
    Then Grok asks for its binary path from the "grok" plugin's manifest

  @mc @plugin-grok
  Scenario: The core works with the Grok plugin absent
    Given an MC with no "grok" plugin
    When the MC starts
    Then the MC is ready
    And Grok is not offered as a provider
    And Claude and Codex are still offered

  @mc @plugin-grok
  Scenario: Turning the Grok plugin off stops offering Grok and nothing else
    Given the bundled plugin package "grok"
    When the user disables the "grok" plugin
    Then Grok is not offered as a provider
    And Claude keeps working

  # Proved by apps/desktop-ljos/shell/tests/hub/provider_settings.rs
  # (manifest fields replace the static driver table for an instance's form).
  @desktop @backlog-desktop
  Scenario: The desktop builds the Providers form from the manifest fields
    Given the MC reports instance settings for Grok from its manifest
    When the user opens Settings → Providers on the desktop
    Then Grok's form shows the fields the manifest declares, in their order

  # The phone shares the desktop's Rust controller, which
  # apps/desktop-ljos/shell/tests/hub/provider_settings.rs proves; it stays
  # backlog until a mobile-ljos step runs it.
  @mobile @backlog-mobile
  Scenario: The phone builds the Providers form from the manifest fields
    Given the MC reports instance settings for Grok from its manifest
    When the user opens Settings → Providers on the phone
    Then Grok's form shows the fields the manifest declares, in their order

  # The TUI has no providerSettings controller yet, so its Providers page is absent;
  # the shared brick renders whatever fields a controller publishes.
  @tui @backlog
  Scenario: The terminal builds the Providers form from the manifest fields
    Given the MC reports instance settings for Grok from its manifest
    When the user opens Settings → Providers in the terminal
    Then Grok's form shows the fields the manifest declares, in their order
