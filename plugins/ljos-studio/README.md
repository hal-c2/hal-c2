# Ljós Studio

Ljós Studio in HAL-C2: Studio's MCP server for agents of every provider that
takes MCP servers on stdio, and a **Studio** page for each project: its
`DESIGN.md` tokens, comment pins and exports, handing the open pins to an agent,
exporting a deck and opening the project in Studio on the MC's machine. Bundled
with every MC, off until turned on. How to use it is in
[docs/user/ljos-studio.md](../../docs/user/ljos-studio.md); what it does, scenario
by scenario, is in
[features/plugins/ljos-studio.feature](../../features/plugins/ljos-studio.feature).

It needs Ljós Studio (`studio`) on the MC's machine, and keeps no process or
state of its own: each agent session starts its own `studio --mcp` in the
thread's checkout, and the page starts a short one for each read.

## The package

- `plugin.json`: the name, description, permissions, settings and the page.
- `mc/ljos_studio.ex`: the MC part. `mcp_servers/1` gives each agent session
  Studio's server; `call/3` answers the page.
- `mc/client.ex`: a short MCP session with `studio --mcp` for the page.
- `mc/design.ex`: the tokens of `DESIGN.md` and the exports under `build/`, read
  from the project's folder.
- `ui/StudioPage.qml`: the page. `test/tst_StudioPage.qml` runs it against a
  fake MC part.

The MC scenarios run against a fake `studio`
(`apps/server-ex/test/support/fake_studio.py`).
