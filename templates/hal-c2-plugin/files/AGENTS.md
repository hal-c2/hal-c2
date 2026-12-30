# {{appName}} (HAL-C2 Plugin)

Built with the HAL-C2 **Plugin** template (`{{templateId}}` v{{templateVersion}}).

## Layout

- `plugin.json` — plugin manifest (`id: "{{appSlug}}"`, `apiVersion: 1`, permissions, settings, UI contributions)
- `mc/plugin.ex` — Elixir MC plugin service (`HalC2.Plugin` callbacks)
- `ui/Page.qml` — Ljós/QML UI page using `PluginContext`
- `mise.toml` — toolchain pins, tasks, and agent skills

## Commands

- `mise run setup` — install tools and sync skills
- `mise run check` — validate `plugin.json` and check plugin code

## Guidelines

1. Request only the minimal HAL-C2 `permissions` needed and give clear user-facing `reason` strings.
2. Keep UI state synchronized with the MC via `PluginContext.call/2` and `PluginContext.watch/1`.
3. Follow the synced skills in `.agents/skills/` and keep `mise run check` passing.
