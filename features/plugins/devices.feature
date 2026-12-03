# Sources:
#   plugins/devices/plugin.json (the bundled package, its settings, the upgrade migration, the side-panel part)
#   plugins/devices/mc/devices.ex (the side-panel part's calls, answered from the MC's device hub service)
#   plugins/devices/ui/DeviceSidePanel.qml (the picker in the thread.sidePanel slot)
#   apps/server-ex/priv/bundled-plugins.txt (devices ships with every MC)
#   apps/server-ex/lib/hal_c2/devices.ex (the hub reads the plugin's settings; device.configure writes them)
#   apps/server-ex/test/steps/plugins/devices_steps.exs (these scenarios against the real package)
#   features/connections/device-hub.feature (the hub, the panel and the agent tools as @plugin-devices)
#   features/plugins/side-panel-slot.feature (the slot this plugin's part fills)
#   docs/user/devices.md

@plugin-devices
Feature: Devices as a bundled plugin
  The simulators and emulators beside a thread are the Devices plugin's, not
  core's. It ships with every MC, is off until turned on, and takes over the
  old device settings on the first start that has it, so nobody loses the
  feature on upgrade. The MC and its clients work with it absent: no hub is
  installed or started, no device tools are offered, and no Device panel or
  side-panel part is shown.

  Background:
    Given an MC with a plugins directory
    And the MC ships the bundled Devices plugin

  @mc
  Scenario: The plugin ships with the MC and stays off until turned on
    When the MC starts
    Then "devices" is listed as bundled
    And "devices" stays disabled
    And no device tools are installed or started

  @mc
  Scenario: A user who had device support on gets the plugin on, with its settings
    Given the old device settings have support on and the panel setup done
    When the MC starts
    Then "devices" is running
    And the Devices plugin's settings hold the hub on and the panel setup done
    And the settings no longer hold the old device keys

  @mc
  Scenario: A user who had agent device access on keeps it, with what it already exercised
    Given the old device settings have support and agent access on
    When the MC starts
    Then "devices" is running and can offer tools to agents
    And the Devices plugin's settings hold agent access on
    And the settings no longer hold the old device keys

  @mc
  Scenario: A user who had device support off does not get the plugin on
    Given the old device settings have support off
    When the MC starts
    Then "devices" stays disabled
    And "devices" was granted nothing
    And the settings no longer hold the old device keys

  @mc
  Scenario: Turning the plugin off offers agents no device tools
    Given the MC has started
    And the user turns "devices" on accepting what it asks for
    And the Devices plugin's agent access is on
    When the user disables "devices"
    Then agents have no device access

  # The part is shared QML in the shell's side-panel slot; the desktop and
  # phone runners do not run this file yet, so the QML test in
  # plugins/devices/test proves the part there.
  @backlog @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: The plugin's part picks a device for the thread
    Given the Devices plugin is running and the hub is on
    When the user opens a thread's side panel
    Then the plugin's part lists this machine's devices
    And opening one records it in the thread for the Device panel
