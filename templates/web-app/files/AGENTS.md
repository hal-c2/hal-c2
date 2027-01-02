# {{appName}}

Built with the HAL-C2 **Web App** template (`{{templateId}}` v{{templateVersion}}).

## Stack & Options

- **Backend**: Elixir/OTP (`{{appSnake}}`, module `{{appModule}}`)
- **Domain layer**: Ash Framework enabled = `{{option.include-ash}}`
- **Database**: `{{option.database}}`
- **Frontend**: `ljos-web` (`https://github.com/hal-c2/ljos-web`) + `Ljos.Components` (`https://github.com/hal-c2/ljos-components`)
- **Environment**: `mise` (`mise.toml`) manages Erlang, Elixir, Node, pnpm, tasks, and agent skills.

## Commands

- `mise run setup` — install tools, sync skills, install deps
- `mise run check` — format, backend tests, and web verification
- `mise run dev` — start the development server

## Engineering Guidelines

1. Follow the synced skills in `.agents/skills/` (`make-it-right`, `harden`, `maintain`, `writing-ljos-dialect`, `reviewing-qml-design`).
2. Author UI components in declarative Ljós (`.ljos`/`.qml`) compiled by `ljos-web` to Solid 2; import `Ljos.Components` for consistent accessible UI primitives.
3. Keep domain rules, validation, and authorization in Elixir / Ash resources — never only in client code.
4. Keep `mise run check` green after every change.
