# Sources:
#   https://github.com/pingdotgg/t3code/pull/35343
#   https://github.com/pingdotgg/t3code/pull/39114
#   https://github.com/pingdotgg/t3code/pull/37936
#   https://github.com/pingdotgg/t3code/pull/25513
#   https://github.com/pingdotgg/t3code/pull/31337
#   https://github.com/pingdotgg/t3code/pull/25204
#   https://github.com/pingdotgg/t3code/pull/24898
#   https://github.com/pingdotgg/t3code/pull/24833
#   https://github.com/pingdotgg/t3code/pull/25014
#   https://github.com/pingdotgg/t3code/pull/24794
#   https://github.com/pingdotgg/t3code/pull/24480
#   https://github.com/pingdotgg/t3code/pull/19525
#   https://github.com/pingdotgg/t3code/pull/22918
#   https://github.com/pingdotgg/t3code/pull/14545
#   https://github.com/pingdotgg/t3code/pull/16580
#   https://github.com/pingdotgg/t3code/pull/14319
#   https://github.com/pingdotgg/t3code/pull/16772
#   https://github.com/pingdotgg/t3code/pull/2829
#   https://github.com/pingdotgg/t3code/pull/29413
#   https://github.com/pingdotgg/t3code/pull/22755
#   docs/internals/providers.md (route by instance, unknown drivers keep their configuration)
#   apps/server-ex/lib/hal_c2/settings.ex (providerInstances, provider_enabled?, instance_command/2 binaryPath of Codex and Claude)
#   apps/server-ex/lib/hal_c2/provider_secrets.ex (sensitive variables in the secret store)
#   apps/server-ex/lib/hal_c2/acp.ex (instance environment, built-ins off until enabled, binary/3 binaryPath)
#   apps/server-ex/lib/hal_c2/background_policy.ex (providerHealthRefreshInterval)
#   apps/server-ex/lib/hal_c2/environment.ex (providers, refresh_providers)
#   apps/server-ex/lib/hal_c2/orchestration.ex (driver_for)
#   apps/web/src/components/settings/ProviderSettingsPanel.tsx, apps/web/src/components/settings/ProviderInstanceCard.tsx
#   apps/web/src/components/settings/AddProviderInstanceDialog.tsx, apps/web/src/components/settings/AddProviderInstanceWizardSteps.tsx
#   apps/web/src/components/settings/ProviderAccentColorPicker.tsx, apps/web/src/components/settings/providerDriverMeta.ts
#   apps/web/src/components/settings/providerStatus.ts
#   apps/server/src/provider/providerStatusCache.ts (last known status, built-in ordering)
#   apps/server/src/provider/Layers/ProviderInstanceRegistryLive.ts, apps/server/src/provider/Layers/ProviderInstanceRegistryHydration.ts
#   apps/server/src/provider/Layers/ProviderRegistry.ts, apps/server/src/provider/makeManagedServerProvider.ts
#   packages/contracts/src/providerInstance.ts (ProviderInstanceMutation, availability)
#   packages/contracts/src/settings.ts (provider instance settings, environment variables, binaryPath)
#   packages/contracts/src/rpc.ts (server.refreshProviders)
#   apps/desktop-qt/src/native/ProviderSettingsInstances.cpp (rename, accent), ComposerModel.cpp (the picker's name and colour)
#   packages/client-runtime/src/state/providerInstanceDisplay.ts (name from id, initials, accent, account badge)
#   https://github.com/pingdotgg/t3code/pull/34678
#   https://github.com/pingdotgg/t3code/pull/35379
#   https://github.com/pingdotgg/t3code/pull/35492

