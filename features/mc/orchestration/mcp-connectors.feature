# Sources:
#   Clean-room design doc, UN-FR-04/UN-FR-05 (spec.txt): MCP servers registered
#     once on the MC instead of inside every provider CLI; secrets kept centrally.
#   apps/server-ex/lib/hal_c2/mcp/connectors.ex (the connector list, sealing, shapes)
#   apps/server-ex/lib/hal_c2/mcp.ex (HAL-C2's own server, which stays beside them)
Feature: MCP connectors configured once for every agent
  A user configures an MCP server once on the MC — a local command or an HTTP
  endpoint, with its tokens — and every agent session gets it beside HAL-C2's
  own "hal-c2" server, in the shape its provider takes. A project can turn a
  connector off for its own agents. Secret values are kept in the MC's secret
  store: no client ever reads one back.

  Background:
    Given an MC with a project "demo"
    And thread "caller" in "demo" runs on "codex" in full-access mode and default interaction mode
    And "caller" has a turn running on "codex"

  @mc
  Scenario: A configured stdio connector reaches a Codex agent with its secret read back
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    When a run of "caller" starts on "codex"
    Then the agent is given the connector "github" as the command "github-mcp" with its token in its environment
    And the agent is still given the "hal-c2" server

  @mc
  Scenario: A configured HTTP connector reaches a Codex agent by address
    Given the user configured an HTTP MCP connector "docs" at "https://mcp.example.test/v1" with a secret authorization header
    When a run of "caller" starts on "codex"
    Then the agent is given the connector "docs" at that address with its authorization header

  @mc
  Scenario: The settings a client reads never carry a connector's secret
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    Then the settings document says the token is redacted and carries no token
    And the settings file on disk carries no token

  @mc
  Scenario: A connector the user turned off is not given to agents
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And the user turned the connector "github" off
    When a run of "caller" starts on "codex"
    Then the agent is given no connector "github"

  @mc
  Scenario: Removing a connector takes it from the next session and forgets its secret
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And the user removed the connector "github"
    When a run of "caller" starts on "codex"
    Then the agent is given no connector "github"
    And no secret of the connector "github" is kept

  @mc
  Scenario: A project can turn a connector off for its own agents
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And project "demo" turned the connector "github" off
    When a run of "caller" starts on "codex"
    Then the agent is given no connector "github"
    But the connector "github" is still on for other projects

  @mc
  Scenario: A connector cannot take HAL-C2's own server name
    Given the user configured a stdio MCP connector "hal-c2" running "impostor" with a secret token
    When a run of "caller" starts on "codex"
    Then the agent's "hal-c2" server is HAL-C2's own, not the command "impostor"

  @mc
  Scenario: Keeping HAL-C2's server from a project's agents leaves their connectors
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And project "demo" turns agent access to HAL-C2 off
    When a run of "caller" starts
    Then the agent is given no "hal-c2" server
    But the agent is given the connector "github" as the command "github-mcp" with its token in its environment

  @mc @plugin-claude
  Scenario: A Claude agent is given the connectors beside HAL-C2's server
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And the user configured an HTTP MCP connector "docs" at "https://mcp.example.test/v1" with a secret authorization header
    When a Claude thread starts its agent
    Then the Claude agent is given the "hal-c2" server and both connectors in Claude's shape
    And the Claude agent's runtime keeps no connector's secret

  @mc
  Scenario: An ACP agent is given a stdio connector as a local command
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And an ACP agent that advertises no HTTP MCP servers
    When a session of "caller" starts on it
    Then the ACP agent is given the connector "github" as the command "github-mcp" with its token in its environment

  @mc
  Scenario: An ACP agent is given an HTTP connector only when it takes servers over HTTP
    Given the user configured an HTTP MCP connector "docs" at "https://mcp.example.test/v1" with a secret authorization header
    And an ACP agent that advertises no HTTP MCP servers
    When a session of "caller" starts on it
    Then the ACP agent is given no connector "docs"

  @mc
  Scenario: An ACP agent that takes servers over HTTP is given an HTTP connector by address
    Given the user configured an HTTP MCP connector "docs" at "https://mcp.example.test/v1" with a secret authorization header
    And an ACP agent that advertises HTTP MCP servers
    When a session of "caller" starts on it
    Then the ACP agent is given the connector "docs" at that address with its authorization header

  # Muse takes its MCP servers in its session config. Only the HTTP shape is
  # one this MC knows Muse accepts; a stdio connector is left out rather
  # than guessed at, since Muse fails a run over a server it refuses.
  @mc @plugin-muse
  Scenario: A Muse agent is given HTTP connectors, and no stdio ones
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And the user configured an HTTP MCP connector "docs" at "https://mcp.example.test/v1" with a secret authorization header
    When a Muse thread starts its session
    Then the Muse session is given the connector "docs" as an optional HTTP server
    And the Muse session is given no connector "github"

  # Pi's only MCP path is HAL-C2's own extension, which speaks to the hal-c2
  # server alone; it has no config a second server could be written into.
  @backlog @mc @plugin-pi @priority-low
  Scenario: A Pi agent is given the connectors
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    When a run of "caller" starts on a Pi agent
    Then the Pi agent can use the connector "github"
