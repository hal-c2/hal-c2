# OpenCode

Runs the [OpenCode](https://opencode.ai) you install yourself (`opencode
acp`), with a server HAL-C2 spawns when needed or one you name. Sign-in stays
with `opencode auth login`. OpenCode is off until you enable it in Settings ›
Providers. How to use it is in
[docs/user/opencode.md](../../docs/user/opencode.md); what it does, scenario by
scenario, is in
[features/providers/opencode.feature](../../features/providers/opencode.feature).

It is a bundled MC plugin package: it ships with HAL-C2, and copying the
folder into an MC's `plugins` folder replaces the bundled copy. Turning it off
takes OpenCode out of every model picker and leaves a configured instance in Settings › Providers marked unavailable; its threads stay readable, and a new turn in one is refused
naming the missing provider.

## The package

- `plugin.json`: the `opencode` driver it serves, its capabilities, that it
  is off by default, and the settings an instance needs (the binary path, a
  server URL and the server password, which the MC keeps in its secret
  store).
- `mc/opencode.ex`: the adapter. The ACP engine (`HalC2.Acp`) is core, shared
  by every ACP agent, and so are OpenCode's own corners there (its server,
  model variants and rewind); the plugin offers only OpenCode's provider
  entries.
- `mc/usage.ex`: OpenCode's own history, read from its databases for the usage
  page.
