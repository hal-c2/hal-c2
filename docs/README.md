# HAL-C2 docs

## Using HAL-C2

- [Install HAL-C2](./user/install.md)
- [Messages and context](./user/composer.md)
- [Dictation](./user/dictation.md)
- [Working with threads](./user/thread-sidebar.md)
- [Permission modes](./user/permission-modes.md)
- [Terminal history](./user/terminal.md)
- [Source control](./user/source-control.md)
- [Project settings](./user/project-settings.md)
- [Managed policy](./user/managed-policy.md)
- [Appearance and themes](./user/appearance.md)
- [Tabs in the centre](./user/stage.md)
- [The browser](./user/browser.md)
- [Keyboard shortcuts](./user/keybindings.md)
- [Spaces](./user/spaces.md)
- [Nodes](./user/flows.md)
- [Charts on a page](./user/charts.md)
- [Publishing a page as a site](./user/sites.md)
- [SnapShots](./user/snapshot.md)
- [Browser import](./user/browser-import.md)
- [Devices](./user/devices.md)
- [MCP connectors](./user/mcp-connectors.md)
- [Usage and limits](./user/usage.md)
- [Observability](./user/observability.md)
- [Remote access](./user/remote-access.md)
- [Secret providers](./user/secret-providers.md)
- [Running in the background](./user/background-service.md)
- [Updating HAL-C2](./user/updating.md)
- Provider guides: [Codex](./user/providers-codex.md) · [Claude](./user/providers-claude.md) · [OpenCode](./user/opencode.md) · [Antigravity](./user/antigravity.md) · [Pi](./user/pi.md) · [Muse Code](./user/muse.md)

---

## Working on HAL-C2

Start with the [development runbook](./operations/development.md) and
[contribution policy](../CONTRIBUTING.md).

Internal notes preserve architectural decisions, constraints, and implementation traps that the
source alone does not explain. Most code changes do not need an internal documentation update. Follow the
[documentation rules](../AGENTS.md#documentation) before adding one.

- [Architecture overview](./internals/overview.md)
- [Glossary](./internals/glossary.md)
- [Connection runtime](./internals/connection-runtime.md)
- [Providers](./internals/providers.md)
- [Model classification](./internals/model-manifest.md)
- [Remote environments](./internals/remote.md)
- [Server updates](./internals/server-updates.md)
- [Resource telemetry](./internals/resource-telemetry.md)
- [Environment auth](./internals/environment-auth.md)
- [Assistant citations](./internals/assistant-citations.md)
- [Terminal runtime](./internals/terminal-runtime.md)
- [Devices](./internals/devices.md)

### Runbooks

- [Development and local builds](./operations/development.md)
- [Release](./operations/release.md)
- [Observability](./operations/observability.md)
