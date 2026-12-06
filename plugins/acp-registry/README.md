# ACP Registry

Adds coding agents from the official
[ACP Registry](https://agentclientprotocol.com/get-started/registry) as
providers: HAL-C2 installs the one you pick on the machine that runs it and
runs it over ACP. A registry agent is on once you add it in Settings →
Providers. How to use it is in
[docs/user/acp-registry.md](../../docs/user/acp-registry.md); what it does, scenario by
scenario, is in
[features/providers/acp-registry.feature](../../features/providers/acp-registry.feature).

It is a bundled MC plugin package: it ships with HAL-C2, and copying the
folder into an MC's `plugins` folder replaces the bundled copy. Turning it off
takes every registry agent out of every model picker and leaves the agents you added in Settings → Providers marked unavailable; their threads stay readable, and a new turn in one is refused
naming the missing provider.

## The package

- `plugin.json`: the `acpRegistry` driver it serves, its capabilities, and
  the settings an instance needs (the registry agent ID, an executable
  override and the authentication method; the distribution it installs is
  kept hidden).
- `mc/acp_registry.ex`: the adapter. The ACP engine (`HalC2.Acp`) and the
  registry catalog and installs (`HalC2.Acp.Catalog`) are core, shared by
  every ACP agent; the plugin offers only the registry agents' provider
  entries.
