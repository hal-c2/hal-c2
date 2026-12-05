# Devices

The iOS Simulators and Android Emulators on the MC's machine, beside a
thread: open one in the thread's Device panel, watch and tap its live screen
while an agent works, and, where you allow it, let agents drive the same
device. How to use it is in
[docs/user/devices.md](../../docs/user/devices.md); what it does, scenario by
scenario, is in
[features/connections/device-hub.feature](../../features/connections/device-hub.feature)
(tagged `@plugin-devices`).

It ships with every MC as a bundled plugin and is off until turned on. A user
who had device support or agent device access on before it became a plugin
gets it on at the first start that has it, with the `agentTools` permission
the old feature already exercised and its settings moved into the plugin's.

## The package

- `plugin.json`: the `agentTools` permission and why, the settings (the hub,
  agent access, the panel's setup flag, SSH hosts kept for the record), the
  upgrade migration from the old core settings, and the side-panel part.
- `mc/devices.ex`: answers the side-panel part from the MC's device hub
  service, which owns discovery, boot and streaming, the `device.*` RPCs and
  the hub proxy the clients' native Device panel renders through. The hub
  reads this plugin's settings and runs only while the hub setting is on.
  The engine itself still lives in the MC because a plugin package cannot
  yet own RPCs, a shape or an HTTP relay generically
  ([#2031](https://github.com/hal-c2/hal-c2/issues/2031) tracks adding that
  and moving the engine here).
- `ui/DeviceSidePanel.qml`: the picker in the shell's `thread.sidePanel`
  slot. The live screen itself is the clients' native Device tab (H.264
  video through the system's FFmpeg, which is never bundled).
- `test/tst_DeviceSidePanel.qml`: the part against a fake MC part; its header
  has the command that runs it.

## What it keeps

The hub (`expo-device-hub`) and the agent driver (`agent-device`) are
installed on first use under the MC home's `tools` folder and run with the
system Node on loopback ports; the agent driver's state is under the MC's
data `device/` folder. Nothing is installed or started while the hub setting
is off.
