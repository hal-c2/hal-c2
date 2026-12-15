# Sources:
#   packages/contracts/src/plugin.ts (PluginSlotContribution: a part for one of the shell's named slots)
#   packages/qml/HalC2/Bricks/RightPanel.qml (the thread.sidePanel slot under the panel's tabs)
#   packages/qml/HalC2/Bricks/PluginSlot.qml (a named place plugins contribute to, given slotData)
#   features/plugins/plugin-contributions.feature (pages, sidebar sections and the other named places)
#   features/plugins/devices.feature (the first part in this slot)
#   packages/qml/HalC2/Bricks/PluginPart.qml (an MC plugin's part, sized by its place)

Feature: The thread side-panel slot
  A thread's side panel has a named place, `thread.sidePanel`, that running
  plugins contribute parts to. Each part is given the thread the panel is
  shown for. The panel looks and works as before when no plugin adds
  anything, and a part leaves with its plugin.

  Background:
    Given an environment whose MC runs the plugin "devices"

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A plugin part shows in a thread's side panel
    Given "devices" contributes to "thread.sidePanel"
    When the user opens a thread's side panel
    Then the plugin's part is shown in the panel
    And the part is given the thread it is shown for

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: There is no trace of the slot while no plugin adds a part
    Given no running plugin contributes to "thread.sidePanel"
    When the user opens a thread's side panel
    Then the panel shows only its tabs

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Disabling the plugin removes its part
    Given "devices" contributes to "thread.sidePanel"
    And the user is looking at its part in a thread's side panel
    When the user disables "devices"
    Then the part is gone
    And the panel keeps showing the thread's tabs

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Two plugins' parts stack in contribution order
    Given "devices" and another running plugin both contribute to "thread.sidePanel"
    When the user opens a thread's side panel
    Then both parts are shown, in the order they declared

  # Proved for now by apps/desktop/shell/tests/hub/plugin_part.rs (the part
  # takes the panel's width); no desktop step loads an MC plugin into the
  # slot yet.
  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A part is shown whole in the panel
    Given "devices" contributes to "thread.sidePanel"
    When the user opens a thread's side panel
    Then the user can read the part's content and use its Refresh action, none of it clipped
