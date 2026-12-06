# Muse Code

Runs the Muse Code you install yourself over its own session protocol. Sign
in with `muse login` on the machine that runs it. Muse Code is off until you
enable it in Settings → Providers. How to use it is in
[docs/user/muse.md](../../docs/user/muse.md); what it does, scenario by
scenario, is in
[features/providers/muse.feature](../../features/providers/muse.feature).

It is a bundled MC plugin package: it ships with HAL-C2, and copying the
folder into an MC's `plugins` folder replaces the bundled copy. Turning it off
takes Muse Code out of every model picker and leaves a configured instance in Settings → Providers marked unavailable; its threads stay readable, and a new turn in one is refused
naming the missing provider.

## The package

- `plugin.json`: the `muse` driver it serves, its capabilities, that it is
  off by default, and the settings an instance needs (the Muse Code binary
  path).
- `mc/muse.ex`: the adapter. Muse's session protocol (`HalC2.Muse`) is core,
  beside the ACP engine; the plugin offers only Muse Code's provider
  entries.
