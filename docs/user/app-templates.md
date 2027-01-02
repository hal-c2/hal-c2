# App Templates

App Templates let anyone create a new software project in HAL-C2 by picking a
ready-made foundation and describing what they want to build in plain language.

Every template bundles:

- **A curated stack** — by default Elixir, Ash (when data modeling is needed),
  and Ljós (`ljos-ui`, `ljos-web`, `ljos-components`, `ljos-charts`,
  `ljos-office`, `ljos_webrtc`).
- **Reproducible tooling with `mise`** — every generated app includes a
  `mise.toml` pinning Erlang, Elixir, Rust, and task commands (`mise run dev`,
  `mise run test`, `mise run check`, `mise run setup`) plus `[skills]` entries
  synced automatically via `mise skills sync`.
- **Agent skills** — proven engineering workflows such as
  `github:olafura/skills` (`make-it-right`, `harden`, `maintain`) and
  `github:hal-c2/ljos-ui`.
- **Project instructions** — pre-written `AGENTS.md` and `CLAUDE.md` files that
  tell the coding agent how the stack works, how to verify its work, and what
  you asked it to build, saving tokens and avoiding false starts.

## Bundled templates

HAL-C2 ships with seven starter templates:

| Template                  | ID                      | Default stack                                            | Good for                                                                         |
| ------------------------- | ----------------------- | -------------------------------------------------------- | -------------------------------------------------------------------------------- |
| **Desktop App**           | `desktop-app`           | Elixir + Ljós UI (`ljos-ui`, `ljos-components`) + `mise` | Native desktop utilities, productivity tools, local-first apps                   |
| **Web App**               | `web-app`               | Elixir + Ash + `ljos-web` + `mise`                       | Browser apps, portals, CRUD tools, dashboards                                    |
| **HAL-C2 Plugin**         | `hal-c2-plugin`         | HAL-C2 Plugin Manifest + Elixir / QML + `mise`           | Extending HAL-C2 with custom sidebar cards, status widgets, or backend handlers  |
| **Business Intelligence** | `business-intelligence` | Elixir + Ash + `ljos-charts` + Ljós UI + `mise`          | KPI dashboards, metrics pipelines, drill-down analytics                          |
| **Finance & Accounting**  | `finance`               | Elixir + Ash + `ljos-office` + `ljos-charts` + `mise`    | Bookkeeping, double-entry ledgers, invoicing, budgets, spreadsheet/PDF reporting |
| **Communications**        | `communications`        | Elixir + Ash + PubSub + Ljós UI + `mise`                 | Team chat, channels, threads, presence, notifications                            |
| **Video Chat**            | `video-chat`            | Elixir + Ash + `ljos_webrtc` + Ljós UI + `mise`          | Peer-to-peer or room-based video/audio calls and screen sharing                  |

## Create an app from a template

### Desktop

1. Click **New app from template** on the home screen, open the **Add project**
   menu and pick **New app from template**, or open the Command Palette and run
   **New app from template**.
2. Filter by category or search, then select a template to inspect its stack,
   `mise` tools, and included skills.
3. Choose any template options — including whether you have a **cloud provider
   subscription** (`None`, `Fly.io`, `AWS`, `Google Cloud`, `Azure`, `Hetzner
   Cloud`, or `Cloudflare`) as well as options like Ash Framework or SQLite vs
   PostgreSQL. Picking a cloud provider automatically injects provider-specific
   deployment, secret-management, backup, or WebRTC TURN instructions into the
   generated `AGENTS.md` and starter prompt, and adds relevant CLI tools (such
   as `flyctl`, `awscli`, or `hcloud`) to `mise.toml`.
4. Enter an **App name** and describe **What you want to build** in plain
   language.
5. Click **Create App**. HAL-C2 creates the project folder, writes the template
   files (`mise.toml`, `AGENTS.md`, `CLAUDE.md`, starter sources), runs
   `mise skills sync` if `mise` is available, initializes git, registers the
   project, and opens a new thread draft pre-filled with your combined build
   prompt ready to send.

### Mobile

Open the **More** (`⋯`) menu on the home screen and tap **New app from
template**, pick a template, configure any options (including cloud provider),
fill in the name and build description, and tap **Create App**.

### Terminal (TUI)

Open **Add project** (or run **New app from template** from the command
palette), pick **New app from template**, choose a template, configure any
template options (such as your cloud provider subscription) or select
**Continue →**, enter the app name, enter your build instructions, and press
**Enter**. The new project opens in a draft thread with the initial build prompt
already filled in the composer.

## Install third-party templates

Like plugins, anyone can share a template package as a `.zip` archive or folder.

- **From the Desktop UI**: Click **Install from URL** in the App Templates
  catalog, paste an `https://` URL to a `.zip` template archive, and click
  **Install**. Unsigned remote packages prompt for explicit confirmation before
  installing.
- **From disk**: Drop an unpacked template folder (containing `template.json`)
  into `<data-dir>/templates/<template-id>/` and click **Refresh** (or call
  `templates.rescan`).

