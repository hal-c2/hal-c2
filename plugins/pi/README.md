# Pi

Runs the [Pi](https://pi.dev) coding agent you install yourself, in its RPC
mode (`pi --mode rpc`). Sign-in and API keys stay with Pi. Pi is off until
you enable it in Settings → Providers. How to use it is in
[docs/user/pi.md](../../docs/user/pi.md); what it does, scenario by
scenario, is in
[features/providers/pi.feature](../../features/providers/pi.feature).

It is a bundled MC plugin package: it ships with HAL-C2, and copying the
folder into an MC's `plugins` folder replaces the bundled copy. Turning it off
takes Pi out of every model picker and leaves a configured instance in Settings → Providers marked unavailable; its threads stay readable, and a new turn in one is refused
naming the missing provider.

## The package

- `plugin.json`: the `pi` driver it serves, its capabilities, that it is off
  by default, and the settings an instance needs (the Pi binary path and
  launch arguments).
- `mc/pi.ex`: the adapter. Pi's RPC protocol (`HalC2.Pi`) is core, beside the
  ACP engine; the plugin offers only Pi's provider entries.
