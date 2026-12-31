# {{appName}} — Finance & Accounting

Built with the HAL-C2 **Finance** template (`{{templateId}}` v{{templateVersion}}).

## Stack & Options

- **Backend & Ledger**: Elixir/OTP + Ash Framework + `Decimal` (`{{appSnake}}`, module `{{appModule}}`)
- **UI Target**: `{{option.surface}}` (Ljós UI / `ljos-web` + `Ljos.Components` + `Ljos.Charts`)
- **Office & Spreadsheets**: `ljos-office` (`https://github.com/hal-c2/ljos-office`) enabled = `{{option.include-office}}`

## Financial Invariants (Non-Negotiable)

1. **Exact arithmetic only**: Represent all money as integer minor units or `Decimal` paired with an ISO-4217 currency code. Never use IEEE-754 floats for currency.
2. **Balanced double-entry ledger**: Every posted journal entry must sum to zero per currency (`sum(debits) == sum(credits)`).
3. **Immutable audit trail**: Posted entries are never edited or deleted; corrections are recorded as explicit reversing/adjusting entries.
4. **Office integration**: When `include-office` is `true`, integrate `hal-c2/ljos-office` (`ljosoffice serve` / `vcl_proto`) for spreadsheet modeling, statements, and ODS/XLSX/PDF export.
5. Verify ledger invariants with property/unit tests under `mise run check`.