Installed user templates are stored in `<data-dir>/templates/<template-id>/`.
If an installed template has the same `id` as a bundled template and a higher
semantic version (`version`), the installed version takes precedence. Clicking
**Uninstall** removes a user-installed template (and restores the bundled
version if one exists). For safety, automatic `mise trust` / `mise install`
bootstrap runs only for bundled templates; for user-installed templates, review
the generated `mise.toml` and run `mise trust && mise install` manually.

## Author a template package

A template package is a directory (or `.zip` containing a single directory) with
a `template.json` manifest and an optional `files/` directory:

```text
my-template/
  template.json
  assets/
    icon.svg
  files/
    mise.toml
    AGENTS.md
    CLAUDE.md
    ...
```

### `template.json`

```json
{
  "schemaVersion": 1,
  "id": "my-starter",
  "name": "My Starter",
  "version": "1.0.0",
  "description": "Short summary shown in the catalog.",
  "category": "web",
  "tags": ["elixir", "ljos", "mise"],
  "stack": {
    "summary": "Elixir + Ash + Ljós + mise",
    "runtime": "Elixir",
    "framework": "Ash",
    "ui": "Ljós UI",
    "libraries": ["ash_sqlite"]
  },
  "mise": {
    "tools": {
      "elixir": "1.18",
      "erlang": "27"
    },
    "tasks": {
      "dev": "mix run --no-halt",
      "test": "mix test"
    },
    "skills": {
      "make-it-right": "github:olafura/skills#make-it-right",
      "harden": "github:olafura/skills#harden",
      "ljos-ui": "github:hal-c2/ljos-ui"
    }
  },
  "options": [
    {
      "key": "include-ash",
      "label": "Include Ash Framework",
      "type": "boolean",
      "default": true,
      "instructions": "Model domain data as Ash resources with explicit actions and policies.",
      "instructionsWhenFalse": "Use plain Elixir contexts without Ash."
    },
    {
      "key": "cloud-provider",
      "label": "Cloud provider subscription",
      "description": "Pick a cloud provider you already subscribe to for tailored deployment guidance.",
      "type": "choice",
      "default": "none",
      "choices": [
        {
          "value": "none",
          "label": "None (run locally first)",
          "instructions": "Keep everything local-first with zero required cloud accounts."
        },
        {
          "value": "fly",
          "label": "Fly.io",
          "description": "Deploy on Fly Machines with built-in TLS",
          "instructions": "Add a Dockerfile, fly.toml, health check endpoint, and runtime.exs reading secrets from env vars.",
          "miseTools": { "flyctl": "latest" },
          "skills": {}
        }
      ]
    }
  ],
  "instructions": {
    "system": "High-level architecture rules injected into the starter prompt.",
    "promptPlaceholder": "Describe the app you want to build..."
  }
}
```

### Option-driven instructions, tools, and skills

Template options can conditionally tailor the generated project:

- **`choice` options**: each choice in `choices` may declare `description`,
  `instructions`, `miseTools`, and `skills`.
- **`boolean` options**: may declare `instructions` (applied when `true`),
  `instructionsWhenFalse` (applied when `false`), `miseTools`, and `skills`
  (added when `true`).
- **`text` options**: may declare `instructions` (applied when non-empty;
  supports `{{value}}` inside the instruction text).

When an app is scaffolded, HAL-C2:

1. Merges any `miseTools` and `skills` from active options into `mise.toml`.
2. Includes the active option instructions in the returned starter prompt under
   `## Configuration & Provider Instructions`.
3. Appends a `## Selected Configuration & Provider Instructions` section to
   `AGENTS.md` automatically (unless your `files/AGENTS.md` already places
   `{{optionInstructions}}` explicitly).

### File interpolation

Any UTF-8 text file under `files/` can use `{{variable}}` placeholders,
replaced automatically when an app is created. Inside double-quoted string
literals in `.json`, `.qml`, `.ljos`, `.js`, `.ts`, `.ex`, and `.exs` files,
placeholders are escaped for double-quoted string contents (use double quotes
rather than single quotes when embedding placeholders in strings):

- `{{appName}}` — Human-readable app name (for example `Acme Ledger`)
- `{{appSlug}}` — Filesystem/URL slug (`acme-ledger`)
- `{{appSnake}}` — Elixir OTP app name (`acme_ledger`)
- `{{appModule}}` — Elixir module name (`AcmeLedger`)
- `{{templateId}}`, `{{templateName}}`, `{{templateVersion}}`
- `{{option.<key>}}` — Selected value of each declared template option
- `{{option.<key>.label}}` — Human-readable label of the selected option value
- `{{option.<key>.instructions}}` — Active instruction text for that option
- `{{optionInstructions}}` — Formatted Markdown block of all active option
  instructions

Templates cannot write files outside the target app folder (`..` and absolute
paths are rejected during validation and scaffolding).
