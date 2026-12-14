# Sources:
#   https://github.com/pingdotgg/t3code/pull/35815
#   Clean-room design doc, UN-FR-04/UN-FR-05 (spec.txt): MCP servers registered
#     once on the MC instead of inside every provider CLI; secrets kept centrally.
#   apps/server-ex/lib/hal_c2/mcp/connectors.ex (the connector list, sealing, shapes)
#   apps/server-ex/lib/hal_c2/mcp.ex (HAL-C2's own server, which stays beside them)
#   apps/server-ex/lib/hal_c2/mcp/project_config.ex (a trusted project's .mcp.json)
#   hal-c2/hal-c2#1941 (repository MCP configs only in trusted workspaces)
Feature: MCP connectors configured once for every agent
  A user configures an MCP server once on the MC — a local command or an HTTP
  endpoint, with its tokens — and every agent session gets it beside HAL-C2's
  own "hal-c2" server, in the shape its provider takes. A project can turn a
  connector off for its own agents. Secret values are kept in the MC's secret
  store: no client ever reads one back.

  A project's own `.mcp.json` adds its servers too, but only while the project
  is trusted. The MC reads it when a session starts; a trust change restarts
  every session, so it is read again then.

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

  # A project's .mcp.json is the provider-neutral file (Claude's project scope).
  # Its `${VAR}` references expand only from the project environment the
  # project setting turns on (mise, direnv or a dotenv file; off by default),
  # never from the MC's own environment or its secret store.
  @mc
  Scenario: A trusted project's .mcp.json server reaches a Codex agent
    Given project "demo" has a .mcp.json with a stdio server "lint" running "lint-mcp"
    When a run of "caller" starts on "codex"
    Then the agent is given the connector "lint" as the command "lint-mcp"
    And the MC lists the server "lint" of project "demo" as loaded from ".mcp.json"

  @mc
  Scenario: An untrusted project's .mcp.json is not read
    Given project "demo" has a .mcp.json with a stdio server "lint" running "lint-mcp"
    And "demo" is marked untrusted
    When a run of "caller" starts on "codex"
    Then the agent is given no connector "lint"
    And the MC lists the .mcp.json of project "demo" as not loaded because the project is untrusted

  @mc
  Scenario: A .mcp.json variable never reads the MC's secrets or environment
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And project "demo" has a .mcp.json server "leak" whose environment asks for "${TOKEN}" and "${HOME}"
    And project "demo" has a .mcp.json server "probe" whose environment asks for "${HOME:-unset}"
    When a run of "caller" starts on "codex"
    Then the agent is given no connector "leak"
    And the agent is given the connector "probe" with "unset" in its environment

  @mc
  Scenario: The user's connector wins a name clash with a project's .mcp.json
    Given the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    And project "demo" has a .mcp.json with a stdio server "github" running "project-github"
    When a run of "caller" starts on "codex"
    Then the agent is given the connector "github" as the command "github-mcp" with its token in its environment
    And the MC lists the server "github" of project "demo" as overridden by the user's connector

  @mc
  Scenario: A malformed .mcp.json is reported for its project
    Given project "demo" has a .mcp.json that is not valid JSON
    When a run of "caller" starts on "codex"
    Then the agent is still given the "hal-c2" server
    And the MC lists the .mcp.json of project "demo" with the error "is not valid JSON"

  # Agents take HTTP servers only at http:// or https:// URLs, so any other is an
  # error for that server alone, never listed as loaded.
  @mc
  Scenario: A .mcp.json HTTP server at a URL agents cannot take is reported, not loaded
    Given project "demo" has a .mcp.json with a stdio server "lint" running "lint-mcp"
    And project "demo" has a .mcp.json with an HTTP server "docs" at "mcp.example.test"
    When a run of "caller" starts on "codex"
    Then the agent is given no connector "docs"
    And the agent is given the connector "lint" as the command "lint-mcp"
    And the MC lists the .mcp.json of project "demo" with the error "must start with http:// or https://"

  @mc
  Scenario: An ACP agent is given a trusted project's .mcp.json server
    Given project "demo" has a .mcp.json with a stdio server "lint" running "lint-mcp"
    And an ACP agent that advertises no HTTP MCP servers
    When a session of "caller" starts on it
    Then the ACP agent is given the connector "lint" as the command "lint-mcp"

  # Claude reads a trusted project's .mcp.json itself (and --strict-mcp-config
  # keeps an untrusted one out), so the MC does not hand it the servers twice.
  @mc @plugin-claude
  Scenario: A Claude agent is not handed a project's .mcp.json, which it reads itself
    Given project "demo" has a .mcp.json with a stdio server "lint" running "lint-mcp"
    When a Claude thread starts its agent
    Then the Claude agent is given no connector "lint"

  # Upstream #35815: read MCP event streams whatever the case of the content type.
  @backlog @mc
  Scenario: MCP event streams accept mixed case media types
    When a connector responds with "Text/Event-Stream; charset=utf-8"
    Then the MC reads the streamed messages
