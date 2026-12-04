# Sources:
#   packages/contracts/src/plugin.ts (PluginGlobalShortcut, contributes.globalShortcuts
#     and attachToDraft, the globalShortcuts and drafts:attach permissions)
#   apps/server-ex/lib/hal_c2/plugins/package.ex (the same shapes read from a manifest)
#   plugins/snapshot/plugin.json (the first plugin that contributes one)
#   features/plugins/snapshot.feature

Feature: A plugin can ask for a global shortcut and attach to the draft
  Some plugins work while the user is in another app: a key pressed there
  starts them, and what they make lands in the draft the user is writing.
  A plugin declares both in its manifest, the user grants both as
  permissions, and clients honour them generically — no plugin is a
  special case in the shell. Without such a plugin running, clients hold
  no extra keys and drafts gain no attachments of their own accord.

  Background:
    Given an MC with a plugins directory

  @mc
  Scenario: A contributed global shortcut is listed with the plugin
    Given the MC ships the bundled snapshot plugin
    When the MC starts
    Then "snapshot" is listed as bundled
    And it contributes the global shortcut "capture" and may attach to a draft

  @mc
  Scenario: Holding keys and attaching are granted like any other permission
    Given the MC ships the bundled snapshot plugin
    And the MC has started
    When the user turns "snapshot" on accepting what it asks for
    Then "snapshot" is running and may hold its shortcut and attach to a draft

  # A client that cannot hold the keys (a phone, a terminal) holds nothing
  # and says so in the plugin's settings; one that can holds them only
  # while the plugin runs. No client runner runs this file yet.
  @desktop @mobile @tui @backlog
  Scenario: A client holds a running plugin's shortcut and lets it go with the plugin
    Given the plugin "snapshot" runs and its shortcut is both Shift keys
    When the user is working in a browser with a thread open in HAL-C2
    And the user presses both Shift keys
    Then the plugin's shortcut is dispatched
    When the user disables "snapshot"
    And the user presses both Shift keys again
    Then nothing is dispatched

  @desktop @mobile @tui @backlog
  Scenario: What a plugin makes is attached to the draft, or starts one
    Given the plugin "snapshot" runs and may attach to a draft
    When its shortcut makes an image with no thread open and the current project is "shop"
    Then a new draft in "shop" holds the image
    And the user can remove it before sending

  @desktop @mobile @tui @backlog
  Scenario: With no such plugin, drafts and keys are as before
    Given no running plugin contributes a global shortcut
    When the user presses keys in another app
    Then nothing is attached to any draft
