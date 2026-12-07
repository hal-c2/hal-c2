# MCP connectors

An MCP connector is an MCP server you configure once on a machine and every
agent session there gets, beside HAL-C2's own tools — a GitHub, Postgres or
browser server, say, without configuring it separately inside each provider
CLI.

Add connectors in **Settings > MCP connectors** for the environment. A
connector is either a command the provider runs (with arguments and
environment variables; quote an argument that holds spaces, as in
`--root "My Projects"`) or an HTTP address (with headers). Mark a value
**Secret** to keep it in the machine's secret store: it is typed once, given
to agents at session start, and never shown in settings again — the field
only says that a secret is set, and typing a new value replaces it.

Connectors join a session when it starts, so an edit applies to sessions
started after it; a running agent keeps the servers it started with. Turn a
connector off for one project in that project's settings scope, without
touching the environment's list. The name `hal-c2` belongs to HAL-C2's own
server and cannot be reused.

Claude, Codex and the ACP agents (OpenCode, Cursor, Grok, Antigravity, Kimi
and registry agents) receive both kinds of connector; an ACP agent receives
an HTTP connector only if it accepts servers over HTTP. Muse receives HTTP
connectors. Pi agents do not receive connectors yet.

A plugin can add a server of its own the same way, such as
[Ljós Studio](ljos-studio.md)'s: it joins every session while the plugin runs
with access to agent tools, a project turns it off like a connector (it is
listed as `plugin:<plugin>:<name>`), and a connector of yours with the same name
takes its place.
