# {{appName}} — Business Intelligence

Built with the HAL-C2 **Business Intelligence** template (`{{templateId}}` v{{templateVersion}}).

## Stack & Options

- **Backend & Domain**: Elixir/OTP + Ash Framework (`{{appSnake}}`, module `{{appModule}}`)
- **UI Target**: `{{option.surface}}` (Ljós UI / `ljos-web` + `Ljos.Components`)
- **Charts**: `Ljos.Charts` (`https://github.com/hal-c2/ljos-charts`)
- **Storage**: `{{option.database}}`

## Core Architecture

- Model `DataSource`, `Dataset`, `Metric`, `Dashboard`, and `Widget` as Ash resources with explicit policies.
- Keep query adapters strictly read-only and parameterized; validate CSV/JSON schemas on ingest.
- Use `Ljos.Charts` (`import Ljos.Charts`) for KPI cards, time series, bar/funnel charts, and drill-downs so views work across native Ljós and `ljos-web`.
- Run `mise run check` after every change.
