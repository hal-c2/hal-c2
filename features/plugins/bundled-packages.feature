# Sources:
#   apps/server-ex/lib/hal_c2/plugins/bundled.ex (the bundled plugin packages and their list)
#   apps/server-ex/lib/hal_c2/plugins.ex (packages scanned as bundled, source "bundled", defaults and the upgrade migration)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (defaultEnabled and migration in the manifest)
#   apps/server-ex/lib/hal_c2/plugins/migration.ex (moving old settings keys into a plugin)
#   packages/contracts/src/plugin.ts (PluginManifest defaultEnabled and migration, PluginEntry source)
#   packages/qml/HalC2/Bricks/PluginsSettings.qml (a bundled plugin says it is bundled)

Feature: Bundled plugin packages
  Some plugin packages ship with every MC, the way the bundled provider
  modules do. They are listed as bundled, they can be turned off but not
  removed, and a package or plugin file of the user's with the same id
  replaces one. A bundled package says whether it is on by default (a
  package the user adds cannot turn itself on that way), and
  when a core feature becomes a bundled plugin, it says which old
  settings meant the user used that feature: on the first start that
  has it, it is turned on with exactly the permissions the feature
  already exercised, and the old settings move into its own.

  Background:
    Given an MC with a plugins directory

  @mc
  Scenario: A bundled package ships with the MC
    Given the MC ships the bundled package "clock"
    When the MC starts
    Then "clock" is listed as bundled
    And "clock" is not in the MC's plugins directory

  @mc
  Scenario: A bundled package that is on by default runs without being turned on
    Given the MC ships the bundled package "clock" which is on by default and asks for nothing
    When the MC starts
    Then "clock" is running

  @mc
  Scenario: A bundled package that is not on by default stays off
    Given the MC ships the bundled package "clock" which is not on by default
    When the MC starts
    Then "clock" stays disabled

  @mc
  Scenario: A package that is on by default still waits for what it asks for
    Given the MC ships the bundled package "clock" which is on by default and asks to read threads
    When the MC starts
    Then "clock" waits for approval of what it asks for
    When the user turns "clock" on accepting what it asks for
    Then "clock" is running and can read threads

  @mc
  Scenario: Turning a bundled package off and back on keeps its settings
    Given the MC ships the bundled package "clock" which is on by default and asks for nothing
    And the MC has started
    When the user sets the clock's colour to "red"
    And the user disables "clock"
    Then "clock" stays disabled
    And "clock" stays disabled when the MC restarts
    When the user turns "clock" on accepting what it asks for
    Then "clock" is running
    And the colour is a setting of "clock"

  @mc
  Scenario: A package that does not ship with the MC cannot turn itself on
    Given the plugins directory contains the package "clock" which is on by default and asks for nothing
    When the MC starts
    Then "clock" stays disabled

  @mc
  Scenario: A package in the plugins directory replaces a bundled package
    Given the MC ships the bundled package "clock" at version "1.0.0"
    And the MC has started
    When the plugins directory gains the package "clock" at version "9.0.0" and the MC rescans
    Then "clock" is listed at version "9.0.0" as a package, not bundled

  @mc
  Scenario: Removing the replacement brings the bundled package back
    Given the MC ships the bundled package "clock" at version "1.0.0"
    And the plugins directory contains the package "clock" at version "9.0.0"
    And the MC has started
    When the package "clock" is removed from the plugins directory and the MC rescans
    Then "clock" is listed at version "1.0.0" as bundled

  @mc
  Scenario: A user who used the core feature gets its plugin on, with what it already used
    Given the MC ships the bundled package "clock" which takes over the old setting "clockEnabled" and asks to read threads
    And the settings have "clockEnabled" on and the clock's colour
    When the MC starts
    Then "clock" is running and can read threads
    And the colour is a setting of "clock"
    And the settings no longer hold "clockEnabled" or the clock's colour

  @mc
  Scenario: A user who did not use the core feature does not get its plugin on
    Given the MC ships the bundled package "clock" which takes over the old setting "clockEnabled" and asks to read threads
    And the settings have "clockEnabled" off
    When the MC starts
    Then "clock" stays disabled
    And "clock" was granted nothing
    And the settings no longer hold "clockEnabled" or the clock's colour

  @mc
  Scenario: The migration grants only what the core feature exercised
    Given the MC ships the bundled package "clock" which takes over the old setting "clockEnabled" and asks to read threads and start threads
    And the settings have "clockEnabled" on and the clock's colour
    When the MC starts
    Then "clock" can read threads
    And "clock" waits for approval to start threads

  @mc
  Scenario: A package that does not ship with the MC cannot take settings over
    Given the plugins directory contains the package "clock" which takes over the old setting "clockEnabled"
    And the settings have "clockEnabled" on and the clock's colour
    When the MC starts
    Then "clock" stays disabled
    And the settings still hold "clockEnabled"

  # The card in Settings → Plugins is shared QML (the TUI has no MC plugins
  # page); the desktop and phone runners do not run this file yet, so the
  # QML tests named in the pull request prove it there.
  @backlog @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A bundled plugin says it is bundled and can only be turned off
    Given the MC ships the bundled package "clock"
    When the user opens Settings → Plugins
    Then "clock" is shown as bundled, with no way to remove it
