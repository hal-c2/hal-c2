# Sources:
#   docs/user/project-settings.md (Workspace trust)
#   apps/server-ex/lib/hal_c2/claude/protocol.ex (setting sources, hooks and MCP config)
#   apps/server-ex/lib/hal_c2/codex/thread_runtime.ex (per-working-directory trust_level)
#   apps/server-ex/lib/hal_c2/acp.ex, packages/cursor-acp/src/agent.ts (Cursor setting sources)
#   apps/server-ex/lib/hal_c2/pi.ex (discovered extensions, MCP and project files; `--no-approve`
#     per `pi --help` 1.7.0: "Ignore project-local files for this run")
#   apps/server-ex/lib/hal_c2/muse.ex (`--trust-workspace`, per `muse serve --help` 1.4.14:
#     "Load each session workspace's skills and rules")
#   apps/server-ex/lib/hal_c2/{acp,claude,codex,pi,muse}/thread_runtime.ex (a live session's trust)
#   apps/server-ex/lib/hal_c2/project_environment.ex (the notice for providers with no switch)
#   ~/.grok/docs/user-guide/22-permissions-and-safety.md, Grok 1.0.100 (folder trust: project
#     hooks, MCP and rules need `--trust` or a prior grant; no flag forces a folder untrusted)
#   `agy acp --help` 1.5.30 (no trust or project-configuration option); ACP has no trust field
#   apps/server-ex/lib/hal_c2/projects.ex (a lookup of trust that fails, #1965)
#   apps/server-ex/lib/hal_c2/claude/session.ex (HAL-C2's servers sent with mcp_set_servers,
#     which `--strict-mcp-config` keeps: checked against Claude Code 2.1.333)
#   features/mc/orchestration/mcp-connectors.feature (the user's connectors)
#   https://developers.openai.com/codex/config-file/config-advanced (Codex project trust)
#   https://opencode.ai/changelog/v1.1.29 (OPENCODE_DISABLE_PROJECT_CONFIG)
@mc
Feature: Provider workspace trust
  HAL-C2 passes an untrusted project's state to providers that expose a per-session
  project-configuration control, and says so on the run for those that do not. The MC's
  setup and environment gates apply to every provider.

  Background:
    Given a connected environment with the project "shop"
    And "shop" is marked untrusted

  Scenario: Claude defers repository settings, hooks and MCP configuration
    When a Claude thread in "shop" runs a turn
    Then Claude starts with repository configuration deferred

  # Trust defers the repository's own configuration, never the MC's: HAL-C2's server
  # and the user's connectors are the MC's, so an untrusted thread still has them.
  @plugin-claude
  Scenario: An untrusted Claude thread still gets HAL-C2's server and the user's connectors
    Given the MC serves HAL-C2's own MCP server to its agents
    And the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    When a Claude thread in "shop" runs a turn
    Then Claude starts with repository configuration deferred
    And Claude is given the "hal-c2" server and the connector "github"

  Scenario: Codex treats the thread's working directory as untrusted
    Given the MC logs fake provider requests
    When a Codex thread in "shop" runs a turn
    Then Codex starts with the working directory marked untrusted

  Scenario: OpenCode disables project configuration
    When an OpenCode thread in "shop" runs a turn
    Then OpenCode starts with repository configuration deferred

  Scenario: An untrusted Codex thread still gets HAL-C2's server and the user's connectors
    Given the MC logs fake provider requests
    And the MC serves HAL-C2's own MCP server to its agents
    And the user configured a stdio MCP connector "github" running "github-mcp" with a secret token
    When a Codex thread in "shop" runs a turn
    Then Codex starts with the working directory marked untrusted
    And Codex is given the "hal-c2" server and the connector "github"

  Scenario: Cursor omits its project setting source
    When a Cursor thread in "shop" runs a turn
    Then Cursor starts with repository configuration deferred

  Scenario: Pi disables discovered extensions and MCP but keeps HAL-C2's extension
    When a Pi thread in "shop" runs a turn
    Then Pi starts with repository configuration deferred

  # A live session keeps what it launched with, so the next turn after a change of
  # trust starts its provider again under the project's trust, either way.
  Scenario Outline: Revoking trust takes effect on a live <provider> session
    Given "shop" is marked trusted
    And a <provider> thread in "shop" runs a turn
    When "shop" is marked untrusted
    And the thread in "shop" runs another turn
    Then <provider> starts again with repository configuration deferred

    Examples:
      | provider  |
      | Claude    |
      | Codex     |
      | OpenCode  |
      | Pi        |
      | Muse Code |

  Scenario Outline: Trusting a project takes effect on a live <provider> session
    Given a <provider> thread in "shop" runs a turn
    When "shop" is marked trusted
    And the thread in "shop" runs another turn
    Then <provider> starts again with repository configuration loaded

    Examples:
      | provider  |
      | Claude    |
      | Codex     |
      | OpenCode  |
      | Pi        |
      | Muse Code |

  # Muse Code loads a workspace's instructions, skills and hooks only when its host is
  # started with `--trust-workspace`; an untrusted project's host starts without it.
  @plugin-muse
  Scenario: Muse Code leaves the workspace untrusted
    When a Muse Code thread in "shop" runs a turn
    Then Muse Code starts with repository configuration deferred

  # A lookup of trust that fails says nothing about it: a live session keeps the trust
  # it launched with, rather than start again without the repository's configuration
  # and again with it once the project reads (#1965).
  Scenario Outline: A live <provider> session keeps its trust while the project cannot be read
    Given "shop" is marked trusted
    And a <provider> thread in "shop" runs a turn
    When the MC cannot read the project's trust
    And the thread in "shop" runs another turn
    Then <provider> is not started again

    Examples:
      | provider  |
      | Claude    |
      | Codex     |
      | OpenCode  |
      | Pi        |
      | Muse Code |

  # A session that starts while trust cannot be read fails closed.
  Scenario Outline: A new <provider> session starts untrusted while the project cannot be read
    Given "shop" is marked trusted
    And the MC cannot read the project's trust
    When a <provider> thread in "shop" runs a turn
    Then <provider> starts once with repository configuration deferred

    Examples:
      | provider  |
      | Claude    |
      | Codex     |
      | OpenCode  |
      | Pi        |
      | Muse Code |

  # Not supported here: these providers have no per-session switch HAL-C2 can set to
  # skip a checkout's own hooks, MCP servers and rules, so the run says so. The MC's
  # own setup and environment gates still apply. Grok gates them behind its own folder
  # trust, which HAL-C2 never grants (`--trust`), but cannot be told to forget a folder
  # the user trusted in Grok.
  @plugin-grok
  Scenario: Grok says deferring repository configuration is not supported here
    When a Grok thread in "shop" runs a turn
    Then the turn says Grok cannot defer repository configuration here

  @plugin-antigravity
  Scenario: Antigravity says deferring repository configuration is not supported here
    Given Antigravity is enabled on that environment
    When an Antigravity thread in "shop" runs a turn
    Then the turn says Antigravity cannot defer repository configuration here

  @plugin-acp-registry
  Scenario: An ACP registry agent says deferring repository configuration is not supported here
    When a "Gemini CLI" thread from the ACP registry in "shop" runs a turn
    Then the turn says Gemini CLI cannot defer repository configuration here
