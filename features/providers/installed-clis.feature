# Sources:
#   https://github.com/pingdotgg/t3code/pull/38238
#   apps/server-ex/lib/hal_c2/provider_cli.ex (which copy runs, checking it, passing one over)
#   packages/contracts/src/server.ts (ServerProvider.binary)
#   apps/desktop/shell/src/controllers/provider_settings/mod.rs, packages/qml/HalC2/Bricks/ProvidersSettings.qml
#   apps/tui/src/host/sections/providers.ts
#
# Cursor runs HAL-C2's own script and an ACP registry agent the copy it was installed as, so
# neither has copies to choose from. Antigravity's are in antigravity.feature.
@mc
Feature: Which installed copy of a provider's CLI runs
  A machine often has several copies of an agent's CLI: one from mise, one from the operating
  system, one from npm or Homebrew. HAL-C2 runs the first that works, mise's before any other,
  and says which one that is.

  Background:
    Given an MC with a project "shop"

  # An npm launcher whose platform package was gone made Codex unavailable, with a working
  # Codex installed beside it.
  Scenario Outline: A broken CLI first on the PATH is skipped for a working one
    Given Homebrew's <provider> CLI is first on the PATH and fails with "Error: Missing optional dependency"
    And the operating system's <provider> CLI is next on the PATH and works
    When the user starts work with <provider>
    Then <provider> answers with the operating system's CLI
    And <provider> is available and says Homebrew's CLI was skipped for "Missing optional dependency"

    Examples:
      | provider |
      | Codex    |
      | Claude   |

    @priority-low
    Examples: Fewer users
      | provider |
      | Grok     |
      | OpenCode |
      | Pi       |
      | Muse     |

  # Upstream #38238: quotes are part of a folder's name outside Windows; they were dropped, so a program
  # in the folder beside it ran instead.
  @backlog @priority-low
  Scenario: A PATH folder with a quote in its name is searched as written
    Given the PATH on Linux names only the folder 'bin"', and a folder "bin" beside it holds another "codex"
    When the user starts work with Codex
    Then the "codex" in 'bin"' runs
    And on Windows quotes around a PATH folder are still left out

  Scenario Outline: The mise install wins over the operating system's package
    Given the operating system's <provider> CLI is first on the PATH and works
    And mise's <provider> CLI is installed and works
    When the user starts work with <provider>
    Then <provider> answers with mise's CLI
    And <provider> is available and says no CLI was skipped

    Examples:
      | provider |
      | Codex    |
      | Claude   |

    @priority-low
    Examples: Fewer users
      | provider |
      | Grok     |
      | OpenCode |
      | Pi       |
      | Muse     |

  Scenario Outline: A CLI that exits as it starts fails over to the next
    Given mise's <provider> CLI tells its version but exits with "Error: illegal instruction" when a session starts
    And the operating system's <provider> CLI is first on the PATH and works
    When the user starts work with <provider>
    Then <provider> answers with the operating system's CLI
    And <provider> is available and says mise's CLI was skipped for "illegal instruction"

    Examples:
      | provider |
      | Codex    |
      | Claude   |

    @priority-low
    Examples: Fewer users
      | provider |
      | Grok     |
      | OpenCode |
      | Pi       |
      | Muse     |

  Scenario Outline: A CLI that exited as it started is not tried again by the next thread
    Given mise's <provider> CLI tells its version but exits with "Error: illegal instruction" when a session starts
    And the operating system's <provider> CLI is first on the PATH and works
    And the user started work with <provider>
    When the user starts work with <provider> in another thread
    Then <provider> answers with the operating system's CLI
    And mise's CLI is not started again

    Examples:
      | provider |
      | Codex    |
      | Claude   |

    @priority-low
    Examples: Fewer users
      | provider |
      | Grok     |
      | OpenCode |
      | Pi       |
      | Muse     |

  Scenario: A skipped Codex names the one in use
    Given Homebrew's Codex CLI is first on the PATH and fails with "Error: Missing optional dependency @openai/codex-darwin-arm64. Reinstall Codex: npm install -g @openai/codex@latest"
    And mise's Codex CLI is installed and works
    When the user looks at the providers
    Then Codex says Homebrew's CLI is "Missing optional dependency @openai/codex-darwin-arm64. Using mise codex 0.160.0."

  Scenario Outline: A provider none of whose CLIs works says why for each
    Given Homebrew's <provider> CLI is first on the PATH and fails with "Error: Missing optional dependency"
    And the operating system's <provider> CLI is next on the PATH and fails with "Error: cannot execute"
    When the user looks at the providers
    Then <provider> cannot run because Homebrew's CLI is "Missing optional dependency" and the operating system's is "cannot execute"

    Examples:
      | provider |
      | Codex    |
      | Claude   |

  Scenario: The binary the user typed is reported when it is broken, never replaced
    Given the operating system's Codex CLI is first on the PATH and works
    And the user set Codex's binary to one that fails with "Error: Missing optional dependency"
    When the user looks at the providers
    Then Codex is unavailable because of "Missing optional dependency"
    And the operating system's CLI was not started

  Scenario: A CLI that was mended is used again after a refresh
    Given Homebrew's Codex CLI is first on the PATH and fails with "Error: Missing optional dependency"
    And the operating system's Codex CLI is next on the PATH and works
    And the user looked at the providers
    When Homebrew's Codex CLI is mended and the user refreshes the providers
    And the user starts work with Codex
    Then Codex answers with Homebrew's CLI

  # Omarchy's dispatcher picks the selected account's home, then runs the next CLI on the PATH.
  Scenario: The Omarchy account dispatcher runs the mise install
    Given Omarchy's Claude dispatcher is first on the PATH
    And the operating system's Claude CLI is next on the PATH and works
    And mise's Claude CLI is installed and works
    When the user starts work with Claude
    Then Claude answers with mise's CLI, started by the dispatcher

  # Without the dispatcher, Claude would run on the default account.
  Scenario: The Omarchy account dispatcher stays when the CLI behind it is broken
    Given Omarchy's Claude dispatcher is first on the PATH
    And Homebrew's Claude CLI is next on the PATH and fails with "Error: Missing optional dependency"
    And the operating system's Claude CLI is next on the PATH and works
    When the user starts work with Claude
    Then Claude answers with the operating system's CLI, started by the dispatcher

  @desktop @mobile @tui @backlog-mobile @backlog-mc
  Scenario: A provider names the CLI it runs and why another was skipped
    Given Codex runs "/home/me/.local/share/mise/installs/codex/latest/bin/codex" because "/opt/homebrew/bin/codex: Missing optional dependency @openai/codex-darwin-arm64. Using mise codex 0.177.3."
    When the user looks at Codex in the provider settings
    Then it names the CLI it runs and why the other was skipped
