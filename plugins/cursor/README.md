# Cursor

Runs [Cursor](https://cursor.com) through the official Cursor SDK
(`@cursor/sdk`), which HAL-C2 starts with Node behind ACP. Sign in from
Settings → Providers, or put `CURSOR_API_KEY` in the instance's environment.
Cursor is off until you enable it in Settings → Providers. How to use it is in
[docs/user/cursor.md](../../docs/user/cursor.md); what it does, scenario by
scenario, is in
[features/providers/cursor.feature](../../features/providers/cursor.feature).

It is a bundled MC plugin package: it ships with HAL-C2, and copying the
folder into an MC's `plugins` folder replaces the bundled copy. Turning it off
takes Cursor out of every model picker and leaves a configured instance in Settings → Providers marked unavailable; its threads stay readable, and a new turn in one is refused
naming the missing provider.

## The package

- `plugin.json`: the `cursor` driver it serves, its capabilities, that it is
  off by default, and the settings an instance keeps (all hidden: Cursor's
  form is its sign-in, not instance fields).
- `mc/cursor.ex`: the adapter. The ACP engine (`HalC2.Acp`) is core, shared by
  every ACP agent, and so is Cursor's SDK sidecar (`packages/cursor-acp`),
  which the engine starts; the plugin offers only Cursor's provider entries.
