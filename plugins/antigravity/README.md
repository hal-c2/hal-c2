# Antigravity

Runs Google's Antigravity ACP agent from a runtime HAL-C2 installs and
updates for you. Sign in with a Google account, Gemini Enterprise, a Gemini
API key or Agent Platform (Vertex AI). Antigravity is off until you enable it
in Settings → Providers. How to use it is in
[docs/user/antigravity.md](../../docs/user/antigravity.md); what it does, scenario by
scenario, is in
[features/providers/antigravity.feature](../../features/providers/antigravity.feature).

It is a bundled MC plugin package: it ships with HAL-C2, and copying the
folder into an MC's `plugins` folder replaces the bundled copy. Turning it off
takes Antigravity out of every model picker and leaves a configured instance in Settings → Providers marked unavailable; its threads stay readable, and a new turn in one is refused
naming the missing provider.

## The package

- `plugin.json`: the `antigravity` driver it serves, its capabilities, that it
  is off by default, and the settings an instance needs (the sign-in method,
  API key, GCP project and location, and an executable override, with the
  form hints the Providers form renders).
- `mc/antigravity.ex`: the adapter. The ACP engine (`HalC2.Acp`) is core,
  shared by every ACP agent, and so is the managed runtime
  (`HalC2.Acp.Antigravity`) and its sign-in flows; the plugin offers only
  Antigravity's provider entries.
