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

  # The MC ships the plugin in the @mc scenarios only: the older-MC fallback
  # below is about an MC that does not.
  Background:
    Given an MC with a plugins directory

  @mc
  Scenario: Snap Shot ships bundled and stays off until turned on
    Given the MC ships the bundled snapshot plugin
    When the MC starts
    Then "snapshot" is listed as bundled
    And "snapshot" stays disabled

  @mc
  Scenario: A user who had Snap Shot on gets it on as a plugin, with what it already used
    Given the MC ships the bundled snapshot plugin
    And the settings have Snap Shot on with its shortcut and cues
    When the MC starts
    Then "snapshot" is running and may hold its shortcut and attach to a draft
    And its shortcut and cues are settings of "snapshot"
    And the settings no longer hold the old Snap Shot keys

  @mc
  Scenario: A user who had Snap Shot off gets it off, granted nothing
    Given the MC ships the bundled snapshot plugin
    And the settings have Snap Shot off
    When the MC starts
    Then "snapshot" stays disabled
    And "snapshot" was granted nothing
    And the settings no longer hold the old Snap Shot keys

  @mc
  Scenario: A shortcut Snap Shot cannot hold is refused
    Given the MC ships the bundled snapshot plugin
    And the MC has started
    When the user turns "snapshot" on accepting what it asks for
    And the user saves a modifier pair Snap Shot does not know
    Then the save is refused with Snap Shot's message

  # The desktop runner does not run this file yet. Until it lists the plugin,
  # the controller's own tests prove these on the clients: the desktop's
  # tests/hub/snap_shot.rs and the phone's tst_SnapShotPluginRegression.
  @desktop @mobile @backlog
  Scenario: Capture follows the plugin's settings
    Given the snapshot plugin is running with capture on and a shortcut saved
    When the user presses that shortcut
    Then the window in front is attached to the draft
    And changing a cue on another device changes it here too

  @desktop @mobile @backlog
  Scenario: Snap Shot that was on in the app moves into the plugin
    Given Snap Shot was on in the app's own settings with a shortcut of the user's
    And the MC lists the snapshot plugin, never turned on
    When the app connects
    Then the plugin is turned on with that shortcut and those cues
    And the app's own Snap Shot settings are cleared

  # The MC's settings document holds what was saved on the plugin, without
  # its defaults; the listing cannot tell a saved default from an unsaved one.
  @desktop @mobile @backlog
  Scenario: A setting already saved on the plugin is kept when Snap Shot moves in
    Given Snap Shot was on in the app's own settings with the flash off
    And the MC lists the snapshot plugin, never turned on, with the flash saved on
    When the app connects
    Then the plugin is turned on with the flash on
    And an older listing with the flash off does not turn it off

  @desktop @mobile @backlog
  Scenario: A take-over the MC refuses is tried again a few times
    Given Snap Shot was on in the app's own settings
    And the MC refuses to save the snapshot plugin's settings
    When the app connects
    Then it tries the take-over again a few times, seconds apart, then stops
    And the app's own Snap Shot settings are kept

  @desktop @mobile @backlog
  Scenario: The next listing of the plugin offers a refused take-over again
    Given Snap Shot was on in the app's own settings
    And the app's take-over was refused until it stopped trying
    When the MC lists the snapshot plugin again and takes the save
    Then the plugin is turned on with the app's shortcut and cues
    And the app's own Snap Shot settings are cleared

  # The take-over fills only what the MC holds nothing for (fillMissing), so
  # it never writes over a save made since the app read the settings.
  @desktop @mobile @backlog
  Scenario: The take-over keeps what another device saved meanwhile
    Given Snap Shot was on in the app's own settings with the flash on
    And the MC lists the snapshot plugin, never turned on
    When another device saves the flash off before the take-over reaches the MC
    Then the plugin is turned on with the flash off

  # Every save the MC takes moves the plugin's settings revision on; a
  # listing older than the save's answer does not show it.
  @desktop @mobile @backlog
  Scenario: A listing older than a save does not show through it
    Given the snapshot plugin is running with the flash on
    When the user turns the flash off
    And listings from before the MC took that save arrive after its answer
    Then the flash stays off
    And a later change from another device shows

  @desktop @mobile @backlog
  Scenario: Capture stays off while the MC that listed the plugin is away
    Given Snap Shot was on in the app's own settings
    And the MC lists the snapshot plugin running with capture off
    When the MC goes away
    Then capture stays off
    And nothing is saved to the plugin

  @desktop @mobile @backlog
  Scenario: A setting changed while the take-over is out keeps its new value
    Given Snap Shot is moving into the plugin
    When the user changes the shortcut before the MC answers
    Then the app keeps the new shortcut in its own settings

  @desktop @mobile @backlog
  Scenario: Setup finishes only once the MC keeps the shortcut
    Given the snapshot plugin is running
    When the user finishes setup with a new shortcut
    Then setup stays open until the MC answers
    And if the MC refuses, setup says it couldn't save the shortcut and keeps it to try again

  @desktop @mobile @backlog
  Scenario: Capture saved off on the plugin stays off
    Given Snap Shot was on in the app's own settings
    And the MC lists the snapshot plugin, never turned on, with capture saved off
    When the app connects
    Then the plugin stays off
    And the app's own Snap Shot settings are kept

  @desktop @mobile @backlog
  Scenario: An MC that predates the plugin keeps Snap Shot in the app
    Given an MC that does not list the snapshot plugin
    When the user turns on Snap Shot and chooses a shortcut
    Then capture follows the app's own settings, as before the plugin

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
