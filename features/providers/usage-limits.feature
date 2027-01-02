# Sources:
#   https://github.com/pingdotgg/t3code/pull/36897
#   https://github.com/pingdotgg/t3code/pull/36561
#   https://github.com/pingdotgg/t3code/pull/36238
#   https://github.com/pingdotgg/t3code/pull/34506
#   https://github.com/pingdotgg/t3code/pull/27593
#   https://github.com/pingdotgg/t3code/pull/28090
#   https://github.com/pingdotgg/t3code/pull/26234
#   https://github.com/pingdotgg/t3code/pull/26164
#   https://github.com/pingdotgg/t3code/pull/23435
#   https://github.com/pingdotgg/t3code/pull/23767
#   https://github.com/pingdotgg/t3code/pull/18723
#   https://github.com/pingdotgg/t3code/pull/17061
#   https://github.com/pingdotgg/t3code/pull/20081
#   https://github.com/pingdotgg/t3code/pull/19808
#   https://github.com/pingdotgg/t3code/pull/15116
#   https://github.com/pingdotgg/t3code/pull/14657
#   https://github.com/pingdotgg/t3code/pull/10700
#   https://github.com/pingdotgg/t3code/pull/21413
#   https://github.com/pingdotgg/t3code/pull/10310
#   https://github.com/pingdotgg/t3code/pull/18624
#   https://github.com/pingdotgg/t3code/pull/19207
#   https://github.com/pingdotgg/t3code/pull/17711
#   https://github.com/pingdotgg/t3code/pull/17530
#   https://github.com/pingdotgg/t3code/pull/16358
#   https://github.com/pingdotgg/t3code/pull/13118 (Claude banked resets)
#   https://github.com/pingdotgg/t3code/pull/14209 (OpenCode Go accounts merged by API key fingerprint)
#   https://github.com/pingdotgg/t3code/pull/13363 (a refused Codex reset credit is not reported as unconfirmed)
#   https://github.com/pingdotgg/t3code/pull/12799 (a Grok account with no metered usage yet stays in Limits)
#   https://github.com/pingdotgg/t3code/pull/12588 (Grok reports the account's email so one account merges)
#   https://github.com/pingdotgg/t3code/pull/26331
#   https://github.com/pingdotgg/t3code/pull/23558
#   https://github.com/pingdotgg/t3code/pull/28065
#   https://github.com/pingdotgg/t3code/pull/28097
#   https://github.com/hal-c2/hal-c2/pull/1712 (a usage percentage that is not a number is not read as unused)
#   https://github.com/pingdotgg/t3code/pull/25579
#   https://github.com/pingdotgg/t3code/pull/27791
#   https://github.com/pingdotgg/t3code/pull/33800
#   https://github.com/pingdotgg/t3code/pull/34106
#   https://github.com/pingdotgg/t3code/pull/21897
#   https://github.com/pingdotgg/t3code/pull/18622
#   docs/user/usage.md (Track subscription limits, Subscription usage widget)
#   docs/user/plugins.md (CLIProxyAPI usage limit hubs)
#   apps/server-ex/lib/hal_c2/provider_usage_limits.ex, apps/server-ex/lib/hal_c2/provider_usage_limits/codex.ex,
#   apps/server-ex/lib/hal_c2/provider_usage_limits/claude.ex (probes, probeFailed, unsupported, provider.consumeResetCredit)
#   apps/server-ex/lib/hal_c2/usage_limit_sources.ex (pooling plugins' sources),
#   plugins/cliproxyapi/mc/usage_limits.ex, plugins/cliproxyapi/mc/hubs.ex (the CLIProxyAPI plugin's hubs and their keys)
#   apps/server-ex/lib/hal_c2/background_policy.ex (providerHealthRefreshInterval, client leases)
#   apps/web/src/components/usage/UsageLimits.tsx, apps/web/src/components/usage/UsageLimitsPooled.tsx
#   apps/web/src/components/settings/UsageProviderSettings.tsx, apps/web/src/components/settings/AddUsageLimitSourceDialog.tsx
#   packages/contracts/src/providerUsageLimits.ts, packages/contracts/src/usageLimitSourceId.ts
#   apps/server/src/ws.ts, packages/shared/src/usageLimits.ts (usageLimitsCommand, withUsageLimitsCommands)
#   apps/server/src/provider/makeManagedServerProvider.ts (re-probe on settings change, disabled providers)
#   apps/server/src/usage/cliproxyApi.ts (per-account read failures, account listing failure,
#     enabled accounts only, credit lookup failure, redemption outcomes and cooldown warning)
#   apps/server-ex/lib/hal_c2/web/socket.ex (config shape with usageLimitsCommand)
#   apps/desktop-qt/src/native/UsageController.cpp (limits, one account per driver and email)
#   apps/web/src/components/chat/ComposerUsageLimits.tsx (the /usage-limits answer above the composer)
#   https://github.com/pingdotgg/t3code/pull/34243
#   https://github.com/pingdotgg/t3code/pull/34780
#   https://github.com/pingdotgg/t3code/pull/35427
#   https://github.com/pingdotgg/t3code/pull/34146
#   https://github.com/pingdotgg/t3code/pull/36189
#   https://github.com/pingdotgg/t3code/pull/35341

