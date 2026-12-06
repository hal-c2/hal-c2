# Grok

Runs the local [Grok](https://x.ai) CLI (`grok agent stdio`) as an ACP agent.
Sign-in stays with the Grok CLI (`grok login`), or with an xAI API key in the
instance's environment. Grok is off until you enable it in Settings →
Providers, and only offered where the `grok` command is installed. How to use
it is in [docs/user/grok.md](../../docs/user/grok.md); what it does, scenario
by scenario, is in
[features/providers/grok.feature](../../features/providers/grok.feature).

It is a bundled MC plugin package: it ships with HAL-C2, and copying the
folder into an MC's `plugins` folder replaces the bundled copy (how the Grok
adapter is updated without a new MC version). Turning it off takes Grok out
of Settings → Providers and out of every model picker; its threads stay
readable, and a new turn in one is refused naming the missing provider.

## The package

- `plugin.json`: the `grok` driver it serves, its capabilities, that it is
  off by default, and the settings an instance needs (the Grok binary path,
  with the form hints the Providers form renders).
- `mc/grok.ex`: the adapter. The ACP engine (`HalC2.Acp`) is core, shared by
  every ACP agent, Grok's own corners included; the plugin delegates turns to
  it and offers only Grok's provider entries.

## Following this move

Antigravity, Pi, Muse, OpenCode, Cursor and the ACP registry move the same
way (wave 2 of the plugin moves): copy this package's shape, declare the
driver's fields in its `plugin.json`, delete the driver's entry from the
bundled ACP adapter's `instance_settings_by_driver`, and offer only that
driver's entries. Each notes what it still needs:

- **OpenCode**: its server URL and password fields are declared already; its
  package also owns spawning `opencode serve` and its `variant`/`agent`
  model options.
- **Cursor**: runs the Cursor SDK sidecar (`packages/cursor-acp`) behind ACP;
  the package must ship or locate that sidecar, and its form is the
  `CURSOR_API_KEY` variable rather than instance settings.
- **Antigravity**: its auth-method choice, API key and GCP fields are
  declared already; the package owns the managed runtime download
  (`HalC2.Acp.Antigravity`) and its sign-in flows.
- **Pi**: not ACP — it runs `pi --mode rpc` through `HalC2.Pi`; the package's
  adapter delegates there as Grok's delegates to the ACP runtime, and it
  supports every runtime mode except `auto`.
- **Muse**: not ACP either — its own session protocol in `HalC2.Muse`; same
  delegation shape as Pi, plus `muse login` being the user's own step.
- **ACP registry**: no package per agent; the registry stays the way an agent
  is added without one. Its fields (agent id, executable override, auth
  method) are declared by the bundled ACP adapter until a `plugins/acp-registry`
  package owns the catalog and distribution installs.
