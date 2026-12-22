# Sources:
#   Clean-room design doc, UN-FR-04/UN-FR-05 (spec.txt): MCP servers registered
#     once instead of inside every provider CLI.
#   docs/user/mcp-connectors.md
#   packages/qml/HalC2/Bricks/McpConnectorsSettings.qml (the shared page)
#   features/mc/orchestration/mcp-connectors.feature (what agents receive)
#   apps/server-ex/lib/hal_c2/mcp/project_config.ex (mcpConnectors.projectConfigs)
#   hal-c2/hal-c2#1941 (repository MCP configs only in trusted workspaces)
#
# The shared QML page and both shells' settings registries ship with the MC
# behaviour; the desktop and mobile feature runners have no steps for the new
# page yet, so these scenarios stay @backlog on their surfaces until that
# coverage lands (hal-c2/hal-c2#1939). The TUI's MCP connectors page lists the
# project servers and edits the user's own connectors.
Feature: Configuring MCP connectors in Settings
  Settings › MCP connectors holds the MCP servers every agent session on the
  selected environments gets. A secret value is typed once and kept by the
  machine; the page afterwards only says that it is set.

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Adding a stdio connector with a secret token
    Given the user opens the MCP connectors settings
    When the user adds a connector named "github" running the command "github-mcp"
    And gives it the variable "TOKEN" marked Secret with a token typed in
    And saves
    Then the connector "github" is listed as on
    And the token's field says a secret is set instead of showing the token
    And the settings the machine holds carry the connector without the token

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Adding an HTTP connector
    Given the user opens the MCP connectors settings
    When the user adds an HTTP connector named "docs" at "https://mcp.example.test/v1"
    And saves
    Then the connector "docs" is listed as on

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Turning a connector off and removing it
    Given a connector "github" in the MCP connectors settings
    When the user turns "github" off
    Then "github" is listed as off
    When the user removes "github"
    Then no connector "github" is listed

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A connector cannot be saved incomplete or under HAL-C2's name
    Given the user opens the MCP connectors settings
    When the user adds a connector named "hal-c2"
    Then the page says what is missing and will not save it

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Turning a connector off for one project
    Given a connector "github" in the MCP connectors settings
    And the user is editing one project's settings
    When the user turns "github" off for the project
    Then "github" is off for that project and still on for the environment

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Turning a connector off while another one is incomplete
    Given connectors "github" and "docs" in the MCP connectors settings
    And the user has added a connector that is not complete yet
    When the user turns "github" off
    Then "github" stays off after the settings reload
    And the incomplete connector is still there to finish

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A save the machine refuses keeps the edits
    Given a connector "github" in the MCP connectors settings
    When the user edits "github" and saves
    And the machine refuses the save
    Then the page says why and still shows the edits

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Giving a secret a new value saves like any other edit
    Given a connector "github" in the MCP connectors settings with a secret token
    When the user types a new token and saves
    Then the token's field says a secret is set instead of showing the new token
    And there is nothing left to save

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: Switching environments drops unsaved edits
    Given a connector "github" in the MCP connectors settings
    And the user has edited "github" without saving
    When the user switches settings to another environment
    Then the page shows that environment's connectors without the edits

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: An argument with spaces stays one argument
    Given a connector "files" in the MCP connectors settings
    When the user gives it the arguments --root "/home/me/My Projects"
    And saves
    Then the connector runs with the two arguments "--root" and "/home/me/My Projects"

  # A project's own .mcp.json is the project's, not the user's: the page lists
  # its servers so the user can see what agents in that project get, and
  # edits them in the file, not here.
  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A trusted project's .mcp.json servers are listed read-only
    Given project "Shop" is trusted and its .mcp.json has a server "lint"
    When the user opens the MCP connectors settings
    Then the server "lint" is listed under "Shop" from ".mcp.json"
    And it cannot be edited, turned off or removed on the page

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: An untrusted project's .mcp.json is shown as not loaded
    Given project "Shop" is not trusted and has a .mcp.json
    When the user opens the MCP connectors settings
    Then "Shop" says its .mcp.json is not loaded because the project is not trusted

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A project server the user's connector overrides says so
    Given a connector "github" in the MCP connectors settings
    And project "Shop" is trusted and its .mcp.json has a server "github"
    When the user opens the MCP connectors settings
    Then the project's "github" says the user's connector is used instead

  @desktop @mobile @backlog-desktop @backlog-mobile
  Scenario: A malformed .mcp.json shows its error
    Given project "Shop" is trusted and its .mcp.json is not valid JSON
    When the user opens the MCP connectors settings
    Then "Shop" shows that its .mcp.json could not be read, and why

  @tui @priority-low
  Scenario: Seeing project MCP servers from the terminal client
    Given the user opens settings in the terminal client
    Then the servers each trusted project's .mcp.json adds are listed

  @tui @priority-low
  Scenario: Configuring MCP connectors from the terminal client
    Given the user opens settings in the terminal client
    Then the MCP connectors can be added, edited, turned off and removed
