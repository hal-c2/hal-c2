# Sources:
#   docs/user/app-templates.md
#   packages/contracts/src/template.ts
#   apps/server-ex/lib/hal_c2/templates.ex
#   apps/server-ex/lib/hal_c2/templates/scaffold.ex
#   apps/desktop/shell/src/controllers/templates.rs
#   apps/tui/src/host/addProjectState.ts
@mc @shared @backlog-desktop @backlog-mobile @backlog-tui
Feature: App templates catalog and scaffolding
  Anyone using HAL-C2 — including people with no software development
  background — can pick an app template with a pre-chosen stack, mise
  environment, agent skills, and starter files, describe what they want to
  build, and start a ready-to-work project with a single action. Third-party
  template packages can also be installed and uninstalled safely.

  @mc
  Scenario: Bundled app templates are listed in the catalog
    Given a running mission control
    When the client requests the app template catalog
    Then the catalog lists the bundled app templates:
      | id                    | category       |
      | desktop-app           | desktop        |
      | web-app               | web            |
      | hal-c2-plugin         | plugin         |
      | business-intelligence | business       |
      | finance               | business       |
      | communications        | communications |
      | video-chat            | communications |
    And every bundled app template has status "ready" and a readable icon

  @mc
  Scenario: Creating an app from a template scaffolds files, initializes git, and composes the initial prompt
    Given a running mission control
    When the user creates an app named "Acme Ledger" from template "finance" with prompt "Track invoices and monthly cash flow" and options:
      | key            | value |
      | surface        | web   |
      | include-office | true  |
    Then the new project "Acme Ledger" is registered in mission control
    And its workspace contains a git repository, "mise.toml", "AGENTS.md", "CLAUDE.md", and "README.md"
    And its "AGENTS.md" mentions "Acme Ledger", "AcmeLedger", and "web"
    And the returned initial prompt includes the stack, template guidance, chosen options, and "Track invoices and monthly cash flow"

  @mc
  Scenario: Selecting a cloud provider option injects provider-specific instructions and mise tools
    Given a running mission control
    When the user creates an app named "Skyline Portal" from template "web-app" with prompt "Team booking portal" and options:
      | key            | value |
      | cloud-provider | fly   |
      | include-ash    | true  |
    Then the new project "Skyline Portal" is registered in mission control
    And its "AGENTS.md" mentions "Selected Configuration & Provider Instructions", "Fly.io", and "fly.toml"
    And its "mise.toml" mentions "flyctl"
    And the returned initial prompt mentions "Configuration & Provider Instructions" and "fly.toml"

  @mc
  Scenario: Installing a third-party template package adds it to the catalog
    Given a running mission control
    When the user installs a valid template package zip for "custom-crm" version "0.3.0"
    Then the app template catalog includes "custom-crm" from source "user" at version "0.3.0"

  @mc
  Scenario: Uninstalling a third-party template package removes it from the catalog
    Given a running mission control
    And the user installs a valid template package zip for "custom-crm" version "0.3.0"
    When the user uninstalls template "custom-crm"
    Then the app template catalog does not include "custom-crm"

  @mc
  Scenario: A user template at the same version as a bundled template is passed over
    Given a running mission control
    When the user installs a valid template package zip for "desktop-app" version "1.0.0"
    Then template "desktop-app" remains from source "bundled" with a passedOver notice

  @mc
  Scenario: A user template overrides a bundled template when its version is strictly newer
    Given a running mission control
    When the user installs a valid template package zip for "desktop-app" version "2.0.0"
    Then template "desktop-app" is from source "user" at version "2.0.0" replacing bundled "1.0.0"

  @mc
  Scenario: Uninstalling a user override restores the bundled template
    Given a running mission control
    And the user installs a valid template package zip for "desktop-app" version "2.0.0"
    When the user uninstalls template "desktop-app"
    Then template "desktop-app" returns to source "bundled" at version "1.0.0"

  @mc
  Scenario: Unsafe template packages containing path traversal entries are refused
    Given a running mission control
    When the user installs a template zip containing a path traversal entry
    Then the template install is rejected with tag "TemplateInstallError"

  @mc
  Scenario: Uninstalling a bundled template is refused
    Given a running mission control
    When the user attempts to uninstall bundled template "desktop-app"
    Then the template uninstall is rejected with tag "TemplateBundled"
