# {{appName}} (HAL-C2 Plugin)

Built with the HAL-C2 **Plugin** template (`{{templateId}}` v{{templateVersion}}).

## Layout

- `plugin.json` — plugin manifest (`id: "{{appSlug}}"`, `apiVersion: 1`, `permissions`, `settings`, `contributes`)
- `mc/plugin.ex` — Elixir MC extension module implementing `@behaviour HalC2.Plugins.Extension` (`call/3`, optional `handle_event/2`, `agent_tools/1`, `observe/2`); MC compiles `mc/*.ex` automatically
- `ui/Page.qml` — Ljós/QML UI page using `PluginContext`
- `mise.toml` — toolchain pins, tasks, and agent skills

## Commands

- `mise run setup` — install tools and sync skills
- `mise run check` — validate `plugin.json` and check plugin code
- `mise run package` — build a zip wrapped in a top-level `{{appSlug}}/` directory for installation in HAL-C2

## Guidelines

1. Request only the minimal HAL-C2 `permissions` needed and give clear user-facing `reason` strings.
2. Keep UI state synchronized with the MC via `PluginContext.call/2` and `PluginContext.watch/1`.
3. Follow the synced skills in `.agents/skills/` and keep `mise run check` passing.
