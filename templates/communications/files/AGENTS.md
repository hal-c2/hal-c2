# {{appName}} — Communications Hub

Built with the HAL-C2 **Communications Hub** template (`{{templateId}}` v{{templateVersion}}).

## Stack & Options

- **Backend & Real-time**: Elixir/OTP (PubSub, Presence, supervised channels) + Ash Framework (`{{appSnake}}`, module `{{appModule}}`)
- **UI Target**: `{{option.surface}}` (Ljós UI / `ljos-web` + `Ljos.Components`)

## Core Architecture

- Model `Workspace`, `Channel`, `Membership`, `Message`, `Reaction`, and `ReadCursor` as Ash resources with explicit membership policies.
- Broadcast new messages, typing indicators, and presence via OTP PubSub; handle reconnects and missed messages via monotonic sequence IDs or timestamps.
- Ensure keyboard accessibility, smooth scrollback, and offline resilience on the UI side.
- Verify every slice with `mise run check`.
