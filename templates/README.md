# HAL-C2 App Templates

App templates give anyone — including people with no software development
background — a fast, reliable starting point for building real applications in
HAL-C2. Each template bundles:

- A **stack and architecture** (`template.json` + `files/AGENTS.md`) so the agent
  builds with proven tools instead of guessing.
- A **`mise.toml` environment** with pinned tool versions, canonical tasks
  (`setup`, `check`, `test`, `dev`), and declarative `[skills]` fetched via
  `mise skills sync`.
- **Starter files** (`files/`) interpolated with the app's name, module name,
  and chosen template options.
- **Guided prompts** that combine the template's best practices with the user's
  plain-language description of what they want to build.

## Package layout

A template package is a directory named after its `id` (slug: lowercase letters,
digits, dashes):

```text
my-template/
  template.json        # required manifest (schemaVersion: 1)
  assets/
    icon.svg           # optional SVG or PNG icon
  files/               # optional starter files copied into the new app
    mise.toml
    AGENTS.md
    hal-c2.json
    ...
```

A template can also be a single `template.json` with no `files/` folder: when
`files/mise.toml` or `files/AGENTS.md` is absent, HAL-C2 generates them from
`manifest.mise` and `manifest.instructions`.

## Template variables

UTF-8 text files under `files/` support placeholder substitution:

- `{{appName}}` — display name (e.g. `Budget Buddy`)
- `{{appSlug}}` — kebab-case slug (e.g. `budget-buddy`)
- `{{appSnake}}` — snake_case identifier (e.g. `budget_buddy`)
- `{{appModule}}` — PascalCase Elixir module name (e.g. `BudgetBuddy`)
- `{{templateId}}`, `{{templateName}}`, `{{templateVersion}}`
- `{{option.<key>}}` — value of any option declared in `template.json`
- `{{option.<key>.label}}` — display label of the selected option value
- `{{option.<key>.instructions}}` — active instruction snippet for that option
- `{{optionInstructions}}` — formatted Markdown block of all active option
  instructions (if not referenced in `files/AGENTS.md`, HAL-C2 appends a
  `## Selected Configuration & Provider Instructions` section automatically)

## Conditional option instructions, tools, and skills

Options (such as `cloud-provider`) can attach `instructions` (plus
`instructionsWhenFalse` for booleans), `miseTools`, and `skills` to choices or
toggles. When selected, HAL-C2 merges the extra tools/skills into `mise.toml`
and injects the tailored instructions into both `AGENTS.md` and the starter
prompt.

## Installing third-party templates

Zip a single template directory (`my-template/template.json` at the archive
root) and install it through HAL-C2's App Templates dialog (from a URL or zip)
or place the folder directly under `<HAL-C2 data dir>/templates/<id>/` and run
a rescan.