Feature: Subscription limits
  Provider plugins that can read a subscription's remaining allowance report it as
  windows (session, weekly, monthly). Hubs such as CLIProxyAPI add accounts the MC
  cannot run turns on. Clients pool the same account seen in several places once.

  Background:
    Given a connected environment with Codex and Claude signed in with subscriptions

  @mc
  Scenario: Limits are read when the MC starts
    When the MC starts
    Then Codex and Claude report their session and weekly windows

  @mc
  Scenario: Limits follow the rate-limit updates a running turn reports
    Given a Codex turn is running
    When Codex reports a new rate-limit reading
    Then the session window shows the new reading without a new check

  @mc
  Scenario: A failed check keeps the last good reading
    Given Codex reported its windows a minute ago
    When the next check of Codex fails
    Then the windows from a minute ago are still shown

  # Upstream #23558: Antigravity gives an untouched quota a reset one full window away, so limits
  # showed a countdown beside 100% left that restarted on every check.
  @backlog @mc @plugin-antigravity @priority-low
  Scenario: An untouched Antigravity quota shows no reset countdown
    Given Antigravity is signed in and one of its quotas has not been used
    When the user opens the limits
    Then that quota shows 100% left with its window and no reset time
    And a quota that has been used still shows when it resets

  # Upstream #15116: a window reported mid-turn cleared the failed-check marker; the failure now
  # stays until a full check succeeds.
  @mc
  Scenario: A reading from a running turn does not hide a failed check
    Given the last check of Codex's limits failed
    When a running Codex turn reports one rate-limit window
    Then that window is shown
    And Codex's limits still say the last check failed until a check succeeds

  @mc
  Scenario: An API key account reports that limits are not available
    Given Codex is signed in with an API key
    When the MC checks Codex's limits
    Then Codex's limits are reported as not supported for this account

  # Upstream #18624: a Claude account with limits but no data is a failed check, not unsupported
  @mc @plugin-claude
  Scenario: A Claude account whose limits come back empty is checked again
    Given a Claude subscription account whose check says it has limits but returns none
    When the MC checks Claude's limits
    Then the check is reported as failed, not as not supported
    And the next check that returns limits shows them

  @mc
  Scenario: A disabled provider shows no limits until it is enabled again
    Given Codex and Claude reported their limits
    When the user turns Claude off
    Then Claude reports no limits and is not checked
    When the user turns Claude back on
    Then Claude's limits are read again at once

  @mc @plugin-cliproxyapi
  Scenario: Refreshing checks every provider and hub again
    Given a hub is connected
    When the user refreshes the providers
    Then Codex, Claude and the hub are checked again

  # Upstream #18723: refreshing could replace newer live readings with an older probe's.
  @mc
  Scenario: An older reading does not replace newer limits
    Given Claude's limits were read live at 10:05
    When a check that Claude started at 10:00 returns its limits
    Then the limits read at 10:05 are still shown
    And a reading of 10:05 or later replaces them

  @mc
  Scenario: Limits are checked in the background only while a client shows them
    Given the background activity profile checks provider status every five minutes
    And a client in front shows provider status
    When five minutes pass
    Then Codex and Claude are checked again

  @mc
  Scenario: No background checks run while every client is in the background
    Given no client in front shows provider status
    When the background check interval passes
    Then Codex and Claude are not checked

  # Upstream #10310: switching background checks off also stops reading the usage hubs
  @mc @plugin-cliproxyapi
  Scenario: Background checks switched off do not read the usage hubs either
    Given the health check interval is set to never
    When a minute passes and the MC runs its periodic checks
    Then no usage hub is read
    And refreshing by hand still reads them

  @mc
  Scenario: Using a Codex reset credit restores the limit
    Given Codex has a banked reset credit
    When the user uses the reset credit
    Then Codex's limits are checked again and show the reset

  @mc
  Scenario: A reset credit whose new limits cannot be confirmed says so
    Given Codex has a banked reset credit
    When the user uses the reset credit and the following check fails
    Then the user is told "The reset was applied, but Codex could not confirm the new limits. Refresh to check."

  # Upstream #19808: reset credit progress shows after the usage popover closes
  @backlog @desktop
  Scenario: Using a reset credit shows its progress under the usage bar
    Given Codex has a banked reset credit
    When the user uses the reset credit from the usage bar and confirms
    Then "Using reset credit…" shows under the bar after the popover closes
    And it is replaced by how the reset went

  @mc @plugin-codex
  Scenario Outline: A refused Codex reset credit is not reported as unconfirmed when the following check fails
    Given Codex refuses the reset credit because <refusal>
    When the user uses the reset credit and the following check fails
    Then the user is told "<message>"
    And the reset is not reported as applied

    Examples:
      | refusal                    | message                            |
      | it was already redeemed    | That credit was already redeemed.  |
      | nothing needs resetting    | Nothing to reset right now.        |
      | the account has no credit  | No reset credit left.              |

  @mc
  Scenario: A second Codex instance's reset credit is redeemed on its own account
    Given a second Codex instance has a banked reset credit
    When the user uses the reset credit on the second Codex instance
    Then only the second Codex instance's account redeems it and shows the reset

  @mc
  Scenario: A failed redemption is retried as the same attempt
    Given a reset credit redemption timed out
    When the user uses the reset credit again
    Then Codex receives the same redemption rather than a second one

  @mc @plugin-claude
  Scenario: Claude's banked reset credit restores the limit
    Given Claude has a banked reset credit
    When the user uses the reset credit
    Then Claude's limits are checked again and show the reset

  @mc @plugin-claude
  Scenario: Claude's reset credits are shown with its limits
    Given Claude has a banked reset credit
    When the user views limits
    Then the limits show 1 reset credit banked for Claude

  # The phone has no Usage screen yet (#3369).
  @desktop @tui @mobile @backlog-mobile @plugin-claude
  Scenario: Each kind of Claude reset is used on its own
    Given Claude has two weekly resets and a Fable reset banked
    When the user views limits
    Then each kind shows how many are banked and when the next one expires
    When the user chooses to use the Fable reset
    Then the user is asked first, and told it refills only the Fable limit
    When the user confirms
    Then the Fable reset is used and no other

  # macOS keeps Claude's sign-in token in the Keychain, which the MC does not read, so the
  # reset credits stay off there and no request is sent.
  @mc @plugin-claude @priority-low
  Scenario: Claude's reset credits are not offered on macOS and no request is sent for them
    Given the MC runs on macOS with Claude signed in
    When the user views limits
    Then Claude shows no reset credits
    And no request for Claude's reset credits is sent

  @mc
  Scenario Outline: Reset credits are refused where they do not exist
    When the user uses a reset credit on <target>
    Then the user is told "<message>"

    Examples:
      | target                        | message                                               |
      | a provider that is not set up | Provider instance not found.                          |
      | Grok                          | This provider does not bank reset credits.            |
      | a Codex instance that is off  | Provider instance not found.                          |
      | a hub that is disabled        | The usage limit source is missing or disabled.        |
      | a hub without naming a credit | The reset credit request is incomplete.               |

  @mc @plugin-cliproxyapi
  Scenario: Adding a CLIProxyAPI hub shows its pooled accounts
    When the user adds a hub with its URL and management key
    Then the hub's accounts are reported with their limits

  # Upstream #25579: a hub saved as the address of its web panel, where users copy the key from,
  # was asked for ".../management.html/v0/management/..." and lost every account to a 404.
  @mc @plugin-cliproxyapi
  Scenario Outline: A hub saved as its management panel's address still shows its accounts
    When the user adds a hub at "<address>" with its management key
    Then the hub's accounts are read from "<api>"

    Examples:
      | address                                        | api                                          |
      | https://hub.example/management.html            | https://hub.example/v0/management            |
      | https://tools.example/cliproxy/management.html | https://tools.example/cliproxy/v0/management |
      | https://tools.example/cliproxy                 | https://tools.example/cliproxy/v0/management |

  @mc @plugin-cliproxyapi
  Scenario: A hub's management key is kept out of the settings
    When the user adds a hub with a management key
    Then the settings do not hold the key
    And the key is kept in the plugin's own store

  @mc @plugin-cliproxyapi
  Scenario: Adding a hub again with a new label relabels it and keeps it reading
    Given a hub with a saved management key
    When the user adds the same hub again as "Team hub" with its key
    Then the hub still reads with its saved key

  # Upstream #23767: two hubs on one host and port got the same settings key, so the second replaced the first.
  @shared @mc @backlog-desktop @backlog-mobile @backlog-tui @priority-low @plugin-cliproxyapi
  Scenario: Two hubs on the same host are both kept
    Given a hub at "http://proxy.test:8318/hub-a" with its own management key
    When the user adds a hub at "http://proxy.test:8318/hub-b"
    Then both hubs are listed, each with its own address, label and key
    But adding "http://proxy.test:8318/hub-a" again updates that hub

  @mc @plugin-cliproxyapi
  Scenario: Removing a hub forgets its key
    Given a hub with a saved management key
    When the user removes the hub
    Then its accounts are no longer reported
    And its key is removed from the secret store

  @mc @plugin-cliproxyapi
  Scenario Outline: A hub that cannot be read keeps its row with the reason
    Given a hub <problem>
    When the MC reads the hub
    Then the hub is reported with no accounts and the error "<error>"

    Examples:
      | problem                       | error                            |
      | without a management key      | No management key configured.    |
      | that cannot list its accounts | The hub could not list accounts. |

  @mc @plugin-cliproxyapi
  Scenario: An account the hub cannot read keeps its row with the reason
    Given a hub whose Codex account reports usage the MC cannot read
    When the MC reads the hub
    Then the Codex account is reported as not read, beside the hub's other accounts

  @mc @plugin-cliproxyapi
  Scenario: A hub's Codex account reset credit is redeemed through the hub
    Given a hub account with a banked Codex reset credit
    When the user uses that reset credit
    Then the hub redeems it and the account's limits are read again

  # Legacy: apps/server/src/usage/cliproxyApi.ts (readAccounts: enabled codex and claude auth files only)
  @mc @plugin-cliproxyapi
  Scenario: A hub's disabled accounts and other providers are left out
    Given a hub that lists a disabled Codex account, an enabled Claude account and a Gemini account
    When the MC reads the hub
    Then only the enabled Claude account is reported
    And a reset credit cannot be redeemed on the disabled Codex account

  # Legacy: apps/server/src/usage/cliproxyApi.ts (credits endpoint failure keeps usage)
  @mc @plugin-cliproxyapi
  Scenario: A hub's credit lookup failing keeps the account's windows
    Given a hub whose Codex account reports its windows but whose credit lookup fails
    When the MC reads the hub
    Then the account shows its windows with no reset credits

  # Legacy: apps/server/src/usage/cliproxyApi.ts (failed account never publishes the upstream body)
  @mc @plugin-cliproxyapi
  Scenario: What a hub's upstream said is not shown to clients
    Given a hub account whose upstream request fails with a message that holds a secret
    When the MC reads the hub
    Then the account is reported as not read
    And the secret text is not in anything sent to clients

  # Legacy: apps/server/src/usage/cliproxyApi.ts (Claude weekly scoped windows)
  @mc @plugin-cliproxyapi
  Scenario: A hub's Claude account shows its per-model weekly limits
    Given a hub Claude account that reports a weekly limit scoped to one model
    When the MC reads the hub
    Then the account shows its session and weekly windows and the model's own weekly window

  # Upstream #23435: reading Claude usage through CLIProxyAPI dropped the account's monthly spending
  # limit before it was mapped.
  @mc @plugin-claude @plugin-cliproxyapi
  Scenario: A hub's Claude account keeps its monthly spending limit
    Given a hub Claude account with a monthly spending limit, 40 percent used
    When the MC reads the hub
    Then the account shows a monthly spending window 40 percent used
    But a hub Claude account whose spending limit is turned off shows no monthly spending window

  # Upstream #21413: a hub Codex account keeps its plan when the usage response leaves it out
  @mc @plugin-cliproxyapi
  Scenario: A hub's Codex account keeps its plan when the usage report leaves it out
    Given a hub Codex account on the Free plan whose usage report names no plan
    When the MC reads the hub
    Then the account is labelled with the Free plan from its sign-in details
    And its quota is shown as that plan's window, not as a session window

  # Legacy: apps/server/src/usage/cliproxyApi.ts (consume outcomes)
  @mc @plugin-cliproxyapi
  Scenario Outline: A hub answers a reset credit redemption with what happened
    Given a hub account with a banked Codex reset credit
    When the hub answers the redemption with <answer>
    Then the user is told <outcome>
    And the hub's cooldown for that account is <cooldown>

    Examples:
      | answer              | outcome                                 | cooldown          |
      | success             | the reset was applied                   | cleared           |
      | nothing to reset    | there was nothing to reset right now    | left alone        |
      | no credit           | the account has no reset credit left    | left alone        |
      | already redeemed    | the credit was already redeemed         | cleared           |

  # Legacy: apps/server/src/usage/cliproxyApi.ts (cooldown clearing failure is a warning)
  @mc @plugin-cliproxyapi
  Scenario: A reset applied through a hub whose cooldown cannot be cleared still succeeds
    Given a hub account with a banked Codex reset credit
    When the user uses the reset credit and the hub cannot clear the account's cooldown
    Then the reset is reported as applied
    And the user is warned that routing may resume only after the hub's cooldown expires

  # Legacy: apps/server/src/usage/cliproxyApi.ts (account in a redemption must be one the hub listed)
  @mc @plugin-cliproxyapi
  Scenario: A redemption for an account the hub does not list is not forwarded
    Given a hub that lists two accounts
    When the user uses a reset credit naming an account the hub does not list
    Then the MC sends nothing to the hub's upstream
    And the user is told the account is missing or disabled

  @mc
  Scenario Outline: Other providers report their own windows
    Given <provider> is signed in with a subscription
    When the MC checks limits
    Then <provider> reports <windows>

    Examples:
      | provider      | windows                                    |
      | Cursor        | its monthly allowance with Auto and API use |
      | Grok          | its billing period allowance and reset time |
      | OpenCode Go   | its session, weekly and monthly allowance  |

  # Upstream #14657: a Codex Enterprise allowance with no session or weekly window was dropped; it
  # is now a monthly credit limit with the reset Codex reports.
  @mc
  Scenario: A Codex Enterprise allowance shows as a monthly credit limit
    Given Codex is signed in to an Enterprise workspace that reports only its allowance, 99% left
    When the MC checks limits
    Then Codex reports a monthly credit limit 1% used, with the reset Codex gave

  @mc
  Scenario: Grok with an explicit API key reports no subscription limits
    Given Grok is connected with an explicit API key
    When the MC checks limits
    Then Grok's limits are reported as not supported for this account

  # xAI omits the usage percentage until an account has metered use, so the account is
  # kept with no windows rather than dropped as one that can never report.
  @mc @shared @backlog-mobile @plugin-grok @priority-low
  Scenario: A Grok account with no metered usage yet stays in Limits
    Given Grok is signed in with a subscription and has not used any metered credit yet
    When the user opens Limits
    Then Grok's account is listed with the notice "No limits reported."
    And it is not reported as not supported

  # Upstream #17061: a complete weekly or monthly period with no usage percentage now reads as
  # unused; an incomplete, unsupported or invalid period still reports no limits. Replaces the
  # scenario above once the MC and the clients carry it.
  @mc @shared @plugin-grok @priority-low @backlog-desktop @backlog-mobile
  Scenario Outline: A Grok account with no metered usage yet shows its billing period unused
    Given Grok is signed in with a subscription and has not used any metered credit yet
    And xAI reports <period> without a usage percentage
    When the user opens Limits
    Then <shown>

    Examples:
      | period                            | shown                                                           |
      | a complete weekly billing period  | Grok's weekly window reads 0% used with its reset time          |
      | a complete monthly billing period | Grok's monthly window reads 0% used with its reset time         |
      | an incomplete billing period      | Grok's account is listed with the notice "No limits reported."  |

  # A percentage xAI sends that is not a number is not mistaken for one it left out.
  @mc @plugin-grok @priority-low
  Scenario: A Grok usage percentage that is not a number is not read as unused
    Given Grok is signed in with a subscription and has not used any metered credit yet
    And xAI reports a complete monthly billing period with a usage percentage that is not a number
    When the MC checks limits
    Then Grok's limits are reported as not supported for this account

  @mc @priority-low
  Scenario: Grok names its limits by the signed-in account's email
    Given Grok is signed in with a subscription as "dev@example.com"
    When the MC checks limits
    Then Grok's limits name the account "dev@example.com"

  # Upstream #28097: xAI refuses Grok Build for an account in Legacy privacy mode, and the
  # generic "could not read usage limits" gave no way forward.
  @backlog @mc @plugin-grok @priority-low
  Scenario: A Grok account in Legacy privacy mode is told to switch to Privacy Mode
    Given Grok is signed in to an xAI account whose privacy setting is Legacy
    When the MC checks limits
    Then Grok's limits say "Switch your xAI account to Privacy Mode to show Grok usage limits."
    And the limits are shown once the account switches to Privacy Mode

  @mc
  Scenario: An external OpenCode server reports no limits
    Given OpenCode runs on an external server
    When the MC checks limits
    Then OpenCode's limits are reported as not available

  # Upstream #36897: an OpenCode workspace with nothing to meter was listed as having reported no limits.
  @backlog @mc @shared @plugin-opencode @priority-low
  Scenario: An OpenCode workspace with no subscription and no budget is left out of the limits
    Given OpenCode is signed in to a workspace that has neither a subscription with limits nor a spending budget
    When the user opens the limits
    Then OpenCode is not listed as reporting no limits
    And it is listed once the workspace sets a budget

  @desktop @mobile @backlog-mobile
  Scenario: The same account on two environments counts once
    Given the same Codex account is signed in on two environments and reported by a hub
    When the user opens Limits
    Then that account is counted once in each window

  # Upstream #10700: two instances of a provider signed in to one subscription counted twice; they
  # are one account, with the freshest usage and reset credit.
  @mc @desktop @mobile @priority-low @backlog-desktop @backlog-mobile
  Scenario: Two instances signed in to the same account count once
    Given the Codex instances "codex" and "codex-work" are signed in to the same account and workspace
    When the user opens Limits
    Then that account is shown once, with the freshest usage either instance reported
    And its reset credit is redeemed through the instance that reported it

  # Upstream #28065: a Claude instance routed through a hub merged with the hub's account but kept
  # the default name "Claude" instead of the e-mail every other hub account shows.
  @backlog @desktop @mobile @priority-low @plugin-cliproxyapi
  Scenario Outline: An instance merged with a hub account is named <shown>
    Given a Claude instance <named> is routed through a hub that reports the account "sam@example.com"
    When the user opens Limits
    Then the merged account is named <shown>

    Examples:
      | named                        | shown               |
      | with the default name Claude | "sam@example.com"   |
      | the user named "Work"        | "Work"              |

  # OpenCode Go reports no account email, so a shared API key is what identifies the account.
  @backlog @desktop @mobile @priority-low
  Scenario: OpenCode Go accounts sharing an API key on two environments count once
    Given OpenCode Go is signed in with the same API key on two environments and reports no email
    When the user opens Limits
    Then the account is shown once, with the environments it is on and one pooled window for each limit

  @backlog @desktop @mobile @priority-low
  Scenario: OpenCode Go accounts with different API keys stay separate
    Given OpenCode Go is signed in with a different API key on each of two environments and reports no email
    When the user opens Limits
    Then each account is shown with its own limits

  # Upstream #19207: each machine's sign-in has its own refresh token, so the Google account id
  # identifies the account; when it cannot be read, the sign-in itself still does.
  @backlog @mc @desktop @mobile @priority-low
  Scenario: One Google account signed in to Antigravity on two environments counts once
    Given the same Google account is signed in to Antigravity on two environments
    When the user opens Limits
    Then the Antigravity account is shown once, with one pooled window for each limit

  # Upstream #17711: one email in two workspaces (a Plus plan and a Business workspace, or
  # one Claude login in two organizations) has two quotas, and they collapsed into one bar.
  @mc @desktop @mobile @priority-low @backlog-desktop @backlog-mobile
  Scenario Outline: One email in two workspaces is two accounts
    Given <provider> is signed in as "same@example.com" in the workspaces "Personal" and "Business"
    When the user opens Limits
    Then "Personal" and "Business" each show their own limits under their own name

    Examples:
      | provider |
      | Codex    |
      | Claude   |

  @backlog @desktop @mobile @priority-low
  Scenario: Weekly limits of two Codex plans share one card
    Given Codex reports "Business" with its weekly limit first and "Personal" with its weekly limit second
    When the user opens Limits
    Then one Weekly card shows both "Personal" and "Business"

  @mc @desktop @mobile @priority-low @backlog-desktop @backlog-mobile
  Scenario Outline: A report that names no workspace joins its email's only workspace
    Given a hub reports "same@example.com" without saying which workspace
    And "same@example.com" is signed in <workspaces>
    When the user opens Limits
    Then the hub's report <result>

    Examples:
      | workspaces                                                    | result                                                         |
      | in one workspace                                              | is shown with that workspace                                   |
      | in two workspaces                                             | keeps its own row and its reset credit goes to neither workspace |
      | in two workspaces, one of whose limits cannot be read         | keeps its own row and its reset credit goes to neither workspace |

  @mc @priority-low
  Scenario: Last good limits are not kept for a login that switched workspace
    Given Codex reported the limits of "Personal" a minute ago
    And the login has since switched to "Business"
    When the next check of Codex fails
    Then the limits of "Personal" are not shown for "Business"

  # Upstream #26331: a Codex session kept reporting the readings it had cached, which
  # replaced a newer account check and made the usage jump back and forth.
  @mc @plugin-codex
  Scenario: A Codex session repeating old usage readings does not replace a newer check
    Given a Codex session reported its session limit 40% used
    And an account check since reads it 10% used
    When the session reports the same 40% again
    Then Codex's session limit still reads 10% used on every client
    And a session reading that changed replaces it

  @desktop @mobile @backlog-mobile @priority-low
  Scenario: Automatic checks wait at least five minutes per environment
    Given the user opened Limits two minutes ago
    When the user opens Limits again
    Then the environment is not checked again yet

  @mc
  Scenario: Providers with limits offer /usage-limits to clients that answer it themselves
    Given Pi, which reports no limits, is set up too
    When a client that answers "/usage-limits" itself reads the providers
    Then Codex and Claude offer "/usage-limits"
    And Pi does not offer "/usage-limits"

  # An older client would send the command to the agent as an ordinary prompt.
  @mc
  Scenario: Clients that do not answer /usage-limits themselves are not offered it
    When a client that does not answer "/usage-limits" itself reads the providers
    Then no provider offers "/usage-limits"

  @mc @plugin-cliproxyapi
  Scenario: A hub that cannot be read offers /usage-limits for every provider
    Given Pi, which reports no limits, is set up too
    And a client that answers "/usage-limits" itself reads the providers
    When a hub that cannot be read is added
    Then Pi offers "/usage-limits" so the hub's error can be shown

  @desktop @mobile @tui @backlog-mobile
  Scenario: The /usage-limits command shows the current model's limits
    Given a Codex thread
    When the user sends "/usage-limits"
    Then Codex's windows are shown above the composer without running the agent
    And they close when the user sends the next message

  @desktop @mobile @tui @backlog-mobile @priority-low
  Scenario: The /usage-limits command is not offered for providers without limits
    Given an Antigravity thread
    When the user opens the composer's command menu
    Then "/usage-limits" is not offered

  @desktop
  Scenario Outline: The /usage-limits answer says whose limits it shows
    Given a Codex thread whose limits come from <accounts>
    When the user sends "/usage-limits"
    Then the answer is headed "Usage limits" and says "<summary>"

    Examples:
      | accounts                                   | summary        |
      | the one Codex account on the "Pro" plan    | Codex · Pro    |
      | a second Codex instance named "Work"       | Codex · Work   |
      | three accounts pooled by a hub             | 3 accounts     |

  @desktop
  Scenario: An account named by its email is hidden in the /usage-limits answer until asked for
    Given a hub account is labelled "sam@example.com"
    When the user sends "/usage-limits"
    Then the answer does not show "sam@example.com"
    When the user chooses to reveal the account
    Then the answer shows "sam@example.com"
    And the user can hide it again

  # Upstream #28065: the /usage-limits rows kept the hub's auth file name, ".json" and all.
  @backlog @desktop @mobile @tui @priority-low @plugin-cliproxyapi
  Scenario: The /usage-limits answer names hub accounts without the auth file's extension
    Given a hub "CLIProxyAPI" reports the account "team-seat.json"
    When the user sends "/usage-limits"
    Then the account's row is labelled "CLIProxyAPI · team-seat"

  @desktop
  Scenario: The /usage-limits answer is dismissed without sending anything
    Given the answer to "/usage-limits" is shown above the composer
    When the user dismisses the usage limits
    Then the answer is gone
    And nothing was sent to the agent

  @backlog @mobile
  Scenario: The subscription usage widget shows remaining quotas
    Given the user added the Subscription usage widget
    When the user looks at the home screen
    Then remaining Codex and Claude quotas are shown
    And tapping it opens Limits

  @backlog @mobile @priority-low
  Scenario: The widget can show session, weekly or both per provider
    When the user sets the widget to show only the weekly window for Claude
    Then the widget shows Claude's weekly window only

  @mc @plugin-claude @priority-low
  Scenario: Claude limits load for a user with gigabytes of transcripts
    Given the user has gigabytes of Claude transcripts
    When the MC reads Claude's limits
    Then the plan's limits are shown without the check failing
    And the check does not scan the transcripts

  # Upstream now reads Antigravity's quota; the /usage-limits scenario above that leaves
  # Antigravity out predates it.
  @backlog @mc @shared @mobile @plugin-antigravity @priority-low
  Scenario: Antigravity's subscription limits are shown with the other providers'
    Given an Antigravity instance signed in to a Google account
    When the user opens the usage limits
    Then Antigravity shows its 5-hour and weekly windows
    And the Gemini models' windows are kept apart from those of the Claude and GPT models it shares

  # Upstream #20081: Antigravity's limits merge both quota services
  @backlog @mc @plugin-antigravity @priority-low
  Scenario: Antigravity's Gemini limits show when one quota service leaves them out
    Given one of Google's quota services reports only the Claude and GPT limits for the account
    And the other reports the Gemini limits
    When the user opens the usage limits
    Then Antigravity shows both the Gemini limits and the Claude and GPT limits
    And a limit both services report shows the more used reading

  # Upstream #28090: the quota read named an old client version, so Google left the Gemini
  # limits out; a Gemini Argon limit keeps its own group name.
  @backlog @mc @plugin-antigravity @priority-low
  Scenario: Antigravity's Gemini limits are read for a personal account
    Given a personal Google account signed in to Antigravity has used Gemini
    When the user opens the usage limits
    Then Antigravity shows the Gemini 5-hour and weekly limits
    And a Gemini Argon weekly limit is named "Gemini 4 Argon · Weekly", apart from "Gemini · Weekly"

  # Upstream #18622: a custom Codex route published the subscription quota of a ChatGPT login
  # found in its home, so another account's quota showed against the custom provider.
  @mc @plugin-codex
  Scenario: A Codex instance routed to a custom endpoint shows no ChatGPT quota
    Given the Codex instance "codex-proxy" routes to a custom endpoint and its home holds a ChatGPT login
    When the user opens Usage → Limits
    Then "codex-proxy" shows no subscription limits
    And it does not report a failed usage check either
  # Upstream #34243: a seat-based Codex workspace giving members a zero-credit cap read as out of
  # usage even with session and weekly room left.
  @mc
  Scenario: A zero-credit cap does not mark seat-based Codex out of usage
    Given a seat-based Codex workspace gives its members a monthly credit cap of zero
    And the session and weekly limits have room left
    When the usage limits are read
    Then Codex is not out of usage
  # Upstream #34780: a single transient failure when reading refreshed limits after redeeming a
  # reset credit reported the redemption as unconfirmed instead of retrying.
  @mc @priority-low
  Scenario: Redeeming a reset credit retries transient limit-read failures before calling it unconfirmed
    Given the user redeems a reset credit for a provider account
    When reading the refreshed usage limits fails once with a transient error and succeeds on the retry
    Then the redemption is reported as confirmed with the refreshed limits
    And only after three failed reads is it reported as unconfirmed
  # Upstream #35427: pooled usage limits averaged every account equally instead of weighting
  # each account by its plan capacity (e.g. ChatGPT Pro 20x vs Plus 1x, or Claude Max/Ultra vs Pro).
  @backlog-desktop @backlog-mobile @shared
  Scenario: Pooled usage limits weight remaining quota and reset recovery by plan capacity
    Given a usage pool combines an exhausted ChatGPT Pro 200 (20x) account and an unused Plus (1x) account
    When the user views the pooled limits
    Then the pool shows 5% remaining rather than 50%
    And the Pro account's reset shows it restores 95% of the pool
    And if any member of a pool has an unknown plan all members are weighted equally

  # Upstream #34146: OpenCode usage limits now read Go allowances and Console workspace budgets
  # from the connected OpenCode server instead of only local credentials.
  @backlog @mc @plugin-opencode
  Scenario: OpenCode reads usage limits and Console budgets from the connected server
    Given an OpenCode instance is connected to a server that exposes its usage limits endpoint
    When the MC refreshes usage limits for OpenCode
    Then Go allowances, Console workspace budgets, reset times and model-specific limits are shown
    And an external OpenCode server never falls back to reading local credentials on the host
    And an older OpenCode server without the endpoint still falls back to the legacy local reader


  # Upstream #27791: Codex limits read at the first request lost their reset time.
  @mc @plugin-codex
  Scenario: Codex limits read at the first request keep their reset time
    When the first request of a Codex session reports its limits
    Then each limit shows when it resets

  # Upstream #33800: Usage → Limits lacked Muse Code's limits and the xAI and Antigravity accounts
  # a CLIProxyAPI hub manages.
  @mc @plugin-muse
  Scenario: Muse Code's limits are shown once its CLI reports them
    When Muse Code reports its usage in a thread
    Then Limits shows its session and weekly limits, with its tier as the plan

  # Upstream #33800: the hub's accounts are read through the hub; its token stays there.
  @backlog @mc @plugin-cliproxyapi
  Scenario: Limits shows xAI and Antigravity accounts from a CLIProxyAPI hub
    Given a CLIProxyAPI hub manages an xAI account and an Antigravity account
    Then Limits shows both accounts' limits
    And an account also signed in on this machine is shown once
  # Upstream #34506: Cursor unified usage plans showed duplicate pooled meters instead of one meter.
  @mc @plugin-cursor
  Scenario: A Cursor unified usage plan shows one meter
    Given a Cursor account is on a unified usage plan
    When HAL-C2 reads its usage limits
    Then the plan is shown as a single unified meter rather than duplicated across pools

  # Upstream #36561: distinct email-less hub accounts no longer collapse.
  @plugin-cliproxyapi @mc @shared @backlog-desktop @backlog-mobile
  Scenario: Anonymous hub accounts stay distinct across origins
    Given two CLIProxyAPI hubs have accounts without email sharing a filename and source identifier
    When the hubs have different remote origins or run locally on different machines
    Then Usage Limits shows both quotas

  # Upstream #36561: distinct email-less hub accounts no longer collapse.
  @plugin-cliproxyapi @mc @shared @backlog-desktop @backlog-mobile
  Scenario: One shared remote hub contributes an anonymous account once
    When two environments report the same email-less account from the same remote hub
    Then Usage Limits counts its quota once

  # Upstream #36238: a proxied usage limit follows the hub's reset time.
  @mc @shared @plugin-cliproxyapi @backlog-desktop @backlog-mobile
  Scenario: A proxied usage limit follows the hub's reset time
    Given the CLIProxyAPI hub reports that all accounts are cooling down for an hour
    When a turn hits that limit
    Then the thread offers to resume in an hour using the hub's reset

  # Upstream #36189: Codex usage limit probes dropped responses arriving after 3 seconds even
  # though the overall probe deadline is 20 seconds.
  @mc @plugin-codex
  Scenario: Codex usage limits wait past three seconds within the probe deadline
    Given the Codex app-server takes 6 seconds to answer a rate-limits request
    When HAL-C2 refreshes Codex usage limits
    Then HAL-C2 waits within the 20-second deadline and displays the returned Codex usage limits

  # Upstream #35341: Claude accounts with a $0 monthly extra-usage cap rendered either a blank
  # tile or a misleading 100% full meter instead of clearly indicating a $0 cap.
  @backlog @desktop @mobile @plugin-claude @priority-low
  Scenario: A Claude account with a zero dollar monthly extra-usage cap shows a dashed cap tile
    Given a Claude account has extra usage enabled with a monthly cap of $0
    When the user views the account in Usage limits
    Then the monthly extra-usage slot shows a dashed "$0 cap" tile rather than a blank cell or a 100% full bar

  # Upstream #26164: new threads fall back when the default model's usage pool is exhausted
  Rule: A fallback model for new threads when the default is out of usage

    Background:
      Given the environment's default model is Codex "GPT-6.1 Sol"
      And the fallback model in Settings > Threads is Claude "Haiku"

    @mc @shared @backlog-desktop @backlog-mobile
    Scenario: A new thread opens on the fallback while the default is out of usage
      Given Codex reports its session limit 100% used
      When the user starts a new thread without choosing a model
      Then the composer has Claude "Haiku" selected
      And a notice says the default is out of usage and the fallback is used instead

    @shared @backlog-desktop @backlog-mobile
    Scenario: Using the default from the notice switches back and removes it
      Given a new thread fell back to Claude "Haiku"
      When the user chooses to use "GPT-6.1 Sol" from the notice
      Then the composer has Codex "GPT-6.1 Sol" selected
      And the notice is gone

    @shared @backlog-desktop @backlog-mobile
    Scenario: A dismissed fallback notice stays hidden until the usage window resets
      Given the user dismissed the fallback notice
      When the user starts another new thread, or the client restarts
      Then the fallback model is still selected and the notice stays hidden
      And the notice returns once the window resets and the default is out of usage again

    @mc @shared @backlog-desktop @backlog-mobile
    Scenario Outline: The fallback applies only when nothing else chose the model
      Given Codex reports its session limit 100% used
      When <case>
      Then the thread keeps <model> and no fallback notice is shown

      Examples:
        | case                                                        | model                     |
        | the user picked "GPT-6.1 Sol" in the composer               | Codex "GPT-6.1 Sol"       |
        | the new thread carries its model over from the thread it came from | the carried model   |
        | a thread is already running on Codex                        | Codex                     |
        | a scheduled task runs with its stored model                 | the stored model          |

      # The terminal sends to one model at a time.
      @backlog-tui
      Examples: Several models at once
        | case                                     | model              |
        | the user sends to several models at once | every chosen model |

    @mc
    Scenario Outline: A fallback that cannot run is not used
      Given Codex reports its session limit 100% used
      And Claude <state>
      When a new thread starts from a client or an agent's tool call
      Then the thread opens on Codex "GPT-6.1 Sol"

      Examples:
        | state                         |
        | is disabled                   |
        | is not signed in              |
        | reports its own limit 100% used |

    @mc @shared @priority-low @backlog-desktop @backlog-mobile
    Scenario: A fallback of none turns the fallback off
      Given the fallback model is set to none
      And Codex reports its session limit 100% used
      When the user starts a new thread
      Then the thread opens on Codex "GPT-6.1 Sol" and no fallback notice is shown

    # Upstream #27593: the fallback model row had a model picker but no way to choose its effort.
    @shared @backlog-desktop @backlog-mobile
    Scenario: The fallback model's effort is set beside it
      When the user sets the fallback model's effort to high in Settings > Threads
      And Codex reports its session limit 100% used
      And the user starts a new thread
      Then the composer has Claude "Haiku" at high effort
      And no effort control is offered while the fallback model is none

    @mc
    Scenario: Text generation skips a provider that is out of usage
      Given Codex reports its session limit 100% used
      When the MC writes a thread title with Codex selected for text generation
      Then the title is written by the next enabled, signed-in provider that has usage left

    # Upstream #26234: a turn that hit a usage limit left the usage snapshot stale
    @mc
    Scenario: A turn stopped at its usage limit checks that provider's usage at once
      Given Codex's last reading shows its session limit 20% used
      When a Codex turn fails at its usage limit
      Then Codex's limits are checked again right away and read 100% used
      And the next new thread opens on the fallback model

  # Upstream #34106: Claude banks two kinds of reset, and the Fable reset refills only the Fable
  # allowance; both kinds were offered as one.
  Rule: Claude offers each kind of banked reset on its own

    @mc @plugin-claude
    Scenario: Claude's weekly and Fable resets are offered and used apart
      Given Claude has one weekly reset and two Fable resets banked
      When the user looks at Claude's limits
      Then the weekly reset and the Fable resets are offered apart, each with its count and expiry
      When the user uses a Fable reset and confirms
      Then only the Fable allowance is refilled
      And the weekly reset is still banked

  # Upstream #21897: Grok and Cursor never showed pace or the even-spend line, because their
  # windows had no length although both report when the period started.
  Rule: A billing period's start gives its limit a pace

    @backlog @mc @plugin-grok @plugin-cursor @priority-low
    Scenario Outline: A <provider> limit shows its pace from the period it reports
      Given <provider> reports a billing period from the 1st to the 31st of the month
      When the user opens Usage → Limits on the 16th
      Then the <provider> limit shows its pace and the even-spend line at half the period
      But a period whose start is missing or not before its end shows no pace

      Examples:
        | provider |
        | Grok     |
        | Cursor   |
