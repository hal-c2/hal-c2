# Sources:
#   plugins/snapshot/plugin.json (the bundled Snap Shot package: settings, migration, contributions)
#   plugins/snapshot/mc/snapshot.ex (its MC part: settings checks, the config it publishes)
#   plugins/snapshot/ui/SnapShotSettings.qml (its settings page: setup, the shortcut recorder, cues)
#   apps/server-ex/test/hal_c2/plugins/snapshot_test.exs
#   features/source-control/snap-shot.feature (capturing itself, @plugin-snapshot)
#   features/settings/snap-shot.feature (the settings panel's behaviour, @plugin-snapshot)
#   docs/user/snapshot.md

@plugin-snapshot
Feature: Snap Shot as a bundled plugin
  Snap Shot used to be part of HAL-C2 itself, kept on by the snapShot*
  client settings. It is the bundled "snapshot" plugin now: it ships with
  every MC, holds its switch, shortcut and cues as its own settings, asks
  to hold a global shortcut and attach a capture to the draft, and the
  desktop's native capture is HAL-C2's handler for that shortcut. Nobody
  loses it on upgrade, and HAL-C2 works as before with it off or absent.

  Background:
    Given an MC with a plugins directory
    And the MC ships the bundled snapshot plugin

  @mc
  Scenario: Snap Shot ships bundled and stays off until turned on
    When the MC starts
    Then "snapshot" is listed as bundled
    And "snapshot" stays disabled

  @mc
  Scenario: A user who had Snap Shot on gets it on as a plugin, with what it already used
    Given the settings have Snap Shot on with its shortcut and cues
    When the MC starts
    Then "snapshot" is running and may hold its shortcut and attach to a draft
    And its shortcut and cues are settings of "snapshot"
    And the settings no longer hold the old Snap Shot keys

  @mc
  Scenario: A user who had Snap Shot off gets it off, granted nothing
    Given the settings have Snap Shot off
    When the MC starts
    Then "snapshot" stays disabled
    And "snapshot" was granted nothing
    And the settings no longer hold the old Snap Shot keys

  @mc
  Scenario: A shortcut Snap Shot cannot hold is refused
    Given the MC has started
    When the user turns "snapshot" on accepting what it asks for
    And the user saves a modifier pair Snap Shot does not know
    Then the save is refused with Snap Shot's message

  # The desktop holds the plugin's shortcut only while the plugin runs and
  # capture is on; the desktop runner does not run this file yet, so the
  # snapshot scenarios of source-control/snap-shot.feature (its Background
  # is the plugin on) and the controller's tests named in the pull request
  # prove the capture side there.
  @desktop @backlog-desktop @backlog
  Scenario: With Snap Shot off nothing is held and nothing captures
    Given the snapshot plugin is off
    When the user presses the keys Snap Shot had
    Then nothing is attached
    And HAL-C2 is not brought to the front

  @desktop @mobile @tui @backlog
  Scenario: Snap Shot's settings live in its plugin settings
    When the user opens the settings of "snapshot"
    Then the setup, the shortcut recorder and the capture cues are there
    And there is no SnapShots panel in HAL-C2's own settings