@mc
Feature: Provider instances
  A provider instance is one configured copy of a provider driver on an environment:
  its own name, account, environment variables and settings. Threads remember the
  instance they ran on, so several accounts of the same provider can live side by side.

  Background:
    Given a connected environment with the project "shop"

  Scenario: A new instance of a built-in agent keeps its own environment variables
    Given the user adds a Grok instance "grok_work" with the variable "XAI_API_KEY"
    When a thread runs on "grok_work"
    Then Grok runs with that variable set

  # Upstream #29413: Claude's commands inherited the desktop's ELECTRON_RUN_AS_NODE, so any Electron
  # app Claude started ran as plain Node. The MC's analogue is its release's own variables, the
  # cluster cookie among them.
  Scenario: Commands an agent runs do not inherit the MC's own runtime variables
    Given the MC runs as a release that sets its own runtime variables, its cluster cookie among them
    When the agent of a thread runs a command
    Then the command sees none of the MC's runtime variables
    And it still sees the user's environment and the instance's own variables

  Scenario: Disabling a provider moves the text-generation choice to a usable provider
    Given Grok is picked for thread titles
    When the user disables Grok
    Then thread titles are written by the first usable provider with its default model

  Scenario: Refreshing provider status checks every provider again
    When the user refreshes the status of every provider
    Then each provider's account and usage are checked again

  Scenario: Refreshing models reloads every provider's model list
    When the user refreshes provider models
    Then Codex and every enabled ACP agent report their models again

  Scenario: Refreshing one provider checks only that provider
    When the user refreshes the provider "grok_work"
    Then only "grok_work" is checked again

  Scenario: Provider changes reach every client of the MC
    Given two clients are connected to the MC
    When the user enables Grok on one client
    Then the other client lists Grok as enabled

  @desktop @mobile @backlog-mobile
  Scenario: Adding an instance derives its id from its label
    When the user adds a Claude instance labelled "Work"
    Then its instance id is "claudeAgent_work"

  @desktop @mobile @backlog-mobile
  Scenario: A clashing instance id gets a number
    Given the instance "claudeAgent_work" exists
    When the user adds another Claude instance labelled "Work"
    Then its instance id is "claudeAgent_work_2"

  @desktop @mobile @backlog-mobile
  Scenario Outline: Instance ids are validated
    When the user sets the instance id to "<id>"
    Then the user is told "<message>"

    Examples:
      | id              | message                                                                   |
      |                 | Instance ID is required.                                                  |
      | 9lives          | Instance ID must start with a letter and use only letters, digits, '-', or '_'. |
      | codex           | An instance named 'codex' already exists.                                 |

  # #2272: the settings write is versioned, so the add re-reads, finds the id taken
  # and writes nothing over it.
  @desktop @mobile @backlog-mobile
  Scenario: Two clients adding the same instance: the second is told the name is taken
    Given another client adds the instance "claudeAgent_work" while the user adds one
    When the user adds a Claude instance labelled "Work"
    Then the user stays on the identity step and is told "An instance named 'claudeAgent_work' already exists."
    And the instance "claudeAgent_work" is still the other client's

  @desktop @mobile @backlog-mobile @priority-low
  Scenario: An instance can be renamed and given an accent colour
    Given the instance "claudeAgent_work"
    When the user renames it to "Work Claude" and picks a green accent
    Then the model picker shows "Work Claude" in green

  @desktop @mobile @backlog-mobile @priority-low
  Scenario: Clearing the accent colour goes back to the default
    Given the instance "claudeAgent_work" has a green accent
    When the user clears the accent colour
    Then the instance uses the default colour

  # Legacy: apps/web/src/components/settings/ProviderAccentColorPicker.tsx
  @backlog @desktop @priority-low
  Scenario Outline: A typed accent colour is taken only as a complete hex value
    Given the instance "claudeAgent_work" has a green accent
    When the user types "<typed>" as its accent colour
    Then the accent colour <result>

    Examples:
      | typed   | result                 |
      | #22c5   | stays green            |
      | 22c55e  | stays green            |
      | #22C55E | becomes #22c55e        |

  # Legacy: apps/web/src/components/settings/ProviderAccentColorPicker.tsx (FALLBACK_ACCENT_COLOR)
  @backlog @desktop @priority-low
  Scenario: The accent chooser starts from a blue when the instance has none
    Given the instance "claudeAgent_work" has no accent colour
    When the user opens its accent colour chooser
    Then the chooser starts from blue
    And there is no way to clear a colour until one has been picked

  # Upstream #25014: the chooser showed a blue but offered no way to apply it unchanged.
  @backlog @desktop @priority-low
  Scenario: The colour the accent chooser starts from can be added as it is
    Given the instance "claudeAgent_work" has no accent colour
    When the user opens its accent colour chooser and adds the colour shown
    Then the instance's accent colour is that blue
    And dismissing the chooser without adding a colour leaves the instance without one

  # Legacy: packages/client-runtime/src/state/providerInstanceDisplay.ts (resolveProviderInstanceDisplayName)
  @backlog @desktop @mobile
  Scenario Outline: An instance is named by what the MC calls it, or else by its id
    Given the instance "<id>" which the MC <naming>
    When the user sees the instance in a picker, a thread row or the settings
    Then it is shown as "<shown>"

    Examples:
      | id               | naming                                     | shown              |
      | claudeAgent_work | names "Work Claude"                        | Work Claude        |
      | codex_personal   | names only with the driver's own label     | Codex Personal     |
      | myCustomInstance | does not name                              | My Custom Instance |
      | codex            | names only with the driver's own label     | Codex              |

  # Legacy: packages/client-runtime/src/state/providerInstanceDisplay.ts (providerInstanceInitials, shouldShowInstanceBadge)
  @backlog @desktop @mobile @priority-low
  Scenario Outline: An instance's icon carries a badge only where the brand alone would be ambiguous
    Given <situation>
    When the user sees the icon of the instance
    Then the icon <badge>

    Examples:
      | situation                                                                  | badge                       |
      | "Codex" is the only instance of its provider and has no accent colour       | has no badge                |
      | "Codex" and "Codex Work" are both instances of the same provider            | has a badge with initials   |
      | "Codex" is the only instance of its provider and has an accent colour       | has a badge with initials   |
      | two agents from the ACP registry that are different agents                  | have no badge               |
      | two instances of the same agent from the ACP registry                       | have a badge with initials  |

  # Upstream #14545: disabled instances counted toward the badge of their enabled sibling.
  @backlog @desktop @mobile @priority-low
  Scenario: A disabled instance does not make its sibling carry a badge
    Given "Codex" and "Codex Work" are instances of the same provider with no accent colour
    When the user disables "Codex Work"
    Then "Codex" has no badge
    And the threads that ran on "Codex Work" still show its badge

  # Upstream #24833: the lineage list showed every subagent with the bare provider icon.
  # Upstream #24898: so did the chat's subagents card and the phone's subagent group.
  @backlog @desktop @mobile @priority-low
  Scenario Outline: Subagents show which account they run on
    Given "Claude" and "Claude Work" are both instances of the same provider
    And a thread has subagents running on each of them
    When the user looks at <place>
    Then each subagent's icon carries its account's badge
    And its status still shows beside the badge

    Examples:
      | place                                   |
      | the thread's lineage list               |
      | the subagents card in the chat          |
      | the subagents card's expanded rows      |
      | the phone's list of the thread's agents |

  # Legacy: packages/client-runtime/src/state/providerInstanceDisplay.ts (providerInstanceInitials, normalizeProviderAccentColor)
  @backlog @desktop @mobile @priority-low
  Scenario Outline: A badge shows up to two initials of the instance's name
    Given the instance is shown as "<name>"
    When the user sees its badge
    Then the badge reads "<initials>"

    Examples:
      | name           | initials |
      | Work Claude    | WC       |
      | Personal       | PE       |
      | codex_work     | CW       |
      | Claude Code CLI | CC      |
      | 🙂 Smile       | 🙂S      |

    # Upstream #22918: punctuation in a name was taken as an initial, so "Codex (hub)" read "C(".
    Examples: punctuation is not an initial
      | name           | initials |
      | Codex (hub)    | CH       |
      | Codex 'hub'    | CH       |

  # Upstream #35343: "ClaudeProx" and "ClaudeAPI" both read "CL".
  @backlog @desktop @mobile @priority-low
  Scenario Outline: A capital inside an instance's name starts a new initial
    Given the instance is shown as "<name>"
    When the user sees its badge
    Then the badge reads "<initials>"

    Examples:
      | name       | initials |
      | ClaudeProx | CP       |
      | ClaudeAPI  | CA       |

  # Legacy: packages/client-runtime/src/state/providerInstanceDisplay.ts (normalizeProviderAccentColor)
  @backlog @desktop @mobile @priority-low
  Scenario: A stored accent colour that is not a complete hex value is ignored
    Given the settings give the instance "claudeAgent_work" the accent "green"
    When the user sees the instance in a picker or a thread row
    Then it is shown in its default colour

  Scenario: Deleting a custom instance removes it
    Given the custom instance "claudeAgent_work"
    When the user deletes it
    Then it is no longer listed
    And threads that ran on it keep their history

  Scenario: A built-in provider cannot be deleted but can be reset
    Given the user changed the settings of the built-in Codex
    When the user resets Codex to its defaults
    Then Codex's settings are back to their defaults

  Scenario: An instance whose driver this MC does not have is kept and shown as unavailable
    Given the settings contain the instance "acme_work" for a driver this MC does not have
    When the user opens the provider list
    Then "acme_work" is listed as unavailable with its configuration preserved
    And sending a message on "acme_work" is refused with a clear error

  # ProviderInstanceRegistryLive.ts and ProviderInstanceRegistryHydration.ts
  Scenario: An instance whose configuration is invalid is unavailable and says why
    Given the settings contain a Codex instance "codex_work" whose configuration is not valid
    When the user opens the provider list
    Then "codex_work" is listed as unavailable with the reason that its configuration is invalid
    And the other instances work as before

  Scenario: An instance that fails to start is unavailable and says why
    Given a provider instance whose driver fails while it starts
    When the user opens the provider list
    Then the instance is listed as unavailable with the driver's failure
    And the other instances work as before

  Scenario: Settings from before instances still give each built-in provider an instance
    Given the settings have a Codex entry in the older per-provider shape and no Codex instance
    When the MC starts
    Then Codex is listed as an instance with those settings

  Scenario: An instance entry wins over the older per-provider settings
    Given the settings have both an older Codex entry and a Codex instance with other settings
    When the MC starts
    Then Codex uses the instance's settings

  Scenario: A settings change reaches the provider list without restarting the MC
    Given the user has the provider list open
    When the user adds a provider instance in settings
    Then the new instance appears in the provider list
    And instances the change did not touch keep running

  # Upstream #24794: one failed provider check stopped every later settings change from being applied.
  Scenario: A settings change that cannot be applied leaves the other instances working
    Given the user has the provider list open
    When settings are saved that one instance cannot start with
    Then that instance is listed as unavailable
    And later settings changes are still applied

  # Upstream #24480: a turn that looked up an instance while its replacement was starting got the closed old one.
  @mc
  Scenario: No turn starts on an instance that is being replaced
    Given the user saved new settings for a provider instance
    And its replacement is still starting
    When a turn starts on that instance
    Then the turn fails as if the instance did not exist
    And it does not run on the instance that was replaced

  # Upstream #16580: provider settings saved while the provider list is starting are not lost
  Scenario: An instance saved while the MC is still starting is not lost
    Given the MC is still reading its provider instances at startup
    When the user saves a new provider instance
    Then the instance appears in the provider list once startup finishes
    And settings saved earlier never replace it

  Scenario: Sensitive environment variables are stored separately and never sent back
    When the user adds the sensitive variable "ANTHROPIC_AUTH_TOKEN" to a Claude instance
    Then the value is stored in the MC's secrets
    And clients only see that a value is set

  Scenario: A secret variable renamed without a new value has no value
    Given the Claude instance keeps "API_KEY" as a stored secret
    When a client saves it renamed to "OPENAI_KEY" without a new value
    Then clients see "OPENAI_KEY" with no value set
    And the secret of "API_KEY" is forgotten

  # Upstream #31337: a second row with the same name as a stored secret deleted the secret.
  @mc
  Scenario: A duplicate row for a stored secret variable keeps the secret
    Given the Codex instance keeps "FOO" as a stored secret
    When the user adds a second "FOO" row with no value and saves
    Then the secret of "FOO" is still stored
    And removing every "FOO" row forgets it

  Scenario: A variable with an invalid name is not saved
    When the user adds the variable "1BAD" to an instance
    Then the variables are not saved until the name is fixed

  Scenario: A variable can be removed
    Given the instance "grok_work" has the variable "XAI_API_KEY"
    When the user removes that variable
    Then Grok no longer runs with it

  @backlog @desktop @mobile @priority-high
  Scenario: A client with view-only access cannot change providers
    Given the client has view-only access to the environment
    When the user opens provider settings
    Then the providers are shown but every change is unavailable
    And the user is told this session can only view them

  # The MC's part of the scenario above; what a client draws from it is still backlog.
  @priority-high
  Scenario: The MC refuses provider changes from a client with view-only access
    Given the client has view-only access to the environment
    When the client reads the provider settings
    Then it receives the providers and every change it sends is refused
    And each refusal names the access a change needs

  @desktop @backlog-mc
  Scenario: Provider settings follow the chosen device
    Given the user is connected to the environments "workstation" and "laptop"
    When the user picks "laptop" in provider settings
    Then the providers of "laptop" are shown

  @desktop @backlog-mc
  Scenario: Provider settings for a disconnected device ask the user to reconnect
    Given "laptop" is disconnected
    When the user picks "laptop" in provider settings
    Then the user is told to reconnect that device or pick another one

  # The MC honours providerHealthRefreshInterval (background_policy.ex, provider_usage_limits.ex
  # interval/0); the settings row that edits it is @backlog in settings/providers-panel.feature.
  Scenario: The background health check interval can be changed or turned off
    When the user sets the provider health check interval to 0
    Then providers are no longer checked in the background
    When the user resets the interval
    Then providers are checked on the default interval again

  # Upstream #39114: one slow check emptied the model picker until the next one passed.
  @backlog @shared
  Scenario: A provider's models stay offered through one failed check
    Given Codex was ready and its models are in the model picker
    When its next health check fails
    Then its models are still offered
    And a new thread does not pick Codex by itself as its provider
    When the check after that fails too
    Then its models are no longer offered

  @desktop @mobile @backlog-mobile @backlog-mc
  Scenario Outline: Provider status headlines
    Given a provider that is <state>
    When the user opens the provider list
    Then the provider reads "<headline>"

    Examples:
      | state                        | headline                  |
      | not checked yet              | Checking provider status  |
      | disabled                     | Disabled                  |
      | not installed                | Not found                 |
      | signed out                   | Not authenticated         |
      | failing its startup checks   | Unavailable               |
      | signed in                    | Authenticated             |

  # Said once: "Disabled", and only what the environment's message adds to it.
  @desktop @mobile @backlog-mobile @backlog-mc
  Scenario Outline: A disabled provider says so once
    Given a provider that is disabled, with the message "<message>"
    When the user opens the provider list
    Then the provider reads "Disabled", explained by "<detail>"

    Examples:
      | message                                                                 | detail                      |
      | Codex Work is disabled in HAL-C2 settings.                              |                             |
      |                                                                         |                             |
      | Codex Work is disabled in HAL-C2 settings. A server URL is configured.  | A server URL is configured. |

  @backlog @desktop
  Scenario Outline: A provider that works but cannot be fully verified says so
    Given a provider that is <state>
    When the user opens the provider list
    Then the provider reads "<headline>"

    Examples:
      | state                                              | headline         |
      | installed but not fully verified                   | Needs attention  |
      | ready with no way to tell whether it is signed in  | Available        |

  @backlog @desktop
  Scenario: The sign-in plan is named beside the status
    Given Codex is signed in on the "Pro" plan
    When the user opens the provider list
    Then Codex reads "Authenticated · Pro"

  @backlog @desktop
  Scenario Outline: A provider without its own message gets a plain explanation
    Given a provider that is <state> and gave no message
    When the user opens the provider instance
    Then it explains "<detail>"

    Examples:
      | state                      | detail                                                                 |
      | not checked yet            | Waiting for the server to report installation and authentication details. |
      | not installed              | CLI not detected on PATH.                                              |
      | failing its startup checks | The provider failed its startup checks.                                |

  @backlog @desktop
  Scenario: A problem is not hidden behind an earlier sign-in
    Given Codex was signed in and its latest check failed with "Network unreachable"
    When the user opens the provider list
    Then Codex reads "Unavailable" with "Network unreachable"
    And it is not shown as authenticated

  @backlog @desktop
  Scenario: A provider the user just turned off reads as disabled at once
    Given Codex reports as ready and the user turns it off
    When the settings change is saved but the provider has not been checked again
    Then Codex reads "Disabled"

  # The Node server persists each instance's last status under its instance id and sorts
  # built-in providers first (providerStatusCache.ts hydrateCachedProvider, orderProviderSnapshots).
  @priority-low
  Scenario: Providers are listed in a stable order
    Given Codex, Claude, Cursor, Grok, OpenCode, Antigravity and a custom "acme" instance are configured
    When a client lists the providers
    Then they are listed in that order
    And a second instance of one provider follows the first by name

  Scenario: A restarted MC lists the last known status before it checks again
    Given Codex was checked, found installed and signed in, and the MC then restarted
    When a client lists the providers before the first new check finishes
    Then Codex is listed with its last known version, status and sign-in
    And it is checked again in the background

  Scenario: A last known status is not trusted for a provider that changed
    Given Codex was last checked while enabled
    And Codex is now disabled
    When the MC restarts and a client lists the providers
    Then Codex is listed as disabled and not with its old status

  Scenario: Another instance's last known status is not used
    Given the last known status was recorded for "codex_work"
    And "codex_work" now belongs to a different provider
    When the MC restarts and a client lists the providers
    Then "codex_work" is not listed with that status

  @priority-low
  Scenario: A last known model list keeps what is still configured
    Given Codex's last known models included a custom model the user has since removed
    And a built-in model it has not reported again
    When the MC restarts and a client lists the providers
    Then the removed custom model is not listed
    And the built-in model is still listed

  @priority-low
  Scenario: A damaged last known status is ignored
    Given the last known status of Codex cannot be read
    When the MC restarts and a client lists the providers
    Then Codex is listed as not checked yet
    And it is checked again in the background

  Scenario Outline: A custom binary path runs that executable
    Given the <provider> instance has the binary path "<path>"
    When a thread runs on that instance
    Then "<path>" is started for the thread

    Examples:
      | provider | path                        |
      | Grok     | /opt/grok/bin/grok          |
      | OpenCode | /opt/opencode/bin/opencode  |

  Scenario: An instance's binary path wins over the provider's
    Given Grok's provider settings name the binary path "/usr/local/bin/grok"
    And the instance "grok_work" names the binary path "/opt/grok/bin/grok"
    When a thread runs on "grok_work"
    Then "/opt/grok/bin/grok" is started for the thread

  Scenario: An empty binary path runs the provider found on the path
    Given the Grok instance has an empty binary path
    When a thread runs on that instance
    Then the "grok" executable found on the path is started

  # Upstream #2829: the new orchestrator expands a binary path in the user's home directory
  Scenario Outline: A binary path in the user's home directory is expanded
    Given the <provider> instance has the binary path "<path>"
    When a thread runs on that instance
    Then the executable in the user's home directory is started

    Examples:
      | provider | path             |
      | Grok     | ~/bin/grok       |
      | OpenCode | ~/bin/opencode   |

  Scenario Outline: Codex and Claude run from a custom binary path
    Given the <provider> instance has the binary path "<path>"
    When a thread runs on that instance
    Then "<path>" is started for the thread
    And the provider's version and update checks read "<path>"

    Examples:
      | provider | path                    |
      | Codex    | /opt/codex/bin/codex    |
      | Claude   | /opt/claude/bin/claude  |

  Scenario Outline: A binary path with nothing at it lists the provider as not installed
    Given the <provider> instance has a binary path where nothing is installed
    When a client lists the providers
    Then <provider> is listed as not installed
    And its configured binary path is kept

    Examples:
      | provider |
      | Codex    |
      | Claude   |

  Scenario Outline: A second instance's checks read its own binary path
    Given a second <provider> instance "<instance>" with the binary path "<path>"
    When the MC checks the version, update and usage of "<instance>"
    Then each check runs "<path>"
    And none runs the default instance's executable

    Examples:
      | provider | instance    | path                        |
      | Codex    | codex_work  | /opt/codex-work/bin/codex   |
      | Claude   | claude_work | /opt/claude-work/bin/claude |

  # Upstream #16772: disabled providers stop checking for CLI updates
  @mc @priority-low
  Scenario: A disabled provider is not checked for updates
    Given the Codex instance "codex_work" is disabled
    When the MC refreshes the providers' status
    Then the MC does not look for the binary of "codex_work" or check it for updates

  # Upstream #16772: disabled providers stop checking for CLI updates
  @mc @plugin-antigravity @priority-low
  Scenario: A disabled Antigravity records no account changes
    Given the Antigravity instance is disabled
    When the user signs in or out of Antigravity elsewhere
    Then the Antigravity instance shows no account and no model list

  # Upstream #19525: an escaped quote in launch arguments stays a literal character.
  @priority-low
  Scenario: An escaped quote in launch arguments is kept as written
    Given a provider's launch arguments are `--name it\'s --verbose`
    When the provider starts
    Then it is given "--name", "it's" and "--verbose" as three arguments
  # Upstream #25204: words after a lone "--" were read as flags, so "--effort low -- --effort high" ran at high.
  @mc @priority-low
  Scenario: Launch arguments after a lone "--" are not read as settings
    Given Claude's launch arguments are `--effort low -- --effort high`
    When HAL-C2 reads the settings Claude was launched with
    Then the effort is "low"
    And "--effort high" is passed on as plain words


  # Upstream #14319: cached discovery hid new models after a CLI update.
  Scenario: Updating a provider's CLI refreshes the models of every account using it
    Given two Codex accounts use the same Codex CLI
    When the user updates the Codex CLI from one of them
    Then both accounts list the models the new CLI offers
    And only one update command runs

  # Upstream #14319: a failed discovery after an update no longer reports success.
  Scenario: An update whose new CLI cannot be checked is not reported as done
    Given the user updates the Codex CLI
    When reading the updated CLI's models fails
    Then the user is told the update finished but could not be verified

  # Upstream #22755: switching a thread to another provider instance during a running turn
  # closed its live session and failed the turn.
  @backlog @priority-high
  Scenario: A thread cannot switch provider instance while a turn is running
    Given thread "t1" uses the Claude instance "work" and a turn is running
    When the user switches "t1" to the Claude instance "personal"
    Then the switch is refused, telling the user to wait for the turn and try again
    And the running turn carries on
    But switching while "t1" is idle is allowed
  # Upstream #34678: boot hydration skipped persisting completed boot checks when no prior status
  # cache existed, losing the first valid cache.
  @priority-low
  Scenario: Providers keep their saved status until the first check finishes and save completed boot checks
    Given a provider has no cached status yet on a fresh boot
    When its first boot status check completes
    Then that completed status is saved to the status cache
    And on the next boot, the saved status is shown until the new first check finishes
  # Upstream #35379: a timed-out provider status probe sent SIGTERM and waited indefinitely when
  # the provider CLI ignored SIGTERM, holding status checks past their timeout budget.
  Scenario: A timed-out provider status probe force-kills a CLI that ignores SIGTERM
    Given a provider status probe command ignores SIGTERM and hangs
    When the MC runs that provider's status probe and its timeout expires
    Then the MC escalates to SIGKILL after a short grace period
    And the status check completes with an unknown-login warning rather than hanging

  # Upstream #37936: a broken command could fill the server's memory until its check timed out.
  @backlog @priority-low
  Scenario: A provider status check that prints without end fails instead of filling memory
    Given a provider's command prints more than 8 MiB when its status is checked
    When the MC runs that status check
    Then the check fails saying the command printed too much
    And nothing is read from the part it printed
    But the history of a long Claude session is still read whole

  # Upstream #35492: adding a provider instance with ID "constructor", "toString", or "valueOf"
  # failed because the duplicate-ID check read inherited Object.prototype properties.
  @mc
  Scenario Outline: A provider instance named after an Object.prototype key can be added
    When the user adds a new provider instance with the ID "<id>"
    Then the instance is created as its own entry rather than rejected as already taken
    And adding a second instance with the same ID "<id>" is still refused

    Examples:
      | id          |
      | constructor |
      | toString    |
      | valueOf     |

  # Upstream #25513: a dismissed provider banner stays dismissed when you switch threads.
  @backlog @shared
  Scenario: Dismissing a provider error lasts across threads
    Given the user dismissed an error for a provider
    When the user visits a healthy thread and returns to that provider in another thread
    Then the same error stays dismissed for this session
