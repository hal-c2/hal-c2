# {{appName}}

Built with the HAL-C2 **Desktop App** template (`{{templateId}}` v{{templateVersion}}).

## Stack & Options

- **Backend**: Elixir/OTP (`{{appSnake}}`, root module `{{appModule}}`)
- **Domain layer**: Ash Framework enabled = `{{option.include-ash}}`
- **Storage**: `{{option.database}}`
- **UI**: Ljós UI (`https://github.com/hal-c2/ljos-ui`) + `Ljos.Components` (`https://github.com/hal-c2/ljos-components`)
- **Environment**: `mise` (`mise.toml`) manages toolchains, tasks, and agent skills.

## Commands

- `mise run setup` — install tools, sync skills, fetch dependencies
- `mise run check` — verification gate (formatting, ExUnit tests, `ljos check`)
- `mise run test` — run tests
- `mise run dev` — launch live-reloaded Ljós UI (`ui/Main.ljos`)

## Engineering Guidelines

1. Follow the synced skills in `.agents/skills/` (`make-it-right`, `harden`, `maintain`, `building-ljos-apps`, `writing-ljos-dialect`, `reviewing-qml-design`).
2. Keep all toolchain pins and scripts in `mise.toml` so setup stays one command.
3. Model domain rules cleanly in Elixir (and Ash resources/actions when `include-ash` is `true`); keep UI files declarative and accessible.
4. Verify every slice with `mise run check` before finishing.
