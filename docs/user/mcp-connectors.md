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

## A project's `.mcp.json`

A repository can carry its own MCP servers in a `.mcp.json` at its root (the
`mcpServers` format Claude Code uses). HAL-C2 reads it only once you trust the
project, and an agent session picks it up when it starts; trusting or
distrusting a project restarts its sessions. A `${VAR}` in the file is filled
from the project's environment (the project setting that loads mise, direnv or
a `.env` file), never from the machine's secrets; a server whose variable is
not set is left out. A connector of yours with the same name wins.

**Settings > MCP connectors** lists each project's servers read-only, under
**From projects**, with a project that is not trusted shown as not loaded and
a file that does not parse shown with its error.
